//
//  SKAskRetryPolicy.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// When a failed request is sent again automatically. Pure Foundation.
///
/// Follows https://platform.claude.com/docs/en/api/errors ("Retries"): obey
/// `x-should-retry`, wait as long as `retry-after` says, otherwise back off
/// exponentially (0.5 to 8 seconds there), with a retry limit.
///
/// Retried, at most `maximumRetries` times and only while no answer text has
/// reached the user:
///  - 429 rate limits, unless the API says it is the spend cap
///    (error_code "enforced_spend_limit_reached") or `retry-after` asks for
///    longer than `maximumRetryAfter`;
///  - 529 / `overloaded_error` (HTTP or a stream `error` event);
///  - HTTP 500, 502, 503, 504 and stream `api_error` / `timeout_error`;
///  - a connection that dropped or could not be made (lost connection,
///    cannot connect, a timeout before any response arrived, the response
///    ended before message_stop).
/// Never retried: cancellation, any other 4xx, `x-should-retry: false`,
/// offline, TLS and DNS failures, refusals, a timeout after the response
/// had started (the model was busy thinking; a retry would wait as long).
@interface SKAskRetryPolicy : NSObject

/// 2: three attempts in all, as the SDKs do.
+ (NSUInteger)maximumRetries;
/// 20 seconds. A longer `retry-after` is reported to the user instead.
+ (NSTimeInterval)maximumRetryAfter;

/// Seconds to wait before retry number `retry` (1 for the first retry) after
/// `error`, or a negative value when the error must not be retried.
/// `receivedText`: the user has already been shown part of this answer.
/// `jitter` in [0, 1) spreads the backoff (pass 0 in tests).
+ (NSTimeInterval)delayBeforeRetry:(NSUInteger)retry
                        afterError:(NSError *)error
                      receivedText:(BOOL)receivedText
                            jitter:(double)jitter;

@end

NS_ASSUME_NONNULL_END
