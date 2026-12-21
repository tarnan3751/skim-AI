//
//  SKAskAnswer.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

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
                 imagePageLabels:(nullable NSArray<NSString *> *)imagePageLabels NS_DESIGNATED_INITIALIZER;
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

@end

NS_ASSUME_NONNULL_END
