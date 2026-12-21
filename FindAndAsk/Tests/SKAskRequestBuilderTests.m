//
//  SKAskRequestBuilderTests.m
//  Skim - Find and Ask
//

#import "SKAskTest.h"
#import "SKAskRequestBuilder.h"
#import "SKAskChunk.h"
#import "SKAskAnswer.h"

static SKAskChunk *SKAskBuilderChunk(NSUInteger index, NSUInteger page, NSString *text, NSString *label) {
    return [[SKAskChunk alloc] initWithChunkIndex:index pageIndex:page pageRange:NSMakeRange(0, [text length]) text:text pageLabel:label];
}

static NSDictionary *SKAskRoundTrip(NSDictionary *body) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

SKASK_TEST(request_body_shape_for_default_model) {
    NSArray *chunks = @[SKAskBuilderChunk(0, 0, @"Alpha text.", nil),
                        SKAskBuilderChunk(1, 11, @"Beta text on page twelve.", @"12"),
                        SKAskBuilderChunk(2, 3, @"Gamma.", @"iv")];
    NSDictionary *body = SKAskRoundTrip([SKAskRequestBuilder requestBodyForQuestion:@"  What is beta? \n" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5"]);
    SKAskAssertNotNil(body);
    SKAskAssertEqualObjects([body objectForKey:@"model"], @"claude-sonnet-5-5");
    SKAskAssertEqualObjects([body objectForKey:@"stream"], @YES);
    SKAskAssertTrue([[body objectForKey:@"max_tokens"] integerValue] >= 4096);
    SKAskAssertTrue([[body objectForKey:@"system"] length] > 100);
    SKAskAssertEqualObjects([body objectForKey:@"thinking"], (@{@"type": @"adaptive", @"display": @"omitted"}));
    SKAskAssertEqualObjects([body objectForKey:@"output_config"], (@{@"effort": @"low"}));
    SKAskAssertNil([body objectForKey:@"temperature"]);

    NSArray *messages = [body objectForKey:@"messages"];
    SKAskAssertEqualInt([messages count], 1);
    NSDictionary *message = [messages objectAtIndex:0];
    SKAskAssertEqualObjects([message objectForKey:@"role"], @"user");
    NSArray *content = [message objectForKey:@"content"];
    SKAskAssertEqualInt([content count], 4);

    NSDictionary *doc = [content objectAtIndex:1];
    SKAskAssertEqualObjects([doc objectForKey:@"type"], @"document");
    SKAskAssertEqualObjects([doc objectForKey:@"title"], @"Page 12");
    SKAskAssertEqualObjects([doc objectForKey:@"citations"], (@{@"enabled": @YES}));
    SKAskAssertEqualObjects([doc objectForKey:@"source"], (@{@"type": @"text", @"media_type": @"text/plain", @"data": @"Beta text on page twelve."}));
    SKAskAssertEqualObjects([[content objectAtIndex:0] objectForKey:@"title"], @"Page 1");
    SKAskAssertEqualObjects([[content objectAtIndex:2] objectForKey:@"title"], @"Page iv");

    NSDictionary *question = [content lastObject];
    SKAskAssertEqualObjects(question, (@{@"type": @"text", @"text": @"What is beta?"}));
}

SKASK_TEST(request_effort_per_model_and_unknown_model_gets_defaults) {
    NSArray *chunks = @[SKAskBuilderChunk(0, 0, @"Alpha.", nil)];
    NSDictionary *haiku = [SKAskRequestBuilder requestBodyForQuestion:@"q" chunks:chunks previousAnswers:@[] model:@"claude-haiku-5-5"];
    NSDictionary *opus = [SKAskRequestBuilder requestBodyForQuestion:@"q" chunks:chunks previousAnswers:@[] model:@"claude-opus-5-5"];
    NSDictionary *other = [SKAskRequestBuilder requestBodyForQuestion:@"q" chunks:chunks previousAnswers:@[] model:@"claude-future-9"];
    SKAskAssertEqualObjects([[haiku objectForKey:@"output_config"] objectForKey:@"effort"], @"low");
    SKAskAssertEqualObjects([[opus objectForKey:@"output_config"] objectForKey:@"effort"], @"medium");
    SKAskAssertEqualObjects([[opus objectForKey:@"thinking"] objectForKey:@"type"], @"adaptive");
    SKAskAssertNil([other objectForKey:@"output_config"]);
    SKAskAssertNil([other objectForKey:@"thinking"]);
    SKAskAssertEqualObjects([other objectForKey:@"model"], @"claude-future-9");
}

SKASK_TEST(request_skips_blank_chunks_and_documents_match_document_chunks) {
    NSArray *chunks = @[SKAskBuilderChunk(0, 0, @"One.", nil),
                        SKAskBuilderChunk(1, 1, @"  \n\t ", nil),
                        SKAskBuilderChunk(2, 2, @"Three.", nil)];
    NSArray *documentChunks = [SKAskRequestBuilder documentChunksForChunks:chunks];
    SKAskAssertEqualInt([documentChunks count], 2);
    SKAskAssertTrue([documentChunks objectAtIndex:1] == [chunks objectAtIndex:2]);
    NSDictionary *body = [SKAskRequestBuilder requestBodyForQuestion:@"q" chunks:chunks previousAnswers:@[] model:@"claude-sonnet-5-5"];
    NSArray *content = [[[body objectForKey:@"messages"] lastObject] objectForKey:@"content"];
    SKAskAssertEqualInt([content count], 3);
    SKAskAssertEqualObjects([[[content objectAtIndex:1] objectForKey:@"source"] objectForKey:@"data"], @"Three.");
}

SKASK_TEST(request_without_passages_says_so) {
    NSDictionary *body = [SKAskRequestBuilder requestBodyForQuestion:@"Where is X?" chunks:@[] previousAnswers:@[] model:@"claude-sonnet-5-5"];
    NSArray *content = [[[body objectForKey:@"messages"] lastObject] objectForKey:@"content"];
    SKAskAssertEqualInt([content count], 1);
    NSString *text = [[content objectAtIndex:0] objectForKey:@"text"];
    SKAskAssertTrue([text hasSuffix:@"Where is X?"]);
    SKAskAssertTrue([text rangeOfString:@"No passages"].location != NSNotFound);
}

SKASK_TEST(request_history_is_plain_text_and_limited) {
    NSMutableArray *answers = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < 9; i++) {
        SKAskCitation *citation = [[SKAskCitation alloc] initWithAnswerRange:NSMakeRange(0, 1) pageIndex:0 pageRange:NSMakeRange(0, 1) pageLabel:@"1" citedText:@"x"];
        [answers addObject:[[SKAskAnswer alloc] initWithQuestion:[NSString stringWithFormat:@"Q%lu", (unsigned long)i] text:[NSString stringWithFormat:@"A%lu", (unsigned long)i] citations:@[citation] complete:YES]];
    }
    // an empty answer is skipped
    [answers addObject:[[SKAskAnswer alloc] initWithQuestion:@"Qempty" text:@"  " citations:@[] complete:YES]];
    NSDictionary *body = SKAskRoundTrip([SKAskRequestBuilder requestBodyForQuestion:@"Now?" chunks:@[SKAskBuilderChunk(0, 0, @"Text.", nil)] previousAnswers:answers model:@"claude-sonnet-5-5"]);
    NSArray *messages = [body objectForKey:@"messages"];
    NSUInteger turns = [SKAskRequestBuilder maximumHistoryTurns];
    SKAskAssertEqualInt([messages count], 2 * turns + 1);
    // oldest kept first, roles alternate, content is a plain string
    SKAskAssertEqualObjects([messages objectAtIndex:0], (@{@"role": @"user", @"content": [NSString stringWithFormat:@"Q%lu", (unsigned long)(9 - turns)]}));
    SKAskAssertEqualObjects([messages objectAtIndex:1], (@{@"role": @"assistant", @"content": [NSString stringWithFormat:@"A%lu", (unsigned long)(9 - turns)]}));
    SKAskAssertEqualObjects([messages objectAtIndex:2 * turns - 1], (@{@"role": @"assistant", @"content": @"A8"}));
    SKAskAssertEqualObjects([[messages lastObject] objectForKey:@"role"], @"user");
    for (i = 0; i + 1 < [messages count]; i++)
        SKAskAssertTrue([[[messages objectAtIndex:i] objectForKey:@"content"] isKindOfClass:[NSString class]]);
}

SKASK_TEST(request_data_is_valid_json) {
    NSError *error = nil;
    NSData *data = [SKAskRequestBuilder requestDataForQuestion:@"Was ist π? 😀" chunks:@[SKAskBuilderChunk(0, 0, @"π ≈ 3.14159 😀 \"quoted\" \\ back/slash", nil)] previousAnswers:@[] model:@"claude-sonnet-5-5" error:&error];
    SKAskAssertNotNil(data);
    SKAskAssertNil(error);
    NSDictionary *body = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    NSArray *content = [[[body objectForKey:@"messages"] lastObject] objectForKey:@"content"];
    SKAskAssertEqualObjects([[[content objectAtIndex:0] objectForKey:@"source"] objectForKey:@"data"], @"π ≈ 3.14159 😀 \"quoted\" \\ back/slash");
    SKAskAssertEqualObjects([[content objectAtIndex:1] objectForKey:@"text"], @"Was ist π? 😀");
}

SKASK_TEST(request_retrieval_query_for_follow_ups) {
    NSString *previous = @"What does the author say about photosynthesis in chapter two?";
    SKAskAssertEqualObjects([SKAskRequestBuilder retrievalQueryForQuestion:@"Why?" previousQuestion:previous], ([NSString stringWithFormat:@"%@\nWhy?", previous]));
    SKAskAssertEqualObjects([SKAskRequestBuilder retrievalQueryForQuestion:@"and the light reactions then" previousQuestion:previous], ([NSString stringWithFormat:@"%@\nand the light reactions then", previous]));
    SKAskAssertEqualObjects([SKAskRequestBuilder retrievalQueryForQuestion:@"What about the Calvin cycle in more detail?" previousQuestion:previous], ([NSString stringWithFormat:@"%@\nWhat about the Calvin cycle in more detail?", previous]));
    SKAskAssertEqualObjects([SKAskRequestBuilder retrievalQueryForQuestion:@"How does it relate to respiration?" previousQuestion:previous], ([NSString stringWithFormat:@"%@\nHow does it relate to respiration?", previous]));
    // a full new question stands alone
    NSString *fresh = @"Which enzymes are discussed in the section on glycolysis?";
    SKAskAssertEqualObjects([SKAskRequestBuilder retrievalQueryForQuestion:fresh previousQuestion:previous], fresh);
    // first question
    SKAskAssertEqualObjects([SKAskRequestBuilder retrievalQueryForQuestion:@" Why? " previousQuestion:nil], @"Why?");
}

SKASK_TEST(request_merges_overlapping_chunks_of_one_page) {
    NSString *page = @"Alpha one. Beta two. Gamma three. Delta four.";
    // [0, 20) "Alpha one. Beta two." and [11, 33) "Beta two. Gamma three." overlap
    SKAskChunk *a = [[SKAskChunk alloc] initWithChunkIndex:4 pageIndex:2 pageRange:NSMakeRange(0, 20) text:[page substringWithRange:NSMakeRange(0, 20)] pageLabel:@"iii"];
    SKAskChunk *b = [[SKAskChunk alloc] initWithChunkIndex:5 pageIndex:2 pageRange:NSMakeRange(11, 22) text:[page substringWithRange:NSMakeRange(11, 22)] pageLabel:@"iii"];
    // a gap after b: not merged
    SKAskChunk *c = [[SKAskChunk alloc] initWithChunkIndex:6 pageIndex:2 pageRange:NSMakeRange(34, 11) text:[page substringWithRange:NSMakeRange(34, 11)] pageLabel:@"iii"];
    // same range on another page: not merged
    SKAskChunk *d = [[SKAskChunk alloc] initWithChunkIndex:7 pageIndex:3 pageRange:NSMakeRange(0, 20) text:[page substringWithRange:NSMakeRange(0, 20)] pageLabel:@"iv"];
    NSArray *documentChunks = [SKAskRequestBuilder documentChunksForChunks:[NSArray arrayWithObjects:a, b, c, d, nil]];
    SKAskAssertEqualInt([documentChunks count], 3);
    SKAskChunk *merged = [documentChunks objectAtIndex:0];
    SKAskAssertEqualInt([merged chunkIndex], 4);
    SKAskAssertEqualInt([merged pageRange].location, 0);
    SKAskAssertEqualInt([merged pageRange].length, 33);
    SKAskAssertEqualObjects([merged text], [page substringWithRange:[merged pageRange]]);
    SKAskAssertEqualObjects([merged pageLabel], @"iii");
    SKAskAssertTrue([documentChunks objectAtIndex:1] == c);
    SKAskAssertTrue([documentChunks objectAtIndex:2] == d);
    // merging is idempotent, so the request sends exactly these documents
    SKAskAssertEqualInt([[SKAskRequestBuilder documentChunksForChunks:documentChunks] count], 3);
    // a contained chunk disappears into its container
    SKAskChunk *inner = [[SKAskChunk alloc] initWithChunkIndex:9 pageIndex:2 pageRange:NSMakeRange(11, 9) text:[page substringWithRange:NSMakeRange(11, 9)] pageLabel:@"iii"];
    NSArray *containing = [SKAskRequestBuilder documentChunksForChunks:[NSArray arrayWithObjects:a, inner, nil]];
    SKAskAssertEqualInt([containing count], 1);
}
