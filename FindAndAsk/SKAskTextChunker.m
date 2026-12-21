//
//  SKAskTextChunker.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskTextChunker.h"
#import "SKAskChunk.h"
#include <stdlib.h>
#include <stdint.h>

const NSUInteger SKAskChunkTargetUnits = 1200;
const NSUInteger SKAskChunkMinimumUnits = 800;
const NSUInteger SKAskChunkMaximumUnits = 1600;
const NSUInteger SKAskChunkOverlapUnits = 220;

#pragma mark Character classes

static NSCharacterSet *SKAskLetterSet = nil;
static NSCharacterSet *SKAskLowercaseSet = nil;
static NSCharacterSet *SKAskUppercaseSet = nil;
static NSSet *SKAskAbbreviations = nil;

// Unicode White_Space, the same set as whitespaceAndNewlineCharacterSet.
static inline BOOL SKAskIsWhitespace(unichar c) {
    if (c < 0x80)
        return c == ' ' || (c >= 0x09 && c <= 0x0D);
    switch (c) {
        case 0x85: case 0xA0: case 0x1680: case 0x2028: case 0x2029:
        case 0x202F: case 0x205F: case 0x3000:
            return YES;
        default:
            return c >= 0x2000 && c <= 0x200A;
    }
}

// How many line breaks a whitespace character counts for; two or more in
// one whitespace run make a paragraph break.
static inline NSUInteger SKAskLineBreakWeight(const unichar *c, NSUInteger i, NSUInteger n) {
    switch (c[i]) {
        case '\n': case 0x0B: case 0x85: case 0x2028:
            return 1;
        case '\r':
            return (i + 1 < n && c[i + 1] == '\n') ? 0 : 1;
        case 0x0C: case 0x2029:
            return 2;
        default:
            return 0;
    }
}

static inline BOOL SKAskIsFullWidthTerminator(unichar c) {
    return c == 0x3002 || c == 0xFF01 || c == 0xFF1F || c == 0xFF0E || c == 0xFF61;
}

static inline BOOL SKAskIsTerminator(unichar c) {
    return c == '.' || c == '!' || c == '?' || c == 0x2026 || c == 0x203C || (c >= 0x2047 && c <= 0x2049) || SKAskIsFullWidthTerminator(c);
}

static inline BOOL SKAskIsCloser(unichar c) {
    switch (c) {
        case '"': case '\'': case ')': case ']': case '}':
        case 0x2019: case 0x201D: case 0x00BB: case 0x203A:
        case 0x300D: case 0x300F: case 0x3011: case 0xFF09: case 0xFF63:
            return YES;
        default:
            return NO;
    }
}

static inline BOOL SKAskIsLetter(unichar c) {
    if (c < 0x80)
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    return [SKAskLetterSet characterIsMember:c];
}

static inline BOOL SKAskIsLowercase(unichar c) {
    if (c < 0x80)
        return c >= 'a' && c <= 'z';
    return [SKAskLowercaseSet characterIsMember:c];
}

static inline BOOL SKAskIsUppercase(unichar c) {
    if (c < 0x80)
        return c >= 'A' && c <= 'Z';
    return [SKAskUppercaseSet characterIsMember:c];
}

#pragma mark Spans

typedef struct {
    NSUInteger start;
    NSUInteger end;
    BOOL paragraph; // the span starts a paragraph
} SKAskTextSpan;

typedef struct {
    SKAskTextSpan *spans;
    NSUInteger count;
    NSUInteger capacity;
} SKAskSpanList;

static void SKAskSpanListAppend(SKAskSpanList *list, NSUInteger start, NSUInteger end, BOOL paragraph) {
    if (end <= start)
        return;
    if (list->count == list->capacity) {
        NSUInteger capacity = list->capacity ? 2 * list->capacity : 32;
        SKAskTextSpan *spans = realloc(list->spans, capacity * sizeof(SKAskTextSpan));
        if (spans == NULL)
            return;
        list->spans = spans;
        list->capacity = capacity;
    }
    list->spans[list->count].start = start;
    list->spans[list->count].end = end;
    list->spans[list->count].paragraph = paragraph;
    list->count++;
}

// A period that is probably not the end of a sentence: followed by a
// lowercase word, after an initial ("J. Smith"), inside a dotted abbreviation
// ("e.g.", "U.S.") or after a common abbreviation ("Fig.", "Dr.").
static BOOL SKAskIsNonTerminalPeriod(const unichar *c, NSUInteger n, NSUInteger sentenceStart, NSUInteger period, NSUInteger after) {
    NSUInteger k = after, w = period, length;
    while (k < n && SKAskIsWhitespace(c[k]))
        k++;
    if (k < n && SKAskIsLowercase(c[k]))
        return YES;
    if (c[period] != '.' || after != period + 1)
        return NO;
    while (w > sentenceStart && SKAskIsLetter(c[w - 1]))
        w--;
    length = period - w;
    if (length == 0)
        return NO;
    if (length == 1 && SKAskIsUppercase(c[w]))
        return YES;
    if (w > sentenceStart && c[w - 1] == '.' && length <= 2)
        return YES;
    if (length <= 6) {
        NSString *word = [[NSString alloc] initWithCharacters:c + w length:length];
        if ([SKAskAbbreviations containsObject:[word lowercaseString]])
            return YES;
    }
    return NO;
}

// Heuristic sentence segmentation. Spans are trimmed of whitespace.
static void SKAskFindSentences(const unichar *c, NSUInteger n, SKAskSpanList *out) {
    NSUInteger i = 0, start;
    BOOL paragraph = YES;
    while (i < n && SKAskIsWhitespace(c[i]))
        i++;
    start = i;
    while (i < n) {
        unichar ch = c[i];
        if (SKAskIsWhitespace(ch)) {
            NSUInteger j = i, lines = 0;
            while (j < n && SKAskIsWhitespace(c[j])) {
                lines += SKAskLineBreakWeight(c, j, n);
                j++;
            }
            if (lines >= 2) {
                SKAskSpanListAppend(out, start, i, paragraph);
                start = j;
                paragraph = YES;
            }
            i = j;
        } else if (SKAskIsTerminator(ch)) {
            NSUInteger j = i + 1;
            BOOL fullWidth = SKAskIsFullWidthTerminator(ch), ends;
            while (j < n && (SKAskIsTerminator(c[j]) || SKAskIsCloser(c[j]))) {
                if (SKAskIsFullWidthTerminator(c[j]))
                    fullWidth = YES;
                j++;
            }
            ends = j == n || fullWidth || SKAskIsWhitespace(c[j]);
            if (ends && fullWidth == NO && (ch == '.' || ch == 0x2026) && SKAskIsNonTerminalPeriod(c, n, start, i, j))
                ends = NO;
            if (ends) {
                NSUInteger k = j, lines = 0;
                SKAskSpanListAppend(out, start, j, paragraph);
                while (k < n && SKAskIsWhitespace(c[k])) {
                    lines += SKAskLineBreakWeight(c, k, n);
                    k++;
                }
                paragraph = lines >= 2;
                start = k;
                i = k;
            } else {
                i = j;
            }
        } else {
            i++;
        }
    }
    {
        NSUInteger end = n;
        while (end > start && SKAskIsWhitespace(c[end - 1]))
            end--;
        SKAskSpanListAppend(out, start, end, paragraph);
    }
}

// Splits a span that is too large into pieces of at most about `target`
// units, at whitespace when possible, otherwise between composed character
// sequences.
static void SKAskSplitSpan(NSString *string, const uint8_t *ws, const NSUInteger *prefix, SKAskTextSpan span, NSUInteger target, NSUInteger maximum, SKAskSpanList *out) {
    NSUInteger p = span.start;
    BOOL paragraph = span.paragraph;
    while (p < span.end) {
        NSUInteger q, w, pieceEnd, next;
        if (prefix[span.end] - prefix[p] <= maximum) {
            SKAskSpanListAppend(out, p, span.end, paragraph);
            break;
        }
        // largest q with units(p, q) <= target; c[p] is not whitespace, so q > p
        q = p + 1;
        while (q < span.end && prefix[q + 1] - prefix[p] <= target)
            q++;
        w = q;
        while (w > p && ws[w] == 0)
            w--;
        if (w > p) {
            pieceEnd = w;
            while (pieceEnd > p && ws[pieceEnd - 1])
                pieceEnd--;
            next = w;
        } else {
            NSRange r = [string rangeOfComposedCharacterSequenceAtIndex:q];
            pieceEnd = q;
            if (r.location < q)
                pieceEnd = r.location > p ? r.location : MIN(NSMaxRange(r), span.end);
            next = pieceEnd;
        }
        while (next < span.end && ws[next])
            next++;
        SKAskSpanListAppend(out, p, pieceEnd, paragraph);
        paragraph = NO;
        if (next <= p)
            break; // cannot happen; guards against an endless loop
        p = next;
    }
}

// Greedy packing of spans into chunk ranges.
static void SKAskPackSpans(const SKAskTextSpan *s, NSUInteger count, const NSUInteger *prefix, NSUInteger target, NSUInteger minimum, NSUInteger maximum, NSUInteger overlap, NSMutableArray *ranges) {
    NSUInteger i = 0, pageEnd = count ? s[count - 1].end : 0;
    while (i < count) {
        NSUInteger startPos = s[i].start, end, next, k;
        if (prefix[pageEnd] - prefix[startPos] <= maximum) {
            end = count;
        } else {
            NSUInteger j = i + 1, paragraphEnd = 0;
            end = i + 1;
            while (j < count) {
                NSUInteger size = prefix[s[end - 1].end] - prefix[startPos];
                if (size >= target)
                    break;
                if (s[j].paragraph) {
                    if (size >= minimum)
                        break;
                    paragraphEnd = j;
                }
                if (prefix[s[j].end] - prefix[startPos] > maximum)
                    break;
                end = ++j;
            }
            // rather than stopping in the middle of a paragraph, end at the
            // last paragraph break if that still makes a reasonable chunk
            if (end < count && s[end].paragraph == NO && paragraphEnd > i && prefix[s[paragraphEnd - 1].end] - prefix[startPos] >= minimum / 2)
                end = paragraphEnd;
        }
        [ranges addObject:[NSValue valueWithRange:NSMakeRange(startPos, s[end - 1].end - startPos)]];
        if (end >= count)
            break;
        next = end;
        // overlap with the tail of this chunk, but not across a paragraph break,
        // and only if the next chunk can still reach past this one
        if (s[end].paragraph == NO && overlap > 0) {
            k = end - 1;
            while (k > i && prefix[s[end - 1].end] - prefix[s[k].start] <= overlap && prefix[s[end].end] - prefix[s[k].start] <= maximum) {
                next = k;
                k--;
            }
        }
        i = next;
    }
}

@implementation SKAskTextChunker

+ (void)initialize {
    if (self == [SKAskTextChunker class]) {
        SKAskLetterSet = [NSCharacterSet letterCharacterSet];
        SKAskLowercaseSet = [NSCharacterSet lowercaseLetterCharacterSet];
        SKAskUppercaseSet = [NSCharacterSet uppercaseLetterCharacterSet];
        SKAskAbbreviations = [[NSSet alloc] initWithObjects:@"mr", @"mrs", @"ms", @"dr", @"prof", @"sr", @"jr", @"st", @"vs", @"cf", @"al", @"fig", @"figs", @"eq", @"eqs", @"no", @"nos", @"vol", @"pp", @"ch", @"sec", @"ref", @"refs", @"approx", @"dept", @"univ", @"inc", @"ltd", @"co", @"corp", @"ed", @"eds", @"resp", @"thm", @"def", @"lem", @"prop", @"cor", @"ex", @"tab", @"art", nil];
    }
}

+ (NSArray<NSValue *> *)sentenceRangesInString:(NSString *)string {
    NSUInteger n = [string length], i;
    NSMutableArray *ranges = [NSMutableArray array];
    unichar *c;
    SKAskSpanList list = {NULL, 0, 0};
    if (n == 0)
        return ranges;
    c = malloc(n * sizeof(unichar));
    if (c == NULL)
        return ranges;
    [string getCharacters:c range:NSMakeRange(0, n)];
    SKAskFindSentences(c, n, &list);
    for (i = 0; i < list.count; i++)
        [ranges addObject:[NSValue valueWithRange:NSMakeRange(list.spans[i].start, list.spans[i].end - list.spans[i].start)]];
    free(list.spans);
    free(c);
    return ranges;
}

+ (NSUInteger)sizeUnitsOfString:(NSString *)string {
    NSUInteger n = [string length], i, units = 0;
    BOOL previousWhitespace = NO;
    unichar *c;
    if (n == 0)
        return 0;
    c = malloc(n * sizeof(unichar));
    if (c == NULL)
        return n;
    [string getCharacters:c range:NSMakeRange(0, n)];
    for (i = 0; i < n; i++) {
        BOOL whitespace = SKAskIsWhitespace(c[i]);
        if (whitespace == NO || previousWhitespace == NO)
            units++;
        previousWhitespace = whitespace;
    }
    free(c);
    return units;
}

+ (NSArray<NSValue *> *)chunkRangesForPageString:(NSString *)pageString {
    return [self chunkRangesForPageString:pageString targetUnits:SKAskChunkTargetUnits minimumUnits:SKAskChunkMinimumUnits maximumUnits:SKAskChunkMaximumUnits overlapUnits:SKAskChunkOverlapUnits];
}

+ (NSArray<NSValue *> *)chunkRangesForPageString:(NSString *)pageString targetUnits:(NSUInteger)target minimumUnits:(NSUInteger)minimum maximumUnits:(NSUInteger)maximum overlapUnits:(NSUInteger)overlap {
    NSUInteger n = [pageString length], i;
    NSMutableArray *ranges = [NSMutableArray array];
    unichar *c = NULL;
    uint8_t *ws = NULL;
    NSUInteger *prefix = NULL;
    SKAskSpanList sentences = {NULL, 0, 0}, spans = {NULL, 0, 0};

    if (n == 0)
        return ranges;

    // keep the sizes consistent: 1 <= minimum <= target <= maximum, overlap < minimum
    if (target < 1)
        target = 1;
    if (maximum < target)
        maximum = target;
    if (minimum > target)
        minimum = target;
    if (overlap >= minimum)
        overlap = minimum / 2;

    c = malloc(n * sizeof(unichar));
    ws = malloc(n * sizeof(uint8_t));
    prefix = malloc((n + 1) * sizeof(NSUInteger));
    if (c == NULL || ws == NULL || prefix == NULL) {
        free(c);
        free(ws);
        free(prefix);
        return ranges;
    }
    [pageString getCharacters:c range:NSMakeRange(0, n)];
    prefix[0] = 0;
    for (i = 0; i < n; i++) {
        ws[i] = SKAskIsWhitespace(c[i]) ? 1 : 0;
        prefix[i + 1] = prefix[i] + ((ws[i] == 0 || i == 0 || ws[i - 1] == 0) ? 1 : 0);
    }

    SKAskFindSentences(c, n, &sentences);
    for (i = 0; i < sentences.count; i++) {
        SKAskTextSpan span = sentences.spans[i];
        if (prefix[span.end] - prefix[span.start] > maximum)
            SKAskSplitSpan(pageString, ws, prefix, span, target, maximum, &spans);
        else
            SKAskSpanListAppend(&spans, span.start, span.end, span.paragraph);
    }
    SKAskPackSpans(spans.spans, spans.count, prefix, target, minimum, maximum, overlap, ranges);

    free(sentences.spans);
    free(spans.spans);
    free(prefix);
    free(ws);
    free(c);
    return ranges;
}

+ (NSArray<SKAskChunk *> *)chunksForPageStrings:(NSArray<NSString *> *)pageStrings pageLabels:(NSArray<NSString *> *)pageLabels shouldCancel:(BOOL (^)(void))shouldCancel {
    NSMutableArray *chunks = [NSMutableArray array];
    NSUInteger pageIndex, pageCount = [pageStrings count], labelCount = [pageLabels count];
    for (pageIndex = 0; pageIndex < pageCount; pageIndex++) {
        @autoreleasepool {
            NSString *pageString = [pageStrings objectAtIndex:pageIndex];
            NSString *label = nil;
            if (shouldCancel && shouldCancel())
                return nil;
            if ([pageString isKindOfClass:[NSString class]] == NO || [pageString length] == 0)
                continue;
            if (pageIndex < labelCount) {
                label = [pageLabels objectAtIndex:pageIndex];
                if ([label isKindOfClass:[NSString class]] == NO)
                    label = nil;
            }
            for (NSValue *value in [self chunkRangesForPageString:pageString]) {
                NSRange range = [value rangeValue];
                SKAskChunk *chunk = [[SKAskChunk alloc] initWithChunkIndex:[chunks count] pageIndex:pageIndex pageRange:range text:[pageString substringWithRange:range] pageLabel:label];
                [chunks addObject:chunk];
            }
        }
    }
    return chunks;
}

@end
