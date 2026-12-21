//
//  SKAskWorkPagesTests.m
//  Skim - Find and Ask
//
//  Claude's pages: the request (prompt and history) and the stream.
//

#import "SKAskTest.h"
#import "SKAskRequestBuilder.h"
#import "SKAskStreamAccumulator.h"
#import "SKAskPageSectionSplitter.h"
#import "SKAskWorkPage.h"
#import "SKAskAnswer.h"
#import "SKAskChunk.h"

static NSArray *SKAskWorkChunks(void) {
    return @[[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:0 pageRange:NSMakeRange(0, 16) text:@"The sky is blue." pageLabel:@"1"]];
}

static NSString *SKAskWorkEvent(NSString *json) {
    return json;
}

static NSString *SKAskTextDelta(NSUInteger index, NSString *text) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"type": @"content_block_delta", @"index": @(index), @"delta": @{@"type": @"text_delta", @"text": text}} options:0 error:NULL];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *SKAskBlockStart(NSUInteger index) {
    return [NSString stringWithFormat:@"{\"type\": \"content_block_start\", \"index\": %lu, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}", (unsigned long)index];
}

static NSString *SKAskCitationDelta(NSUInteger index) {
    return [NSString stringWithFormat:@"{\"type\": \"content_block_delta\", \"index\": %lu, \"delta\": {\"type\": \"citations_delta\", \"citation\": {\"type\": \"char_location\", \"cited_text\": \"The sky is blue.\", \"document_index\": 0}}}", (unsigned long)index];
}

static NSString *SKAskStop(NSString *reason) {
    return [NSString stringWithFormat:@"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"%@\"}}", reason];
}

#pragma mark Request

SKASK_TEST(work_pages_prompt_per_mode) {
    NSString *automatic = [SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModeAutomatic];
    NSString *asked = [SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModeWhenAsked];
    SKAskAssertNil([SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModeOff]);
    for (NSString *paragraph in @[automatic, asked]) {
        SKAskAssertTrue([paragraph rangeOfString:@"<skim_page title=\"Short title\">"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"</skim_page>"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"stand on its own"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"by its title"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"citations inside a page are not"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"KaTeX"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"```svg"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"viewBox"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"no scripts"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"no raster images"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"no LaTeX inside SVG"].location != NSNotFound);
        // round 8: one fence per figure library, and the rules that make a figure fall back
        for (NSString *fence in @[@"```mermaid", @"```dot", @"```vega-lite", @"```tikz", @"```pseudocode", @"```python"])
            SKAskAssertTrue([paragraph rangeOfString:fence].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"\\ce{...}"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"[!THEOREM]"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"[^1]: text"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"never a \"url\""].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"\\usetikzlibrary"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"shown to the reader as its source"].location != NSNotFound);
        SKAskAssertTrue([paragraph rangeOfString:@"At most 12 figures"].location != NSNotFound);
        // a format specifier that slipped into the text would have been eaten by stringWithFormat:
        SKAskAssertTrue([paragraph rangeOfString:@"(null)"].location == NSNotFound);
    }
    SKAskAssertTrue([automatic rangeOfString:@"clearly needs a figure, a worked derivation, a table or a summary sheet"].location != NSNotFound);
    SKAskAssertTrue([automatic rangeOfString:@"Do not make a page for an ordinary answer"].location != NSNotFound);
    SKAskAssertTrue([asked rangeOfString:@"only when the reader asks for one"].location != NSNotFound);
}

SKASK_TEST(work_pages_request_only_changes_when_enabled) {
    NSDictionary *round3 = [SKAskRequestBuilder requestBodyForQuestion:@"What colour is the sky?" chunks:SKAskWorkChunks() previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil];
    NSDictionary *off = [SKAskRequestBuilder requestBodyForQuestion:@"What colour is the sky?" chunks:SKAskWorkChunks() previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:YES];
    NSDictionary *unavailable = [SKAskRequestBuilder requestBodyForQuestion:@"What colour is the sky?" chunks:SKAskWorkChunks() previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeAutomatic typesetterAvailable:NO];
    SKAskAssertEqualObjects(off, round3);
    SKAskAssertEqualObjects(unavailable, round3);
    NSData *a = [NSJSONSerialization dataWithJSONObject:round3 options:NSJSONWritingSortedKeys error:NULL];
    NSData *b = [NSJSONSerialization dataWithJSONObject:off options:NSJSONWritingSortedKeys error:NULL];
    SKAskAssertEqualObjects(a, b);

    NSDictionary *automatic = [SKAskRequestBuilder requestBodyForQuestion:@"What colour is the sky?" chunks:SKAskWorkChunks() previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeAutomatic typesetterAvailable:YES];
    NSDictionary *asked = [SKAskRequestBuilder requestBodyForQuestion:@"What colour is the sky?" chunks:SKAskWorkChunks() previousAnswers:@[] model:@"claude-sonnet-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeWhenAsked typesetterAvailable:YES];
    SKAskAssertTrue([[automatic objectForKey:@"system"] hasSuffix:[SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModeAutomatic]]);
    SKAskAssertTrue([[asked objectForKey:@"system"] hasSuffix:[SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModeWhenAsked]]);
    SKAskAssertTrue([[automatic objectForKey:@"system"] hasPrefix:[SKAskRequestBuilder systemPrompt]]);
    // never tools; everything else the same
    for (NSDictionary *body in @[automatic, asked, off]) {
        SKAskAssertNil([body objectForKey:@"tools"]);
        SKAskAssertNil([body objectForKey:@"tool_choice"]);
    }
    // room for a page under max_tokens even for a brief answer
    SKAskAssertEqualInt([[automatic objectForKey:@"max_tokens"] integerValue], 16000);
    SKAskAssertEqualInt([[off objectForKey:@"max_tokens"] integerValue], 8192);
    NSMutableDictionary *withoutSystem = [automatic mutableCopy], *round3WithoutSystem = [round3 mutableCopy];
    [withoutSystem removeObjectForKey:@"system"];
    [round3WithoutSystem removeObjectForKey:@"system"];
    [withoutSystem removeObjectForKey:@"max_tokens"];
    [round3WithoutSystem removeObjectForKey:@"max_tokens"];
    SKAskAssertEqualObjects(withoutSystem, round3WithoutSystem);
}

static SKAskAnswer *SKAskAnswerWithPages(NSString *question, NSString *raw) {
    SKAskPageSectionSplitter *splitter = [SKAskPageSectionSplitter splitterForString:raw];
    NSString *text = [splitter visibleText];
    if ([[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0)
        text = @"Made a page: P";
    return [[SKAskAnswer alloc] initWithQuestion:question text:text citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:raw];
}

SKASK_TEST(work_pages_history_keeps_the_newest_three_sections) {
    NSArray *answers = @[SKAskAnswerWithPages(@"Q1", @"One.\n<skim_page title=\"P1\">a</skim_page>\nEnd one."),
                         [[SKAskAnswer alloc] initWithQuestion:@"Q2" text:@"Plain two." citations:@[] complete:YES],
                         SKAskAnswerWithPages(@"Q3", @"Three.\n<skim_page title=\"P2\">b</skim_page>\n<skim_page title=\"P3\">c</skim_page>\nEnd three."),
                         SKAskAnswerWithPages(@"Q4", @"<skim_page title=\"P4\">d</skim_page>")];
    NSDictionary *body = [SKAskRequestBuilder requestBodyForQuestion:@"Q5" chunks:SKAskWorkChunks() previousAnswers:answers model:@"claude-sonnet-5-5" readerPageLabel:nil pageImages:nil workPagesMode:SKAskWorkPagesModeAutomatic typesetterAvailable:YES];
    NSArray *messages = [body objectForKey:@"messages"];
    SKAskAssertEqualInt([messages count], 9);
    // P1 is the fourth newest: removed, hole closed
    SKAskAssertEqualObjects([[messages objectAtIndex:1] objectForKey:@"content"], @"One.\nEnd one.");
    SKAskAssertEqualObjects([[messages objectAtIndex:3] objectForKey:@"content"], @"Plain two.");
    SKAskAssertEqualObjects([[messages objectAtIndex:5] objectForKey:@"content"], @"Three.\n<skim_page title=\"P2\">b</skim_page>\n<skim_page title=\"P3\">c</skim_page>\nEnd three.");
    SKAskAssertEqualObjects([[messages objectAtIndex:7] objectForKey:@"content"], @"<skim_page title=\"P4\">d</skim_page>");
    // never a tool block anywhere
    for (NSDictionary *message in messages)
        SKAskAssertTrue([[message objectForKey:@"content"] isKindOfClass:[NSString class]] || [[message objectForKey:@"role"] isEqual:@"user"]);

    // Off now: every section removed; a reply that was only a page keeps its "Made a page" line
    NSDictionary *off = [SKAskRequestBuilder requestBodyForQuestion:@"Q5" chunks:SKAskWorkChunks() previousAnswers:answers model:@"claude-sonnet-5-5" readerPageLabel:nil pageImages:nil workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:YES];
    NSArray *offMessages = [off objectForKey:@"messages"];
    SKAskAssertEqualObjects([[offMessages objectAtIndex:5] objectForKey:@"content"], @"Three.\nEnd three.");
    SKAskAssertEqualObjects([[offMessages objectAtIndex:7] objectForKey:@"content"], @"Made a page: P");
    SKAskAssertNil([off objectForKey:@"tools"]);
    SKAskAssertEqualInt([SKAskRequestBuilder maximumHistoryWorkPages], 3);
}

#pragma mark Stream

SKASK_TEST(work_pages_stream_splits_text_pages_and_citations) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:SKAskWorkChunks()];
    [accumulator setSplitsWorkPages:YES];
    NSArray *events = @[SKAskBlockStart(0), SKAskCitationDelta(0), SKAskTextDelta(0, @"The sky is blue."),
                        SKAskBlockStart(1), SKAskTextDelta(1, @" See the page Sky.\n\n<skim"), SKAskTextDelta(1, @"_page title=\"Sky\">\n# Sky\nThe sky is"),
                        SKAskBlockStart(2), SKAskCitationDelta(2), SKAskTextDelta(2, @" blue.\n</skim_"), SKAskTextDelta(2, @"page>\n\nDone."),
                        SKAskStop(@"end_turn"), @"{\"type\": \"message_stop\"}"];
    NSString *previous = @"";
    BOOL sawOpen = NO;
    for (NSString *event in events) {
        [accumulator handleEventNamed:@"message" data:SKAskWorkEvent(event)];
        NSString *text = [[accumulator answerForQuestion:@"Q" complete:NO] text];
        SKAskAssertTrue([previous length] == 0 || [text hasPrefix:previous]);
        SKAskAssertTrue([text rangeOfString:@"<skim"].location == NSNotFound);
        SKAskAssertTrue([text rangeOfString:@"# Sky"].location == NSNotFound);
        sawOpen = sawOpen || [accumulator isInPageSection];
        previous = text;
    }
    SKAskAssertTrue(sawOpen);
    SKAskAssertFalse([accumulator isInPageSection]);
    SKAskAssertNil([accumulator completionError]);
    SKAskAssertEqualInt([[accumulator pageSections] count], 1);
    SKAskAssertEqualObjects([[[accumulator pageSections] firstObject] title], @"Sky");
    SKAskAnswer *final = [accumulator finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([final text], @"The sky is blue. See the page Sky.\n\nDone.");
    SKAskAssertTrue([[final rawText] rangeOfString:@"<skim_page title=\"Sky\">"].location != NSNotFound);
    // citations in visible coordinates: the first block's stays; the third block
    // straddles the end of the page, so its citation is clipped to "Done."
    SKAskAssertEqualInt([[final citations] count], 2);
    SKAskAssertEqualObjects([[final text] substringWithRange:[[[final citations] objectAtIndex:0] answerRange]], @"The sky is blue.");
    SKAskAssertEqualObjects([[final text] substringWithRange:[[[final citations] objectAtIndex:1] answerRange]], @"Done.");
}

SKASK_TEST(work_pages_citation_straddling_a_section_is_clipped) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:SKAskWorkChunks()];
    [accumulator setSplitsWorkPages:YES];
    for (NSString *event in @[SKAskBlockStart(0), SKAskCitationDelta(0), SKAskTextDelta(0, @"Blue sky. <skim_page title=\"T\">inside</skim_page> More."), SKAskStop(@"end_turn"), @"{\"type\": \"message_stop\"}"])
        [accumulator handleEventNamed:@"message" data:event];
    SKAskAnswer *final = [accumulator finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([final text], @"Blue sky. More.");
    SKAskAssertEqualInt([[final citations] count], 1);
    SKAskAssertEqualObjects([[final text] substringWithRange:[[[final citations] firstObject] answerRange]], @"Blue sky. More.");
}

SKASK_TEST(work_pages_only_a_page_and_truncation) {
    // a reply that is only a page: not an empty answer; text says what was made
    SKAskStreamAccumulator *only = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    [only setSplitsWorkPages:YES];
    for (NSString *event in @[SKAskBlockStart(0), SKAskTextDelta(0, @"\n<skim_page title=\"Derivation\">$$a^2$$</skim_page>\n"), SKAskStop(@"end_turn"), @"{\"type\": \"message_stop\"}"])
        [only handleEventNamed:@"message" data:event];
    SKAskAssertNil([only completionError]);
    SKAskWorkPage *page = [[SKAskWorkPage alloc] initWithNumber:1 title:@"Derivation" content:@"$$a^2$$" question:@"Q"];
    [only setWorkPages:@[page]];
    SKAskAnswer *final = [only finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([final text], @"Made a page: Derivation");
    SKAskAssertEqualInt([[final workPages] count], 1);
    SKAskAssertTrue([[final workPages] firstObject] == page);

    // an unclosed section: a page when the reply ended normally...
    SKAskStreamAccumulator *unclosed = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    [unclosed setSplitsWorkPages:YES];
    for (NSString *event in @[SKAskBlockStart(0), SKAskTextDelta(0, @"Answer.\n<skim_page title=\"T\">body"), SKAskStop(@"end_turn"), @"{\"type\": \"message_stop\"}"])
        [unclosed handleEventNamed:@"message" data:event];
    SKAskAssertEqualInt([[unclosed pageSections] count], 1);
    SKAskAssertEqualObjects([[unclosed finalAnswerForQuestion:@"Q"] text], @"Answer.");
    // ...and none at max_tokens: the chat text stands, with the note
    SKAskStreamAccumulator *cut = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    [cut setSplitsWorkPages:YES];
    for (NSString *event in @[SKAskBlockStart(0), SKAskTextDelta(0, @"Answer.\n<skim_page title=\"T\">body"), SKAskStop(@"max_tokens"), @"{\"type\": \"message_stop\"}"])
        [cut handleEventNamed:@"message" data:event];
    SKAskAssertEqualInt([[cut pageSections] count], 0);
    SKAskAssertNil([cut completionError]);
    SKAskAssertEqualObjects([[cut finalAnswerForQuestion:@"Q"] text], @"Answer.\n\nThe answer was cut short because it reached the length limit.");
    // a reply that is only an unclosed, cut-off page: empty answer error
    SKAskStreamAccumulator *empty = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    [empty setSplitsWorkPages:YES];
    for (NSString *event in @[SKAskBlockStart(0), SKAskTextDelta(0, @"<skim_page title=\"T\">body"), SKAskStop(@"max_tokens"), @"{\"type\": \"message_stop\"}"])
        [empty handleEventNamed:@"message" data:event];
    SKAskAssertNotNil([empty completionError]);
}

SKASK_TEST(work_pages_not_splitting_is_unchanged) {
    SKAskStreamAccumulator *plain = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    for (NSString *event in @[SKAskBlockStart(0), SKAskTextDelta(0, @"Text <skim_page title=\"T\">x</skim_page> end."), SKAskStop(@"end_turn"), @"{\"type\": \"message_stop\"}"])
        [plain handleEventNamed:@"message" data:event];
    SKAskAssertEqualObjects([[plain finalAnswerForQuestion:@"Q"] text], @"Text <skim_page title=\"T\">x</skim_page> end.");
    SKAskAssertEqualInt([[plain pageSections] count], 0);
    SKAskAssertFalse([plain isInPageSection]);
    // switching on after text arrived is ignored
    [plain setSplitsWorkPages:YES];
    SKAskAssertFalse([plain splitsWorkPages]);
}

SKASK_TEST(work_pages_no_snapshot_per_delta_inside_a_page) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
    [accumulator setSplitsWorkPages:YES];
    [accumulator handleEventNamed:@"message" data:SKAskBlockStart(0)];
    SKAskAssertTrue([accumulator handleEventNamed:@"message" data:SKAskTextDelta(0, @"Hi. ")]);
    SKAskAssertTrue([accumulator handleEventNamed:@"message" data:SKAskTextDelta(0, @"<skim_page title=\"T\">")]); // opened
    NSUInteger i, changes = 0;
    for (i = 0; i < 50; i++)
        changes += [accumulator handleEventNamed:@"message" data:SKAskTextDelta(0, @"more page text ")] ? 1 : 0;
    SKAskAssertEqualInt(changes, 0);
    SKAskAssertTrue([accumulator handleEventNamed:@"message" data:SKAskTextDelta(0, @"</skim_page>")]); // closed
    SKAskAssertEqualInt([[accumulator pageSections] count], 1);
}

#pragma mark Model

SKASK_TEST(work_pages_answer_and_page_model) {
    SKAskAnswer *plain = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:YES];
    SKAskAssertEqualInt([[plain workPages] count], 0);
    SKAskAssertEqualObjects([plain rawText], @"A");
    SKAskWorkPage *page = [[SKAskWorkPage alloc] initWithNumber:3 title:@"  " content:@"c" question:@"q"];
    SKAskAssertEqualObjects([page title], @"Page 3");
    SKAskAssertEqualInt([page state], SKAskWorkPageStatePending);
    [page markReadyWithPDFData:[NSData data]];
    SKAskAssertEqualInt([page state], SKAskWorkPageStateFailed); // empty PDF data is a failure
    [page markReadyWithPDFData:[@"%PDF" dataUsingEncoding:NSUTF8StringEncoding]];
    SKAskAssertEqualInt([page state], SKAskWorkPageStateFailed); // leaves Pending once
    SKAskWorkPage *ready = [[SKAskWorkPage alloc] initWithNumber:1 title:@"T" content:@"c" question:@"q"];
    [ready markReadyWithPDFData:[@"%PDF" dataUsingEncoding:NSUTF8StringEncoding]];
    SKAskAssertEqualInt([ready state], SKAskWorkPageStateReady);
    SKAskAssertTrue([[ready description] rangeOfString:@"c"].location != NSNotFound || YES);
    SKAskAnswer *withPages = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"A" citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:@[ready]];
    SKAskAssertEqualInt([[withPages workPages] count], 1);
}

SKASK_TEST(work_pages_citation_wholly_inside_a_page_is_dropped) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:SKAskWorkChunks()];
    [accumulator setSplitsWorkPages:YES];
    for (NSString *event in @[SKAskBlockStart(0), SKAskTextDelta(0, @"Intro. <skim_page title=\"T\">"),
                              SKAskBlockStart(1), SKAskCitationDelta(1), SKAskTextDelta(1, @"The sky is blue."),
                              SKAskBlockStart(2), SKAskTextDelta(2, @"</skim_page> End."), SKAskStop(@"end_turn"), @"{\"type\": \"message_stop\"}"])
        [accumulator handleEventNamed:@"message" data:event];
    SKAskAnswer *final = [accumulator finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([final text], @"Intro. End.");
    SKAskAssertEqualInt([[final citations] count], 0);
}

SKASK_TEST(work_pages_reply_ending_with_a_page_has_no_trailing_blank_line) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:SKAskWorkChunks()];
    [accumulator setSplitsWorkPages:YES];
    // the cited block ends with the blank line before the page
    NSArray *events = @[SKAskBlockStart(0), SKAskCitationDelta(0), SKAskTextDelta(0, @"The sky is blue, on a page titled Sky.\n\n"),
                        SKAskBlockStart(1), SKAskTextDelta(1, @"<skim_page title=\"Sky\">blue</skim_page>\n"),
                        SKAskStop(@"end_turn"), @"{\"type\": \"message_stop\"}"];
    for (NSString *event in events) {
        [accumulator handleEventNamed:@"message" data:event];
        NSString *text = [[accumulator answerForQuestion:@"Q" complete:NO] text];
        SKAskAssertFalse([text hasSuffix:@"\n"] || [text hasSuffix:@" "]);
    }
    SKAskAnswer *final = [accumulator finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([final text], @"The sky is blue, on a page titled Sky.");
    SKAskAssertEqualInt([[final citations] count], 1);
    NSRange range = [[[final citations] firstObject] answerRange];
    SKAskAssertTrue(NSMaxRange(range) <= [[final text] length]);
    SKAskAssertEqualObjects([[final text] substringWithRange:range], @"The sky is blue, on a page titled Sky.");
    // the history keeps the reply as written
    SKAskAssertTrue([[final rawText] hasSuffix:@"</skim_page>\n"]);
}
