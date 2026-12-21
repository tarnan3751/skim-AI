//
//  SKAskSSEParser.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskSSEParser.h"

@implementation SKAskSSEParser {
    SKAskSSEEventHandler _handler;
    NSMutableData *_pending;      // bytes of the current, not yet terminated line
    BOOL _skipLeadingLF;          // the last slice ended in CR: an LF that follows belongs to it
    BOOL _sawFirstLine;           // a leading BOM is only stripped from the first line
    NSMutableString *_dataBuffer;
    BOOL _hasData;
    NSString *_eventName;
    BOOL _finished;
    BOOL _processing;
}

- (instancetype)initWithEventHandler:(SKAskSSEEventHandler)handler {
    self = [super init];
    if (self) {
        _handler = [handler copy];
        _pending = [[NSMutableData alloc] init];
        _dataBuffer = [[NSMutableString alloc] init];
    }
    return self;
}

- (void)resetEvent {
    [_dataBuffer setString:@""];
    _hasData = NO;
    _eventName = nil;
}

- (void)dispatchEvent {
    if (_hasData == NO) {
        [self resetEvent];
        return;
    }
    NSString *data = [_dataBuffer copy];
    if ([data hasSuffix:@"\n"])
        data = [data substringToIndex:[data length] - 1];
    NSString *name = [_eventName length] > 0 ? _eventName : @"message";
    [self resetEvent];
    if (_handler)
        _handler(name, data);
}

- (void)processLineBytes:(const uint8_t *)bytes length:(NSUInteger)length {
    if (_sawFirstLine == NO) {
        _sawFirstLine = YES;
        if (length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
            bytes += 3;
            length -= 3;
        }
    }
    if (length == 0) {
        [self dispatchEvent];
        return;
    }
    if (bytes[0] == ':')
        return; // comment

    NSString *line = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (line == nil)
        return; // not valid UTF-8; nothing sensible to do with it

    NSString *field, *value;
    NSRange colon = [line rangeOfString:@":" options:NSLiteralSearch];
    if (colon.location == NSNotFound) {
        field = line;
        value = @"";
    } else {
        field = [line substringToIndex:colon.location];
        value = [line substringFromIndex:NSMaxRange(colon)];
        if ([value hasPrefix:@" "])
            value = [value substringFromIndex:1];
    }

    if ([field isEqualToString:@"data"]) {
        [_dataBuffer appendString:value];
        [_dataBuffer appendString:@"\n"];
        _hasData = YES;
    } else if ([field isEqualToString:@"event"]) {
        _eventName = value;
    }
    // "id", "retry" and unknown fields are ignored.
}

- (void)appendData:(NSData *)data {
    NSUInteger dataLength = [data length];
    if (dataLength == 0 || _finished)
        return;
    
    // The handler may release the last reference to this parser (for example
    // by cancelling the request that owns it); stay alive until we return.
    SKAskSSEParser *keepAlive = self;

    const uint8_t *incoming = (const uint8_t *)[data bytes];
    if (_skipLeadingLF) {
        _skipLeadingLF = NO;
        if (incoming[0] == '\n') {
            incoming++;
            dataLength--;
            if (dataLength == 0)
                return;
        }
    }

    NSUInteger scanStart = [_pending length];
    [_pending appendBytes:incoming length:dataLength];

    _processing = YES;
    const uint8_t *bytes = (const uint8_t *)[_pending bytes];
    NSUInteger length = [_pending length];
    NSUInteger lineStart = 0, i = scanStart;

    while (i < length) {
        uint8_t c = bytes[i];
        if (c == '\n' || c == '\r') {
            [self processLineBytes:bytes + lineStart length:i - lineStart];
            if (_finished)
                break; // -finish was called from the handler; _pending is untouched until below
            if (c == '\r') {
                if (i + 1 < length) {
                    if (bytes[i + 1] == '\n')
                        i++;
                } else {
                    _skipLeadingLF = YES;
                }
            }
            i++;
            lineStart = i;
        } else {
            i++;
        }
    }

    _processing = NO;
    if (_finished) {
        [_pending setLength:0];
        [self resetEvent];
    } else if (lineStart > 0) {
        [_pending replaceBytesInRange:NSMakeRange(0, lineStart) withBytes:NULL length:0];
    }
    (void)keepAlive;
}

- (void)finish {
    // Per the standard, an event that was not terminated by an empty line is
    // discarded at the end of the stream, and so is a partial line. Called
    // from inside the handler, the buffers are cleared when -appendData:
    // unwinds, because it is still reading them. Nothing is parsed after this.
    _finished = YES;
    _skipLeadingLF = NO;
    if (_processing == NO)
        [_pending setLength:0];
    [self resetEvent];
}

@end
