//
//  SKAskPageSectionSplitter.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Most pages taken from one reply; later sections are hidden and dropped.
extern const NSUInteger SKAskMaximumWorkPagesPerAnswer; // 4

/// One closed <skim_page> section of a reply.
@interface SKAskPageSection : NSObject
- (instancetype)initWithTitle:(nullable NSString *)title content:(NSString *)content rawRange:(NSRange)rawRange NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// The title attribute with entities decoded and whitespace trimmed; nil when missing or empty.
@property (nonatomic, readonly, copy, nullable) NSString *title;
/// The text between the tags, untrimmed (Markdown, LaTeX, svg fences). Untrusted.
@property (nonatomic, readonly, copy) NSString *content;
/// Range in the raw text, from the open tag's "<" to the end of the close
/// tag (or of the text, for a section closed by the end of the stream).
@property (nonatomic, readonly) NSRange rawRange;
@end

/// Splits a streamed reply into the chat text and the <skim_page> sections
/// Claude wrote in it (see CLAUDE-PAGES.md). Pure Foundation, incremental:
/// each -appendString: costs time proportional to the new text (plus the
/// length of a tag being held back), never a rescan from the start.
///
/// - Visible text: everything outside the sections, never ending in
///   whitespace: whitespace is held back until visible text follows it (so
///   a blank line before a final section neither shows nor appears and then
///   vanishes), and where a section was, one run of whitespace (the one
///   before it, else the one after it) separates the text on both sides. Characters that may be the
///   start of a tag ("<", "<ski", "</skim_pa") are held back until they are
///   known not to be one, so no partial tag ever reaches the chat. The
///   visible text only ever grows: each value is a prefix of every later one.
/// - Tags: case-insensitive name `skim_page`, whitespace allowed after "<",
///   "</" and around attributes; attributes in double, single or no quotes;
///   other attributes ignored; `>` inside a quoted value does not end the tag.
///   A self-closing `<skim_page .../>` is an empty section.
/// - Lenient: an open tag inside a section is text of that section (no
///   nesting); a close tag outside any section is dropped; a section that is
///   never closed becomes a page when the stream ends normally and is
///   dropped when it was cut off (`max_tokens`); either way its text never
///   shows in the chat.
/// - Sections with only whitespace, and those after the first
///   SKAskMaximumWorkPagesPerAnswer usable ones, are hidden but not pages.
@interface SKAskPageSectionSplitter : NSObject

- (void)appendString:(NSString *)string;
/// The stream ended. `truncated`: it was cut off (max_tokens or the context
/// window), so an unclosed section is dropped. Releases a held-back partial
/// tag as text. Later appends are ignored.
- (void)finishTruncated:(BOOL)truncated;

/// Everything appended so far, as written.
@property (nonatomic, readonly, copy) NSString *rawText;
@property (nonatomic, readonly, copy) NSString *visibleText;
/// The usable sections closed so far (at most SKAskMaximumWorkPagesPerAnswer), in order.
@property (nonatomic, readonly, copy) NSArray<SKAskPageSection *> *sections;
/// Every closed section, including empty and surplus ones (for history editing).
@property (nonatomic, readonly, copy) NSArray<SKAskPageSection *> *allSections;
/// YES while a section is open (its open tag is complete, its close tag not yet).
@property (nonatomic, readonly, getter=isInSection) BOOL inSection;
/// Characters of raw text hidden so far (sections, dropped tags, collapsed whitespace).
@property (nonatomic, readonly) NSUInteger hiddenLength;

/// The visible-text offset of raw offset `rawOffset`. Inside hidden text it
/// maps to the visible offset where the hidden text was; past the processed
/// text, to the end of the visible text.
- (NSUInteger)visibleOffsetForRawOffset:(NSUInteger)rawOffset;
/// `rawRange` in visible coordinates: the visible characters it covers
/// (inside a section: empty; straddling a section edge: clipped).
- (NSRange)visibleRangeForRawRange:(NSRange)rawRange;

/// Splits a whole string at once (finished, not truncated).
+ (instancetype)splitterForString:(NSString *)string;

/// `string` with every closed or unclosed section removed except the last
/// `keepCount` closed ones, and the hole closed up as in the visible text.
/// Text outside sections, stray tags included, is kept as written.
+ (NSString *)stringByRemovingSectionsFromString:(NSString *)string keepingLast:(NSUInteger)keepCount;

/// Number of closed sections (usable or not) in `string`.
+ (NSUInteger)numberOfSectionsInString:(NSString *)string;

@end

NS_ASSUME_NONNULL_END
