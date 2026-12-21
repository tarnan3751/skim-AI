//
//  SKAskPageImageTests.m
//  Skim - Find and Ask
//

#import "SKAskTest.h"
#import "SKAskPageImagePolicy.h"
#import "SKAskRequestBuilder.h"
#import "SKAskStreamAccumulator.h"
#import "SKAskAnswer.h"
#import "SKAskChunk.h"
#import "SKAskDocumentIndex_Private.h"

static NSArray *SKAskPages(NSArray *numbers) {
    return numbers;
}

// ranked pages that are all keyword hits
static SKAskPageImageSelection *SKAskSelect(NSString *question, NSArray *ranked, NSUInteger current, SKAskPageImagesMode mode, NSUInteger (^textLength)(NSUInteger)) {
    return [SKAskPageImagePolicy selectionForQuestion:question rankedPageIndexes:ranked keywordPageIndexes:ranked topHitPageIndex:NSNotFound currentPageIndex:current pageCount:100 textLengthOfPage:textLength mode:mode];
}

// every page an ordinary text page, except the ones listed as sparse
static NSUInteger (^SKAskTextLengths(NSArray *sparsePages))(NSUInteger) {
    return ^NSUInteger(NSUInteger page) {
        return [sparsePages containsObject:[NSNumber numberWithUnsignedInteger:page]] ? 120 : 2200;
    };
}

SKASK_TEST(page_images_visual_words) {
    NSArray *visual = @[@"What does figure 3 show?", @"Explain Fig. 2", @"what is in the TABLE?", @"Describe the diagrams",
                        @"What does the graph on the left mean?", @"explain equation (4)", @"which formulae are used",
                        @"What is in this photo", @"Read the chart", @"the schematic", @"histogram of ages"];
    NSArray *plain = @[@"What is entropy?", @"Where is the table of contents?", @"Who configured it?", @"Explain the figurehead role",
                       @"What does the author argue?", @"", @"tabletop games"];
    for (NSString *q in visual)
        SKAskAssertTrue([SKAskPageImagePolicy questionIsAboutSomethingVisual:q]);
    for (NSString *q in plain)
        SKAskAssertFalse([SKAskPageImagePolicy questionIsAboutSomethingVisual:q]);
}

SKASK_TEST(page_images_automatic_nothing_fires_gives_nothing) {
    SKAskPageImageSelection *selection = SKAskSelect(@"What is entropy?", SKAskPages(@[@10, @11, @40]), 5, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[]));
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
    SKAskAssertEqualInt([selection rules], SKAskPageImageRuleNone);
    SKAskAssertEqualObjects([selection ruleDescription], @"none");
}

SKASK_TEST(page_images_rule_1_visual_question) {
    SKAskPageImageSelection *selection = SKAskSelect(@"What does the chart show about revenue?", SKAskPages(@[@40, @12, @40, @77, @3, @90]), 20, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[]));
    // reader's page plus the best-ranked pages, at most SKAskVisualRulePageLimit, in page order
    SKAskAssertEqualObjects([selection pageIndexes], (@[@12, @20, @40, @77]));
    SKAskAssertEqualObjects([selection ruleDescription], @"visual");
    // without a known reader page: the best-ranked pages only
    selection = SKAskSelect(@"What does the chart show?", SKAskPages(@[@40, @12]), NSNotFound, SKAskPageImagesModeAutomatic, nil);
    SKAskAssertEqualObjects([selection pageIndexes], (@[@12, @40]));
}

SKASK_TEST(page_images_rule_2_reader_position) {
    SKAskPageImageSelection *selection = SKAskSelect(@"Explain this page", SKAskPages(@[@40, @12]), 20, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[]));
    SKAskAssertEqualObjects([selection pageIndexes], (@[@20]));
    SKAskAssertEqualObjects([selection ruleDescription], @"position");
    // position unknown: nothing to attach
    selection = SKAskSelect(@"Explain this page", SKAskPages(@[@40]), NSNotFound, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[]));
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
    // out of range is unknown
    selection = SKAskSelect(@"Explain this page", SKAskPages(@[@40]), 500, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[]));
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
    // "this figure" is both rules
    selection = SKAskSelect(@"What does this figure show?", SKAskPages(@[@40]), 20, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[]));
    SKAskAssertEqualObjects([selection pageIndexes], (@[@20, @40]));
    SKAskAssertEqualObjects([selection ruleDescription], @"visual+position");
}

SKASK_TEST(page_images_rule_3_sparse_pages) {
    // pages 3 and 77 are slides; 40 and 12 are text pages
    SKAskPageImageSelection *selection = SKAskSelect(@"What is the learning rate schedule?", SKAskPages(@[@40, @77, @12, @3]), 20, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[@3, @77]));
    SKAskAssertEqualObjects([selection pageIndexes], (@[@3, @77]));
    SKAskAssertEqualObjects([selection ruleDescription], @"sparse");
    // a deck of slides: only the best-ranked few
    NSArray *slides = @[@1, @2, @3, @4, @5, @6, @7, @8];
    selection = SKAskSelect(@"What is the learning rate schedule?", SKAskPages(@[@8, @7, @6, @5, @4, @3, @2, @1]), NSNotFound, SKAskPageImagesModeAutomatic, SKAskTextLengths(slides));
    SKAskAssertEqualObjects([selection pageIndexes], (@[@5, @6, @7, @8]));
    // the threshold itself
    NSUInteger (^exact)(NSUInteger) = ^NSUInteger(NSUInteger page) { return page == 1 ? SKAskSparsePageCharacterLimit - 1 : SKAskSparsePageCharacterLimit; };
    selection = SKAskSelect(@"What is the schedule?", SKAskPages(@[@1, @2]), NSNotFound, SKAskPageImagesModeAutomatic, exact);
    SKAskAssertEqualObjects([selection pageIndexes], (@[@1]));
    // no text lengths: the rule cannot fire
    selection = SKAskSelect(@"What is the schedule?", SKAskPages(@[@1, @2]), NSNotFound, SKAskPageImagesModeAutomatic, nil);
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
}

SKASK_TEST(page_images_modes_and_limits) {
    NSArray *ranked = @[@50, @51, @52, @53, @54, @55, @56, @57];
    SKAskPageImageSelection *selection = SKAskSelect(@"What is entropy?", ranked, 90, SKAskPageImagesModeAlways, SKAskTextLengths(@[]));
    SKAskAssertEqualObjects([selection pageIndexes], (@[@50, @51, @52, @53, @54, @90]));
    SKAskAssertEqualObjects([selection ruleDescription], @"always");
    selection = SKAskSelect(@"Explain this figure", ranked, 90, SKAskPageImagesModeNever, SKAskTextLengths(ranked));
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
    // all rules at once: at most 6, the reader's page and the visual pages first
    selection = SKAskSelect(@"Explain this figure", @[@50, @51, @52, @60, @61, @62, @63], 90, SKAskPageImagesModeAutomatic, SKAskTextLengths(@[@60, @61, @62, @63]));
    SKAskAssertEqualInt([[selection pageIndexes] count], SKAskMaximumPageImages);
    SKAskAssertEqualObjects([selection pageIndexes], (@[@50, @51, @52, @60, @61, @90]));
    SKAskAssertEqualObjects([selection ruleDescription], @"visual+position+sparse");
    // duplicates and out-of-range pages are ignored; page count 0 gives nothing
    selection = SKAskSelect(@"What does the graph show?", @[@5, @5, @500, @6], NSNotFound, SKAskPageImagesModeAutomatic, nil);
    SKAskAssertEqualObjects([selection pageIndexes], (@[@5, @6]));
    SKAskAssertEqualInt([[[SKAskPageImagePolicy selectionForQuestion:@"graph" rankedPageIndexes:@[@0] keywordPageIndexes:@[] topHitPageIndex:0 currentPageIndex:0 pageCount:0 textLengthOfPage:nil mode:SKAskPageImagesModeAlways] pageIndexes] count], 0);
}

SKASK_TEST(page_images_ranked_pages_from_retrieval) {
    SKAskChunk *(^chunk)(NSUInteger, NSUInteger) = ^SKAskChunk *(NSUInteger index, NSUInteger page) {
        return [[SKAskChunk alloc] initWithChunkIndex:index pageIndex:page pageRange:NSMakeRange(0, 1) text:@"x" pageLabel:nil];
    };
    // document order in, rank order out
    NSArray *retrieved = @[[[SKAskRetrievedChunk alloc] initWithChunk:chunk(0, 1) score:0.0 rank:3 keywordScore:0.0],
                           [[SKAskRetrievedChunk alloc] initWithChunk:chunk(1, 4) score:0.01 rank:1 keywordScore:2.0 matchedQueryTermCount:2 queryTermCount:3],
                           [[SKAskRetrievedChunk alloc] initWithChunk:chunk(2, 4) score:0.02 rank:0 keywordScore:0.0],
                           [[SKAskRetrievedChunk alloc] initWithChunk:chunk(3, 9) score:0.005 rank:2 keywordScore:1.5 matchedQueryTermCount:3 queryTermCount:3]];
    SKAskAssertEqualObjects([SKAskPageImagePolicy rankedPageIndexesForRetrievedChunks:retrieved], (@[@4, @9, @1]));
    SKAskAssertEqualObjects([SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:retrieved], (@[@4, @9]));
    // a weak keyword match (under half the best BM25 score) does not count
    NSArray *weak = @[[[SKAskRetrievedChunk alloc] initWithChunk:chunk(0, 1) score:0.02 rank:0 keywordScore:4.0 matchedQueryTermCount:3 queryTermCount:3],
                      [[SKAskRetrievedChunk alloc] initWithChunk:chunk(1, 6) score:0.01 rank:1 keywordScore:1.2 matchedQueryTermCount:3 queryTermCount:3]];
    SKAskAssertEqualObjects([SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:weak], (@[@1]));
    // a high score from a single matched term does not count, unless the query has only one term
    NSArray *single = @[[[SKAskRetrievedChunk alloc] initWithChunk:chunk(0, 1) score:0.02 rank:0 keywordScore:4.0 matchedQueryTermCount:3 queryTermCount:4],
                        [[SKAskRetrievedChunk alloc] initWithChunk:chunk(1, 6) score:0.01 rank:1 keywordScore:3.9 matchedQueryTermCount:1 queryTermCount:4]];
    SKAskAssertEqualObjects([SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:single], (@[@1]));
    NSArray *oneTermQuery = @[[[SKAskRetrievedChunk alloc] initWithChunk:chunk(0, 6) score:0.02 rank:0 keywordScore:4.0 matchedQueryTermCount:1 queryTermCount:1]];
    SKAskAssertEqualObjects([SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:oneTermQuery], (@[@6]));
    NSArray *noTerms = @[[[SKAskRetrievedChunk alloc] initWithChunk:chunk(0, 6) score:0.02 rank:0 keywordScore:4.0 matchedQueryTermCount:0 queryTermCount:0]];
    SKAskAssertEqualInt([[SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:noTerms] count], 0);
    // significant terms: no single letters or one- and two-digit numbers
    NSSet *terms = [SKAskDocumentIndex significantTermsForString:@"What does step 2 of figure 1 in 1893 mean, x?"];
    SKAskAssertFalse([terms containsObject:@"2"]);
    SKAskAssertFalse([terms containsObject:@"1"]);
    SKAskAssertFalse([terms containsObject:@"x"]);
    SKAskAssertTrue([terms containsObject:@"1893"]);
    SKAskAssertEqualInt([SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:retrieved], 4);
    // nothing matched: the ranking is only document order, no top hit
    NSArray *unmatched = @[[[SKAskRetrievedChunk alloc] initWithChunk:chunk(0, 7) score:0.0 rank:1],
                           [[SKAskRetrievedChunk alloc] initWithChunk:chunk(1, 2) score:0.0 rank:0]];
    SKAskAssertEqualObjects([SKAskPageImagePolicy rankedPageIndexesForRetrievedChunks:unmatched], (@[@2, @7]));
    SKAskAssertEqualInt([[SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:unmatched] count], 0);
    SKAskAssertEqualInt([SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:unmatched], NSNotFound);
    SKAskAssertEqualInt([[SKAskPageImagePolicy rankedPageIndexesForRetrievedChunks:@[]] count], 0);
    SKAskAssertEqualInt([SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:@[]], NSNotFound);
}

// Every text gets a positive similarity with every other (a shared "base"
// axis), as Apple's sentence embeddings do; rain words share one concept.
@interface SKAskNoisyEmbedder : NSObject <SKAskEmbedding>
@end

@implementation SKAskNoisyEmbedder
- (NSUInteger)dimension {
    return 4;
}
- (NSData *)vectorForString:(NSString *)string {
    float vector[4] = {1.0f, 0.0f, 0.0f, 0.0f};
    for (NSString *word in [[string lowercaseString] componentsSeparatedByCharactersInSet:[[NSCharacterSet letterCharacterSet] invertedSet]]) {
        if ([word isEqualToString:@"rainfall"] || [word isEqualToString:@"precipitation"] || [word isEqualToString:@"rain"])
            vector[1] += 3.0f;
        else if ([word isEqualToString:@"keepers"] || [word isEqualToString:@"lighthouse"])
            vector[2] += 3.0f;
        else if ([word isEqualToString:@"gradient"])
            vector[3] += 3.0f;
    }
    return [NSData dataWithBytes:vector length:sizeof(vector)];
}
@end

static NSString *SKAskTextPage(NSString *sentence) {
    NSMutableString *text = [NSMutableString string];
    NSUInteger i;
    for (i = 0; i < 12; i++)
        [text appendString:@"Waves broke against the rocks while gulls circled overhead. "];
    if (sentence)
        [text appendString:sentence];
    return text;
}

// The self-test's shape: six text pages and a chart page with a short caption.
static SKAskDocumentIndex *SKAskLighthouseIndex(void) {
    NSArray *pages = @[SKAskTextPage(@"The lighthouse station was built on the northern cape."),
                       SKAskTextPage(@"Three keepers lived at the lighthouse station with their families."),
                       SKAskTextPage(nil), SKAskTextPage(nil), SKAskTextPage(nil), SKAskTextPage(nil),
                       @"Figure 3. Annual rainfall at the station by month, 1990 to 2020."];
    return [[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:[[SKAskNoisyEmbedder alloc] init] progress:nil shouldCancel:nil];
}

static SKAskPageImageSelection *SKAskSelectFromIndex(SKAskDocumentIndex *index, NSString *question, NSUInteger current) {
    NSArray *retrieved = [index retrieveChunksForQuery:question tokenBudget:12000];
    return [SKAskPageImagePolicy selectionForQuestion:question
                                    rankedPageIndexes:[SKAskPageImagePolicy rankedPageIndexesForRetrievedChunks:retrieved]
                                   keywordPageIndexes:[SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:retrieved]
                                      topHitPageIndex:[SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:retrieved]
                                     currentPageIndex:current
                                            pageCount:[index pageCount]
                                     textLengthOfPage:^NSUInteger(NSUInteger page) { return [index textLengthOfPageAtIndex:page]; }
                                                 mode:SKAskPageImagesModeAutomatic];
}

SKASK_TEST(page_images_unrelated_sparse_page_is_not_sent_with_semantic_noise) {
    SKAskDocumentIndex *index = SKAskLighthouseIndex();
    SKAskAssertTrue([index usesSemanticSearch]);
    // the document fits: every chunk is retrieved, and every one has a positive fused score
    NSArray *retrieved = [index retrieveChunksForQuery:@"How many keepers lived at the lighthouse station?" tokenBudget:12000];
    SKAskAssertEqualInt([retrieved count], [[index chunks] count]);
    for (SKAskRetrievedChunk *item in retrieved)
        SKAskAssertTrue([item score] > 0.0);
    SKAskAssertTrue([index textLengthOfPageAtIndex:6] < SKAskSparsePageCharacterLimit);
    SKAskPageImageSelection *selection = SKAskSelectFromIndex(index, @"How many keepers lived at the lighthouse station?", NSNotFound);
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
    SKAskAssertEqualObjects([selection ruleDescription], @"none");
    // with the reader on a text page and an ordinary question: still nothing
    selection = SKAskSelectFromIndex(index, @"How many keepers lived at the lighthouse station?", 2);
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
}

SKASK_TEST(page_images_sparse_page_matching_by_keyword_is_sent) {
    SKAskPageImageSelection *selection = SKAskSelectFromIndex(SKAskLighthouseIndex(), @"What was the annual rainfall in 1990?", NSNotFound);
    SKAskAssertEqualObjects([selection pageIndexes], (@[@6]));
    SKAskAssertEqualObjects([selection ruleDescription], @"sparse");
}

SKASK_TEST(page_images_sparse_page_matching_only_semantically_is_sent_when_it_ranks_first) {
    SKAskDocumentIndex *index = SKAskLighthouseIndex();
    NSArray *retrieved = [index retrieveChunksForQuery:@"How wet was it? Precipitation please" tokenBudget:12000];
    SKAskAssertEqualInt([[SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:retrieved] count], 0);
    SKAskAssertEqualInt([SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:retrieved], 6);
    SKAskPageImageSelection *selection = SKAskSelectFromIndex(index, @"How wet was it? Precipitation please", NSNotFound);
    SKAskAssertEqualObjects([selection pageIndexes], (@[@6]));
}

SKASK_TEST(page_images_slide_deck_sends_only_matching_slides) {
    NSMutableArray *slides = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 12; i++) {
        if (i == 2 || i == 5 || i == 8 || i == 9 || i == 11)
            [slides addObject:[NSString stringWithFormat:@"Slide %lu. Gradient clipping keeps updates bounded.", (unsigned long)i]];
        else
            [slides addObject:[NSString stringWithFormat:@"Slide %lu. Momentum and warmup schedules.", (unsigned long)i]];
    }
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:slides pageLabels:nil embedder:[[SKAskNoisyEmbedder alloc] init] progress:nil shouldCancel:nil];
    SKAskPageImageSelection *selection = SKAskSelectFromIndex(index, @"How does gradient clipping work?", NSNotFound);
    // only matching slides, at most SKAskSparseRulePageLimit of them
    SKAskAssertEqualInt([[selection pageIndexes] count], SKAskSparseRulePageLimit);
    for (NSNumber *page in [selection pageIndexes]) {
        NSUInteger p = [page unsignedIntegerValue];
        SKAskAssertTrue(p == 2 || p == 5 || p == 8 || p == 9 || p == 11);
    }
    // a visual question takes the best-ranked pages, reader's page first
    selection = SKAskSelectFromIndex(index, @"Explain the diagram about gradient clipping", 0);
    SKAskAssertTrue([[selection pageIndexes] containsObject:@0]);
    SKAskAssertTrue([[selection pageIndexes] count] <= SKAskMaximumPageImages);
    SKAskAssertTrue([[selection ruleDescription] hasPrefix:@"visual"]);
}

SKASK_TEST(page_images_index_counts_text_per_page) {
    NSArray *pages = @[@"Title Slide\n\n  A. Author ", @"", [@"" stringByPaddingToLength:3000 withString:@"word " startingAtIndex:0]];
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    SKAskAssertEqualInt([index textLengthOfPageAtIndex:0], 18); // "Title" "Slide" "A." "Author"
    SKAskAssertEqualInt([index textLengthOfPageAtIndex:1], 0);
    SKAskAssertEqualInt([index textLengthOfPageAtIndex:2], 2400);
    SKAskAssertEqualInt([index textLengthOfPageAtIndex:3], 0);
}

static NSDictionary *SKAskImageRoundTrip(NSDictionary *body) {
    return [NSJSONSerialization JSONObjectWithData:[NSJSONSerialization dataWithJSONObject:body options:0 error:NULL] options:0 error:NULL];
}

SKASK_TEST(page_images_request_shape) {
    NSArray *chunks = @[[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:3 pageRange:NSMakeRange(0, 6) text:@"Alpha." pageLabel:@"iv"]];
    SKAskAnswer *earlier = [[SKAskAnswer alloc] initWithQuestion:@"Q0" text:@"A0" citations:@[] complete:YES imagePageIndexes:@[@1] imagePageLabels:@[@"ii"]];
    NSData *jpegA = [@"JPEGDATA-A" dataUsingEncoding:NSUTF8StringEncoding], *jpegB = [@"JPEGDATA-B" dataUsingEncoding:NSUTF8StringEncoding];
    NSArray *images = @[[[SKAskPageImage alloc] initWithPageIndex:9 pageLabel:@"10" JPEGData:jpegB],
                        [[SKAskPageImage alloc] initWithPageIndex:3 pageLabel:@"iv" JPEGData:jpegA],
                        [[SKAskPageImage alloc] initWithPageIndex:9 pageLabel:@"10" JPEGData:jpegA],   // same page again: dropped
                        [[SKAskPageImage alloc] initWithPageIndex:5 pageLabel:@"6" JPEGData:[NSData data]]]; // empty: dropped
    NSDictionary *body = SKAskImageRoundTrip([SKAskRequestBuilder requestBodyForQuestion:@"What does the figure show?" chunks:chunks previousAnswers:@[earlier] model:@"claude-sonnet-5-5" readerPageLabel:@"iv" pageImages:images]);
    NSArray *messages = [body objectForKey:@"messages"];
    // earlier turns stay plain text
    SKAskAssertEqualObjects([messages objectAtIndex:0], (@{@"role": @"user", @"content": @"Q0"}));
    SKAskAssertEqualObjects([messages objectAtIndex:1], (@{@"role": @"assistant", @"content": @"A0"}));
    NSArray *content = [[messages lastObject] objectForKey:@"content"];
    SKAskAssertEqualInt([content count], 1 + 4 + 1);
    SKAskAssertEqualObjects([[content objectAtIndex:0] objectForKey:@"type"], @"document");
    SKAskAssertEqualObjects([content objectAtIndex:1], (@{@"type": @"text", @"text": @"Image of page iv:"}));
    SKAskAssertEqualObjects([content objectAtIndex:2], (@{@"type": @"image", @"source": @{@"type": @"base64", @"media_type": @"image/jpeg", @"data": [jpegA base64EncodedStringWithOptions:0]}}));
    SKAskAssertEqualObjects([content objectAtIndex:3], (@{@"type": @"text", @"text": @"Image of page 10:"}));
    SKAskAssertEqualObjects([[[content objectAtIndex:4] objectForKey:@"source"] objectForKey:@"data"], [jpegB base64EncodedStringWithOptions:0]);
    SKAskAssertEqualObjects([content lastObject], (@{@"type": @"text", @"text": @"(The reader is on page iv.)\n\nWhat does the figure show?"}));
    SKAskAssertTrue([[body objectForKey:@"system"] hasSuffix:[SKAskRequestBuilder pageImagesPromptParagraph]]);
    SKAskAssertTrue([[body objectForKey:@"system"] hasPrefix:[SKAskRequestBuilder systemPrompt]]);
    SKAskAssertTrue([[SKAskRequestBuilder pageImagesPromptParagraph] rangeOfString:@"which page"].location != NSNotFound);
}

SKASK_TEST(page_images_none_gives_todays_body) {
    NSArray *chunks = @[[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:3 pageRange:NSMakeRange(0, 6) text:@"Alpha." pageLabel:@"iv"]];
    NSDictionary *today = [SKAskRequestBuilder requestBodyForQuestion:@"What is alpha?" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"iv"];
    NSDictionary *none = [SKAskRequestBuilder requestBodyForQuestion:@"What is alpha?" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"iv" pageImages:@[]];
    NSDictionary *nilImages = [SKAskRequestBuilder requestBodyForQuestion:@"What is alpha?" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"iv" pageImages:nil];
    SKAskAssertEqualObjects(none, today);
    SKAskAssertEqualObjects(nilImages, today);
    SKAskAssertEqualObjects([today objectForKey:@"system"], [SKAskRequestBuilder systemPrompt]);
    NSData *a = [NSJSONSerialization dataWithJSONObject:today options:NSJSONWritingSortedKeys error:NULL];
    NSData *b = [SKAskRequestBuilder requestDataForQuestion:@"What is alpha?" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"iv" pageImages:@[] error:NULL];
    SKAskAssertEqualObjects([NSJSONSerialization JSONObjectWithData:b options:0 error:NULL], [NSJSONSerialization JSONObjectWithData:a options:0 error:NULL]);
}

SKASK_TEST(page_images_on_every_answer_snapshot) {
    SKAskAnswer *plain = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:NO];
    SKAskAssertEqualInt([[plain imagePageIndexes] count], 0);
    SKAskAssertEqualInt([[plain imagePageLabels] count], 0);
    SKAskAnswer *mismatched = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:NO imagePageIndexes:@[@2, @7] imagePageLabels:@[@"iii"]];
    SKAskAssertEqualObjects([mismatched imagePageLabels], (@[@"iii", @"8"]));

    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    [accumulator setImagePageIndexes:@[@2, @7]];
    [accumulator setImagePageLabels:@[@"3", @"8"]];
    [accumulator handleEventNamed:@"content_block_start" data:@"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"Hi\"}}"];
    SKAskAnswer *snapshot = [accumulator answerForQuestion:@"Q" complete:NO];
    SKAskAssertEqualObjects([snapshot imagePageIndexes], (@[@2, @7]));
    SKAskAssertEqualObjects([snapshot imagePageLabels], (@[@"3", @"8"]));
    [accumulator handleEventNamed:@"message_stop" data:@"{\"type\": \"message_stop\"}"];
    SKAskAnswer *final = [accumulator finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([final imagePageIndexes], (@[@2, @7]));
    SKAskAssertEqualObjects([final imagePageLabels], (@[@"3", @"8"]));
}

// The self-test's document (FindAndAsk/Tests/selftest/selftest.pdf), its page
// texts as pdftotext extracts them: six text pages, a bar chart whose only
// text is axis labels and its caption, and a rotated ferry notice.
static NSArray<NSString *> *SKAskSelfTestPages(void) {
    return @[
        @"Page One: The Lighthouse Keepers of Corran Point\nThe lighthouse at Corran Point was built in 1861 to guard the narrow channel between the\nheadland and the Black Skerries. Its lamp burned whale oil for the first twenty years\nand paraffin after that.\nThree keepers lived at the station at any time. Each keeper stood a watch of four hours,\ntrimmed the wicks at dusk and at midnight, and wrote the state of the weather in the\nstation logbook.\nThe principal keeper was responsible for the stores, the fog signal and the monthly\nreport to the Lighthouse Board. Supplies arrived by boat every second Thursday when the\nsea allowed it.\nIn the winter of 1893 the relief boat could not land for six weeks. The keepers rationed\ntheir flour and burned driftwood, and the light never failed during that time.",
        @"Page Two: Glaciers and the Shaping of Valleys\nA glacier is a body of ice that moves under its own weight. Snow that survives the\nsummer is compressed into firn and, over decades, into dense glacial ice.\nAs a glacier flows it plucks blocks of rock from its bed and drags them along, grinding\nthe valley floor. This abrasion turns a narrow V-shaped river valley into a broad\nU-shaped trough.\nWhere a glacier stops advancing it leaves a ridge of debris called a terminal moraine.\nLakes often form behind these ridges once the ice has melted away.\nHanging valleys are tributary valleys left high above the main trough. Waterfalls such\nas those of Yosemite pour from hanging valleys carved during the last ice age.",
        @"Page Three: Running a Village Bakery\nThe bakery on Mill Lane opens at six in the morning, but the work begins at three. The\nbaker shapes the sourdough loaves that were left to rise slowly in the cold room\novernight.\nA sourdough starter is a culture of wild yeast and lactic acid bacteria. It is fed with\nequal weights of flour and water every day and kept at about twenty-four degrees\nCelsius.\nRye bread needs a sour starter because rye flour contains enzymes that would otherwise\nbreak down its starch. The acidity keeps the crumb moist and firm.\nOn Saturdays the bakery sells cinnamon buns, and the queue reaches the post office by\nhalf past seven. Anything left at closing time is given to the shelter on Bridge Street.",
        @"Page Four: The Mechanics of a Pendulum Clock\nA pendulum clock keeps time because the period of a pendulum depends mainly on its\nlength. A pendulum about one metre long beats once per second and is called a seconds\npendulum.\nThe escapement releases the gear train one tooth at a time and gives the pendulum a\nsmall push on every swing. The anchor escapement, invented around 1657, made accurate\nlong-case clocks possible.\nTemperature changes the length of the pendulum rod. Harrison's gridiron pendulum\ncombined brass and steel rods so that their expansions cancelled out.\nThe weight that drives the clock must be wound up once a week. As it descends it turns\nthe great wheel, which carries the motion through the train to the hands.",
        @"Page Five: Migratory Birds and Navigation\nArctic terns travel from their breeding grounds in the Arctic to the Antarctic and back\nevery year, a round trip of more than seventy thousand kilometres.\nBirds navigate with several compasses at once. They use the position of the sun during\nthe day, the rotation of the star field at night, and the Earth's magnetic field in all\nweathers.\nYoung birds of many species migrate alone on their first journey, guided by an inherited\ndirection and distance. Experience later lets them correct for wind drift and\ndisplacement.\nStopover sites such as estuaries and wetlands let migrating birds rest and refuel.\nLosing these sites can matter as much to a population as losing its breeding grounds.",
        @"Page Six: Brewing Tea the Traditional Way\nGreen tea is brewed with water well below boiling, around seventy to eighty degrees\nCelsius, because hotter water draws out bitter catechins from the leaves.\nBlack tea is fully oxidised before it is dried. It tolerates boiling water and a\nsteeping time of three to five minutes, which gives a stronger, darker cup.\nIn the gongfu method a small clay pot is packed with leaves and the tea is steeped many\ntimes for a few seconds each. Each infusion tastes slightly different from the one\nbefore.\nWater quality matters as much as the leaves. Soft water with little dissolved mineral\ncontent lets the aroma of the tea come through clearly.",
        @"150\n\n100\n\n50\n\n0\nJ\n\nF\n\nM\n\nA\n\nM\n\nJ\n\nJ\n\nA\n\nS\n\nO\n\nFigure 1: Monthly rainfall at Kestrel Bay, in millimetres.\n\nN\n\nD",
        @"TOP\nTOP LEFT\n\nQuillon Ferry Notice\nThe Quillon ferry leaves the north jetty at quarter past every hour."];
}

static SKAskPageImageSelection *SKAskSelectFixture(SKAskDocumentIndex *index, NSString *question) {
    return SKAskSelectFromIndex(index, question, NSNotFound);
}

static void SKAskCheckSelfTestQuestions(SKAskDocumentIndex *index) {
    SKAskAssertTrue([index textLengthOfPageAtIndex:6] < SKAskSparsePageCharacterLimit);
    SKAskAssertTrue([index textLengthOfPageAtIndex:7] < SKAskSparsePageCharacterLimit);
    // the question from the Mac run: shares only the token "1" with the chart page
    SKAskAssertEqualInt([[SKAskSelectFixture(index, @"SKTEST-SHORT SKEXPECT-BRIEF How was the lighthouse at Corran Point kept burning? [q-S02-short-answer-1]") pageIndexes] count], 0);
    SKAskAssertEqualObjects([SKAskSelectFixture(index, @"Which month was the wettest at Kestrel Bay?") pageIndexes], (@[@6]));
    SKAskAssertEqualObjects([SKAskSelectFixture(index, @"When does the Quillon ferry leave the north jetty?") pageIndexes], (@[@7]));
    SKAskAssertEqualInt([[SKAskSelectFixture(index, @"How many keepers lived at the lighthouse station?") pageIndexes] count], 0);
    SKAskAssertEqualInt([[SKAskSelectFixture(index, @"What does step 2 mean?") pageIndexes] count], 0);
}

SKASK_TEST(page_images_self_test_document_keyword_only) {
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskSelfTestPages() pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    SKAskAssertFalse([index usesSemanticSearch]);
    SKAskAssertEqualInt([index pageCount], 8);
    SKAskCheckSelfTestQuestions(index);
}

SKASK_TEST(page_images_self_test_document_with_semantic_noise) {
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskSelfTestPages() pageLabels:nil embedder:[[SKAskNoisyEmbedder alloc] init] progress:nil shouldCancel:nil];
    SKAskAssertTrue([index usesSemanticSearch]);
    SKAskCheckSelfTestQuestions(index);
}

SKASK_TEST(page_images_semantic_top_hit_yields_to_strong_keyword_matches) {
    // The Mac run's case: Apple's embeddings rank the chart caption first, so
    // its fused score edges out the keeper page, which matched the question's
    // keywords strongly. Only the keeper page is relevant.
    SKAskChunk *keeperPage = [[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:0 pageRange:NSMakeRange(0, 1) text:@"x" pageLabel:nil];
    SKAskChunk *chartPage = [[SKAskChunk alloc] initWithChunkIndex:6 pageIndex:6 pageRange:NSMakeRange(0, 1) text:@"x" pageLabel:nil];
    NSArray *retrieved = @[[[SKAskRetrievedChunk alloc] initWithChunk:keeperPage score:0.0289 rank:1 keywordScore:7.2 matchedQueryTermCount:3 queryTermCount:11],
                           [[SKAskRetrievedChunk alloc] initWithChunk:chartPage score:0.0290 rank:0 keywordScore:2.5 matchedQueryTermCount:0 queryTermCount:11]];
    NSUInteger (^lengths)(NSUInteger) = ^NSUInteger(NSUInteger page) { return page == 6 ? 113 : 900; };
    SKAskPageImageSelection *selection = [SKAskPageImagePolicy selectionForQuestion:@"How was the lighthouse at Corran Point kept burning?"
                                                                  rankedPageIndexes:[SKAskPageImagePolicy rankedPageIndexesForRetrievedChunks:retrieved]
                                                                 keywordPageIndexes:[SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:retrieved]
                                                                    topHitPageIndex:[SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:retrieved]
                                                                   currentPageIndex:NSNotFound pageCount:8 textLengthOfPage:lengths mode:SKAskPageImagesModeAutomatic];
    SKAskAssertEqualInt([SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:retrieved], 6);
    SKAskAssertEqualInt([[selection pageIndexes] count], 0);
    // with no strong keyword match anywhere, the semantic top hit still counts
    NSArray *semanticOnly = @[[[SKAskRetrievedChunk alloc] initWithChunk:keeperPage score:0.0130 rank:1 keywordScore:0.0 matchedQueryTermCount:0 queryTermCount:2],
                              [[SKAskRetrievedChunk alloc] initWithChunk:chartPage score:0.0131 rank:0 keywordScore:0.0 matchedQueryTermCount:0 queryTermCount:2]];
    selection = [SKAskPageImagePolicy selectionForQuestion:@"How wet was it?"
                                         rankedPageIndexes:[SKAskPageImagePolicy rankedPageIndexesForRetrievedChunks:semanticOnly]
                                        keywordPageIndexes:[SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:semanticOnly]
                                           topHitPageIndex:[SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:semanticOnly]
                                          currentPageIndex:NSNotFound pageCount:8 textLengthOfPage:lengths mode:SKAskPageImagesModeAutomatic];
    SKAskAssertEqualObjects([selection pageIndexes], (@[@6]));
}
