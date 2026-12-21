//
//  SKAskMarkdown.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Pure Foundation: turns the light Markdown of an answer into plain text plus
//  style spans, and plans where citation references go. The bar applies the
//  AppKit attributes (SKFindAskController.m).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SKAskMarkdownSpanType) {
    SKAskMarkdownSpanTypeBold,     // **bold**
    SKAskMarkdownSpanTypeCode,     // `code`, or a line inside a ``` fence
    SKAskMarkdownSpanTypeHeading,  // "# Heading" line, rendered as a bold line
    SKAskMarkdownSpanTypeListItem, // "- item", "* item", "+ item" or "1. item" line
    SKAskMarkdownSpanTypeItalic    // *italic* or _italic_ (underscores only at word boundaries)
};

@interface SKAskMarkdownSpan : NSObject

- (instancetype)initWithType:(SKAskMarkdownSpanType)type range:(NSRange)range level:(NSUInteger)level NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) SKAskMarkdownSpanType type;
/// Range in the rendered string. For headings and list items: the whole line,
/// without its line break. A list item starts with its marker and a tab
/// ("\u2022\t" or "12.\t"), so a paragraph style with a tab stop gives a
/// hanging indent.
@property (nonatomic, readonly) NSRange range;
/// Nesting level of a list item (0 based, from the indentation), or the
/// number of # of a heading. 0 otherwise.
@property (nonatomic, readonly) NSUInteger level;

@end

/// Forgiving light-Markdown renderer. Recognised: **bold**, *italic* and
/// _italic_ (not inside words, so snake_case stays), [text](url) (shown as
/// its text), `inline code`,
/// "- " / "* " / "+ " bullets and "1. " / "1) " numbered items (as list items),
/// "# " to "###### " headings, and ``` fences (lines between them are code).
/// Everything else stays literal. Never fails on any input.
@interface SKAskMarkdownRendering : NSObject

/// `partial` is YES while the text is still streaming: then an unclosed **, *, _ or `
/// on the last line styles the rest of that line instead of showing the
/// marker, a lone trailing * (half of a **) is hidden, and a last line that is
/// so far only the start of a block marker ("-", "##", "3.", "``") is hidden,
/// so text does not flicker between literal and styled while it arrives.
+ (instancetype)renderingWithMarkdown:(NSString *)markdown partial:(BOOL)partial;

- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly, copy) NSString *string;
/// In order of their start. Bold and code spans can lie inside list item and
/// heading spans.
@property (nonatomic, readonly, copy) NSArray<SKAskMarkdownSpan *> *spans;

/// The index in `string` where the character at `sourceIndex` of the Markdown
/// ended up (or would have been, for removed markers). Indexes at or past the
/// end of the source map to the end of `string`.
- (NSUInteger)renderedIndexForSourceIndex:(NSUInteger)sourceIndex;

@end

/// Where to put one citation reference in an answer.
@interface SKAskCitationMark : NSObject

- (instancetype)init NS_UNAVAILABLE;

/// Insertion point in the answer's (Markdown) text: after the cited passage,
/// before any whitespace that ends it.
@property (nonatomic, readonly) NSUInteger sourceIndex;
/// Index of the citation this mark stands for, in the arrays passed in.
@property (nonatomic, readonly) NSUInteger citationIndex;
@property (nonatomic, readonly) NSUInteger pageIndex;

/// Plans the marks for citations given as parallel arrays (answer ranges as
/// NSValue ranges, zero-based page indexes as NSNumbers, page ranges as NSValue
/// ranges), sorted by answer range location. Consecutive citations of the same
/// passage are merged into one mark after the last of them; consecutive
/// citations of the same page that end at the same place are merged too.
/// Ranges are clamped to the text. Returns marks sorted by sourceIndex.
+ (NSArray<SKAskCitationMark *> *)marksForText:(NSString *)text
                                  answerRanges:(NSArray<NSValue *> *)answerRanges
                                   pageIndexes:(NSArray<NSNumber *> *)pageIndexes
                                    pageRanges:(NSArray<NSValue *> *)pageRanges;

@end

NS_ASSUME_NONNULL_END
