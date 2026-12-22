//
//  SKAskSettings.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskSettings.h"
#import <Security/Security.h>
#include <math.h>

NSString * const SKAskModelKey = @"SKAskModel";
NSString * const SKAskContextTokenBudgetKey = @"SKAskContextTokenBudget";
NSString * const SKAskTestEndpointKey = @"SKAskTestEndpoint";
NSString * const SKAskPageImagesModeKey = @"SKAskPageImagesMode";
NSString * const SKAskWorkPagesModeKey = @"SKAskWorkPagesMode";
NSString * const SKAskReadingModeKey = @"SKAskReadingMode";
NSString * const SKAskPagesPlacementKey = @"SKAskPagesPlacement";
NSString * const SKAskAnswerHeightFractionKey = @"SKAskAnswerHeightFraction";
const double SKAskDefaultAnswerHeightFraction = 0.18;
// The real limits are in points, where the panel is laid out
// (-[SKFindAskController minimumAnswerHeight] and -maximumAnswerHeight): the
// handle's own height, and the whole area under the strip. These only keep a
// saved value sane, and include every value the earlier 0.08...0.70 range
// could have saved. The minimum must stay above 0 (0 means "the default")
// and small enough that the fraction of a panel dragged down to its handle
// (6 pt) is saved as it is in any window: at 0.01 a content area taller than
// 650 pt would have turned 6 pt into 0.01 x its height on mouse-up.
const double SKAskMinimumAnswerHeightFraction = 0.0005;
const double SKAskMaximumAnswerHeightFraction = 1.0;

// Sent instead of the user's key while the self-test endpoint is in use.
static NSString * const SKAskTestAPIKey = @"skask-self-test-key";
static NSString * const SKAskOfficialEndpoint = @"https://api.anthropic.com/v1/messages";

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
// The live check's key from the environment (see
// +useInMemoryAPIKeyForLiveCheck:): memory only, this process only.
static NSString *SKAskLiveCheckAPIKey = nil;

@implementation SKAskSettings

#pragma mark Endpoint

// Only a launch argument counts (not a stored default), and only plain http to
// this machine, so the override cannot be planted or point anywhere else.
+ (NSURL *)testEndpointURL {
    static NSURL *testURL = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *arguments = [[NSUserDefaults standardUserDefaults] volatileDomainForName:NSArgumentDomain];
        id value = [arguments objectForKey:SKAskTestEndpointKey];
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length] > 0) {
            NSURL *url = [NSURL URLWithString:(NSString *)value];
            NSString *scheme = [[url scheme] lowercaseString];
            NSString *host = [[url host] lowercaseString];
            if ([scheme isEqualToString:@"http"] && ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"]))
                testURL = url;
        }
    });
    return testURL;
}

+ (BOOL)isUsingTestEndpoint {
    return [self testEndpointURL] != nil;
}

+ (BOOL)useInMemoryAPIKeyForLiveCheck:(NSString *)key {
    // Both flags must be launch arguments (a stored default does not count),
    // and never together with the replay server.
    NSDictionary *arguments = [[NSUserDefaults standardUserDefaults] volatileDomainForName:NSArgumentDomain];
    id liveCheck = [arguments objectForKey:@"SKAskLiveCheck"];
    id fromEnvironment = [arguments objectForKey:@"SKAskLiveCheckKeyFromEnvironment"];
    BOOL allowed = [liveCheck respondsToSelector:@selector(boolValue)] && [liveCheck boolValue]
        && [fromEnvironment respondsToSelector:@selector(boolValue)] && [fromEnvironment boolValue]
        && [self isUsingTestEndpoint] == NO && [arguments objectForKey:SKAskTestEndpointKey] == nil;
    if (allowed == NO || [key length] == 0)
        return NO;
    SKAskLiveCheckAPIKey = [key copy];
    return YES;
}

+ (NSURL *)messagesEndpointURL {
    return [self testEndpointURL] ?: [NSURL URLWithString:SKAskOfficialEndpoint];
}

#pragma mark API key

static NSMutableDictionary *SKAskKeychainQuery(void) {
    NSMutableDictionary *query = [NSMutableDictionary dictionary];
    [query setObject:(__bridge id)kSecClassGenericPassword forKey:(__bridge id)kSecClass];
    [query setObject:SKAskKeychainService forKey:(__bridge id)kSecAttrService];
    [query setObject:SKAskKeychainAccount forKey:(__bridge id)kSecAttrAccount];
    return query;
}

+ (NSString *)APIKey {
    if ([self isUsingTestEndpoint])
        return SKAskTestAPIKey;
    if (SKAskLiveCheckAPIKey)
        return SKAskLiveCheckAPIKey;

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
    if ([self isUsingTestEndpoint] || SKAskLiveCheckAPIKey)
        return YES;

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
        [item setObject:NSLocalizedString(@"Anthropic API key used by Skim’s Find and Ask", @"Keychain item comment") forKey:(__bridge id)kSecAttrComment];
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
    // A key pasted from a wrapped line or a password manager can carry
    // spaces, line breaks or control characters anywhere; none belongs to a
    // key, and any of them would make the x-api-key header invalid.
    NSMutableCharacterSet *junk = [[NSCharacterSet whitespaceAndNewlineCharacterSet] mutableCopy];
    [junk formUnionWithCharacterSet:[NSCharacterSet controlCharacterSet]];
    NSString *trimmed = [[key componentsSeparatedByCharactersInSet:junk] componentsJoinedByString:@""];
    BOOL success;

    // The live check's in-memory key is never written anywhere.
    if (SKAskLiveCheckAPIKey)
        return NO;

    // The self-test never touches the Keychain: the user's stored key is
    // neither replaced nor removed.
    if ([self isUsingTestEndpoint]) {
        [self postAPIKeyDidChange];
        return YES;
    }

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

#pragma mark Page images

+ (SKAskPageImagesMode)pageImagesMode {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:SKAskPageImagesModeKey];
    NSInteger mode = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : SKAskPageImagesModeAutomatic;
    if (mode == SKAskPageImagesModeAlways || mode == SKAskPageImagesModeNever)
        return (SKAskPageImagesMode)mode;
    return SKAskPageImagesModeAutomatic;
}

+ (void)setPageImagesMode:(SKAskPageImagesMode)mode {
    if (mode == SKAskPageImagesModeAlways || mode == SKAskPageImagesModeNever)
        [[NSUserDefaults standardUserDefaults] setObject:[NSNumber numberWithInteger:mode] forKey:SKAskPageImagesModeKey];
    else
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKAskPageImagesModeKey];
}

#pragma mark Reading

+ (SKAskReadingMode)readingMode {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:SKAskReadingModeKey];
    NSInteger mode = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : SKAskReadingModeMoreWhenNeeded;
    return mode == SKAskReadingModePassagesOnly ? SKAskReadingModePassagesOnly : SKAskReadingModeMoreWhenNeeded;
}

+ (void)setReadingMode:(SKAskReadingMode)mode {
    if (mode == SKAskReadingModePassagesOnly)
        [[NSUserDefaults standardUserDefaults] setObject:[NSNumber numberWithInteger:mode] forKey:SKAskReadingModeKey];
    else
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKAskReadingModeKey];
}

#pragma mark Work pages

+ (SKAskWorkPagesMode)workPagesMode {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:SKAskWorkPagesModeKey];
    NSInteger mode = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : SKAskWorkPagesModeAutomatic;
    if (mode == SKAskWorkPagesModeWhenAsked || mode == SKAskWorkPagesModeOff || mode == SKAskWorkPagesModePagesOnly)
        return (SKAskWorkPagesMode)mode;
    return SKAskWorkPagesModeAutomatic;
}

+ (void)setWorkPagesMode:(SKAskWorkPagesMode)mode {
    if (mode == SKAskWorkPagesModeWhenAsked || mode == SKAskWorkPagesModeOff || mode == SKAskWorkPagesModePagesOnly)
        [[NSUserDefaults standardUserDefaults] setObject:[NSNumber numberWithInteger:mode] forKey:SKAskWorkPagesModeKey];
    else
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKAskWorkPagesModeKey];
}

#pragma mark Pages placement

+ (SKAskPagesPlacement)pagesPlacement {
    return SKAskPagesPlacementForDefaultsValue([[NSUserDefaults standardUserDefaults] objectForKey:SKAskPagesPlacementKey]);
}

+ (void)setPagesPlacement:(SKAskPagesPlacement)placement {
    if (placement == SKAskPagesPlacementAfterLastPage)
        [[NSUserDefaults standardUserDefaults] setObject:[NSNumber numberWithInteger:placement] forKey:SKAskPagesPlacementKey];
    else
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKAskPagesPlacementKey];
}

#pragma mark Answer area

static double SKAskClampedAnswerHeightFraction(double fraction) {
    if (isfinite(fraction) == 0 || fraction <= 0.0)
        return SKAskDefaultAnswerHeightFraction;
    return MIN(MAX(fraction, SKAskMinimumAnswerHeightFraction), SKAskMaximumAnswerHeightFraction);
}

+ (double)answerHeightFraction {
    id value = [[NSUserDefaults standardUserDefaults] objectForKey:SKAskAnswerHeightFractionKey];
    double fraction = [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : 0.0;
    return SKAskClampedAnswerHeightFraction(fraction);
}

+ (void)setAnswerHeightFraction:(double)fraction {
    if (isfinite(fraction) == 0 || fraction <= 0.0)
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKAskAnswerHeightFractionKey];
    else
        [[NSUserDefaults standardUserDefaults] setObject:[NSNumber numberWithDouble:SKAskClampedAnswerHeightFraction(fraction)] forKey:SKAskAnswerHeightFractionKey];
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
