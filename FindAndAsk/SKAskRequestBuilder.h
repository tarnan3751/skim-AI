//
//  SKAskRequestBuilder.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>
#import "SKAskSettings.h" // SKAskWorkPagesMode (the enum only)

NS_ASSUME_NONNULL_BEGIN

@class SKAskChunk, SKAskAnswer, SKAskOutlineEntry;

/// A rendered page sent with a question as an image. Immutable.
@interface SKAskPageImage : NSObject
- (instancetype)initWithPageIndex:(NSUInteger)pageIndex pageLabel:(NSString *)pageLabel JPEGData:(NSData *)JPEGData NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@property (nonatomic, readonly) NSUInteger pageIndex;
@property (nonatomic, readonly, copy) NSString *pageLabel;
@property (nonatomic, readonly, copy) NSData *JPEGData;
@end

/// How long an answer the question asks for (English heuristics; anything
/// unrecognised is Brief).
typedef NS_ENUM(NSInteger, SKAskAnswerStyle) {
    SKAskAnswerStyleBrief,    // the default: a sentence or two, a few bullets at most
    SKAskAnswerStyleDetailed  // the user asked for depth: "explain in detail", "summarise the chapter"...
};

/// What part of the document a question is about (English heuristics).
typedef NS_ENUM(NSInteger, SKAskQuestionScope) {
    SKAskQuestionScopeGeneral,       // anything; retrieval by relevance
    SKAskQuestionScopeCurrentPage,   // "this page", "this section", "explain this", "here"
    SKAskQuestionScopeWholeDocument  // "what is this paper about", "main argument", "who wrote it"
};

/// The Messages API endpoint and the API version this code was written
/// against (https://platform.claude.com/docs/en/api/versioning).
extern NSString * const SKAskMessagesEndpointURLString; // https://api.anthropic.com/v1/messages
extern NSString * const SKAskAnthropicVersion;          // 2026-10-21

/// Builds the JSON body of a streaming Messages API request. Pure Foundation.
///
/// Shape (see the .m file for the doc pages behind each choice):
///
///     {
///       "model": "<model>",
///       "max_tokens": 8192,                                      // 16000 for Detailed
///       "stream": true,
///       "system": "<study assistant prompt>",
///       "thinking": {"type": "adaptive", "display": "omitted"},  // known models only
///       "output_config": {"effort": "low"},                      // "medium" for Detailed; known models only
///       "messages": [
///         {"role": "user", "content": "<earlier question>"},       // earlier turns,
///         {"role": "assistant", "content": "<earlier answer>"},    // plain text
///         {"role": "user", "content": [
///           {"type": "document",
///            "source": {"type": "text", "media_type": "text/plain", "data": "<chunk text>"},
///            "title": "Page 12 (excerpt)",                     // "(full page)" when whole
///            "citations": {"enabled": true}},
///           ...one per chunk, in document order...,
///           {"type": "text", "text": "<reader position, if known>\n\n<question>"}
///         ]}
///       ]
///     }
@interface SKAskRequestBuilder : NSObject

/// Most recent earlier turns sent with a question.
+ (NSUInteger)maximumHistoryTurns;

+ (NSString *)systemPrompt;
/// The system prompt plus a paragraph about attached page images, used only
/// when a request carries images (`withPageImages` NO gives +systemPrompt).
+ (NSString *)systemPromptWithPageImages:(BOOL)withPageImages;
/// Pages Only mode (round 9): +systemPrompt without what concerns the chat
/// panel (its length, shape and formatting rules, and "do not write page
/// references"); the mode's paragraph says how to write instead.
+ (NSString *)pagesOnlySystemPrompt;
+ (NSString *)systemPromptWithPageImages:(BOOL)withPageImages pagesOnly:(BOOL)pagesOnly;
/// The paragraph added for page images.
+ (NSString *)pageImagesPromptParagraph;
/// Its Pages Only form, without "the one page reference you write yourself".
+ (NSString *)pagesOnlyPageImagesPromptParagraph;
/// The sentence on page references "(p. 12)", part of every mode's page
/// paragraph.
+ (NSString *)pageReferencesSentence;
/// The paragraph that lets Claude make pages (<skim_page> sections), for
/// Automatic, WhenAsked or PagesOnly; nil for Off. With PagesOnly (and the
/// typesetter available) the request's system prompt starts with
/// +pagesOnlySystemPrompt instead of +systemPrompt. Without the typesetter
/// a PagesOnly request is Automatic's: no pages at all.
+ (nullable NSString *)workPagesPromptParagraphForMode:(SKAskWorkPagesMode)mode;
/// Earlier work pages kept in the history: the newest this many sections.
+ (NSUInteger)maximumHistoryWorkPages; // 3

+ (SKAskAnswerStyle)answerStyleForQuestion:(NSString *)question;
+ (SKAskQuestionScope)scopeForQuestion:(NSString *)question;
/// Effort for a model and style (nil for unknown models: API default).
+ (nullable NSString *)effortForModel:(NSString *)model style:(SKAskAnswerStyle)style;
+ (NSInteger)maxTokensForStyle:(SKAskAnswerStyle)style;

/// Title of the document block for a chunk: "Page 12 (excerpt)",
/// "Page iv (excerpt)" (the chunk's label), or with `wholePage` "Page 12
/// (full page)". +titleForChunk: is the excerpt form.
+ (NSString *)titleForChunk:(SKAskChunk *)chunk;
+ (NSString *)titleForChunk:(SKAskChunk *)chunk wholePage:(BOOL)wholePage;
/// The text block that says which sections are included in full.
+ (NSString *)includedSectionsTextForSections:(NSArray<SKAskOutlineEntry *> *)sections wholePageIndexes:(NSIndexSet *)wholePageIndexes;

/// The chunks that become document blocks: `chunks` without those whose text
/// is empty or only whitespace, in the given order, with consecutive chunks of
/// the same page that overlap or touch merged into one chunk (whose text is
/// still exactly the page substring at its pageRange). Document index i in the
/// API's citations refers to element i of this array.
+ (NSArray<SKAskChunk *> *)documentChunksForChunks:(NSArray<SKAskChunk *> *)chunks;

/// The request body. `chunks` should be in document order; only
/// `documentChunksForChunks:` of them are sent. `previousAnswers` are the
/// finished earlier turns, oldest first; the last `maximumHistoryTurns`
/// with non-empty text are sent as plain text.
+ (NSDictionary<NSString *, id> *)requestBodyForQuestion:(NSString *)question
                                                  chunks:(NSArray<SKAskChunk *> *)chunks
                                         previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                                   model:(NSString *)model;

/// The full form. `readerPageLabel` is the label of the page the reader is
/// looking at ("12", "iv"), or nil when unknown; it is put in front of the
/// question so "this page" can be resolved. The style (effort, max_tokens)
/// comes from +answerStyleForQuestion:.
+ (NSDictionary<NSString *, id> *)requestBodyForQuestion:(NSString *)question
                                                  chunks:(NSArray<SKAskChunk *> *)chunks
                                         previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                                   model:(NSString *)model
                                         readerPageLabel:(nullable NSString *)readerPageLabel;

+ (nullable NSData *)requestDataForQuestion:(NSString *)question
                                     chunks:(NSArray<SKAskChunk *> *)chunks
                            previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                      model:(NSString *)model
                            readerPageLabel:(nullable NSString *)readerPageLabel
                                      error:(NSError **)error;

/// With page images (PAGE-IMAGES.md, "Request shape"). In the last user
/// message, after the document blocks and before the question, each image
/// in page order (sorted here, one per page) as two blocks:
///     {"type": "text", "text": "Image of page <label>:"}
///     {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "<base64>"}}
/// and the system prompt gains +pageImagesPromptParagraph. Earlier turns
/// never carry images. With nil or no images the body is exactly that of
/// the method above.
+ (NSDictionary<NSString *, id> *)requestBodyForQuestion:(NSString *)question
                                                  chunks:(NSArray<SKAskChunk *> *)chunks
                                         previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                                   model:(NSString *)model
                                         readerPageLabel:(nullable NSString *)readerPageLabel
                                              pageImages:(nullable NSArray<SKAskPageImage *> *)pageImages;

+ (nullable NSData *)requestDataForQuestion:(NSString *)question
                                     chunks:(NSArray<SKAskChunk *> *)chunks
                            previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                      model:(NSString *)model
                            readerPageLabel:(nullable NSString *)readerPageLabel
                                 pageImages:(nullable NSArray<SKAskPageImage *> *)pageImages
                                      error:(NSError **)error;

/// With work pages (CLAUDE-PAGES.md). Pages are enabled when `workPagesMode`
/// is not Off and `typesetterAvailable` (the typesetter is Mac-only, so the
/// caller passes +[SKAskPageTypesetter isAvailable]). Enabled: the system
/// prompt gains +workPagesPromptParagraphForMode:. History: an earlier answer
/// is sent as Claude wrote it (its rawText) with only the newest
/// +maximumHistoryWorkPages sections of the conversation kept and older ones
/// removed; with pages disabled, all are removed. An answer without sections
/// is sent as its `text`, as before. No `tools` are ever sent. Disabled and
/// no sections in the conversation: exactly the body of the method above.
+ (NSDictionary<NSString *, id> *)requestBodyForQuestion:(NSString *)question
                                                  chunks:(NSArray<SKAskChunk *> *)chunks
                                         previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                                   model:(NSString *)model
                                         readerPageLabel:(nullable NSString *)readerPageLabel
                                              pageImages:(nullable NSArray<SKAskPageImage *> *)pageImages
                                           workPagesMode:(SKAskWorkPagesMode)workPagesMode
                                     typesetterAvailable:(BOOL)typesetterAvailable;

+ (nullable NSData *)requestDataForQuestion:(NSString *)question
                                     chunks:(NSArray<SKAskChunk *> *)chunks
                            previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                      model:(NSString *)model
                            readerPageLabel:(nullable NSString *)readerPageLabel
                                 pageImages:(nullable NSArray<SKAskPageImage *> *)pageImages
                              workPagesMode:(SKAskWorkPagesMode)workPagesMode
                        typesetterAvailable:(BOOL)typesetterAvailable
                                      error:(NSError **)error;

/// Round 6, reading more of the document (Tests/tool-loop-shapes.md). With
/// `tools` (More When Needed): the request carries them, the system prompt
/// gains +readingPromptParagraph, and `documentMapText` is the first block of
/// the question's message. nil or empty `tools`: exactly the method above
/// (Passages Only, the round-5 request). Build this once per question; later
/// rounds append with +requestBodyByAppendingRoundToBody:… so that system,
/// tools and every earlier message stay byte for byte the same.
+ (NSDictionary<NSString *, id> *)requestBodyForQuestion:(NSString *)question
                                                  chunks:(NSArray<SKAskChunk *> *)chunks
                                         previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                                   model:(NSString *)model
                                         readerPageLabel:(nullable NSString *)readerPageLabel
                                              pageImages:(nullable NSArray<SKAskPageImage *> *)pageImages
                                           workPagesMode:(SKAskWorkPagesMode)workPagesMode
                                     typesetterAvailable:(BOOL)typesetterAvailable
                                         documentMapText:(nullable NSString *)documentMapText
                                                   tools:(nullable NSArray<NSDictionary *> *)tools;

/// The full form (round 9). `wholePageIndexes`: zero-based pages whose
/// document block is the page's whole text (+[SKAskToolDispatcher
/// wholePageIndexesForDocumentChunks:index:]); their blocks are titled
/// "Page N (full page)", all others "Page N (excerpt)" (also in Passages
/// Only). `includedSections`: sections sent whole; with tools, a text block
/// (+includedSectionsTextForSections:wholePageIndexes:) goes after the map
/// and before the documents. nil for both: the method above.
+ (NSDictionary<NSString *, id> *)requestBodyForQuestion:(NSString *)question
                                                  chunks:(NSArray<SKAskChunk *> *)chunks
                                         previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                                   model:(NSString *)model
                                         readerPageLabel:(nullable NSString *)readerPageLabel
                                              pageImages:(nullable NSArray<SKAskPageImage *> *)pageImages
                                           workPagesMode:(SKAskWorkPagesMode)workPagesMode
                                     typesetterAvailable:(BOOL)typesetterAvailable
                                         documentMapText:(nullable NSString *)documentMapText
                                                   tools:(nullable NSArray<NSDictionary *> *)tools
                                        wholePageIndexes:(nullable NSIndexSet *)wholePageIndexes
                                        includedSections:(nullable NSArray<SKAskOutlineEntry *> *)includedSections;

/// The paragraph about the map and the tools.
+ (NSString *)readingPromptParagraph;

/// The next round of a tool loop: `body` (the previous round's request, not
/// modified) with the assistant turn exactly as received and a user turn of
/// tool_result blocks appended, a top-level automatic `cache_control`, and,
/// for the last round, `tool_choice` none (tools stay as they were).
+ (NSDictionary<NSString *, id> *)requestBodyByAppendingRoundToBody:(NSDictionary<NSString *, id> *)body
                                                   assistantContent:(NSArray<NSDictionary *> *)assistantContent
                                                        toolResults:(NSArray<NSDictionary *> *)toolResults
                                                          lastRound:(BOOL)lastRound;

/// The same, serialized as UTF-8 JSON.
+ (nullable NSData *)requestDataForQuestion:(NSString *)question
                                     chunks:(NSArray<SKAskChunk *> *)chunks
                            previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers
                                      model:(NSString *)model
                                      error:(NSError **)error;

/// The text used to retrieve passages for `question`. For a short or
/// referential follow-up ("why?", "what about the second one?") the previous
/// question is prepended so retrieval has something to go on.
+ (NSString *)retrievalQueryForQuestion:(NSString *)question
                       previousQuestion:(nullable NSString *)previousQuestion;

@end

NS_ASSUME_NONNULL_END
