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
extern NSString * const SKAskAPIErrorCodeErrorKey;  // NSString, the API's error.details.error_code ("enforced_spend_limit_reached", ...)
extern NSString * const SKAskRetryAfterErrorKey;    // NSNumber (seconds), from a numeric `retry-after` header
extern NSString * const SKAskShouldRetryErrorKey;   // NSNumber (BOOL), from an `x-should-retry: true|false` header
/// On transport errors: NSNumber, the HTTP status of the response that had
/// already started when the connection failed (absent when no response had
/// arrived yet).
extern NSString * const SKAskResponseStatusErrorKey;
/// On every error the session sends to its delegate for a question:
/// NSNumber, the request of the question that failed, counted in tool rounds
/// done before it: 0 for the first request of a question, n for the request
/// that follows the n-th tool round (always 0 with SKAskReadingMode Passages
/// Only). Retries of a request keep its number. The API's own message is in
/// localizedDescription (or NSLocalizedFailureReasonErrorKey) and its error
/// type under SKAskAPIErrorTypeErrorKey, as for every API error.
extern NSString * const SKAskErrorToolRoundKey;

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
/// SKAskErrorNoText for a document that is locked with a password.
+ (NSError *)lockedDocumentError;
/// SKAskErrorNoText when the text could not be read at all (indexing failed).
+ (NSError *)unreadableDocumentErrorWithUnderlyingError:(nullable NSError *)error;
+ (NSError *)cancelledError;

/// A non-2xx HTTP response. `body` is the response body, normally the API's
/// JSON error object ({"type":"error","error":{"type":...,"message":...},
/// "request_id":...}), but anything (HTML from a proxy, nothing) is handled.
+ (NSError *)errorForHTTPStatus:(NSInteger)status body:(nullable NSData *)body;
/// The same, with the response headers (`retry-after`, `x-should-retry`,
/// `request-id`; names matched case-insensitively), recorded in userInfo.
+ (NSError *)errorForHTTPStatus:(NSInteger)status body:(nullable NSData *)body headers:(nullable NSDictionary *)headers;

/// A 200 response whose content type is not text/event-stream (a captive
/// portal or proxy page). `MIMEType` is only used for the failure reason.
+ (NSError *)unexpectedResponseErrorWithMIMEType:(nullable NSString *)MIMEType;

/// A single server-sent event larger than the client accepts.
+ (NSError *)oversizedEventError;

/// The value of header `name` in `headers`, matched case-insensitively.
+ (nullable NSString *)valueForHeader:(NSString *)name inHeaders:(nullable NSDictionary *)headers;

/// The JSON object of an SSE `error` event received after a 200 response
/// ({"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}).
/// nil or malformed payloads give a generic API error.
+ (NSError *)errorForStreamErrorPayload:(nullable NSDictionary *)payload;

/// An error from the URL loading system (or any other transport error).
/// NSURLErrorCancelled maps to SKAskErrorCancelled.
+ (NSError *)errorForTransportError:(NSError *)error;
/// The same, noting the HTTP status of a response that had already started
/// (pass 0 when none had); see SKAskResponseStatusErrorKey.
+ (NSError *)errorForTransportError:(NSError *)error responseStatus:(NSInteger)status;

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
