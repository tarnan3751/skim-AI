//
//  SKAskRetryPolicy.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskRetryPolicy.h"
#import "SKAskErrors.h"

@implementation SKAskRetryPolicy

+ (NSUInteger)maximumRetries {
    return 2;
}

+ (NSTimeInterval)maximumRetryAfter {
    return 20.0;
}

+ (BOOL)isRetryableError:(NSError *)error {
    NSDictionary *info = [error userInfo];
    if ([[error domain] isEqualToString:SKAskErrorDomain] == NO)
        return NO;
    NSNumber *shouldRetry = [info objectForKey:SKAskShouldRetryErrorKey];
    NSInteger status = [[info objectForKey:SKAskHTTPStatusErrorKey] integerValue];
    NSString *type = [info objectForKey:SKAskAPIErrorTypeErrorKey];
    if (shouldRetry && [shouldRetry boolValue] == NO)
        return NO;

    switch ([error code]) {
        case SKAskErrorRateLimited:
            if ([[info objectForKey:SKAskAPIErrorCodeErrorKey] isEqual:@"enforced_spend_limit_reached"])
                return NO;
            return YES;
        case SKAskErrorOverloaded:
            return YES;
        case SKAskErrorAPI:
            if (status == 500 || status == 502 || status == 503 || status == 504)
                return YES;
            // a stream error event (no HTTP status) of a server-side kind
            if (status == 0 && ([type isEqual:@"api_error"] || [type isEqual:@"timeout_error"]))
                return YES;
            return NO;
        case SKAskErrorNetwork: {
            NSError *underlying = [info objectForKey:NSUnderlyingErrorKey];
            BOOL responseStarted = [info objectForKey:SKAskResponseStatusErrorKey] != nil;
            if (underlying == nil)
                return [type isEqual:@"incomplete_response"]; // not a captive portal page or an oversized event
            if ([[underlying domain] isEqualToString:NSURLErrorDomain] == NO)
                return NO;
            switch ([underlying code]) {
                case NSURLErrorNetworkConnectionLost:
                case NSURLErrorCannotConnectToHost:
                    return YES;
                case NSURLErrorTimedOut:
                    return responseStarted == NO;
                default:
                    return NO;
            }
        }
        default:
            return NO;
    }
}

+ (NSTimeInterval)delayBeforeRetry:(NSUInteger)retry afterError:(NSError *)error receivedText:(BOOL)receivedText jitter:(double)jitter {
    if (receivedText || retry == 0 || retry > [self maximumRetries] || error == nil)
        return -1.0;
    if ([self isRetryableError:error] == NO)
        return -1.0;
    NSNumber *retryAfter = [[error userInfo] objectForKey:SKAskRetryAfterErrorKey];
    if (retryAfter) {
        double seconds = [retryAfter doubleValue];
        if (seconds > [self maximumRetryAfter])
            return -1.0;
        return MAX(seconds, 0.0);
    }
    if (jitter < 0.0 || jitter >= 1.0)
        jitter = 0.0;
    // 1 s, 2 s (x 1 to 1.25 with jitter), within the SDKs' 0.5-8 s range
    double base = 1.0 * (double)(1 << MIN(retry - 1, (NSUInteger)3));
    return MIN(base * (1.0 + 0.25 * jitter), 8.0);
}

@end
