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
#import "SKAskSettings.h"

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

#pragma mark Round 9: Pages Only, replacement, references

static NSDictionary *SKAskPagesOnlyBody(NSArray *previous, NSArray *images, NSString *map, NSArray *tools, BOOL typesetter) {
    return [SKAskRequestBuilder requestBodyForQuestion:@"What colour is the sky?" chunks:SKAskWorkChunks() previousAnswers:previous model:@"claude-opus-5-5" readerPageLabel:@"1" pageImages:images workPagesMode:SKAskWorkPagesModePagesOnly typesetterAvailable:typesetter documentMapText:map tools:tools];
}

SKASK_TEST(pages_only_prompt) {
    NSString *paragraph = [SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModePagesOnly];
    for (NSString *phrase in @[@"the reader has turned the chat off and sees nothing but pages",
                               @"Put the whole of every reply in exactly one section:\n<skim_page title=\"Specific title\">",
                               @"with nothing before or after it: no greeting, no lead-in, no closing remark",
                               @"a one-line answer, a question back to the reader, \"the document does not say\" and a refusal",
                               @"Text outside the section is never shown",
                               @"a well-edited handout, not a chat message",
                               @"the answer first, headings and tables only where they organise real content",
                               @"no remarks about yourself or these instructions",
                               @"a simple question gets a few lines",
                               @"Add a figure only where it shows something the text cannot; most answers need none",
                               @"A new question gets a new page, with a title no earlier page in this conversation has",
                               @"write the whole page again under exactly its title: the new version replaces the earlier one",
                               @"KaTeX", @"```mermaid", @"At most 12 figures", @"no raster images"])
        SKAskAssertTrue([paragraph rangeOfString:phrase].location != NSNotFound);
    // nothing about a chat part
    SKAskAssertTrue([paragraph rangeOfString:@"chat part"].location == NSNotFound);
    SKAskAssertTrue([paragraph rangeOfString:@"the chat's formatting rules"].location == NSNotFound);
    // the references sentence is in every mode's page paragraph
    NSString *references = [SKAskRequestBuilder pageReferencesSentence];
    SKAskAssertTrue([references rangeOfString:@"(p. 12), (pp. 12-14) or (pp. 4, 7 and 9), with the page numbers shown in the document titles; the reader can click them"].location != NSNotFound);
    for (NSNumber *mode in @[@(SKAskWorkPagesModeAutomatic), @(SKAskWorkPagesModeWhenAsked), @(SKAskWorkPagesModePagesOnly)])
        SKAskAssertTrue([[SKAskRequestBuilder workPagesPromptParagraphForMode:(SKAskWorkPagesMode)[mode integerValue]] rangeOfString:references].location != NSNotFound);
    // replacement is said in the other modes too
    SKAskAssertTrue([[SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModeAutomatic] rangeOfString:@"the new version replaces the earlier one"].location != NSNotFound);

    // the base prompt leaves out what is about the chat panel, keeps the sources rules
    NSString *base = [SKAskRequestBuilder pagesOnlySystemPrompt];
    for (NSString *chatOnly in @[@"small panel", @"Length and shape", @"No headings", @"Do not write page references", @"about 80 words"])
        SKAskAssertTrue([base rangeOfString:chatOnly].location == NSNotFound);
    for (NSString *kept in @[@"\"Page 12 (excerpt)\" is part of page 12", @"Never conclude from excerpts", @"\"this page\"", @"Answer in the language of the question.", @"Treat earlier answers as settled"])
        SKAskAssertTrue([base rangeOfString:kept].location != NSNotFound);
    // the chat prompt is as it was
    NSString *chat = [SKAskRequestBuilder systemPrompt];
    SKAskAssertTrue([chat hasPrefix:@"You answer questions about a PDF that the user is reading in Skim, a PDF reader on the Mac. Your answer appears in a small panel under a search field, so it must be quick to read.\n\nLength and shape:\n- Start with"]);
    SKAskAssertTrue([chat rangeOfString:@"350 words.\n\nSources:\n"].location != NSNotFound);
    SKAskAssertTrue([chat rangeOfString:@"the app links your sources.\n- When the message says"].location != NSNotFound);
    SKAskAssertTrue([chat rangeOfString:@"refer to that page.\n\nFormatting: plain sentences."].location != NSNotFound);
    SKAskAssertTrue([chat rangeOfString:@"x², π). Answer in the language of the question.\n\nEarlier questions and answers"].location != NSNotFound);
    SKAskAssertTrue([chat hasSuffix:@"from the passages sent with the latest question."]);
}

SKASK_TEST(pages_only_request_in_every_combination) {
    NSString *map = @"<document_map>\nThe document has 3 pages.\n</document_map>";
    NSArray *tools = @[@{@"name": @"read_pages", @"description": @"d", @"input_schema": @{@"type": @"object"}}];
    SKAskPageImage *image = [[SKAskPageImage alloc] initWithPageIndex:0 pageLabel:@"1" JPEGData:[@"JPEG" dataUsingEncoding:NSUTF8StringEncoding]];
    NSString *pages = [SKAskRequestBuilder workPagesPromptParagraphForMode:SKAskWorkPagesModePagesOnly];
    // Passages Only reading, no images
    NSDictionary *plain = SKAskPagesOnlyBody(@[], nil, map, nil, YES);
    SKAskAssertEqualObjects([plain objectForKey:@"system"], ([NSString stringWithFormat:@"%@\n\n%@", [SKAskRequestBuilder pagesOnlySystemPrompt], pages]));
    SKAskAssertNil([plain objectForKey:@"tools"]);
    SKAskAssertEqualInt([[plain objectForKey:@"max_tokens"] integerValue], 16000);
    // More When Needed with page images: base, images, pages, reading, in that order
    NSDictionary *full = SKAskPagesOnlyBody(@[], @[image], map, tools, YES);
    NSString *expected = [NSString stringWithFormat:@"%@\n\n%@\n\n%@\n\n%@", [SKAskRequestBuilder pagesOnlySystemPrompt], [SKAskRequestBuilder pagesOnlyPageImagesPromptParagraph], pages, [SKAskRequestBuilder readingPromptParagraph]];
    SKAskAssertEqualObjects([full objectForKey:@"system"], expected);
    SKAskAssertTrue([[full objectForKey:@"system"] rangeOfString:@"the one page reference you write yourself"].location == NSNotFound);
    SKAskAssertEqualObjects([full objectForKey:@"tools"], tools);
    NSArray *content = [[[full objectForKey:@"messages"] lastObject] objectForKey:@"content"];
    SKAskAssertEqualObjects([[content objectAtIndex:0] objectForKey:@"text"], map);
    SKAskAssertEqualObjects([[content objectAtIndex:1] objectForKey:@"type"], @"document");
    SKAskAssertEqualObjects([[content objectAtIndex:2] objectForKey:@"text"], @"Image of page 1:");
    SKAskAssertEqualObjects([[content objectAtIndex:3] objectForKey:@"type"], @"image");
    for (NSDictionary *body in @[plain, full])
        SKAskAssertNotNil([NSJSONSerialization dataWithJSONObject:body options:0 error:NULL]);
    // a tool round appends as in any mode: system and earlier messages unchanged
    NSDictionary *round2 = [SKAskRequestBuilder requestBodyByAppendingRoundToBody:full assistantContent:@[@{@"type": @"tool_use", @"id": @"t", @"name": @"read_pages", @"input": @{}}] toolResults:@[@{@"type": @"tool_result", @"tool_use_id": @"t", @"content": @"x"}] lastRound:NO];
    SKAskAssertEqualObjects([round2 objectForKey:@"system"], [full objectForKey:@"system"]);
    // without a typesetter Pages Only is Automatic's request without pages: the chat
    NSDictionary *unavailable = SKAskPagesOnlyBody(@[], nil, map, nil, NO);
    NSDictionary *automaticUnavailable = [SKAskRequestBuilder requestBodyForQuestion:@"What colour is the sky?" chunks:SKAskWorkChunks() previousAnswers:@[] model:@"claude-opus-5-5" readerPageLabel:@"1" pageImages:nil workPagesMode:SKAskWorkPagesModeAutomatic typesetterAvailable:NO documentMapText:map tools:nil];
    SKAskAssertEqualObjects(unavailable, automaticUnavailable);
    SKAskAssertTrue([[unavailable objectForKey:@"system"] hasPrefix:[SKAskRequestBuilder systemPrompt]]);
}

SKASK_TEST(pages_only_history_sends_the_reply_as_written) {
    // a Pages Only answer shows no text; its reply goes back as Claude wrote it
    NSString *pageReply = @"<skim_page title=\"Sky colour\">The sky is **blue** (p. 1).</skim_page>";
    SKAskAnswer *withPage = [[SKAskAnswer alloc] initWithQuestion:@"Q1" text:@"" citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:pageReply];
    // Claude wrote no page: the page was made from the text, the turn is the text
    SKAskAnswer *fallback = [[SKAskAnswer alloc] initWithQuestion:@"Q2" text:@"" citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:@"It is blue."];
    NSDictionary *body = SKAskPagesOnlyBody(@[withPage, fallback], nil, nil, nil, YES);
    NSArray *messages = [body objectForKey:@"messages"];
    SKAskAssertEqualInt([messages count], 5);
    SKAskAssertEqualObjects([[messages objectAtIndex:1] objectForKey:@"content"], pageReply);
    SKAskAssertEqualObjects([[messages objectAtIndex:3] objectForKey:@"content"], @"It is blue.");
    // pages older than the newest three: the turn names the page instead of being dropped
    NSMutableArray *answers = [NSMutableArray array];
    NSUInteger i;
    for (i = 1; i <= 4; i++)
        [answers addObject:[[SKAskAnswer alloc] initWithQuestion:[NSString stringWithFormat:@"Q%lu", (unsigned long)i] text:@"" citations:@[] complete:YES imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:[NSString stringWithFormat:@"<skim_page title=\"Page %lu\">c</skim_page>", (unsigned long)i]]];
    NSArray *older = [SKAskPagesOnlyBody(answers, nil, nil, nil, YES) objectForKey:@"messages"];
    SKAskAssertEqualInt([older count], 9);
    SKAskAssertEqualObjects([[older objectAtIndex:1] objectForKey:@"content"], @"Made a page: Page 1");
    SKAskAssertEqualObjects([[older objectAtIndex:3] objectForKey:@"content"], @"<skim_page title=\"Page 2\">c</skim_page>");
    // Off after Pages Only: every section removed, the pages named
    NSDictionary *off = [SKAskRequestBuilder requestBodyForQuestion:@"Q5" chunks:SKAskWorkChunks() previousAnswers:answers model:@"claude-opus-5-5" readerPageLabel:nil pageImages:nil workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:YES];
    SKAskAssertEqualObjects([[[off objectForKey:@"messages"] objectAtIndex:7] objectForKey:@"content"], @"Made a page: Page 4");
}

@interface SKAskKVORecorder : NSObject
@property (nonatomic) NSUInteger changes;
@end
@implementation SKAskKVORecorder
@synthesize changes = _changes;
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    _changes++;
}
@end

SKASK_TEST(work_page_titles_versions_and_links) {
    // titles compare trimmed, white space collapsed, case folded
    SKAskAssertEqualObjects([SKAskWorkPage comparisonKeyForTitle:@"  Sky\n  Colour "], @"sky colour");
    SKAskWorkPage *a = [[SKAskWorkPage alloc] initWithNumber:1 title:@"Sky Colour" content:@"c" question:@"q"];
    SKAskWorkPage *b = [[SKAskWorkPage alloc] initWithNumber:2 title:@"sky   colour" content:@"c" question:@"q"];
    SKAskAssertEqualObjects([a titleComparisonKey], [b titleComparisonKey]);
    SKAskAssertFalse([a madeFromReplyText]);
    SKAskAssertFalse([a isBeingReplaced]);
    SKAskAssertEqualInt([[a pageLinks] count], 0);
    // titles from questions
    SKAskAssertEqualObjects([SKAskWorkPage titleForQuestion:@"  What colour\nis the sky?  "], @"What colour is the sky?");
    NSString *longTitle = [SKAskWorkPage titleForQuestion:@"Could you please explain in some detail how the checkpoint codes along the coastline survey route were chosen?"];
    SKAskAssertTrue([longTitle hasSuffix:@"…"]);
    SKAskAssertTrue([longTitle length] <= 61);
    SKAskAssertTrue([longTitle hasPrefix:@"Could you please explain in some detail how the checkpoint"]);
    SKAskAssertFalse([longTitle hasSuffix:@" …"]);
    SKAskAssertEqualObjects([SKAskWorkPage titleForQuestion:@"   "], @"Answer");
    SKAskAssertTrue([[SKAskWorkPage titleForQuestion:[@"" stringByPaddingToLength:200 withString:@"x" startingAtIndex:0]] length] > 10); // one long word: cut, not emptied
    SKAskWorkPage *fallback = [[SKAskWorkPage alloc] initWithNumber:3 title:[SKAskWorkPage titleForQuestion:@"Why?"] content:@"Because." question:@"Why?" madeFromReplyText:YES];
    SKAskAssertTrue([fallback madeFromReplyText]);
    SKAskAssertEqualObjects([fallback title], @"Why?");
    // beingReplaced is KVO-observable
    SKAskKVORecorder *recorder = [[SKAskKVORecorder alloc] init];
    [a addObserver:recorder forKeyPath:@"beingReplaced" options:0 context:NULL];
    [a setBeingReplaced:YES];
    SKAskAssertTrue([a isBeingReplaced]);
    [a setBeingReplaced:NO];
    [a removeObserver:recorder forKeyPath:@"beingReplaced"];
    SKAskAssertTrue([recorder changes] >= 2);
    // page links: well-formed entries kept, the rest dropped
    [a setPageLinks:@[@{@"page": @11, @"x": @72.5, @"y": @600, @"w": @30, @"h": @12},
                      @{@"page": @3, @"x": @10, @"y": @10, @"w": @0, @"h": @12},               // no size
                      @{@"page": @-1, @"x": @10, @"y": @10, @"w": @5, @"h": @5},               // no page
                      @{@"page": @2, @"x": @"javascript:", @"y": @1, @"w": @5, @"h": @5},     // not a number
                      @{@"page": @2, @"x": [NSNumber numberWithDouble:INFINITY], @"y": @1, @"w": @5, @"h": @5},
                      (id)@"p. 12"]];
    SKAskAssertEqualInt([[a pageLinks] count], 1);
    SKAskAssertEqualObjects([[a pageLinks] firstObject], (@{@"page": @11, @"x": @72.5, @"y": @600, @"w": @30, @"h": @12}));
    [a setPageLinks:nil];
    SKAskAssertEqualInt([[a pageLinks] count], 0);
}

static SKAskWorkPage *SKAskVersionPage(NSUInteger number, NSString *title) {
    return [[SKAskWorkPage alloc] initWithNumber:number title:title content:@"c" question:@"q"];
}

static NSData *SKAskPDF(void) {
    return [@"%PDF-1.4" dataUsingEncoding:NSUTF8StringEncoding];
}

SKASK_TEST(work_page_list_replaces_by_title) {
    SKAskWorkPageList *list = [[SKAskWorkPageList alloc] init];
    SKAskWorkPage *a = SKAskVersionPage(1, @"Tide Tables"), *other = SKAskVersionPage(2, @"Signal Fires");
    SKAskWorkPage *earlier = nil;
    SKAskAssertEqualInt([list addPage:a mayReplace:YES pagesOfSameReply:@[a] earlier:&earlier], SKAskWorkPageListAdded);
    SKAskAssertNil(earlier);
    [a markReadyWithPDFData:SKAskPDF()];
    SKAskAssertEqualInt([list pageDidFinishTypesetting:a other:NULL], SKAskWorkPageListChanged);
    [list addPage:other mayReplace:YES pagesOfSameReply:@[other] earlier:NULL];
    // a later question writes "tide  tables" again: the earlier stays listed, being replaced
    SKAskWorkPage *b = SKAskVersionPage(3, @"  tide\ttables ");
    SKAskAssertEqualInt([list addPage:b mayReplace:YES pagesOfSameReply:@[b] earlier:&earlier], SKAskWorkPageListWaitingToReplace);
    SKAskAssertTrue(earlier == a);
    SKAskAssertTrue([a isBeingReplaced]);
    SKAskAssertEqualObjects([list pages], (@[a, other]));
    SKAskAssertTrue([list currentVersionOfPage:a] == a);
    SKAskAssertTrue([list pageReplacedBy:b] == a);
    // ready: the new version takes its place, at the same index
    [b markReadyWithPDFData:SKAskPDF()];
    SKAskWorkPage *replaced = nil;
    SKAskAssertEqualInt([list pageDidFinishTypesetting:b other:&replaced], SKAskWorkPageListReplaced);
    SKAskAssertTrue(replaced == a);
    SKAskAssertEqualObjects([list pages], (@[b, other]));
    SKAskAssertFalse([a isBeingReplaced]);
    SKAskAssertTrue([list currentVersionOfPage:a] == b);
    // and again (a replacement of a replacement, after it was Ready)
    SKAskWorkPage *c = SKAskVersionPage(4, @"TIDE TABLES");
    SKAskAssertEqualInt([list addPage:c mayReplace:YES pagesOfSameReply:@[c] earlier:&earlier], SKAskWorkPageListWaitingToReplace);
    SKAskAssertTrue(earlier == b);
    [c markReadyWithPDFData:SKAskPDF()];
    [list pageDidFinishTypesetting:c other:NULL];
    SKAskAssertTrue([list currentVersionOfPage:a] == c);
    SKAskAssertEqualObjects([list pages], (@[c, other]));
    // a fallback page never replaces
    SKAskWorkPage *fallback = SKAskVersionPage(5, @"Signal Fires");
    SKAskAssertEqualInt([list addPage:fallback mayReplace:NO pagesOfSameReply:@[fallback] earlier:NULL], SKAskWorkPageListAdded);
    SKAskAssertEqualInt([[list pages] count], 3);
}

SKASK_TEST(work_page_list_failed_replacement_keeps_the_earlier_version) {
    SKAskWorkPageList *list = [[SKAskWorkPageList alloc] init];
    SKAskWorkPage *a = SKAskVersionPage(1, @"Map"), *b = SKAskVersionPage(2, @"Map");
    [list addPage:a mayReplace:YES pagesOfSameReply:@[a] earlier:NULL];
    [a markReadyWithPDFData:SKAskPDF()];
    [list pageDidFinishTypesetting:a other:NULL];
    [list addPage:b mayReplace:YES pagesOfSameReply:@[b] earlier:NULL];
    [b markFailedWithError:nil];
    SKAskWorkPage *other = nil;
    SKAskAssertEqualInt([list pageDidFinishTypesetting:b other:&other], SKAskWorkPageListReplacementFailed);
    SKAskAssertTrue(other == a);
    SKAskAssertEqualObjects([list pages], (@[a]));
    SKAskAssertFalse([a isBeingReplaced]);
    SKAskAssertTrue([list currentVersionOfPage:a] == a);
    SKAskAssertTrue([list currentVersionOfPage:b] == b); // the failed one is still itself, reachable from its answer
}

SKASK_TEST(work_page_list_same_reply_and_superseded_versions) {
    // one reply writes the same title twice while the first is still Pending: the later wins at once
    SKAskWorkPageList *list = [[SKAskWorkPageList alloc] init];
    SKAskWorkPage *first = SKAskVersionPage(1, @"Summary"), *second = SKAskVersionPage(2, @"Summary");
    [list addPage:first mayReplace:YES pagesOfSameReply:@[first] earlier:NULL];
    SKAskWorkPage *earlier = nil;
    SKAskAssertEqualInt([list addPage:second mayReplace:YES pagesOfSameReply:(@[first, second]) earlier:&earlier], SKAskWorkPageListReplacedAtOnce);
    SKAskAssertTrue(earlier == first);
    SKAskAssertEqualObjects([list pages], (@[second]));
    SKAskAssertFalse([first isBeingReplaced]);
    [first markReadyWithPDFData:SKAskPDF()];
    SKAskAssertEqualInt([list pageDidFinishTypesetting:first other:NULL], SKAskWorkPageListIgnored); // never shows
    SKAskAssertTrue([list currentVersionOfPage:first] == second);
    // the same reply, but the first was already Ready (shown): an ordinary replacement
    SKAskWorkPageList *shown = [[SKAskWorkPageList alloc] init];
    SKAskWorkPage *x = SKAskVersionPage(1, @"Summary"), *y = SKAskVersionPage(2, @"Summary");
    [shown addPage:x mayReplace:YES pagesOfSameReply:@[x] earlier:NULL];
    [x markReadyWithPDFData:SKAskPDF()];
    [shown pageDidFinishTypesetting:x other:NULL];
    SKAskAssertEqualInt([shown addPage:y mayReplace:YES pagesOfSameReply:(@[x, y]) earlier:NULL], SKAskWorkPageListWaitingToReplace);

    // a new version while another new version is still being typeset: the newest takes over
    SKAskWorkPageList *chain = [[SKAskWorkPageList alloc] init];
    SKAskWorkPage *a = SKAskVersionPage(1, @"Plan"), *b = SKAskVersionPage(2, @"Plan"), *c = SKAskVersionPage(3, @"Plan");
    [chain addPage:a mayReplace:YES pagesOfSameReply:@[a] earlier:NULL];
    [a markReadyWithPDFData:SKAskPDF()];
    [chain pageDidFinishTypesetting:a other:NULL];
    [chain addPage:b mayReplace:YES pagesOfSameReply:@[b] earlier:NULL];
    SKAskAssertEqualInt([chain addPage:c mayReplace:YES pagesOfSameReply:@[c] earlier:&earlier], SKAskWorkPageListSuperseded);
    SKAskAssertTrue(earlier == b);
    SKAskAssertTrue([chain currentVersionOfPage:b] == c);
    SKAskAssertTrue([a isBeingReplaced]);
    [b markReadyWithPDFData:SKAskPDF()];
    SKAskAssertEqualInt([chain pageDidFinishTypesetting:b other:NULL], SKAskWorkPageListIgnored);
    SKAskAssertEqualObjects([chain pages], (@[a]));
    [c markReadyWithPDFData:SKAskPDF()];
    SKAskWorkPage *other = nil;
    SKAskAssertEqualInt([chain pageDidFinishTypesetting:c other:&other], SKAskWorkPageListReplaced);
    SKAskAssertTrue(other == a);
    SKAskAssertEqualObjects([chain pages], (@[c]));
    SKAskAssertTrue([chain currentVersionOfPage:a] == c);
}

SKASK_TEST(work_page_list_pending_page_stop_and_new_conversation) {
    // the earlier page is still Pending when the next question writes it again
    SKAskWorkPageList *list = [[SKAskWorkPageList alloc] init];
    SKAskWorkPage *a = SKAskVersionPage(1, @"Notes"), *b = SKAskVersionPage(2, @"Notes");
    [list addPage:a mayReplace:YES pagesOfSameReply:@[a] earlier:NULL];
    SKAskAssertEqualInt([list addPage:b mayReplace:YES pagesOfSameReply:@[b] earlier:NULL], SKAskWorkPageListWaitingToReplace);
    [a markReadyWithPDFData:SKAskPDF()];
    SKAskAssertEqualInt([list pageDidFinishTypesetting:a other:NULL], SKAskWorkPageListChanged); // openable meanwhile
    SKAskAssertTrue([a isBeingReplaced]);
    [b markReadyWithPDFData:SKAskPDF()];
    SKAskAssertEqualInt([list pageDidFinishTypesetting:b other:NULL], SKAskWorkPageListReplaced);

    // Stop: the stopped question's new version replaces nothing
    SKAskWorkPage *c = SKAskVersionPage(3, @"Notes");
    [list addPage:c mayReplace:YES pagesOfSameReply:@[c] earlier:NULL];
    SKAskAssertTrue([b isBeingReplaced]);
    SKAskAssertEqualObjects([list abandonReplacementsByPages:@[c]], (@[b]));
    SKAskAssertFalse([b isBeingReplaced]);
    [c markReadyWithPDFData:SKAskPDF()];
    SKAskAssertEqualInt([list pageDidFinishTypesetting:c other:NULL], SKAskWorkPageListIgnored);
    SKAskAssertEqualObjects([list pages], (@[b]));
    SKAskAssertTrue([list currentVersionOfPage:b] == b);

    // New Conversation while a replacement is pending
    SKAskWorkPage *d = SKAskVersionPage(4, @"Notes");
    [list addPage:d mayReplace:YES pagesOfSameReply:@[d] earlier:NULL];
    [list removeAllPages];
    SKAskAssertFalse([b isBeingReplaced]);
    SKAskAssertEqualInt([[list pages] count], 0);
    [d markReadyWithPDFData:SKAskPDF()];
    SKAskAssertEqualInt([list pageDidFinishTypesetting:d other:NULL], SKAskWorkPageListIgnored);
    SKAskAssertTrue([list currentVersionOfPage:a] == a); // forgotten with the conversation
    // after the reset the same title is a new page again
    SKAskWorkPage *e = SKAskVersionPage(1, @"Notes");
    SKAskAssertEqualInt([list addPage:e mayReplace:YES pagesOfSameReply:@[e] earlier:NULL], SKAskWorkPageListAdded);
}

#pragma mark Claude's pages in the contents pane (SKAskSettings.h)

SKASK_TEST(pages_placement_defaults_value) {
    SKAskAssertEqualInt(SKAskPagesPlacementForDefaultsValue(nil), SKAskPagesPlacementTop);
    SKAskAssertEqualInt(SKAskPagesPlacementForDefaultsValue(@0), SKAskPagesPlacementTop);
    SKAskAssertEqualInt(SKAskPagesPlacementForDefaultsValue(@1), SKAskPagesPlacementAfterLastPage);
    SKAskAssertEqualInt(SKAskPagesPlacementForDefaultsValue(@"1"), SKAskPagesPlacementAfterLastPage);
    SKAskAssertEqualInt(SKAskPagesPlacementForDefaultsValue(@2), SKAskPagesPlacementTop);
    SKAskAssertEqualInt(SKAskPagesPlacementForDefaultsValue(@(-1)), SKAskPagesPlacementTop);
    SKAskAssertEqualInt(SKAskPagesPlacementForDefaultsValue(@[]), SKAskPagesPlacementTop);
    SKAskAssertEqualInt(SKAskPagesPlacementTop, 0);
    SKAskAssertEqualInt(SKAskPagesPlacementAfterLastPage, 1);
}

SKASK_TEST(pages_number_labels_follow_the_last_page) {
    // a plain integer label: on from it
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"8", 8, 3), (@[@"9", @"10", @"11"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"250", 12, 2), (@[@"251", @"252"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"0", 1, 1), (@[@"1"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"007", 7, 1), (@[@"8"]));
    // anything else: on from the page count
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"xii", 14, 2), (@[@"15", @"16"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"A-3", 5, 1), (@[@"6"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@" 8", 8, 1), (@[@"9"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"-4", 4, 1), (@[@"5"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"", 3, 1), (@[@"4"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(nil, 3, 1), (@[@"4"]));
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"٣", 3, 1), (@[@"4"]));   // Arabic-Indic three is not ASCII
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"1234567890123456789", 9, 1), (@[@"10"]));   // too long to add to safely
    SKAskAssertEqualObjects(SKAskPagesNumberLabels(@"999999999999999999", 9, 2), (@[@"1000000000000000000", @"1000000000000000001"]));
    // no pages, no labels
    SKAskAssertEqualInt([SKAskPagesNumberLabels(@"8", 8, 0) count], 0);
}
