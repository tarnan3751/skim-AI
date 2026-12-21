//
//  SKAskSettings.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// NSUserDefaults keys.
extern NSString * const SKAskModelKey;              // NSString, API model identifier
extern NSString * const SKAskContextTokenBudgetKey; // NSNumber, tokens of document text sent per question

/// Posted on the main thread when the stored API key is added, changed or removed.
extern NSNotificationName const SKAskAPIKeyDidChangeNotification;

/// Find and Ask's user settings. The API key lives in the login Keychain,
/// never in user defaults. Call on the main thread.
@interface SKAskSettings : NSObject

/// The user's Anthropic API key, or nil when none is stored.
+ (nullable NSString *)APIKey;
+ (BOOL)hasAPIKey;
/// Stores the key (whitespace trimmed). nil or empty removes it.
/// Returns NO if the Keychain refused.
+ (BOOL)setAPIKey:(nullable NSString *)key;

/// API model identifiers the user can pick, best default first.
+ (NSArray<NSString *> *)availableModels;
/// "Claude Sonnet 5.5" for "claude-sonnet-5-5"; the identifier itself if unknown.
+ (NSString *)displayNameForModel:(NSString *)model;
/// The chosen model; the default when unset or no longer offered.
+ (NSString *)model;
+ (void)setModel:(NSString *)model;

/// Tokens of document text to send with each question.
+ (NSUInteger)contextTokenBudget;

@end

NS_ASSUME_NONNULL_END
