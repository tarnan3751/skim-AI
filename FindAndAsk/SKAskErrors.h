//
//  SKAskErrors.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

// GNUstep's Foundation (used for the command-line tests) has no
// NS_ERROR_ENUM; Apple's always does, so this is a no-op on macOS.
#ifndef NS_ERROR_ENUM
#define NS_ERROR_ENUM(_domain, _name) NS_ENUM(NSInteger, _name)
#endif

#import "SKAskSession.h"

NS_ASSUME_NONNULL_BEGIN

/// userInfo keys of SKAskErrorDomain errors (in addition to the standard
/// NSLocalizedDescriptionKey, NSLocalizedRecoverySuggestionErrorKey and
/// NSUnderlyingErrorKey).
extern NSString * const SKAskHTTPStatusErrorKey;    // NSNumber, when the error came with an HTTP status
extern NSString * const SKAskAPIErrorTypeErrorKey;  // NSString, the API's error.type ("overloaded_error", ...)
extern NSString * const SKAskRequestIDErrorKey;     // NSString, the API's request_id, for support

/// Turns everything that can go wrong between "we have retrieved chunks" and
/// "the answer is complete" into SKAskErrorDomain errors with friendly,
/// localized descriptions. Pure Foundation. Never puts an API key into an
/// error: server messages are scrubbed of anything that looks like one.
@interface SKAskErrors : NSObject

+ (NSError *)errorWithCode:(SKAskErrorCode)code
               description:(NSString *)description
                suggestion:(nullable NSString *)suggestion
           underlyingError:(nullable NSError *)underlyingError;

+ (NSError *)missingAPIKeyError;
+ (NSError *)noTextError;
+ (NSError *)cancelledError;

/// A non-2xx HTTP response. `body` is the response body, normally the API's
/// JSON error object ({"type":"error","error":{"type":...,"message":...},
/// "request_id":...}), but anything (HTML from a proxy, nothing) is handled.
+ (NSError *)errorForHTTPStatus:(NSInteger)status body:(nullable NSData *)body;

/// The JSON object of an SSE `error` event received after a 200 response
/// ({"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}).
/// nil or malformed payloads give a generic API error.
+ (NSError *)errorForStreamErrorPayload:(nullable NSDictionary *)payload;

/// An error from the URL loading system (or any other transport error).
/// NSURLErrorCancelled maps to SKAskErrorCancelled.
+ (NSError *)errorForTransportError:(NSError *)error;

/// The response ended (no transport error) before the API's message_stop.
+ (NSError *)incompleteResponseError;

/// The model declined to answer (stop_reason "refusal"). `explanation` is
/// the API's stop_details.explanation; it is shown, never parsed.
+ (NSError *)refusalErrorWithExplanation:(nullable NSString *)explanation;

/// The response finished without any answer text.
+ (NSError *)emptyAnswerError;

/// Replaces anything that looks like an Anthropic API key with "[key]".
+ (NSString *)stringByRemovingSecretsFromString:(NSString *)string;

@end

NS_ASSUME_NONNULL_END
