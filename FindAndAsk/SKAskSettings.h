//
//  SKAskSettings.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>
#include <stdlib.h>

NS_ASSUME_NONNULL_BEGIN

// NSUserDefaults keys.
extern NSString * const SKAskModelKey;              // NSString, API model identifier
extern NSString * const SKAskContextTokenBudgetKey; // NSNumber, tokens of document text sent per question
extern NSString * const SKAskTestEndpointKey;       // launch argument only, see +messagesEndpointURL

/// Whether rendered page images are sent with a question (see SKAskPageImagePolicy).
typedef NS_ENUM(NSInteger, SKAskPageImagesMode) {
    SKAskPageImagesModeAutomatic = 0,
    SKAskPageImagesModeAlways,
    SKAskPageImagesModeNever
};
extern NSString * const SKAskPageImagesModeKey;   // NSNumber in user defaults, @"SKAskPageImagesMode"

/// Whether Claude may make pages (the show_page tool, see SKAskWorkPage).
typedef NS_ENUM(NSInteger, SKAskWorkPagesMode) {
    SKAskWorkPagesModeAutomatic = 0,   // when asked, or when the answer clearly needs a figure or a worked derivation
    SKAskWorkPagesModeWhenAsked,       // only when the reader asks for one
    SKAskWorkPagesModeOff,             // Claude is not told about pages and earlier pages are taken out of the history: the request is exactly the round-3 request
    SKAskWorkPagesModePagesOnly        // (3) no chat: every reply is one page (ROUND9.md); without a typesetter it behaves as Automatic
};
extern NSString * const SKAskWorkPagesModeKey;          // @"SKAskWorkPagesMode"

/// Where Claude's pages are listed in the contents pane.
typedef NS_ENUM(NSInteger, SKAskPagesPlacement) {
    SKAskPagesPlacementTop = 0,          // pinned above the thumbnails, in a tab of their own
    SKAskPagesPlacementAfterLastPage = 1 // rows of the thumbnail list after the document's last page, numbered on
};
extern NSString * const SKAskPagesPlacementKey;         // NSNumber in user defaults, @"SKAskPagesPlacement"

/// The placement a user defaults value stands for: Top unless it is the
/// number of After the Last Page. Pure, for +pagesPlacement and the tests.
static inline SKAskPagesPlacement SKAskPagesPlacementForDefaultsValue(id _Nullable value) {
    NSInteger placement = [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : SKAskPagesPlacementTop;
    return placement == SKAskPagesPlacementAfterLastPage ? SKAskPagesPlacementAfterLastPage : SKAskPagesPlacementTop;
}

/// The page numbers shown for `count` of Claude's pages after the document's
/// last page: k+1, k+2, ... when the last page's displayed label is a plain
/// integer k (ASCII digits only), otherwise pageCount+1, pageCount+2, ...
/// Pure, for the contents pane and the tests.
static inline NSArray<NSString *> *SKAskPagesNumberLabels(NSString * _Nullable lastPageLabel, NSUInteger pageCount, NSUInteger count) {
    unsigned long long first = (unsigned long long)pageCount;
    NSUInteger length = [lastPageLabel length];
    // at most 18 digits, so k plus any count of pages cannot overflow
    if (length > 0 && length <= 18) {
        BOOL digitsOnly = YES;
        NSUInteger i;
        for (i = 0; i < length && digitsOnly; i++) {
            unichar c = [lastPageLabel characterAtIndex:i];
            digitsOnly = c >= '0' && c <= '9';
        }
        if (digitsOnly)
            first = strtoull([lastPageLabel UTF8String], NULL, 10);
    }
    NSMutableArray<NSString *> *labels = [NSMutableArray arrayWithCapacity:count];
    NSUInteger i;
    for (i = 0; i < count; i++)
        [labels addObject:[NSString stringWithFormat:@"%llu", first + 1 + (unsigned long long)i]];
    return labels;
}

/// How much of the document Claude can get beyond the retrieved passages.
typedef NS_ENUM(NSInteger, SKAskReadingMode) {
    SKAskReadingModeMoreWhenNeeded = 0,   // map + tools
    SKAskReadingModePassagesOnly          // the round-5 request
};
extern NSString * const SKAskReadingModeKey;   // @"SKAskReadingMode"

/// The answer area's height cap, as a fraction of the content height.
extern NSString * const SKAskAnswerHeightFractionKey;   // @"SKAskAnswerHeightFraction"
extern const double SKAskDefaultAnswerHeightFraction;   // 0.18
extern const double SKAskMinimumAnswerHeightFraction;   // 0.0005 (the panel's own floor is in points)
extern const double SKAskMaximumAnswerHeightFraction;   // 1.0 (the panel's own ceiling is in points)

/// Posted on the main thread when the stored API key is added, changed or removed.
extern NSNotificationName const SKAskAPIKeyDidChangeNotification;

/// Find and Ask's user settings. The API key lives in the login Keychain,
/// never in user defaults. Call on the main thread.
@interface SKAskSettings : NSObject

/// The user's Anthropic API key, or nil when none is stored.
+ (nullable NSString *)APIKey;
+ (BOOL)hasAPIKey;
/// Stores the key (all whitespace and control characters removed). nil or
/// empty removes it. Returns NO if the Keychain refused. While the test
/// endpoint is in use it touches nothing and returns YES.
+ (BOOL)setAPIKey:(nullable NSString *)key;

/// API model identifiers the user can pick, best default first.
+ (NSArray<NSString *> *)availableModels;
/// "Claude Sonnet 5.5" for "claude-sonnet-5-5"; the identifier itself if unknown.
+ (NSString *)displayNameForModel:(NSString *)model;
/// The chosen model; the default when unset or no longer offered.
+ (NSString *)model;
+ (void)setModel:(NSString *)model;

/// Automatic when unset or out of range.
+ (SKAskPageImagesMode)pageImagesMode;
+ (void)setPageImagesMode:(SKAskPageImagesMode)mode;

/// More When Needed when unset or out of range.
+ (SKAskReadingMode)readingMode;
+ (void)setReadingMode:(SKAskReadingMode)mode;

/// Automatic when unset or out of range.
+ (SKAskWorkPagesMode)workPagesMode;
+ (void)setWorkPagesMode:(SKAskWorkPagesMode)mode;

/// At the Top when unset or out of range. Observe it with KVO on
/// NSUserDefaults (SKAskPagesPlacementKey).
+ (SKAskPagesPlacement)pagesPlacement;
+ (void)setPagesPlacement:(SKAskPagesPlacement)placement;

+ (double)answerHeightFraction;                         // default when unset; always clamped
+ (void)setAnswerHeightFraction:(double)fraction;       // clamped; pass 0 to go back to the default

/// Tokens of document text to send with each question.
+ (NSUInteger)contextTokenBudget;

/// Where questions are sent: always the Anthropic Messages API, except in the
/// app's self-test. There the launch argument `-SKAskTestEndpoint <url>`
/// (honoured only as a launch argument, and only for a plain-http URL on
/// 127.0.0.1 or localhost) points the client at a local replay server.
+ (NSURL *)messagesEndpointURL;

/// YES while the test endpoint is in use. The Keychain is then never read
/// or written and the user's key is never sent: +APIKey returns a
/// placeholder, +hasAPIKey returns YES, +setAPIKey: only posts the
/// notification.
+ (BOOL)isUsingTestEndpoint;

/// Live check only (SKAskLiveCheck): holds `key` in memory for this process
/// instead of the Keychain, when the launch arguments carry both
/// `-SKAskLiveCheck YES` and `-SKAskLiveCheckKeyFromEnvironment YES` and no
/// test endpoint. Then +APIKey returns it, +hasAPIKey returns YES and
/// +setAPIKey: touches nothing and returns NO. Never stored or logged.
/// Returns NO, and changes nothing, in any other launch or for an empty key.
+ (BOOL)useInMemoryAPIKeyForLiveCheck:(NSString *)key;

@end

NS_ASSUME_NONNULL_END
