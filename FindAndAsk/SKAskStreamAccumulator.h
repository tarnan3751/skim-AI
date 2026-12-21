//
//  SKAskStreamAccumulator.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskChunk, SKAskAnswer, SKAskPageSection, SKAskWorkPage;

/// Builds an answer from the events of one streaming Messages API response
/// (https://platform.claude.com/docs/en/build-with-claude/streaming).
/// Pure Foundation. Not thread safe.
///
/// - The answer text is the concatenation of all `text` content blocks, in
///   order, exactly as streamed (the API splits a cited answer into several
///   text blocks, e.g. "According to the document, " + "the grass is green").
/// - `thinking`, `redacted_thinking` and any other non-text blocks, `ping`,
///   `message_start`, unknown events and unknown delta types are ignored.
/// - Each `citations_delta` (and any citation already present in a
///   `content_block_start`) becomes an SKAskCitation through
///   SKAskCitationMapper; citations to unknown documents are dropped.
///
/// **Snapshots only grow.** The text of every snapshot is a prefix of the
/// text of every later snapshot and of the final answer (the truncation
/// note is appended, nothing is trimmed or inserted), so a client may render
/// incrementally by appending `[text substringFromIndex:previousLength]`.
/// What can change for text already shown: Markdown that was incomplete at
/// the end of the previous snapshot (an unclosed `**`), and the answerRange
/// of the citations of the last, still streaming block (it grows).
/// Citations of closed blocks never change. One exception, with work
/// pages: a reply whose visible text is empty or only whitespace gets
/// "Made a page: <title>" as its final text.
///
/// **answerRange.** The API attaches citations to a whole text block: the
/// block is the claim and the citations are its sources. So a citation's
/// `answerRange` is the range in `SKAskAnswer.text` of the text block that
/// carries it, minus leading and trailing whitespace (the untrimmed range if
/// the block is all whitespace). Should the API ever send text for an earlier
/// block after a later one started, that text is appended at the end and its
/// citations then also appear with the range of that continuation. Several citations can share one
/// answerRange (a claim with several sources, in the order the API sent
/// them); ranges of different blocks never overlap. While a block is still
/// streaming its range can grow in later snapshots; it is final once the
/// block's `content_block_stop` has arrived. The range never extends past
/// the end of the snapshot's text.
@interface SKAskStreamAccumulator : NSObject

/// `documentChunks[i]` is the chunk that was sent as document i.
- (instancetype)initWithDocumentChunks:(NSArray<SKAskChunk *> *)documentChunks NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Feeds one parsed SSE event. Returns YES when the answer text or its
/// citations changed (time for a new snapshot).
- (BOOL)handleEventNamed:(NSString *)eventName data:(NSString *)data;

/// Answer text so far (visible text when splitting work pages).
@property (nonatomic, readonly, copy) NSString *text;
/// `message_stop` arrived.
@property (nonatomic, readonly, getter=isFinished) BOOL finished;
/// The API's stop_reason ("end_turn", "max_tokens", "refusal", ...), once known.
@property (nonatomic, readonly, copy, nullable) NSString *stopReason;
/// An `error` event arrived (mapped to SKAskErrorDomain). Nothing after it counts.
@property (nonatomic, readonly, strong, nullable) NSError *streamError;
/// The answer was cut off (stop_reason max_tokens or model_context_window_exceeded).
@property (nonatomic, readonly, getter=isTruncated) BOOL truncated;

/// Pages whose images were sent with this request; copied onto every
/// snapshot and the final answer (SKAskAnswer.imagePageIndexes/Labels).
@property (nonatomic, copy, nullable) NSArray<NSNumber *> *imagePageIndexes;
@property (nonatomic, copy, nullable) NSArray<NSString *> *imagePageLabels;

/// Split <skim_page> sections out of the reply (SKAskPageSectionSplitter).
/// Set before the first event; ignored once text has arrived. When YES:
/// `text`, snapshots, the final answer and every citation range are in
/// visible-text coordinates (outside the sections; citations inside a
/// section are dropped, straddling ones clipped); `rawText` keeps the reply
/// as written; the snapshot text still only grows. When NO, everything is
/// exactly as before work pages existed.
@property (nonatomic) BOOL splitsWorkPages;
/// The reply as written (equal to `text` when not splitting).
@property (nonatomic, readonly, copy) NSString *rawText;
/// Usable sections closed so far (at most SKAskMaximumWorkPagesPerAnswer).
/// At message_stop an unclosed section becomes one unless the reply was
/// truncated.
@property (nonatomic, readonly, copy) NSArray<SKAskPageSection *> *pageSections;
/// A section is open in the stream.
@property (nonatomic, readonly, getter=isInPageSection) BOOL inPageSection;
/// Raw characters hidden from the chat so far (for logging).
@property (nonatomic, readonly) NSUInteger hiddenTextLength;
/// The work pages made from `pageSections`, set by the session; copied onto
/// every snapshot and the final answer.
@property (nonatomic, copy, nullable) NSArray<SKAskWorkPage *> *workPages;

/// Tool loops (round 6). `searchResultSources[i]`: the passages of the
/// request's search_result i (see +[SKAskCitationMapper
/// citationForAPICitation:documentChunks:searchResultSources:answerRange:]);
/// set before the first event.
@property (nonatomic, copy, nullable) NSArray *searchResultSources;
/// A tool_use block has started in this response.
@property (nonatomic, readonly) BOOL hasToolUse;
/// The tool_use blocks that are complete (content_block_stop seen), in
/// order, as dictionaries {type, id, name, input}.
@property (nonatomic, readonly, copy) NSArray<NSDictionary *> *completedToolUseBlocks;
/// message_stop came with stop_reason "tool_use" and at least one complete
/// tool_use block: the next round must answer the calls. Such a response is
/// not an empty answer, even without text.
@property (nonatomic, readonly) BOOL endedWithToolUse;
/// The usage numbers the API returned for this request (input_tokens,
/// output_tokens, cache_read_input_tokens, cache_creation_input_tokens),
/// those it sent; empty before message_start.
@property (nonatomic, readonly, copy) NSDictionary<NSString *, NSNumber *> *usage;
/// The response's content blocks as the API returned them, in order, for
/// sending back as the assistant turn of the next round: thinking blocks
/// (empty text, signature), redacted_thinking, text (with its citations
/// array when it had one), tool_use (id, name, parsed input).
@property (nonatomic, readonly, copy) NSArray<NSDictionary *> *replayContent;

/// A snapshot of the answer so far.
- (SKAskAnswer *)answerForQuestion:(NSString *)question complete:(BOOL)complete;

/// Call when the HTTP response has ended without a transport error.
/// Returns the error to report for this response (a stream `error` event,
/// a refusal, a stream that ended before `message_stop`, an empty answer),
/// or nil when the answer is good: then use `finalAnswerForQuestion:`.
- (nullable NSError *)completionError;

/// The complete answer. A truncated answer gets a short localized note
/// appended to its text, so the user knows it was cut off. An answer with
/// pages and no chat text gets "Made a page: <title>" lines instead.
/// A reply that has pages but no text is not an empty answer.
- (SKAskAnswer *)finalAnswerForQuestion:(NSString *)question;

@end

NS_ASSUME_NONNULL_END
