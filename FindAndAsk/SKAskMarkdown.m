//
//  SKAskMarkdown.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskMarkdown.h"

#define SKAskMarkdownUnmapped NSNotFound
#define SKAskMaxListLevel 4

static inline BOOL SKAskIsSpace(unichar c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == 0x00A0;
}

static inline BOOL SKAskIsDigit(unichar c) {
    return c >= '0' && c <= '9';
}

@implementation SKAskMarkdownSpan

@synthesize type, range, level;

- (instancetype)initWithType:(SKAskMarkdownSpanType)aType range:(NSRange)aRange level:(NSUInteger)aLevel {
    self = [super init];
    if (self) {
        type = aType;
        range = aRange;
        level = aLevel;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %ld %@ %lu>", NSStringFromClass([self class]), (long)type, NSStringFromRange(range), (unsigned long)level];
}

@end

#pragma mark -

@interface SKAskMarkdownRendering () {
    const unichar *chars;
    NSUInteger *map;
    NSMutableString *output;
    NSMutableArray<SKAskMarkdownSpan *> *mutableSpans;
    NSMutableData *mapData;
    NSUInteger sourceLength;
}
- (instancetype)initWithMarkdown:(NSString *)markdown partial:(BOOL)partial NS_DESIGNATED_INITIALIZER;
@end

@implementation SKAskMarkdownRendering

@synthesize string, spans;

+ (instancetype)renderingWithMarkdown:(NSString *)markdown partial:(BOOL)partial {
    return [[self alloc] initWithMarkdown:markdown partial:partial];
}

- (void)mapFrom:(NSUInteger)start to:(NSUInteger)end {
    NSUInteger position = [output length];
    NSUInteger i;
    for (i = start; i < end; i++)
        map[i] = position;
}

// Appends chars[start..<end] as they are, in one go.
- (void)appendCharactersFrom:(NSUInteger)start to:(NSUInteger)end {
    if (end <= start)
        return;
    NSUInteger position = [output length];
    NSUInteger i;
    for (i = start; i < end; i++)
        map[i] = position + (i - start);
    NSString *run = [[NSString alloc] initWithCharacters:chars + start length:end - start];
    [output appendString:run];
}

- (void)addSpan:(SKAskMarkdownSpanType)type from:(NSUInteger)start level:(NSUInteger)level {
    NSUInteger end = [output length];
    if (end > start)
        [mutableSpans addObject:[[SKAskMarkdownSpan alloc] initWithType:type range:NSMakeRange(start, end - start) level:level]];
}

static inline BOOL SKAskIsWordCharacter(unichar c) {
    return [[NSCharacterSet alphanumericCharacterSet] characterIsMember:c];
}

// Whether the single * or _ at chars[i] can close an italic span opened by `marker`.
static BOOL SKAskCanCloseItalic(const unichar *chars, NSUInteger i, NSUInteger start, NSUInteger end, unichar marker) {
    if (chars[i] != marker || i == start || SKAskIsSpace(chars[i - 1]))
        return NO;
    if (marker == '*')
        return (i + 1 >= end || chars[i + 1] != '*') && chars[i - 1] != '*';
    return i + 1 >= end || SKAskIsWordCharacter(chars[i + 1]) == NO;
}

// Renders **bold**, *italic*, _italic_, `code` and [links](url) (as their text)
// in chars[start..<end]. `partialLine` is YES for the last line of a
// streaming answer.
- (void)renderInlineFrom:(NSUInteger)start to:(NSUInteger)end partialLine:(BOOL)partialLine {
    NSUInteger i = start;
    NSUInteger runStart = start; // literal characters not yet appended
    BOOL bold = NO;
    NSUInteger boldStart = 0;
    unichar italicMarker = 0;
    NSUInteger italicStart = 0;

#define FLUSH_RUN() do { [self appendCharactersFrom:runStart to:i]; } while (0)

    while (i < end) {
        unichar c = chars[i];

        if (c == '`') {
            NSUInteger j = i + 1;
            while (j < end && chars[j] != '`')
                j++;
            if (j < end && j > i + 1) {
                // closed, non-empty code span
                FLUSH_RUN();
                map[i] = [output length];
                NSUInteger codeStart = [output length];
                [self appendCharactersFrom:i + 1 to:j];
                [self addSpan:SKAskMarkdownSpanTypeCode from:codeStart level:0];
                map[j] = [output length];
                i = runStart = j + 1;
                continue;
            } else if (j >= end && partialLine) {
                // still streaming: code to the end of the line, marker hidden
                FLUSH_RUN();
                map[i] = [output length];
                NSUInteger codeStart = [output length];
                [self appendCharactersFrom:i + 1 to:end];
                [self addSpan:SKAskMarkdownSpanTypeCode from:codeStart level:0];
                i = runStart = end;
                continue;
            }
            // otherwise literal
        } else if (c == '*' && i + 1 < end && chars[i + 1] == '*') {
            if (bold) {
                // closing marker
                FLUSH_RUN();
                [self mapFrom:i to:i + 2];
                [self addSpan:SKAskMarkdownSpanTypeBold from:boldStart level:0];
                bold = NO;
                i = runStart = i + 2;
                continue;
            } else if (i + 2 < end && SKAskIsSpace(chars[i + 2]) == NO) {
                // opening marker: needs a closing ** after some text, with no space before it
                NSUInteger j = i + 3;
                BOOL closed = NO;
                while (j + 1 < end) {
                    if (chars[j] == '*' && chars[j + 1] == '*' && SKAskIsSpace(chars[j - 1]) == NO) {
                        closed = YES;
                        break;
                    }
                    j++;
                }
                if (closed || partialLine) {
                    FLUSH_RUN();
                    [self mapFrom:i to:i + 2];
                    boldStart = [output length];
                    bold = YES;
                    i = runStart = i + 2;
                    continue;
                }
            } else if (i + 2 == end && partialLine) {
                // "**" at the very end of a streaming answer: probably an opening marker
                FLUSH_RUN();
                [self mapFrom:i to:i + 2];
                i = runStart = i + 2;
                continue;
            }
            // otherwise literal
        } else if (c == '*' && i + 1 == end && partialLine) {
            // a lone trailing * may be half of a ** (or closes an italic) that is still arriving
            FLUSH_RUN();
            [self mapFrom:i to:i + 1];
            i = runStart = i + 1;
            continue;
        } else if (c == '*' || c == '_') {
            if (italicMarker == c && SKAskCanCloseItalic(chars, i, start, end, c)) {
                FLUSH_RUN();
                [self mapFrom:i to:i + 1];
                [self addSpan:SKAskMarkdownSpanTypeItalic from:italicStart level:0];
                italicMarker = 0;
                i = runStart = i + 1;
                continue;
            } else if (italicMarker == 0 && i + 1 < end && SKAskIsSpace(chars[i + 1]) == NO && chars[i + 1] != c &&
                       (c == '*' || i == start || SKAskIsWordCharacter(chars[i - 1]) == NO)) {
                // opening marker: needs a closing marker later on the line
                NSUInteger j = i + 2;
                BOOL closed = NO;
                while (j < end) {
                    if (SKAskCanCloseItalic(chars, j, start, end, c)) {
                        closed = YES;
                        break;
                    }
                    j++;
                }
                if (closed || partialLine) {
                    FLUSH_RUN();
                    [self mapFrom:i to:i + 1];
                    italicStart = [output length];
                    italicMarker = c;
                    i = runStart = i + 1;
                    continue;
                }
            }
            // otherwise literal
        } else if (c == '[') {
            // [text](url): only the text is shown
            NSUInteger k = i + 1;
            while (k < end && chars[k] != ']' && chars[k] != '[')
                k++;
            if (k < end && chars[k] == ']' && k > i + 1 && k + 1 < end && chars[k + 1] == '(') {
                NSUInteger m = k + 2;
                while (m < end && chars[m] != ')' && SKAskIsSpace(chars[m]) == NO)
                    m++;
                BOOL closed = m < end && chars[m] == ')';
                if (closed || (partialLine && m == end)) {
                    FLUSH_RUN();
                    map[i] = [output length];
                    [self renderInlineFrom:i + 1 to:k partialLine:NO];
                    NSUInteger linkEnd = closed ? m + 1 : end;
                    [self mapFrom:k to:linkEnd];
                    i = runStart = linkEnd;
                    continue;
                }
            }
            // otherwise literal
        }

        i++;
    }
    FLUSH_RUN();
#undef FLUSH_RUN

    if (italicMarker)
        [self addSpan:SKAskMarkdownSpanTypeItalic from:italicStart level:0];
    if (bold)
        [self addSpan:SKAskMarkdownSpanTypeBold from:boldStart level:0];
}

// YES if chars[p..<end], the rest of the last line of a streaming answer, is
// so far only the beginning of a block marker ("-", "##", "12.", "``"), which
// would otherwise show as literal text until the rest of the marker arrives.
static BOOL SKAskIsPartialBlockMarker(const unichar *chars, NSUInteger p, NSUInteger end, BOOL inFence) {
    NSUInteger length = end - p;
    if (length == 0)
        return NO;
    NSUInteger i;
    if (length <= 2) {
        for (i = p; i < end && chars[i] == '`'; i++) {}
        if (i == end)
            return YES;
    }
    if (inFence)
        return NO;
    unichar c = chars[p];
    if (length == 1 && (c == '-' || c == '*' || c == '+'))
        return YES;
    if (c == '#') {
        for (i = p; i < end && chars[i] == '#'; i++) {}
        return i == end && length <= 6;
    }
    if (SKAskIsDigit(c)) {
        for (i = p; i < end && SKAskIsDigit(chars[i]); i++) {}
        if (i - p > 3)
            return NO;
        if (i < end && (chars[i] == '.' || chars[i] == ')'))
            i++;
        return i == end;
    }
    return NO;
}

// Renders one line, chars[start..<end], without its line break.
// Returns YES if the line is a code fence (```), so the caller can toggle fence state.
- (BOOL)renderLineFrom:(NSUInteger)start to:(NSUInteger)end inFence:(BOOL)inFence partialLine:(BOOL)partialLine {
    NSUInteger p = start;
    NSUInteger indent = 0;
    while (p < end && (chars[p] == ' ' || chars[p] == '\t')) {
        indent += chars[p] == '\t' ? 4 : 1;
        p++;
    }

    // code fence
    if (p + 3 <= end && chars[p] == '`' && chars[p + 1] == '`' && chars[p + 2] == '`') {
        [self mapFrom:start to:end];
        return YES;
    }

    if (partialLine && SKAskIsPartialBlockMarker(chars, p, end, inFence)) {
        [self mapFrom:start to:end];
        return NO;
    }

    if (inFence) {
        NSUInteger codeStart = [output length];
        [self appendCharactersFrom:start to:end];
        [self addSpan:SKAskMarkdownSpanTypeCode from:codeStart level:0];
        return NO;
    }

    // heading
    if (indent <= 3 && p < end && chars[p] == '#') {
        NSUInteger q = p;
        while (q < end && chars[q] == '#')
            q++;
        NSUInteger hashes = q - p;
        if (hashes <= 6 && q < end && chars[q] == ' ') {
            while (q < end && chars[q] == ' ')
                q++;
            [self mapFrom:start to:q];
            NSUInteger headingStart = [output length];
            [self renderInlineFrom:q to:end partialLine:partialLine];
            [self addSpan:SKAskMarkdownSpanTypeHeading from:headingStart level:hashes];
            return NO;
        }
    }

    // list items
    NSString *marker = nil;
    NSUInteger contentStart = p;
    if (p + 1 < end && (chars[p] == '-' || chars[p] == '*' || chars[p] == '+') && chars[p + 1] == ' ') {
        marker = @"\u2022\t";
        contentStart = p + 2;
    } else if (p < end && SKAskIsDigit(chars[p])) {
        NSUInteger q = p;
        while (q < end && SKAskIsDigit(chars[q]) && q - p < 9)
            q++;
        if (q + 1 < end && (chars[q] == '.' || chars[q] == ')') && chars[q + 1] == ' ') {
            marker = [NSString stringWithFormat:@"%@.\t", [NSString stringWithCharacters:chars + p length:q - p]];
            contentStart = q + 2;
        }
    }
    if (marker) {
        while (contentStart < end && chars[contentStart] == ' ')
            contentStart++;
        [self mapFrom:start to:contentStart];
        NSUInteger itemStart = [output length];
        [output appendString:marker];
        [self renderInlineFrom:contentStart to:end partialLine:partialLine];
        [self addSpan:SKAskMarkdownSpanTypeListItem from:itemStart level:MIN(indent / 2, (NSUInteger)SKAskMaxListLevel)];
        return NO;
    }

    // plain text
    [self renderInlineFrom:start to:end partialLine:partialLine];
    return NO;
}

- (instancetype)initWithMarkdown:(NSString *)markdown partial:(BOOL)partial {
    self = [super init];
    if (self) {
        NSString *source = markdown ?: @"";
        sourceLength = [source length];

        // keep the buffer alive until the end of this scope, chars points into it
        __attribute__((objc_precise_lifetime)) NSMutableData *charData = [NSMutableData dataWithLength:(sourceLength + 1) * sizeof(unichar)];
        [source getCharacters:(unichar *)[charData mutableBytes] range:NSMakeRange(0, sourceLength)];
        chars = (const unichar *)[charData bytes];

        mapData = [NSMutableData dataWithLength:(sourceLength + 1) * sizeof(NSUInteger)];
        map = (NSUInteger *)[mapData mutableBytes];
        NSUInteger i;
        for (i = 0; i <= sourceLength; i++)
            map[i] = SKAskMarkdownUnmapped;

        output = [[NSMutableString alloc] init];
        mutableSpans = [[NSMutableArray alloc] init];

        BOOL inFence = NO;
        NSUInteger lineStart = 0;
        while (YES) {
            NSUInteger lineEnd = lineStart;
            while (lineEnd < sourceLength && chars[lineEnd] != '\n')
                lineEnd++;
            BOOL lastLine = lineEnd >= sourceLength;
            NSUInteger contentEnd = lineEnd;
            if (contentEnd > lineStart && chars[contentEnd - 1] == '\r')
                contentEnd--;

            if ([self renderLineFrom:lineStart to:contentEnd inFence:inFence partialLine:partial && lastLine])
                inFence = NO == inFence;
            [self mapFrom:contentEnd to:lineEnd];

            if (lastLine)
                break;
            map[lineEnd] = [output length];
            [output appendString:@"\n"];
            lineStart = lineEnd + 1;
        }
        map[sourceLength] = [output length];

        // anything not mapped explicitly goes where the next character went
        i = sourceLength;
        while (i-- > 0) {
            if (map[i] == SKAskMarkdownUnmapped)
                map[i] = map[i + 1];
        }

        chars = NULL;
        string = [output copy];
        spans = [[mutableSpans sortedArrayUsingComparator:^NSComparisonResult(SKAskMarkdownSpan *span1, SKAskMarkdownSpan *span2){
            NSUInteger loc1 = [span1 range].location, loc2 = [span2 range].location;
            if (loc1 < loc2)
                return NSOrderedAscending;
            if (loc1 > loc2)
                return NSOrderedDescending;
            // outer (longer) span first
            NSUInteger len1 = [span1 range].length, len2 = [span2 range].length;
            if (len1 > len2)
                return NSOrderedAscending;
            if (len1 < len2)
                return NSOrderedDescending;
            return NSOrderedSame;
        }] copy];
        output = nil;
        mutableSpans = nil;
    }
    return self;
}

- (NSUInteger)renderedIndexForSourceIndex:(NSUInteger)sourceIndex {
    if (sourceIndex >= sourceLength)
        return map[sourceLength];
    return map[sourceIndex];
}

@end

#pragma mark -

@interface SKAskCitationMark ()
@property (nonatomic) NSUInteger sourceIndex;
@property (nonatomic) NSUInteger citationIndex;
@property (nonatomic) NSUInteger pageIndex;
@property (nonatomic) NSRange pageRange;
@end

@implementation SKAskCitationMark

@synthesize sourceIndex, citationIndex, pageIndex, pageRange;

- (instancetype)initWithSourceIndex:(NSUInteger)aSourceIndex citationIndex:(NSUInteger)aCitationIndex pageIndex:(NSUInteger)aPageIndex pageRange:(NSRange)aPageRange {
    self = [super init];
    if (self) {
        sourceIndex = aSourceIndex;
        citationIndex = aCitationIndex;
        pageIndex = aPageIndex;
        pageRange = aPageRange;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ at %lu: citation %lu, page %lu>", NSStringFromClass([self class]), (unsigned long)sourceIndex, (unsigned long)citationIndex, (unsigned long)pageIndex];
}

+ (NSArray<SKAskCitationMark *> *)marksForText:(NSString *)text answerRanges:(NSArray<NSValue *> *)answerRanges pageIndexes:(NSArray<NSNumber *> *)pageIndexes pageRanges:(NSArray<NSValue *> *)pageRanges {
    NSUInteger length = [text length];
    NSUInteger count = MIN(MIN([answerRanges count], [pageIndexes count]), [pageRanges count]);
    NSMutableArray<SKAskCitationMark *> *marks = [NSMutableArray array];
    SKAskCitationMark *last = nil;
    NSUInteger i;

    for (i = 0; i < count; i++) {
        NSRange range = [[answerRanges objectAtIndex:i] rangeValue];
        NSUInteger page = [[pageIndexes objectAtIndex:i] unsignedIntegerValue];
        NSRange pageRange = [[pageRanges objectAtIndex:i] rangeValue];
        NSUInteger start, anchor;

        if (range.location >= length) {
            start = anchor = length;
        } else {
            start = range.location;
            anchor = range.length > length - range.location ? length : NSMaxRange(range);
        }
        while (anchor > start && SKAskIsSpace([text characterAtIndex:anchor - 1]))
            anchor--;

        if (last && [last pageIndex] == page && (NSEqualRanges([last pageRange], pageRange) || [last sourceIndex] == anchor)) {
            if (anchor > [last sourceIndex])
                [last setSourceIndex:anchor];
            continue;
        }

        last = [[SKAskCitationMark alloc] initWithSourceIndex:anchor citationIndex:i pageIndex:page pageRange:pageRange];
        [marks addObject:last];
    }

    return [marks sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(SKAskCitationMark *mark1, SKAskCitationMark *mark2){
        if ([mark1 sourceIndex] < [mark2 sourceIndex])
            return NSOrderedAscending;
        if ([mark1 sourceIndex] > [mark2 sourceIndex])
            return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

@end
