//
//  SKAskSSEParserTests.m
//  Skim - Find and Ask
//

#import "SKAskTest.h"
#import "SKAskSSEParser.h"

@interface SKAskSSERecorder : NSObject
@property (nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *events;
@property (nonatomic, strong) SKAskSSEParser *parser;
@end

@implementation SKAskSSERecorder
- (instancetype)init {
    self = [super init];
    if (self) {
        _events = [NSMutableArray array];
        NSMutableArray *events = _events;
        _parser = [[SKAskSSEParser alloc] initWithEventHandler:^(NSString *name, NSString *data) {
            [events addObject:@[name, data]];
        }];
    }
    return self;
}
- (void)feedString:(NSString *)string sliceLength:(NSUInteger)sliceLength {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger offset = 0;
    while (offset < [data length]) {
        NSUInteger length = MIN(sliceLength, [data length] - offset);
        [_parser appendData:[data subdataWithRange:NSMakeRange(offset, length)]];
        offset += length;
    }
}
@end

static NSString * const SKAskSSEBasicStream =
    @"event: message_start\n"
    @"data: {\"type\": \"message_start\", \"message\": {\"id\": \"msg_1\", \"content\": []}}\n"
    @"\n"
    @"event: content_block_start\n"
    @"data: {\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}\n"
    @"\n"
    @"event: ping\n"
    @"data: {\"type\": \"ping\"}\n"
    @"\n"
    @"event: content_block_delta\n"
    @"data: {\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \"Grüße 😀 – π≈3.14\"}}\n"
    @"\n"
    @"event: message_stop\n"
    @"data: {\"type\": \"message_stop\"}\n"
    @"\n";

SKASK_TEST(sse_parses_named_events) {
    SKAskSSERecorder *recorder = [[SKAskSSERecorder alloc] init];
    [recorder feedString:SKAskSSEBasicStream sliceLength:100000];
    SKAskAssertEqualInt([[recorder events] count], 5);
    SKAskAssertEqualObjects([[[recorder events] objectAtIndex:0] objectAtIndex:0], @"message_start");
    SKAskAssertEqualObjects([[[recorder events] objectAtIndex:2] objectAtIndex:0], @"ping");
    SKAskAssertEqualObjects([[[recorder events] objectAtIndex:2] objectAtIndex:1], @"{\"type\": \"ping\"}");
    SKAskAssertEqualObjects([[[recorder events] objectAtIndex:4] objectAtIndex:0], @"message_stop");
}

SKASK_TEST(sse_same_result_for_every_slice_size_including_split_utf8) {
    SKAskSSERecorder *whole = [[SKAskSSERecorder alloc] init];
    [whole feedString:SKAskSSEBasicStream sliceLength:100000];
    NSUInteger slice;
    for (slice = 1; slice <= 17; slice++) {
        SKAskSSERecorder *recorder = [[SKAskSSERecorder alloc] init];
        [recorder feedString:SKAskSSEBasicStream sliceLength:slice];
        SKAskAssertEqualObjects([recorder events], [whole events]);
    }
    NSString *delta = [[[whole events] objectAtIndex:3] objectAtIndex:1];
    SKAskAssertTrue([delta rangeOfString:@"Grüße 😀 – π≈3.14"].location != NSNotFound);
}

SKASK_TEST(sse_handles_crlf_and_cr_line_endings_split_across_slices) {
    NSString *lf = @"event: a\ndata: one\n\nevent: b\ndata: two\n\n";
    NSString *crlf = [lf stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
    NSString *cr = [lf stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
    NSArray *expected = @[@[@"a", @"one"], @[@"b", @"two"]];
    NSUInteger slice;
    for (slice = 1; slice <= 5; slice++) {
        SKAskSSERecorder *r1 = [[SKAskSSERecorder alloc] init];
        [r1 feedString:crlf sliceLength:slice];
        SKAskAssertEqualObjects([r1 events], expected);
        SKAskSSERecorder *r2 = [[SKAskSSERecorder alloc] init];
        [r2 feedString:cr sliceLength:slice];
        SKAskAssertEqualObjects([r2 events], expected);
    }
}

SKASK_TEST(sse_joins_multiple_data_lines_and_ignores_comments_and_other_fields) {
    SKAskSSERecorder *recorder = [[SKAskSSERecorder alloc] init];
    [recorder feedString:@": this is a comment\n"
                         @"id: 42\n"
                         @"retry: 1000\n"
                         @"event: content_block_delta\n"
                         @"data: {\"a\":\n"
                         @": comment inside an event\n"
                         @"data:1}\n"
                         @"unknownfield: x\n"
                         @"\n"
                         @"data\n"
                         @"\n"
                         @"\n"
                         @"event: no-data\n"
                         @"\n"
                         @"data: after\n"
                         @"\n"
             sliceLength:3];
    NSArray *expected = @[@[@"content_block_delta", @"{\"a\":\n1}"],
                          @[@"message", @""],
                          @[@"message", @"after"]];
    SKAskAssertEqualObjects([recorder events], expected);
}

SKASK_TEST(sse_strips_one_space_only_and_keeps_colons_in_value) {
    SKAskSSERecorder *recorder = [[SKAskSSERecorder alloc] init];
    [recorder feedString:@"data:  two spaces: and colon\n\n" sliceLength:1000];
    SKAskAssertEqualObjects([[[recorder events] objectAtIndex:0] objectAtIndex:1], @" two spaces: and colon");
}

SKASK_TEST(sse_skips_bom_and_discards_incomplete_event_at_end) {
    SKAskSSERecorder *recorder = [[SKAskSSERecorder alloc] init];
    NSMutableData *data = [NSMutableData dataWithBytes:"\xEF\xBB" length:2];
    [[recorder parser] appendData:data];
    [[recorder parser] appendData:[NSData dataWithBytes:"\xBF" length:1]];
    [recorder feedString:@"event: first\ndata: 1\n\nevent: second\ndata: 2\n" sliceLength:4];
    [[recorder parser] finish];
    SKAskAssertEqualObjects([recorder events], (@[@[@"first", @"1"]]));
    // nothing after finish
    [recorder feedString:@"data: late\n\n" sliceLength:100];
    SKAskAssertEqualInt([[recorder events] count], 1);
}

SKASK_TEST(sse_finish_from_inside_handler_stops_delivery) {
    __block NSUInteger count = 0;
    __block SKAskSSEParser *parser = nil;
    parser = [[SKAskSSEParser alloc] initWithEventHandler:^(NSString *name, NSString *data) {
        count++;
        if ([name isEqualToString:@"error"])
            [parser finish];
    }];
    [parser appendData:[@"event: a\ndata: 1\n\nevent: error\ndata: {}\n\nevent: b\ndata: 2\n\n" dataUsingEncoding:NSUTF8StringEncoding]];
    SKAskAssertEqualInt(count, 2);
    parser = nil;
}

SKASK_TEST(sse_parser_released_by_its_handler_does_not_crash) {
    __block SKAskSSEParser *parser = nil;
    __block NSUInteger count = 0;
    @autoreleasepool {
        parser = [[SKAskSSEParser alloc] initWithEventHandler:^(NSString *name, NSString *data) {
            count++;
            parser = nil; // drop the only strong reference mid-parse
        }];
        NSData *bytes = [@"data: 1\n\ndata: 2\n\n" dataUsingEncoding:NSUTF8StringEncoding];
        [parser appendData:bytes];
    }
    SKAskAssertTrue(count >= 1);
}
