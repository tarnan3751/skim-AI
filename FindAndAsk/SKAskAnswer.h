//
//  SKAskAnswer.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskWorkPage;

/// A passage of the document that supports part of an answer. Immutable.
@interface SKAskCitation : NSObject

- (instancetype)initWithAnswerRange:(NSRange)answerRange
                          pageIndex:(NSUInteger)pageIndex
                          pageRange:(NSRange)pageRange
                          pageLabel:(NSString *)pageLabel
                          citedText:(NSString *)citedText NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Range in SKAskAnswer.text of the passage this citation supports.
@property (nonatomic, readonly) NSRange answerRange;
/// Zero-based page index of the cited passage.
@property (nonatomic, readonly) NSUInteger pageIndex;
/// Range of the cited passage in that page's string (UTF-16 units), suitable
/// for -[PDFPage selectionForRange:].
@property (nonatomic, readonly) NSRange pageRange;
@property (nonatomic, readonly, copy) NSString *pageLabel;
@property (nonatomic, readonly, copy) NSString *citedText;

@end

/// A snapshot of one answer. Immutable: while an answer streams, the session
/// hands out a new snapshot for every update.
@interface SKAskAnswer : NSObject

/// Same as the full initializer with empty image page arrays.
- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete;
/// `imagePageLabels` must have the same count as `imagePageIndexes` (missing
/// labels become pageIndex + 1, extra ones are dropped).
- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(nullable NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(nullable NSArray<NSString *> *)imagePageLabels;
/// The full initializer: also the work pages Claude made for this answer.
- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(nullable NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(nullable NSArray<NSString *> *)imagePageLabels
                       workPages:(nullable NSArray<SKAskWorkPage *> *)workPages;
/// `rawText`: the reply as Claude wrote it,
/// <skim_page> sections included; nil when it is the same as `text`.
- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(nullable NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(nullable NSArray<NSString *> *)imagePageLabels
                       workPages:(nullable NSArray<SKAskWorkPage *> *)workPages
                         rawText:(nullable NSString *)rawText;
/// Also the pages Claude read with the tools. Labels are aligned to the
/// indexes as for the image pages. No pre-fetched pages.
- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(nullable NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(nullable NSArray<NSString *> *)imagePageLabels
                       workPages:(nullable NSArray<SKAskWorkPage *> *)workPages
                         rawText:(nullable NSString *)rawText
                 readPageIndexes:(nullable NSArray<NSNumber *> *)readPageIndexes
                  readPageLabels:(nullable NSArray<NSString *> *)readPageLabels;
/// The designated initializer: also the pages whose full text went out with
/// the question (sorted and made unique here).
- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(nullable NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(nullable NSArray<NSString *> *)imagePageLabels
                       workPages:(nullable NSArray<SKAskWorkPage *> *)workPages
                         rawText:(nullable NSString *)rawText
                 readPageIndexes:(nullable NSArray<NSNumber *> *)readPageIndexes
                  readPageLabels:(nullable NSArray<NSString *> *)readPageLabels
           prefetchedPageIndexes:(nullable NSArray<NSNumber *> *)prefetchedPageIndexes NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly, copy) NSString *question;
/// The answer so far. Plain prose that may contain light Markdown
/// (**bold**, `code`, "- " bullets, numbered lists). No citation markers:
/// those come from `citations`.
@property (nonatomic, readonly, copy) NSString *text;
/// Sorted by answerRange.location. While streaming, only ever grows.
@property (nonatomic, readonly, copy) NSArray<SKAskCitation *> *citations;
@property (nonatomic, readonly, getter=isComplete) BOOL complete;
/// Zero-based indexes (NSNumber) of the pages whose images were sent with
/// this question, in page order. Empty when none were sent.
@property (nonatomic, readonly, copy) NSArray<NSNumber *> *imagePageIndexes;
/// The display labels of those pages, same order and count.
@property (nonatomic, readonly, copy) NSArray<NSString *> *imagePageLabels;
/// Zero-based indexes of the pages whose text Claude fetched itself while
/// answering (read_pages, read_section, search_document hits), sorted,
/// each once. Empty when none. Pages shown as images through view_page
/// join imagePageIndexes instead.
@property (nonatomic, readonly, copy) NSArray<NSNumber *> *readPageIndexes;
/// The labels of those pages, same order and count.
@property (nonatomic, readonly, copy) NSArray<NSString *> *readPageLabels;
/// Zero-based indexes, in page order, each once, of the pages whose full
/// text went out with the question itself (document blocks titled
/// "Page N (full page)"): pages the question names ("pages 4-8"), the pages
/// of a section it names by its title, and pages that retrieval happened to
/// send whole. Empty when only excerpts were sent. Pages Claude fetched
/// later with the tools are in readPageIndexes instead.
@property (nonatomic, readonly, copy) NSArray<NSNumber *> *prefetchedPageIndexes;
/// The pages Claude made for this answer, in the order made. Empty when none.
@property (nonatomic, readonly, copy) NSArray<SKAskWorkPage *> *workPages;
/// The reply as Claude wrote it, with its <skim_page> sections (and without
/// the "cut short" note or the "Made a page" line, which the app adds to
/// `text`). Used for the conversation history only; show `text`.
@property (nonatomic, readonly, copy) NSString *rawText;

@end

NS_ASSUME_NONNULL_END
