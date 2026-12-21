//
//  SKAskDocumentIndex.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskChunk;

/// What a question is about, for retrieval (see -retrieveChunksForQuery:...focus:).
typedef NS_ENUM(NSInteger, SKAskRetrievalFocus) {
    SKAskRetrievalFocusGeneral,       // relevance only; the reader's page is a light hint
    SKAskRetrievalFocusCurrentPage,   // "explain this page": the reader's page and its neighbours first
    SKAskRetrievalFocusWholeDocument  // "what is this paper about": the document's opening first
};

/// A chunk selected for a query.
@interface SKAskRetrievedChunk : NSObject
@property (nonatomic, readonly, strong) SKAskChunk *chunk;
/// Fused relevance score, higher is better. Only comparable within one query.
@property (nonatomic, readonly) double score;
/// 0 for the most relevant chunk of the query.
@property (nonatomic, readonly) NSUInteger rank;
@end

/// The retrieval half of the RAG pipeline: chunks, a keyword (BM25) index and,
/// where the system provides them, on-device sentence embeddings.
///
/// Pure Foundation at the interface. Immutable once built; queries are safe
/// from any thread.
@interface SKAskDocumentIndex : NSObject

/// Builds the index synchronously. CPU heavy: call off the main thread.
/// `pageStrings[i]` is the text of page i ("" for a page without text).
/// `shouldCancel` is polled regularly; returning YES makes init return nil.
/// `progress` receives 0...1 on the calling thread.
- (nullable instancetype)initWithPageStrings:(NSArray<NSString *> *)pageStrings
                                  pageLabels:(nullable NSArray<NSString *> *)pageLabels
                                    progress:(nullable void (^)(double fraction))progress
                                shouldCancel:(nullable BOOL (^)(void))shouldCancel NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// All chunks in document order.
@property (nonatomic, readonly, copy) NSArray<SKAskChunk *> *chunks;
@property (nonatomic, readonly) NSUInteger pageCount;
/// Rough token count of the whole document's text.
@property (nonatomic, readonly) NSUInteger estimatedTokenCount;
/// NO when no page has extractable text (a scanned document).
@property (nonatomic, readonly) BOOL hasText;
/// YES when embeddings were available and are fused with keyword search.
@property (nonatomic, readonly) BOOL usesSemanticSearch;

/// Hybrid retrieval. Returns the chunks to hand to the model, in DOCUMENT
/// order (page, then position), whose combined estimated size stays within
/// `tokenBudget`. When the whole document fits the budget, returns every chunk.
/// Returns an empty array when nothing is relevant or the document has no text.
- (NSArray<SKAskRetrievedChunk *> *)retrieveChunksForQuery:(NSString *)query
                                               tokenBudget:(NSUInteger)tokenBudget;

/// Retrieval with the reader's position. `currentPageIndex` is the page the
/// reader is looking at, or NSNotFound.
///  - General: relevance as above, except that the best hit on the reader's
///    page or a page next to it moves up to third place if it ranked lower
///    (one chunk; the two best hits keep their places). Nothing is added
///    just for being near.
///  - CurrentPage: up to half the budget goes to the reader's page (in
///    order), then up to 70% in all to the following and preceding page;
///    the rest is filled by relevance. Without a current page this is General.
///  - WholeDocument: up to 30% of the budget goes to the opening chunks of
///    the document (title, abstract, contents); the rest by relevance.
/// Results are in document order and within `tokenBudget`, as above. Returns
/// an empty array only when nothing is relevant and nothing was reserved.
- (NSArray<SKAskRetrievedChunk *> *)retrieveChunksForQuery:(NSString *)query
                                               tokenBudget:(NSUInteger)tokenBudget
                                          currentPageIndex:(NSUInteger)currentPageIndex
                                                     focus:(SKAskRetrievalFocus)focus;

/// How much text page `pageIndex` has: its number of non-whitespace UTF-16
/// units (0 out of range or for a page without text). Counted while the
/// index is built; the page text itself is not kept.
- (NSUInteger)textLengthOfPageAtIndex:(NSUInteger)pageIndex;

/// The label of page `pageIndex` as given when the index was built ("iv",
/// "12"); pageIndex + 1 when none was given; nil when out of range.
- (nullable NSString *)labelForPageIndex:(NSUInteger)pageIndex;

/// The shared token estimate used for budgets everywhere in Find and Ask.
+ (NSUInteger)estimatedTokenCountForString:(NSString *)string;

@end

NS_ASSUME_NONNULL_END
