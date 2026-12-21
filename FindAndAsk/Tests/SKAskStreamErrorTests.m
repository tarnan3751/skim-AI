//
//  SKAskStreamErrorTests.m
//  Skim - Find and Ask
//
//  Error mapping (SKAskErrors): HTTP error bodies, stream error events,
//  transport errors. Bodies follow api/errors on platform.claude.com.
//

#import "SKAskTest.h"
#import "SKAskErrors.h"

static NSData *SKAskErrorBody(NSString *type, NSString *message) {
    NSDictionary *json = @{@"type": @"error",
                           @"error": @{@"type": type, @"message": message},
                           @"request_id": @"req_011CSHoEeqs5C35K2UUqR7Fy"};
    return [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
}

SKASK_TEST(error_http_statuses_map_to_codes) {
    struct { NSInteger status; const char *type; SKAskErrorCode code; } cases[] = {
        {401, "authentication_error", SKAskErrorInvalidAPIKey},
        {403, "permission_error", SKAskErrorInvalidAPIKey},
        {429, "rate_limit_error", SKAskErrorRateLimited},
        {529, "overloaded_error", SKAskErrorOverloaded},
        {400, "invalid_request_error", SKAskErrorAPI},
        {402, "billing_error", SKAskErrorAPI},
        {404, "not_found_error", SKAskErrorAPI},
        {413, "request_too_large", SKAskErrorAPI},
        {500, "api_error", SKAskErrorAPI},
        {504, "timeout_error", SKAskErrorAPI},
    };
    NSUInteger i;
    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        NSError *error = [SKAskErrors errorForHTTPStatus:cases[i].status body:SKAskErrorBody([NSString stringWithUTF8String:cases[i].type], @"Something specific.")];
        SKAskAssertEqualObjects([error domain], SKAskErrorDomain);
        SKAskAssertEqualInt([error code], cases[i].code);
        SKAskAssertTrue([[error localizedDescription] length] > 0);
        SKAskAssertEqualObjects([[error userInfo] objectForKey:SKAskHTTPStatusErrorKey], [NSNumber numberWithInteger:cases[i].status]);
        SKAskAssertEqualObjects([[error userInfo] objectForKey:SKAskRequestIDErrorKey], @"req_011CSHoEeqs5C35K2UUqR7Fy");
    }
}

SKASK_TEST(error_invalid_key_tells_user_what_to_do) {
    NSError *error = [SKAskErrors errorForHTTPStatus:401 body:SKAskErrorBody(@"authentication_error", @"invalid x-api-key")];
    SKAskAssertTrue([[error localizedRecoverySuggestion] rangeOfString:@"Set API Key"].location != NSNotFound);
    NSError *missing = [SKAskErrors missingAPIKeyError];
    SKAskAssertEqualInt([missing code], SKAskErrorMissingAPIKey);
    SKAskAssertTrue([[missing localizedRecoverySuggestion] rangeOfString:@"Set API Key"].location != NSNotFound);
    // the menu the user can actually see, and one domain everywhere
    SKAskAssertEqualObjects([missing localizedRecoverySuggestion], @"Choose Set API Key\u2026 from the Find and Ask options menu and paste a key from platform.claude.com.");
    SKAskAssertTrue([[error localizedRecoverySuggestion] rangeOfString:@"Find and Ask options menu"].location != NSNotFound);
    for (NSNumber *status in @[@401, @402, @403, @404, @429, @529, @500])
        SKAskAssertTrue([[[SKAskErrors errorForHTTPStatus:[status integerValue] body:nil] localizedRecoverySuggestion] rangeOfString:@"Claude Console"].location == NSNotFound);
    SKAskAssertEqualObjects([[SKAskErrors cancelledError] localizedDescription], @"The question was canceled.");
}

SKASK_TEST(error_invalid_request_shows_server_message) {
    NSError *error = [SKAskErrors errorForHTTPStatus:400 body:SKAskErrorBody(@"invalid_request_error", @"messages: text content blocks must be non-empty")];
    SKAskAssertEqualInt([error code], SKAskErrorAPI);
    SKAskAssertTrue([[error localizedDescription] rangeOfString:@"text content blocks must be non-empty"].location != NSNotFound);
    SKAskAssertEqualObjects([[error userInfo] objectForKey:SKAskAPIErrorTypeErrorKey], @"invalid_request_error");
}

SKASK_TEST(error_non_json_and_empty_bodies) {
    NSData *html = [@"<html><body>413 Request Entity Too Large</body></html>" dataUsingEncoding:NSUTF8StringEncoding];
    NSError *error = [SKAskErrors errorForHTTPStatus:413 body:html];
    SKAskAssertEqualInt([error code], SKAskErrorAPI);
    SKAskAssertTrue([[error localizedDescription] length] > 0);
    error = [SKAskErrors errorForHTTPStatus:418 body:nil];
    SKAskAssertEqualInt([error code], SKAskErrorAPI);
    SKAskAssertTrue([[error localizedDescription] rangeOfString:@"418"].location != NSNotFound);
    error = [SKAskErrors errorForHTTPStatus:529 body:[NSData data]];
    SKAskAssertEqualInt([error code], SKAskErrorOverloaded);
}

SKASK_TEST(error_messages_never_contain_a_key) {
    NSString *key = @"sk-ant-api03-AbCdEf_0123456789-xyz";
    NSError *error = [SKAskErrors errorForHTTPStatus:400 body:SKAskErrorBody(@"invalid_request_error", [NSString stringWithFormat:@"bad key %@ here and %@", key, key])];
    NSString *everything = [NSString stringWithFormat:@"%@ %@ %@", [error localizedDescription], [error localizedFailureReason], [error localizedRecoverySuggestion]];
    SKAskAssertTrue([everything rangeOfString:@"sk-ant-"].location == NSNotFound);
    SKAskAssertTrue([everything rangeOfString:@"AbCdEf"].location == NSNotFound);
    SKAskAssertEqualObjects([SKAskErrors stringByRemovingSecretsFromString:@"x sk-ant-abc_1-2 y"], @"x [key] y");
}

SKASK_TEST(error_stream_payloads) {
    NSError *overloaded = [SKAskErrors errorForStreamErrorPayload:@{@"type": @"error", @"error": @{@"type": @"overloaded_error", @"message": @"Overloaded"}}];
    SKAskAssertEqualInt([overloaded code], SKAskErrorOverloaded);
    NSError *rate = [SKAskErrors errorForStreamErrorPayload:@{@"type": @"error", @"error": @{@"type": @"rate_limit_error", @"message": @"Slow down"}}];
    SKAskAssertEqualInt([rate code], SKAskErrorRateLimited);
    NSError *api = [SKAskErrors errorForStreamErrorPayload:@{@"type": @"error", @"error": @{@"type": @"api_error", @"message": @"Internal"}}];
    SKAskAssertEqualInt([api code], SKAskErrorAPI);
    NSError *unknown = [SKAskErrors errorForStreamErrorPayload:nil];
    SKAskAssertEqualInt([unknown code], SKAskErrorAPI);
    SKAskAssertTrue([[unknown localizedDescription] length] > 0);
}

SKASK_TEST(error_transport_errors) {
    NSError *offline = [SKAskErrors errorForTransportError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet userInfo:nil]];
    SKAskAssertEqualInt([offline code], SKAskErrorNetwork);
    SKAskAssertNotNil([[offline userInfo] objectForKey:NSUnderlyingErrorKey]);
    NSError *timeout = [SKAskErrors errorForTransportError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]];
    SKAskAssertEqualInt([timeout code], SKAskErrorNetwork);
    SKAskAssertFalse([[timeout localizedDescription] isEqualToString:[offline localizedDescription]]);
    NSError *cancelled = [SKAskErrors errorForTransportError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]];
    SKAskAssertEqualInt([cancelled code], SKAskErrorCancelled);
    NSError *posix = [SKAskErrors errorForTransportError:[NSError errorWithDomain:NSPOSIXErrorDomain code:54 userInfo:nil]];
    SKAskAssertEqualInt([posix code], SKAskErrorNetwork);
    NSError *already = [SKAskErrors missingAPIKeyError];
    SKAskAssertTrue([SKAskErrors errorForTransportError:already] == already);
}
