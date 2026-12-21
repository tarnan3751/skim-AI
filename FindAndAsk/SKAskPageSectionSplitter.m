//
//  SKAskPageSectionSplitter.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskPageSectionSplitter.h"

const NSUInteger SKAskMaximumWorkPagesPerAnswer = 4;

// A "<..." longer than this without becoming a tag is text. Real tags are a
// title and maybe an attribute or two.
static const NSUInteger SKAskMaximumTagLength = 600;

typedef NS_ENUM(NSInteger, SKAskTagKind) {
    SKAskTagPartial,       // could still become a tag
    SKAskTagNone,          // not a tag
    SKAskTagOpen,          // <skim_page ...>
    SKAskTagSelfClosing,   // <skim_page .../>
    SKAskTagClose          // </skim_page>
};

typedef struct {
    NSUInteger rawStart;
    NSUInteger visibleStart;
    NSUInteger length;
} SKAskVisibleRun;

static BOOL SKAskIsSpace(unichar c) {
    return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == 0x00A0 || c == 0x2028 || c == 0x2029;
}

static unichar SKAskLower(unichar c) {
    return (c >= 'A' && c <= 'Z') ? (unichar)(c + ('a' - 'A')) : c;
}

// Classifies raw[start, end) which begins with '<'. `attributesRange`
// receives the attribute text of an open tag.
static SKAskTagKind SKAskClassifyTag(NSString *raw, NSUInteger start, NSUInteger end, NSRange *attributesRange) {
    static const char *name = "skim_page";
    NSUInteger nameLength = strlen(name), i = start + 1, k;
    BOOL closing = NO;
    if (end - start > SKAskMaximumTagLength)
        return SKAskTagNone;
    while (i < end && SKAskIsSpace([raw characterAtIndex:i]))
        i++;
    if (i < end && [raw characterAtIndex:i] == '/') {
        closing = YES;
        i++;
        while (i < end && SKAskIsSpace([raw characterAtIndex:i]))
            i++;
    }
    for (k = 0; k < nameLength; k++, i++) {
        if (i >= end)
            return SKAskTagPartial;
        if (SKAskLower([raw characterAtIndex:i]) != (unichar)name[k])
            return SKAskTagNone;
    }
    if (i >= end)
        return SKAskTagPartial;
    unichar c = [raw characterAtIndex:i];
    if (closing) {
        while (i < end && SKAskIsSpace([raw characterAtIndex:i]))
            i++;
        if (i >= end)
            return SKAskTagPartial;
        return [raw characterAtIndex:i] == '>' ? SKAskTagClose : SKAskTagNone;
    }
    if (SKAskIsSpace(c) == NO && c != '>' && c != '/')
        return SKAskTagNone; // <skim_pages, <skim_page2
    NSUInteger attributesStart = i;
    unichar quote = 0;
    for (; i < end; i++) {
        c = [raw characterAtIndex:i];
        if (quote) {
            if (c == quote)
                quote = 0;
        } else if (c == '"' || c == '\'') {
            quote = c;
        } else if (c == '>') {
            NSUInteger attributesEnd = i;
            BOOL selfClosing = NO;
            NSUInteger j = i;
            while (j > attributesStart && SKAskIsSpace([raw characterAtIndex:j - 1]))
                j--;
            if (j > attributesStart && [raw characterAtIndex:j - 1] == '/') {
                selfClosing = YES;
                attributesEnd = j - 1;
            }
            if (attributesRange)
                *attributesRange = NSMakeRange(attributesStart, attributesEnd - attributesStart);
            return selfClosing ? SKAskTagSelfClosing : SKAskTagOpen;
        }
    }
    return SKAskTagPartial;
}

static NSString *SKAskDecodeEntities(NSString *string) {
    if ([string rangeOfString:@"&"].location == NSNotFound)
        return string;
    NSMutableString *result = [NSMutableString string];
    NSScanner *scanner = [NSScanner scannerWithString:string];
    [scanner setCharactersToBeSkipped:nil];
    while ([scanner isAtEnd] == NO) {
        NSString *chunk = nil;
        if ([scanner scanUpToString:@"&" intoString:&chunk])
            [result appendString:chunk];
        if ([scanner isAtEnd])
            break;
        NSUInteger location = [scanner scanLocation];
        NSRange semicolon = [string rangeOfString:@";" options:0 range:NSMakeRange(location, MIN((NSUInteger)10, [string length] - location))];
        NSString *entity = semicolon.location != NSNotFound ? [string substringWithRange:NSMakeRange(location + 1, semicolon.location - location - 1)] : nil;
        NSString *replacement = nil;
        if ([entity isEqualToString:@"amp"]) replacement = @"&";
        else if ([entity isEqualToString:@"lt"]) replacement = @"<";
        else if ([entity isEqualToString:@"gt"]) replacement = @">";
        else if ([entity isEqualToString:@"quot"]) replacement = @"\"";
        else if ([entity isEqualToString:@"apos"]) replacement = @"'";
        else if ([entity hasPrefix:@"#"] && [entity length] > 1) {
            unsigned int value = 0;
            BOOL ok;
            if ([entity hasPrefix:@"#x"] || [entity hasPrefix:@"#X"])
                ok = [[NSScanner scannerWithString:[entity substringFromIndex:2]] scanHexInt:&value];
            else {
                int decimal = 0;
                ok = [[NSScanner scannerWithString:[entity substringFromIndex:1]] scanInt:&decimal] && decimal > 0;
                value = (unsigned int)decimal;
            }
            if (ok && value > 0 && value <= 0x10FFFF && (value < 0xD800 || value > 0xDFFF)) {
                UTF32Char scalar = value;
                replacement = [[NSString alloc] initWithBytes:&scalar length:4 encoding:NSUTF32LittleEndianStringEncoding];
            }
        }
        if (replacement) {
            [result appendString:replacement];
            [scanner setScanLocation:semicolon.location + 1];
        } else {
            [result appendString:@"&"];
            [scanner setScanLocation:location + 1];
        }
    }
    return result;
}

// The title attribute of an open tag's attribute text, or nil.
static NSString *SKAskTitleFromAttributes(NSString *attributes) {
    NSUInteger length = [attributes length], i = 0;
    while (i < length) {
        while (i < length && (SKAskIsSpace([attributes characterAtIndex:i]) || [attributes characterAtIndex:i] == '/'))
            i++;
        NSUInteger nameStart = i;
        while (i < length && SKAskIsSpace([attributes characterAtIndex:i]) == NO && [attributes characterAtIndex:i] != '=')
            i++;
        NSString *attributeName = [[attributes substringWithRange:NSMakeRange(nameStart, i - nameStart)] lowercaseString];
        while (i < length && SKAskIsSpace([attributes characterAtIndex:i]))
            i++;
        NSString *value = nil;
        if (i < length && [attributes characterAtIndex:i] == '=') {
            i++;
            while (i < length && SKAskIsSpace([attributes characterAtIndex:i]))
                i++;
            if (i < length && ([attributes characterAtIndex:i] == '"' || [attributes characterAtIndex:i] == '\'')) {
                unichar quote = [attributes characterAtIndex:i++];
                NSUInteger valueStart = i;
                while (i < length && [attributes characterAtIndex:i] != quote)
                    i++;
                value = [attributes substringWithRange:NSMakeRange(valueStart, i - valueStart)];
                if (i < length)
                    i++;
            } else {
                NSUInteger valueStart = i;
                while (i < length && SKAskIsSpace([attributes characterAtIndex:i]) == NO)
                    i++;
                value = [attributes substringWithRange:NSMakeRange(valueStart, i - valueStart)];
            }
        }
        if ([attributeName isEqualToString:@"title"] && value) {
            NSString *title = [SKAskDecodeEntities(value) stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            return [title length] > 0 ? title : nil;
        }
        if (i == nameStart && [attributeName length] == 0)
            i++; // no progress: skip a stray character
    }
    return nil;
}

@implementation SKAskPageSection

@synthesize title = _title, content = _content, rawRange = _rawRange;

- (instancetype)initWithTitle:(NSString *)title content:(NSString *)content rawRange:(NSRange)rawRange {
    self = [super init];
    if (self) {
        _title = [title copy];
        _content = [content copy] ?: @"";
        _rawRange = rawRange;
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p: title %lu chars, content %lu chars, raw {%lu, %lu}>", [self class], (void *)self, (unsigned long)[_title length], (unsigned long)[_content length], (unsigned long)_rawRange.location, (unsigned long)_rawRange.length];
}

@end

@implementation SKAskPageSectionSplitter {
    NSMutableString *_raw;
    NSMutableString *_visible;
    NSMutableData *_runs;           // SKAskVisibleRun, increasing in both coordinates
    NSUInteger _cursor;             // next raw index to look at
    BOOL _finished;

    // outside a section
    NSUInteger _pendingStart;       // a held-back '<', or NSNotFound
    BOOL _afterHidden;              // hidden text was decided after the last visible text
    // Whitespace is never the end of the visible text: it is held back until
    // visible text follows it, so nothing trailing appears and later
    // vanishes. _held is a run before any hidden text, _heldAfter a run
    // after it (raw ranges; start NSNotFound when none).
    NSRange _held;
    NSRange _heldAfter;

    // inside a section
    BOOL _inSection;
    NSUInteger _sectionStart;       // the open tag's '<'
    NSUInteger _contentStart;
    NSString *_sectionTitle;
    NSUInteger _closeStart;         // a '<' inside the section that may start the close tag, or NSNotFound

    NSMutableArray<SKAskPageSection *> *_sections;
    NSMutableArray<SKAskPageSection *> *_allSections;
}

@synthesize inSection = _inSection;

- (instancetype)init {
    self = [super init];
    if (self) {
        _raw = [[NSMutableString alloc] init];
        _visible = [[NSMutableString alloc] init];
        _runs = [[NSMutableData alloc] init];
        _pendingStart = NSNotFound;
        _held = NSMakeRange(NSNotFound, 0);
        _heldAfter = NSMakeRange(NSNotFound, 0);
        _closeStart = NSNotFound;
        _sections = [[NSMutableArray alloc] init];
        _allSections = [[NSMutableArray alloc] init];
    }
    return self;
}

+ (instancetype)splitterForString:(NSString *)string {
    SKAskPageSectionSplitter *splitter = [[self alloc] init];
    [splitter appendString:string ?: @""];
    [splitter finishTruncated:NO];
    return splitter;
}

- (NSString *)rawText { return [_raw copy]; }
- (NSString *)visibleText { return [_visible copy]; }
- (NSArray<SKAskPageSection *> *)sections { return [_sections copy]; }
- (NSArray<SKAskPageSection *> *)allSections { return [_allSections copy]; }

- (NSUInteger)hiddenLength {
    NSUInteger undecided = 0;
    if (_inSection)
        undecided = _cursor - _sectionStart;
    else if (_held.location != NSNotFound)
        undecided = _cursor - _held.location;
    else if (_heldAfter.location != NSNotFound)
        undecided = _cursor - _heldAfter.location;
    else if (_pendingStart != NSNotFound)
        undecided = _cursor - _pendingStart;
    NSUInteger decided = _cursor - undecided;
    return decided > [_visible length] ? decided - [_visible length] : 0;
}

#pragma mark Emitting

- (void)emitRawRange:(NSRange)range {
    if (range.length == 0)
        return;
    NSUInteger visibleStart = [_visible length];
    [_visible appendString:[_raw substringWithRange:range]];
    SKAskVisibleRun *runs = (SKAskVisibleRun *)[_runs mutableBytes];
    NSUInteger count = [_runs length] / sizeof(SKAskVisibleRun);
    if (count > 0 && runs[count - 1].rawStart + runs[count - 1].length == range.location && runs[count - 1].visibleStart + runs[count - 1].length == visibleStart) {
        runs[count - 1].length += range.length;
    } else {
        SKAskVisibleRun run = {range.location, visibleStart, range.length};
        [_runs appendBytes:&run length:sizeof(run)];
    }
}

// Visible text starts at raw index `range.location`: first the whitespace
// held before it, if it is needed, then the text.
- (void)emitVisibleRange:(NSRange)range {
    NSRange separator = NSMakeRange(NSNotFound, 0);
    if (_afterHidden) {
        // close the hole: one run of whitespace, the one before the hidden
        // text if there was one, and none at the very start of the reply
        if ([_visible length] > 0)
            separator = _held.location != NSNotFound ? _held : _heldAfter;
    } else {
        separator = _held;
    }
    if (separator.location != NSNotFound)
        [self emitRawRange:separator];
    _held = NSMakeRange(NSNotFound, 0);
    _heldAfter = NSMakeRange(NSNotFound, 0);
    _afterHidden = NO;
    [self emitRawRange:range];
}

// Whitespace at raw index `index`, held back.
- (void)holdSpaceAtIndex:(NSUInteger)index {
    NSRange *run = _afterHidden ? &_heldAfter : &_held;
    if (run->location == NSNotFound || NSMaxRange(*run) != index)
        *run = NSMakeRange(index, 1);
    else
        run->length++;
}

- (void)didHideText {
    _afterHidden = YES;
    // whitespace between two hidden things is dropped; the run before the
    // first one is kept as the candidate separator
    _heldAfter = NSMakeRange(NSNotFound, 0);
}

#pragma mark Sections

- (void)closeSectionWithContentEnd:(NSUInteger)contentEnd rawEnd:(NSUInteger)rawEnd {
    NSString *content = contentEnd > _contentStart ? [_raw substringWithRange:NSMakeRange(_contentStart, contentEnd - _contentStart)] : @"";
    SKAskPageSection *section = [[SKAskPageSection alloc] initWithTitle:_sectionTitle content:content rawRange:NSMakeRange(_sectionStart, rawEnd - _sectionStart)];
    [_allSections addObject:section];
    if ([[content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0 && [_sections count] < SKAskMaximumWorkPagesPerAnswer)
        [_sections addObject:section];
    _inSection = NO;
    _closeStart = NSNotFound;
    _sectionTitle = nil;
    [self didHideText];
}

#pragma mark Scanning

- (void)scan {
    NSUInteger length = [_raw length];
    while (_cursor < length) {
        unichar c = [_raw characterAtIndex:_cursor];
        if (_inSection) {
            if (_closeStart == NSNotFound) {
                if (c == '<')
                    _closeStart = _cursor;
                _cursor++;
                if (_closeStart == NSNotFound)
                    continue;
            } else {
                _cursor++;
            }
            SKAskTagKind kind = SKAskClassifyTag(_raw, _closeStart, _cursor, NULL);
            if (kind == SKAskTagClose) {
                [self closeSectionWithContentEnd:_closeStart rawEnd:_cursor];
            } else if (kind != SKAskTagPartial) {
                // not the close tag (a nested open tag is just text of this page)
                _cursor = _closeStart + 1;
                _closeStart = NSNotFound;
            }
            continue;
        }

        if (_pendingStart == NSNotFound) {
            if (c == '<') {
                _pendingStart = _cursor;
                _cursor++;
            } else if (SKAskIsSpace(c)) {
                [self holdSpaceAtIndex:_cursor];
                _cursor++;
                continue;
            } else {
                // a run of ordinary text up to the next '<', without its
                // trailing whitespace, which is held
                NSUInteger end = _cursor + 1, last = _cursor;
                while (end < length && [_raw characterAtIndex:end] != '<') {
                    if (SKAskIsSpace([_raw characterAtIndex:end]) == NO)
                        last = end;
                    end++;
                }
                [self emitVisibleRange:NSMakeRange(_cursor, last + 1 - _cursor)];
                _cursor = last + 1;
                continue;
            }
        } else {
            _cursor++;
        }
        NSRange attributes = NSMakeRange(NSNotFound, 0);
        SKAskTagKind kind = SKAskClassifyTag(_raw, _pendingStart, _cursor, &attributes);
        if (kind == SKAskTagPartial)
            continue;
        NSUInteger tagStart = _pendingStart;
        _pendingStart = NSNotFound;
        if (kind == SKAskTagNone) {
            // the '<' is text; look at what followed it again
            [self emitVisibleRange:NSMakeRange(tagStart, 1)];
            _cursor = tagStart + 1;
        } else if (kind == SKAskTagClose) {
            // a close tag outside any section: dropped
            [self didHideText];
        } else {
            _inSection = YES;
            _sectionStart = tagStart;
            _contentStart = _cursor;
            _sectionTitle = attributes.location != NSNotFound ? SKAskTitleFromAttributes([_raw substringWithRange:attributes]) : nil;
            _closeStart = NSNotFound;
            if (kind == SKAskTagSelfClosing)
                [self closeSectionWithContentEnd:_cursor rawEnd:_cursor];
        }
    }
}

- (void)appendString:(NSString *)string {
    if (_finished || [string length] == 0)
        return;
    [_raw appendString:string];
    [self scan];
}

- (void)finishTruncated:(BOOL)truncated {
    if (_finished)
        return;
    if (_inSection) {
        if (truncated) {
            _inSection = NO;
            _closeStart = NSNotFound;
            _sectionTitle = nil;
            [self didHideText];
        } else {
            [self closeSectionWithContentEnd:[_raw length] rawEnd:[_raw length]];
        }
    } else if (_pendingStart != NSNotFound) {
        // the end came before it became a tag: it was text
        [self emitVisibleRange:NSMakeRange(_pendingStart, [_raw length] - _pendingStart)];
        _pendingStart = NSNotFound;
    }
    // whitespace at the end of the reply, before or after a final section, is not shown
    _held = NSMakeRange(NSNotFound, 0);
    _heldAfter = NSMakeRange(NSNotFound, 0);
    _cursor = [_raw length];
    _finished = YES;
}

#pragma mark Mapping

- (NSUInteger)visibleOffsetForRawOffset:(NSUInteger)rawOffset {
    const SKAskVisibleRun *runs = (const SKAskVisibleRun *)[_runs bytes];
    NSUInteger count = [_runs length] / sizeof(SKAskVisibleRun), low = 0, high = count;
    // last run with rawStart <= rawOffset
    while (low < high) {
        NSUInteger mid = (low + high) / 2;
        if (runs[mid].rawStart <= rawOffset)
            low = mid + 1;
        else
            high = mid;
    }
    if (low == 0)
        return 0;
    const SKAskVisibleRun *run = &runs[low - 1];
    if (rawOffset < run->rawStart + run->length)
        return run->visibleStart + (rawOffset - run->rawStart);
    return run->visibleStart + run->length;
}

- (NSRange)visibleRangeForRawRange:(NSRange)rawRange {
    NSUInteger start = [self visibleOffsetForRawOffset:rawRange.location];
    NSUInteger end = [self visibleOffsetForRawOffset:NSMaxRange(rawRange)];
    if (end < start)
        end = start;
    return NSMakeRange(start, end - start);
}

#pragma mark Whole strings

// Text that follows a removed section: its leading whitespace is dropped
// when the text so far already ends in whitespace (or is empty), as in the
// visible text.
static NSString *SKAskTextAfterRemoval(NSString *text, NSString *soFar, BOOL afterRemoval) {
    if (afterRemoval == NO || ([soFar length] > 0 && SKAskIsSpace([soFar characterAtIndex:[soFar length] - 1]) == NO))
        return text;
    NSUInteger skip = 0;
    while (skip < [text length] && SKAskIsSpace([text characterAtIndex:skip]))
        skip++;
    return [text substringFromIndex:skip];
}

+ (NSString *)stringByRemovingSectionsFromString:(NSString *)string keepingLast:(NSUInteger)keepCount {
    SKAskPageSectionSplitter *splitter = [self splitterForString:string];
    NSArray<SKAskPageSection *> *all = [splitter allSections];
    NSUInteger total = [all count];
    // an unclosed section at the end (finished, not truncated) is in allSections too
    NSUInteger keepFrom = total > keepCount ? total - keepCount : 0;
    NSMutableString *result = [NSMutableString string];
    NSUInteger position = 0, i;
    BOOL afterRemoval = NO;
    for (i = 0; i < total; i++) {
        NSRange range = [[all objectAtIndex:i] rawRange];
        if (i >= keepFrom)
            continue;
        [result appendString:SKAskTextAfterRemoval([string substringWithRange:NSMakeRange(position, range.location - position)], result, afterRemoval)];
        position = NSMaxRange(range);
        afterRemoval = YES;
    }
    [result appendString:SKAskTextAfterRemoval([string substringFromIndex:position], result, afterRemoval)];
    return result;
}

+ (NSUInteger)numberOfSectionsInString:(NSString *)string {
    if ([string rangeOfString:@"skim_page" options:NSCaseInsensitiveSearch].location == NSNotFound)
        return 0;
    return [[[self splitterForString:string] allSections] count];
}

@end
