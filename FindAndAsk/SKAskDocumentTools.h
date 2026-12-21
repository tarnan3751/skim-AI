//
//  SKAskDocumentTools.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskDocumentIndex, SKAskDocumentMap, SKAskChunk, SKAskOutlineEntry;

// The limits of the reading loop, in one place (ROUND6.md, "Limits").
extern const NSUInteger SKAskMaximumToolRounds;              // 6 rounds that may call tools; one more must answer
extern const NSUInteger SKAskMaximumTokensPerToolCall;       // 15,000 tokens of text per call
extern const NSUInteger SKAskMaximumFetchedTokensPerQuestion;// 60,000 tokens of text per question
extern const NSUInteger SKAskMaximumImagesPerQuestion;       // 6 page images per question (up front + view_page)
extern const NSUInteger SKAskSearchDocumentTokens;           // 4,000 tokens of passages per search
/// Whole pages sent up front with a question (pages it names plus sections
/// it names by title, together), at most this many tokens: one read_pages or
/// read_section call's worth, so the first request is never larger than it
/// was with the page pre-fetch alone.
extern const NSUInteger SKAskMaximumPrefetchTokens;          // 15,000
/// At most this many sections named in one question are sent up front.
extern const NSUInteger SKAskMaximumPrefetchSections;        // 4
/// search_document lists at most this many pages or page ranges.
extern const NSUInteger SKAskMaximumSearchSummaryEntries;    // 60
/// Text written in a round that ends with a tool call is a progress note and
/// is taken back, unless it is longer than this (characters).
extern const NSUInteger SKAskProgressNoteMaximumLength;      // 400

/// What one tool call produced.
@interface SKAskToolOutcome : NSObject
@property (nonatomic, readonly, copy) NSString *toolUseID;
@property (nonatomic, readonly, copy) NSString *toolName;
/// The `tool_result` block (for view_page, before the image: see
/// -[SKAskToolDispatcher toolResultForViewPageOutcome:JPEGData:]).
@property (nonatomic, readonly, copy) NSDictionary *toolResult;
@property (nonatomic, readonly, getter=isError) BOOL error;
/// For the bar while it runs ("Reading pp. 12–30…"); nil for a bad call.
@property (nonatomic, readonly, copy, nullable) NSString *activityDescription;
/// Pages whose text went into the result (zero-based).
@property (nonatomic, readonly, copy) NSIndexSet *pageIndexesRead;
/// One entry per `search_result` block of `toolResult`, in order: the
/// passages (chunks whose text is exactly the block text and whose
/// pageRange locates it on its page) of that block's content items, or
/// NSNull for the note result, whose citations are dropped.
@property (nonatomic, readonly, copy) NSArray *searchResultSources;
/// view_page: the page to render; NSNotFound otherwise.
@property (nonatomic, readonly) NSUInteger viewPageIndex;
/// Estimated tokens of document text in the result.
@property (nonatomic, readonly) NSUInteger fetchedTokens;
/// For the log: tool name, pages, sizes; never document text.
@property (nonatomic, readonly, copy) NSString *logSummary;
@end

/// What goes out whole with a question, besides the retrieved passages.
@interface SKAskPrefetch : NSObject
/// Every chunk of the pages sent whole, in document order.
@property (nonatomic, readonly, copy) NSArray<SKAskChunk *> *chunks;
/// Pages named outright ("pages 4-8") whose text is included, zero-based.
@property (nonatomic, readonly, copy) NSIndexSet *namedPageIndexes;
/// Sections named by title whose every page is included, in the order the
/// question names them.
@property (nonatomic, readonly, copy) NSArray<SKAskOutlineEntry *> *sections;
/// Sections named by title but left to read_section (over the cap).
@property (nonatomic, readonly, copy) NSArray<SKAskOutlineEntry *> *skippedSections;
/// For the log: "pages 4-8 (section s2), 12 (named), 1-3" for the given
/// pages sent whole, each run marked with why it was sent (no mark: retrieval
/// sent the whole page); "none" when empty. Never content.
- (NSString *)logDescriptionForWholePageIndexes:(NSIndexSet *)wholePageIndexes;
@end

/// Runs the reading tools against a document index. Pure Foundation; one
/// per question (it keeps the question's budget). Not thread safe.
@interface SKAskToolDispatcher : NSObject

- (instancetype)initWithIndex:(SKAskDocumentIndex *)index
                          map:(SKAskDocumentMap *)map
          imagesAlreadyUsed:(NSUInteger)imagesAlreadyUsed NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// The four tool definitions (read_section only when the map has an outline).
+ (NSArray<NSDictionary *> *)toolDefinitionsIncludingSections:(BOOL)includeSections;

/// Set before dispatching the calls of the last round that may call tools:
/// every result then says that the next reply must be the answer.
@property (nonatomic) BOOL lastToolRound;

/// One `tool_use` block (as received: type, id, name, input) to its result.
/// Never throws; a bad call gives an `is_error` result Claude can act on.
- (SKAskToolOutcome *)outcomeForToolUseBlock:(NSDictionary *)block;

/// The view_page result once the page is rendered (nil data: it could not
/// be rendered, which is an `is_error` result).
- (NSDictionary *)toolResultForViewPageOutcome:(SKAskToolOutcome *)outcome JPEGData:(nullable NSData *)JPEGData;

/// Estimated tokens of document text sent so far for this question.
@property (nonatomic, readonly) NSUInteger fetchedTokens;
/// The question's reading budget is used up: the next round must answer.
@property (nonatomic, readonly, getter=isBudgetExhausted) BOOL budgetExhausted;
/// Pages whose text was sent, zero-based.
@property (nonatomic, readonly, copy) NSIndexSet *pageIndexesRead;
/// Pages sent as images through view_page, zero-based, in the order sent.
@property (nonatomic, readonly, copy) NSArray<NSNumber *> *viewedPageIndexes;

/// The passages of the pages named outright in a question ("page 12",
/// "pages 40-55", "pp. 3–5", "p. iv" by its printed label), zero-based.
/// Conservative: a number is a page only after "page", "pages", "p." or
/// "pp.". A printed label wins over a position. Ranges longer than 200
/// pages are ignored.
+ (NSIndexSet *)pageIndexesNamedInQuestion:(NSString *)question map:(SKAskDocumentMap *)map;

/// The chunks to send up front for `pageIndexes` (document order, within
/// SKAskMaximumTokensPerToolCall, whole pages from the first on).
+ (NSArray<SKAskChunk *> *)prefetchChunksForPageIndexes:(NSIndexSet *)pageIndexes index:(SKAskDocumentIndex *)index;

/// Outline entries the question names by title, in the order named. A title
/// matches as a phrase of whole words, ignoring case, diacritics,
/// punctuation and a leading number ("2.", "2.3", "Chapter 2", "Section
/// 4.1", "Part II"), quoted or not. To avoid matches by accident:
/// - a title of one significant word ("Introduction", "Methods 2") matches
///   only when quoted ("the \"Introduction\"") or next to a section noun
///   ("the introduction chapter", "section Introduction");
/// - a title shared by several entries ("Exercises" in every chapter) never
///   matches;
/// - of matches that overlap in the question the longest wins, and an entry
///   inside another named entry is dropped (its parent covers it).
/// At most SKAskMaximumPrefetchSections.
+ (NSArray<SKAskOutlineEntry *> *)sectionsNamedInQuestion:(NSString *)question map:(SKAskDocumentMap *)map;

/// The pre-fetch for a question: first the pages it names (as before), then
/// each section it names, whole, while the total stays within
/// SKAskMaximumPrefetchTokens; a section that does not fit whole is left to
/// read_section (`skippedSections`).
+ (SKAskPrefetch *)prefetchForQuestion:(NSString *)question map:(SKAskDocumentMap *)map index:(SKAskDocumentIndex *)index;

/// The pages that `documentChunks` (+[SKAskRequestBuilder
/// documentChunksForChunks:]) send whole: one of them covers all of the
/// page's text in the index.
+ (NSIndexSet *)wholePageIndexesForDocumentChunks:(NSArray<SKAskChunk *> *)documentChunks index:(SKAskDocumentIndex *)index;

@end

NS_ASSUME_NONNULL_END
