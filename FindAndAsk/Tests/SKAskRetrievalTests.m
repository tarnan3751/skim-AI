//
//  SKAskRetrievalTests.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskTest.h"
#import "SKAskChunk.h"
#import "SKAskDocumentIndex_Private.h"

// Deterministic filler made of pseudo-words that never match test queries.
static NSString *SKAskRetrievalFiller(NSUInteger wordCount, NSUInteger seed) {
    static NSArray *syllables = nil;
    NSMutableString *text = [NSMutableString string];
    NSUInteger state = seed * 2654435761u + 7, i;
    if (syllables == nil)
        syllables = [@"ka lo mi ne su ta ri po fe gu ba do vi ze ho ju ly ra si to" componentsSeparatedByString:@" "];
    for (i = 0; i < wordCount; i++) {
        NSUInteger k;
        state = state * 1103515245u + 12345u;
        for (k = 0; k < 3; k++)
            [text appendString:[syllables objectAtIndex:((state >> (8 + 5 * k)) % [syllables count])]];
        if ((i % 17) == 16)
            [text appendString:@". "];
        else
            [text appendString:((state >> 3) % 11 == 0) ? @"\n" : @" "];
    }
    [text appendString:@"."];
    return text;
}

static NSArray *SKAskRetrievalDocument(NSUInteger pageCount, NSDictionary<NSNumber *, NSString *> *insertions) {
    NSMutableArray *pages = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < pageCount; i++) {
        NSString *insertion = [insertions objectForKey:[NSNumber numberWithUnsignedInteger:i]];
        NSString *filler = SKAskRetrievalFiller(380, i + 1);
        if (insertion)
            [pages addObject:[NSString stringWithFormat:@"%@ %@ %@", SKAskRetrievalFiller(150, i + 1000), insertion, filler]];
        else
            [pages addObject:filler];
    }
    return pages;
}

static NSUInteger SKAskTokensOfResult(NSArray<SKAskRetrievedChunk *> *result) {
    NSUInteger tokens = 0;
    for (SKAskRetrievedChunk *retrieved in result)
        tokens += [SKAskDocumentIndex estimatedTokenCountForString:[[retrieved chunk] text]];
    return tokens;
}

static BOOL SKAskIsDocumentOrder(NSArray<SKAskRetrievedChunk *> *result) {
    NSUInteger i;
    for (i = 1; i < [result count]; i++) {
        if ([[[result objectAtIndex:i] chunk] chunkIndex] <= [[[result objectAtIndex:i - 1] chunk] chunkIndex])
            return NO;
    }
    return YES;
}

static SKAskRetrievedChunk *SKAskResultWithRank(NSArray<SKAskRetrievedChunk *> *result, NSUInteger rank) {
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([retrieved rank] == rank)
            return retrieved;
    }
    return nil;
}

static BOOL SKAskResultContainsText(NSArray<SKAskRetrievedChunk *> *result, NSString *text) {
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([[[retrieved chunk] text] rangeOfString:text].location != NSNotFound)
            return YES;
    }
    return NO;
}

static SKAskDocumentIndex *SKAskKeywordIndex(NSArray *pages) {
    return [[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
}

SKASK_TEST(retrieval_rank_fusion) {
    NSArray *scores = nil;
    NSArray *fused = [SKAskDocumentIndex fuseRankings:[NSArray arrayWithObjects:
                                                       [NSArray arrayWithObjects:@1, @2, @3, nil],
                                                       [NSArray arrayWithObjects:@3, @1, @4, nil], nil]
                                              weights:nil k:60.0 scores:&scores];
    // 1: 1/61 + 1/62, 3: 1/63 + 1/61, 2: 1/62, 4: 1/63
    SKAskAssertEqualObjects(fused, ([NSArray arrayWithObjects:@1, @3, @2, @4, nil]));
    SKAskAssertEqualDouble([[scores objectAtIndex:0] doubleValue], 1.0 / 61 + 1.0 / 62, 1e-12);
    SKAskAssertEqualDouble([[scores objectAtIndex:3] doubleValue], 1.0 / 63, 1e-12);
    // weights
    fused = [SKAskDocumentIndex fuseRankings:[NSArray arrayWithObjects:[NSArray arrayWithObjects:@1, nil], [NSArray arrayWithObjects:@2, nil], nil]
                                     weights:[NSArray arrayWithObjects:@0.5, @1.0, nil] k:60.0 scores:NULL];
    SKAskAssertEqualObjects(fused, ([NSArray arrayWithObjects:@2, @1, nil]));
    // duplicates within one ranking count once; ties go to the lower index
    fused = [SKAskDocumentIndex fuseRankings:[NSArray arrayWithObjects:[NSArray arrayWithObjects:@5, @5, nil], [NSArray arrayWithObjects:@4, nil], nil] weights:nil k:60.0 scores:&scores];
    SKAskAssertEqualObjects(fused, ([NSArray arrayWithObjects:@4, @5, nil]));
    SKAskAssertEqualInt([[SKAskDocumentIndex fuseRankings:[NSArray array] weights:nil k:60.0 scores:NULL] count], 0);
}

SKASK_TEST(retrieval_best_chunk_first_with_neighbours_in_document_order) {
    NSArray *pages = SKAskRetrievalDocument(200, [NSDictionary dictionaryWithObject:@"The quokka protocol guarantees eventual consistency between replicas." forKey:@120]);
    SKAskDocumentIndex *index = SKAskKeywordIndex(pages);
    NSArray *result = [index retrieveChunksForQuery:@"How does the quokka protocol work?" tokenBudget:3000];
    SKAskRetrievedChunk *top = SKAskResultWithRank(result, 0);
    NSUInteger topIndex;
    SKAskAssertNotNil(index);
    SKAskAssertFalse([index usesSemanticSearch]);
    SKAskAssertTrue([index estimatedTokenCount] > 3000);
    SKAskAssertNotNil(top);
    SKAskAssertEqualInt([[top chunk] pageIndex], 120);
    SKAskAssertTrue([[[top chunk] text] rangeOfString:@"quokka"].location != NSNotFound);
    SKAskAssertTrue(SKAskIsDocumentOrder(result));
    SKAskAssertTrue(SKAskTokensOfResult(result) <= 3000);
    // the passage is read in context: both neighbours of the only hit
    topIndex = [[top chunk] chunkIndex];
    SKAskAssertEqualInt([result count], 3);
    SKAskAssertEqualInt([[[result objectAtIndex:0] chunk] chunkIndex], topIndex - 1);
    SKAskAssertEqualInt([[[result objectAtIndex:2] chunk] chunkIndex], topIndex + 1);
    // scores never increase with rank
    for (SKAskRetrievedChunk *retrieved in result) {
        SKAskRetrievedChunk *next = SKAskResultWithRank(result, [retrieved rank] + 1);
        SKAskAssertTrue([retrieved score] > 0.0);
        if (next)
            SKAskAssertTrue([next score] <= [retrieved score]);
    }
}

SKASK_TEST(retrieval_budget_limits_selection) {
    NSDictionary *insertions = [NSDictionary dictionaryWithObjectsAndKeys:
                                @"The lemur lemur lemur sleeps all day.", @10,
                                @"A lemur was seen.", @50,
                                @"Lemur facts: a lemur is a primate.", @150, nil];
    SKAskDocumentIndex *index = SKAskKeywordIndex(SKAskRetrievalDocument(200, insertions));
    NSArray *result = [index retrieveChunksForQuery:@"lemur" tokenBudget:100000 / 10];
    NSUInteger cost, budget;
    SKAskAssertTrue(SKAskResultContainsText(result, @"sleeps all day"));
    SKAskAssertTrue(SKAskResultContainsText(result, @"was seen"));
    SKAskAssertTrue(SKAskResultContainsText(result, @"primate"));
    SKAskAssertTrue(SKAskIsDocumentOrder(result));
    SKAskAssertTrue([[[SKAskResultWithRank(result, 0) chunk] text] rangeOfString:@"sleeps"].location != NSNotFound);
    // a budget for exactly the best chunk returns only that chunk
    cost = [SKAskDocumentIndex estimatedTokenCountForString:[[SKAskResultWithRank(result, 0) chunk] text]];
    result = [index retrieveChunksForQuery:@"lemur" tokenBudget:cost];
    SKAskAssertEqualInt([result count], 1);
    SKAskAssertTrue(SKAskResultContainsText(result, @"sleeps all day"));
    // budgets are never exceeded
    for (budget = 1; budget < 5000; budget = budget * 3 + 7) {
        result = [index retrieveChunksForQuery:@"lemur primate" tokenBudget:budget];
        SKAskAssertTrue(SKAskTokensOfResult(result) <= budget);
        SKAskAssertTrue(SKAskIsDocumentOrder(result));
    }
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"lemur" tokenBudget:0] count], 0);
}

SKASK_TEST(retrieval_whole_document_when_it_fits) {
    NSArray *pages = [NSArray arrayWithObjects:@"Chapter one is about kernels and their schedulers.", @"", @"Chapter two covers file systems.", @"Chapter three covers networking.", nil];
    SKAskDocumentIndex *index = SKAskKeywordIndex(pages);
    NSArray *result = [index retrieveChunksForQuery:@"file systems" tokenBudget:12000];
    NSMutableIndexSet *ranks = [NSMutableIndexSet indexSet];
    SKAskAssertEqualInt([result count], [[index chunks] count]);
    SKAskAssertEqualInt([result count], 3);
    SKAskAssertTrue(SKAskIsDocumentOrder(result));
    for (SKAskRetrievedChunk *retrieved in result)
        [ranks addIndex:[retrieved rank]];
    SKAskAssertTrue([ranks isEqualToIndexSet:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 3)]]);
    SKAskAssertEqualInt([[SKAskResultWithRank(result, 0) chunk] pageIndex], 2);
    // even a question with no keywords gets the whole (small) document
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"What is this about?" tokenBudget:12000] count], 3);
}

SKASK_TEST(retrieval_nothing_relevant_is_empty) {
    SKAskDocumentIndex *index = SKAskKeywordIndex(SKAskRetrievalDocument(50, nil));
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"What is it about?" tokenBudget:2000] count], 0);
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"armadillo" tokenBudget:2000] count], 0);
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"" tokenBudget:2000] count], 0);
}

SKASK_TEST(retrieval_document_without_text) {
    SKAskDocumentIndex *index = SKAskKeywordIndex([NSArray arrayWithObjects:@"", @" \n ", @"", nil]);
    SKAskAssertNotNil(index);
    SKAskAssertFalse([index hasText]);
    SKAskAssertEqualInt([index pageCount], 3);
    SKAskAssertEqualInt([[index chunks] count], 0);
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"anything" tokenBudget:12000] count], 0);
    index = SKAskKeywordIndex([NSArray array]);
    SKAskAssertNotNil(index);
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"anything" tokenBudget:12000] count], 0);
}

SKASK_TEST(retrieval_skips_near_duplicates) {
    // three builds of the same slide, each one chunk, among other pages
    NSString *slide = @"Narwhal migration: pods travel north each spring, following the ice edge, feeding on cod and squid along the way.";
    NSMutableArray *pages = [SKAskRetrievalDocument(40, nil) mutableCopy];
    NSArray *result;
    NSUInteger count = 0;
    [pages replaceObjectAtIndex:20 withObject:slide];
    [pages replaceObjectAtIndex:21 withObject:[slide stringByAppendingString:@" Calves stay close."]];
    [pages replaceObjectAtIndex:22 withObject:slide];
    result = [SKAskKeywordIndex(pages) retrieveChunksForQuery:@"narwhal migration" tokenBudget:3000];
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([[[retrieved chunk] text] rangeOfString:@"Narwhal"].location != NSNotFound)
            count++;
    }
    SKAskAssertEqualInt(count, 1);
    // the most complete build wins
    SKAskAssertTrue(SKAskResultContainsText(result, @"Calves"));
}

SKASK_TEST(retrieval_performance_smoke) {
    NSMutableDictionary *insertions = [NSMutableDictionary dictionary];
    NSArray *pages, *queries = [NSArray arrayWithObjects:@"What does the okapi eat?", @"quokka consistency", @"how do lemurs sleep", @"zebra stripes and camouflage", @"kalomi sutari", @"What is the difference between a mutex and a semaphore?", nil];
    NSDate *start;
    NSTimeInterval buildTime, queryTime;
    SKAskDocumentIndex *index;
    NSUInteger i, round;
    for (i = 0; i < 1800; i += 37)
        [insertions setObject:@"The okapi eats leaves; zebra stripes confuse flies; a mutex is not a semaphore." forKey:[NSNumber numberWithUnsignedInteger:i]];
    pages = SKAskRetrievalDocument(1800, insertions);
    start = [NSDate date];
    index = SKAskKeywordIndex(pages);
    buildTime = -[start timeIntervalSinceNow];
    SKAskAssertTrue([[index chunks] count] >= 3500);
    start = [NSDate date];
    for (round = 0; round < 5; round++) {
        for (NSString *query in queries) {
            NSArray *result = [index retrieveChunksForQuery:query tokenBudget:12000];
            SKAskAssertTrue(SKAskTokensOfResult(result) <= 12000);
        }
    }
    queryTime = -[start timeIntervalSinceNow] / (5 * [queries count]);
    printf("      perf: %lu pages, %lu chunks, build %.2f s, %.1f ms per query (BM25 only)\n", (unsigned long)[pages count], (unsigned long)[[index chunks] count], buildTime, 1000.0 * queryTime);
    SKAskAssertTrue(queryTime < 0.2);
    SKAskAssertTrue(buildTime < 30.0);
}

static BOOL SKAskResultHasPage(NSArray<SKAskRetrievedChunk *> *result, NSUInteger page) {
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([[retrieved chunk] pageIndex] == page)
            return YES;
    }
    return NO;
}

SKASK_TEST(retrieval_current_page_focus_takes_the_page_and_its_neighbours) {
    NSDictionary *insertions = @{@150: @"The quokka protocol guarantees eventual consistency."};
    SKAskDocumentIndex *index = SKAskKeywordIndex(SKAskRetrievalDocument(200, insertions));
    // a question made of stopwords only: nothing matches by relevance
    NSArray *plain = [index retrieveChunksForQuery:@"explain this page" tokenBudget:6000];
    SKAskAssertEqualInt([plain count], 0);
    NSArray *result = [index retrieveChunksForQuery:@"explain this page" tokenBudget:6000 currentPageIndex:40 focus:SKAskRetrievalFocusCurrentPage];
    SKAskAssertTrue([result count] > 0);
    SKAskAssertTrue(SKAskResultHasPage(result, 40));
    SKAskAssertTrue(SKAskResultHasPage(result, 41));
    SKAskAssertTrue(SKAskIsDocumentOrder(result));
    SKAskAssertTrue(SKAskTokensOfResult(result) <= 6000);
    // every chunk of page 40 is in (it is well under half the budget)
    for (SKAskChunk *chunk in [index chunks]) {
        if ([chunk pageIndex] == 40) {
            BOOL found = NO;
            for (SKAskRetrievedChunk *retrieved in result)
                found = found || [retrieved chunk] == chunk;
            SKAskAssertTrue(found);
        }
    }
    // a strong match elsewhere still fits in the rest of the budget
    NSArray *withHit = [index retrieveChunksForQuery:@"what does this page say about the quokka protocol" tokenBudget:6000 currentPageIndex:40 focus:SKAskRetrievalFocusCurrentPage];
    SKAskAssertTrue(SKAskResultHasPage(withHit, 40));
    SKAskAssertTrue(SKAskResultContainsText(withHit, @"quokka"));
    // the reserved part stays within 70% of the budget
    NSUInteger near = 0;
    for (SKAskRetrievedChunk *retrieved in result)
        near += [SKAskDocumentIndex estimatedTokenCountForString:[[retrieved chunk] text]];
    SKAskAssertTrue(near <= (NSUInteger)(0.7 * 6000));
    // no current page: General
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"explain this page" tokenBudget:6000 currentPageIndex:NSNotFound focus:SKAskRetrievalFocusCurrentPage] count], 0);
    SKAskAssertEqualInt([[index retrieveChunksForQuery:@"explain this page" tokenBudget:6000 currentPageIndex:5000 focus:SKAskRetrievalFocusCurrentPage] count], 0);
}

SKASK_TEST(retrieval_reader_page_is_only_a_hint_for_general_questions) {
    // many weak matches, one strong one; the reader is on a weak one far away
    NSMutableDictionary *insertions = [NSMutableDictionary dictionary];
    NSUInteger page;
    for (page = 30; page < 190; page += 5)
        [insertions setObject:@"A lemur was mentioned once." forKey:[NSNumber numberWithUnsignedInteger:page]];
    [insertions setObject:@"The lemur lemur lemur sleeps all day. Lemur habits are well studied." forKey:@20];
    SKAskDocumentIndex *index = SKAskKeywordIndex(SKAskRetrievalDocument(200, insertions));
    NSArray *result = [index retrieveChunksForQuery:@"lemur" tokenBudget:1500 currentPageIndex:150 focus:SKAskRetrievalFocusGeneral];
    SKAskAssertTrue(SKAskResultContainsText(result, @"sleeps all day"));
    SKAskAssertEqualInt([[SKAskResultWithRank(result, 0) chunk] pageIndex], 20);
    SKAskAssertTrue(SKAskResultHasPage(result, 150));
    NSArray *without = [index retrieveChunksForQuery:@"lemur" tokenBudget:1500 currentPageIndex:NSNotFound focus:SKAskRetrievalFocusGeneral];
    SKAskAssertFalse(SKAskResultHasPage(without, 150));
}

SKASK_TEST(retrieval_whole_document_focus_reserves_the_opening) {
    NSMutableDictionary *insertions = [NSMutableDictionary dictionaryWithObject:@"Our main finding concerns the quokka protocol." forKey:@120];
    NSMutableArray *pages = [SKAskRetrievalDocument(200, insertions) mutableCopy];
    [pages replaceObjectAtIndex:0 withObject:@"A Study of Marsupial Consensus. Abstract: we present a protocol."];
    SKAskDocumentIndex *index = SKAskKeywordIndex(pages);
    NSArray *result = [index retrieveChunksForQuery:@"main finding quokka" tokenBudget:6000 currentPageIndex:NSNotFound focus:SKAskRetrievalFocusWholeDocument];
    SKAskAssertTrue(SKAskResultContainsText(result, @"Marsupial Consensus"));
    SKAskAssertTrue(SKAskResultContainsText(result, @"quokka"));
    SKAskAssertTrue(SKAskTokensOfResult(result) <= 6000);
    SKAskAssertTrue(SKAskIsDocumentOrder(result));
    NSUInteger opening = 0;
    for (SKAskRetrievedChunk *retrieved in result) {
        if ([[retrieved chunk] pageIndex] < 5)
            opening += [SKAskDocumentIndex estimatedTokenCountForString:[[retrieved chunk] text]];
    }
    SKAskAssertTrue(opening <= (NSUInteger)(0.3 * 6000));
    SKAskAssertEqualObjects([index labelForPageIndex:0], @"1");
    SKAskAssertNil([index labelForPageIndex:200]);
}
