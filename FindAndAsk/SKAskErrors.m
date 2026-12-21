//
//  SKAskErrors.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskErrors.h"

// Declared in SKAskSession.h. Defined here, in a pure Foundation file, so
// the command-line tests link without SKAskSession.m (which needs PDFKit).
NSErrorDomain const SKAskErrorDomain = @"SKAskErrorDomain";

NSString * const SKAskHTTPStatusErrorKey = @"SKAskHTTPStatus";
NSString * const SKAskAPIErrorTypeErrorKey = @"SKAskAPIErrorType";
NSString * const SKAskRequestIDErrorKey = @"SKAskRequestID";
NSString * const SKAskAPIErrorCodeErrorKey = @"SKAskAPIErrorCode";
NSString * const SKAskRetryAfterErrorKey = @"SKAskRetryAfter";
NSString * const SKAskShouldRetryErrorKey = @"SKAskShouldRetry";
NSString * const SKAskResponseStatusErrorKey = @"SKAskResponseStatus";
NSString * const SKAskErrorToolRoundKey = @"SKAskToolRound";

// Server messages are shown to the user; keep them to a readable size (and
// limit what an echoing proxy could put on screen).
static const NSUInteger SKAskMaximumServerMessageLength = 300;

@implementation SKAskErrors

+ (NSError *)errorWithCode:(SKAskErrorCode)code description:(NSString *)description suggestion:(NSString *)suggestion underlyingError:(NSError *)underlyingError {
    return [self errorWithCode:code description:description suggestion:suggestion underlyingError:underlyingError extraInfo:nil];
}

+ (NSError *)errorWithCode:(SKAskErrorCode)code description:(NSString *)description suggestion:(NSString *)suggestion underlyingError:(NSError *)underlyingError extraInfo:(NSDictionary *)extraInfo {
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    if (extraInfo)
        [userInfo addEntriesFromDictionary:extraInfo];
    [userInfo setObject:description ?: NSLocalizedString(@"Something went wrong while asking Claude.", @"Find and Ask error description") forKey:NSLocalizedDescriptionKey];
    if ([suggestion length] > 0)
        [userInfo setObject:suggestion forKey:NSLocalizedRecoverySuggestionErrorKey];
    if (underlyingError)
        [userInfo setObject:underlyingError forKey:NSUnderlyingErrorKey];
    return [NSError errorWithDomain:SKAskErrorDomain code:code userInfo:userInfo];
}

#pragma mark Fixed errors

+ (NSString *)setKeySuggestion {
    return NSLocalizedString(@"Choose Set API Key… from the Find and Ask options menu and paste a key from platform.claude.com.", @"Find and Ask error recovery suggestion");
}

+ (NSError *)missingAPIKeyError {
    return [self errorWithCode:SKAskErrorMissingAPIKey
                   description:NSLocalizedString(@"Find and Ask needs your Anthropic API key.", @"Find and Ask error description")
                    suggestion:[self setKeySuggestion]
               underlyingError:nil];
}

+ (NSError *)noTextError {
    return [self errorWithCode:SKAskErrorNoText
                   description:NSLocalizedString(@"This document has no text that Find and Ask can read.", @"Find and Ask error description")
                    suggestion:NSLocalizedString(@"It may be a scanned document. Run text recognition (OCR) on it in another app, then try again.", @"Find and Ask error recovery suggestion")
               underlyingError:nil];
}

+ (NSError *)lockedDocumentError {
    return [self errorWithCode:SKAskErrorNoText
                   description:NSLocalizedString(@"This document is locked.", @"Find and Ask error description")
                    suggestion:NSLocalizedString(@"Unlock it with its password, then ask again.", @"Find and Ask error recovery suggestion")
               underlyingError:nil];
}

+ (NSError *)unreadableDocumentErrorWithUnderlyingError:(NSError *)error {
    return [self errorWithCode:SKAskErrorNoText
                   description:NSLocalizedString(@"Find and Ask could not read the text of this document.", @"Find and Ask error description")
                    suggestion:nil
               underlyingError:error];
}

+ (NSError *)cancelledError {
    return [self errorWithCode:SKAskErrorCancelled
                   description:NSLocalizedString(@"The question was canceled.", @"Find and Ask error description")
                    suggestion:nil
               underlyingError:nil];
}

+ (NSError *)incompleteResponseError {
    return [self errorWithCode:SKAskErrorNetwork
                   description:NSLocalizedString(@"The connection to Anthropic ended before the answer was complete.", @"Find and Ask error description")
                    suggestion:NSLocalizedString(@"Ask again.", @"Find and Ask error recovery suggestion")
               underlyingError:nil
                     extraInfo:@{SKAskAPIErrorTypeErrorKey: @"incomplete_response"}];
}

+ (NSError *)refusalErrorWithExplanation:(NSString *)explanation {
    NSString *suggestion = NSLocalizedString(@"Try rephrasing the question, or choose another model from the Find and Ask options menu.", @"Find and Ask error recovery suggestion");
    if ([explanation length] > 0)
        suggestion = [NSString stringWithFormat:@"%@ %@", [self stringByRemovingSecretsFromString:explanation], suggestion];
    return [self errorWithCode:SKAskErrorAPI
                   description:NSLocalizedString(@"Claude declined to answer this question.", @"Find and Ask error description")
                    suggestion:suggestion
               underlyingError:nil
                     extraInfo:@{SKAskAPIErrorTypeErrorKey: @"refusal"}];
}

+ (NSError *)emptyAnswerError {
    return [self errorWithCode:SKAskErrorAPI
                   description:NSLocalizedString(@"Claude returned an empty answer.", @"Find and Ask error description")
                    suggestion:NSLocalizedString(@"Ask again, perhaps in other words.", @"Find and Ask error recovery suggestion")
               underlyingError:nil];
}

#pragma mark API errors

+ (NSString *)stringByRemovingSecretsFromString:(NSString *)string {
    if (string == nil)
        return @"";
    NSRange found = [string rangeOfString:@"sk-ant-" options:NSLiteralSearch];
    if (found.location == NSNotFound)
        return string;
    NSMutableString *result = [string mutableCopy];
    NSCharacterSet *keyChars = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"];
    while (found.location != NSNotFound) {
        NSUInteger end = NSMaxRange(found);
        while (end < [result length] && [keyChars characterIsMember:[result characterAtIndex:end]])
            end++;
        [result replaceCharactersInRange:NSMakeRange(found.location, end - found.location) withString:@"[key]"];
        NSUInteger next = found.location + 5;
        found = [result rangeOfString:@"sk-ant-" options:NSLiteralSearch range:NSMakeRange(next, [result length] - next)];
    }
    return result;
}

static NSString *SKAskStringValue(id value) {
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : nil;
}

+ (NSError *)errorForAPIErrorType:(NSString *)type message:(NSString *)message requestID:(NSString *)requestID HTTPStatus:(NSInteger)status {
    return [self errorForAPIErrorType:type errorCode:nil message:message requestID:requestID HTTPStatus:status extraInfo:nil];
}

+ (NSError *)errorForAPIErrorType:(NSString *)type errorCode:(NSString *)errorCode message:(NSString *)message requestID:(NSString *)requestID HTTPStatus:(NSInteger)status extraInfo:(NSDictionary *)extraInfo {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (extraInfo)
        [info addEntriesFromDictionary:extraInfo];
    if ([errorCode length] > 0)
        [info setObject:errorCode forKey:SKAskAPIErrorCodeErrorKey];
    if (status > 0)
        [info setObject:[NSNumber numberWithInteger:status] forKey:SKAskHTTPStatusErrorKey];
    if ([type length] > 0)
        [info setObject:type forKey:SKAskAPIErrorTypeErrorKey];
    if ([requestID length] > 0)
        [info setObject:requestID forKey:SKAskRequestIDErrorKey];

    message = [message length] > 0 ? [self stringByRemovingSecretsFromString:message] : nil;
    if ([message length] > SKAskMaximumServerMessageLength) {
        NSRange keep = [message rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, SKAskMaximumServerMessageLength)];
        message = [[message substringWithRange:keep] stringByAppendingString:@"\u2026"];
    }

    SKAskErrorCode code;
    NSString *description, *suggestion = nil;

    if (status == 401 || [type isEqualToString:@"authentication_error"]) {
        code = SKAskErrorInvalidAPIKey;
        description = NSLocalizedString(@"Anthropic did not accept your API key.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"The key may be mistyped, revoked, or expired. Choose Set API Key… from the Find and Ask options menu and paste a valid key from platform.claude.com.", @"Find and Ask error recovery suggestion");
    } else if (status == 403 || [type isEqualToString:@"permission_error"]) {
        code = SKAskErrorInvalidAPIKey;
        description = NSLocalizedString(@"Your API key is not allowed to make this request.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Check the key’s workspace settings at platform.claude.com, choose another model, or set a different key.", @"Find and Ask error recovery suggestion");
    } else if ([errorCode isEqualToString:@"enforced_spend_limit_reached"]) {
        // a spend cap keeps failing until access resumes: waiting does not help
        code = SKAskErrorRateLimited;
        description = NSLocalizedString(@"Your Anthropic account has reached its spending limit.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Raise the limit at platform.claude.com, or wait for it to reset.", @"Find and Ask error recovery suggestion");
    } else if (status == 429 || [type isEqualToString:@"rate_limit_error"]) {
        code = SKAskErrorRateLimited;
        description = NSLocalizedString(@"Your Anthropic account has reached a rate or usage limit.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Wait a moment and ask again. If this keeps happening, check your limits at platform.claude.com.", @"Find and Ask error recovery suggestion");
    } else if (status == 529 || [type isEqualToString:@"overloaded_error"]) {
        code = SKAskErrorOverloaded;
        description = NSLocalizedString(@"Claude is overloaded right now.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Wait a moment and ask again.", @"Find and Ask error recovery suggestion");
    } else if (status == 402 || [type isEqualToString:@"billing_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"There is a problem with your Anthropic account’s billing.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Check your payment details at platform.claude.com.", @"Find and Ask error recovery suggestion");
    } else if (status == 413 || [type isEqualToString:@"request_too_large"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"The question and the passages sent with it were too large.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Ask a shorter question, or start a new conversation.", @"Find and Ask error recovery suggestion");
    } else if (status == 404 || [type isEqualToString:@"not_found_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"The chosen Claude model is not available to your API key.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Choose another model from the Find and Ask options menu.", @"Find and Ask error recovery suggestion");
    } else if (status == 504 || status == 408 || [type isEqualToString:@"timeout_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"Anthropic took too long to answer.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Ask again in a moment.", @"Find and Ask error recovery suggestion");
    } else if (status >= 500 || [type isEqualToString:@"api_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"Anthropic’s service ran into a problem.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Ask again in a moment.", @"Find and Ask error recovery suggestion");
    } else if (status == 409 || [type isEqualToString:@"conflict_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"Anthropic could not handle the question right now.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Ask again.", @"Find and Ask error recovery suggestion");
    } else if (message) {
        // invalid_request_error, not_found_error and anything new: the
        // server's own message is the most useful thing to show.
        code = SKAskErrorAPI;
        description = [NSString stringWithFormat:NSLocalizedString(@"Claude could not answer: %@", @"Find and Ask error description, argument is the server's error message"), message];
    } else if (status > 0) {
        code = SKAskErrorAPI;
        description = [NSString stringWithFormat:NSLocalizedString(@"Claude could not answer (HTTP error %ld).", @"Find and Ask error description, argument is an HTTP status code"), (long)status];
    } else {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"Claude could not answer because of an unexpected error.", @"Find and Ask error description");
    }

    // Keep the server's wording around for the curious (it is not shown by
    // default), unless it is already the description.
    if (message && [description rangeOfString:message options:NSLiteralSearch].location == NSNotFound)
        [info setObject:message forKey:NSLocalizedFailureReasonErrorKey];

    return [self errorWithCode:code description:description suggestion:suggestion underlyingError:nil extraInfo:info];
}

+ (NSString *)valueForHeader:(NSString *)name inHeaders:(NSDictionary *)headers {
    for (id key in headers) {
        if ([key isKindOfClass:[NSString class]] && [(NSString *)key caseInsensitiveCompare:name] == NSOrderedSame) {
            id value = [headers objectForKey:key];
            return [value isKindOfClass:[NSString class]] ? value : ([value respondsToSelector:@selector(stringValue)] ? [value stringValue] : nil);
        }
    }
    return nil;
}

+ (NSError *)errorForHTTPStatus:(NSInteger)status body:(NSData *)body {
    return [self errorForHTTPStatus:status body:body headers:nil];
}

+ (NSError *)errorForHTTPStatus:(NSInteger)status body:(NSData *)body headers:(NSDictionary *)headers {
    NSString *type = nil, *message = nil, *requestID = nil, *errorCode = nil;
    NSMutableDictionary *extra = [NSMutableDictionary dictionary];
    if ([body length] > 0) {
        id json = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
        if ([json isKindOfClass:[NSDictionary class]]) {
            id error = [json objectForKey:@"error"];
            if ([error isKindOfClass:[NSDictionary class]]) {
                type = SKAskStringValue([error objectForKey:@"type"]);
                message = SKAskStringValue([error objectForKey:@"message"]);
                id details = [error objectForKey:@"details"];
                if ([details isKindOfClass:[NSDictionary class]])
                    errorCode = SKAskStringValue([details objectForKey:@"error_code"]);
            }
            requestID = SKAskStringValue([json objectForKey:@"request_id"]);
        }
    }
    if (requestID == nil)
        requestID = [self valueForHeader:@"request-id" inHeaders:headers];
    // retry-after: delay-seconds (an HTTP-date is ignored; the caller backs off instead)
    NSString *retryAfter = [[self valueForHeader:@"retry-after" inHeaders:headers] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if ([retryAfter length] > 0 && [retryAfter rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789."] invertedSet]].location == NSNotFound) {
        double seconds = [retryAfter doubleValue];
        if (seconds >= 0.0 && seconds < 86400.0)
            [extra setObject:[NSNumber numberWithDouble:seconds] forKey:SKAskRetryAfterErrorKey];
    }
    NSString *shouldRetry = [[self valueForHeader:@"x-should-retry" inHeaders:headers] lowercaseString];
    if ([shouldRetry isEqualToString:@"true"])
        [extra setObject:@YES forKey:SKAskShouldRetryErrorKey];
    else if ([shouldRetry isEqualToString:@"false"])
        [extra setObject:@NO forKey:SKAskShouldRetryErrorKey];
    return [self errorForAPIErrorType:type errorCode:errorCode message:message requestID:requestID HTTPStatus:status extraInfo:extra];
}

+ (NSError *)unexpectedResponseErrorWithMIMEType:(NSString *)MIMEType {
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:@"unexpected_response" forKey:SKAskAPIErrorTypeErrorKey];
    if ([MIMEType length] > 0)
        [info setObject:[NSString stringWithFormat:@"Content-Type %@", MIMEType] forKey:NSLocalizedFailureReasonErrorKey];
    return [self errorWithCode:SKAskErrorNetwork
                   description:NSLocalizedString(@"Something on your network answered instead of Anthropic.", @"Find and Ask error description")
                    suggestion:NSLocalizedString(@"If you’re on a public Wi‑Fi network, sign in to it in your browser. Otherwise, check your proxy settings, then ask again.", @"Find and Ask error recovery suggestion")
               underlyingError:nil
                     extraInfo:info];
}

+ (NSError *)oversizedEventError {
    return [self errorWithCode:SKAskErrorNetwork
                   description:NSLocalizedString(@"Anthropic sent a response Find and Ask could not read.", @"Find and Ask error description")
                    suggestion:NSLocalizedString(@"Ask again.", @"Find and Ask error recovery suggestion")
               underlyingError:nil
                     extraInfo:@{SKAskAPIErrorTypeErrorKey: @"oversized_event"}];
}

+ (NSError *)errorForStreamErrorPayload:(NSDictionary *)payload {
    NSString *type = nil, *message = nil, *requestID = nil;
    if ([payload isKindOfClass:[NSDictionary class]]) {
        id error = [payload objectForKey:@"error"];
        if ([error isKindOfClass:[NSDictionary class]]) {
            type = SKAskStringValue([error objectForKey:@"type"]);
            message = SKAskStringValue([error objectForKey:@"message"]);
        }
        requestID = SKAskStringValue([payload objectForKey:@"request_id"]);
    }
    return [self errorForAPIErrorType:type message:message requestID:requestID HTTPStatus:0];
}

#pragma mark Transport errors

+ (NSError *)errorForTransportError:(NSError *)error {
    return [self errorForTransportError:error responseStatus:0];
}

+ (NSError *)errorForTransportError:(NSError *)error responseStatus:(NSInteger)status {
    if ([[error domain] isEqualToString:SKAskErrorDomain])
        return error;
    NSDictionary *extra = status > 0 ? @{SKAskResponseStatusErrorKey: [NSNumber numberWithInteger:status]} : nil;

    NSString *description = NSLocalizedString(@"Could not connect to Anthropic.", @"Find and Ask error description");
    NSString *suggestion = NSLocalizedString(@"Check your internet connection and ask again.", @"Find and Ask error recovery suggestion");

    if ([[error domain] isEqualToString:NSURLErrorDomain]) {
        switch ([error code]) {
            case NSURLErrorCancelled:
                return [self errorWithCode:SKAskErrorCancelled description:NSLocalizedString(@"The question was canceled.", @"Find and Ask error description") suggestion:nil underlyingError:error];
            case NSURLErrorNotConnectedToInternet:
                description = NSLocalizedString(@"You appear to be offline.", @"Find and Ask error description");
                suggestion = NSLocalizedString(@"Connect to the internet and ask again.", @"Find and Ask error recovery suggestion");
                break;
            case NSURLErrorTimedOut:
                description = NSLocalizedString(@"The connection to Anthropic timed out.", @"Find and Ask error description");
                suggestion = NSLocalizedString(@"Check your internet connection and ask again.", @"Find and Ask error recovery suggestion");
                break;
            case NSURLErrorNetworkConnectionLost:
                description = NSLocalizedString(@"The connection to Anthropic was lost.", @"Find and Ask error description");
                suggestion = NSLocalizedString(@"Ask again.", @"Find and Ask error recovery suggestion");
                break;
            case NSURLErrorCannotFindHost:
            case NSURLErrorDNSLookupFailed:
            case NSURLErrorCannotConnectToHost:
                description = NSLocalizedString(@"Could not reach Anthropic’s servers.", @"Find and Ask error description");
                suggestion = NSLocalizedString(@"Check your internet connection, proxy, and firewall settings, and ask again.", @"Find and Ask error recovery suggestion");
                break;
            case NSURLErrorSecureConnectionFailed:
            case NSURLErrorServerCertificateHasBadDate:
            case NSURLErrorServerCertificateUntrusted:
            case NSURLErrorServerCertificateHasUnknownRoot:
            case NSURLErrorServerCertificateNotYetValid:
            case NSURLErrorClientCertificateRejected:
                description = NSLocalizedString(@"A secure connection to Anthropic could not be made.", @"Find and Ask error description");
                suggestion = NSLocalizedString(@"Check your network, proxy, and date and time settings, and ask again.", @"Find and Ask error recovery suggestion");
                break;
            default:
                break;
        }
    }
    return [self errorWithCode:SKAskErrorNetwork description:description suggestion:suggestion underlyingError:error extraInfo:extra];
}

@end
