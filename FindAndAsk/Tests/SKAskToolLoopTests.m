//
//  SKAskToolLoopTests.m
//  Skim - Find and Ask
//
//  Round 6: the document map, the reading tools, the request rounds and the
//  stream of a tool round.
//

#import "SKAskTest.h"
#import "SKAskDocumentMap.h"
#import "SKAskDocumentTools.h"
#import "SKAskDocumentIndex_Private.h"
#import "SKAskRequestBuilder.h"
#import "SKAskStreamAccumulator.h"
#import "SKAskCitationMapper.h"
#import "SKAskAnswer.h"
#import "SKAskChunk.h"

#pragma mark Fixtures

static NSString *SKAskLoopPageText(NSUInteger page) {
    NSMutableString *text = [NSMutableString string];
    NSUInteger i;
    for (i = 0; i < 10; i++)
        [text appendFormat:@"Page %lu sentence %lu talks about lighthouse keeper number %lu and the weather. ", (unsigned long)(page + 1), (unsigned long)i, (unsigned long)(page * 10 + i)];
    return text;
}

// 12 pages: 1-2 front matter (labels i, ii), 3-12 body (labels 1-10);
// page 6 (index 5) has no text (a scan); page 9 mentions "quokka".
static NSArray *SKAskLoopPages(void) {
    NSMutableArray *pages = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 12; i++) {
        if (i == 0)
            [pages addObject:@"Contents\nIntroduction 1\nMethods 4\nResults 7"];
        else if (i == 5)
            [pages addObject:@""];
        else if (i == 8)
            [pages addObject:[SKAskLoopPageText(i) stringByAppendingString:@"The quokka protocol is defined here."]];
        else
            [pages addObject:SKAskLoopPageText(i)];
    }
    return pages;
}

static NSArray *SKAskLoopLabels(void) {
    NSMutableArray *labels = [NSMutableArray arrayWithObjects:@"i", @"ii", nil];
    NSUInteger i;
    for (i = 1; i <= 10; i++)
        [labels addObject:[NSString stringWithFormat:@"%lu", (unsigned long)i]];
    return labels;
}

static NSArray *SKAskLoopOutline(void) {
    return @[@{@"title": @"Contents", @"page": @0},
             @{@"title": @"Introduction", @"page": @2, @"children": @[@{@"title": @"Background", @"page": @3}]},
             @{@"title": @"Methods\nand tools", @"page": @5},
             @{@"title": @"Results", @"children": @[@{@"title": @"Main result", @"page": @8}, @{@"title": @"No page"}]}];
}

static SKAskDocumentIndex *SKAskLoopIndex(void) {
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskLoopPages() pageLabels:SKAskLoopLabels() embedder:nil progress:nil shouldCancel:nil];
    [index setDocumentMap:[[SKAskDocumentMap alloc] initWithPageCount:12 pageLabels:SKAskLoopLabels() outline:SKAskLoopOutline()]];
    return index;
}

static SKAskToolDispatcher *SKAskLoopDispatcher(SKAskDocumentIndex *index) {
    return [[SKAskToolDispatcher alloc] initWithIndex:index map:[index documentMap] imagesAlreadyUsed:0];
}

static NSDictionary *SKAskToolUse(NSString *identifier, NSString *name, NSDictionary *input) {
    return @{@"type": @"tool_use", @"id": identifier, @"name": name, @"input": input};
}

static NSDictionary *SKAskRoundTripJSON(NSDictionary *object) {
    return [NSJSONSerialization JSONObjectWithData:[NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] options:0 error:NULL];
}

#pragma mark Map

SKASK_TEST(tool_map_outline_ids_ranges_and_labels) {
    SKAskDocumentMap *map = [[SKAskDocumentMap alloc] initWithPageCount:12 pageLabels:SKAskLoopLabels() outline:SKAskLoopOutline()];
    NSArray *entries = [map outlineEntries];
    SKAskAssertEqualInt([entries count], 6);
    SKAskOutlineEntry *introduction = [map entryWithIdentifier:@"s2"];
    SKAskAssertEqualObjects([introduction title], @"Introduction");
    SKAskAssertEqualInt([introduction firstPageIndex], 2);
    SKAskAssertEqualInt([introduction lastPageIndex], 4);       // up to the page before Methods
    SKAskAssertEqualInt([[map entryWithIdentifier:@"s2.1"] lastPageIndex], 4);
    SKAskAssertEqualObjects([[map entryWithIdentifier:@"S3"] title], @"Methods and tools"); // case, one line
    SKAskAssertEqualObjects([[map entryWithIdentifier:@"2.1"] title], @"Background");
    // an entry without a page takes its first child's; a leaf without one is left out
    SKAskOutlineEntry *results = [map entryWithIdentifier:@"s4"];
    SKAskAssertEqualInt([results firstPageIndex], 8);
    SKAskAssertEqualInt([results lastPageIndex], 11);
    SKAskAssertNil([map entryWithIdentifier:@"s4.2"]);
    SKAskAssertNil([map entryWithIdentifier:@"s9"]);
    // labels
    SKAskAssertEqualObjects([map describePageIndex:0], @"1 (printed i)");
    SKAskAssertEqualObjects([map describePageIndex:2], @"3 (printed 1)");
    NSString *text = [map textWithReaderPageIndex:4];
    SKAskAssertTrue([text hasPrefix:@"<document_map>\n"]);
    SKAskAssertTrue([text hasSuffix:@"</document_map>"]);
    SKAskAssertTrue([text rangeOfString:@"12 pages"].location != NSNotFound);
    SKAskAssertTrue([text rangeOfString:@"pages 1-2 are printed i to ii"].location != NSNotFound);
    SKAskAssertTrue([text rangeOfString:@"pages 3-12 are printed 1 to 10"].location != NSNotFound);
    SKAskAssertTrue([text rangeOfString:@"The reader is on page 5 (printed 3)."].location != NSNotFound);
    SKAskAssertTrue([text rangeOfString:@"s2 Introduction, pp. 3-5"].location != NSNotFound);
    SKAskAssertTrue([text rangeOfString:@"  s2.1 Background, pp. 4-5"].location != NSNotFound);
    SKAskAssertTrue([text rangeOfString:@"s1 Contents, pp. 1-2"].location != NSNotFound);
    SKAskAssertTrue([[map textWithReaderPageIndex:NSNotFound] rangeOfString:@"reader is on"].location == NSNotFound);
}

SKASK_TEST(tool_map_without_outline_and_cut_when_long) {
    SKAskDocumentMap *plain = [[SKAskDocumentMap alloc] initWithPageCount:3 pageLabels:nil outline:nil];
    SKAskAssertFalse([plain hasOutline]);
    SKAskAssertTrue([[plain textWithReaderPageIndex:NSNotFound] rangeOfString:@"no outline"].location != NSNotFound);
    SKAskAssertTrue([[plain textWithReaderPageIndex:NSNotFound] rangeOfString:@"printed"].location == NSNotFound);
    NSMutableArray *outline = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 900; i++)
        [outline addObject:@{@"title": [NSString stringWithFormat:@"A rather long chapter title number %lu about many things", (unsigned long)i], @"page": @(i % 500)}];
    SKAskDocumentMap *big = [[SKAskDocumentMap alloc] initWithPageCount:500 pageLabels:nil outline:outline];
    NSString *text = [big textWithReaderPageIndex:NSNotFound];
    SKAskAssertTrue([text length] <= SKAskMaximumMapLength);
    SKAskAssertTrue([text rangeOfString:@"outline cut"].location != NSNotFound);
    SKAskAssertTrue([text hasSuffix:@"</document_map>"]);
    SKAskAssertEqualInt([[big outlineEntries] count], 900);
}

#pragma mark Tools

SKASK_TEST(tool_definitions) {
    NSArray *withSections = [SKAskToolDispatcher toolDefinitionsIncludingSections:YES];
    NSArray *without = [SKAskToolDispatcher toolDefinitionsIncludingSections:NO];
    SKAskAssertEqualObjects([withSections valueForKey:@"name"], (@[@"read_pages", @"read_section", @"search_document", @"view_page"]));
    SKAskAssertEqualObjects([without valueForKey:@"name"], (@[@"read_pages", @"search_document", @"view_page"]));
    for (NSDictionary *tool in withSections) {
        SKAskAssertTrue([[tool objectForKey:@"description"] length] > 150);
        SKAskAssertEqualObjects([[tool objectForKey:@"input_schema"] objectForKey:@"type"], @"object");
        SKAskAssertTrue([[[tool objectForKey:@"input_schema"] objectForKey:@"required"] count] > 0);
        SKAskAssertNil([tool objectForKey:@"cache_control"]);
    }
}

SKASK_TEST(tool_read_pages_returns_citable_passages_of_the_pages) {
    SKAskDocumentIndex *index = SKAskLoopIndex();
    SKAskToolDispatcher *dispatcher = SKAskLoopDispatcher(index);
    SKAskToolOutcome *outcome = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"toolu_1", @"read_pages", @{@"first": @3, @"last": @7})];
    SKAskAssertFalse([outcome isError]);
    NSDictionary *result = SKAskRoundTripJSON([outcome toolResult]);
    SKAskAssertEqualObjects([result objectForKey:@"type"], @"tool_result");
    SKAskAssertEqualObjects([result objectForKey:@"tool_use_id"], @"toolu_1");
    SKAskAssertNil([result objectForKey:@"is_error"]);
    NSArray *content = [result objectForKey:@"content"];
    // pages 3, 4, 5, 7 have text, page 6 does not: four results and a note
    SKAskAssertEqualInt([content count], 5);
    for (NSDictionary *item in content) {
        SKAskAssertEqualObjects([item objectForKey:@"type"], @"search_result");
        SKAskAssertEqualObjects([item objectForKey:@"citations"], (@{@"enabled": @YES}));
        for (NSDictionary *block in [item objectForKey:@"content"]) {
            SKAskAssertEqualObjects([block objectForKey:@"type"], @"text");
            SKAskAssertTrue([[block objectForKey:@"text"] length] > 0);
        }
    }
    SKAskAssertEqualObjects([[content objectAtIndex:0] objectForKey:@"title"], @"Page 3 (printed 1)");
    SKAskAssertEqualObjects([[content objectAtIndex:0] objectForKey:@"source"], @"skim://page/3");
    NSDictionary *note = [content lastObject];
    SKAskAssertEqualObjects([note objectForKey:@"title"], @"Note");
    SKAskAssertTrue([[[[note objectForKey:@"content"] firstObject] objectForKey:@"text"] rangeOfString:@"Pages 6 have no text layer"].location != NSNotFound);
    // sources line up with the search results; every passage is its page's text at its range
    NSArray *sources = [outcome searchResultSources];
    SKAskAssertEqualInt([sources count], 5);
    SKAskAssertTrue([sources lastObject] == [NSNull null]);
    NSArray *pages = SKAskLoopPages();
    NSUInteger i, j;
    for (i = 0; i < 4; i++) {
        NSArray *passages = [sources objectAtIndex:i];
        NSArray *blocks = [[content objectAtIndex:i] objectForKey:@"content"];
        SKAskAssertEqualInt([passages count], [blocks count]);
        SKAskAssertTrue([passages count] >= 2); // a page is cut into several passages
        for (j = 0; j < [passages count]; j++) {
            SKAskChunk *passage = [passages objectAtIndex:j];
            SKAskAssertEqualObjects([passage text], [[blocks objectAtIndex:j] objectForKey:@"text"]);
            SKAskAssertEqualObjects([[pages objectAtIndex:[passage pageIndex]] substringWithRange:[passage pageRange]], [passage text]);
        }
    }
    SKAskAssertEqualObjects([outcome pageIndexesRead], ([NSIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 3)] ? ({ NSMutableIndexSet *set = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 3)]; [set addIndex:6]; set; }) : nil));
    SKAskAssertEqualObjects([outcome activityDescription], @"Reading pp. 1–5…");
    SKAskAssertTrue([dispatcher fetchedTokens] > 0);
    SKAskAssertTrue([[outcome logSummary] rangeOfString:@"lighthouse"].location == NSNotFound); // never content
}

SKASK_TEST(tool_read_pages_bad_input_is_an_error_claude_can_act_on) {
    SKAskToolDispatcher *dispatcher = SKAskLoopDispatcher(SKAskLoopIndex());
    NSArray *bad = @[@{}, @{@"first": @0, @"last": @2}, @{@"first": @13, @"last": @14}, @{@"first": @5, @"last": @3}, @{@"first": @"two"}, @{@"first": @2.5}];
    for (NSDictionary *input in bad) {
        SKAskToolOutcome *outcome = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"toolu_x", @"read_pages", input)];
        SKAskAssertTrue([outcome isError]);
        SKAskAssertEqualObjects([[outcome toolResult] objectForKey:@"is_error"], @YES);
        SKAskAssertTrue([[[outcome toolResult] objectForKey:@"content"] isKindOfClass:[NSString class]]);
        SKAskAssertEqualObjects([[outcome toolResult] objectForKey:@"tool_use_id"], @"toolu_x");
    }
    SKAskAssertTrue([[[[dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @13, @"last": @14})] toolResult] objectForKey:@"content"] rangeOfString:@"pages 1 to 12"].location != NSNotFound);
    // strings of digits are accepted; a missing last reads one page; last past the end is clamped with a note
    SKAskToolOutcome *one = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @"4"})];
    SKAskAssertFalse([one isError]);
    SKAskAssertEqualObjects([one pageIndexesRead], [NSIndexSet indexSetWithIndex:3]);
    SKAskToolOutcome *clamped = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @11, @"last": @40})];
    SKAskAssertFalse([clamped isError]);
    NSString *noteText = [[[[[[clamped toolResult] objectForKey:@"content"] lastObject] objectForKey:@"content"] firstObject] objectForKey:@"text"];
    SKAskAssertTrue([noteText rangeOfString:@"ends at page 12"].location != NSNotFound);
    // unknown tools and sections
    SKAskAssertTrue([[dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"delete_pages", @{})] isError]);
    SKAskAssertTrue([[dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_section", @{@"section": @"s9"})] isError]);
    SKAskAssertTrue([[dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"  "})] isError]);
    // a page with no text alone: a plain (not error) message pointing to view_page
    SKAskToolOutcome *scan = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @6, @"last": @6})];
    SKAskAssertFalse([scan isError]);
    SKAskAssertTrue([[[scan toolResult] objectForKey:@"content"] rangeOfString:@"view_page"].location != NSNotFound);
}

SKASK_TEST(tool_read_section_search_and_view_page) {
    SKAskDocumentIndex *index = SKAskLoopIndex();
    SKAskToolDispatcher *dispatcher = SKAskLoopDispatcher(index);
    SKAskToolOutcome *section = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t1", @"read_section", @{@"section": @"s2"})];
    SKAskAssertFalse([section isError]);
    SKAskAssertEqualObjects([section pageIndexesRead], [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 3)]);
    SKAskAssertEqualObjects([section activityDescription], @"Reading “Introduction”…");
    NSString *note = [[[[[[section toolResult] objectForKey:@"content"] lastObject] objectForKey:@"content"] firstObject] objectForKey:@"text"];
    SKAskAssertTrue([note rangeOfString:@"Section s2 \"Introduction\" covers pages 3-5."].location != NSNotFound);

    SKAskToolOutcome *search = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t2", @"search_document", @{@"query": @"quokka protocol"})];
    SKAskAssertFalse([search isError]);
    SKAskAssertTrue([[search pageIndexesRead] containsIndex:8]);
    SKAskAssertEqualObjects([search activityDescription], @"Searching for “quokka protocol”…");
    for (NSDictionary *item in [[search toolResult] objectForKey:@"content"])
        SKAskAssertEqualObjects([item objectForKey:@"type"], @"search_result");
    SKAskToolOutcome *nothing = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t3", @"search_document", @{@"query": @"zyzzyva"})];
    SKAskAssertFalse([nothing isError]);
    SKAskAssertTrue([[[nothing toolResult] objectForKey:@"content"] isKindOfClass:[NSString class]]);

    SKAskToolOutcome *view = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t4", @"view_page", @{@"page": @6})];
    SKAskAssertEqualInt([view viewPageIndex], 5);
    SKAskAssertEqualObjects([view activityDescription], @"Looking at p. 4…");
    NSDictionary *image = [dispatcher toolResultForViewPageOutcome:view JPEGData:[@"JPEG" dataUsingEncoding:NSUTF8StringEncoding]];
    NSArray *content = [image objectForKey:@"content"];
    SKAskAssertEqualObjects([[content objectAtIndex:0] objectForKey:@"type"], @"text");
    SKAskAssertEqualObjects([[content objectAtIndex:1] objectForKey:@"source"], (@{@"type": @"base64", @"media_type": @"image/jpeg", @"data": [[@"JPEG" dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0]}));
    SKAskAssertEqualObjects([dispatcher viewedPageIndexes], (@[@5]));
    SKAskAssertEqualObjects([[dispatcher toolResultForViewPageOutcome:view JPEGData:nil] objectForKey:@"is_error"], @YES);
    // the image limit counts images sent with the question
    SKAskToolDispatcher *full = [[SKAskToolDispatcher alloc] initWithIndex:index map:[index documentMap] imagesAlreadyUsed:SKAskMaximumImagesPerQuestion];
    SKAskToolOutcome *refused = [full outcomeForToolUseBlock:SKAskToolUse(@"t5", @"view_page", @{@"page": @2})];
    SKAskAssertEqualInt([refused viewPageIndex], NSNotFound);
    SKAskAssertTrue([[[refused toolResult] objectForKey:@"content"] rangeOfString:@"No more page images"].location != NSNotFound);
    // no outline: read_section is refused
    SKAskToolDispatcher *plain = [[SKAskToolDispatcher alloc] initWithIndex:index map:[[SKAskDocumentMap alloc] initWithPageCount:12 pageLabels:nil outline:nil] imagesAlreadyUsed:0];
    SKAskAssertTrue([[plain outcomeForToolUseBlock:SKAskToolUse(@"t6", @"read_section", @{@"section": @"s1"})] isError]);
}

SKASK_TEST(tool_limits_per_call_per_question_and_last_round) {
    // 200 long pages: one call returns at most the per-call limit
    NSMutableArray *pages = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 200; i++) {
        NSMutableString *page = [NSMutableString string];
        NSUInteger k;
        for (k = 0; k < 40; k++)
            [page appendFormat:@"Long page %lu has sentence %lu with several words in it to fill space. ", (unsigned long)i, (unsigned long)k];
        [pages addObject:page];
    }
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    SKAskDocumentMap *map = [[SKAskDocumentMap alloc] initWithPageCount:200 pageLabels:nil outline:nil];
    SKAskToolDispatcher *dispatcher = [[SKAskToolDispatcher alloc] initWithIndex:index map:map imagesAlreadyUsed:0];
    SKAskToolOutcome *first = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @1, @"last": @200})];
    SKAskAssertTrue([first fetchedTokens] <= SKAskMaximumTokensPerToolCall);
    SKAskAssertTrue([first fetchedTokens] > SKAskMaximumTokensPerToolCall / 2);
    NSString *note = [[[[[[first toolResult] objectForKey:@"content"] lastObject] objectForKey:@"content"] firstObject] objectForKey:@"text"];
    NSUInteger nextPage = [[first pageIndexesRead] lastIndex] + 2;
    SKAskAssertTrue(([note rangeOfString:[NSString stringWithFormat:@"Pages %lu-200 were left out", (unsigned long)nextPage]].location != NSNotFound));
    SKAskAssertTrue(([note rangeOfString:[NSString stringWithFormat:@"starting at page %lu", (unsigned long)nextPage]].location != NSNotFound));
    // the question's budget: after it is used up, a plain message and budgetExhausted
    NSUInteger calls = 0;
    while ([dispatcher isBudgetExhausted] == NO && calls < 10) {
        [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @1, @"last": @200})];
        calls++;
    }
    SKAskAssertTrue([dispatcher isBudgetExhausted]);
    SKAskAssertTrue([dispatcher fetchedTokens] <= SKAskMaximumFetchedTokensPerQuestion);
    SKAskToolOutcome *after = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @1, @"last": @1})];
    SKAskAssertTrue([[[after toolResult] objectForKey:@"content"] rangeOfString:@"reading limit"].location != NSNotFound);
    // the last round says so in every result
    SKAskToolDispatcher *last = [[SKAskToolDispatcher alloc] initWithIndex:SKAskLoopIndex() map:[SKAskLoopIndex() documentMap] imagesAlreadyUsed:0];
    [last setLastToolRound:YES];
    SKAskToolOutcome *read = [last outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @3, @"last": @3})];
    NSString *lastNote = [[[[[[read toolResult] objectForKey:@"content"] lastObject] objectForKey:@"content"] firstObject] objectForKey:@"text"];
    SKAskAssertTrue([lastNote rangeOfString:@"last reading round"].location != NSNotFound);
    SKAskAssertTrue([[[[last outcomeForToolUseBlock:SKAskToolUse(@"t", @"read_pages", @{@"first": @0})] toolResult] objectForKey:@"content"] rangeOfString:@"last reading round"].location != NSNotFound);
}

SKASK_TEST(tool_pages_named_in_the_question) {
    SKAskDocumentMap *map = [[SKAskDocumentMap alloc] initWithPageCount:12 pageLabels:SKAskLoopLabels() outline:nil];
    // printed labels win: "page 3" is the page printed 3 (position 5)
    SKAskAssertEqualObjects([SKAskToolDispatcher pageIndexesNamedInQuestion:@"What does page 3 say?" map:map], [NSIndexSet indexSetWithIndex:4]);
    SKAskAssertEqualObjects([SKAskToolDispatcher pageIndexesNamedInQuestion:@"Summarise pages 2-4" map:map], [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(3, 3)]);
    SKAskAssertEqualObjects([SKAskToolDispatcher pageIndexesNamedInQuestion:@"see pp. 2–3 and p. ii" map:map], ({ NSMutableIndexSet *set = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(3, 2)]; [set addIndex:1]; set; }));
    SKAskAssertEqualObjects([SKAskToolDispatcher pageIndexesNamedInQuestion:@"Pages 1 to 2 please" map:map], [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 2)]);
    // a position when no label matches
    SKAskDocumentMap *plain = [[SKAskDocumentMap alloc] initWithPageCount:50 pageLabels:nil outline:nil];
    SKAskAssertEqualObjects([SKAskToolDispatcher pageIndexesNamedInQuestion:@"page 40" map:plain], [NSIndexSet indexSetWithIndex:39]);
    // not page references
    NSArray *none = @[@"What happened in 1893?", @"How many pages are there?", @"Explain the 3 laws", @"page 400", @"pages 9-3", @"compare chapters 1 and 2", @"the p value is 0.05", @"See section 12", @"page one"];
    for (NSString *question in none)
        SKAskAssertEqualInt([[SKAskToolDispatcher pageIndexesNamedInQuestion:question map:plain] count], 0);
    // prefetch stays within the per-call limit, whole pages from the first
    SKAskDocumentIndex *index = SKAskLoopIndex();
    NSArray *chunks = [SKAskToolDispatcher prefetchChunksForPageIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 3)] index:index];
    SKAskAssertTrue([chunks count] > 0);
    for (SKAskChunk *chunk in chunks)
        SKAskAssertTrue([chunk pageIndex] >= 2 && [chunk pageIndex] <= 4);
}

#pragma mark Requests

SKASK_TEST(tool_passages_only_is_the_round_5_request) {
    NSArray *chunks = @[[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:0 pageRange:NSMakeRange(0, 16) text:@"The sky is blue." pageLabel:@"1"]];
    NSDictionary *round5 = [SKAskRequestBuilder requestBodyForQuestion:@"Why?" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeAutomatic typesetterAvailable:YES];
    NSDictionary *passagesOnly = [SKAskRequestBuilder requestBodyForQuestion:@"Why?" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeAutomatic typesetterAvailable:YES documentMapText:@"<document_map>x</document_map>" tools:nil];
    SKAskAssertEqualObjects(passagesOnly, round5);
    NSData *a = [NSJSONSerialization dataWithJSONObject:round5 options:NSJSONWritingSortedKeys error:NULL];
    NSData *b = [NSJSONSerialization dataWithJSONObject:passagesOnly options:NSJSONWritingSortedKeys error:NULL];
    SKAskAssertEqualObjects(a, b);
    SKAskAssertNil([passagesOnly objectForKey:@"tools"]);
    SKAskAssertTrue([[passagesOnly objectForKey:@"system"] rangeOfString:@"read_pages"].location == NSNotFound);
}

SKASK_TEST(tool_rounds_append_and_never_change_earlier_parts) {
    NSArray *chunks = @[[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:0 pageRange:NSMakeRange(0, 16) text:@"The sky is blue." pageLabel:@"1"]];
    NSArray *tools = [SKAskToolDispatcher toolDefinitionsIncludingSections:YES];
    SKAskAnswer *earlier = [[SKAskAnswer alloc] initWithQuestion:@"Q0" text:@"A0" citations:@[] complete:YES];
    NSDictionary *round1 = [SKAskRequestBuilder requestBodyForQuestion:@"What is in the contents?" chunks:chunks previousAnswers:@[earlier] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:NO documentMapText:@"<document_map>\nThe document has 3 pages.\n</document_map>" tools:tools];
    SKAskAssertEqualObjects([round1 objectForKey:@"tools"], tools);
    SKAskAssertNil([round1 objectForKey:@"tool_choice"]);
    SKAskAssertNil([round1 objectForKey:@"cache_control"]);
    SKAskAssertTrue([[round1 objectForKey:@"system"] hasSuffix:[SKAskRequestBuilder readingPromptParagraph]]);
    NSArray *firstContent = [[[round1 objectForKey:@"messages"] lastObject] objectForKey:@"content"];
    SKAskAssertEqualObjects([firstContent objectAtIndex:0], (@{@"type": @"text", @"text": @"<document_map>\nThe document has 3 pages.\n</document_map>"}));
    SKAskAssertEqualObjects([[firstContent objectAtIndex:1] objectForKey:@"type"], @"document");
    SKAskAssertTrue([[[firstContent lastObject] objectForKey:@"text"] hasSuffix:@"What is in the contents?"]);

    NSArray *assistant = @[@{@"type": @"thinking", @"thinking": @"", @"signature": @"SIG1"},
                           @{@"type": @"tool_use", @"id": @"toolu_A", @"name": @"read_pages", @"input": @{@"first": @1, @"last": @2}}];
    NSArray *results = @[@{@"type": @"tool_result", @"tool_use_id": @"toolu_A", @"content": @"text"}];
    NSData *round1Bytes = [NSJSONSerialization dataWithJSONObject:round1 options:NSJSONWritingSortedKeys error:NULL];
    NSDictionary *round2 = [SKAskRequestBuilder requestBodyByAppendingRoundToBody:round1 assistantContent:assistant toolResults:results lastRound:NO];
    // round 1's body is untouched
    SKAskAssertEqualObjects([NSJSONSerialization dataWithJSONObject:round1 options:NSJSONWritingSortedKeys error:NULL], round1Bytes);
    NSArray *messages1 = [round1 objectForKey:@"messages"], *messages2 = [round2 objectForKey:@"messages"];
    SKAskAssertEqualInt([messages2 count], [messages1 count] + 2);
    NSUInteger i;
    for (i = 0; i < [messages1 count]; i++)
        SKAskAssertEqualObjects([messages2 objectAtIndex:i], [messages1 objectAtIndex:i]);
    for (NSString *key in @[@"system", @"tools", @"model", @"thinking", @"output_config", @"max_tokens", @"stream"])
        SKAskAssertEqualObjects([round2 objectForKey:key], [round1 objectForKey:key]);
    SKAskAssertEqualObjects([messages2 objectAtIndex:[messages1 count]], (@{@"role": @"assistant", @"content": assistant}));
    SKAskAssertEqualObjects([messages2 lastObject], (@{@"role": @"user", @"content": results}));
    SKAskAssertEqualObjects([round2 objectForKey:@"cache_control"], (@{@"type": @"ephemeral"}));
    SKAskAssertNil([round2 objectForKey:@"tool_choice"]);
    // the last round: same tools, tool_choice none
    NSDictionary *round3 = [SKAskRequestBuilder requestBodyByAppendingRoundToBody:round2 assistantContent:assistant toolResults:results lastRound:YES];
    SKAskAssertEqualObjects([round3 objectForKey:@"tools"], tools);
    SKAskAssertEqualObjects([round3 objectForKey:@"tool_choice"], (@{@"type": @"none"}));
    for (i = 0; i < [messages2 count]; i++)
        SKAskAssertEqualObjects([[round3 objectForKey:@"messages"] objectAtIndex:i], [messages2 objectAtIndex:i]);
    SKAskAssertNotNil([NSJSONSerialization dataWithJSONObject:round3 options:0 error:NULL]);
}

#pragma mark Stream

static NSString *SKAskJSON(NSDictionary *object) {
    return [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:object options:0 error:NULL] encoding:NSUTF8StringEncoding];
}

static NSArray *SKAskToolRoundEvents(void) {
    return @[SKAskJSON(@{@"type": @"message_start", @"message": @{@"content": @[]}}),
             SKAskJSON(@{@"type": @"content_block_start", @"index": @0, @"content_block": @{@"type": @"thinking", @"thinking": @"", @"signature": @""}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @0, @"delta": @{@"type": @"thinking_delta", @"thinking": @""}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @0, @"delta": @{@"type": @"signature_delta", @"signature": @"EosnCkYI"}}),
             SKAskJSON(@{@"type": @"content_block_stop", @"index": @0}),
             SKAskJSON(@{@"type": @"content_block_start", @"index": @1, @"content_block": @{@"type": @"redacted_thinking", @"data": @"REDACTED=="}}),
             SKAskJSON(@{@"type": @"content_block_stop", @"index": @1}),
             SKAskJSON(@{@"type": @"content_block_start", @"index": @2, @"content_block": @{@"type": @"text", @"text": @""}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @2, @"delta": @{@"type": @"text_delta", @"text": @"Let me read "}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @2, @"delta": @{@"type": @"text_delta", @"text": @"the contents."}}),
             SKAskJSON(@{@"type": @"content_block_stop", @"index": @2}),
             SKAskJSON(@{@"type": @"content_block_start", @"index": @3, @"content_block": @{@"type": @"tool_use", @"id": @"toolu_01A", @"name": @"read_pages", @"input": @{}}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @3, @"delta": @{@"type": @"input_json_delta", @"partial_json": @""}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @3, @"delta": @{@"type": @"input_json_delta", @"partial_json": @"{\"first\": 3,"}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @3, @"delta": @{@"type": @"input_json_delta", @"partial_json": @" \"last\": 5}"}}),
             SKAskJSON(@{@"type": @"content_block_stop", @"index": @3}),
             SKAskJSON(@{@"type": @"content_block_start", @"index": @4, @"content_block": @{@"type": @"tool_use", @"id": @"toolu_01B", @"name": @"search_document", @"input": @{}}}),
             SKAskJSON(@{@"type": @"content_block_delta", @"index": @4, @"delta": @{@"type": @"input_json_delta", @"partial_json": @"{\"query\": \"quokka\"}"}}),
             SKAskJSON(@{@"type": @"content_block_stop", @"index": @4}),
             SKAskJSON(@{@"type": @"message_delta", @"delta": @{@"stop_reason": @"tool_use", @"stop_sequence": [NSNull null]}}),
             SKAskJSON(@{@"type": @"message_stop"})];
}

SKASK_TEST(tool_stream_rebuilds_the_assistant_turn_exactly) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    BOOL sawToolUse = NO;
    for (NSString *event in SKAskToolRoundEvents()) {
        [accumulator handleEventNamed:@"message" data:event];
        sawToolUse = sawToolUse || [accumulator hasToolUse];
    }
    SKAskAssertTrue(sawToolUse);
    SKAskAssertTrue([accumulator endedWithToolUse]);
    SKAskAssertNil([accumulator completionError]);
    NSArray *expected = @[@{@"type": @"thinking", @"thinking": @"", @"signature": @"EosnCkYI"},
                          @{@"type": @"redacted_thinking", @"data": @"REDACTED=="},
                          @{@"type": @"text", @"text": @"Let me read the contents."},
                          @{@"type": @"tool_use", @"id": @"toolu_01A", @"name": @"read_pages", @"input": @{@"first": @3, @"last": @5}},
                          @{@"type": @"tool_use", @"id": @"toolu_01B", @"name": @"search_document", @"input": @{@"query": @"quokka"}}];
    SKAskAssertEqualObjects([accumulator replayContent], expected);
    SKAskAssertEqualObjects([accumulator completedToolUseBlocks], [expected subarrayWithRange:NSMakeRange(3, 2)]);
    // a reply that is only tool calls is not an empty answer
    SKAskStreamAccumulator *only = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    for (NSString *event in SKAskToolRoundEvents()) {
        if ([event rangeOfString:@"text_delta"].location == NSNotFound)
            [only handleEventNamed:@"message" data:event];
    }
    SKAskAssertNil([only completionError]);
    // a tool call cut off by max_tokens: not a tool round; the empty answer is an error
    SKAskStreamAccumulator *cut = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    for (NSString *event in @[SKAskToolRoundEvents()[11], SKAskToolRoundEvents()[13], SKAskJSON(@{@"type": @"message_delta", @"delta": @{@"stop_reason": @"max_tokens"}}), SKAskJSON(@{@"type": @"message_stop"})])
        [cut handleEventNamed:@"message" data:event];
    SKAskAssertFalse([cut endedWithToolUse]);
    SKAskAssertNotNil([cut completionError]);
}

SKASK_TEST(tool_search_result_citations_map_to_pages) {
    SKAskDocumentIndex *index = SKAskLoopIndex();
    SKAskToolDispatcher *dispatcher = SKAskLoopDispatcher(index);
    SKAskToolOutcome *outcome = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"toolu_1", @"read_pages", @{@"first": @3, @"last": @4})];
    NSArray *sources = [outcome searchResultSources];
    NSArray *pages = SKAskLoopPages();
    // search_result 1 = page 4 (index 3), blocks 0-2
    NSArray *passages = [sources objectAtIndex:1];
    NSDictionary *citation = @{@"type": @"search_result_location", @"source": @"skim://page/4", @"title": @"Page 4 (printed 2)",
                               @"cited_text": @"x", @"search_result_index": @1, @"start_block_index": @0, @"end_block_index": @2};
    SKAskCitation *mapped = [SKAskCitationMapper citationForAPICitation:citation documentChunks:@[] searchResultSources:sources answerRange:NSMakeRange(0, 3)];
    SKAskAssertNotNil(mapped);
    SKAskAssertEqualInt([mapped pageIndex], 3);
    SKAskAssertEqualObjects([mapped pageLabel], @"2");
    NSRange expected = NSUnionRange([[passages objectAtIndex:0] pageRange], [[passages objectAtIndex:1] pageRange]);
    SKAskAssertEqualInt([mapped pageRange].location, expected.location);
    SKAskAssertEqualInt([mapped pageRange].length, expected.length);
    SKAskAssertTrue(NSMaxRange([mapped pageRange]) <= [[pages objectAtIndex:3] length]);
    // out of range, the note, bad blocks: no citation
    NSMutableDictionary *bad = [citation mutableCopy];
    [bad setObject:@9 forKey:@"search_result_index"];
    SKAskAssertNil([SKAskCitationMapper citationForAPICitation:bad documentChunks:@[] searchResultSources:sources answerRange:NSMakeRange(0, 1)]);
    [bad setObject:@0 forKey:@"search_result_index"];
    [bad setObject:@99 forKey:@"start_block_index"];
    SKAskAssertNil([SKAskCitationMapper citationForAPICitation:bad documentChunks:@[] searchResultSources:sources answerRange:NSMakeRange(0, 1)]);
    SKAskAssertNil(([SKAskCitationMapper citationForAPICitation:@{@"type": @"search_result_location", @"search_result_index": @0, @"start_block_index": @0, @"end_block_index": @1} documentChunks:@[] searchResultSources:@[[NSNull null]] answerRange:NSMakeRange(0, 1)]));
    // char_location still goes to the documents
    SKAskChunk *document = [[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:7 pageRange:NSMakeRange(10, 16) text:@"The sky is blue." pageLabel:@"6"];
    SKAskCitation *documentCitation = [SKAskCitationMapper citationForAPICitation:@{@"type": @"char_location", @"cited_text": @"sky", @"document_index": @0} documentChunks:@[document] searchResultSources:sources answerRange:NSMakeRange(0, 1)];
    SKAskAssertEqualInt([documentCitation pageIndex], 7);
}

SKASK_TEST(tool_stream_usage_numbers) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    SKAskAssertEqualInt([[accumulator usage] count], 0);
    [accumulator handleEventNamed:@"message" data:SKAskJSON(@{@"type": @"message_start", @"message": @{@"content": @[], @"usage": @{@"input_tokens": @12, @"cache_read_input_tokens": @3000, @"cache_creation_input_tokens": @0, @"output_tokens": @1}}})];
    [accumulator handleEventNamed:@"message" data:SKAskJSON(@{@"type": @"message_delta", @"delta": @{@"stop_reason": @"tool_use"}, @"usage": @{@"output_tokens": @87}})];
    SKAskAssertEqualObjects([accumulator usage], (@{@"input_tokens": @12, @"cache_read_input_tokens": @3000, @"cache_creation_input_tokens": @0, @"output_tokens": @87}));
}

#pragma mark A scripted conversation

SKASK_TEST(tool_scripted_two_round_conversation) {
    SKAskDocumentIndex *index = SKAskLoopIndex();
    SKAskDocumentMap *map = [index documentMap];
    NSArray *tools = [SKAskToolDispatcher toolDefinitionsIncludingSections:[map hasOutline]];
    NSArray *passages = @[[[index chunks] objectAtIndex:0]];
    NSDictionary *round1 = [SKAskRequestBuilder requestBodyForQuestion:@"What does the introduction say about keepers?" chunks:passages previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"i" pageImages:nil workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:NO documentMapText:[map textWithReaderPageIndex:0] tools:tools];
    NSArray *documentChunks = [SKAskRequestBuilder documentChunksForChunks:passages];

    // round 1: Claude reads section s2 (stream with a short note)
    SKAskStreamAccumulator *first = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:documentChunks];
    [first setSearchResultSources:@[]];
    for (NSString *event in @[SKAskJSON(@{@"type": @"content_block_start", @"index": @0, @"content_block": @{@"type": @"thinking", @"thinking": @"", @"signature": @""}}),
                              SKAskJSON(@{@"type": @"content_block_delta", @"index": @0, @"delta": @{@"type": @"signature_delta", @"signature": @"S1"}}),
                              SKAskJSON(@{@"type": @"content_block_stop", @"index": @0}),
                              SKAskJSON(@{@"type": @"content_block_start", @"index": @1, @"content_block": @{@"type": @"text", @"text": @"Reading the introduction."}}),
                              SKAskJSON(@{@"type": @"content_block_stop", @"index": @1}),
                              SKAskJSON(@{@"type": @"content_block_start", @"index": @2, @"content_block": @{@"type": @"tool_use", @"id": @"toolu_S", @"name": @"read_section", @"input": @{}}}),
                              SKAskJSON(@{@"type": @"content_block_delta", @"index": @2, @"delta": @{@"type": @"input_json_delta", @"partial_json": @"{\"section\": \"s2\"}"}}),
                              SKAskJSON(@{@"type": @"content_block_stop", @"index": @2}),
                              SKAskJSON(@{@"type": @"message_delta", @"delta": @{@"stop_reason": @"tool_use"}}),
                              SKAskJSON(@{@"type": @"message_stop"})])
        [first handleEventNamed:@"message" data:event];
    SKAskAssertTrue([first endedWithToolUse]);
    SKAskAssertTrue([[first text] length] <= SKAskProgressNoteMaximumLength); // a note: the session takes it back

    SKAskToolDispatcher *dispatcher = [[SKAskToolDispatcher alloc] initWithIndex:index map:map imagesAlreadyUsed:0];
    NSMutableArray *sources = [NSMutableArray array], *results = [NSMutableArray array];
    for (NSDictionary *toolUse in [first completedToolUseBlocks]) {
        SKAskToolOutcome *outcome = [dispatcher outcomeForToolUseBlock:toolUse];
        [results addObject:[outcome toolResult]];
        [sources addObjectsFromArray:[outcome searchResultSources]];
    }
    NSDictionary *round2 = [SKAskRequestBuilder requestBodyByAppendingRoundToBody:round1 assistantContent:[first replayContent] toolResults:results lastRound:NO];
    NSDictionary *sent = SKAskRoundTripJSON(round2);
    NSArray *messages = [sent objectForKey:@"messages"];
    SKAskAssertEqualInt([messages count], 3);
    NSArray *assistant = [[messages objectAtIndex:1] objectForKey:@"content"];
    SKAskAssertEqualObjects([assistant objectAtIndex:0], (@{@"type": @"thinking", @"thinking": @"", @"signature": @"S1"}));
    SKAskAssertEqualObjects([assistant objectAtIndex:1], (@{@"type": @"text", @"text": @"Reading the introduction."}));
    SKAskAssertEqualObjects([assistant objectAtIndex:2], (@{@"type": @"tool_use", @"id": @"toolu_S", @"name": @"read_section", @"input": @{@"section": @"s2"}}));
    NSArray *user = [[messages objectAtIndex:2] objectForKey:@"content"];
    SKAskAssertEqualInt([user count], 1);
    SKAskAssertEqualObjects([[user objectAtIndex:0] objectForKey:@"type"], @"tool_result");
    SKAskAssertEqualObjects([[user objectAtIndex:0] objectForKey:@"tool_use_id"], @"toolu_S");
    // search_result indices count every search_result of the request in order
    NSUInteger searchResults = 0;
    for (NSDictionary *message in messages) {
        id content = [message objectForKey:@"content"];
        if ([content isKindOfClass:[NSArray class]] == NO)
            continue;
        for (NSDictionary *block in content) {
            if ([[block objectForKey:@"type"] isEqual:@"tool_result"] && [[block objectForKey:@"content"] isKindOfClass:[NSArray class]]) {
                for (NSDictionary *item in [block objectForKey:@"content"])
                    searchResults += [[item objectForKey:@"type"] isEqual:@"search_result"] ? 1 : 0;
            }
        }
    }
    SKAskAssertEqualInt(searchResults, [sources count]);

    // round 2: the answer, citing page 4 (search_result 1) and the first passage document
    SKAskStreamAccumulator *second = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:documentChunks];
    [second setSearchResultSources:sources];
    for (NSString *event in @[SKAskJSON(@{@"type": @"content_block_start", @"index": @0, @"content_block": @{@"type": @"text", @"text": @""}}),
                              SKAskJSON(@{@"type": @"content_block_delta", @"index": @0, @"delta": @{@"type": @"citations_delta", @"citation": @{@"type": @"search_result_location", @"source": @"skim://page/4", @"title": @"Page 4", @"cited_text": @"...", @"search_result_index": @1, @"start_block_index": @0, @"end_block_index": @1}}}),
                              SKAskJSON(@{@"type": @"content_block_delta", @"index": @0, @"delta": @{@"type": @"text_delta", @"text": @"Keepers are discussed in the introduction."}}),
                              SKAskJSON(@{@"type": @"content_block_stop", @"index": @0}),
                              SKAskJSON(@{@"type": @"message_delta", @"delta": @{@"stop_reason": @"end_turn"}}),
                              SKAskJSON(@{@"type": @"message_stop"})])
        [second handleEventNamed:@"message" data:event];
    SKAskAssertFalse([second endedWithToolUse]);
    SKAskAnswer *answer = [second finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([answer text], @"Keepers are discussed in the introduction.");
    SKAskAssertEqualInt([[answer citations] count], 1);
    SKAskCitation *citation = [[answer citations] firstObject];
    SKAskAssertEqualInt([citation pageIndex], 3);
    SKAskChunk *passage = [[sources objectAtIndex:1] objectAtIndex:0];
    SKAskAssertEqualInt([citation pageRange].location, [passage pageRange].location);
    SKAskAssertEqualObjects([[SKAskLoopPages() objectAtIndex:3] substringWithRange:[citation pageRange]], [passage text]);
    SKAskAssertEqualObjects([dispatcher pageIndexesRead], [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(2, 3)]);
}

#pragma mark Answer

SKASK_TEST(tool_answer_read_pages) {
    SKAskAnswer *answer = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:nil readPageIndexes:@[@2, @3] readPageLabels:@[@"1"]];
    SKAskAssertEqualObjects([answer readPageIndexes], (@[@2, @3]));
    SKAskAssertEqualObjects([answer readPageLabels], (@[@"1", @"4"]));
    SKAskAnswer *plain = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:YES];
    SKAskAssertEqualInt([[plain readPageIndexes] count], 0);
    SKAskAssertEqualInt([[plain readPageLabels] count], 0);
}

SKASK_TEST(tool_answer_prefetched_pages) {
    SKAskAnswer *answer = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:nil readPageIndexes:nil readPageLabels:nil prefetchedPageIndexes:@[@7, @3, @4, @3]];
    SKAskAssertEqualObjects([answer prefetchedPageIndexes], (@[@3, @4, @7])); // page order, each once
    SKAskAssertEqualInt([[answer readPageIndexes] count], 0);
    SKAskAnswer *plain = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:nil readPageIndexes:@[@1] readPageLabels:nil];
    SKAskAssertNotNil([plain prefetchedPageIndexes]);
    SKAskAssertEqualInt([[plain prefetchedPageIndexes] count], 0);
}

#pragma mark Round 9: a 40-page field manual (excerpts, named sections, exact search)

// Like the live check's document: 40 pages, a checkpoint code in the running
// text of every page, "quillwort" on pages 2, 9, 14, 19, 23 (twice), 27, 31,
// 35, 39 (written "Quillwort," on 9 and hyphenated across a line on 14),
// "quillworts" (another word) on page 5, and "red", "fox" and "den" apart on
// pages 10 and 30.
static NSArray *SKAskManualPages(void) {
    NSMutableArray *pages = [NSMutableArray array];
    NSIndexSet *quillwort = ({ NSMutableIndexSet *set = [NSMutableIndexSet indexSet]; for (NSNumber *n in @[@2, @9, @14, @19, @23, @27, @31, @35, @39]) [set addIndex:[n unsignedIntegerValue]]; set; });
    NSUInteger page, i;
    for (page = 1; page <= 40; page++) {
        NSMutableString *text = [NSMutableString string];
        for (i = 0; i < 9; i++) {
            if (i == 4)
                [text appendFormat:@"The checkpoint code for stretch %lu is KX-%03lu, painted on a post. ", (unsigned long)page, (unsigned long)(page * 7 % 1000)];
            else if (i == 6 && [quillwort containsIndex:page]) {
                if (page == 9)
                    [text appendString:@"Quillwort, a small fern, grows in the shallow pools along this stretch of the route. "];
                else if (page == 14)
                    [text appendString:@"Walkers often find quill-\nwort in the ditches beside the track after heavy rain. "];
                else if (page == 23)
                    [text appendString:@"The quillwort here is rare; do not tread on quillwort beds when crossing the marsh. "];
                else
                    [text appendString:@"A patch of quillwort marks the edge of the wet ground near the old survey cairn. "];
            } else if (i == 6 && page == 5)
                [text appendString:@"Several quillworts were recorded by the first survey team on this part of the coast. "];
            else if (i == 7 && (page == 10 || page == 30))
                [text appendString:@"A red cloth on the gate warns that a fox has its den somewhere in the bank above. "];
            else
                [text appendFormat:@"Stretch %lu, note %lu: keep to the marked path and record the weather in the log book. ", (unsigned long)page, (unsigned long)i];
        }
        [pages addObject:text];
    }
    return pages;
}

static NSArray *SKAskManualOutline(void) {
    return @[@{@"title": @"Using This Manual", @"page": @0},
             @{@"title": @"2. Coastline Survey", @"page": @3},
             @{@"title": @"Tide Tables", @"page": @8},
             @{@"title": @"Introduction", @"page": @11},
             @{@"title": @"Chapter 5: Inland Trails", @"page": @16, @"children": @[@{@"title": @"Trail Markers", @"page": @16}, @{@"title": @"Exercises", @"page": @19}]},
             @{@"title": @"Radio Procedure", @"page": @22, @"children": @[@{@"title": @"Exercises", @"page": @25}]},
             @{@"title": @"Signal Fires", @"page": @27},
             @{@"title": @"Weather Lore", @"page": @30},
             @{@"title": @"Appendix A Glossary", @"page": @34},
             @{@"title": @"Index", @"page": @37}];
}

static SKAskDocumentIndex *SKAskManualIndex(void) {
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:SKAskManualPages() pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    [index setDocumentMap:[[SKAskDocumentMap alloc] initWithPageCount:40 pageLabels:nil outline:SKAskManualOutline()]];
    return index;
}

static NSString *SKAskSummaryText(SKAskToolOutcome *outcome) {
    for (NSDictionary *item in [[outcome toolResult] objectForKey:@"content"]) {
        if ([item isKindOfClass:[NSDictionary class]] && [[item objectForKey:@"title"] isEqual:@"Search summary"])
            return [[[item objectForKey:@"content"] firstObject] objectForKey:@"text"];
    }
    return nil;
}

SKASK_TEST(tool_search_lists_every_page_with_an_exact_match) {
    SKAskDocumentIndex *index = SKAskManualIndex();
    SKAskToolDispatcher *dispatcher = SKAskLoopDispatcher(index);
    SKAskToolOutcome *outcome = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t1", @"search_document", @{@"query": @"quillwort"})];
    SKAskAssertFalse([outcome isError]);
    NSString *summary = SKAskSummaryText(outcome);
    // case and punctuation ignored, the line-end hyphen joined; "quillworts" is another word
    SKAskAssertTrue([summary hasPrefix:@"Exact matches for \"quillwort\": 9 pages (2, 9, 14, 19, 23, 27, 31, 35, 39), 10 occurrences. "]);
    SKAskAssertTrue([summary rangeOfString:@"This list is complete: it was computed over the full text of every page. The results above have passages from all of these pages."].location != NSNotFound);
    // shape: one search_result per matching page, in page order, then the summary last
    NSArray *content = SKAskRoundTripJSON([outcome toolResult])[@"content"];
    SKAskAssertEqualInt([content count], 10);
    NSArray *expectedPages = @[@2, @9, @14, @19, @23, @27, @31, @35, @39];
    NSUInteger i;
    for (i = 0; i < 9; i++) {
        NSDictionary *item = [content objectAtIndex:i];
        SKAskAssertEqualObjects([item objectForKey:@"type"], @"search_result");
        SKAskAssertEqualObjects([item objectForKey:@"source"], ([NSString stringWithFormat:@"skim://page/%@", [expectedPages objectAtIndex:i]]));
        SKAskAssertEqualObjects([item objectForKey:@"title"], ([NSString stringWithFormat:@"Page %@ (excerpt)", [expectedPages objectAtIndex:i]]));
        SKAskAssertEqualInt([[item objectForKey:@"content"] count], 1); // one best passage per page
        NSString *passage = [[[item objectForKey:@"content"] firstObject] objectForKey:@"text"];
        SKAskAssertTrue([[passage lowercaseString] rangeOfString:@"quill"].location != NSNotFound);
    }
    NSDictionary *last = [content lastObject];
    SKAskAssertEqualObjects(last, (@{@"type": @"search_result", @"source": @"skim://search-summary", @"title": @"Search summary", @"content": @[@{@"type": @"text", @"text": summary}], @"citations": @{@"enabled": @YES}}));
    // sources line up: passages for the pages, NSNull for the summary (citations dropped)
    NSArray *sources = [outcome searchResultSources];
    SKAskAssertEqualInt([sources count], 10);
    SKAskAssertTrue([sources lastObject] == [NSNull null]);
    NSArray *pages = SKAskManualPages();
    for (i = 0; i < 9; i++) {
        SKAskChunk *passage = [[sources objectAtIndex:i] firstObject];
        SKAskAssertEqualObjects([[pages objectAtIndex:[passage pageIndex]] substringWithRange:[passage pageRange]], [passage text]);
    }
    SKAskAssertEqualInt([[outcome pageIndexesRead] count], 9);
    SKAskAssertTrue([outcome fetchedTokens] <= SKAskSearchDocumentTokens);
    SKAskAssertTrue([[outcome logSummary] rangeOfString:@"quill"].location == NSNotFound); // never content

    // a phrase on every page: runs are shown as ranges
    SKAskToolOutcome *codes = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t2", @"search_document", @{@"query": @"Checkpoint code"})];
    SKAskAssertTrue([SKAskSummaryText(codes) hasPrefix:@"Exact matches for \"checkpoint code\": 40 pages (1-40), 40 occurrences. "]);
    // as many pages as the size limit allows, one passage each, then a pointer to read_pages
    SKAskAssertTrue([[codes pageIndexesRead] count] >= 10);
    SKAskAssertTrue([SKAskSummaryText(codes) rangeOfString:@"of these pages; read_pages shows the others."].location != NSNotFound);
    for (NSDictionary *item in [[codes toolResult] objectForKey:@"content"])
        SKAskAssertEqualInt([[item objectForKey:@"content"] count], 1);
}

SKASK_TEST(tool_search_phrase_falls_back_to_pages_with_all_words) {
    SKAskToolDispatcher *dispatcher = SKAskLoopDispatcher(SKAskManualIndex());
    SKAskToolOutcome *outcome = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"red fox den"})];
    NSString *summary = SKAskSummaryText(outcome);
    SKAskAssertTrue([summary hasPrefix:@"No exact matches for \"red fox den\" on any page. Pages containing all of the words red, fox, den (anywhere on the page): 2 pages (10, 30). This list is complete"]);
    SKAskAssertEqualObjects([outcome pageIndexesRead], ({ NSMutableIndexSet *set = [NSMutableIndexSet indexSetWithIndex:9]; [set addIndex:29]; set; }));
    // a phrase that is there is found as a phrase
    SKAskToolOutcome *phrase = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"the fox"})];
    SKAskAssertFalse([SKAskSummaryText(phrase) hasPrefix:@"Exact matches"]); // "a fox", never "the fox"
    SKAskToolOutcome *found = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"\"its den\""})];
    SKAskAssertTrue([SKAskSummaryText(found) hasPrefix:@"Exact matches for \"its den\": 2 pages (10, 30), 2 occurrences."]);
    // the plural is a word of its own: only page 5
    SKAskToolOutcome *plural = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"quillworts"})];
    SKAskAssertTrue([SKAskSummaryText(plural) hasPrefix:@"Exact matches for \"quillworts\": 1 page (5), 1 occurrence. This list is complete: it was computed over the full text of every page. The result above has a passage from that page."]);
    // one word with no exact match: said, then ranked passages, not called complete
    SKAskToolOutcome *ranked = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"cairns"})];
    SKAskAssertEqualObjects(SKAskSummaryText(ranked), @"No exact matches for \"cairns\" on any page. The passages above are the closest matches from a ranked search, not a complete list.");
    SKAskAssertTrue([[ranked pageIndexesRead] count] > 0);
    SKAskToolOutcome *missing = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"survey cairns"})];
    SKAskAssertTrue([SKAskSummaryText(missing) hasPrefix:@"No exact matches for \"survey cairns\" on any page. Pages containing all of the words survey, cairns"]);
    // nothing at all: a plain string, as before
    SKAskToolOutcome *nothing = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"zyzzyva"})];
    SKAskAssertTrue([[[nothing toolResult] objectForKey:@"content"] isKindOfClass:[NSString class]]);
    SKAskAssertTrue([[[nothing toolResult] objectForKey:@"content"] hasPrefix:@"No exact matches for \"zyzzyva\" on any page. No passages match"]);
}

SKASK_TEST(tool_search_long_page_lists_are_capped_and_scans_are_named) {
    NSMutableArray *pages = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 300; i++) {
        if (i == 7)
            [pages addObject:@""]; // a scan
        else
            [pages addObject:[NSString stringWithFormat:@"Page %lu. %@The rest of this page is ordinary text about nothing in particular.", (unsigned long)i, i % 2 == 0 ? @"Alpha appears here. " : @""]];
    }
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    SKAskToolDispatcher *dispatcher = [[SKAskToolDispatcher alloc] initWithIndex:index map:[[SKAskDocumentMap alloc] initWithPageCount:300 pageLabels:nil outline:nil] imagesAlreadyUsed:0];
    [dispatcher setLastToolRound:YES];
    SKAskToolOutcome *outcome = [dispatcher outcomeForToolUseBlock:SKAskToolUse(@"t", @"search_document", @{@"query": @"alpha"})];
    NSString *summary = SKAskSummaryText(outcome);
    // 150 pages (every odd position; the scan is page 8): 60 listed, the rest counted
    SKAskAssertTrue([summary hasPrefix:@"Exact matches for \"alpha\": 150 pages (1, 3, 5, 7, 9, "]);
    SKAskAssertTrue([summary rangeOfString:@", 117, 119 and 90 more pages), 150 occurrences."].location != NSNotFound);
    SKAskAssertTrue([summary rangeOfString:@"Page 8 has no text layer and could not be searched"].location != NSNotFound);
    // the last round: the Note stays last, after the summary
    NSArray *content = [[outcome toolResult] objectForKey:@"content"];
    SKAskAssertEqualObjects([[content lastObject] objectForKey:@"title"], @"Note");
    SKAskAssertEqualObjects([[content objectAtIndex:[content count] - 2] objectForKey:@"title"], @"Search summary");
    SKAskAssertEqualInt([[outcome searchResultSources] count], [content count]);
    SKAskAssertTrue([[outcome searchResultSources] objectAtIndex:[content count] - 2] == [NSNull null]);
    SKAskAssertTrue([[outcome searchResultSources] lastObject] == [NSNull null]);
    SKAskAssertTrue([[content objectAtIndex:0] objectForKey:@"title"] != nil);
    SKAskAssertTrue([[outcome pageIndexesRead] count] <= 20);
}

SKASK_TEST(tool_sections_named_by_title) {
    SKAskDocumentMap *map = [[SKAskDocumentMap alloc] initWithPageCount:40 pageLabels:nil outline:SKAskManualOutline()];
    NSArray *(^ids)(NSString *) = ^NSArray *(NSString *question) {
        return [[SKAskToolDispatcher sectionsNamedInQuestion:question map:map] valueForKey:@"identifier"];
    };
    // the exact title, ignoring case, punctuation and the leading number; quoted or not
    SKAskAssertEqualObjects(ids(@"List, in order, the five checkpoint codes given in the section \"Coastline Survey\"."), (@[@"s2"]));
    SKAskAssertEqualObjects(ids(@"what's in coastline survey?"), (@[@"s2"]));
    SKAskAssertEqualObjects(ids(@"Summarise 2. Coastline Survey"), (@[@"s2"]));
    SKAskAssertEqualObjects(ids(@"Summarise “Inland Trails”"), (@[@"s5"]));
    SKAskAssertEqualObjects(ids(@"Compare the sections 'Coastline Survey' and 'Inland Trails': list each section's checkpoint codes in order"), (@[@"s2", @"s5"]));
    SKAskAssertEqualObjects(ids(@"Compare Inland Trails with Coastline Survey and Tide Tables"), (@[@"s5", @"s2", @"s3"]));
    // a subsection inside a named section is covered by it
    SKAskAssertEqualObjects(ids(@"What do Inland Trails and Trail Markers say about posts?"), (@[@"s5"]));
    SKAskAssertEqualObjects(ids(@"What do trail markers look like?"), (@[@"s5.1"]));
    // one significant word: only quoted or next to "section"/"chapter"
    SKAskAssertEqualObjects(ids(@"Give me an introduction to tides"), (@[]));
    SKAskAssertEqualObjects(ids(@"Summarise the introduction"), (@[]));
    SKAskAssertEqualObjects(ids(@"Summarise the \"Introduction\""), (@[@"s4"]));
    SKAskAssertEqualObjects(ids(@"Summarise the introduction section"), (@[@"s4"]));
    SKAskAssertEqualObjects(ids(@"what does the glossary chapter define?"), (@[@"s9"]));
    SKAskAssertEqualObjects(ids(@"Is there an index?"), (@[]));
    // a title shared by several entries is ambiguous
    SKAskAssertEqualObjects(ids(@"Solve the \"Exercises\""), (@[]));
    // not titles: words apart, part of a word, nothing
    SKAskAssertEqualObjects(ids(@"Which survey of the coastline is best?"), (@[]));
    SKAskAssertEqualObjects(ids(@"What are tide tablets?"), (@[]));
    SKAskAssertEqualObjects(ids(@""), (@[]));
    SKAskAssertEqualObjects([SKAskToolDispatcher sectionsNamedInQuestion:@"Coastline Survey" map:[[SKAskDocumentMap alloc] initWithPageCount:40 pageLabels:nil outline:nil]], (@[]));
}

SKASK_TEST(tool_prefetch_sends_a_named_section_whole) {
    SKAskDocumentIndex *index = SKAskManualIndex();
    SKAskDocumentMap *map = [index documentMap];
    SKAskPrefetch *prefetch = [SKAskToolDispatcher prefetchForQuestion:@"List, in order, the five checkpoint codes given in the section \"Coastline Survey\"." map:map index:index];
    SKAskAssertEqualObjects([[prefetch sections] valueForKey:@"identifier"], (@[@"s2"]));
    SKAskAssertEqualInt([[prefetch namedPageIndexes] count], 0);
    NSMutableIndexSet *pages = [NSMutableIndexSet indexSet];
    for (SKAskChunk *chunk in [prefetch chunks])
        [pages addIndex:[chunk pageIndex]];
    SKAskAssertEqualObjects(pages, [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(3, 5)]);
    // with one excerpt of page 6 from retrieval, the request sends pages 4-8 whole
    SKAskChunk *excerpt = [[index chunksOnPageIndex:5] firstObject];
    excerpt = [[SKAskChunk alloc] initWithChunkIndex:[excerpt chunkIndex] pageIndex:5 pageRange:NSMakeRange([excerpt pageRange].location, 40) text:[[excerpt text] substringToIndex:40] pageLabel:@"6"];
    NSMutableArray *chunks = [NSMutableArray arrayWithObject:excerpt];
    SKAskChunk *other = [[index chunksOnPageIndex:20] firstObject];
    other = [[SKAskChunk alloc] initWithChunkIndex:[other chunkIndex] pageIndex:20 pageRange:NSMakeRange([other pageRange].location, 40) text:[[other text] substringToIndex:40] pageLabel:@"21"];
    [chunks addObject:other];
    for (SKAskChunk *chunk in [prefetch chunks]) {
        if ([chunk chunkIndex] != [excerpt chunkIndex])
            [chunks addObject:chunk];
    }
    [chunks addObject:[[index chunksOnPageIndex:5] firstObject]];
    [chunks sortUsingComparator:^NSComparisonResult(SKAskChunk *a, SKAskChunk *b) {
        return [[NSNumber numberWithUnsignedInteger:[a chunkIndex]] compare:[NSNumber numberWithUnsignedInteger:[b chunkIndex]]];
    }];
    NSArray *documentChunks = [SKAskRequestBuilder documentChunksForChunks:chunks];
    NSIndexSet *whole = [SKAskToolDispatcher wholePageIndexesForDocumentChunks:documentChunks index:index];
    SKAskAssertEqualObjects(whole, [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(3, 5)]);
    SKAskAssertEqualObjects([prefetch logDescriptionForWholePageIndexes:whole], @"pages 4-8 (section s2)");
    SKAskAssertEqualObjects([[[SKAskPrefetch alloc] init] logDescriptionForWholePageIndexes:[NSIndexSet indexSet]], @"none");

    NSArray *tools = [SKAskToolDispatcher toolDefinitionsIncludingSections:YES];
    NSDictionary *body = [SKAskRequestBuilder requestBodyForQuestion:@"List the codes in \"Coastline Survey\"." chunks:documentChunks previousAnswers:@[] model:@"claude-opus-5-5" readerPageLabel:nil pageImages:nil workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:NO documentMapText:[map textWithReaderPageIndex:NSNotFound] tools:tools wholePageIndexes:whole includedSections:[prefetch sections]];
    NSArray *content = [[[body objectForKey:@"messages"] lastObject] objectForKey:@"content"];
    // map, the sections note, the documents (page 6 once, whole), the question
    SKAskAssertTrue([[[content objectAtIndex:0] objectForKey:@"text"] hasPrefix:@"<document_map>"]);
    SKAskAssertEqualObjects([content objectAtIndex:1], (@{@"type": @"text", @"text": @"Included in full with this question, one document per page titled \"Page N (full page)\": section s2 \"2. Coastline Survey\" (pages 4-8). These are the complete sections, not excerpts."}));
    NSMutableArray *titles = [NSMutableArray array];
    for (NSDictionary *block in content) {
        if ([[block objectForKey:@"type"] isEqual:@"document"])
            [titles addObject:[block objectForKey:@"title"]];
    }
    SKAskAssertEqualObjects(titles, (@[@"Page 4 (full page)", @"Page 5 (full page)", @"Page 6 (full page)", @"Page 7 (full page)", @"Page 8 (full page)", @"Page 21 (excerpt)"]));
    // document_index i is still documentChunks[i]: the note is a text block
    SKAskAssertEqualInt([titles count], [documentChunks count]);
    // the code of page 6 is in its document
    NSUInteger i;
    BOOL found = NO;
    for (i = 0; i < [documentChunks count]; i++)
        found = found || [[[documentChunks objectAtIndex:i] text] rangeOfString:@"KX-042"].location != NSNotFound;
    SKAskAssertTrue(found);

    // Passages Only: titles say the same, but no note (and no map or tools)
    NSDictionary *passagesOnly = [SKAskRequestBuilder requestBodyForQuestion:@"Q" chunks:documentChunks previousAnswers:@[] model:@"claude-opus-5-5" readerPageLabel:nil pageImages:nil workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:NO documentMapText:@"<document_map>x</document_map>" tools:nil wholePageIndexes:whole includedSections:[prefetch sections]];
    NSArray *plainContent = [[[passagesOnly objectForKey:@"messages"] lastObject] objectForKey:@"content"];
    SKAskAssertEqualObjects([[plainContent objectAtIndex:0] objectForKey:@"type"], @"document");
    SKAskAssertEqualObjects([[plainContent objectAtIndex:0] objectForKey:@"title"], @"Page 4 (full page)");
    SKAskAssertEqualInt([plainContent count], [documentChunks count] + 1);
    SKAskAssertNil([passagesOnly objectForKey:@"tools"]);
}

SKASK_TEST(tool_prefetch_cap_named_pages_and_long_sections) {
    // 60 long pages, two sections: s1 pages 1-10 (fits), s2 pages 11-60 (too long)
    NSMutableArray *pages = [NSMutableArray array];
    NSUInteger i, k;
    for (i = 0; i < 60; i++) {
        NSMutableString *page = [NSMutableString string];
        for (k = 0; k < 30; k++)
            [page appendFormat:@"Long page %lu has sentence %lu with several words in it to fill space. ", (unsigned long)i, (unsigned long)k];
        [pages addObject:page];
    }
    SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:pages pageLabels:nil embedder:nil progress:nil shouldCancel:nil];
    SKAskDocumentMap *map = [[SKAskDocumentMap alloc] initWithPageCount:60 pageLabels:nil outline:@[@{@"title": @"Opening Remarks", @"page": @0}, @{@"title": @"Main Body of Work", @"page": @10}]];
    SKAskPrefetch *prefetch = [SKAskToolDispatcher prefetchForQuestion:@"Compare Opening Remarks with Main Body of Work" map:map index:index];
    SKAskAssertEqualObjects([[prefetch sections] valueForKey:@"identifier"], (@[@"s1"]));
    SKAskAssertEqualObjects([[prefetch skippedSections] valueForKey:@"identifier"], (@[@"s2"]));
    NSUInteger tokens = 0;
    for (SKAskChunk *chunk in [SKAskRequestBuilder documentChunksForChunks:[prefetch chunks]])
        tokens += [SKAskDocumentIndex estimatedTokenCountForString:[chunk text]];
    SKAskAssertTrue(tokens <= SKAskMaximumPrefetchTokens);
    // named pages come first and share the cap with sections
    SKAskPrefetch *both = [SKAskToolDispatcher prefetchForQuestion:@"Read pages 30-45 and Opening Remarks" map:map index:index];
    SKAskAssertTrue([[both namedPageIndexes] count] > 0);
    SKAskAssertEqualInt([[both sections] count], 0);
    SKAskAssertEqualObjects([[both skippedSections] valueForKey:@"identifier"], (@[@"s1"]));
    // a named page inside a named section is not sent twice
    SKAskPrefetch *inside = [SKAskToolDispatcher prefetchForQuestion:@"page 3 of Opening Remarks" map:map index:index];
    SKAskAssertEqualObjects([[inside sections] valueForKey:@"identifier"], (@[@"s1"]));
    NSMutableSet *seen = [NSMutableSet set];
    for (SKAskChunk *chunk in [inside chunks]) {
        SKAskAssertFalse([seen containsObject:[NSNumber numberWithUnsignedInteger:[chunk chunkIndex]]]);
        [seen addObject:[NSNumber numberWithUnsignedInteger:[chunk chunkIndex]]];
    }
    SKAskAssertEqualObjects([inside logDescriptionForWholePageIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 10)]], @"pages 1-10 (section s1)");
    SKAskAssertEqualObjects([inside logDescriptionForWholePageIndexes:({ NSMutableIndexSet *set = [NSMutableIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 10)]; [set addIndex:40]; set; })], @"pages 1-10 (section s1), 41");
    SKAskPrefetch *named = [SKAskToolDispatcher prefetchForQuestion:@"what is on page 41?" map:map index:index];
    SKAskAssertEqualObjects([named logDescriptionForWholePageIndexes:[NSIndexSet indexSetWithIndex:40]], @"pages 41 (named)");
}

SKASK_TEST(tool_prompt_says_passages_are_excerpts) {
    NSString *system = [SKAskRequestBuilder systemPrompt];
    SKAskAssertTrue([system rangeOfString:@"\"Page 12 (excerpt)\" is part of page 12"].location != NSNotFound);
    SKAskAssertTrue([system rangeOfString:@"Never conclude from excerpts that something is absent from a page, a section or the document"].location != NSNotFound);
    NSString *reading = [SKAskRequestBuilder readingPromptParagraph];
    SKAskAssertTrue([reading rangeOfString:@"asks for every item of something, a count or a complete list, read that section or those pages first"].location != NSNotFound);
    SKAskAssertTrue([reading rangeOfString:@"search_document to find every page"].location != NSNotFound);
    NSArray *tools = [SKAskToolDispatcher toolDefinitionsIncludingSections:YES];
    SKAskAssertTrue([[[tools objectAtIndex:1] objectForKey:@"description"] rangeOfString:@"Use it for any question about a named section or chapter"].location != NSNotFound);
    SKAskAssertTrue([[[tools objectAtIndex:2] objectForKey:@"description"] rangeOfString:@"That page list is complete"].location != NSNotFound);
    SKAskAssertEqualObjects([SKAskRequestBuilder titleForChunk:[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:3 pageRange:NSMakeRange(0, 1) text:@"x" pageLabel:@"iv"]], @"Page iv (excerpt)");
}
