//
//  SKMainWindowController_AskPages.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Claude's Pages in the main window: the third tab of the contents pane,
//  the overlay that shows a page on top of the PDF, and the contents pane
//  opening with the Find and Ask bar. Everything lives in memory, in this
//  window, for as long as the conversation does.
//
//  With Claude's pages After the Last Page (SKAskSettings pagesPlacement)
//  there is no third tab: the pages are rows of the thumbnail table after
//  the document's last page, numbered on, in the contents pane only. Rows
//  0 ..< [thumbnails count] are the document's, the rows after them Claude's
//  (-isAskPageThumbnailRow:, the one place that knows it). The table's
//  content is bound to askThumbnailTableContents instead of thumbnails then.
//

#import <Cocoa/Cocoa.h>
#import "SKMainWindowController.h"
#import "SKAskPagesListController.h"
#import "SKAskPageOverlayView.h"

NS_ASSUME_NONNULL_BEGIN

@class SKAskWorkPage;

/// The main controller's key the thumbnail table's content is bound to while
/// Claude's pages are After the Last Page.
extern NSString * const SKAskThumbnailTableContentsKey;

@interface SKMainWindowController (SKAskPages) <SKAskPagesListControllerDelegate, SKAskPageOverlayViewDelegate>

/// Shows the page over the PDF (not over the bars or the side panes) and
/// selects it in the Claude's Pages tab. Beeps in presentation mode.
- (void)showAskWorkPage:(SKAskWorkPage *)page;
/// Shows the PDF again. Does nothing when no page is shown.
- (void)hideAskWorkPage;
@property (nonatomic, nullable, readonly) SKAskWorkPage *displayedAskWorkPage;
/// Opens the contents pane if it is closed and selects the Claude's Pages tab.
- (void)selectAskPagesTab;
/// YES while the contents pane is open because a Find or Find and Ask bar
/// opened it; removing the last bar then closes it. For the self-test.
@property (nonatomic, readonly) BOOL leftSidePaneOpenedByTopBar;

// For SKMainWindowController's own files.

/// With `animate` NO when something else is about to animate around the bar.
- (void)hideAskWorkPageAnimating:(BOOL)animate;
/// Right after the Find and Ask controller is created.
- (void)askPagesDidCreateFindAskController;
/// The Find or the Find and Ask bar is about to be added to the window, also
/// as the second half of a swap: opens a closed contents pane. A pane that is
/// already open, and the memory of who opened it, are left as they are.
- (void)topBarWillShowOpeningLeftSidePane;
/// The last bar left the slot (not on a swap): closes the contents pane if a
/// bar opened it and the reader has not closed it since.
- (void)topBarDidHideClosingLeftSidePaneAllowingAnimation:(BOOL)allowAnimation;
/// A bar was added to or removed from the slot over the PDF.
- (void)askPagesTopBarsDidChange;
/// The contents pane was collapsed or expanded, by anyone.
- (void)askPagesLeftSidePaneDidShowOrHide;
/// The document was read again (reload): page count and proportions.
- (void)askPagesDocumentDidChange;
/// Action of the document thumbnail table.
- (IBAction)askPagesThumbnailTableClicked:(nullable id)sender;

// Claude's pages After the Last Page: rows of the thumbnail table.

/// The document's thumbnails, then one row object per page of Claude's (see
/// -[SKAskPagesListController thumbnailRowObjectForPage:label:]); just the
/// thumbnails at the Top, in presentation, or without document thumbnails.
/// KVO-compliant; follows `thumbnails`.
@property (nonatomic, readonly) NSArray *askThumbnailTableContents;
/// YES for a row of the thumbnail table that is not a page of the document
/// but one of Claude's. Always NO at the Top.
- (BOOL)isAskPageThumbnailRow:(NSInteger)row;
/// The page of Claude's a row of the thumbnail table shows; nil for a row of
/// the document (and at the Top).
- (nullable SKAskWorkPage *)askWorkPageAtThumbnailRow:(NSInteger)row;
/// The thumbnail table's row of the page (or of its newest version); -1 when
/// it has none (and at the Top).
- (NSInteger)thumbnailRowOfAskWorkPage:(nullable SKAskWorkPage *)page;

// For Skim's thumbnail table code: each is called only for a row for which
// -isAskPageThumbnailRow: is YES.

/// The cell view of the row (the table's own views, see SKAskPagesListController).
- (nullable NSView *)viewForAskPageThumbnailRow:(NSInteger)row tableColumn:(nullable NSTableColumn *)tableColumn;
/// The size of the row's thumbnail, for the row height a document row of
/// that thumbnail size has.
- (NSSize)sizeOfAskPageThumbnailAtRow:(NSInteger)row;
/// The reader selected or clicked the row: its page opens over the document.
- (void)activateAskPageThumbnailRow:(NSInteger)row;
/// The row's context menu: "Save as PDF…" alone.
- (void)addItemsForAskPageThumbnailRow:(NSInteger)row toMenu:(NSMenu *)menu;
- (IBAction)saveAskPageFromThumbnailMenu:(nullable id)sender;
- (BOOL)validateSaveAskPageFromThumbnailMenuItem:(NSMenuItem *)menuItem;
/// The widest of Claude's page numbers as measured with `cell` (the page
/// column's data cell), at most `maxWidth`; 0 without rows of Claude's.
- (CGFloat)widthOfAskPageNumbersWithCell:(NSCell *)cell maximumWidth:(CGFloat)maxWidth;

// For SKMainWindowController's own files.

/// SKAskPagesPlacementKey changed in user defaults.
- (void)askPagesPlacementDidChange;
/// Puts Claude's rows into, or takes them out of, the thumbnail table as the
/// setting and the interaction mode say, with the pages as they are now, and
/// puts back the one selection. Does nothing at the Top.
- (void)updateAskThumbnailRows;
/// At the end of -resetThumbnails (selection changes still ignored): an open
/// page of Claude's keeps its row selected.
- (void)askPagesThumbnailsDidReset;
/// The thumbnail size or the screen scale may have changed.
- (void)askPagesThumbnailRenderingDidChange;
/// Presentation mode was entered or left.
- (void)askPagesInteractionModeDidChange;

@end

NS_ASSUME_NONNULL_END
