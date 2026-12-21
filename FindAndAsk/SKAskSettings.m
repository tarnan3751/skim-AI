//
//  SKAskSettings.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskSettings.h"
#import <Security/Security.h>

NSString * const SKAskModelKey = @"SKAskModel";
NSString * const SKAskContextTokenBudgetKey = @"SKAskContextTokenBudget";

NSNotificationName const SKAskAPIKeyDidChangeNotification = @"SKAskAPIKeyDidChangeNotification";

// The Keychain item: a generic password in the login keychain.
static NSString * const SKAskKeychainService = @"Skim Find and Ask";
static NSString * const SKAskKeychainAccount = @"Anthropic API Key";

static NSString * const SKAskDefaultModel = @"claude-sonnet-5-5";
static NSUInteger const SKAskDefaultContextTokenBudget = 12000;
static NSUInteger const SKAskMinimumContextTokenBudget = 2000;
static NSUInteger const SKAskMaximumContextTokenBudget = 100000;

// In-memory copy of the key, so the Keychain (and any access prompt it
// shows) is consulted once per launch. Main thread only.
static NSString *SKAskCachedAPIKey = nil;
static BOOL SKAskAPIKeyIsCached = NO;

@implementation SKAskSettings

#pragma mark API key

static NSMutableDictionary *SKAskKeychainQuery(void) {
    NSMutableDictionary *query = [NSMutableDictionary dictionary];
    [query setObject:(__bridge id)kSecClassGenericPassword forKey:(__bridge id)kSecClass];
    [query setObject:SKAskKeychainService forKey:(__bridge id)kSecAttrService];
    [query setObject:SKAskKeychainAccount forKey:(__bridge id)kSecAttrAccount];
    return query;
}

+ (NSString *)APIKey {
    if (SKAskAPIKeyIsCached)
        return SKAskCachedAPIKey;

    NSMutableDictionary *query = SKAskKeychainQuery();
    [query setObject:(__bridge id)kSecMatchLimitOne forKey:(__bridge id)kSecMatchLimit];
    [query setObject:(__bridge id)kCFBooleanTrue forKey:(__bridge id)kSecReturnData];

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);

    if (status == errSecSuccess) {
        NSData *data = (NSData *)CFBridgingRelease(result);
        NSString *key = nil;
        if ([data isKindOfClass:[NSData class]])
            key = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        SKAskCachedAPIKey = [key length] > 0 ? key : nil;
        SKAskAPIKeyIsCached = YES;
    } else {
        if (result)
            CFRelease(result);
        if (status == errSecItemNotFound) {
            SKAskCachedAPIKey = nil;
            SKAskAPIKeyIsCached = YES;
        }
        // Any other status (the user denied access, the keychain is
        // locked...) is not cached, so the next question tries again.
        // Nothing is logged: the status says nothing useful about the key.
    }
    return SKAskAPIKeyIsCached ? SKAskCachedAPIKey : nil;
}

+ (BOOL)hasAPIKey {
    if (SKAskAPIKeyIsCached)
        return [SKAskCachedAPIKey length] > 0;

    // Only asks whether the item exists. Reading an item's attributes does
    // not need access to its secret, so this cannot show a Keychain prompt;
    // the prompt, if any, comes when a question is actually asked.
    NSMutableDictionary *query = SKAskKeychainQuery();
    [query setObject:(__bridge id)kSecMatchLimitOne forKey:(__bridge id)kSecMatchLimit];
    [query setObject:(__bridge id)kCFBooleanTrue forKey:(__bridge id)kSecReturnAttributes];

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (result)
        CFRelease(result);
    return status == errSecSuccess;
}

+ (BOOL)removeKeychainItem {
    // On the file-based login keychain SecItemDelete may remove only one
    // matching item per call; loop (bounded) until none is left.
    NSInteger attempts = 0;
    OSStatus status;
    do {
        status = SecItemDelete((__bridge CFDictionaryRef)SKAskKeychainQuery());
    } while (status == errSecSuccess && ++attempts < 8);
    return status == errSecSuccess || status == errSecItemNotFound;
}

+ (BOOL)storeKeychainItemWithData:(NSData *)data {
    NSDictionary *attributes = @{(__bridge id)kSecValueData: data};
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)SKAskKeychainQuery(), (__bridge CFDictionaryRef)attributes);
    if (status == errSecItemNotFound) {
        NSMutableDictionary *item = SKAskKeychainQuery();
        [item setObject:data forKey:(__bridge id)kSecValueData];
        [item setObject:SKAskKeychainService forKey:(__bridge id)kSecAttrLabel];
        [item setObject:NSLocalizedString(@"Anthropic API key used by Skim's Find and Ask", @"Keychain item comment") forKey:(__bridge id)kSecAttrComment];
        status = SecItemAdd((__bridge CFDictionaryRef)item, NULL);
    }
    return status == errSecSuccess;
}

+ (void)postAPIKeyDidChange {
    void (^post)(void) = ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:SKAskAPIKeyDidChangeNotification object:nil];
    };
    if ([NSThread isMainThread])
        post();
    else
        dispatch_async(dispatch_get_main_queue(), post);
}

+ (BOOL)setAPIKey:(NSString *)key {
    NSString *trimmed = [key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL success;

    if ([trimmed length] == 0) {
        success = [self removeKeychainItem];
        if (success) {
            BOOL changed = SKAskAPIKeyIsCached == NO || SKAskCachedAPIKey != nil;
            SKAskCachedAPIKey = nil;
            SKAskAPIKeyIsCached = YES;
            if (changed)
                [self postAPIKeyDidChange];
        }
    } else {
        NSData *data = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        success = data != nil && [self storeKeychainItemWithData:data];
        if (success) {
            BOOL changed = SKAskAPIKeyIsCached == NO || [trimmed isEqualToString:SKAskCachedAPIKey] == NO;
            SKAskCachedAPIKey = [trimmed copy];
            SKAskAPIKeyIsCached = YES;
            if (changed)
                [self postAPIKeyDidChange];
        }
    }
    return success;
}

#pragma mark Model

+ (NSArray<NSString *> *)availableModels {
    return @[@"claude-sonnet-5-5", @"claude-haiku-5-5", @"claude-opus-5-5"];
}

+ (NSString *)displayNameForModel:(NSString *)model {
    if ([model isEqualToString:@"claude-sonnet-5-5"])
        return NSLocalizedString(@"Claude Sonnet 5.5", @"Find and Ask model name");
    if ([model isEqualToString:@"claude-haiku-5-5"])
        return NSLocalizedString(@"Claude Haiku 5.5", @"Find and Ask model name");
    if ([model isEqualToString:@"claude-opus-5-5"])
        return NSLocalizedString(@"Claude Opus 5.5", @"Find and Ask model name");
    return model ?: @"";
}

+ (NSString *)model {
    NSString *model = [[NSUserDefaults standardUserDefaults] stringForKey:SKAskModelKey];
    if (model && [[self availableModels] containsObject:model])
        return model;
    return SKAskDefaultModel;
}

+ (void)setModel:(NSString *)model {
    if (model && [[self availableModels] containsObject:model])
        [[NSUserDefaults standardUserDefaults] setObject:model forKey:SKAskModelKey];
    else
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKAskModelKey];
}

#pragma mark Context

+ (NSUInteger)contextTokenBudget {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:SKAskContextTokenBudgetKey];
    NSInteger budget = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
    if (budget <= 0)
        return SKAskDefaultContextTokenBudget;
    if ((NSUInteger)budget < SKAskMinimumContextTokenBudget)
        return SKAskMinimumContextTokenBudget;
    if ((NSUInteger)budget > SKAskMaximumContextTokenBudget)
        return SKAskMaximumContextTokenBudget;
    return (NSUInteger)budget;
}

@end
