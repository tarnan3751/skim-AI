//
//  SKAskSSEParser.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^SKAskSSEEventHandler)(NSString *eventName, NSString *data);

/// Incremental parser for a server-sent events (text/event-stream) body, as
/// specified by the WHATWG HTML standard, section "Server-sent events".
/// Pure Foundation.
///
/// Feed it the bytes as they arrive, in slices of any size. Lines end in
/// CRLF, LF or CR, and a terminator may be split across slices. Bytes are
/// decoded as UTF-8 one complete line at a time, so a multi-byte character
/// split across slices is fine. A leading UTF-8 BOM is skipped.
///
/// For each event (terminated by an empty line) that has at least one
/// `data:` line, the handler receives the event name (`event:` field, or
/// "message" when absent) and the data lines joined by "\n". Comment lines
/// (starting with ':') and the `id` and `retry` fields are ignored. An
/// incomplete event at the end of the stream is discarded, as the standard
/// requires. Not thread safe; use from one thread at a time.
@interface SKAskSSEParser : NSObject

- (instancetype)initWithEventHandler:(SKAskSSEEventHandler)handler NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Parses as much of the stream as is complete, calling the handler
/// synchronously for each finished event.
- (void)appendData:(NSData *)data;

/// End of stream: discards whatever incomplete event remains. Data appended
/// afterwards is ignored. May be called from inside the handler, which then
/// receives no further events from the slice being parsed.
- (void)finish;

@end

NS_ASSUME_NONNULL_END
