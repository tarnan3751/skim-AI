//
//  SKAskPagesListController.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Claude's pages in the contents pane's third tab: a section pinned above
//  the document's thumbnails, one row per work page, oldest at the top, and
//  one hairline under the last row. A row is made of the thumbnail table's
//  own views, taken from that table's nib prototypes: its image cell (with
//  a spinner or a warning on the thumbnail), its page-number cell showing
//  1, 2, 3, ... in the list's order, and its row view with the rounded
//  selection. No title in the row: the title is its tool tip. The thumbnail
//  is the top of the page cut to the document's page proportions. Main
//  thread only.
//
//  Identifiers for the self-test: SKAskPagesPinnedSection (the section),
//  SKAskPagesTable (its table), and in both placements the cells
//  SKAskPageThumbnailCell (image column) and SKAskPageNumberCell (page column).
//
//  With Claude's pages After the Last Page the section is not shown; the
//  controller still holds the pages and makes their thumbnails, row objects
//  and cell views for the thumbnail table itself, by the same code.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskPagesListController, SKAskWorkPage, SKTableView;

/// The hairline under the section's rows.
extern const CGFloat SKAskPagesSectionHairlineHeight;

@protocol SKAskPagesListControllerDelegate <NSObject>
/// The reader picked a row: a click (also on the row already selected), a
/// selection made with the keyboard, or Return. Never sent for a selection
/// made through -selectPage: or -setPages:.
- (void)askPagesListController:(SKAskPagesListController *)controller activatePage:(SKAskWorkPage *)page;
/// "Save as PDF…" in a row's context menu; only for a Ready page.
- (void)askPagesListController:(SKAskPagesListController *)controller savePageAsPDF:(SKAskWorkPage *)page;
@optional
/// A listed page started or stopped being replaced by a new version (its
/// spinner). Ready and Failed come through the session's notifications.
- (void)askPagesListController:(SKAskPagesListController *)controller pageDidChangeStatus:(SKAskWorkPage *)page;
@end

@interface SKAskPagesListController : NSObject

/// The table copies its look (highlight style, background, spacing, column
/// widths) from `templateTableView`, Skim's thumbnail table; the thumbnail
/// column is narrower only where our clip is narrower than that table needs.
- (instancetype)initWithTemplateTableView:(nullable NSTableView *)templateTableView NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// The pinned section: the list's scroll view over the hairline. Its owner
/// places it and sets its height (at most the content height plus the
/// hairline); the list scrolls inside it when it is shorter.
@property (nonatomic, readonly) NSView *sectionView;
@property (nonatomic, readonly) NSScrollView *scrollView;
@property (nonatomic, readonly) SKTableView *tableView;

/// Height of all rows (the section adds the hairline), and a handler called
/// whenever it may have changed: pages, row heights, column width. It may
/// be called during layout.
@property (nonatomic, readonly) CGFloat contentHeight;
@property (nonatomic, nullable, copy) void (^contentHeightDidChangeHandler)(void);

/// Gives the newest version of a page (the session's
/// -currentVersionOfWorkPage:), so the selection follows a page to the
/// version that replaces it. Without it, a page is its own newest version.
@property (nonatomic, nullable, copy) SKAskWorkPage * (^currentVersionOfPageHandler)(SKAskWorkPage *page);

@property (nonatomic, nullable, weak) id <SKAskPagesListControllerDelegate> delegate;

/// Height over width of the document's pages: the thumbnails show the top
/// of each page cut to it. Letter until set.
@property (nonatomic) CGFloat pageAspectRatio;

/// At most this many rows are shown at a time: the document's page count,
/// the reader's own rule. 0: no limit. See -preferredHeightWithMaximumHeight:.
@property (nonatomic) NSUInteger maximumVisibleRows;

/// The height of the section's rows: all of them with the table's padding
/// above the first and below the last, or, with more rows than
/// maximumVisibleRows, that many whole rows under the padding above the
/// first; if that fits in maximumHeight, else maximumHeight (the section
/// then scrolls). 0 without pages. The hairline is not included.
- (CGFloat)preferredHeightWithMaximumHeight:(CGFloat)maximumHeight;

/// The hairline under the rows; hidden when the section fills the pane, as
/// there is nothing under it to separate.
@property (nonatomic) BOOL showsHairline;

/// Call once the section's height is set and laid out: keeps the top of a
/// row at the top, and brings a row selected with -selectPage: into view.
- (void)settleScrollPosition;

/// Takes the thumbnail table's column widths again.
- (void)updateColumnsFromTemplate;

/// Call when the section has been put back into the pane and laid out: the
/// table makes its rows again.
- (void)reloadRows;

/// Reloads the list; the selected page stays selected if it is still there.
@property (nonatomic, copy) NSArray<SKAskWorkPage *> *pages;

/// The page changed state (Ready or Failed): new thumbnail and status.
- (void)pageDidChange:(SKAskWorkPage *)page;

/// Selects the page's row, without activating it, and has it brought into
/// view at the next -settleScrollPosition. nil deselects.
- (void)selectPage:(nullable SKAskWorkPage *)page;
@property (nonatomic, nullable, readonly) SKAskWorkPage *selectedPage;

// For Claude's rows in the thumbnail table (After the Last Page).

/// The page's thumbnail, as the rows of this list show it: the top of the
/// sheet in the document's page proportions, at Skim's thumbnail size.
/// Cached; drawn again when the thumbnail size or the screen scale changes.
- (nullable NSImage *)thumbnailForPage:(SKAskWorkPage *)page;
/// An object for the thumbnail table's content: `image` (the thumbnail) and
/// `label` (the number shown in the page column), the keys its cell views
/// are bound to, like an SKThumbnail.
- (id)thumbnailRowObjectForPage:(SKAskWorkPage *)page label:(NSString *)label;
/// The cell view of the page's row in `tv` (the thumbnail table, or this
/// list's table): in the image column the thumbnail table's own thumbnail
/// cell view with the spinner and the warning over it, in the page column
/// its own number cell view, without the mark. The title is the tool tip
/// of both.
- (nullable NSView *)viewForPage:(SKAskWorkPage *)page inTableView:(NSTableView *)tv rowObject:(nullable id)rowObject tableColumn:(nullable NSTableColumn *)tableColumn owner:(nullable id)owner;

@end

NS_ASSUME_NONNULL_END
