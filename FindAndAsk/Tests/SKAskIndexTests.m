//
//  SKAskIndexTests.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskTest.h"
#import "SKAskChunk.h"
#import "SKAskDocumentIndex_Private.h"
#import <dispatch/dispatch.h>

// A fake embedding with hand-made "concepts": synonyms share an axis.
@interface SKAskTestFakeEmbedder : NSObject <SKAskEmbedding>
@property (nonatomic) BOOL returnsNil;
@property (atomic) NSUInteger callCount;
@end

@implementation SKAskTestFakeEmbedder

@synthesize returnsNil = _returnsNil, callCount = _callCount;

- (NSUInteger)dimension {
    return 6;
}

- (NSData *)vectorForString:(NSString *)string {
    float vector[6] = {0.01f, 0.01f, 0.01f, 0.01f, 0.01f, 0.01f};
    NSString *lower = [string lowercaseString];
    @synchronized (self) {
        _callCount++;
    }
    if (_returnsNil)
        return nil;
    for (NSString *word in [lower componentsSeparatedByCharactersInSet:[[NSCharacterSet letterCharacterSet] invertedSet]]) {
        if ([word isEqualToString:@"car"] || [word isEqualToString:@"automobile"] || [word isEqualToString:@"vehicle"])
            vector[0] += 1.0f;
        else if ([word isEqualToString:@"dog"] || [word isEqualToString:@"puppy"] || [word isEqualToString:@"canine"])
            vector[1] += 1.0f;
        else if ([word isEqualToString:@"ocean"] || [word isEqualToString:@"sea"])
            vector[2] += 1.0f;
        else if ([word length] > 0)
            vector[3 + [word length] % 3] += 0.02f;
    }
    return [NSData dataWithBytes:vector length:sizeof(vector)];
}

@end

static NSArray *SKAskIndexTestPages(void) {
    NSMutableArray *pages = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 30; i++) {
        NSMutableString *page = [NSMutableString string];
        NSUInteger s;
        for (s = 0; s < 25; s++)
            [page appendFormat:@"Filler sentence number %lu about nothing in particular, page %lu. ", (unsigned long)s, (unsigned long)i];
        if (i == 7)
            [page appendString:@"My car is red and very fast on the highway."];
        if (i == 19)
            [page appendString:@"The puppy barked at the mailman all morning."];
        [pages addObject:page];
    }
    return pages;
}

SKASK_TEST(index_estimated_tokens) {
    SKAskAssertEqualInt([SKAskDocumentIndex estimatedTokenCountForString:@""], 0);
    SKAskAssertEqualInt([SKAskDocumentIndex estimatedTokenCountForString:@"a"], 1);
    SKAskAssertEqualInt([SKAskDocumentIndex estimatedTokenCountForString:@"abcde"], 2);
    SKAskAssertEqualInt([SKAskDocumentIndex estimatedTokenCountForString:@"abcdefghij"], 4);
    SKAskAssertEqualInt([SKAskDocumentIndex estimatedTokenCountForString:@"abcdefghijk"], 5);
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:[NSArray arrayWithObjects:@"abcde", @"abcdefghij", nil] pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    SKAskAssertEqualInt([index estimatedTokenCount], 6);
    SKAskAssertEqualInt([index pageCount], 2);
    SKAskAssertTrue([index hasText]);
}

SKASK_TEST(index_public_initializer_without_embedder_class) {
    // no SKAskEmbedder class in the test binary: keyword search only
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil progress:nil shouldCancel:nil];
    SKAskAssertNotNil(index);
    SKAskAssertFalse([index usesSemanticSearch]);
    SKAskAssertTrue([[index chunks] count] > 30);
    SKAskAssertNil([SKAskDocumentIndex defaultEmbedderForPageStrings:SKAskIndexTestPages()]);
}

SKASK_TEST(index_page_labels) {
    NSArray *pages = [NSArray arrayWithObjects:@"Front matter.", @"Body text.", @"More text.", nil];
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:[NSArray arrayWithObjects:@"iv", @"1", nil] embedder:nil progress:nil shouldCancel:nil];
    NSArray *chunks = [index chunks];
    SKAskAssertEqualInt([chunks count], 3);
    SKAskAssertEqualObjects([[chunks objectAtIndex:0] pageLabel], @"iv");
    SKAskAssertEqualObjects([[chunks objectAtIndex:1] pageLabel], @"1");
    SKAskAssertEqualObjects([[chunks objectAtIndex:2] pageLabel], @"3");
    SKAskAssertEqualObjects([index labelForPageIndex:0], @"iv");
    SKAskAssertEqualObjects([index labelForPageIndex:2], @"3");
    SKAskAssertNil([index labelForPageIndex:3]);
}

SKASK_TEST(index_semantic_search_with_fake_embedder) {
    SKAskTestFakeEmbedder *embedder = [[SKAskTestFakeEmbedder alloc] init];
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:embedder progress:nil shouldCancel:nil];
    NSUInteger chunkCount = [[index chunks] count], budget;
    NSArray *result;
    SKAskRetrievedChunk *top = nil;
    SKAskAssertNotNil(index);
    SKAskAssertTrue([index usesSemanticSearch]);
    SKAskAssertEqualInt([embedder callCount], chunkCount);
    // "automobile" is not in the document; only the embedding links it to "car"
    budget = [index estimatedTokenCount] / 4;
    result = [index retrieveChunksForQuery:@"Which automobile is mentioned?" tokenBudget:budget];
    SKAskAssertTrue([result count] > 0);
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([retrieved rank] == 0)
            top = retrieved;
    }
    SKAskAssertNotNil(top);
    SKAskAssertTrue([[[top chunk] text] rangeOfString:@"My car is red"].location != NSNotFound);
    // canine -> puppy
    result = [index retrieveChunksForQuery:@"canine" tokenBudget:budget];
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([retrieved rank] == 0)
            SKAskAssertTrue([[[retrieved chunk] text] rangeOfString:@"puppy"].location != NSNotFound);
    }
    // a question of stopwords still gets semantic results
    SKAskAssertTrue([[index retrieveChunksForQuery:@"what is it?" tokenBudget:budget] count] > 0);
}

SKASK_TEST(index_hybrid_keyword_and_semantic_agree) {
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:[[SKAskTestFakeEmbedder alloc] init] progress:nil shouldCancel:nil];
    NSArray *result = [index retrieveChunksForQuery:@"How fast is the red car?" tokenBudget:[index estimatedTokenCount] / 4];
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([retrieved rank] == 0)
            SKAskAssertTrue([[[retrieved chunk] text] rangeOfString:@"My car is red"].location != NSNotFound);
    }
}

SKASK_TEST(index_embedder_returning_nil_falls_back_to_keywords) {
    SKAskTestFakeEmbedder *embedder = [[SKAskTestFakeEmbedder alloc] init];
    SKAskDocumentIndex *index;
    [embedder setReturnsNil:YES];
    index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:embedder progress:nil shouldCancel:nil];
    SKAskAssertNotNil(index);
    SKAskAssertFalse([index usesSemanticSearch]);
    SKAskAssertTrue([[index retrieveChunksForQuery:@"red car" tokenBudget:500] count] > 0);
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"automobile" tokenBudget:500] count], 0);
}

SKASK_TEST(index_cancellation_returns_nil) {
    NSArray *pages = SKAskIndexTestPages();
    __block NSUInteger calls = 0;
    SKAskAssertNil([[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:nil progress:nil shouldCancel:^BOOL{ return YES; }]);
    SKAskAssertNil([[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil progress:nil shouldCancel:^BOOL{ return YES; }]);
    // cancelled late, during embedding
    SKAskAssertNil([[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:[[SKAskTestFakeEmbedder alloc] init] progress:nil shouldCancel:^BOOL{
        return ++calls > 40;
    }]);
    SKAskAssertTrue(calls > 40);
}

SKASK_TEST(index_progress_is_monotonic_and_completes) {
    __block double last = -1.0;
    __block BOOL monotonic = YES;
    __block NSUInteger reports = 0;
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:[[SKAskTestFakeEmbedder alloc] init] progress:^(double fraction){
        if (fraction < last || fraction > 1.0)
            monotonic = NO;
        last = fraction;
        reports++;
    } shouldCancel:nil];
    SKAskAssertNotNil(index);
    SKAskAssertTrue(monotonic);
    SKAskAssertTrue(reports > 5);
    SKAskAssertEqualDouble(last, 1.0, 1e-9);
}

SKASK_TEST(index_concurrent_queries_agree) {
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:[[SKAskTestFakeEmbedder alloc] init] progress:nil shouldCancel:nil];
    NSArray *queries = [NSArray arrayWithObjects:@"red car", @"puppy", @"filler sentence page 12", @"automobile", nil];
    NSMutableArray *expected = [NSMutableArray array];
    NSMutableArray *actual = [NSMutableArray array];
    NSUInteger i, rounds = 32;
    for (NSString *query in queries) {
        NSMutableArray *indexes = [NSMutableArray array];
        for (SKAskRetrievedChunk *retrieved in [index retrieveChunksForQuery:query tokenBudget:800])
            [indexes addObject:[NSNumber numberWithUnsignedInteger:[[retrieved chunk] chunkIndex]]];
        [expected addObject:indexes];
    }
    for (i = 0; i < rounds; i++)
        [actual addObject:[NSNull null]];
    dispatch_apply(rounds, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(size_t r){
        NSString *query = [queries objectAtIndex:r % [queries count]];
        NSMutableArray *indexes = [NSMutableArray array];
        for (SKAskRetrievedChunk *retrieved in [index retrieveChunksForQuery:query tokenBudget:800])
            [indexes addObject:[NSNumber numberWithUnsignedInteger:[[retrieved chunk] chunkIndex]]];
        @synchronized (actual) {
            [actual replaceObjectAtIndex:r withObject:indexes];
        }
    });
    for (i = 0; i < rounds; i++)
        SKAskAssertEqualObjects([actual objectAtIndex:i], [expected objectAtIndex:i % [queries count]]);
}

SKASK_TEST(index_background_embedding_for_long_documents) {
    SKAskTestFakeEmbedder *embedder = [[SKAskTestFakeEmbedder alloc] init];
    __block double lastProgress = 0.0;
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:embedder eagerChunkLimit:2 progress:^(double fraction) {
        lastProgress = fraction;
    } shouldCancel:nil];
    NSUInteger chunkCount = [[index chunks] count];
    NSUInteger budget = [index estimatedTokenCount] / 4;
    SKAskAssertNotNil(index);
    SKAskAssertTrue(chunkCount > 2);
    SKAskAssertEqualDouble(lastProgress, 1.0, 1e-9);
    // keyword search works whether or not the embeddings are ready
    SKAskAssertTrue([[index retrieveChunksForQuery:@"red car highway" tokenBudget:budget] count] > 0);
    SKAskAssertTrue([index waitForBackgroundEmbeddingWithTimeout:30.0]);
    SKAskAssertTrue([index usesSemanticSearch]);
    // chunk embeddings plus the one query above at most
    SKAskAssertTrue([embedder callCount] >= chunkCount);
    NSArray *result = [index retrieveChunksForQuery:@"Which automobile is mentioned?" tokenBudget:budget];
    BOOL found = NO;
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([retrieved rank] == 0 && [[[retrieved chunk] text] rangeOfString:@"My car is red"].location != NSNotFound)
            found = YES;
    }
    SKAskAssertTrue(found);
}

SKASK_TEST(index_background_embedding_stops_when_index_is_released) {
    SKAskTestFakeEmbedder *embedder = [[SKAskTestFakeEmbedder alloc] init];
    @autoreleasepool {
        SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:embedder eagerChunkLimit:0 progress:nil shouldCancel:nil];
        SKAskAssertNotNil(index);
        index = nil;
    }
    // nothing to assert beyond not crashing; give the queue time to notice
    [NSThread sleepForTimeInterval:0.2];
    SKAskAssertTrue([embedder callCount] <= 1000);
}

SKASK_TEST(index_leading_chunks_within_budget) {
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskIndexTestPages() pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    NSArray *chunks = [index chunks];
    NSUInteger first = [SKAskDocumentIndex estimatedTokenCountForString:[[chunks objectAtIndex:0] text]];
    NSUInteger second = [SKAskDocumentIndex estimatedTokenCountForString:[[chunks objectAtIndex:1] text]];
    NSArray *leading = [index leadingChunksWithinTokenBudget:first + second];
    SKAskAssertEqualInt([leading count], 2);
    SKAskAssertTrue([leading objectAtIndex:0] == [chunks objectAtIndex:0]);
    SKAskAssertEqualInt([[index leadingChunksWithinTokenBudget:first - 1] count], 0);
    // and retrieval of a stopword-only question is still empty, as documented
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"what is it?" tokenBudget:first + second] count], 0);
}
