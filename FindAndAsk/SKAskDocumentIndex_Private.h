//
//  SKAskDocumentIndex_Private.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskDocumentIndex.h"
#import "SKAskEmbedding.h"

NS_ASSUME_NONNULL_BEGIN

@class SKAskBM25Index, SKAskDocumentMap;

// Retrieval tuning. Exposed for tests.
extern const double SKAskRankFusionK;              // 60, the usual RRF constant
extern const double SKAskKeywordRankWeight;        // 1.0
extern const double SKAskSemanticRankWeight;       // 0.8
extern const NSUInteger SKAskMaximumKeywordHits;   // 200
extern const NSUInteger SKAskMaximumSemanticHits;  // 60
extern const NSUInteger SKAskNeighbourSourceHits;  // 8: hits whose neighbours are pulled in
extern const double SKAskNearDuplicateContainment; // 0.85
extern const NSUInteger SKAskReaderPagePromotedRank; // 2: the best hit near the reader moves up to this rank (General focus)
extern const double SKAskCurrentPageBudgetShare;   // 0.5
extern const double SKAskNeighbourPagesBudgetShare;// 0.7, current page included
extern const double SKAskOpeningBudgetShare;       // 0.3

@interface SKAskRetrievedChunk ()
- (instancetype)initWithChunk:(SKAskChunk *)chunk score:(double)score rank:(NSUInteger)rank;
- (instancetype)initWithChunk:(SKAskChunk *)chunk score:(double)score rank:(NSUInteger)rank keywordScore:(double)keywordScore;
- (instancetype)initWithChunk:(SKAskChunk *)chunk score:(double)score rank:(NSUInteger)rank keywordScore:(double)keywordScore
        matchedQueryTermCount:(NSUInteger)matchedQueryTermCount queryTermCount:(NSUInteger)queryTermCount;
/// Distinct significant query terms (+significantTermsForString:) that occur
/// in this chunk; counted only for chunks with a keyword match, else 0.
@property (nonatomic, readonly) NSUInteger matchedQueryTermCount;
/// Distinct significant terms of the whole query (the same for every chunk
/// of one retrieval).
@property (nonatomic, readonly) NSUInteger queryTermCount;
/// The chunk's BM25 score for the query (0 when it has no keyword match or is
/// outside the top SKAskMaximumKeywordHits). Unlike the fused `score`, which
/// is rank based and which every chunk of a small document gets from the
/// semantic top-60 alone, its magnitude means something within one query.
@property (nonatomic, readonly) double keywordScore;
/// keywordScore > 0.
@property (nonatomic, readonly) BOOL keywordMatch;
@end

@interface SKAskDocumentIndex ()

/// Documents with more chunks than this get their embeddings computed in the
/// background after the index is returned (see below); smaller ones inline.
extern const NSUInteger SKAskEagerEmbeddingChunkLimit; // 400

/// Like the public initializer, but with an explicit embedder instead of the
/// system one, embedding every chunk before returning. Pass nil for
/// keyword-only retrieval.
- (nullable instancetype)initWithPageStrings:(NSArray<NSString *> *)pageStrings
                                  pageLabels:(nullable NSArray<NSString *> *)pageLabels
                                    embedder:(nullable id<SKAskEmbedding>)embedder
                                    progress:(nullable void (^)(double fraction))progress
                                shouldCancel:(nullable BOOL (^)(void))shouldCancel;

/// The designated initializer. When the document has more than
/// `eagerChunkLimit` chunks, the index is returned as soon as keyword search
/// is ready (progress reaches 1 then) and the chunk embeddings are computed
/// on a low priority background queue; until they are all done, retrieval is
/// keyword only and `usesSemanticSearch` is NO. The background work stops
/// when the index is deallocated.
- (nullable instancetype)initWithPageStrings:(NSArray<NSString *> *)pageStrings
                                  pageLabels:(nullable NSArray<NSString *> *)pageLabels
                                    embedder:(nullable id<SKAskEmbedding>)embedder
                             eagerChunkLimit:(NSUInteger)eagerChunkLimit
                                    progress:(nullable void (^)(double fraction))progress
                                shouldCancel:(nullable BOOL (^)(void))shouldCancel NS_DESIGNATED_INITIALIZER;

/// The chunks of page `pageIndex` in order (they overlap; see
/// +[SKAskRequestBuilder documentChunksForChunks:] to merge them). Empty for
/// a page without text or out of range.
- (NSArray<SKAskChunk *> *)chunksOnPageIndex:(NSUInteger)pageIndex;

/// The document map (outline and labels), set by the indexer on the main
/// thread before the index is handed out; nil for indexes built elsewhere.
@property (nonatomic, strong, nullable) SKAskDocumentMap *documentMap;

/// Waits until background embedding (if any) has finished. For tests.
- (BOOL)waitForBackgroundEmbeddingWithTimeout:(NSTimeInterval)timeout;

/// The first chunks of the document, in order, within `tokenBudget`: what to
/// send when retrieval finds nothing (a question made only of stopwords, or
/// "what is this document about?"), since the opening pages usually carry the
/// title, abstract or table of contents.
- (NSArray<SKAskChunk *> *)leadingChunksWithinTokenBudget:(NSUInteger)tokenBudget;

@property (nonatomic, readonly, strong) SKAskBM25Index *keywordIndex;

/// The default embedder for a document, or nil: asks the SKAskEmbedder class
/// (looked up by name) for one suited to a sample of the pages.
+ (nullable id<SKAskEmbedding>)defaultEmbedderForPageStrings:(NSArray<NSString *> *)pageStrings;

/// The analysed tokens of `string` (as BM25 indexes them) that can show a
/// passage is about the question: single characters and numbers of one or
/// two digits ("1", "2", "a", "x"), which turn up incidentally in figure
/// labels, step numbers and test tags, are left out.
+ (NSSet<NSString *> *)significantTermsForString:(NSString *)string;

/// Reciprocal rank fusion. `rankings` are lists of item indexes, best first;
/// `weights` one per ranking (nil = all 1). Returns item indexes best first;
/// `outScores` (if not NULL) receives the matching fused scores.
+ (NSArray<NSNumber *> *)fuseRankings:(NSArray<NSArray<NSNumber *> *> *)rankings
                              weights:(nullable NSArray<NSNumber *> *)weights
                                    k:(double)k
                               scores:(NSArray<NSNumber *> * _Nullable * _Nullable)outScores;

@end

NS_ASSUME_NONNULL_END
