//
//  SKAskCitationMapperTests.m
//  Skim - Find and Ask
//

#import "SKAskTest.h"
#import "SKAskCitationMapper.h"
#import "SKAskChunk.h"
#import "SKAskAnswer.h"

static SKAskChunk *SKAskMapperChunk(NSString *pageString, NSString *chunkText, NSUInteger pageIndex) {
    NSRange range = [pageString rangeOfString:chunkText];
    return [[SKAskChunk alloc] initWithChunkIndex:0 pageIndex:pageIndex pageRange:range text:chunkText pageLabel:nil];
}

SKASK_TEST(citation_exact_match) {
    NSRange r = [SKAskCitationMapper rangeOfCitedText:@"The sky is blue." inText:@"The grass is green. The sky is blue." locationHint:NSNotFound];
    SKAskAssertEqualInt(r.location, 20);
    SKAskAssertEqualInt(r.length, 16);
}

SKASK_TEST(citation_prefers_occurrence_nearest_hint) {
    NSString *text = @"Repeat this. Something else. Repeat this. End.";
    NSRange first = [SKAskCitationMapper rangeOfCitedText:@"Repeat this." inText:text locationHint:0];
    NSRange second = [SKAskCitationMapper rangeOfCitedText:@"Repeat this." inText:text locationHint:30];
    SKAskAssertEqualInt(first.location, 0);
    SKAskAssertEqualInt(second.location, 29);
    NSRange noHint = [SKAskCitationMapper rangeOfCitedText:@"Repeat this." inText:text locationHint:NSNotFound];
    SKAskAssertEqualInt(noHint.location, 0);
    NSRange hugeHint = [SKAskCitationMapper rangeOfCitedText:@"Repeat this." inText:text locationHint:100000];
    SKAskAssertEqualInt(hugeHint.location, 29);
}

SKASK_TEST(citation_trimmed_and_whitespace_insensitive_match) {
    NSString *text = @"Intro.\nThe mitochondria is\n  the powerhouse\tof the cell. Outro.";
    // trailing space the chunk does not have at that spot
    NSRange r1 = [SKAskCitationMapper rangeOfCitedText:@"Intro. " inText:@"Intro.\nNext" locationHint:NSNotFound];
    SKAskAssertEqualInt(r1.location, 0);
    SKAskAssertEqualInt(r1.length, 6);
    // whitespace differs inside
    NSRange r2 = [SKAskCitationMapper rangeOfCitedText:@"The mitochondria is the powerhouse of the cell." inText:text locationHint:NSNotFound];
    SKAskAssertEqualInt(r2.location, 7);
    SKAskAssertEqualObjects([text substringWithRange:r2], @"The mitochondria is\n  the powerhouse\tof the cell.");
    // soft hyphen in the page text
    NSString *hyphenated = @"An extra­ordinary claim.";
    NSRange r3 = [SKAskCitationMapper rangeOfCitedText:@"extraordinary claim" inText:hyphenated locationHint:NSNotFound];
    SKAskAssertEqualObjects([hyphenated substringWithRange:r3], @"extra­ordinary claim");
}

SKASK_TEST(citation_not_found_and_empty) {
    NSRange r = [SKAskCitationMapper rangeOfCitedText:@"absent words" inText:@"Some text." locationHint:0];
    SKAskAssertEqualInt(r.location, NSNotFound);
    r = [SKAskCitationMapper rangeOfCitedText:@"" inText:@"Some text." locationHint:0];
    SKAskAssertEqualInt(r.location, NSNotFound);
    r = [SKAskCitationMapper rangeOfCitedText:@"   " inText:@"Some text." locationHint:0];
    SKAskAssertEqualInt(r.location, NSNotFound);
}

SKASK_TEST(citation_unicode_outside_bmp) {
    // 😀 and 𝔸 are surrogate pairs in UTF-16; the API's char indices would
    // count them as one character each, so only text search is reliable.
    NSString *page = @"Header 😀😀 line.\n𝔸 is the set of algebraic numbers. 😀 Smile 𝔸 again.";
    NSString *chunkText = [page substringFromIndex:[page rangeOfString:@"𝔸 is"].location];
    SKAskChunk *chunk = SKAskMapperChunk(page, chunkText, 4);

    NSDictionary *apiCitation = @{@"type": @"char_location",
                                  @"cited_text": @"😀 Smile 𝔸 again.",
                                  @"document_index": @0,
                                  @"document_title": @"Page 5",
                                  @"start_char_index": @34,
                                  @"end_char_index": @49};
    SKAskCitation *citation = [SKAskCitationMapper citationForAPICitation:apiCitation documentChunks:@[chunk] answerRange:NSMakeRange(3, 7)];
    SKAskAssertNotNil(citation);
    SKAskAssertEqualInt([citation pageIndex], 4);
    SKAskAssertEqualObjects([citation pageLabel], @"5");
    SKAskAssertEqualInt([citation answerRange].location, 3);
    SKAskAssertEqualObjects([page substringWithRange:[citation pageRange]], @"😀 Smile 𝔸 again.");

    // whitespace-insensitive path keeps surrogate pairs whole
    NSDictionary *spaced = @{@"type": @"char_location", @"cited_text": @"😀  Smile\n𝔸", @"document_index": @0};
    citation = [SKAskCitationMapper citationForAPICitation:spaced documentChunks:@[chunk] answerRange:NSMakeRange(0, 0)];
    SKAskAssertEqualObjects([page substringWithRange:[citation pageRange]], @"😀 Smile 𝔸");
}

SKASK_TEST(citation_falls_back_to_whole_chunk_and_stays_inside_it) {
    NSString *page = @"Preface. The real chunk text is here. Afterword.";
    SKAskChunk *chunk = SKAskMapperChunk(page, @"The real chunk text is here.", 0);
    NSDictionary *apiCitation = @{@"type": @"char_location", @"cited_text": @"Something the model paraphrased", @"document_index": @0, @"start_char_index": @0, @"end_char_index": @5};
    SKAskCitation *citation = [SKAskCitationMapper citationForAPICitation:apiCitation documentChunks:@[chunk] answerRange:NSMakeRange(0, 4)];
    SKAskAssertEqualInt([citation pageRange].location, [chunk pageRange].location);
    SKAskAssertEqualInt([citation pageRange].length, [chunk pageRange].length);
    SKAskAssertEqualObjects([citation citedText], @"Something the model paraphrased");

    // no cited_text at all
    citation = [SKAskCitationMapper citationForAPICitation:@{@"document_index": @0} documentChunks:@[chunk] answerRange:NSMakeRange(0, 4)];
    SKAskAssertEqualObjects([page substringWithRange:[citation pageRange]], @"The real chunk text is here.");
    SKAskAssertEqualObjects([citation citedText], @"The real chunk text is here.");

    // text found only outside the chunk on the same page is not used
    citation = [SKAskCitationMapper citationForAPICitation:@{@"document_index": @0, @"cited_text": @"Afterword."} documentChunks:@[chunk] answerRange:NSMakeRange(0, 4)];
    SKAskAssertTrue(NSMaxRange([citation pageRange]) <= NSMaxRange([chunk pageRange]));
    SKAskAssertTrue([citation pageRange].location >= [chunk pageRange].location);
}

SKASK_TEST(citation_rejects_bad_document_index) {
    SKAskChunk *chunk = SKAskMapperChunk(@"abc", @"abc", 0);
    SKAskAssertNil(([SKAskCitationMapper citationForAPICitation:@{@"document_index": @1, @"cited_text": @"abc"} documentChunks:@[chunk] answerRange:NSMakeRange(0, 0)]));
    SKAskAssertNil(([SKAskCitationMapper citationForAPICitation:@{@"document_index": @(-1), @"cited_text": @"abc"} documentChunks:@[chunk] answerRange:NSMakeRange(0, 0)]));
    SKAskAssertNil(([SKAskCitationMapper citationForAPICitation:@{@"cited_text": @"abc"} documentChunks:@[chunk] answerRange:NSMakeRange(0, 0)]));
    SKAskAssertNil(([SKAskCitationMapper citationForAPICitation:@{@"document_index": @"0"} documentChunks:@[chunk] answerRange:NSMakeRange(0, 0)]));
}

SKASK_TEST(citation_second_chunk_on_page_offsets_page_range) {
    NSString *page = @"First paragraph about cats.\n\nSecond paragraph about dogs and their loyalty.";
    SKAskChunk *c0 = SKAskMapperChunk(page, @"First paragraph about cats.", 7);
    SKAskChunk *c1 = SKAskMapperChunk(page, @"Second paragraph about dogs and their loyalty.", 7);
    NSDictionary *apiCitation = @{@"type": @"char_location", @"cited_text": @"dogs and their loyalty.", @"document_index": @1, @"start_char_index": @23};
    SKAskCitation *citation = [SKAskCitationMapper citationForAPICitation:apiCitation documentChunks:@[c0, c1] answerRange:NSMakeRange(0, 1)];
    SKAskAssertEqualObjects([page substringWithRange:[citation pageRange]], @"dogs and their loyalty.");
}
