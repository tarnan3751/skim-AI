//
//  SKAskCitationMapper.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskCitationMapper.h"
#import "SKAskChunk.h"
#import "SKAskAnswer.h"

static NSRange SKAskNotFoundRange(void) {
    return NSMakeRange(NSNotFound, 0);
}

// Every occurrence of `needle` in `haystack` with `options`; returns the one
// whose location is nearest to `hint` (the first one when hint is NSNotFound).
static NSRange SKAskNearestOccurrence(NSString *haystack, NSString *needle, NSStringCompareOptions options, NSUInteger hint) {
    NSUInteger length = [haystack length];
    NSRange best = SKAskNotFoundRange();
    NSUInteger bestDistance = NSUIntegerMax;
    NSUInteger searchStart = 0;
    while (searchStart < length) {
        NSRange found = [haystack rangeOfString:needle options:options range:NSMakeRange(searchStart, length - searchStart)];
        if (found.location == NSNotFound || found.length == 0)
            break;
        if (hint == NSNotFound)
            return found;
        NSUInteger distance = found.location > hint ? found.location - hint : hint - found.location;
        if (distance < bestDistance) {
            best = found;
            bestDistance = distance;
        } else if (found.location > hint) {
            break; // later occurrences are only further away
        }
        searchStart = found.location + 1;
    }
    return best;
}

static NSCharacterSet *SKAskIgnorableCharacterSet(void) {
    static NSCharacterSet *set = nil;
    @synchronized ([SKAskCitationMapper class]) {
        if (set == nil) {
            NSMutableCharacterSet *chars = [[NSCharacterSet whitespaceAndNewlineCharacterSet] mutableCopy];
            // soft hyphen, zero width space/non-joiner/joiner, word joiner, BOM
            [chars addCharactersInString:@"­​‌‍⁠﻿"];
            set = [chars copy];
        }
    }
    return set;
}

// `string` without ignorable characters. `map[i]` receives the index in
// `string` of the i-th character of the result (caller frees it).
static NSString *SKAskCompactString(NSString *string, NSUInteger **outMap) {
    NSUInteger length = [string length];
    unichar *chars = (unichar *)malloc(MAX(length, (NSUInteger)1) * sizeof(unichar));
    unichar *compact = (unichar *)malloc(MAX(length, (NSUInteger)1) * sizeof(unichar));
    NSUInteger *map = outMap ? (NSUInteger *)malloc(MAX(length, (NSUInteger)1) * sizeof(NSUInteger)) : NULL;
    NSCharacterSet *ignorable = SKAskIgnorableCharacterSet();
    NSUInteger i, count = 0;

    [string getCharacters:chars range:NSMakeRange(0, length)];
    for (i = 0; i < length; i++) {
        // Ignorable characters are all in the BMP; surrogates never match,
        // so pairs are always kept together.
        if ([ignorable characterIsMember:chars[i]])
            continue;
        compact[count] = chars[i];
        if (map)
            map[count] = i;
        count++;
    }
    NSString *result = [[NSString alloc] initWithCharacters:compact length:count];
    free(chars);
    free(compact);
    if (outMap)
        *outMap = map;
    return result;
}

static BOOL SKAskIsHighSurrogate(unichar c) {
    return c >= 0xD800 && c <= 0xDBFF;
}

@implementation SKAskCitationMapper

+ (NSRange)rangeOfCitedText:(NSString *)citedText inText:(NSString *)chunkText locationHint:(NSUInteger)hint {
    if ([citedText length] == 0 || [chunkText length] == 0)
        return SKAskNotFoundRange();

    NSUInteger textLength = [chunkText length];
    if (hint != NSNotFound && hint > textLength)
        hint = textLength;

    // 1. exact
    NSRange range = SKAskNearestOccurrence(chunkText, citedText, NSLiteralSearch, hint);
    if (range.location != NSNotFound)
        return range;

    // 2. canonical equivalence (precomposed vs decomposed accents...)
    range = SKAskNearestOccurrence(chunkText, citedText, 0, hint);
    if (range.location != NSNotFound && NSMaxRange(range) <= textLength)
        return range;

    // 3. trimmed
    NSString *trimmed = [citedText stringByTrimmingCharactersInSet:SKAskIgnorableCharacterSet()];
    if ([trimmed length] == 0)
        return SKAskNotFoundRange();
    if ([trimmed length] != [citedText length]) {
        range = SKAskNearestOccurrence(chunkText, trimmed, NSLiteralSearch, hint);
        if (range.location != NSNotFound)
            return range;
    }

    // 4. ignoring whitespace
    NSUInteger *map = NULL;
    NSString *compactText = SKAskCompactString(chunkText, &map);
    NSString *compactCited = SKAskCompactString(trimmed, NULL);
    NSRange result = SKAskNotFoundRange();
    NSUInteger compactLength = [compactText length];

    if ([compactCited length] > 0 && compactLength > 0) {
        NSUInteger compactHint = NSNotFound;
        if (hint != NSNotFound) {
            compactHint = 0;
            while (compactHint < compactLength && map[compactHint] < hint)
                compactHint++;
        }
        NSRange found = SKAskNearestOccurrence(compactText, compactCited, NSLiteralSearch, compactHint);
        if (found.location == NSNotFound)
            found = SKAskNearestOccurrence(compactText, compactCited, 0, compactHint);
        if (found.location != NSNotFound && found.length > 0 && NSMaxRange(found) <= compactLength) {
            NSUInteger start = map[found.location];
            NSUInteger end = map[NSMaxRange(found) - 1] + 1;
            if (end < textLength && SKAskIsHighSurrogate([chunkText characterAtIndex:end - 1]))
                end++;
            if (end > textLength)
                end = textLength;
            if (start < end)
                result = NSMakeRange(start, end - start);
        }
    }
    free(map);
    return result;
}

+ (SKAskCitation *)citationForAPICitation:(NSDictionary *)citation documentChunks:(NSArray<SKAskChunk *> *)documentChunks answerRange:(NSRange)answerRange {
    if ([citation isKindOfClass:[NSDictionary class]] == NO)
        return nil;
    id indexValue = [citation objectForKey:@"document_index"];
    if ([indexValue isKindOfClass:[NSNumber class]] == NO)
        return nil;
    NSInteger documentIndex = [indexValue integerValue];
    if (documentIndex < 0 || (NSUInteger)documentIndex >= [documentChunks count])
        return nil;

    SKAskChunk *chunk = [documentChunks objectAtIndex:(NSUInteger)documentIndex];
    NSString *chunkText = [chunk text];
    NSRange chunkPageRange = [chunk pageRange];
    // By contract chunk.text has exactly pageRange.length characters; never
    // trust that so far as to produce a range outside either.
    NSUInteger usableLength = MIN([chunkText length], chunkPageRange.length);

    id citedValue = [citation objectForKey:@"cited_text"];
    NSString *citedText = [citedValue isKindOfClass:[NSString class]] ? citedValue : nil;

    NSUInteger hint = NSNotFound;
    id startValue = [citation objectForKey:@"start_char_index"];
    if ([startValue isKindOfClass:[NSNumber class]] && [startValue integerValue] >= 0)
        hint = (NSUInteger)[startValue integerValue];

    NSRange inChunk = citedText ? [self rangeOfCitedText:citedText inText:chunkText locationHint:hint] : SKAskNotFoundRange();
    if (inChunk.location == NSNotFound || NSMaxRange(inChunk) > usableLength)
        inChunk = NSMakeRange(0, usableLength);

    NSRange pageRange = NSMakeRange(chunkPageRange.location + inChunk.location, inChunk.length);
    NSString *shownText = [citedText length] > 0 ? citedText : [chunkText substringWithRange:inChunk];

    return [[SKAskCitation alloc] initWithAnswerRange:answerRange
                                            pageIndex:[chunk pageIndex]
                                            pageRange:pageRange
                                            pageLabel:[chunk pageLabel]
                                            citedText:shownText];
}

@end
