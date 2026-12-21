//
//  SKAskAnswerTests.m
//  Skim - Find and Ask
//

#import "SKAskTest.h"
#import "SKAskAnswer.h"

static SKAskCitation *SKAskTestCitation(NSUInteger location, NSUInteger length, NSString *cited) {
    return [[SKAskCitation alloc] initWithAnswerRange:NSMakeRange(location, length) pageIndex:2 pageRange:NSMakeRange(10, 5) pageLabel:@"3" citedText:cited];
}

SKASK_TEST(answer_sorts_citations_by_answer_range_stably) {
    SKAskCitation *c1 = SKAskTestCitation(20, 4, @"b");
    SKAskCitation *c2 = SKAskTestCitation(0, 4, @"a");
    SKAskCitation *c3 = SKAskTestCitation(20, 4, @"c");
    SKAskAnswer *answer = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:@"some text that is long enough" citations:@[c1, c2, c3] complete:NO];
    SKAskAssertEqualInt([[answer citations] count], 3);
    SKAskAssertEqualObjects([[[answer citations] objectAtIndex:0] citedText], @"a");
    SKAskAssertEqualObjects([[[answer citations] objectAtIndex:1] citedText], @"b");
    SKAskAssertEqualObjects([[[answer citations] objectAtIndex:2] citedText], @"c");
    SKAskAssertFalse([answer isComplete]);
}

SKASK_TEST(answer_copies_its_inputs) {
    NSMutableString *text = [NSMutableString stringWithString:@"abc"];
    NSMutableArray *citations = [NSMutableArray arrayWithObject:SKAskTestCitation(0, 1, @"x")];
    SKAskAnswer *answer = [[SKAskAnswer alloc] initWithQuestion:@"Q" text:text citations:citations complete:YES];
    [text appendString:@"def"];
    [citations removeAllObjects];
    SKAskAssertEqualObjects([answer text], @"abc");
    SKAskAssertEqualInt([[answer citations] count], 1);
    SKAskAssertTrue([answer isComplete]);
}

SKASK_TEST(citation_page_label_falls_back_to_page_number) {
    SKAskCitation *citation = [[SKAskCitation alloc] initWithAnswerRange:NSMakeRange(0, 1) pageIndex:11 pageRange:NSMakeRange(0, 1) pageLabel:@"" citedText:@"x"];
    SKAskAssertEqualObjects([citation pageLabel], @"12");
    SKAskAssertEqualObjects(citation, [[SKAskCitation alloc] initWithAnswerRange:NSMakeRange(0, 1) pageIndex:11 pageRange:NSMakeRange(0, 1) pageLabel:@"12" citedText:@"x"]);
}
