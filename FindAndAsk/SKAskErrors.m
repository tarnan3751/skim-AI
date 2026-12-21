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
    return NSLocalizedString(@"Choose “Set API Key…” from the menu in the Find and Ask field and paste a key from the Claude Console (platform.claude.com). The key is stored in your Keychain and sent only to Anthropic.", @"Find and Ask error recovery suggestion");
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
                    suggestion:NSLocalizedString(@"It may be a scanned document. Run text recognition (OCR) on it in another application, then try again.", @"Find and Ask error recovery suggestion")
               underlyingError:nil];
}

+ (NSError *)cancelledError {
    return [self errorWithCode:SKAskErrorCancelled
                   description:NSLocalizedString(@"The question was cancelled.", @"Find and Ask error description")
                    suggestion:nil
               underlyingError:nil];
}

+ (NSError *)incompleteResponseError {
    return [self errorWithCode:SKAskErrorNetwork
                   description:NSLocalizedString(@"The connection to Anthropic ended before the answer was complete.", @"Find and Ask error description")
                    suggestion:NSLocalizedString(@"Ask again.", @"Find and Ask error recovery suggestion")
               underlyingError:nil];
}

+ (NSError *)refusalErrorWithExplanation:(NSString *)explanation {
    NSString *suggestion = NSLocalizedString(@"Try rephrasing the question, or choose another model from the menu in the Find and Ask field.", @"Find and Ask error recovery suggestion");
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
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (status > 0)
        [info setObject:[NSNumber numberWithInteger:status] forKey:SKAskHTTPStatusErrorKey];
    if ([type length] > 0)
        [info setObject:type forKey:SKAskAPIErrorTypeErrorKey];
    if ([requestID length] > 0)
        [info setObject:requestID forKey:SKAskRequestIDErrorKey];

    message = [message length] > 0 ? [self stringByRemovingSecretsFromString:message] : nil;

    SKAskErrorCode code;
    NSString *description, *suggestion = nil;

    if (status == 401 || [type isEqualToString:@"authentication_error"]) {
        code = SKAskErrorInvalidAPIKey;
        description = NSLocalizedString(@"Anthropic did not accept your API key.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"The key may be mistyped, revoked or expired. Choose “Set API Key…” from the menu in the Find and Ask field and paste a valid key from the Claude Console (platform.claude.com).", @"Find and Ask error recovery suggestion");
    } else if (status == 403 || [type isEqualToString:@"permission_error"]) {
        code = SKAskErrorInvalidAPIKey;
        description = NSLocalizedString(@"Your API key is not allowed to make this request.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Check the key’s organization and workspace settings in the Claude Console (platform.claude.com), choose another model, or set a different key with “Set API Key…”.", @"Find and Ask error recovery suggestion");
    } else if (status == 429 || [type isEqualToString:@"rate_limit_error"]) {
        code = SKAskErrorRateLimited;
        description = NSLocalizedString(@"Your Anthropic account has reached a rate or usage limit.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Wait a moment and ask again. If this keeps happening, check your limits in the Claude Console (platform.claude.com).", @"Find and Ask error recovery suggestion");
    } else if (status == 529 || [type isEqualToString:@"overloaded_error"]) {
        code = SKAskErrorOverloaded;
        description = NSLocalizedString(@"Claude is overloaded right now.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Wait a moment and ask again.", @"Find and Ask error recovery suggestion");
    } else if (status == 402 || [type isEqualToString:@"billing_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"There is a problem with the billing of your Anthropic account.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Check your payment details in the Claude Console (platform.claude.com).", @"Find and Ask error recovery suggestion");
    } else if (status == 413 || [type isEqualToString:@"request_too_large"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"The question and the passages sent with it were too large.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Ask a shorter question, or start a new conversation.", @"Find and Ask error recovery suggestion");
    } else if (status == 504 || [type isEqualToString:@"timeout_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"Anthropic took too long to answer.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Ask again in a moment.", @"Find and Ask error recovery suggestion");
    } else if (status >= 500 || [type isEqualToString:@"api_error"]) {
        code = SKAskErrorAPI;
        description = NSLocalizedString(@"Anthropic’s service ran into a problem.", @"Find and Ask error description");
        suggestion = NSLocalizedString(@"Ask again in a moment.", @"Find and Ask error recovery suggestion");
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

+ (NSError *)errorForHTTPStatus:(NSInteger)status body:(NSData *)body {
    NSString *type = nil, *message = nil, *requestID = nil;
    if ([body length] > 0) {
        id json = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
        if ([json isKindOfClass:[NSDictionary class]]) {
            id error = [json objectForKey:@"error"];
            if ([error isKindOfClass:[NSDictionary class]]) {
                type = SKAskStringValue([error objectForKey:@"type"]);
                message = SKAskStringValue([error objectForKey:@"message"]);
            }
            requestID = SKAskStringValue([json objectForKey:@"request_id"]);
        }
    }
    return [self errorForAPIErrorType:type message:message requestID:requestID HTTPStatus:status];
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
    if ([[error domain] isEqualToString:SKAskErrorDomain])
        return error;

    NSString *description = NSLocalizedString(@"Could not connect to Anthropic.", @"Find and Ask error description");
    NSString *suggestion = NSLocalizedString(@"Check your internet connection and ask again.", @"Find and Ask error recovery suggestion");

    if ([[error domain] isEqualToString:NSURLErrorDomain]) {
        switch ([error code]) {
            case NSURLErrorCancelled:
                return [self errorWithCode:SKAskErrorCancelled description:NSLocalizedString(@"The question was cancelled.", @"Find and Ask error description") suggestion:nil underlyingError:error];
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
                suggestion = NSLocalizedString(@"Check your internet connection, proxy and firewall settings, and ask again.", @"Find and Ask error recovery suggestion");
                break;
            case NSURLErrorSecureConnectionFailed:
            case NSURLErrorServerCertificateHasBadDate:
            case NSURLErrorServerCertificateUntrusted:
            case NSURLErrorServerCertificateHasUnknownRoot:
            case NSURLErrorServerCertificateNotYetValid:
            case NSURLErrorClientCertificateRejected:
                description = NSLocalizedString(@"A secure connection to Anthropic could not be made.", @"Find and Ask error description");
                suggestion = NSLocalizedString(@"Check your network, proxy and date and time settings, and ask again.", @"Find and Ask error recovery suggestion");
                break;
            default:
                break;
        }
    }
    return [self errorWithCode:SKAskErrorNetwork description:description suggestion:suggestion underlyingError:error];
}

@end
