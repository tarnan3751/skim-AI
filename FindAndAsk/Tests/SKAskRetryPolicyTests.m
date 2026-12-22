//
//  SKAskRetryPolicyTests.m
//  Skim - Find and Ask
//

#import "SKAskTest.h"
#import "SKAskRetryPolicy.h"
#import "SKAskErrors.h"

static NSData *SKAskErrorBody(NSString *type, NSString *code) {
    NSMutableDictionary *error = [NSMutableDictionary dictionaryWithObjectsAndKeys:type, @"type", @"msg", @"message", nil];
    if (code)
        [error setObject:@{@"error_code": code} forKey:@"details"];
    return [NSJSONSerialization dataWithJSONObject:@{@"type": @"error", @"error": error, @"request_id": @"req_1"} options:0 error:NULL];
}

static NSTimeInterval SKAskDelay(NSUInteger retry, NSError *error, BOOL text) {
    return [SKAskRetryPolicy delayBeforeRetry:retry afterError:error receivedText:text jitter:0.0];
}

SKASK_TEST(retry_overloaded_and_rate_limited_before_text) {
    NSError *overloaded = [SKAskErrors errorForHTTPStatus:529 body:SKAskErrorBody(@"overloaded_error", nil) headers:nil];
    SKAskAssertEqualDouble(SKAskDelay(1, overloaded, NO), 1.0, 1e-9);
    SKAskAssertEqualDouble(SKAskDelay(2, overloaded, NO), 2.0, 1e-9);
    SKAskAssertTrue(SKAskDelay(3, overloaded, NO) < 0.0);   // limit
    SKAskAssertTrue(SKAskDelay(1, overloaded, YES) < 0.0);  // never after text
    SKAskAssertTrue(SKAskDelay(0, overloaded, NO) < 0.0);
    // jitter stays within bounds
    NSTimeInterval jittered = [SKAskRetryPolicy delayBeforeRetry:2 afterError:overloaded receivedText:NO jitter:0.99];
    SKAskAssertTrue(jittered >= 2.0 && jittered <= 2.5);

    NSError *limited = [SKAskErrors errorForHTTPStatus:429 body:SKAskErrorBody(@"rate_limit_error", nil) headers:@{@"Retry-After": @"3"}];
    SKAskAssertEqualDouble([[[limited userInfo] objectForKey:SKAskRetryAfterErrorKey] doubleValue], 3.0, 1e-9);
    SKAskAssertEqualDouble(SKAskDelay(1, limited, NO), 3.0, 1e-9);
    NSError *longWait = [SKAskErrors errorForHTTPStatus:429 body:SKAskErrorBody(@"rate_limit_error", nil) headers:@{@"retry-after": @"120"}];
    SKAskAssertTrue(SKAskDelay(1, longWait, NO) < 0.0);
    NSError *dateWait = [SKAskErrors errorForHTTPStatus:429 body:nil headers:@{@"retry-after": @"Wed, 21 Oct 2026 07:28:00 GMT"}];
    SKAskAssertNil([[dateWait userInfo] objectForKey:SKAskRetryAfterErrorKey]);
    SKAskAssertEqualDouble(SKAskDelay(1, dateWait, NO), 1.0, 1e-9);
}

SKASK_TEST(retry_never_for_spend_cap_should_retry_false_or_client_errors) {
    NSError *cap = [SKAskErrors errorForHTTPStatus:429 body:SKAskErrorBody(@"rate_limit_error", @"enforced_spend_limit_reached") headers:nil];
    SKAskAssertEqualObjects([[cap userInfo] objectForKey:SKAskAPIErrorCodeErrorKey], @"enforced_spend_limit_reached");
    SKAskAssertTrue([[cap localizedDescription] rangeOfString:@"spending limit"].location != NSNotFound);
    SKAskAssertTrue(SKAskDelay(1, cap, NO) < 0.0);
    NSError *noRetry = [SKAskErrors errorForHTTPStatus:500 body:SKAskErrorBody(@"api_error", nil) headers:@{@"X-Should-Retry": @"false"}];
    SKAskAssertTrue(SKAskDelay(1, noRetry, NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForHTTPStatus:500 body:SKAskErrorBody(@"api_error", nil) headers:nil], NO) > 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForHTTPStatus:503 body:nil headers:nil], NO) > 0.0);
    NSArray *statuses = @[@400, @401, @402, @403, @404, @408, @409, @413, @418];
    for (NSNumber *status in statuses)
        SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForHTTPStatus:[status integerValue] body:nil headers:@{@"x-should-retry": @"true"}], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors cancelledError], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors refusalErrorWithExplanation:nil], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors missingAPIKeyError], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors unexpectedResponseErrorWithMIMEType:@"text/html"], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors oversizedEventError], NO) < 0.0);
}

SKASK_TEST(retry_stream_error_events_and_transport_errors) {
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForStreamErrorPayload:@{@"type": @"error", @"error": @{@"type": @"overloaded_error", @"message": @"Overloaded"}}], NO) > 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForStreamErrorPayload:@{@"type": @"error", @"error": @{@"type": @"api_error", @"message": @"x"}}], NO) > 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForStreamErrorPayload:@{@"type": @"error", @"error": @{@"type": @"invalid_request_error", @"message": @"x"}}], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors incompleteResponseError], NO) > 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors incompleteResponseError], YES) < 0.0);

    NSError *lost = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNetworkConnectionLost userInfo:nil];
    NSError *timedOut = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    NSError *offline = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil];
    NSError *tls = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorSecureConnectionFailed userInfo:nil];
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForTransportError:lost responseStatus:200], NO) > 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForTransportError:timedOut], NO) > 0.0);
    // a timeout after the response started means a long silence (thinking): do not wait again
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForTransportError:timedOut responseStatus:200], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForTransportError:offline], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForTransportError:tls], NO) < 0.0);
    SKAskAssertTrue(SKAskDelay(1, [SKAskErrors errorForTransportError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]], NO) < 0.0);
}

SKASK_TEST(error_headers_and_long_messages) {
    NSString *longMessage = [@"" stringByPaddingToLength:2000 withString:@"word " startingAtIndex:0];
    NSData *body = [NSJSONSerialization dataWithJSONObject:@{@"type": @"error", @"error": @{@"type": @"invalid_request_error", @"message": longMessage}} options:0 error:NULL];
    NSError *error = [SKAskErrors errorForHTTPStatus:400 body:body headers:@{@"request-id": @"req_hdr"}];
    SKAskAssertTrue([[error localizedDescription] length] < 400);
    SKAskAssertEqualObjects([[error userInfo] objectForKey:SKAskRequestIDErrorKey], @"req_hdr");
    SKAskAssertEqualObjects([SKAskErrors valueForHeader:@"retry-after" inHeaders:@{@"RETRY-AFTER": @"5"}], @"5");
    SKAskAssertNil([SKAskErrors valueForHeader:@"retry-after" inHeaders:nil]);
    SKAskAssertEqualInt([[SKAskErrors errorForHTTPStatus:409 body:nil headers:nil] code], SKAskErrorAPI);
    SKAskAssertTrue([[[SKAskErrors errorForHTTPStatus:404 body:SKAskErrorBody(@"not_found_error", nil)] localizedRecoverySuggestion] rangeOfString:@"model"].location != NSNotFound);
}

SKASK_TEST(error_page_failed_code) {
    // the code the bar keys its short status text on: appended, earlier values unchanged
    SKAskAssertEqualInt(SKAskErrorMissingAPIKey, 1);
    SKAskAssertEqualInt(SKAskErrorCancelled, 8);
    SKAskAssertEqualInt(SKAskErrorPageFailed, 9);
    NSError *underlying = [NSError errorWithDomain:@"SKAskPageTypesetterErrorDomain" code:3 userInfo:nil];
    NSError *pageFailed = [SKAskErrors errorWithCode:SKAskErrorPageFailed description:@"The page “Tides” could not be made." suggestion:@"Ask again, perhaps for a simpler page." underlyingError:underlying];
    SKAskAssertEqualObjects([pageFailed domain], SKAskErrorDomain);
    SKAskAssertEqualInt([pageFailed code], SKAskErrorPageFailed);
    SKAskAssertEqualObjects([[pageFailed userInfo] objectForKey:NSUnderlyingErrorKey], underlying);
    SKAskAssertEqualObjects([pageFailed localizedRecoverySuggestion], @"Ask again, perhaps for a simpler page.");
    // typesetting is not a request: never retried
    SKAskAssertTrue(SKAskDelay(1, pageFailed, NO) < 0.0);
}
