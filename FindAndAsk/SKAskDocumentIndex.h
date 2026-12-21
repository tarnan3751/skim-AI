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

/// The shared token estimate used for budgets everywhere in Find and Ask.
+ (NSUInteger)estimatedTokenCountForString:(NSString *)string;

@end

NS_ASSUME_NONNULL_END
