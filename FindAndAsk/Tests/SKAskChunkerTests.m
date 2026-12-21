//
//  SKAskChunkerTests.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskTest.h"
#import "SKAskChunk.h"
#import "SKAskTextChunker.h"

static NSString *SKAskChunkerProse(NSUInteger sentenceCount, NSUInteger seed, NSString *paragraphSeparator, NSUInteger sentencesPerParagraph) {
    static NSArray *words = nil;
    NSMutableString *text = [NSMutableString string];
    NSUInteger state = seed * 2654435761u + 1, s, w;
    if (words == nil)
        words = [@"the process thread kernel memory page table lock mutex semaphore scheduler queue signal handler file system disk block cache buffer pointer stack heap address virtual physical interrupt device driver user mode call return value error state machine model data structure tree graph node edge" componentsSeparatedByString:@" "];
    for (s = 0; s < sentenceCount; s++) {
        NSUInteger length;
        state = state * 1103515245u + 12345u;
        length = 6 + (state >> 8) % 20;
        for (w = 0; w < length; w++) {
            NSString *word;
            state = state * 1103515245u + 12345u;
            word = [words objectAtIndex:(state >> 8) % [words count]];
            if (w == 0)
                word = [word capitalizedString];
            [text appendString:word];
            if (w + 1 < length)
                [text appendString:((state >> 4) % 13 == 0) ? @"\n" : @" "];
        }
        [text appendString:@"."];
        if (s + 1 < sentenceCount)
            [text appendString:(sentencesPerParagraph > 0 && (s + 1) % sentencesPerParagraph == 0) ? paragraphSeparator : @" "];
    }
    return text;
}

static BOOL SKAskIsWhitespaceForTest(unichar c) {
    return [[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:c];
}

// Checks every invariant the chunker promises for one page.
static void SKAskCheckChunkRanges(NSString *page, NSArray<NSValue *> *ranges, const char *file, int line) {
    NSUInteger n = [page length], i, previousStart = 0, previousEnd = 0;
    NSMutableIndexSet *coverage = [NSMutableIndexSet indexSet];
    for (i = 0; i < [ranges count]; i++) {
        NSRange r = [[ranges objectAtIndex:i] rangeValue];
        if (r.length == 0 || NSMaxRange(r) > n) {
            SKAskTestFailure(file, line, [NSString stringWithFormat:@"bad range %@ in page of length %lu", NSStringFromRange(r), (unsigned long)n]);
            return;
        }
        if (SKAskIsWhitespaceForTest([page characterAtIndex:r.location]) || SKAskIsWhitespaceForTest([page characterAtIndex:NSMaxRange(r) - 1]))
            SKAskTestFailure(file, line, [NSString stringWithFormat:@"range %@ starts or ends with whitespace", NSStringFromRange(r)]);
        // (a combining mark right after whitespace belongs to the whitespace's
        // composed sequence; a chunk may start at such a mark)
        if ([page rangeOfComposedCharacterSequenceAtIndex:r.location].location != r.location && SKAskIsWhitespaceForTest([page characterAtIndex:[page rangeOfComposedCharacterSequenceAtIndex:r.location].location]) == NO)
            SKAskTestFailure(file, line, [NSString stringWithFormat:@"range %@ starts inside a composed character", NSStringFromRange(r)]);
        if (NSMaxRange(r) < n && [page rangeOfComposedCharacterSequenceAtIndex:NSMaxRange(r)].location != NSMaxRange(r))
            SKAskTestFailure(file, line, [NSString stringWithFormat:@"range %@ ends inside a composed character", NSStringFromRange(r)]);
        if (i > 0 && (r.location <= previousStart || NSMaxRange(r) <= previousEnd))
            SKAskTestFailure(file, line, [NSString stringWithFormat:@"range %@ does not move forward", NSStringFromRange(r)]);
        previousStart = r.location;
        previousEnd = NSMaxRange(r);
        [coverage addIndexesInRange:r];
    }
    // every non-whitespace character is in some chunk
    for (i = 0; i < n; i++) {
        if (SKAskIsWhitespaceForTest([page characterAtIndex:i]) == NO) {
            if ([coverage containsIndex:i] == NO) {
                SKAskTestFailure(file, line, [NSString stringWithFormat:@"character %lu not covered", (unsigned long)i]);
                return;
            }
        }
    }
}

#define SKAskAssertValidChunks(page, ranges) SKAskCheckChunkRanges((page), (ranges), __FILE__, __LINE__)

static NSArray *SKAskCheckedChunks(NSString *page) {
    NSArray *ranges = [SKAskTextChunker chunkRangesForPageString:page];
    SKAskCheckChunkRanges(page, ranges, __FILE__, __LINE__);
    return ranges;
}

SKASK_TEST(chunker_text_is_exact_page_substring) {
    NSArray *pages = [NSArray arrayWithObjects:
                      SKAskChunkerProse(120, 1, @"\n\n", 7),
                      @"",
                      @"   \n\t  \r\n ",
                      SKAskChunkerProse(3, 2, @"\n", 0),
                      [SKAskChunkerProse(80, 3, @"\r\n\r\n", 5) stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"],
                      nil];
    NSArray *labels = [NSArray arrayWithObjects:@"i", @"ii", @"", nil];
    NSArray *chunks = [SKAskTextChunker chunksForPageStrings:pages pageLabels:labels shouldCancel:nil];
    NSUInteger i, lastPage = 0;
    SKAskAssertNotNil(chunks);
    SKAskAssertTrue([chunks count] > 4);
    for (i = 0; i < [chunks count]; i++) {
        SKAskChunk *chunk = [chunks objectAtIndex:i];
        NSString *page = [pages objectAtIndex:[chunk pageIndex]];
        SKAskAssertEqualInt([chunk chunkIndex], i);
        SKAskAssertTrue(NSMaxRange([chunk pageRange]) <= [page length]);
        SKAskAssertEqualObjects([chunk text], [page substringWithRange:[chunk pageRange]]);
        SKAskAssertTrue([chunk pageIndex] >= lastPage);
        SKAskAssertTrue([chunk pageIndex] != 1 && [chunk pageIndex] != 2);
        lastPage = [chunk pageIndex];
        if ([chunk pageIndex] == 0)
            SKAskAssertEqualObjects([chunk pageLabel], @"i");
        if ([chunk pageIndex] == 3)
            SKAskAssertEqualObjects([chunk pageLabel], @"4");
    }
    for (NSString *page in pages)
        SKAskCheckedChunks(page);
}

SKASK_TEST(chunker_empty_and_whitespace_pages) {
    SKAskAssertEqualInt([[SKAskTextChunker chunkRangesForPageString:@""] count], 0);
    SKAskAssertEqualInt([[SKAskTextChunker chunkRangesForPageString:@" \n\r\n\t 　 "] count], 0);
    NSArray *ranges = [SKAskTextChunker chunkRangesForPageString:@"  x  "];
    SKAskAssertEqualInt([ranges count], 1);
    SKAskAssertEqualInt([[ranges objectAtIndex:0] rangeValue].location, 2);
    SKAskAssertEqualInt([[ranges objectAtIndex:0] rangeValue].length, 1);
    NSArray *chunks = [SKAskTextChunker chunksForPageStrings:[NSArray arrayWithObjects:@"", @"  ", nil] pageLabels:nil shouldCancel:nil];
    SKAskAssertEqualInt([chunks count], 0);
}

SKASK_TEST(chunker_small_page_is_one_chunk) {
    NSString *page = @"  A short page. It has two sentences.\n";
    NSArray *ranges = SKAskCheckedChunks(page);
    SKAskAssertEqualInt([ranges count], 1);
    SKAskAssertEqualObjects([page substringWithRange:[[ranges objectAtIndex:0] rangeValue]], @"A short page. It has two sentences.");
}

SKASK_TEST(chunker_sizes_and_overlap) {
    NSString *page = SKAskChunkerProse(400, 7, @" ", 0); // one long paragraph
    NSArray *ranges = SKAskCheckedChunks(page);
    NSUInteger i, total = 0, overlaps = 0;
    SKAskAssertTrue([ranges count] >= 8);
    for (i = 0; i < [ranges count]; i++) {
        NSRange r = [[ranges objectAtIndex:i] rangeValue];
        NSUInteger units = [SKAskTextChunker sizeUnitsOfString:[page substringWithRange:r]];
        SKAskAssertTrue(units <= SKAskChunkMaximumUnits);
        if (i + 1 < [ranges count]) {
            NSRange next = [[ranges objectAtIndex:i + 1] rangeValue];
            // all but the last chunk reach the minimum size
            SKAskAssertTrue(units >= SKAskChunkMinimumUnits);
            if (next.location < NSMaxRange(r)) {
                NSUInteger overlapUnits = [SKAskTextChunker sizeUnitsOfString:[page substringWithRange:NSMakeRange(next.location, NSMaxRange(r) - next.location)]];
                overlaps++;
                SKAskAssertTrue(overlapUnits <= SKAskChunkOverlapUnits);
                // overlap starts at a sentence start
                SKAskAssertTrue(next.location >= 2 && [page characterAtIndex:next.location - 2] == '.');
            }
        }
        total += units;
    }
    // modest overlap between most consecutive chunks
    SKAskAssertTrue(overlaps * 2 >= [ranges count] - 1);
    SKAskAssertTrue(total < [SKAskTextChunker sizeUnitsOfString:page] * 13 / 10);
    // chunks end at sentence ends
    for (i = 0; i < [ranges count]; i++) {
        NSRange r = [[ranges objectAtIndex:i] rangeValue];
        SKAskAssertTrue([page characterAtIndex:NSMaxRange(r) - 1] == '.');
    }
}

SKASK_TEST(chunker_prefers_paragraph_breaks) {
    // paragraphs of about 900 units: each chunk should be a whole paragraph
    NSString *page = SKAskChunkerProse(60, 11, @"\n\n", 6);
    NSArray *ranges = SKAskCheckedChunks(page);
    NSUInteger i, paragraphAligned = 0;
    for (i = 0; i < [ranges count]; i++) {
        NSRange r = [[ranges objectAtIndex:i] rangeValue];
        BOOL startsParagraph = r.location == 0 || [[page substringWithRange:NSMakeRange(r.location - 2, 2)] isEqualToString:@"\n\n"];
        BOOL endsParagraph = NSMaxRange(r) == [page length] || [[page substringWithRange:NSMakeRange(NSMaxRange(r), 2)] isEqualToString:@"\n\n"];
        if (startsParagraph && endsParagraph)
            paragraphAligned++;
    }
    SKAskAssertTrue(paragraphAligned * 10 >= [ranges count] * 8);
}

SKASK_TEST(chunker_custom_sizes) {
    NSString *page = SKAskChunkerProse(100, 5, @"\n\n", 10);
    NSArray *ranges = [SKAskTextChunker chunkRangesForPageString:page targetUnits:200 minimumUnits:120 maximumUnits:300 overlapUnits:60];
    SKAskAssertValidChunks(page, ranges);
    SKAskAssertTrue([ranges count] > 15);
    // nonsense sizes are clamped rather than looping forever
    ranges = [SKAskTextChunker chunkRangesForPageString:page targetUnits:0 minimumUnits:500 maximumUnits:0 overlapUnits:1000];
    SKAskAssertValidChunks(page, ranges);
}

SKASK_TEST(chunker_one_enormous_word) {
    NSMutableString *page = [NSMutableString string];
    NSUInteger i;
    NSArray *ranges;
    for (i = 0; i < 20000; i++)
        [page appendString:@"a"];
    ranges = SKAskCheckedChunks(page);
    SKAskAssertTrue([ranges count] >= 13);
    for (NSValue *value in ranges)
        SKAskAssertTrue([value rangeValue].length <= SKAskChunkMaximumUnits);
    // no overlap for hard splits, full coverage
    SKAskAssertEqualInt(NSMaxRange([[ranges lastObject] rangeValue]), [page length]);
}

SKASK_TEST(chunker_enormous_word_of_composed_characters) {
    NSMutableString *page = [NSMutableString stringWithString:@"Intro. "];
    NSUInteger i;
    // decomposed e + acute accent, emoji with skin tone, a ZWJ family, flags
    NSArray *pieces = [NSArray arrayWithObjects:@"é", @"\U0001F44D\U0001F3FD", @"\U0001F468‍\U0001F469‍\U0001F467", @"\U0001F1EB\U0001F1F7", @"ẍ̣", nil];
    for (i = 0; i < 4000; i++)
        [page appendString:[pieces objectAtIndex:i % [pieces count]]];
    [page appendString:@" Outro."];
    SKAskCheckedChunks(page);
    // pure surrogate pairs, no spaces at all
    page = [NSMutableString string];
    for (i = 0; i < 5000; i++)
        [page appendString:@"\U0001F600"];
    SKAskCheckedChunks(page);
}

SKASK_TEST(chunker_emoji_and_combining_in_prose) {
    NSMutableString *page = [NSMutableString string];
    NSUInteger i;
    for (i = 0; i < 300; i++)
        [page appendFormat:@"Café número %lu is great \U0001F44D\U0001F3FD. ", (unsigned long)i];
    SKAskCheckedChunks(page);
}

SKASK_TEST(chunker_crlf_and_odd_whitespace) {
    NSMutableString *page = [NSMutableString string];
    NSUInteger i;
    for (i = 0; i < 200; i++) {
        [page appendFormat:@"Line %lu has\ttabs and  double  spaces.\r\n", (unsigned long)i];
        if (i % 9 == 8)
            [page appendString:@"\r\n \f"];
        if (i % 13 == 0)
            [page appendString:@" 　"];
    }
    SKAskCheckedChunks(page);
}

SKASK_TEST(chunker_non_english_text) {
    NSMutableString *page = [NSMutableString string];
    NSUInteger i;
    for (i = 0; i < 400; i++)
        [page appendString:@"互斥锁用于保护共享资源，信号量用于控制并发访问的数量。"];
    for (i = 0; i < 100; i++)
        [page appendString:@" Взаимное исключение защищает общие данные. Семафор считает разрешения! "];
    NSArray *ranges = SKAskCheckedChunks(page);
    SKAskAssertTrue([ranges count] > 5);
    // CJK chunks end at the ideographic full stop
    SKAskAssertTrue([page characterAtIndex:NSMaxRange([[ranges objectAtIndex:0] rangeValue]) - 1] == 0x3002);
}

SKASK_TEST(chunker_punctuation_only_and_lone_marks) {
    SKAskCheckedChunks(@"... !!! ??? ... ...");
    SKAskCheckedChunks(@"́́ ́ . ́");
    {
        unichar lone[] = {0xD83D, ' ', 'a', 0xDE00, 'b', '.', ' ', 0xD83D};
        SKAskCheckedChunks([NSString stringWithCharacters:lone length:1]); // lone high surrogate
        SKAskCheckedChunks([NSString stringWithCharacters:lone length:8]);
    }
}

SKASK_TEST(chunker_sentences) {
    NSString *text = @"Dr. Smith went home. He slept, e.g. for hours. J. R. Tolkien wrote books!  Did he? Yes.\n\nNew paragraph";
    NSArray *ranges = [SKAskTextChunker sentenceRangesInString:text];
    NSMutableArray *sentences = [NSMutableArray array];
    for (NSValue *value in ranges)
        [sentences addObject:[text substringWithRange:[value rangeValue]]];
    SKAskAssertEqualObjects(sentences, ([NSArray arrayWithObjects:@"Dr. Smith went home.", @"He slept, e.g. for hours.", @"J. R. Tolkien wrote books!", @"Did he?", @"Yes.", @"New paragraph", nil]));
    ranges = [SKAskTextChunker sentenceRangesInString:@"你好。我很好！“Quoted.” Next one"];
    SKAskAssertEqualInt([ranges count], 4);
    SKAskAssertEqualInt([[SKAskTextChunker sentenceRangesInString:@""] count], 0);
    SKAskAssertEqualInt([[SKAskTextChunker sentenceRangesInString:@" \n "] count], 0);
}

SKASK_TEST(chunker_size_units) {
    SKAskAssertEqualInt([SKAskTextChunker sizeUnitsOfString:@""], 0);
    SKAskAssertEqualInt([SKAskTextChunker sizeUnitsOfString:@"ab  cd"], 5);
    SKAskAssertEqualInt([SKAskTextChunker sizeUnitsOfString:@"ab \n\t cd "], 6);
}

SKASK_TEST(chunker_cancellation) {
    NSArray *pages = [NSArray arrayWithObjects:@"One.", @"Two.", @"Three.", nil];
    __block NSUInteger calls = 0;
    NSArray *chunks = [SKAskTextChunker chunksForPageStrings:pages pageLabels:nil shouldCancel:^BOOL{
        return ++calls > 1;
    }];
    SKAskAssertNil(chunks);
}

SKASK_TEST(chunker_fuzz_invariants) {
    // random mixes of words, punctuation, whitespace, marks and emoji
    NSArray *atoms = [NSArray arrayWithObjects:@"word", @"Mutex", @" ", @"  ", @"\n", @"\n\n", @"\r\n", @". ", @"! ", @"?", @"e.g.", @"Dr.", @"́", @"\U0001F600", @"\U0001F468‍\U0001F469", @" ", @"\t", @"互斥", @"。", @"-\n", @"\"", @")", @" ", @"x", nil];
    NSUInteger round, state = 12345;
    for (round = 0; round < 60; round++) {
        NSMutableString *page = [NSMutableString string];
        NSUInteger i, count;
        state = state * 1103515245u + 12345u;
        count = (state >> 8) % 3000;
        for (i = 0; i < count; i++) {
            state = state * 1103515245u + 12345u;
            [page appendString:[atoms objectAtIndex:(state >> 8) % [atoms count]]];
        }
        SKAskAssertValidChunks(page, ([SKAskTextChunker chunkRangesForPageString:page targetUnits:150 minimumUnits:100 maximumUnits:220 overlapUnits:40]));
        SKAskAssertValidChunks(page, [SKAskTextChunker chunkRangesForPageString:page]);
    }
}
