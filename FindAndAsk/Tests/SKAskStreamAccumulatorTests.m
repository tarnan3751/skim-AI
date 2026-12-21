//
//  SKAskStreamAccumulatorTests.m
//  Skim - Find and Ask
//
//  Event sequences modelled on the examples in the Streaming and Citations
//  docs (platform.claude.com, 2026-12-08), fed through the real SSE parser.
//

#import "SKAskTest.h"
#import "SKAskStreamAccumulator.h"
#import "SKAskSSEParser.h"
#import "SKAskChunk.h"
#import "SKAskAnswer.h"
#import "SKAskErrors.h"

static NSString * const SKAskPage0 = @"Cover page.\nThe grass is green. The sky is blue.\nMore text.";
static NSString * const SKAskPage4 = @"Water is essential for life. 😀 Emoji line.";

static NSArray<SKAskChunk *> *SKAskStreamChunks(void) {
    NSString *c0 = @"The grass is green. The sky is blue.";
    NSString *c1 = SKAskPage4;
    return @[[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:0 pageRange:[SKAskPage0 rangeOfString:c0] text:c0 pageLabel:nil],
             [[SKAskChunk alloc] initWithChunkIndex:7 pageIndex:4 pageRange:NSMakeRange(0, [c1 length]) text:c1 pageLabel:@"5"]];
}

// Runs an SSE stream through parser + accumulator in slices of `slice` bytes,
// collecting every snapshot reported as changed.
static SKAskStreamAccumulator *SKAskRunStream(NSString *stream, NSUInteger slice, NSMutableArray *snapshots) {
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:SKAskStreamChunks()];
    SKAskSSEParser *parser = [[SKAskSSEParser alloc] initWithEventHandler:^(NSString *name, NSString *data) {
        if ([accumulator handleEventNamed:name data:data] && snapshots)
            [snapshots addObject:[accumulator answerForQuestion:@"Q" complete:NO]];
    }];
    NSData *data = [stream dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger offset = 0;
    while (offset < [data length]) {
        NSUInteger length = MIN(slice, [data length] - offset);
        [parser appendData:[data subdataWithRange:NSMakeRange(offset, length)]];
        offset += length;
    }
    [parser finish];
    return accumulator;
}

static NSString *SKAskEvent(NSString *name, NSString *json) {
    return [NSString stringWithFormat:@"event: %@\ndata: %@\n\n", name, json];
}

static NSString *SKAskCitedStream(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:SKAskEvent(@"message_start", @"{\"type\": \"message_start\", \"message\": {\"id\": \"msg_01\", \"type\": \"message\", \"role\": \"assistant\", \"content\": [], \"model\": \"claude-sonnet-5-5\", \"stop_reason\": null, \"stop_sequence\": null, \"usage\": {\"input_tokens\": 25, \"output_tokens\": 1}}}")];
    // adaptive thinking with display omitted: empty thinking delta, then signature
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"thinking\", \"thinking\": \"\", \"signature\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"thinking_delta\", \"thinking\": \"secret reasoning\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"signature_delta\", \"signature\": \"EqQBCgIYAhIM\"}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 0}")];
    [s appendString:@"event: ping\ndata: {\"type\": \"ping\"}\n\n"];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 1, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 1, \"delta\": {\"type\": \"text_delta\", \"text\": \"According to the document, \"}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 1}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 2, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 2, \"delta\": {\"type\": \"text_delta\", \"text\": \"the grass \"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 2, \"delta\": {\"type\": \"text_delta\", \"text\": \"is green\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 2, \"delta\": {\"type\": \"citations_delta\", \"citation\": {\"type\": \"char_location\", \"cited_text\": \"The grass is green. \", \"document_index\": 0, \"document_title\": \"Page 1\", \"start_char_index\": 0, \"end_char_index\": 20}}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 2}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 3, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 3, \"delta\": {\"type\": \"text_delta\", \"text\": \" and \"}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 3}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 4, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 4, \"delta\": {\"type\": \"text_delta\", \"text\": \"water 😀 is essential\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 4, \"delta\": {\"type\": \"citations_delta\", \"citation\": {\"type\": \"char_location\", \"cited_text\": \"Water is essential for life.\", \"document_index\": 1, \"document_title\": \"Page 5\", \"start_char_index\": 0, \"end_char_index\": 28}}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 4, \"delta\": {\"type\": \"citations_delta\", \"citation\": {\"type\": \"char_location\", \"cited_text\": \"The sky is blue.\", \"document_index\": 0, \"document_title\": \"Page 1\", \"start_char_index\": 20, \"end_char_index\": 36}}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 4, \"delta\": {\"type\": \"citations_delta\", \"citation\": {\"type\": \"char_location\", \"cited_text\": \"x\", \"document_index\": 9}}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 4, \"delta\": {\"type\": \"brand_new_delta\", \"foo\": 1}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 4}")];
    [s appendString:SKAskEvent(@"brand_new_event", @"{\"type\": \"brand_new_event\", \"x\": [1, 2]}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 5, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 5, \"delta\": {\"type\": \"text_delta\", \"text\": \".\"}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 5}")];
    [s appendString:SKAskEvent(@"message_delta", @"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"end_turn\", \"stop_sequence\": null}, \"usage\": {\"output_tokens\": 15}}")];
    [s appendString:SKAskEvent(@"message_stop", @"{\"type\": \"message_stop\"}")];
    return s;
}

SKASK_TEST(stream_text_with_citations_and_thinking_first) {
    NSMutableArray *snapshots = [NSMutableArray array];
    SKAskStreamAccumulator *accumulator = SKAskRunStream(SKAskCitedStream(), 100000, snapshots);
    NSString *expectedText = @"According to the document, the grass is green and water 😀 is essential.";
    SKAskAssertEqualObjects([accumulator text], expectedText);
    SKAskAssertTrue([accumulator isFinished]);
    SKAskAssertEqualObjects([accumulator stopReason], @"end_turn");
    SKAskAssertNil([accumulator completionError]);
    SKAskAssertFalse([accumulator isTruncated]);

    SKAskAnswer *answer = [accumulator finalAnswerForQuestion:@"What colour?"];
    SKAskAssertEqualObjects([answer text], expectedText);
    SKAskAssertEqualObjects([answer question], @"What colour?");
    SKAskAssertTrue([answer isComplete]);
    NSArray *citations = [answer citations];
    SKAskAssertEqualInt([citations count], 3); // the one to document 9 is dropped

    SKAskCitation *grass = [citations objectAtIndex:0];
    SKAskAssertEqualObjects([expectedText substringWithRange:[grass answerRange]], @"the grass is green");
    SKAskAssertEqualInt([grass pageIndex], 0);
    SKAskAssertEqualObjects([SKAskPage0 substringWithRange:[grass pageRange]], @"The grass is green. ");

    SKAskCitation *water = [citations objectAtIndex:1];
    SKAskAssertEqualObjects([expectedText substringWithRange:[water answerRange]], @"water 😀 is essential");
    SKAskAssertEqualInt([water pageIndex], 4);
    SKAskAssertEqualObjects([water pageLabel], @"5");
    SKAskAssertEqualObjects([SKAskPage4 substringWithRange:[water pageRange]], @"Water is essential for life.");

    SKAskCitation *sky = [citations objectAtIndex:2];
    SKAskAssertTrue(NSEqualRanges([sky answerRange], [water answerRange]));
    SKAskAssertEqualObjects([SKAskPage0 substringWithRange:[sky pageRange]], @"The sky is blue.");

    // thinking never leaks into the text
    SKAskAssertTrue([[answer text] rangeOfString:@"secret"].location == NSNotFound);

    // snapshots: text only grows, citation count never shrinks
    NSUInteger i, lastCount = 0;
    NSString *lastText = @"";
    for (i = 0; i < [snapshots count]; i++) {
        SKAskAnswer *snapshot = [snapshots objectAtIndex:i];
        // (-hasPrefix:@"" is NO on both platforms)
        SKAskAssertTrue([lastText length] == 0 || [[snapshot text] hasPrefix:lastText]);
        SKAskAssertTrue([[snapshot citations] count] >= lastCount);
        SKAskAssertFalse([snapshot isComplete]);
        for (SKAskCitation *citation in [snapshot citations])
            SKAskAssertTrue(NSMaxRange([citation answerRange]) <= [[snapshot text] length]);
        lastText = [snapshot text];
        lastCount = [[snapshot citations] count];
    }
    SKAskAssertEqualInt([snapshots count], 9);
}

SKASK_TEST(stream_split_into_tiny_slices_gives_same_answer) {
    SKAskStreamAccumulator *whole = SKAskRunStream(SKAskCitedStream(), 100000, nil);
    NSUInteger slices[] = {1, 2, 3, 7, 64};
    NSUInteger i;
    for (i = 0; i < sizeof(slices) / sizeof(slices[0]); i++) {
        SKAskStreamAccumulator *split = SKAskRunStream(SKAskCitedStream(), slices[i], nil);
        SKAskAnswer *a = [whole finalAnswerForQuestion:@"Q"];
        SKAskAnswer *b = [split finalAnswerForQuestion:@"Q"];
        SKAskAssertEqualObjects([b text], [a text]);
        SKAskAssertEqualObjects([b citations], [a citations]);
    }
}

SKASK_TEST(stream_error_mid_stream_is_reported_and_stops_processing) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:SKAskEvent(@"message_start", @"{\"type\": \"message_start\", \"message\": {\"content\": []}}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \"Partial\"}}")];
    [s appendString:SKAskEvent(@"error", @"{\"type\": \"error\", \"error\": {\"type\": \"overloaded_error\", \"message\": \"Overloaded\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \" more\"}}")];
    SKAskStreamAccumulator *accumulator = SKAskRunStream(s, 5, nil);
    NSError *error = [accumulator streamError];
    SKAskAssertNotNil(error);
    SKAskAssertEqualObjects([error domain], SKAskErrorDomain);
    SKAskAssertEqualInt([error code], SKAskErrorOverloaded);
    SKAskAssertTrue([[error localizedDescription] length] > 0);
    SKAskAssertEqualObjects([accumulator text], @"Partial");
    SKAskAssertTrue([accumulator completionError] == error);
}

SKASK_TEST(stream_refusal_mid_stream_is_an_error) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:SKAskEvent(@"message_start", @"{\"type\": \"message_start\", \"message\": {\"content\": []}}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \"Here is how\"}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 0}")];
    [s appendString:SKAskEvent(@"message_delta", @"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"refusal\", \"stop_sequence\": null, \"stop_details\": {\"type\": \"refusal\", \"category\": \"cyber\", \"explanation\": \"This request was declined.\"}}, \"usage\": {\"output_tokens\": 3}}")];
    [s appendString:SKAskEvent(@"message_stop", @"{\"type\": \"message_stop\"}")];
    SKAskStreamAccumulator *accumulator = SKAskRunStream(s, 100000, nil);
    NSError *error = [accumulator completionError];
    SKAskAssertNotNil(error);
    SKAskAssertEqualInt([error code], SKAskErrorAPI);
    SKAskAssertEqualObjects([[error userInfo] objectForKey:SKAskAPIErrorTypeErrorKey], @"refusal");
    SKAskAssertTrue([[error localizedRecoverySuggestion] rangeOfString:@"This request was declined."].location != NSNotFound);
}

SKASK_TEST(stream_max_tokens_finishes_with_note) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:SKAskEvent(@"message_start", @"{\"type\": \"message_start\", \"message\": {\"content\": []}}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \"A long answer \"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"citations_delta\", \"citation\": {\"type\": \"char_location\", \"cited_text\": \"The sky is blue.\", \"document_index\": 0}}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 0}")];
    [s appendString:SKAskEvent(@"message_delta", @"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"max_tokens\", \"stop_sequence\": null}, \"usage\": {\"output_tokens\": 8192}}")];
    [s appendString:SKAskEvent(@"message_stop", @"{\"type\": \"message_stop\"}")];
    SKAskStreamAccumulator *accumulator = SKAskRunStream(s, 100000, nil);
    SKAskAssertNil([accumulator completionError]);
    SKAskAssertTrue([accumulator isTruncated]);
    SKAskAnswer *answer = [accumulator finalAnswerForQuestion:@"Q"];
    // appended, not trimmed: the streamed text stays a prefix
    SKAskAssertTrue([[answer text] hasPrefix:@"A long answer \n\nThe answer was cut short because it reached the length limit."]);
    SKAskAssertTrue([[answer text] hasPrefix:[accumulator text]]);
    SKAskAssertEqualInt([[answer citations] count], 1);
    SKAskAssertEqualObjects([[answer text] substringWithRange:[[[answer citations] objectAtIndex:0] answerRange]], @"A long answer");
}

SKASK_TEST(stream_incomplete_and_empty_responses_are_errors) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:SKAskEvent(@"message_start", @"{\"type\": \"message_start\", \"message\": {\"content\": []}}")];
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}")];
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \"Cut\"}}")];
    SKAskStreamAccumulator *cut = SKAskRunStream(s, 100000, nil);
    SKAskAssertEqualInt([[cut completionError] code], SKAskErrorNetwork);

    NSMutableString *e = [NSMutableString string];
    [e appendString:SKAskEvent(@"message_start", @"{\"type\": \"message_start\", \"message\": {\"content\": []}}")];
    [e appendString:SKAskEvent(@"message_delta", @"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"end_turn\"}}")];
    [e appendString:SKAskEvent(@"message_stop", @"{\"type\": \"message_stop\"}")];
    SKAskStreamAccumulator *empty = SKAskRunStream(e, 100000, nil);
    SKAskAssertEqualInt([[empty completionError] code], SKAskErrorAPI);
}

SKASK_TEST(stream_tolerates_garbage_and_missing_block_start) {
    NSMutableString *s = [NSMutableString string];
    [s appendString:@"event: ping\ndata: not json\n\n"];
    [s appendString:@"event: content_block_delta\ndata: {\"type\": \"content_block_delta\", \"index\": \"zero\"}\n\n"];
    [s appendString:@"event: content_block_delta\ndata: [1, 2, 3]\n\n"];
    // text delta without a content_block_start: still text
    [s appendString:SKAskEvent(@"content_block_delta", @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \"Hi\"}}")];
    // a fallback-style whole block with no deltas
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 1, \"content_block\": {\"type\": \"fallback\", \"to\": {\"model\": \"x\"}}}")];
    [s appendString:SKAskEvent(@"content_block_stop", @"{\"type\": \"content_block_stop\", \"index\": 1}")];
    // a text block that starts with text and a citation already in it
    [s appendString:SKAskEvent(@"content_block_start", @"{\"type\": \"content_block_start\", \"index\": 2, \"content_block\": {\"type\": \"text\", \"text\": \" there\", \"citations\": [{\"type\": \"char_location\", \"cited_text\": \"The sky is blue.\", \"document_index\": 0}]}}")];
    [s appendString:SKAskEvent(@"message_stop", @"{\"type\": \"message_stop\"}")];
    SKAskStreamAccumulator *accumulator = SKAskRunStream(s, 3, nil);
    SKAskAssertEqualObjects([accumulator text], @"Hi there");
    SKAskAnswer *answer = [accumulator finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualInt([[answer citations] count], 1);
    SKAskAssertEqualObjects([[answer text] substringWithRange:[[[answer citations] objectAtIndex:0] answerRange]], @"there");
    SKAskAssertNil([accumulator completionError]);
}

SKASK_TEST(stream_snapshots_are_prefixes_even_for_out_of_order_blocks) {
    NSArray *chunks = @[[[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:0 pageRange:NSMakeRange(0, 16) text:@"The sky is blue." pageLabel:@"1"]];
    SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:chunks];
    NSArray *events = @[
        @"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"\"}}",
        @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"citations_delta\", \"citation\": {\"type\": \"char_location\", \"cited_text\": \"The sky is blue.\", \"document_index\": 0}}}",
        @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \"Blue **sky**\"}}",
        @"{\"type\": \"content_block_start\", \"index\": 1, \"content_block\": {\"type\": \"text\", \"text\": \" and\"}}",
        // out of order: more text for block 0 after block 1 started
        @"{\"type\": \"content_block_delta\", \"index\": 0, \"delta\": {\"type\": \"text_delta\", \"text\": \" late\"}}",
        @"{\"type\": \"content_block_start\", \"index\": 2, \"content_block\": {\"type\": \"text\", \"text\": \"   \"}}",
        @"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"end_turn\"}}",
        @"{\"type\": \"message_stop\"}"];
    NSString *previous = @"";
    for (NSString *event in events) {
        [accumulator handleEventNamed:@"message" data:event];
        NSString *text = [[accumulator answerForQuestion:@"Q" complete:NO] text];
        // (-hasPrefix:@"" is NO in Foundation)
        SKAskAssertTrue([previous length] == 0 || [text hasPrefix:previous]);
        previous = text;
    }
    SKAskAssertEqualObjects(previous, @"Blue **sky** and late   ");
    SKAskAnswer *final = [accumulator finalAnswerForQuestion:@"Q"];
    SKAskAssertEqualObjects([final text], previous);
    // the citation covers the block and its continuation
    SKAskAssertEqualInt([[final citations] count], 2);
    SKAskAssertEqualObjects([[final text] substringWithRange:[[[final citations] objectAtIndex:0] answerRange]], @"Blue **sky**");
    SKAskAssertEqualObjects([[final text] substringWithRange:[[[final citations] objectAtIndex:1] answerRange]], @"late");
}

SKASK_TEST(stream_every_stop_reason) {
    NSArray *ok = @[@"end_turn", @"stop_sequence", @"tool_use", @"pause_turn", @"some_future_reason"];
    for (NSString *reason in ok) {
        SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
        [accumulator handleEventNamed:@"content_block_start" data:@"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"Hi\"}}"];
        [accumulator handleEventNamed:@"message_delta" data:[NSString stringWithFormat:@"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"%@\"}}", reason]];
        [accumulator handleEventNamed:@"message_stop" data:@"{\"type\": \"message_stop\"}"];
        SKAskAssertNil([accumulator completionError]);
        SKAskAssertFalse([accumulator isTruncated]);
        SKAskAssertEqualObjects([[accumulator finalAnswerForQuestion:@"Q"] text], @"Hi");
    }
    for (NSString *reason in @[@"max_tokens", @"model_context_window_exceeded"]) {
        SKAskStreamAccumulator *accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:@[]];
        [accumulator handleEventNamed:@"content_block_start" data:@"{\"type\": \"content_block_start\", \"index\": 0, \"content_block\": {\"type\": \"text\", \"text\": \"Hi\\n\"}}"];
        [accumulator handleEventNamed:@"message_delta" data:[NSString stringWithFormat:@"{\"type\": \"message_delta\", \"delta\": {\"stop_reason\": \"%@\"}}", reason]];
        [accumulator handleEventNamed:@"message_stop" data:@"{\"type\": \"message_stop\"}"];
        SKAskAssertTrue([accumulator isTruncated]);
        SKAskAssertTrue([[[accumulator finalAnswerForQuestion:@"Q"] text] isEqualToString:@"Hi\n\nThe answer was cut short because it reached the length limit."]);
    }
}
