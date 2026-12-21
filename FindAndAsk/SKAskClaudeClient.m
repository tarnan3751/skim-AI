//
//  SKAskClaudeClient.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskClaudeClient.h"
#import "SKAskSettings.h"
#import "SKAskSSEParser.h"
#import "SKAskRequestBuilder.h"
#import "SKAskErrors.h"

// Longest pause between two pieces of data (NSURLSession's request timeout
// is an idle timeout). The streaming page says only that streams "might
// include any number of `ping` events", and with thinking display "omitted"
// "the server skips streaming thinking tokens entirely", so a long think can
// be silent. Answers here run at low or medium effort; two minutes is
// generous for that. A timeout after the response started is not retried
// (SKAskRetryPolicy), so a slow think costs at most this long once.
static NSTimeInterval const SKAskIdleTimeout = 120.0;
// Longest time for the whole answer.
static NSTimeInterval const SKAskResourceTimeout = 600.0;
// Error bodies are small JSON objects; do not hoard anything bigger.
static NSUInteger const SKAskMaximumErrorBodyLength = 256 * 1024;
// Largest amount of data without a complete event. Real events are at most
// a few kilobytes (a citation repeats a passage of the document); anything
// this big is not the Messages API.
static NSUInteger const SKAskMaximumEventLength = 8 * 1024 * 1024;

@interface SKAskClaudeClient () <NSURLSessionDataDelegate>
@end

@implementation SKAskClaudeClient {
    NSURLSession *_session;
    NSURLSessionDataTask *_task;
    SKAskSSEParser *_parser;
    void (^_eventHandler)(NSString *eventName, NSString *data);
    void (^_completion)(NSError *error);
    NSInteger _statusCode;
    NSDictionary *_responseHeaders;
    NSString *_unexpectedMIMEType; // a 200 that is not an event stream
    NSMutableData *_errorBody;
    NSUInteger _bytesSinceEvent;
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
        strongSelf->_bytesSinceEvent = 0;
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

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[SKAskSettings messagesEndpointURL]];
    [request setHTTPMethod:@"POST"];
    [request setHTTPBody:body];
    [request setValue:APIKey forHTTPHeaderField:@"x-api-key"];
    [request setValue:SKAskAnthropicVersion forHTTPHeaderField:@"anthropic-version"];
    [request setValue:@"application/json" forHTTPHeaderField:@"content-type"];
    [request setValue:@"text/event-stream" forHTTPHeaderField:@"accept"];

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
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        _statusCode = [(NSHTTPURLResponse *)response statusCode];
        _responseHeaders = [[(NSHTTPURLResponse *)response allHeaderFields] copy];
    } else {
        _statusCode = 0;
    }
    if (_statusCode == 200) {
        // A captive portal or a proxy can answer 200 with an HTML page.
        // The Messages API streams text/event-stream; a missing type is let
        // through (the accumulator then reports an incomplete response).
        NSString *MIMEType = [[response MIMEType] lowercaseString];
        if ([MIMEType length] > 0 && [MIMEType isEqualToString:@"text/event-stream"] == NO)
            _unexpectedMIMEType = [MIMEType copy];
    }
    if (_statusCode != 200 || _unexpectedMIMEType)
        _errorBody = [[NSMutableData alloc] init];
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if (_done || dataTask != _task)
        return;
    if (_statusCode == 200 && _unexpectedMIMEType == nil) {
        _bytesSinceEvent += [data length];
        if (_bytesSinceEvent > SKAskMaximumEventLength) {
            NSURLSessionDataTask *task = _task;
            [self finishWithError:[SKAskErrors oversizedEventError]];
            [task cancel];
            return;
        }
        // may deliver events, and through them call -cancel; _done is checked per event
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
        result = [SKAskErrors errorForTransportError:error responseStatus:_statusCode];
    else if (_unexpectedMIMEType)
        result = [SKAskErrors unexpectedResponseErrorWithMIMEType:_unexpectedMIMEType];
    else if (_statusCode != 200)
        result = [SKAskErrors errorForHTTPStatus:_statusCode body:_errorBody headers:_responseHeaders];
    _errorBody = nil;
    [self finishWithError:result];
}

- (void)URLSession:(NSURLSession *)session didBecomeInvalidWithError:(NSError *)error {
    // Nothing to do: all references were dropped when the session was invalidated.
}

@end
