//
//  SKAskWorkPage.h
//  Skim Find and Ask
//
//  A page Claude made for the reader (a <skim_page> section of a reply): a
//  diagram, a worked derivation, a table; in Pages Only mode, every answer.
//  Kept in memory only, for as long as the conversation lives.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SKAskWorkPageState) {
    SKAskWorkPageStatePending,   // the content has arrived and is being typeset
    SKAskWorkPageStateReady,     // PDFData holds the typeset page
    SKAskWorkPageStateFailed     // it could not be typeset; `content` can still be shown as text
};

/// Changes state on the main thread only; the session posts
/// SKAskSessionWorkPagesDidChangeNotification after every change.
@interface SKAskWorkPage : NSObject

- (instancetype)initWithNumber:(NSUInteger)number
                         title:(NSString *)title
                       content:(NSString *)content
                      question:(NSString *)question;
/// `madeFromReplyText`: Pages Only mode, Claude wrote no page and the
/// session made this one from the reply's text.
- (instancetype)initWithNumber:(NSUInteger)number
                         title:(NSString *)title
                       content:(NSString *)content
                      question:(NSString *)question
             madeFromReplyText:(BOOL)madeFromReplyText NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// The key two pages' titles are compared by: trimmed, runs of white space
/// collapsed to one space, case folded. A page with the same key as an
/// earlier one of the conversation is a new version of it.
+ (NSString *)comparisonKeyForTitle:(NSString *)title;
@property (nonatomic, readonly, copy) NSString *titleComparisonKey;

/// A page title made from a question (the fallback page of Pages Only mode):
/// the question on one line, shortened at a word boundary to about 60
/// characters with "…", a trailing "?" kept; never empty.
+ (NSString *)titleForQuestion:(NSString *)question;

/// 1-based, in the order the pages were made; unique within a conversation.
@property (nonatomic, readonly) NSUInteger number;
/// Never empty ("Page <number>" when Claude gave none).
@property (nonatomic, readonly, copy) NSString *title;
/// What Claude wrote: Markdown with LaTeX math and svg fences. Untrusted.
@property (nonatomic, readonly, copy) NSString *content;
/// The question the page was made for.
@property (nonatomic, readonly, copy) NSString *question;

@property (nonatomic, readonly) SKAskWorkPageState state;
/// The typeset page (PDF, 612 pt wide, one continuous page); nil unless Ready.
@property (nonatomic, readonly, copy, nullable) NSData *PDFData;
/// Why typesetting failed; nil unless Failed.
@property (nonatomic, readonly, strong, nullable) NSError *error;
/// What happened to each figure on the page, in page order, as PageKit
/// reported it: dictionaries with "kind" (NSString: svg, mermaid, dot,
/// vega-lite, pseudocode, tikz, or highlight/mhchem for a library that did
/// not load), "ok" (NSNumber BOOL), "ms" (NSNumber) and "note" (NSString,
/// empty or why it fell back). Empty until the page has been typeset, and
/// when the page has no figures.
@property (nonatomic, readonly, copy) NSArray<NSDictionary<NSString *, id> *> *figureReport;

/// Made by the session from the reply's text (Pages Only mode, no page in
/// the reply).
@property (nonatomic, readonly) BOOL madeFromReplyText;
/// YES while a new version of this page (same title) is being written or
/// typeset; the page stays in the session's workPages and openable until the
/// new version is Ready. KVO-observable, changed on the main thread.
@property (nonatomic, readonly, getter=isBeingReplaced) BOOL beingReplaced;
/// The references to document pages on the typeset page, from the
/// typesetter: dictionaries with "page" (zero-based document page index),
/// "x", "y", "w", "h" (NSNumber, PDF points of the typeset page, origin at
/// the bottom left). A reference wrapped over two lines gives two entries.
/// Empty when none, and until the page is Ready.
@property (nonatomic, readonly, copy) NSArray<NSDictionary<NSString *, NSNumber *> *> *pageLinks;

/// For the session only. A page leaves Pending once; later calls are ignored.
- (void)markReadyWithPDFData:(NSData *)PDFData;
- (void)markFailedWithError:(nullable NSError *)error;
/// For the session only: the report that came with the typeset page.
- (void)setFigureReport:(nullable NSArray<NSDictionary<NSString *, id> *> *)figureReport;
/// For the session only, before -markReadyWithPDFData:. Entries that are not
/// dictionaries of five finite numbers with a page index and a positive
/// size are dropped.
- (void)setPageLinks:(nullable NSArray<NSDictionary<NSString *, NSNumber *> *> *)pageLinks;
/// For the session only (main thread; sends KVO notifications).
- (void)setBeingReplaced:(BOOL)beingReplaced;

@end

/// What -[SKAskWorkPageList addPage:…] did with a page.
typedef NS_ENUM(NSInteger, SKAskWorkPageListAddition) {
    SKAskWorkPageListAdded,            // a new page, appended to `pages`
    SKAskWorkPageListReplacedAtOnce,   // took the place of an earlier version from the same reply that was never Ready
    SKAskWorkPageListWaitingToReplace, // the earlier version stays listed, beingReplaced, until this one is Ready
    SKAskWorkPageListSuperseded        // the earlier one was itself a new version still being typeset; this one takes over
};

/// What -[SKAskWorkPageList pageDidFinishTypesetting:…] found.
typedef NS_ENUM(NSInteger, SKAskWorkPageListCompletion) {
    SKAskWorkPageListIgnored,           // not a page of the list (reset since, or superseded before it showed)
    SKAskWorkPageListChanged,           // a listed page is Ready or Failed
    SKAskWorkPageListReplaced,          // a new version is Ready and took the earlier one's place
    SKAskWorkPageListReplacementFailed  // a new version failed; the earlier one stays
};

/// The pages of a conversation with their versions (replacement by title,
/// ROUND9.md). Pure bookkeeping for the session; it changes the pages'
/// `beingReplaced` and nothing else, and posts nothing.
@interface SKAskWorkPageList : NSObject
/// Current versions, in order.
@property (nonatomic, readonly, copy) NSArray<SKAskWorkPage *> *pages;
/// The newest version of `page` (itself unless replaced or superseded).
- (SKAskWorkPage *)currentVersionOfPage:(SKAskWorkPage *)page;
/// Adds `page`. With `mayReplace`, a page with the same title key (a new
/// version still being typeset first, else a listed page) is its earlier
/// version, returned in `earlier`. `sameReply`: the pages of the reply
/// `page` belongs to (an earlier version among them that is still Pending
/// is replaced at once, and never shows).
- (SKAskWorkPageListAddition)addPage:(SKAskWorkPage *)page
                          mayReplace:(BOOL)mayReplace
                    pagesOfSameReply:(nullable NSArray<SKAskWorkPage *> *)sameReply
                             earlier:(SKAskWorkPage * _Nullable * _Nullable)earlier;
/// Call when `page` has left Pending. `other`: for Replaced and
/// ReplacementFailed, the earlier version.
- (SKAskWorkPageListCompletion)pageDidFinishTypesetting:(SKAskWorkPage *)page
                                                  other:(SKAskWorkPage * _Nullable * _Nullable)other;
/// Drops the pending replacements by any of `pages` (a question that was
/// stopped or failed); returns the earlier versions, no longer beingReplaced.
- (NSArray<SKAskWorkPage *> *)abandonReplacementsByPages:(NSArray<SKAskWorkPage *> *)pages;
/// The page waiting to be replaced by `page`, or nil.
- (nullable SKAskWorkPage *)pageReplacedBy:(SKAskWorkPage *)page;
- (BOOL)containsPage:(SKAskWorkPage *)page;
/// Forgets everything (New Conversation); listed pages being replaced are no
/// longer.
- (void)removeAllPages;
@end

NS_ASSUME_NONNULL_END
