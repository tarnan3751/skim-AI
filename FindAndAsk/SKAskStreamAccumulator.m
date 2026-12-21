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
    NSMutableString *_mutableText;
    NSMutableDictionary<NSNumber *, SKAskStreamBlock *> *_blocksByIndex;
    NSMutableArray<SKAskStreamBlock *> *_textBlocks; // in text order
    NSString *_stopReason;
    NSString *_refusalExplanation;
    NSError *_streamError;
    BOOL _finished;
}

@synthesize finished = _finished, stopReason = _stopReason, streamError = _streamError;

- (instancetype)initWithDocumentChunks:(NSArray<SKAskChunk *> *)documentChunks {
    self = [super init];
    if (self) {
        _documentChunks = [documentChunks copy] ?: @[];
        _mutableText = [[NSMutableString alloc] init];
        _blocksByIndex = [[NSMutableDictionary alloc] init];
        _textBlocks = [[NSMutableArray alloc] init];
    }
    return self;
}

- (NSString *)text {
    return [_mutableText copy];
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

- (BOOL)appendText:(NSString *)string toBlock:(SKAskStreamBlock *)block {
    NSUInteger length = [string length];
    if (length == 0)
        return NO;
    NSUInteger insertion = [block start] + [block length];
    if (insertion >= [_mutableText length]) {
        [_mutableText appendString:string];
    } else {
        // Blocks arrive one after the other, so this does not happen in
        // practice; keep later blocks' ranges right if it ever does.
        [_mutableText insertString:string atIndex:insertion];
        BOOL after = NO;
        for (SKAskStreamBlock *other in _textBlocks) {
            if (after)
                [other setStart:[other start] + length];
            else if (other == block)
                after = YES;
        }
    }
    [block setLength:[block length] + length];
    return YES;
}

- (BOOL)addAPICitation:(id)citation toBlock:(SKAskStreamBlock *)block {
    if ([citation isKindOfClass:[NSDictionary class]] == NO)
        return NO;
    SKAskCitation *mapped = [SKAskCitationMapper citationForAPICitation:citation documentChunks:_documentChunks answerRange:NSMakeRange(0, 0)];
    if (mapped == nil)
        return NO;
    [[block citations] addObject:mapped];
    return YES;
}

#pragma mark Events

- (BOOL)handleEventNamed:(NSString *)eventName data:(NSString *)data {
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
                changed = [self appendText:initialText toBlock:block];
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
            return block && string ? [self appendText:string toBlock:block] : NO;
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
    for (SKAskStreamBlock *block in _textBlocks) {
        if ([[block citations] count] == 0)
            continue;
        NSRange answerRange = [self answerRangeForBlock:block inText:text];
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
    NSString *text = [_mutableText copy];
    return [[SKAskAnswer alloc] initWithQuestion:question text:text citations:[self citationsForText:text] complete:complete];
}

- (NSError *)completionError {
    if (_streamError)
        return _streamError;
    if ([_stopReason isEqualToString:@"refusal"])
        return [SKAskErrors refusalErrorWithExplanation:_refusalExplanation];
    if (_finished == NO)
        return [SKAskErrors incompleteResponseError];
    if ([[_mutableText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0)
        return [SKAskErrors emptyAnswerError];
    return nil;
}

- (SKAskAnswer *)finalAnswerForQuestion:(NSString *)question {
    NSString *text = [_mutableText copy];
    NSArray *citations = [self citationsForText:text];
    if ([self isTruncated]) {
        NSString *note = NSLocalizedString(@"[The answer was cut short because it reached the length limit.]", @"Find and Ask note appended to a truncated answer");
        // Drop trailing whitespace only, so every answerRange keeps its
        // location; a range reaching into that whitespace is clamped below.
        NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
        NSUInteger end = [text length];
        while (end > 0 && [whitespace characterIsMember:[text characterAtIndex:end - 1]])
            end--;
        text = [NSString stringWithFormat:@"%@\n\n%@", [text substringToIndex:end], note];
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
    return [[SKAskAnswer alloc] initWithQuestion:question text:text citations:safeCitations complete:YES];
}

@end
