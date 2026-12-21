//
//  SKAskPageImagePolicy.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>
#import "SKAskSettings.h" // SKAskPageImagesMode (the enum only; nothing to link)

NS_ASSUME_NONNULL_BEGIN

@class SKAskRetrievedChunk;

/// Most page images sent with one question, in every mode.
extern const NSUInteger SKAskMaximumPageImages;          // 6
/// Rule 1 (a visual question): the reader's page plus the best-ranked pages,
/// at most this many in all.
extern const NSUInteger SKAskVisualRulePageLimit;        // 4
/// Rule 3 (pages with very little text): at most this many such pages.
extern const NSUInteger SKAskSparseRulePageLimit;        // 4
/// Rule 3's threshold: a page with fewer non-whitespace characters than
/// this has "very little text" (see the .m file for why 500).
extern const NSUInteger SKAskSparsePageCharacterLimit;   // 500
/// Rule 3's keyword test: a page counts when one of its passages has a BM25
/// score at least this fraction of the best passage's BM25 score.
extern const double SKAskStrongKeywordMatchFraction;     // 0.5
/// ...and at least this many distinct significant query terms in the
/// passage (fewer only when the query has fewer); see
/// +[SKAskDocumentIndex significantTermsForString:] (private header).
extern const NSUInteger SKAskStrongKeywordMatchMinimumTerms; // 2

/// Which rules chose the pages (for logging).
typedef NS_OPTIONS(NSUInteger, SKAskPageImageRules) {
    SKAskPageImageRuleNone           = 0,
    SKAskPageImageRuleVisualQuestion = 1 << 0, // rule 1: "figure", "table", "equation"...
    SKAskPageImageRuleReaderPosition = 1 << 1, // rule 2: "this page", "here"...
    SKAskPageImageRuleSparseText     = 1 << 2, // rule 3: a retrieved page with very little text
    SKAskPageImageRuleAlways         = 1 << 3  // mode Always
};

/// The pages whose images to send with one question.
@interface SKAskPageImageSelection : NSObject
- (instancetype)initWithPageIndexes:(NSArray<NSNumber *> *)pageIndexes rules:(SKAskPageImageRules)rules NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// Zero-based page indexes, each once, ascending, at most SKAskMaximumPageImages.
@property (nonatomic, readonly, copy) NSArray<NSNumber *> *pageIndexes;
/// The rules that contributed at least one page (None when the list is empty).
@property (nonatomic, readonly) SKAskPageImageRules rules;
/// "none", or rule names joined by "+": "visual", "position", "sparse", "always".
@property (nonatomic, readonly, copy) NSString *ruleDescription;
@end

/// The automatic rule of PAGE-IMAGES.md, as pure code.
///
/// Automatic: pages are attached only when at least one rule holds:
///  1. the question is about something visual (+questionIsAboutSomethingVisual:):
///     the reader's page first, then the best-ranked pages in rank order, up
///     to SKAskVisualRulePageLimit in all;
///  2. the question is about the reader's position (SKAskQuestionScopeCurrentPage
///     of SKAskRequestBuilder): the reader's page;
///  3. a page with fewer than SKAskSparsePageCharacterLimit characters of
///     text that is genuinely relevant: the page of the single top-ranked
///     passage (a real hit) when keyword search found no strong match, or
///     found one on that same page; or a page with a strong
///     keyword match: a passage whose BM25 score is at least
///     SKAskStrongKeywordMatchFraction of the best one's and that contains at
///     least two distinct significant query terms (one if the query has only
///     one; one- and two-digit numbers and single letters do not count), so a
///     caption sharing one common word or a "1" with the question does not
///     count; in rank order, up
///     to SKAskSparseRulePageLimit. Mere presence in the ranking does not
///     count: with semantic search every passage of a small document gets a
///     positive fused score.
/// Always: the reader's page, then the best-ranked pages, up to the maximum.
/// Never: nothing.
/// When pages from several rules exceed SKAskMaximumPageImages, the reader's
/// page comes first, then rule 1's, then rule 3's pages; the result is then
/// sorted into page order.
@interface SKAskPageImagePolicy : NSObject

/// English words that make a question visual (lowercase; one place for the list).
+ (NSSet<NSString *> *)visualWords;
/// Rule 1. Case-insensitive, whole words, plurals included; "table of
/// contents" does not count.
+ (BOOL)questionIsAboutSomethingVisual:(NSString *)question;

/// The pages of the retrieved passages in rank order (best first), each once.
+ (NSArray<NSNumber *> *)rankedPageIndexesForRetrievedChunks:(NSArray<SKAskRetrievedChunk *> *)retrieved;
/// The pages of the retrieved passages with a strong keyword match (see
/// above), in rank order, each once.
+ (NSArray<NSNumber *> *)keywordPageIndexesForRetrievedChunks:(NSArray<SKAskRetrievedChunk *> *)retrieved;
/// The page of the top-ranked passage when it is a real hit (positive
/// score), else NSNotFound (nothing matched; the ranking is document order).
+ (NSUInteger)topHitPageIndexForRetrievedChunks:(NSArray<SKAskRetrievedChunk *> *)retrieved;

/// The decision. `rankedPageIndexes`: pages of the retrieved passages, best
/// first. `keywordPageIndexes`: those with a keyword match, best first.
/// `topHitPageIndex`: see above, or NSNotFound. Duplicates and out-of-range
/// values are ignored. `currentPageIndex`: the reader's page or NSNotFound.
/// `textLength` returns a page's non-whitespace character count (nil: rule
/// 3 never fires).
+ (SKAskPageImageSelection *)selectionForQuestion:(NSString *)question
                                rankedPageIndexes:(NSArray<NSNumber *> *)rankedPageIndexes
                               keywordPageIndexes:(NSArray<NSNumber *> *)keywordPageIndexes
                                  topHitPageIndex:(NSUInteger)topHitPageIndex
                                 currentPageIndex:(NSUInteger)currentPageIndex
                                        pageCount:(NSUInteger)pageCount
                                 textLengthOfPage:(nullable NSUInteger (^)(NSUInteger pageIndex))textLength
                                             mode:(SKAskPageImagesMode)mode;

@end

NS_ASSUME_NONNULL_END
