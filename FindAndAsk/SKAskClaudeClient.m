//
//  SKAskClaudeClient.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskClaudeClient.h"
#import "SKAskSSEParser.h"
#import "SKAskRequestBuilder.h"
#import "SKAskErrors.h"

// Longest pause between two pieces of data. The API sends `ping` events
// while it works, and with thinking display "omitted" a thinking block
// is followed by silence until the text starts; two minutes is generous.
static NSTimeInterval const SKAskIdleTimeout = 120.0;
// Longest time for the whole answer.
static NSTimeInterval const SKAskResourceTimeout = 600.0;
// Error bodies are small JSON objects; do not hoard anything bigger.
static NSUInteger const SKAskMaximumErrorBodyLength = 256 * 1024;

@interface SKAskClaudeClient () <NSURLSessionDataDelegate>
@end

@implementation SKAskClaudeClient {
    NSURLSession *_session;
    NSURLSessionDataTask *_task;
    SKAskSSEParser *_parser;
    void (^_eventHandler)(NSString *eventName, NSString *data);
    void (^_completion)(NSError *error);
    NSInteger _statusCode;
    NSMutableData *_errorBody;
    BOOL _started;
    BOOL _done;
}

- (instancetype)init {
    return [super init];
}

- (void)startWithBody:(NSData *)body APIKey:(NSString *)APIKey eventHandler:(void (^)(NSString *, NSString *))eventHandler completion:(void (^)(NSError *))completion {
    NSAssert([NSThread isMainThread], @"SKAskClaudeClient is main thread only");
    if (_started)
        return;
    _started = YES;
    _eventHandler = [eventHandler copy];
    _completion = [completion copy];

    __weak SKAskClaudeClient *weakSelf = self;
    _parser = [[SKAskSSEParser alloc] initWithEventHandler:^(NSString *eventName, NSString *data) {
        SKAskClaudeClient *strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_done)
            return;
        void (^handler)(NSString *, NSString *) = strongSelf->_eventHandler;
        if (handler)
            handler(eventName, data);
    }];

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    [configuration setTimeoutIntervalForRequest:SKAskIdleTimeout];
    [configuration setTimeoutIntervalForResource:SKAskResourceTimeout];
    [configuration setRequestCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
    [configuration setURLCache:nil];
    [configuration setHTTPShouldSetCookies:NO];
    [configuration setHTTPCookieAcceptPolicy:NSHTTPCookieAcceptPolicyNever];

    // Delegate queue: the main queue. Parsing a few kilobytes of SSE per
    // second is cheap, and running every callback on the main thread means
    // -cancel (main thread) and delivery are serialized: once -cancel has
    // returned nothing more can be delivered, with no locks.
    // The session retains its delegate (self) until it is invalidated,
    // which happens when the task completes or on -cancel; that breaks the
    // self -> session -> self cycle.
    _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:[NSOperationQueue mainQueue]];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:SKAskMessagesEndpointURLString]];
    [request setHTTPMethod:@"POST"];
    [request setHTTPBody:body];
    [request setValue:APIKey forHTTPHeaderField:@"x-api-key"];
    [request setValue:SKAskAnthropicVersion forHTTPHeaderField:@"anthropic-version"];
    [request setValue:@"application/json" forHTTPHeaderField:@"content-type"];

    _task = [_session dataTaskWithRequest:request];
    [_task resume];
}

- (void)finishWithError:(NSError *)error {
    if (_done)
        return;
    _done = YES;
    void (^completion)(NSError *) = _completion;
    _completion = nil;
    _eventHandler = nil;
    [_parser finish];
    _parser = nil;
    _task = nil;
    // The task has completed; let the session go (and release us).
    [_session finishTasksAndInvalidate];
    _session = nil;
    if (completion)
        completion(error);
}

- (void)cancel {
    if (_done)
        return;
    _done = YES;
    _completion = nil;
    _eventHandler = nil;
    [_parser finish];
    _parser = nil;
    [_task cancel];
    _task = nil;
    [_session invalidateAndCancel];
    _session = nil;
}

#pragma mark NSURLSessionDataDelegate

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition disposition))completionHandler {
    if (_done || dataTask != _task) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    _statusCode = [response isKindOfClass:[NSHTTPURLResponse class]] ? [(NSHTTPURLResponse *)response statusCode] : 0;
    if (_statusCode != 200)
        _errorBody = [[NSMutableData alloc] init];
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if (_done || dataTask != _task)
        return;
    if (_statusCode == 200) {
        [_parser appendData:data];
    } else if ([_errorBody length] < SKAskMaximumErrorBodyLength) {
        [_errorBody appendData:data];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (_done || task != _task)
        return;
    NSError *result = nil;
    if (error)
        result = [SKAskErrors errorForTransportError:error];
    else if (_statusCode != 200)
        result = [SKAskErrors errorForHTTPStatus:_statusCode body:_errorBody];
    _errorBody = nil;
    [self finishWithError:result];
}

- (void)URLSession:(NSURLSession *)session didBecomeInvalidWithError:(NSError *)error {
    // Nothing to do: all references were dropped when the session was invalidated.
}

@end
