//
//  SKAskDocumentIndex.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskDocumentIndex_Private.h"
#import "SKAskChunk.h"
#import "SKAskTextChunker.h"
#import "SKAskBM25Index.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>

const double SKAskRankFusionK = 60.0;
const double SKAskKeywordRankWeight = 1.0;
// Apple's on-device sentence embeddings are good at paraphrase but weaker than
// exact keywords at finding the passage a study question is about.
const double SKAskSemanticRankWeight = 0.8;
const NSUInteger SKAskMaximumKeywordHits = 200;
const NSUInteger SKAskMaximumSemanticHits = 60;
const NSUInteger SKAskNeighbourSourceHits = 8;
const double SKAskNearDuplicateContainment = 0.85;
const NSUInteger SKAskReaderPagePromotedRank = 2;
const double SKAskCurrentPageBudgetShare = 0.5;
const double SKAskNeighbourPagesBudgetShare = 0.7;
const double SKAskOpeningBudgetShare = 0.3;
// About 150 pages, or roughly 1,200 sentence-embedding calls: a few seconds.
const NSUInteger SKAskEagerEmbeddingChunkLimit = 400;

// A neighbour pulled in for a strong hit gets this fraction of its score.
static const double SKAskNeighbourScoreFactor = 0.5;
// Chunks with fewer distinct terms are never treated as near-duplicates.
static const NSUInteger SKAskNearDuplicateMinimumTerms = 8;
// Number of pages sampled to pick the embedding language.
static const NSUInteger SKAskLanguageSamplePages = 8;
static const NSUInteger SKAskLanguageSampleCharactersPerPage = 600;

typedef struct {
    NSUInteger index;
    double score;
} SKAskRankedItem;

static int SKAskCompareRankedItems(const void *a, const void *b) {
    const SKAskRankedItem *x = a, *y = b;
    if (x->score > y->score)
        return -1;
    if (x->score < y->score)
        return 1;
    return x->index < y->index ? -1 : (x->index > y->index ? 1 : 0);
}

typedef struct {
    NSUInteger index;
    double priority;      // lower is considered first
    double score;
    NSInteger parent;     // chunk whose neighbour this is, or -1
} SKAskSelectionCandidate;

static int SKAskCompareCandidates(const void *a, const void *b) {
    const SKAskSelectionCandidate *x = a, *y = b;
    if (x->priority < y->priority)
        return -1;
    if (x->priority > y->priority)
        return 1;
    return x->index < y->index ? -1 : (x->index > y->index ? 1 : 0);
}

static BOOL SKAskNormalizeVector(float *vector, NSUInteger dimension) {
    double sum = 0.0;
    NSUInteger i;
    for (i = 0; i < dimension; i++) {
        if (isfinite(vector[i]) == 0)
            return NO;
        sum += (double)vector[i] * vector[i];
    }
    if (sum <= 0.0)
        return NO;
    sum = sqrt(sum);
    for (i = 0; i < dimension; i++)
        vector[i] = (float)(vector[i] / sum);
    return YES;
}

#pragma mark -

@implementation SKAskRetrievedChunk

@synthesize chunk = _chunk, score = _score, rank = _rank, keywordScore = _keywordScore, matchedQueryTermCount = _matchedQueryTermCount, queryTermCount = _queryTermCount;

- (instancetype)initWithChunk:(SKAskChunk *)chunk score:(double)score rank:(NSUInteger)rank {
    return [self initWithChunk:chunk score:score rank:rank keywordScore:0.0];
}

- (instancetype)initWithChunk:(SKAskChunk *)chunk score:(double)score rank:(NSUInteger)rank keywordScore:(double)keywordScore {
    return [self initWithChunk:chunk score:score rank:rank keywordScore:keywordScore matchedQueryTermCount:0 queryTermCount:0];
}

- (instancetype)initWithChunk:(SKAskChunk *)chunk score:(double)score rank:(NSUInteger)rank keywordScore:(double)keywordScore matchedQueryTermCount:(NSUInteger)matchedQueryTermCount queryTermCount:(NSUInteger)queryTermCount {
    self = [super init];
    if (self) {
        _chunk = chunk;
        _score = score;
        _rank = rank;
        _keywordScore = keywordScore > 0.0 ? keywordScore : 0.0;
        _matchedQueryTermCount = matchedQueryTermCount;
        _queryTermCount = queryTermCount;
    }
    return self;
}

- (BOOL)keywordMatch {
    return _keywordScore > 0.0;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p: rank %lu score %.5f %@>", [self class], (void *)self, (unsigned long)_rank, _score, _chunk];
}

@end

#pragma mark -

@implementation SKAskDocumentIndex {
    NSArray<SKAskChunk *> *_chunks;
    NSArray<NSString *> *_pageLabels; // one per page
    NSUInteger *_pageTextLengths;     // [_pageCount], non-whitespace units
    NSUInteger _pageCount;
    NSUInteger _estimatedTokenCount;
    BOOL _hasText;
    BOOL _usesSemanticSearch;
    SKAskBM25Index *_keywordIndex;
    id<SKAskEmbedding> _embedder;
    NSUInteger _dimension;
    float *_vectors;            // [chunkCount * dimension], unit length or zero
    uint8_t *_hasVector;        // [chunkCount]
    NSUInteger *_chunkTokens;   // [chunkCount]
    NSUInteger _totalChunkTokens;
    // Background embedding: _vectors and _hasVector are written by the
    // background queue only while _usesSemanticSearch is NO, and read by
    // queries only once it is YES. The flip, and _embedder, are guarded by
    // @synchronized (self), which also orders the writes before the reads.
    dispatch_group_t _embeddingGroup;
}

@synthesize documentMap = _documentMap;
@synthesize chunks = _chunks, pageCount = _pageCount, estimatedTokenCount = _estimatedTokenCount, hasText = _hasText, keywordIndex = _keywordIndex;

+ (NSUInteger)estimatedTokenCountForString:(NSString *)string {
    // about 2.5 characters per token, rounded up
    NSUInteger length = [string length];
    return (2 * length + 4) / 5;
}

+ (id<SKAskEmbedding>)defaultEmbedderForPageStrings:(NSArray<NSString *> *)pageStrings {
    Class providerClass = NSClassFromString(@"SKAskEmbedder");
    NSMutableArray *textPages = [NSMutableArray array];
    NSMutableString *sample = [NSMutableString string];
    NSUInteger i, count;
    if (providerClass == Nil || [providerClass conformsToProtocol:@protocol(SKAskEmbeddingProvider)] == NO)
        return nil;
    for (NSString *page in pageStrings) {
        if ([page isKindOfClass:[NSString class]] && [page length] > 0)
            [textPages addObject:page];
    }
    count = [textPages count];
    if (count == 0)
        return nil;
    // pages spread evenly through the document
    for (i = 0; i < SKAskLanguageSamplePages && i < count; i++) {
        NSString *page = [textPages objectAtIndex:(i * count) / MIN(count, SKAskLanguageSamplePages)];
        NSRange range = NSMakeRange(0, MIN([page length], SKAskLanguageSampleCharactersPerPage));
        range = [page rangeOfComposedCharacterSequencesForRange:range];
        [sample appendString:[page substringWithRange:range]];
        [sample appendString:@"\n"];
    }
    return [(Class<SKAskEmbeddingProvider>)providerClass embeddingForSampleText:sample];
}

- (instancetype)initWithPageStrings:(NSArray<NSString *> *)pageStrings pageLabels:(NSArray<NSString *> *)pageLabels progress:(void (^)(double))progress shouldCancel:(BOOL (^)(void))shouldCancel {
    self = [super init];
    if (self) {
        id<SKAskEmbedding> embedder = nil;
        if (shouldCancel && shouldCancel())
            return nil;
        embedder = [[self class] defaultEmbedderForPageStrings:pageStrings];
        if ([self buildWithPageStrings:pageStrings pageLabels:pageLabels embedder:embedder eagerChunkLimit:SKAskEagerEmbeddingChunkLimit progress:progress shouldCancel:shouldCancel] == NO)
            return nil;
    }
    return self;
}

- (instancetype)initWithPageStrings:(NSArray<NSString *> *)pageStrings pageLabels:(NSArray<NSString *> *)pageLabels embedder:(id<SKAskEmbedding>)embedder progress:(void (^)(double))progress shouldCancel:(BOOL (^)(void))shouldCancel {
    return [self initWithPageStrings:pageStrings pageLabels:pageLabels embedder:embedder eagerChunkLimit:NSUIntegerMax progress:progress shouldCancel:shouldCancel];
}

- (instancetype)initWithPageStrings:(NSArray<NSString *> *)pageStrings pageLabels:(NSArray<NSString *> *)pageLabels embedder:(id<SKAskEmbedding>)embedder eagerChunkLimit:(NSUInteger)eagerChunkLimit progress:(void (^)(double))progress shouldCancel:(BOOL (^)(void))shouldCancel {
    self = [super init];
    if (self) {
        if ([self buildWithPageStrings:pageStrings pageLabels:pageLabels embedder:embedder eagerChunkLimit:eagerChunkLimit progress:progress shouldCancel:shouldCancel] == NO)
            return nil;
    }
    return self;
}

- (BOOL)usesSemanticSearch {
    @synchronized (self) {
        return _usesSemanticSearch;
    }
}

- (NSArray<SKAskChunk *> *)chunksOnPageIndex:(NSUInteger)pageIndex {
    // chunks are in document order: binary search for the first one of the page
    NSUInteger low = 0, high = [_chunks count];
    while (low < high) {
        NSUInteger mid = (low + high) / 2;
        if ([[_chunks objectAtIndex:mid] pageIndex] < pageIndex)
            low = mid + 1;
        else
            high = mid;
    }
    NSMutableArray *result = [NSMutableArray array];
    for (; low < [_chunks count] && [[_chunks objectAtIndex:low] pageIndex] == pageIndex; low++)
        [result addObject:[_chunks objectAtIndex:low]];
    return result;
}

- (NSUInteger)textLengthOfPageAtIndex:(NSUInteger)pageIndex {
    return pageIndex < _pageCount && _pageTextLengths ? _pageTextLengths[pageIndex] : 0;
}

- (NSString *)labelForPageIndex:(NSUInteger)pageIndex {
    return pageIndex < [_pageLabels count] ? [_pageLabels objectAtIndex:pageIndex] : nil;
}

- (BOOL)waitForBackgroundEmbeddingWithTimeout:(NSTimeInterval)timeout {
    dispatch_group_t group = _embeddingGroup;
    if (group == NULL)
        return YES;
    return dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) == 0;
}

- (NSArray<SKAskChunk *> *)leadingChunksWithinTokenBudget:(NSUInteger)tokenBudget {
    NSMutableArray *result = [NSMutableArray array];
    NSUInteger i, n = [_chunks count], remaining = tokenBudget;
    for (i = 0; i < n && _chunkTokens[i] <= remaining; i++) {
        [result addObject:[_chunks objectAtIndex:i]];
        remaining -= _chunkTokens[i];
    }
    return result;
}

// Embeds chunk i into the vector buffers. Returns YES when it got a vector.
- (BOOL)embedChunkText:(NSString *)text atIndex:(NSUInteger)i withEmbedder:(id<SKAskEmbedding>)embedder {
    NSUInteger dimension = _dimension;
    NSData *data = [embedder vectorForString:text];
    float *vector = _vectors + i * dimension;
    if ([data length] < dimension * sizeof(float))
        return NO;
    memcpy(vector, [data bytes], dimension * sizeof(float));
    if (SKAskNormalizeVector(vector, dimension)) {
        _hasVector[i] = 1;
        return YES;
    }
    memset(vector, 0, dimension * sizeof(float));
    return NO;
}

// Publishes the vectors (or drops them when none could be made).
- (void)finishEmbeddingWithEmbedder:(id<SKAskEmbedding>)embedder count:(NSUInteger)embedded {
    @synchronized (self) {
        if (embedded > 0) {
            _embedder = embedder;
            _usesSemanticSearch = YES;
        } else {
            free(_vectors);
            free(_hasVector);
            _vectors = NULL;
            _hasVector = NULL;
            _dimension = 0;
        }
    }
}

- (void)embedInBackgroundTexts:(NSArray<NSString *> *)texts embedder:(id<SKAskEmbedding>)embedder {
    __weak SKAskDocumentIndex *weakSelf = self;
    dispatch_group_t group = dispatch_group_create();
    _embeddingGroup = group;
    dispatch_group_async(group, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        NSUInteger i, n = [texts count], embedded = 0;
        for (i = 0; i < n; i++) {
            @autoreleasepool {
                // Only a weak reference between chunks: closing the document
                // releases the index, which ends this loop.
                SKAskDocumentIndex *strongSelf = weakSelf;
                if (strongSelf == nil)
                    return;
                if ([strongSelf embedChunkText:[texts objectAtIndex:i] atIndex:i withEmbedder:embedder])
                    embedded++;
            }
        }
        [weakSelf finishEmbeddingWithEmbedder:embedder count:embedded];
    });
}

- (void)dealloc {
    free(_vectors);
    free(_hasVector);
    free(_chunkTokens);
    free(_pageTextLengths);
}

// Returns NO when cancelled (or out of memory).
- (BOOL)buildWithPageStrings:(NSArray<NSString *> *)pageStrings pageLabels:(NSArray<NSString *> *)pageLabels embedder:(id<SKAskEmbedding>)embedder eagerChunkLimit:(NSUInteger)eagerChunkLimit progress:(void (^)(double))progress shouldCancel:(BOOL (^)(void))shouldCancel {
    NSArray *chunks;
    NSMutableArray *texts;
    NSUInteger i, n, tokens = 0;
    double chunkShare, keywordShare;
    BOOL deferEmbedding = NO;
    __block double reported = 0.0;
    void (^report)(double) = ^(double fraction){
        if (progress && (fraction - reported >= 0.005 || (fraction >= 1.0 && reported < 1.0))) {
            reported = fraction;
            progress(fraction);
        }
    };

    if (embedder && [embedder dimension] > 0) {
        // embedding takes nearly all of the time
        chunkShare = 0.03;
        keywordShare = 0.05;
    } else {
        embedder = nil;
        chunkShare = 0.4;
        keywordShare = 0.6;
    }

    _pageCount = [pageStrings count];
    _pageTextLengths = calloc(_pageCount + 1, sizeof(NSUInteger));
    if (_pageTextLengths == NULL)
        return NO;
    {
        NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        unichar buffer[512];
        for (i = 0; i < _pageCount; i++) {
            NSString *page = [pageStrings objectAtIndex:i];
            NSUInteger length = [page isKindOfClass:[NSString class]] ? [page length] : 0, location = 0, count = 0, k;
            while (location < length) {
                NSUInteger piece = MIN(length - location, (NSUInteger)512);
                [page getCharacters:buffer range:NSMakeRange(location, piece)];
                for (k = 0; k < piece; k++) {
                    if ([whitespace characterIsMember:buffer[k]] == NO)
                        count++;
                }
                location += piece;
            }
            _pageTextLengths[i] = count;
        }
    }
    {
        NSMutableArray *labels = [NSMutableArray arrayWithCapacity:_pageCount];
        for (i = 0; i < _pageCount; i++) {
            id label = i < [pageLabels count] ? [pageLabels objectAtIndex:i] : nil;
            if ([label isKindOfClass:[NSString class]] == NO || [(NSString *)label length] == 0)
                label = [NSString stringWithFormat:@"%lu", (unsigned long)(i + 1)];
            [labels addObject:label];
        }
        _pageLabels = labels;
    }
    for (NSString *page in pageStrings) {
        if ([page isKindOfClass:[NSString class]])
            tokens += [[self class] estimatedTokenCountForString:page];
    }
    _estimatedTokenCount = tokens;

    chunks = [SKAskTextChunker chunksForPageStrings:pageStrings pageLabels:pageLabels shouldCancel:shouldCancel];
    if (chunks == nil)
        return NO;
    _chunks = [chunks copy];
    n = [_chunks count];
    _hasText = n > 0;
    if (embedder && n > eagerChunkLimit) {
        // A long document: keyword search now, embeddings in the background,
        // so the first question does not wait for thousands of model calls.
        deferEmbedding = YES;
        chunkShare = 0.4;
        keywordShare = 0.6;
    }
    report(chunkShare);

    _chunkTokens = calloc(n + 1, sizeof(NSUInteger));
    if (_chunkTokens == NULL)
        return NO;
    texts = [NSMutableArray arrayWithCapacity:n];
    for (i = 0; i < n; i++) {
        NSString *text = [[_chunks objectAtIndex:i] text];
        _chunkTokens[i] = [[self class] estimatedTokenCountForString:text];
        _totalChunkTokens += _chunkTokens[i];
        [texts addObject:text];
    }

    _keywordIndex = [[SKAskBM25Index alloc] initWithDocuments:texts progress:^(double fraction){
        report(chunkShare + keywordShare * fraction);
    } shouldCancel:shouldCancel];
    if (_keywordIndex == nil)
        return NO;
    report(chunkShare + keywordShare);

    if (embedder && n > 0) {
        NSUInteger dimension = [embedder dimension], embedded = 0;
        if (dimension > 0 && dimension <= 65536) {
            _vectors = calloc(n * dimension, sizeof(float));
            _hasVector = calloc(n, sizeof(uint8_t));
            if (_vectors == NULL || _hasVector == NULL)
                return NO;
            _dimension = dimension;
            if (deferEmbedding) {
                [self embedInBackgroundTexts:texts embedder:embedder];
                report(1.0);
                return YES;
            }
            for (i = 0; i < n; i++) {
                @autoreleasepool {
                    if (shouldCancel && shouldCancel())
                        return NO;
                    if ([self embedChunkText:[texts objectAtIndex:i] atIndex:i withEmbedder:embedder])
                        embedded++;
                    report(chunkShare + keywordShare + (1.0 - chunkShare - keywordShare) * (i + 1) / n);
                }
            }
        }
        [self finishEmbeddingWithEmbedder:embedder count:embedded];
    }
    report(1.0);
    return YES;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p: %lu pages, %lu chunks, ~%lu tokens%@>", [self class], (void *)self, (unsigned long)_pageCount, (unsigned long)[_chunks count], (unsigned long)_estimatedTokenCount, [self usesSemanticSearch] ? @", semantic" : @""];
}

#pragma mark Ranking

+ (NSSet<NSString *> *)significantTermsForString:(NSString *)string {
    NSMutableSet *terms = [NSMutableSet set];
    NSCharacterSet *nonDigits = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    for (NSString *token in [SKAskBM25Index tokensForString:string ?: @""]) {
        NSUInteger length = [token length];
        if (length <= 1)
            continue;
        if (length <= 2 && [token rangeOfCharacterFromSet:nonDigits].location == NSNotFound)
            continue;
        [terms addObject:token];
    }
    return terms;
}

// Distinct terms of `queryTerms` in `text`.
static NSUInteger SKAskMatchedTermCount(NSSet<NSString *> *queryTerms, NSString *text) {
    if ([queryTerms count] == 0)
        return 0;
    NSUInteger count = 0;
    NSSet *textTerms = [NSSet setWithArray:[SKAskBM25Index tokensForString:text ?: @""]];
    for (NSString *term in queryTerms) {
        if ([textTerms containsObject:term])
            count++;
    }
    return count;
}

+ (NSArray<NSNumber *> *)fuseRankings:(NSArray<NSArray<NSNumber *> *> *)rankings weights:(NSArray<NSNumber *> *)weights k:(double)k scores:(NSArray<NSNumber *> **)outScores {
    NSMutableDictionary *fused = [NSMutableDictionary dictionary];
    NSMutableArray *order = [NSMutableArray array], *scores = [NSMutableArray array];
    SKAskRankedItem *items;
    NSUInteger r, i, count = 0;
    for (r = 0; r < [rankings count]; r++) {
        NSArray *ranking = [rankings objectAtIndex:r];
        double weight = r < [weights count] ? [[weights objectAtIndex:r] doubleValue] : 1.0;
        NSMutableSet *seen = [NSMutableSet set];
        NSUInteger rank = 0;
        for (NSNumber *item in ranking) {
            if ([seen containsObject:item])
                continue;
            [seen addObject:item];
            [fused setObject:[NSNumber numberWithDouble:[[fused objectForKey:item] doubleValue] + weight / (k + rank + 1)] forKey:item];
            rank++;
        }
    }
    items = malloc(([fused count] + 1) * sizeof(SKAskRankedItem));
    if (items) {
        for (NSNumber *item in fused) {
            items[count].index = [item unsignedIntegerValue];
            items[count].score = [[fused objectForKey:item] doubleValue];
            count++;
        }
        qsort(items, count, sizeof(SKAskRankedItem), SKAskCompareRankedItems);
        for (i = 0; i < count; i++) {
            [order addObject:[NSNumber numberWithUnsignedInteger:items[i].index]];
            [scores addObject:[NSNumber numberWithDouble:items[i].score]];
        }
        free(items);
    }
    if (outScores)
        *outScores = scores;
    return order;
}

// Keyword ranking: chunk indexes with a positive BM25 score, best first.
// `outScores` (n doubles, may be NULL) receives every chunk's BM25 score, 0
// for chunks outside the ranking.
- (NSArray<NSNumber *> *)keywordRankingForQuery:(NSString *)query scores:(double *)outScores {
    NSUInteger n = [_chunks count], i, count = 0;
    NSMutableArray *ranking = [NSMutableArray array];
    double *scores = malloc(n * sizeof(double));
    if (outScores)
        memset(outScores, 0, n * sizeof(double));
    SKAskRankedItem *items = malloc(n * sizeof(SKAskRankedItem));
    if (scores && items && [_keywordIndex getScores:scores forQuery:query] > 0) {
        for (i = 0; i < n; i++) {
            if (scores[i] > 0.0) {
                items[count].index = i;
                items[count].score = scores[i];
                count++;
            }
        }
        qsort(items, count, sizeof(SKAskRankedItem), SKAskCompareRankedItems);
        for (i = 0; i < count && i < SKAskMaximumKeywordHits; i++) {
            [ranking addObject:[NSNumber numberWithUnsignedInteger:items[i].index]];
            if (outScores)
                outScores[items[i].index] = items[i].score;
        }
    }
    free(scores);
    free(items);
    return ranking;
}

// Semantic ranking: the chunks most similar to the query, best first.
- (NSArray<NSNumber *> *)semanticRankingForQuery:(NSString *)query {
    NSMutableArray *ranking = [NSMutableArray array];
    NSUInteger n = [_chunks count], dimension, i, j, count = 0;
    NSData *data;
    float *queryVector;
    SKAskRankedItem *items;
    id<SKAskEmbedding> embedder;
    @synchronized (self) {
        if (_usesSemanticSearch == NO)
            return ranking;
        embedder = _embedder;
        dimension = _dimension;
    }
    if (dimension == 0)
        return ranking;
    if ([query rangeOfCharacterFromSet:[[NSCharacterSet whitespaceAndNewlineCharacterSet] invertedSet]].location == NSNotFound)
        return ranking;
    data = [embedder vectorForString:query];
    if ([data length] < dimension * sizeof(float))
        return ranking;
    queryVector = malloc(dimension * sizeof(float));
    items = malloc(n * sizeof(SKAskRankedItem));
    if (queryVector && items) {
        memcpy(queryVector, [data bytes], dimension * sizeof(float));
        if (SKAskNormalizeVector(queryVector, dimension)) {
            for (i = 0; i < n; i++) {
                const float *vector = _vectors + i * dimension;
                double dot = 0.0;
                if (_hasVector[i] == 0)
                    continue;
                for (j = 0; j < dimension; j++)
                    dot += queryVector[j] * vector[j];
                items[count].index = i;
                items[count].score = dot;
                count++;
            }
            qsort(items, count, sizeof(SKAskRankedItem), SKAskCompareRankedItems);
            for (i = 0; i < count && i < SKAskMaximumSemanticHits; i++)
                [ranking addObject:[NSNumber numberWithUnsignedInteger:items[i].index]];
        }
    }
    free(queryVector);
    free(items);
    return ranking;
}

#pragma mark Retrieval

- (NSArray<SKAskRetrievedChunk *> *)retrieveChunksForQuery:(NSString *)query tokenBudget:(NSUInteger)tokenBudget {
    return [self retrieveChunksForQuery:query tokenBudget:tokenBudget currentPageIndex:NSNotFound focus:SKAskRetrievalFocusGeneral];
}

// Chunks reserved ahead of relevance, in the order to take them, each group
// with the cumulative share of the budget it may fill.
- (void)getReservedChunks:(NSMutableArray<NSNumber *> *)indexes limits:(NSMutableArray<NSNumber *> *)limits forFocus:(SKAskRetrievalFocus)focus currentPageIndex:(NSUInteger)page tokenBudget:(NSUInteger)tokenBudget {
    NSUInteger n = [_chunks count], i;
    if (focus == SKAskRetrievalFocusCurrentPage && page < _pageCount) {
        NSUInteger pageLimit = (NSUInteger)(SKAskCurrentPageBudgetShare * tokenBudget);
        NSUInteger neighbourLimit = (NSUInteger)(SKAskNeighbourPagesBudgetShare * tokenBudget);
        for (i = 0; i < n; i++) {
            if ([[_chunks objectAtIndex:i] pageIndex] == page) {
                [indexes addObject:[NSNumber numberWithUnsignedInteger:i]];
                [limits addObject:[NSNumber numberWithUnsignedInteger:pageLimit]];
            }
        }
        // the next page continues the passage; the previous one introduces it
        for (i = 0; i < n; i++) {
            if ([[_chunks objectAtIndex:i] pageIndex] == page + 1) {
                [indexes addObject:[NSNumber numberWithUnsignedInteger:i]];
                [limits addObject:[NSNumber numberWithUnsignedInteger:neighbourLimit]];
            }
        }
        // the end of the previous page, nearest first
        for (i = n; i > 0; i--) {
            if (page > 0 && [[_chunks objectAtIndex:i - 1] pageIndex] == page - 1) {
                [indexes addObject:[NSNumber numberWithUnsignedInteger:i - 1]];
                [limits addObject:[NSNumber numberWithUnsignedInteger:neighbourLimit]];
            }
        }
    } else if (focus == SKAskRetrievalFocusWholeDocument) {
        NSUInteger openingLimit = (NSUInteger)(SKAskOpeningBudgetShare * tokenBudget);
        for (i = 0; i < n && i < 64; i++) {
            [indexes addObject:[NSNumber numberWithUnsignedInteger:i]];
            [limits addObject:[NSNumber numberWithUnsignedInteger:openingLimit]];
        }
    }
}

- (NSArray<SKAskRetrievedChunk *> *)retrieveChunksForQuery:(NSString *)query tokenBudget:(NSUInteger)tokenBudget currentPageIndex:(NSUInteger)currentPageIndex focus:(SKAskRetrievalFocus)focus {
    NSUInteger n = [_chunks count], hitCount, i, candidateCount = 0, selectedCount = 0, remaining = tokenBudget, minimumCost = NSUIntegerMax;
    NSMutableArray *rankings = [NSMutableArray array], *weights = [NSMutableArray array];
    NSArray *keywordRanking, *semanticRanking, *fused, *fusedScores = nil;
    NSMutableArray *result;
    double *ownScores;
    SKAskSelectionCandidate *candidates;
    SKAskRankedItem *selected;
    uint8_t *isSelected;

    if (n == 0 || tokenBudget == 0)
        return [NSArray array];
    if (query == nil)
        query = @"";

    // BM25 scores kept per chunk for SKAskRetrievedChunk.keywordScore
    double *keywordScores = calloc(n, sizeof(double));
    if (keywordScores == NULL)
        return [NSArray array];
    keywordRanking = [self keywordRankingForQuery:query scores:keywordScores];
    NSMutableData *keywordScoreData = [NSMutableData dataWithBytesNoCopy:keywordScores length:n * sizeof(double) freeWhenDone:YES];
    const double *keywordScoreOf = [keywordScoreData bytes];
    NSSet<NSString *> *queryTerms = [[self class] significantTermsForString:query];
    NSUInteger queryTermCount = [queryTerms count];
    semanticRanking = [self semanticRankingForQuery:query];
    if ([keywordRanking count] > 0) {
        [rankings addObject:keywordRanking];
        [weights addObject:[NSNumber numberWithDouble:SKAskKeywordRankWeight]];
    }
    if ([semanticRanking count] > 0) {
        [rankings addObject:semanticRanking];
        [weights addObject:[NSNumber numberWithDouble:SKAskSemanticRankWeight]];
    }
    fused = [[self class] fuseRankings:rankings weights:weights k:SKAskRankFusionK scores:&fusedScores];
    hitCount = [fused count];
    if (currentPageIndex < _pageCount && focus == SKAskRetrievalFocusGeneral && hitCount > SKAskReaderPagePromotedRank) {
        // A light hint: the best hit on or next to the reader's page moves up
        // to third place if it is lower, taking the score of the hit it
        // overtakes (scores stay ordered). Only one chunk moves, the two best
        // hits keep their places, and pages that do not match are not added.
        for (i = SKAskReaderPagePromotedRank + 1; i < hitCount; i++) {
            NSUInteger index = [[fused objectAtIndex:i] unsignedIntegerValue], page = [[_chunks objectAtIndex:index] pageIndex];
            if (page + 1 >= currentPageIndex && page <= currentPageIndex + 1)
                break;
        }
        NSUInteger j;
        for (j = 0; j <= SKAskReaderPagePromotedRank; j++) {
            NSUInteger page = [[_chunks objectAtIndex:[[fused objectAtIndex:j] unsignedIntegerValue]] pageIndex];
            if (page + 1 >= currentPageIndex && page <= currentPageIndex + 1)
                i = hitCount; // already near the top
        }
        if (i < hitCount) {
            NSMutableArray *order = [fused mutableCopy], *scores = [fusedScores mutableCopy];
            id item = [order objectAtIndex:i];
            [order removeObjectAtIndex:i];
            [scores removeObjectAtIndex:i];
            [order insertObject:item atIndex:SKAskReaderPagePromotedRank];
            [scores insertObject:[scores objectAtIndex:SKAskReaderPagePromotedRank] atIndex:SKAskReaderPagePromotedRank];
            fused = order;
            fusedScores = scores;
        }
    }

    ownScores = calloc(n, sizeof(double));
    isSelected = calloc(n, sizeof(uint8_t));
    if (ownScores == NULL || isSelected == NULL) {
        free(ownScores);
        free(isSelected);
        return [NSArray array];
    }
    for (i = 0; i < hitCount; i++)
        ownScores[[[fused objectAtIndex:i] unsignedIntegerValue]] = [[fusedScores objectAtIndex:i] doubleValue];

    // The whole document fits: send all of it, ranked by relevance where known.
    if (_totalChunkTokens <= tokenBudget) {
        NSUInteger *ranks = calloc(n, sizeof(NSUInteger));
        NSUInteger nextRank = 0;
        result = [NSMutableArray arrayWithCapacity:n];
        if (ranks) {
            for (i = 0; i < hitCount; i++) {
                NSUInteger index = [[fused objectAtIndex:i] unsignedIntegerValue];
                ranks[index] = nextRank++;
                isSelected[index] = 1;
            }
            for (i = 0; i < n; i++) {
                if (isSelected[i] == 0)
                    ranks[i] = nextRank++;
                [result addObject:[[SKAskRetrievedChunk alloc] initWithChunk:[_chunks objectAtIndex:i] score:ownScores[i] rank:ranks[i] keywordScore:keywordScoreOf[i]
                                                         matchedQueryTermCount:keywordScoreOf[i] > 0.0 ? SKAskMatchedTermCount(queryTerms, [[_chunks objectAtIndex:i] text]) : 0
                                                                queryTermCount:queryTermCount]];
            }
            free(ranks);
        }
        free(ownScores);
        free(isSelected);
        return result;
    }

    NSMutableArray<NSNumber *> *reserved = [NSMutableArray array], *reservedLimits = [NSMutableArray array];
    [self getReservedChunks:reserved limits:reservedLimits forFocus:focus currentPageIndex:currentPageIndex tokenBudget:tokenBudget];

    if (hitCount == 0 && [reserved count] == 0) {
        free(ownScores);
        free(isSelected);
        return [NSArray array];
    }

    // Candidates: every hit at its fused rank, plus the neighbours of the
    // strongest hits, interleaved after them so a strong passage is read in
    // context before weaker hits are added.
    candidates = malloc((3 * hitCount + 1) * sizeof(SKAskSelectionCandidate));
    selected = malloc((n + 1) * sizeof(SKAskRankedItem));
    if (candidates == NULL || selected == NULL) {
        free(candidates);
        free(selected);
        free(ownScores);
        free(isSelected);
        return [NSArray array];
    }
    for (i = 0; i < hitCount; i++) {
        NSUInteger index = [[fused objectAtIndex:i] unsignedIntegerValue];
        double score = ownScores[index];
        candidates[candidateCount].index = index;
        candidates[candidateCount].priority = i;
        candidates[candidateCount].score = score;
        candidates[candidateCount].parent = -1;
        candidateCount++;
        if (i < SKAskNeighbourSourceHits) {
            // the following chunk continues the passage; the preceding one introduces it
            if (index + 1 < n) {
                candidates[candidateCount].index = index + 1;
                candidates[candidateCount].priority = 2.0 * i + 2.0;
                candidates[candidateCount].score = SKAskNeighbourScoreFactor * score;
                candidates[candidateCount].parent = (NSInteger)index;
                candidateCount++;
            }
            if (index > 0) {
                candidates[candidateCount].index = index - 1;
                candidates[candidateCount].priority = 2.0 * i + 2.5;
                candidates[candidateCount].score = SKAskNeighbourScoreFactor * score;
                candidates[candidateCount].parent = (NSInteger)index;
                candidateCount++;
            }
        }
    }
    qsort(candidates, candidateCount, sizeof(SKAskSelectionCandidate), SKAskCompareCandidates);

    for (i = 0; i < n; i++) {
        if (_chunkTokens[i] < minimumCost)
            minimumCost = _chunkTokens[i];
    }

    // Reserved chunks first, each group only up to its share of the budget.
    for (i = 0; i < [reserved count]; i++) {
        NSUInteger index = [[reserved objectAtIndex:i] unsignedIntegerValue], cost = _chunkTokens[index];
        NSUInteger used = tokenBudget - remaining, limit = [[reservedLimits objectAtIndex:i] unsignedIntegerValue];
        if (isSelected[index] || cost > remaining || used + cost > limit)
            continue;
        isSelected[index] = 1;
        selected[selectedCount].index = index;
        selected[selectedCount].score = ownScores[index];
        if (selectedCount > 0 && selected[selectedCount].score > selected[selectedCount - 1].score)
            selected[selectedCount].score = selected[selectedCount - 1].score;
        selectedCount++;
        remaining -= cost;
    }

    for (i = 0; i < candidateCount && remaining >= minimumCost; i++) {
        SKAskSelectionCandidate candidate = candidates[i];
        NSUInteger index = candidate.index, cost = _chunkTokens[index], s;
        NSUInteger replaced = NSNotFound;
        BOOL duplicate = NO;
        if (isSelected[index])
            continue;
        if (candidate.parent >= 0 && isSelected[candidate.parent] == 0)
            continue;
        // Skip text that adds (almost) nothing new, such as the repeated
        // build steps of a slide. When the candidate is a more complete
        // version of a selected chunk (a later build), it replaces it.
        if ([_keywordIndex distinctTermCountOfDocument:index] >= SKAskNearDuplicateMinimumTerms) {
            for (s = 0; s < selectedCount && duplicate == NO; s++) {
                if ([_keywordIndex containmentOfDocument:index inDocument:selected[s].index] >= SKAskNearDuplicateContainment)
                    duplicate = YES;
                else if (replaced == NSNotFound && [_keywordIndex containmentOfDocument:selected[s].index inDocument:index] >= SKAskNearDuplicateContainment && [_keywordIndex containmentOfDocument:index inDocument:selected[s].index] >= 0.5)
                    replaced = s;
            }
        }
        if (duplicate)
            continue;
        if (replaced != NSNotFound) {
            NSUInteger oldIndex = selected[replaced].index, oldCost = _chunkTokens[oldIndex];
            if (cost > remaining + oldCost)
                continue;
            isSelected[oldIndex] = 0;
            isSelected[index] = 1;
            selected[replaced].index = index;
            remaining = remaining + oldCost - cost;
            continue;
        }
        if (cost > remaining)
            continue;
        isSelected[index] = 1;
        selected[selectedCount].index = index;
        selected[selectedCount].score = MAX(candidate.score, ownScores[index]);
        // ranks follow selection order; keep scores consistent with them
        if (selectedCount > 0 && selected[selectedCount].score > selected[selectedCount - 1].score)
            selected[selectedCount].score = selected[selectedCount - 1].score;
        selectedCount++;
        remaining -= cost;
    }

    {
        // document order
        NSUInteger *rankOfChunk = calloc(n, sizeof(NSUInteger));
        double *scoreOfChunk = calloc(n, sizeof(double));
        result = [NSMutableArray arrayWithCapacity:selectedCount];
        if (rankOfChunk && scoreOfChunk) {
            for (i = 0; i < selectedCount; i++) {
                rankOfChunk[selected[i].index] = i;
                scoreOfChunk[selected[i].index] = selected[i].score;
            }
            for (i = 0; i < n; i++) {
                if (isSelected[i])
                    [result addObject:[[SKAskRetrievedChunk alloc] initWithChunk:[_chunks objectAtIndex:i] score:scoreOfChunk[i] rank:rankOfChunk[i] keywordScore:keywordScoreOf[i]
                                                             matchedQueryTermCount:keywordScoreOf[i] > 0.0 ? SKAskMatchedTermCount(queryTerms, [[_chunks objectAtIndex:i] text]) : 0
                                                                    queryTermCount:queryTermCount]];
            }
        }
        free(rankOfChunk);
        free(scoreOfChunk);
    }

    free(candidates);
    free(selected);
    free(ownScores);
    free(isSelected);
    return result;
}

@end
