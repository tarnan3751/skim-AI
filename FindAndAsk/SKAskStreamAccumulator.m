//
//  SKAskStreamAccumulator.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskStreamAccumulator.h"
#import "SKAskAnswer.h"
#import "SKAskChunk.h"
#import "SKAskCitationMapper.h"
#import "SKAskErrors.h"
#import "SKAskPageSectionSplitter.h"
#import "SKAskWorkPage.h"

/// One content block of the streamed message.
@interface SKAskStreamBlock : NSObject
@property (nonatomic, copy) NSString *type;
@property (nonatomic) NSUInteger start;   // text blocks: location in the answer text
@property (nonatomic) NSUInteger length;  // text blocks: length in the answer text
@property (nonatomic, strong) NSMutableArray<SKAskCitation *> *citations; // answerRange not yet meaningful
@property (nonatomic) BOOL closed;
@end

@implementation SKAskStreamBlock
@synthesize type = _type, start = _start, length = _length, citations = _citations, closed = _closed;
- (instancetype)init {
    self = [super init];
    if (self)
        _citations = [[NSMutableArray alloc] init];
    return self;
}
@end

static id SKAskObjectOfClass(id object, Class aClass) {
    return [object isKindOfClass:aClass] ? object : nil;
}

@implementation SKAskStreamAccumulator {
    NSArray<SKAskChunk *> *_documentChunks;
    NSMutableString *_mutableText;      // the reply as written (raw); block ranges are in this
    SKAskPageSectionSplitter *_splitter; // when splitting work pages: visible text and sections
    BOOL _textAppended;
    NSMutableDictionary<NSNumber *, SKAskStreamBlock *> *_blocksByIndex;
    NSMutableArray<SKAskStreamBlock *> *_textBlocks; // in text order
    NSString *_stopReason;
    NSMutableDictionary<NSString *, NSNumber *> *_usage;
    NSString *_refusalExplanation;
    NSError *_streamError;
    BOOL _finished;

    // The assistant turn as received, for replaying it in the next round of
    // a tool loop: each content block's start object with its deltas applied.
    NSMutableDictionary<NSNumber *, NSMutableDictionary *> *_replayBlocks;
    NSMutableDictionary<NSNumber *, NSMutableString *> *_partialJSON;
    NSMutableArray<NSDictionary *> *_completedToolUses;
    BOOL _hasToolUse;
    NSArray *_searchResultSources;
}

@synthesize finished = _finished, stopReason = _stopReason, streamError = _streamError, imagePageIndexes = _imagePageIndexes, imagePageLabels = _imagePageLabels, splitsWorkPages = _splitsWorkPages, workPages = _workPages, hasToolUse = _hasToolUse, searchResultSources = _searchResultSources;

- (instancetype)initWithDocumentChunks:(NSArray<SKAskChunk *> *)documentChunks {
    self = [super init];
    if (self) {
        _documentChunks = [documentChunks copy] ?: @[];
        _mutableText = [[NSMutableString alloc] init];
        _blocksByIndex = [[NSMutableDictionary alloc] init];
        _replayBlocks = [[NSMutableDictionary alloc] init];
        _partialJSON = [[NSMutableDictionary alloc] init];
        _completedToolUses = [[NSMutableArray alloc] init];
        _textBlocks = [[NSMutableArray alloc] init];
    }
    return self;
}

- (NSString *)text {
    return _splitter ? [_splitter visibleText] : [_mutableText copy];
}

- (NSString *)rawText {
    return [_mutableText copy];
}

- (void)setSplitsWorkPages:(BOOL)flag {
    // only before any text: the splitter must see the reply from its start
    if ([_mutableText length] > 0)
        return;
    _splitsWorkPages = flag;
    _splitter = flag ? [[SKAskPageSectionSplitter alloc] init] : nil;
}

- (NSArray<SKAskPageSection *> *)pageSections {
    return _splitter ? [_splitter sections] : @[];
}

- (BOOL)isInPageSection {
    return [_splitter isInSection];
}

- (NSUInteger)hiddenTextLength {
    return [_splitter hiddenLength];
}

- (BOOL)isTruncated {
    return [_stopReason isEqualToString:@"max_tokens"] || [_stopReason isEqualToString:@"model_context_window_exceeded"];
}

#pragma mark Blocks

- (SKAskStreamBlock *)textBlockAtIndex:(NSNumber *)index createIfNeeded:(BOOL)create {
    SKAskStreamBlock *block = [_blocksByIndex objectForKey:index];
    if (block == nil && create) {
        block = [[SKAskStreamBlock alloc] init];
        [block setType:@"text"];
        [block setStart:[_mutableText length]];
        [_blocksByIndex setObject:block forKey:index];
        [_textBlocks addObject:block];
    }
    return [[block type] isEqualToString:@"text"] ? block : nil;
}

// Text is only ever appended at the end of the answer, so every snapshot's
// text is a prefix of every later one (the bar renders incrementally). The
// API streams blocks one after another, so a block that receives text is
// always the last one; should text ever arrive for an earlier block, it is
// appended at the end as a continuation segment of that block, sharing its
// citations, instead of being inserted in the middle.
- (BOOL)appendText:(NSString *)string toBlock:(SKAskStreamBlock *)block index:(NSNumber *)index {
    NSUInteger length = [string length];
    if (length == 0)
        return NO;
    if ([block start] + [block length] != [_mutableText length] && [block length] > 0) {
        SKAskStreamBlock *segment = [[SKAskStreamBlock alloc] init];
        [segment setType:@"text"];
        [segment setStart:[_mutableText length]];
        [segment setCitations:[block citations]];
        if (index)
            [_blocksByIndex setObject:segment forKey:index];
        [_textBlocks addObject:segment];
        block = segment;
    } else if ([block length] == 0) {
        // an empty block that a later block overtook: start it here
        [block setStart:[_mutableText length]];
    }
    [_mutableText appendString:string];
    [_splitter appendString:string];
    _textAppended = YES;
    [block setLength:[block length] + length];
    return YES;
}

- (BOOL)addAPICitation:(id)citation toBlock:(SKAskStreamBlock *)block {
    if ([citation isKindOfClass:[NSDictionary class]] == NO)
        return NO;
    SKAskCitation *mapped = [SKAskCitationMapper citationForAPICitation:citation documentChunks:_documentChunks searchResultSources:_searchResultSources answerRange:NSMakeRange(0, 0)];
    if (mapped == nil)
        return NO;
    [[block citations] addObject:mapped];
    return YES;
}

#pragma mark Replay

// Builds each content block as the API's final message would hold it: the
// content_block_start object, with text, citations, thinking and signature
// deltas applied, and a tool_use's partial JSON parsed into its input at
// content_block_stop. Block types and fields this code does not know are
// kept as they started (redacted_thinking arrives whole).
- (void)recordReplayEventOfType:(NSString *)type json:(NSDictionary *)json {
    NSNumber *index = SKAskObjectOfClass([json objectForKey:@"index"], [NSNumber class]);
    if (index == nil)
        return;
    if ([type isEqualToString:@"content_block_start"]) {
        NSDictionary *contentBlock = SKAskObjectOfClass([json objectForKey:@"content_block"], [NSDictionary class]);
        if (contentBlock == nil || [_replayBlocks objectForKey:index])
            return;
        [_replayBlocks setObject:[contentBlock mutableCopy] forKey:index];
        if ([[contentBlock objectForKey:@"type"] isEqual:@"tool_use"]) {
            _hasToolUse = YES;
            [_partialJSON setObject:[NSMutableString string] forKey:index];
        }
    } else if ([type isEqualToString:@"content_block_delta"]) {
        NSMutableDictionary *block = [_replayBlocks objectForKey:index];
        NSDictionary *delta = SKAskObjectOfClass([json objectForKey:@"delta"], [NSDictionary class]);
        NSString *deltaType = SKAskObjectOfClass([delta objectForKey:@"type"], [NSString class]);
        if (block == nil || deltaType == nil)
            return;
        NSString *field = nil, *value = nil;
        if ([deltaType isEqualToString:@"text_delta"]) {
            field = @"text";
            value = SKAskObjectOfClass([delta objectForKey:@"text"], [NSString class]);
        } else if ([deltaType isEqualToString:@"thinking_delta"]) {
            field = @"thinking";
            value = SKAskObjectOfClass([delta objectForKey:@"thinking"], [NSString class]);
        } else if ([deltaType isEqualToString:@"signature_delta"]) {
            field = @"signature";
            value = SKAskObjectOfClass([delta objectForKey:@"signature"], [NSString class]);
        } else if ([deltaType isEqualToString:@"citations_delta"]) {
            id citation = [delta objectForKey:@"citation"];
            if (citation) {
                NSArray *existing = SKAskObjectOfClass([block objectForKey:@"citations"], [NSArray class]);
                [block setObject:[(existing ?: @[]) arrayByAddingObject:citation] forKey:@"citations"];
            }
        } else if ([deltaType isEqualToString:@"input_json_delta"]) {
            NSString *partial = SKAskObjectOfClass([delta objectForKey:@"partial_json"], [NSString class]);
            if (partial)
                [[_partialJSON objectForKey:index] appendString:partial];
        }
        if (field && value) {
            NSString *existing = SKAskObjectOfClass([block objectForKey:field], [NSString class]) ?: @"";
            [block setObject:[existing stringByAppendingString:value] forKey:field];
        }
    } else if ([type isEqualToString:@"content_block_stop"]) {
        NSMutableDictionary *block = [_replayBlocks objectForKey:index];
        if ([[block objectForKey:@"type"] isEqual:@"tool_use"]) {
            NSString *partial = [_partialJSON objectForKey:index];
            if ([partial length] > 0) {
                id input = [NSJSONSerialization JSONObjectWithData:[partial dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
                if ([input isKindOfClass:[NSDictionary class]])
                    [block setObject:input forKey:@"input"];
            }
            if ([[block objectForKey:@"input"] isKindOfClass:[NSDictionary class]] == NO)
                [block setObject:@{} forKey:@"input"];
            [_completedToolUses addObject:[block copy]];
        }
    }
}

- (NSArray<NSDictionary *> *)replayContent {
    NSArray *indexes = [[_replayBlocks allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *content = [NSMutableArray arrayWithCapacity:[indexes count]];
    for (NSNumber *index in indexes)
        [content addObject:[[_replayBlocks objectForKey:index] copy]];
    return content;
}

- (NSArray<NSDictionary *> *)completedToolUseBlocks {
    return [_completedToolUses copy];
}

- (NSDictionary<NSString *, NSNumber *> *)usage {
    return [_usage copy] ?: @{};
}

- (BOOL)endedWithToolUse {
    return _finished && [_stopReason isEqualToString:@"tool_use"] && [_completedToolUses count] > 0;
}

#pragma mark Events

- (BOOL)handleEventNamed:(NSString *)eventName data:(NSString *)data {
    if (_splitter == nil)
        return [self handleRawEventNamed:eventName data:data];
    // With work pages, text inside a section changes nothing the chat shows:
    // report a change only when the visible text, the citations, the
    // sections or the open-section state changed, so a long page does not
    // cause a snapshot per delta.
    NSUInteger visibleLength = [[_splitter visibleText] length], sectionCount = [[_splitter allSections] count];
    BOOL inSection = [_splitter isInSection];
    _textAppended = NO;
    BOOL changed = [self handleRawEventNamed:eventName data:data];
    if (_finished)
        [_splitter finishTruncated:[self isTruncated]];
    BOOL visibleChanged = [[_splitter visibleText] length] != visibleLength || [[_splitter allSections] count] != sectionCount || [_splitter isInSection] != inSection;
    if (visibleChanged)
        return YES;
    return changed && _textAppended == NO; // a citation arrived
}

- (BOOL)handleRawEventNamed:(NSString *)eventName data:(NSString *)data {
    if (_streamError || _finished)
        return NO;

    NSDictionary *json = nil;
    NSData *jsonData = [data dataUsingEncoding:NSUTF8StringEncoding];
    if ([jsonData length] > 0)
        json = SKAskObjectOfClass([NSJSONSerialization JSONObjectWithData:jsonData options:0 error:NULL], [NSDictionary class]);

    NSString *type = SKAskObjectOfClass([json objectForKey:@"type"], [NSString class]) ?: eventName;

    if ([type isEqualToString:@"error"]) {
        _streamError = [SKAskErrors errorForStreamErrorPayload:json];
        return NO;
    }
    if (json == nil)
        return NO; // ping with no data, malformed or unknown event: ignore

    [self recordReplayEventOfType:type json:json];

    if ([type isEqualToString:@"content_block_start"]) {
        NSNumber *index = SKAskObjectOfClass([json objectForKey:@"index"], [NSNumber class]);
        NSDictionary *contentBlock = SKAskObjectOfClass([json objectForKey:@"content_block"], [NSDictionary class]);
        NSString *blockType = SKAskObjectOfClass([contentBlock objectForKey:@"type"], [NSString class]);
        if (index == nil || blockType == nil)
            return NO;
        if ([blockType isEqualToString:@"text"]) {
            SKAskStreamBlock *block = [self textBlockAtIndex:index createIfNeeded:YES];
            BOOL changed = NO;
            NSString *initialText = SKAskObjectOfClass([contentBlock objectForKey:@"text"], [NSString class]);
            if (block && initialText)
                changed = [self appendText:initialText toBlock:block index:index];
            NSArray *citations = SKAskObjectOfClass([contentBlock objectForKey:@"citations"], [NSArray class]);
            for (id citation in citations) {
                if (block && [self addAPICitation:citation toBlock:block])
                    changed = YES;
            }
            return changed;
        } else if ([_blocksByIndex objectForKey:index] == nil) {
            // thinking, redacted_thinking, fallback, anything new: remember
            // the index so its deltas are ignored.
            SKAskStreamBlock *block = [[SKAskStreamBlock alloc] init];
            [block setType:blockType];
            [_blocksByIndex setObject:block forKey:index];
        }
        return NO;
    }

    if ([type isEqualToString:@"content_block_delta"]) {
        NSNumber *index = SKAskObjectOfClass([json objectForKey:@"index"], [NSNumber class]);
        NSDictionary *delta = SKAskObjectOfClass([json objectForKey:@"delta"], [NSDictionary class]);
        NSString *deltaType = SKAskObjectOfClass([delta objectForKey:@"type"], [NSString class]);
        if (index == nil || deltaType == nil)
            return NO;
        if ([deltaType isEqualToString:@"text_delta"]) {
            NSString *string = SKAskObjectOfClass([delta objectForKey:@"text"], [NSString class]);
            SKAskStreamBlock *block = [self textBlockAtIndex:index createIfNeeded:YES];
            return block && string ? [self appendText:string toBlock:block index:index] : NO;
        } else if ([deltaType isEqualToString:@"citations_delta"]) {
            SKAskStreamBlock *block = [self textBlockAtIndex:index createIfNeeded:YES];
            return block ? [self addAPICitation:[delta objectForKey:@"citation"] toBlock:block] : NO;
        }
        // thinking_delta, signature_delta, input_json_delta, new types: ignore
        return NO;
    }

    if ([type isEqualToString:@"content_block_stop"]) {
        NSNumber *index = SKAskObjectOfClass([json objectForKey:@"index"], [NSNumber class]);
        if (index)
            [[_blocksByIndex objectForKey:index] setClosed:YES];
        return NO;
    }

    if ([type isEqualToString:@"message_start"] || [type isEqualToString:@"message_delta"]) {
        // usage: message_start has the input numbers, message_delta the
        // cumulative ones at the end; later values replace earlier ones
        NSDictionary *message = SKAskObjectOfClass([json objectForKey:@"message"], [NSDictionary class]);
        NSDictionary *usage = SKAskObjectOfClass([(message ?: json) objectForKey:@"usage"], [NSDictionary class]);
        for (NSString *key in @[@"input_tokens", @"output_tokens", @"cache_read_input_tokens", @"cache_creation_input_tokens"]) {
            NSNumber *value = SKAskObjectOfClass([usage objectForKey:key], [NSNumber class]);
            if (value) {
                if (_usage == nil)
                    _usage = [NSMutableDictionary dictionary];
                [_usage setObject:value forKey:key];
            }
        }
    }

    if ([type isEqualToString:@"message_delta"]) {
        NSDictionary *delta = SKAskObjectOfClass([json objectForKey:@"delta"], [NSDictionary class]);
        NSString *stopReason = SKAskObjectOfClass([delta objectForKey:@"stop_reason"], [NSString class]);
        if (stopReason)
            _stopReason = [stopReason copy];
        NSDictionary *stopDetails = SKAskObjectOfClass([delta objectForKey:@"stop_details"], [NSDictionary class]);
        NSString *explanation = SKAskObjectOfClass([stopDetails objectForKey:@"explanation"], [NSString class]);
        if (explanation)
            _refusalExplanation = [explanation copy];
        return NO;
    }

    if ([type isEqualToString:@"message_stop"]) {
        _finished = YES;
        return NO;
    }

    // message_start, ping and event types added in the future.
    return NO;
}

#pragma mark Results

- (NSRange)answerRangeForBlock:(SKAskStreamBlock *)block inText:(NSString *)text {
    NSUInteger textLength = [text length];
    NSUInteger start = MIN([block start], textLength);
    NSUInteger end = MIN([block start] + [block length], textLength);
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSUInteger trimmedStart = start, trimmedEnd = end;
    while (trimmedStart < trimmedEnd && [whitespace characterIsMember:[text characterAtIndex:trimmedStart]])
        trimmedStart++;
    while (trimmedEnd > trimmedStart && [whitespace characterIsMember:[text characterAtIndex:trimmedEnd - 1]])
        trimmedEnd--;
    if (trimmedStart == trimmedEnd)
        return NSMakeRange(start, end - start);
    return NSMakeRange(trimmedStart, trimmedEnd - trimmedStart);
}

- (NSArray<SKAskCitation *> *)citationsForText:(NSString *)text {
    NSMutableArray *result = [NSMutableArray array];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (SKAskStreamBlock *block in _textBlocks) {
        if ([[block citations] count] == 0)
            continue;
        NSRange answerRange;
        if (_splitter) {
            // raw block range -> visible text: a block inside a section has
            // nothing visible and its citations are dropped; one straddling a
            // section edge is clipped to its visible part
            NSRange visible = [_splitter visibleRangeForRawRange:NSMakeRange([block start], [block length])];
            NSUInteger start = MIN(visible.location, [text length]), end = MIN(NSMaxRange(visible), [text length]);
            NSUInteger trimmedStart = start, trimmedEnd = end;
            while (trimmedStart < trimmedEnd && [whitespace characterIsMember:[text characterAtIndex:trimmedStart]])
                trimmedStart++;
            while (trimmedEnd > trimmedStart && [whitespace characterIsMember:[text characterAtIndex:trimmedEnd - 1]])
                trimmedEnd--;
            if (trimmedEnd == trimmedStart)
                continue;
            answerRange = NSMakeRange(trimmedStart, trimmedEnd - trimmedStart);
        } else {
            answerRange = [self answerRangeForBlock:block inText:text];
        }
        for (SKAskCitation *citation in [block citations]) {
            [result addObject:[[SKAskCitation alloc] initWithAnswerRange:answerRange
                                                               pageIndex:[citation pageIndex]
                                                               pageRange:[citation pageRange]
                                                               pageLabel:[citation pageLabel]
                                                               citedText:[citation citedText]]];
        }
    }
    return result;
}

- (SKAskAnswer *)answerForQuestion:(NSString *)question complete:(BOOL)complete {
    NSString *text = [self text];
    return [[SKAskAnswer alloc] initWithQuestion:question text:text citations:[self citationsForText:text] complete:complete imagePageIndexes:_imagePageIndexes imagePageLabels:_imagePageLabels workPages:_workPages rawText:[_mutableText copy]];
}

- (BOOL)hasVisibleText {
    return [[[self text] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0;
}

- (NSError *)completionError {
    if (_streamError)
        return _streamError;
    if ([_stopReason isEqualToString:@"refusal"])
        return [SKAskErrors refusalErrorWithExplanation:_refusalExplanation];
    if (_finished == NO)
        return [SKAskErrors incompleteResponseError];
    if ([self hasVisibleText] == NO && [[self pageSections] count] == 0 && [self endedWithToolUse] == NO)
        return [SKAskErrors emptyAnswerError];
    return nil;
}

- (SKAskAnswer *)finalAnswerForQuestion:(NSString *)question {
    [_splitter finishTruncated:[self isTruncated]];
    NSString *text = [self text];
    NSArray *citations = [self citationsForText:text];
    if ([self hasVisibleText] == NO && [[self pageSections] count] > 0) {
        // pages but no chat text: say what was made, so the chat is never empty
        NSMutableArray *lines = [NSMutableArray array];
        NSArray<SKAskPageSection *> *sections = [self pageSections];
        NSUInteger i;
        for (i = 0; i < [sections count]; i++) {
            NSString *title = i < [_workPages count] ? [[_workPages objectAtIndex:i] title] : [[sections objectAtIndex:i] title];
            if ([title length] == 0)
                title = [NSString stringWithFormat:NSLocalizedString(@"Page %lu", @"Find and Ask: title of a page Claude made without one"), (unsigned long)(i + 1)];
            [lines addObject:[NSString stringWithFormat:NSLocalizedString(@"Made a page: %@", @"Find and Ask: chat text when Claude made a page and wrote nothing else; argument is the page title"), title]];
        }
        // the visible text was empty or whitespace: replacing it keeps nothing shown from changing
        text = [lines componentsJoinedByString:@"\n"];
        citations = @[];
    }
    if ([self isTruncated]) {
        NSString *note = NSLocalizedString(@"The answer was cut short because it reached the length limit.", @"Find and Ask note appended to a truncated answer");
        // Appended only, never trimming, so the streamed text stays a prefix
        // of the final text; just enough newlines to start a new paragraph.
        NSString *separator = @"\n\n";
        if ([text hasSuffix:@"\n\n"] || [text length] == 0)
            separator = @"";
        else if ([text hasSuffix:@"\n"])
            separator = @"\n";
        text = [NSString stringWithFormat:@"%@%@%@", text, separator, note];
    }
    NSMutableArray *safeCitations = [NSMutableArray arrayWithCapacity:[citations count]];
    for (__strong SKAskCitation *citation in citations) {
        NSRange range = [citation answerRange];
        if (NSMaxRange(range) > [text length]) {
            NSUInteger location = MIN(range.location, [text length]);
            range = NSMakeRange(location, MIN(NSMaxRange(range), [text length]) - location);
            citation = [[SKAskCitation alloc] initWithAnswerRange:range pageIndex:[citation pageIndex] pageRange:[citation pageRange] pageLabel:[citation pageLabel] citedText:[citation citedText]];
        }
        [safeCitations addObject:citation];
    }
    return [[SKAskAnswer alloc] initWithQuestion:question text:text citations:safeCitations complete:YES imagePageIndexes:_imagePageIndexes imagePageLabels:_imagePageLabels workPages:_workPages rawText:[_mutableText copy]];
}

@end
