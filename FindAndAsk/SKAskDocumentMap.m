//
//  SKAskDocumentMap.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskDocumentMap.h"

const NSUInteger SKAskMaximumMapOutlineEntries = 300;
const NSUInteger SKAskMaximumMapOutlineDepth = 4;
const NSUInteger SKAskMaximumMapLength = 7500;

@implementation SKAskOutlineEntry

@synthesize identifier = _identifier, title = _title, depth = _depth, firstPageIndex = _firstPageIndex, lastPageIndex = _lastPageIndex;

- (instancetype)initWithIdentifier:(NSString *)identifier title:(NSString *)title depth:(NSUInteger)depth firstPageIndex:(NSUInteger)firstPageIndex lastPageIndex:(NSUInteger)lastPageIndex {
    self = [super init];
    if (self) {
        _identifier = [identifier copy];
        _title = [title copy] ?: @"";
        _depth = depth;
        _firstPageIndex = firstPageIndex;
        _lastPageIndex = MAX(lastPageIndex, firstPageIndex);
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %@ depth %lu pages %lu-%lu>", [self class], _identifier, (unsigned long)_depth, (unsigned long)_firstPageIndex, (unsigned long)_lastPageIndex];
}

@end

// Titles go into the map on one line.
static NSString *SKAskOneLine(NSString *string) {
    NSArray *parts = [string componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray *words = [NSMutableArray array];
    for (NSString *part in parts) {
        if ([part length] > 0)
            [words addObject:part];
    }
    NSString *line = [words componentsJoinedByString:@" "];
    if ([line length] > 160)
        line = [[line substringToIndex:[line rangeOfComposedCharacterSequenceAtIndex:157].location] stringByAppendingString:@"…"];
    return line;
}

@implementation SKAskDocumentMap {
    NSArray<NSString *> *_labels;
    NSDictionary<NSString *, SKAskOutlineEntry *> *_entriesByIdentifier;
}

@synthesize pageCount = _pageCount, outlineEntries = _outlineEntries;

// The page of a node, or of its first descendant with one.
static NSUInteger SKAskNodePage(NSDictionary *node, NSUInteger pageCount) {
    id page = [node isKindOfClass:[NSDictionary class]] ? [node objectForKey:@"page"] : nil;
    if ([page respondsToSelector:@selector(unsignedIntegerValue)] && [page unsignedIntegerValue] < pageCount)
        return [page unsignedIntegerValue];
    id children = [node isKindOfClass:[NSDictionary class]] ? [node objectForKey:@"children"] : nil;
    if ([children isKindOfClass:[NSArray class]]) {
        for (NSDictionary *child in children) {
            NSUInteger childPage = SKAskNodePage(child, pageCount);
            if (childPage != NSNotFound)
                return childPage;
        }
    }
    return NSNotFound;
}

- (void)addNodes:(NSArray *)nodes prefix:(NSString *)prefix depth:(NSUInteger)depth to:(NSMutableArray *)flat pages:(NSMutableArray *)pages {
    NSUInteger number = 0;
    if (depth > 64)
        return; // a cycle or an absurd outline
    for (NSDictionary *node in nodes) {
        if ([node isKindOfClass:[NSDictionary class]] == NO)
            continue;
        NSUInteger page = SKAskNodePage(node, _pageCount);
        if (page == NSNotFound)
            continue;
        number++;
        NSString *identifier = [prefix length] > 0 ? [NSString stringWithFormat:@"%@.%lu", prefix, (unsigned long)number] : [NSString stringWithFormat:@"s%lu", (unsigned long)number];
        id title = [node objectForKey:@"title"];
        [flat addObject:@[identifier, [title isKindOfClass:[NSString class]] ? SKAskOneLine(title) : @"", [NSNumber numberWithUnsignedInteger:depth]]];
        [pages addObject:[NSNumber numberWithUnsignedInteger:page]];
        id children = [node objectForKey:@"children"];
        if ([children isKindOfClass:[NSArray class]])
            [self addNodes:children prefix:identifier depth:depth + 1 to:flat pages:pages];
    }
}

- (instancetype)initWithPageCount:(NSUInteger)pageCount pageLabels:(NSArray<NSString *> *)pageLabels outline:(NSArray<NSDictionary *> *)outline {
    self = [super init];
    if (self) {
        _pageCount = pageCount;
        _labels = [pageLabels copy] ?: @[];
        NSMutableArray *flat = [NSMutableArray array], *pages = [NSMutableArray array];
        if ([outline isKindOfClass:[NSArray class]])
            [self addNodes:outline prefix:@"" depth:1 to:flat pages:pages];
        NSMutableArray *entries = [NSMutableArray arrayWithCapacity:[flat count]];
        NSMutableDictionary *byIdentifier = [NSMutableDictionary dictionary];
        NSUInteger i, j, n = [flat count];
        for (i = 0; i < n; i++) {
            NSUInteger depth = [[[flat objectAtIndex:i] objectAtIndex:2] unsignedIntegerValue];
            NSUInteger first = [[pages objectAtIndex:i] unsignedIntegerValue];
            // a section runs to the page before the next entry at its level or above
            NSUInteger last = pageCount > 0 ? pageCount - 1 : 0;
            for (j = i + 1; j < n; j++) {
                if ([[[flat objectAtIndex:j] objectAtIndex:2] unsignedIntegerValue] <= depth) {
                    NSUInteger next = [[pages objectAtIndex:j] unsignedIntegerValue];
                    last = next > first ? next - 1 : first;
                    break;
                }
            }
            SKAskOutlineEntry *entry = [[SKAskOutlineEntry alloc] initWithIdentifier:[[flat objectAtIndex:i] objectAtIndex:0] title:[[flat objectAtIndex:i] objectAtIndex:1] depth:depth firstPageIndex:first lastPageIndex:last];
            [entries addObject:entry];
            [byIdentifier setObject:entry forKey:[[entry identifier] lowercaseString]];
        }
        _outlineEntries = entries;
        _entriesByIdentifier = byIdentifier;
    }
    return self;
}

- (BOOL)hasOutline {
    return [_outlineEntries count] > 0;
}

- (SKAskOutlineEntry *)entryWithIdentifier:(NSString *)identifier {
    NSString *key = [[identifier stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    if ([key length] > 0 && [key characterAtIndex:0] != 's')
        key = [@"s" stringByAppendingString:key]; // "2.3" for "s2.3"
    return key ? [_entriesByIdentifier objectForKey:key] : nil;
}

- (NSString *)labelForPageIndex:(NSUInteger)pageIndex {
    NSString *label = pageIndex < [_labels count] ? [_labels objectAtIndex:pageIndex] : nil;
    if ([label isKindOfClass:[NSString class]] && [label length] > 0)
        return label;
    return [NSString stringWithFormat:@"%lu", (unsigned long)(pageIndex + 1)];
}

- (BOOL)labelDiffersAtPageIndex:(NSUInteger)pageIndex {
    return [[self labelForPageIndex:pageIndex] isEqualToString:[NSString stringWithFormat:@"%lu", (unsigned long)(pageIndex + 1)]] == NO;
}

- (NSString *)describePageIndex:(NSUInteger)pageIndex {
    NSString *position = [NSString stringWithFormat:@"%lu", (unsigned long)(pageIndex + 1)];
    if ([self labelDiffersAtPageIndex:pageIndex])
        return [NSString stringWithFormat:@"%@ (printed %@)", position, [self labelForPageIndex:pageIndex]];
    return position;
}

// Runs of pages whose printed labels differ from their positions, at most
// a few lines: "pages 1-11 are printed i to xi".
- (NSArray<NSString *> *)labelLines {
    NSMutableArray *lines = [NSMutableArray array];
    NSUInteger i = 0;
    while (i < _pageCount) {
        if ([self labelDiffersAtPageIndex:i] == NO) {
            i++;
            continue;
        }
        NSUInteger start = i;
        NSInteger offset = [[self labelForPageIndex:i] integerValue] - (NSInteger)i;
        BOOL numeric = [[self labelForPageIndex:i] rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
        i++;
        // extend while the labels keep a constant offset (numeric) or stay non-numeric and different
        while (i < _pageCount && [self labelDiffersAtPageIndex:i]) {
            NSString *label = [self labelForPageIndex:i];
            BOOL labelNumeric = [label rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
            if (labelNumeric != numeric || (numeric && [label integerValue] - (NSInteger)i != offset))
                break;
            i++;
        }
        if (start == i - 1)
            [lines addObject:[NSString stringWithFormat:@"page %lu is printed %@", (unsigned long)(start + 1), [self labelForPageIndex:start]]];
        else
            [lines addObject:[NSString stringWithFormat:@"pages %lu-%lu are printed %@ to %@", (unsigned long)(start + 1), (unsigned long)i, [self labelForPageIndex:start], [self labelForPageIndex:i - 1]]];
        if ([lines count] >= 12) {
            if (i < _pageCount)
                [lines addObject:@"(more pages have printed numbers that differ; the tools always use positions)"];
            break;
        }
    }
    return lines;
}

- (NSString *)textWithReaderPageIndex:(NSUInteger)readerPageIndex {
    NSMutableString *text = [NSMutableString stringWithString:@"<document_map>\n"];
    [text appendFormat:@"The document has %lu page%@. Page numbers here and in the tools are positions in the file, 1 to %lu.\n", (unsigned long)_pageCount, _pageCount == 1 ? @"" : @"s", (unsigned long)_pageCount];
    NSArray *labelLines = [self labelLines];
    if ([labelLines count] > 0)
        [text appendFormat:@"The reader sees printed page numbers that differ: %@.\n", [labelLines componentsJoinedByString:@"; "]];
    if (readerPageIndex < _pageCount)
        [text appendFormat:@"The reader is on page %@.\n", [self describePageIndex:readerPageIndex]];
    if ([_outlineEntries count] == 0) {
        [text appendString:@"The document has no outline (table of contents), so read_section is not available.\n"];
    } else {
        [text appendString:@"Outline (section id, title, pages):\n"];
        NSUInteger listed = 0, skipped = 0;
        NSString *closing = @"</document_map>";
        for (SKAskOutlineEntry *entry in _outlineEntries) {
            if ([entry depth] > SKAskMaximumMapOutlineDepth) {
                skipped++;
                continue;
            }
            NSString *pages = [entry firstPageIndex] == [entry lastPageIndex] ? [NSString stringWithFormat:@"p. %lu", (unsigned long)([entry firstPageIndex] + 1)] : [NSString stringWithFormat:@"pp. %lu-%lu", (unsigned long)([entry firstPageIndex] + 1), (unsigned long)([entry lastPageIndex] + 1)];
            NSString *indent = [@"" stringByPaddingToLength:2 * ([entry depth] - 1) withString:@" " startingAtIndex:0];
            NSString *line = [NSString stringWithFormat:@"%@%@ %@, %@\n", indent, [entry identifier], [entry title], pages];
            if (listed >= SKAskMaximumMapOutlineEntries || [text length] + [line length] + [closing length] + 200 > SKAskMaximumMapLength) {
                skipped++;
                continue;
            }
            [text appendString:line];
            listed++;
        }
        if (skipped > 0)
            [text appendFormat:@"(outline cut: %lu more entries not listed; read_pages reads any page)\n", (unsigned long)skipped];
    }
    [text appendString:@"</document_map>"];
    return text;
}

@end
