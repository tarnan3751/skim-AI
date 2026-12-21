//
//  SKAskMarkdownTests.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskTest.h"
#import "SKAskMarkdown.h"

static NSArray *SKAskSpansOfType(SKAskMarkdownRendering *rendering, SKAskMarkdownSpanType type) {
    NSMutableArray *result = [NSMutableArray array];
    for (SKAskMarkdownSpan *span in [rendering spans]) {
        if ([span type] == type)
            [result addObject:span];
    }
    return result;
}

static NSString *SKAskSpanText(SKAskMarkdownRendering *rendering, SKAskMarkdownSpan *span) {
    return [[rendering string] substringWithRange:[span range]];
}

SKASK_TEST(markdown_plain_text_unchanged) {
    NSString *text = @"Plain text, with * a star and 2 * 3 = 6.\nSecond line.";
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:text partial:NO];
    SKAskAssertEqualObjects([r string], text);
    SKAskAssertEqualInt([[r spans] count], 0);
    NSUInteger i;
    for (i = 0; i <= [text length]; i++)
        SKAskAssertEqualInt([r renderedIndexForSourceIndex:i], i);
}

SKASK_TEST(markdown_empty_and_nil) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"" partial:NO];
    SKAskAssertEqualObjects([r string], @"");
    SKAskAssertEqualInt([r renderedIndexForSourceIndex:0], 0);
    SKAskAssertEqualInt([r renderedIndexForSourceIndex:10], 0);
    r = [SKAskMarkdownRendering renderingWithMarkdown:@"" partial:YES];
    SKAskAssertEqualObjects([r string], @"");
}

SKASK_TEST(markdown_bold) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"A **bold** word" partial:NO];
    SKAskAssertEqualObjects([r string], @"A bold word");
    NSArray *bold = SKAskSpansOfType(r, SKAskMarkdownSpanTypeBold);
    SKAskAssertEqualInt([bold count], 1);
    SKAskAssertEqualObjects(SKAskSpanText(r, [bold firstObject]), @"bold");
    // source index of "w" (11) maps to rendered index 7
    SKAskAssertEqualInt([r renderedIndexForSourceIndex:11], 7);
    // end maps to end
    SKAskAssertEqualInt([r renderedIndexForSourceIndex:15], 11);
}

SKASK_TEST(markdown_unclosed_bold_is_literal_when_complete) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"A **bold word" partial:NO];
    SKAskAssertEqualObjects([r string], @"A **bold word");
    SKAskAssertEqualInt([SKAskSpansOfType(r, SKAskMarkdownSpanTypeBold) count], 0);
}

SKASK_TEST(markdown_unclosed_bold_styles_rest_while_streaming) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"A **bold wo" partial:YES];
    SKAskAssertEqualObjects([r string], @"A bold wo");
    NSArray *bold = SKAskSpansOfType(r, SKAskMarkdownSpanTypeBold);
    SKAskAssertEqualInt([bold count], 1);
    SKAskAssertEqualObjects(SKAskSpanText(r, [bold firstObject]), @"bold wo");
}

SKASK_TEST(markdown_partial_markers_at_end_hidden) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"Some text *" partial:YES];
    SKAskAssertEqualObjects([r string], @"Some text ");
    r = [SKAskMarkdownRendering renderingWithMarkdown:@"Some text **" partial:YES];
    SKAskAssertEqualObjects([r string], @"Some text ");
    r = [SKAskMarkdownRendering renderingWithMarkdown:@"Some **bold*" partial:YES];
    SKAskAssertEqualObjects([r string], @"Some bold");
    r = [SKAskMarkdownRendering renderingWithMarkdown:@"Some text *" partial:NO];
    SKAskAssertEqualObjects([r string], @"Some text *");
}

SKASK_TEST(markdown_partial_only_affects_last_line) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"A **b\nnext" partial:YES];
    SKAskAssertEqualObjects([r string], @"A **b\nnext");
}

SKASK_TEST(markdown_bold_needs_non_space_inside) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"2 ** 3 ** 4" partial:NO];
    SKAskAssertEqualObjects([r string], @"2 ** 3 ** 4");
    r = [SKAskMarkdownRendering renderingWithMarkdown:@"****" partial:NO];
    SKAskAssertEqualObjects([r string], @"****");
}

SKASK_TEST(markdown_inline_code) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"Call `foo(**x**)` now" partial:NO];
    SKAskAssertEqualObjects([r string], @"Call foo(**x**) now");
    NSArray *code = SKAskSpansOfType(r, SKAskMarkdownSpanTypeCode);
    SKAskAssertEqualInt([code count], 1);
    SKAskAssertEqualObjects(SKAskSpanText(r, [code firstObject]), @"foo(**x**)");
    SKAskAssertEqualInt([SKAskSpansOfType(r, SKAskMarkdownSpanTypeBold) count], 0);
}

SKASK_TEST(markdown_code_unclosed) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"Call `foo" partial:NO];
    SKAskAssertEqualObjects([r string], @"Call `foo");
    r = [SKAskMarkdownRendering renderingWithMarkdown:@"Call `foo" partial:YES];
    SKAskAssertEqualObjects([r string], @"Call foo");
    SKAskAssertEqualInt([SKAskSpansOfType(r, SKAskMarkdownSpanTypeCode) count], 1);
    r = [SKAskMarkdownRendering renderingWithMarkdown:@"Empty `` ticks" partial:NO];
    SKAskAssertEqualObjects([r string], @"Empty `` ticks");
}

SKASK_TEST(markdown_bullets_and_numbers) {
    NSString *text = @"Intro:\n- first **one**\n* second\n  + nested\n1. alpha\n12) beta\n-not a bullet\n2.not a number";
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:text partial:NO];
    SKAskAssertEqualObjects([r string], @"Intro:\n\u2022\tfirst one\n\u2022\tsecond\n\u2022\tnested\n1.\talpha\n12.\tbeta\n-not a bullet\n2.not a number");
    NSArray *items = SKAskSpansOfType(r, SKAskMarkdownSpanTypeListItem);
    SKAskAssertEqualInt([items count], 5);
    SKAskAssertEqualObjects(SKAskSpanText(r, [items objectAtIndex:0]), @"\u2022\tfirst one");
    SKAskAssertEqualInt([[items objectAtIndex:0] level], 0);
    SKAskAssertEqualInt([[items objectAtIndex:2] level], 1);
    SKAskAssertEqualObjects(SKAskSpanText(r, [items objectAtIndex:4]), @"12.\tbeta");
    NSArray *bold = SKAskSpansOfType(r, SKAskMarkdownSpanTypeBold);
    SKAskAssertEqualInt([bold count], 1);
    SKAskAssertEqualObjects(SKAskSpanText(r, [bold firstObject]), @"one");
}

SKASK_TEST(markdown_bold_line_start_is_not_bullet) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"**Note** this" partial:NO];
    SKAskAssertEqualObjects([r string], @"Note this");
    SKAskAssertEqualInt([SKAskSpansOfType(r, SKAskMarkdownSpanTypeListItem) count], 0);
}

SKASK_TEST(markdown_headings) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"# Title\n### Sub **x**\n#NoSpace\n####### seven" partial:NO];
    SKAskAssertEqualObjects([r string], @"Title\nSub x\n#NoSpace\n####### seven");
    NSArray *headings = SKAskSpansOfType(r, SKAskMarkdownSpanTypeHeading);
    SKAskAssertEqualInt([headings count], 2);
    SKAskAssertEqualObjects(SKAskSpanText(r, [headings objectAtIndex:1]), @"Sub x");
    SKAskAssertEqualInt([[headings objectAtIndex:1] level], 3);
}

SKASK_TEST(markdown_fences) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"Before\n```c\nint **p;\n```\nAfter" partial:NO];
    SKAskAssertEqualObjects([r string], @"Before\n\nint **p;\n\nAfter");
    NSArray *code = SKAskSpansOfType(r, SKAskMarkdownSpanTypeCode);
    SKAskAssertEqualInt([code count], 1);
    SKAskAssertEqualObjects(SKAskSpanText(r, [code firstObject]), @"int **p;");
}

SKASK_TEST(markdown_crlf) {
    SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:@"a\r\n- b\r\n" partial:NO];
    SKAskAssertEqualObjects([r string], @"a\n\u2022\tb\n");
    SKAskAssertEqualInt([r renderedIndexForSourceIndex:8], [[r string] length]);
}

SKASK_TEST(markdown_mapping_is_monotonic_and_bounded_for_every_prefix) {
    NSString *text = @"# Head\nSome **bold** and `code` text.\n- item **x** `y`\n12. num\n```\nfence\n```\n* **trail";
    NSUInteger n;
    for (n = 0; n <= [text length]; n++) {
        NSString *prefix = [text substringToIndex:n];
        NSUInteger p;
        for (p = 0; p < 2; p++) {
            SKAskMarkdownRendering *r = [SKAskMarkdownRendering renderingWithMarkdown:prefix partial:p == 1];
            NSUInteger outLength = [[r string] length];
            NSUInteger previous = 0, i;
            for (i = 0; i <= n + 2; i++) {
                NSUInteger mapped = [r renderedIndexForSourceIndex:i];
                SKAskAssertTrue(mapped <= outLength);
                SKAskAssertTrue(mapped >= previous);
                previous = mapped;
            }
            SKAskAssertEqualInt([r renderedIndexForSourceIndex:n], outLength);
            for (SKAskMarkdownSpan *span in [r spans])
                SKAskAssertTrue(NSMaxRange([span range]) <= outLength);
        }
    }
}

#pragma mark Citation marks

static NSValue *R(NSUInteger loc, NSUInteger len) {
    return [NSValue valueWithRange:NSMakeRange(loc, len)];
}

SKASK_TEST(citation_marks_basic_and_trailing_space) {
    NSString *text = @"First claim. Second claim.\nThird.";
    NSArray *marks = [SKAskCitationMark marksForText:text
                                        answerRanges:@[R(0, 13), R(13, 14), R(27, 6)]
                                         pageIndexes:@[@0, @4, @9]
                                          pageRanges:@[R(10, 5), R(20, 5), R(0, 3)]];
    SKAskAssertEqualInt([marks count], 3);
    SKAskAssertEqualInt([[marks objectAtIndex:0] sourceIndex], 12); // before the space
    SKAskAssertEqualInt([[marks objectAtIndex:1] sourceIndex], 26); // before the newline
    SKAskAssertEqualInt([[marks objectAtIndex:2] sourceIndex], 33);
    SKAskAssertEqualInt([[marks objectAtIndex:2] citationIndex], 2);
    SKAskAssertEqualInt([[marks objectAtIndex:1] pageIndex], 4);
}

SKASK_TEST(citation_marks_merge_same_passage) {
    NSString *text = @"One. Two. Three.";
    NSArray *marks = [SKAskCitationMark marksForText:text
                                        answerRanges:@[R(0, 4), R(5, 4), R(10, 6)]
                                         pageIndexes:@[@2, @2, @3]
                                          pageRanges:@[R(7, 9), R(7, 9), R(1, 2)]];
    SKAskAssertEqualInt([marks count], 2);
    SKAskAssertEqualInt([[marks objectAtIndex:0] sourceIndex], 9);
    SKAskAssertEqualInt([[marks objectAtIndex:0] citationIndex], 0);
    SKAskAssertEqualInt([[marks objectAtIndex:1] sourceIndex], 16);
}

SKASK_TEST(citation_marks_merge_same_page_same_spot) {
    NSString *text = @"Claim.";
    NSArray *marks = [SKAskCitationMark marksForText:text
                                        answerRanges:@[R(0, 6), R(0, 6), R(0, 6)]
                                         pageIndexes:@[@2, @2, @5]
                                          pageRanges:@[R(7, 9), R(30, 4), R(1, 2)]];
    SKAskAssertEqualInt([marks count], 2);
    SKAskAssertEqualInt([[marks objectAtIndex:0] pageIndex], 2);
    SKAskAssertEqualInt([[marks objectAtIndex:1] pageIndex], 5);
    SKAskAssertEqualInt([[marks objectAtIndex:1] sourceIndex], 6);
}

SKASK_TEST(citation_marks_clamp_bad_ranges) {
    NSString *text = @"Short";
    NSArray *marks = [SKAskCitationMark marksForText:text
                                        answerRanges:@[R(2, 1000), R(NSNotFound, 0), R(50, 2)]
                                         pageIndexes:@[@0, @1, @2]
                                          pageRanges:@[R(0, 1), R(0, 1), R(0, 1)]];
    SKAskAssertEqualInt([marks count], 3);
    for (SKAskCitationMark *mark in marks)
        SKAskAssertEqualInt([mark sourceIndex], 5);
    marks = [SKAskCitationMark marksForText:@"" answerRanges:@[R(0, 0)] pageIndexes:@[] pageRanges:@[]];
    SKAskAssertEqualInt([marks count], 0);
}
