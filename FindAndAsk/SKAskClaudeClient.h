//
//  SKAskClaudeClient.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One streaming POST to the Messages API over NSURLSession. Main thread only.
///
/// Server-sent events of a 200 response are parsed with SKAskSSEParser and
/// handed to `eventHandler` as they arrive. When the response ends,
/// `completion` is called exactly once: with nil after a complete 200
/// response, or with an SKAskErrorDomain error (HTTP errors mapped from the
/// JSON error body, transport errors mapped by SKAskErrors). Both blocks are
/// called on the main thread. After `-cancel`, neither is called again.
/// An instance runs one request; make a new one per question.
@interface SKAskClaudeClient : NSObject

- (instancetype)init NS_DESIGNATED_INITIALIZER;

/// Starts the request. `body` is the JSON request body; `APIKey` goes into
/// the x-api-key header and nowhere else.
- (void)startWithBody:(NSData *)body
               APIKey:(NSString *)APIKey
         eventHandler:(void (^)(NSString *eventName, NSString *data))eventHandler
           completion:(void (^)(NSError * _Nullable error))completion;

/// Stops the request. No further callbacks. Safe to call at any time, more than once.
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
