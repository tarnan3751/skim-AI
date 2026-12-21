//
//  SKAskPageSectionSplitterTests.m
//  Skim - Find and Ask
//

#import "SKAskTest.h"
#import "SKAskPageSectionSplitter.h"

// Feeds `string` in pieces of `step` characters (composed sequences kept
// whole), checking after each piece that the visible text only grew and
// never shows a partial tag or a section's text.
static SKAskPageSectionSplitter *SKAskSplitInSteps(NSString *string, NSUInteger step, BOOL truncated, NSString *forbidden) {
    SKAskPageSectionSplitter *splitter = [[SKAskPageSectionSplitter alloc] init];
    NSString *previous = @"";
    NSUInteger location = 0;
    while (location < [string length]) {
        NSRange range = [string rangeOfComposedCharacterSequencesForRange:NSMakeRange(location, MIN(step, [string length] - location))];
        [splitter appendString:[string substringWithRange:range]];
        location = NSMaxRange(range);
        NSString *visible = [splitter visibleText];
        SKAskAssertTrue([previous length] == 0 || [visible hasPrefix:previous]);
        SKAskAssertTrue([[visible lowercaseString] rangeOfString:@"<skim"].location == NSNotFound || [[string lowercaseString] rangeOfString:@"<skim_pages"].location != NSNotFound);
        if (forbidden)
            SKAskAssertTrue([visible rangeOfString:forbidden].location == NSNotFound);
        previous = visible;
    }
    [splitter finishTruncated:truncated];
    SKAskAssertTrue([previous length] == 0 || [[splitter visibleText] hasPrefix:previous]);
    return splitter;
}

static void SKAskCheckEverySplit(NSString *string, NSString *expectedVisible, NSUInteger expectedPages, NSString *forbidden) {
    NSUInteger step;
    for (step = 1; step <= [string length] + 1; step++) {
        SKAskPageSectionSplitter *splitter = SKAskSplitInSteps(string, step, NO, forbidden);
        SKAskAssertEqualObjects([splitter visibleText], expectedVisible);
        SKAskAssertEqualInt([[splitter sections] count], expectedPages);
        SKAskAssertEqualObjects([splitter rawText], string);
        if ([[splitter visibleText] isEqualToString:expectedVisible] == NO)
            return; // one report is enough
    }
}

SKASK_TEST(splitter_plain_text_is_unchanged) {
    NSString *text = @"The keepers trimmed the wicks at dusk. If a < b and b > c, then x<y. HTML: <b>bold</b>, <skim> <skim_pages> <skim_page2>.";
    SKAskCheckEverySplit(text, text, 0, nil);
}

SKASK_TEST(splitter_section_between_text) {
    NSString *reply = @"The cycle has four steps.\n\n<skim_page title=\"Calvin cycle\">\n# Steps\n$$x^2$$\n```svg\n<svg viewBox=\"0 0 10 10\"></svg>\n```\n</skim_page>\n\nSee the page Calvin cycle.";
    SKAskCheckEverySplit(reply, @"The cycle has four steps.\n\nSee the page Calvin cycle.", 1, @"# Steps");
    SKAskPageSectionSplitter *splitter = [SKAskPageSectionSplitter splitterForString:reply];
    SKAskPageSection *section = [[splitter sections] firstObject];
    SKAskAssertEqualObjects([section title], @"Calvin cycle");
    SKAskAssertEqualObjects([section content], @"\n# Steps\n$$x^2$$\n```svg\n<svg viewBox=\"0 0 10 10\"></svg>\n```\n");
    SKAskAssertEqualObjects([reply substringWithRange:[section rawRange]], ([reply substringWithRange:NSMakeRange(27, [reply length] - 27 - [@"\n\nSee the page Calvin cycle." length])]));
    SKAskAssertFalse([splitter isInSection]);
}

SKASK_TEST(splitter_closes_the_hole) {
    SKAskAssertEqualObjects([[SKAskPageSectionSplitter splitterForString:@"Text. <skim_page title=\"A\">x</skim_page> More."] visibleText], @"Text. More.");
    SKAskAssertEqualObjects([[SKAskPageSectionSplitter splitterForString:@"Text.<skim_page title=\"A\">x</skim_page>\n\nMore."] visibleText], @"Text.\n\nMore.");
    SKAskAssertEqualObjects([[SKAskPageSectionSplitter splitterForString:@"Text.\n\n<skim_page title=\"A\">x</skim_page>\n\nMore."] visibleText], @"Text.\n\nMore.");
    SKAskAssertEqualObjects([[SKAskPageSectionSplitter splitterForString:@"<skim_page title=\"A\">x</skim_page>\n\nAnswer."] visibleText], @"Answer.");
    SKAskAssertEqualObjects([[SKAskPageSectionSplitter splitterForString:@"Answer.\n\n<skim_page title=\"A\">x</skim_page>\n"] visibleText], @"Answer.");
    // two sections in a row
    SKAskPageSectionSplitter *two = [SKAskPageSectionSplitter splitterForString:@"Intro.\n<skim_page title=\"A\">a</skim_page>\n<skim_page title=\"B\">b</skim_page>\nOutro."];
    SKAskAssertEqualObjects([two visibleText], @"Intro.\nOutro.");
    SKAskAssertEqualInt([[two sections] count], 2);
}

SKASK_TEST(splitter_lenient_tags) {
    NSArray *variants = @[@"<skim_page title='Single quotes'>body</skim_page>",
                          @"<SKIM_PAGE TITLE=\"Upper case\">body</SKIM_PAGE>",
                          @"< skim_page   title = \"Spaces\"  >body</ skim_page >",
                          @"<skim_page id=\"7\" title=\"Extra attributes\" kind=\"diagram\">body</skim_page>",
                          @"<skim_page title=Unquoted>body</skim_page>",
                          @"<skim_page title=\"a > b\">body</skim_page>"];
    NSArray *titles = @[@"Single quotes", @"Upper case", @"Spaces", @"Extra attributes", @"Unquoted", @"a > b"];
    NSUInteger i;
    for (i = 0; i < [variants count]; i++) {
        NSString *reply = [NSString stringWithFormat:@"Chat.%@ Done.", [variants objectAtIndex:i]];
        SKAskCheckEverySplit(reply, @"Chat. Done.", 1, @"body");
        SKAskAssertEqualObjects([[[[SKAskPageSectionSplitter splitterForString:reply] sections] firstObject] title], [titles objectAtIndex:i]);
    }
    // missing or empty title, entities
    SKAskAssertNil([[[[SKAskPageSectionSplitter splitterForString:@"<skim_page>body</skim_page>"] sections] firstObject] title]);
    SKAskAssertNil([[[[SKAskPageSectionSplitter splitterForString:@"<skim_page title=\"  \">body</skim_page>"] sections] firstObject] title]);
    SKAskAssertEqualObjects([[[[SKAskPageSectionSplitter splitterForString:@"<skim_page title=\"R&amp;D &lt;2&gt; &quot;x&quot; &#39;y&#39; &#x3C0; &bogus; &\">b</skim_page>"] sections] firstObject] title], @"R&D <2> \"x\" 'y' π &bogus; &");
}

SKASK_TEST(splitter_unclosed_nested_stray_and_limits) {
    // never closed: a page when the stream ended normally...
    SKAskPageSectionSplitter *unclosed = SKAskSplitInSteps(@"Answer.\n<skim_page title=\"T\">half a page", 3, NO, @"half");
    SKAskAssertEqualObjects([unclosed visibleText], @"Answer.");
    SKAskAssertEqualInt([[unclosed sections] count], 1);
    SKAskAssertEqualObjects([[[unclosed sections] firstObject] content], @"half a page");
    // ...and none when it was cut off; the chat text stands
    SKAskPageSectionSplitter *truncated = SKAskSplitInSteps(@"Answer.\n<skim_page title=\"T\">half a page", 3, YES, @"half");
    SKAskAssertEqualObjects([truncated visibleText], @"Answer.");
    SKAskAssertEqualInt([[truncated sections] count], 0);
    // while open
    SKAskPageSectionSplitter *open = [[SKAskPageSectionSplitter alloc] init];
    [open appendString:@"A <skim_page title=\"T\">b"];
    SKAskAssertTrue([open isInSection]);
    [open appendString:@"</skim_pa"];
    SKAskAssertTrue([open isInSection]);
    [open appendString:@"ge>"];
    SKAskAssertFalse([open isInSection]);
    // a nested open tag is text of the outer page
    SKAskPageSectionSplitter *nested = [SKAskPageSectionSplitter splitterForString:@"X<skim_page title=\"Outer\">a <skim_page title=\"Inner\">b</skim_page>Y"];
    SKAskAssertEqualObjects([nested visibleText], @"XY");
    SKAskAssertEqualInt([[nested sections] count], 1);
    SKAskAssertEqualObjects([[[nested sections] firstObject] content], @"a <skim_page title=\"Inner\">b");
    // a stray close tag is dropped
    SKAskCheckEverySplit(@"One.</skim_page> Two.", @"One. Two.", 0, nil);
    // at most four pages; empty ones are not pages
    NSMutableString *many = [NSMutableString stringWithString:@"Start."];
    NSUInteger i;
    for (i = 0; i < 6; i++)
        [many appendFormat:@"<skim_page title=\"P%lu\">content %lu</skim_page>", (unsigned long)i, (unsigned long)i];
    [many appendString:@"<skim_page title=\"Empty\">  \n </skim_page><skim_page title=\"Self\"/>End."];
    SKAskPageSectionSplitter *limited = [SKAskPageSectionSplitter splitterForString:many];
    SKAskAssertEqualInt([[limited sections] count], SKAskMaximumWorkPagesPerAnswer);
    SKAskAssertEqualInt([[limited allSections] count], 8);
    SKAskAssertEqualObjects([limited visibleText], @"Start.End.");
    // a '<' held back at the end is released as text
    SKAskPageSectionSplitter *tail = [[SKAskPageSectionSplitter alloc] init];
    [tail appendString:@"x <skim_pa"];
    SKAskAssertEqualObjects([tail visibleText], @"x");
    [tail finishTruncated:NO];
    SKAskAssertEqualObjects([tail visibleText], @"x <skim_pa");
    // appends after finishing are ignored
    [tail appendString:@"more"];
    SKAskAssertEqualObjects([tail visibleText], @"x <skim_pa");
}

SKASK_TEST(splitter_maps_raw_ranges_to_visible_text) {
    NSString *reply = @"Alpha beta. <skim_page title=\"T\">hidden words</skim_page> Gamma delta.";
    SKAskPageSectionSplitter *splitter = [SKAskPageSectionSplitter splitterForString:reply];
    NSString *visible = [splitter visibleText];
    SKAskAssertEqualObjects(visible, @"Alpha beta. Gamma delta.");
    NSRange before = [reply rangeOfString:@"Alpha beta."], after = [reply rangeOfString:@"Gamma delta."], inside = [reply rangeOfString:@"hidden words"];
    SKAskAssertEqualObjects([visible substringWithRange:[splitter visibleRangeForRawRange:before]], @"Alpha beta.");
    SKAskAssertEqualObjects([visible substringWithRange:[splitter visibleRangeForRawRange:after]], @"Gamma delta.");
    SKAskAssertEqualInt([splitter visibleRangeForRawRange:inside].length, 0);
    // straddling an edge: clipped to the visible part
    NSRange straddle = NSMakeRange([reply rangeOfString:@"beta."].location, [reply rangeOfString:@"words"].location - [reply rangeOfString:@"beta."].location);
    SKAskAssertEqualObjects([visible substringWithRange:[splitter visibleRangeForRawRange:straddle]], @"beta. ");
    NSRange whole = NSMakeRange(0, [reply length]);
    SKAskAssertEqualObjects([visible substringWithRange:[splitter visibleRangeForRawRange:whole]], visible);
    // past the end
    SKAskAssertEqualInt([splitter visibleOffsetForRawOffset:[reply length] + 50], [visible length]);
    SKAskAssertTrue([splitter hiddenLength] > 0);
}

SKASK_TEST(splitter_history_editing) {
    NSString *reply = @"Intro.\n\n<skim_page title=\"A\">a</skim_page>\n\nMiddle.\n\n<skim_page title=\"B\">b</skim_page>\n\nEnd.";
    SKAskAssertEqualObjects([SKAskPageSectionSplitter stringByRemovingSectionsFromString:reply keepingLast:0], @"Intro.\n\nMiddle.\n\nEnd.");
    SKAskAssertEqualObjects([SKAskPageSectionSplitter stringByRemovingSectionsFromString:reply keepingLast:1], @"Intro.\n\nMiddle.\n\n<skim_page title=\"B\">b</skim_page>\n\nEnd.");
    SKAskAssertEqualObjects([SKAskPageSectionSplitter stringByRemovingSectionsFromString:reply keepingLast:5], reply);
    SKAskAssertEqualObjects([SKAskPageSectionSplitter stringByRemovingSectionsFromString:@"No pages here." keepingLast:0], @"No pages here.");
    SKAskAssertEqualInt([SKAskPageSectionSplitter numberOfSectionsInString:reply], 2);
    SKAskAssertEqualInt([SKAskPageSectionSplitter numberOfSectionsInString:@"plain"], 0);
}

SKASK_TEST(splitter_cost_is_linear_per_delta) {
    // a long reply streamed in small deltas, mostly text with '<' in it and a few big sections
    NSMutableString *reply = [NSMutableString string];
    NSUInteger i;
    for (i = 0; i < 4000; i++)
        [reply appendString:@"Some answer text with a < b comparisons and <b>tags</b>. "];
    for (i = 0; i < 3; i++)
        [reply appendFormat:@"<skim_page title=\"P%lu\">%@</skim_page>", (unsigned long)i, [@"" stringByPaddingToLength:40000 withString:@"x < y and <svg> " startingAtIndex:0]];
    SKAskPageSectionSplitter *splitter = [[SKAskPageSectionSplitter alloc] init];
    NSDate *start = [NSDate date];
    NSUInteger location = 0;
    while (location < [reply length]) {
        NSUInteger length = MIN((NSUInteger)7, [reply length] - location);
        [splitter appendString:[reply substringWithRange:NSMakeRange(location, length)]];
        (void)[splitter visibleText];
        location += length;
    }
    [splitter finishTruncated:NO];
    NSTimeInterval elapsed = -[start timeIntervalSinceNow];
    fprintf(stderr, "      splitter: %lu characters in %.3f s\n", (unsigned long)[reply length], elapsed);
    SKAskAssertEqualInt([[splitter sections] count], 3);
    SKAskAssertTrue(elapsed < 10.0);
}

SKASK_TEST(splitter_visible_text_never_ends_in_whitespace) {
    NSString *reply = @"The period is T = 2\u03C0\u221A(L/g), on a page titled Pendulum period worked out.\n\n<skim_page title=\"Pendulum period\">\n$$T = 2\\pi\\sqrt{L/g}$$\n</skim_page>\n";
    NSUInteger step;
    for (step = 1; step <= [reply length]; step++) {
        SKAskPageSectionSplitter *splitter = [[SKAskPageSectionSplitter alloc] init];
        NSUInteger location = 0;
        while (location < [reply length]) {
            NSUInteger length = MIN(step, [reply length] - location);
            [splitter appendString:[reply substringWithRange:NSMakeRange(location, length)]];
            location += length;
            NSString *visible = [splitter visibleText];
            SKAskAssertTrue([visible length] == 0 || [[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:[visible characterAtIndex:[visible length] - 1]] == NO);
        }
        [splitter finishTruncated:NO];
        SKAskAssertEqualObjects([splitter visibleText], @"The period is T = 2\u03C0\u221A(L/g), on a page titled Pendulum period worked out.");
    }
    // ordinary text keeps its inner whitespace and loses only the trailing run
    SKAskAssertEqualObjects([[SKAskPageSectionSplitter splitterForString:@"One.\n\n- two\n- three\n\n"] visibleText], @"One.\n\n- two\n- three");
    SKAskAssertEqualObjects([[SKAskPageSectionSplitter splitterForString:@"  \n"] visibleText], @"");
}
