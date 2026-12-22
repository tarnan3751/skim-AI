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

#import <Cocoa/Cocoa.h>
#import "SKMainWindowController.h"
#import "SKAskPagesListController.h"
#import "SKAskPageOverlayView.h"

NS_ASSUME_NONNULL_BEGIN

@class SKAskWorkPage;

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

@end

NS_ASSUME_NONNULL_END
