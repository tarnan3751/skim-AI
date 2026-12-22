//
//  SKMainWindowController_AskPages.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKMainWindowController_AskPages.h"
#import <Quartz/Quartz.h>
#import "SKLeftSideViewController.h"
#import "SKFindAskController.h"
#import "SKFindController.h"
#import "SKTableView.h"
#import "SKAskSession.h"
#import "SKAskWorkPage.h"
#import "NSView_SKExtensions.h"
#import "NSWindow_SKExtensions.h"
#import "PDFPage_SKExtensions.h"
#import "NSMenu_SKExtensions.h"
#import "SKAskSettings.h"

#define MAX_FILE_NAME_LENGTH 100
// how soon a page that is ready to open by itself tries again while a mouse button is down
#define AUTO_OPEN_RETRY_DELAY 0.2
// Keeps the overlay's top below the title bar and the bars over the PDF:
// below 490 (the bar's answer height) and 500 (the window holding its size),
// so it can move the overlay but never the window.
#define OVERLAY_BELOW_BARS_PRIORITY 480.0

// SKFindAskController's answer panel (SKAskAnswerArea), also while it is
// hidden with height 0, when -answerView is nil
static NSString * const SKAskAnswerAreaIdentifier = @"SKAskAnswerArea";

NSString * const SKAskThumbnailTableContentsKey = @"askThumbnailTableContents";

// SKMainWindowController.m's own, for the page column's width
@interface SKMainWindowController (SKAskPagesMain)
- (void)updatePageColumnWidthForTableViews:(NSArray *)tvs;
@end

static NSView *SKAskDescendantWithIdentifier(NSView *view, NSString *identifier) {
    if ([[view identifier] isEqualToString:identifier])
        return view;
    for (NSView *subview in [view subviews]) {
        NSView *found = SKAskDescendantWithIdentifier(subview, identifier);
        if (found)
            return found;
    }
    return nil;
}

@implementation SKMainWindowController (SKAskPages)

@dynamic displayedAskWorkPage, leftSidePaneOpenedByTopBar, askThumbnailTableContents;

#pragma mark Helpers

- (NSArray<SKAskWorkPage *> *)askWorkPages {
    return findAskController ? [[findAskController session] workPages] : @[];
}

- (BOOL)isFindAskBarVisible {
    return findAskController && [findAskController isViewLoaded] && [[findAskController view] window] != nil;
}

- (BOOL)isTopBarVisible {
    return [self isFindAskBarVisible] || ([findController isViewLoaded] && [[findController view] window] != nil);
}

- (NSSplitViewItem *)leftSidePaneItem {
    return [[splitViewController splitViewItems] firstObject];
}

- (BOOL)mayAnimateAroundBar {
    return mwcFlags.isAnimatingFindBar == 0 && pendingTopBarController == nil;
}

// Our own opening and closing, told apart from the reader's in -askPagesLeftSidePaneDidShowOrHide
- (void)setLeftSidePaneCollapsedForAsk:(BOOL)collapsed animate:(BOOL)animate {
    NSSplitViewItem *item = [self leftSidePaneItem];
    if (item == nil || [item isCollapsed] == collapsed)
        return;
    mwcFlags.isChangingLeftSidePaneForAsk = 1;
    if (animate && [NSView shouldShowSlideAnimation])
        [[item animator] setCollapsed:collapsed];
    else
        [item setCollapsed:collapsed];
    mwcFlags.isChangingLeftSidePaneForAsk = 0;
}

// Opens a closed pane; if a bar is showing, removing the last bar closes it again.
- (void)openLeftSidePaneForAskAnimate:(BOOL)animate {
    if ([self interactionMode] == SKPresentationMode || [[self leftSidePaneItem] isCollapsed] == NO)
        return;
    [self setLeftSidePaneCollapsedForAsk:NO animate:animate && [self mayAnimateAroundBar] && [self hasOverview] == NO];
    if ([self isTopBarVisible])
        mwcFlags.topBarOpenedLeftSidePane = 1;
}

// Shows the tab, unless the find pane has the pane for search results: then
// the tab comes back when the search is cleared, as the other tabs do.
- (void)showAskPagesTabUnlessSearching {
    if ([leftSideController showsAskPagesSegment] == NO)
        return;
    if ([self displaysFindPane]) {
        [self willChangeValueForKey:@"leftSidePaneState"];
        mwcFlags.leftSidePaneState = SKSidePaneStateAskPages;
        [self didChangeValueForKey:@"leftSidePaneState"];
    } else {
        [self setLeftSidePaneState:SKSidePaneStateAskPages];
    }
}

#pragma mark API

- (void)selectAskPagesTab {
    if ([self interactionMode] == SKPresentationMode || [leftSideController showsAskPagesSegment] == NO)
        return;
    [self openLeftSidePaneForAskAnimate:YES];
    [self setLeftSidePaneState:SKSidePaneStateAskPages];
}

- (BOOL)leftSidePaneOpenedByTopBar {
    return mwcFlags.topBarOpenedLeftSidePane != 0;
}

- (SKAskWorkPage *)displayedAskWorkPage {
    return [askPageOverlay superview] ? [askPageOverlay page] : nil;
}

// Pages are held across time (rows, links, the overlay): always show the
// newest version, never one a replacement has dropped.
- (SKAskWorkPage *)currentVersionOfAskWorkPage:(SKAskWorkPage *)page {
    if (page == nil || findAskController == nil)
        return page;
    return [[findAskController session] currentVersionOfWorkPage:page] ?: page;
}

- (void)showAskWorkPage:(SKAskWorkPage *)page {
    [self showAskWorkPage:page takingFocus:YES];
}

// Opened by the reader, the page takes the focus. Opened by itself, it takes
// it only from the document it now covers, never from the question field
// or anything else the reader is in.
- (void)showAskWorkPage:(SKAskWorkPage *)page takingFocus:(BOOL)takingFocus {
    page = [self currentVersionOfAskWorkPage:page];
    if (page == nil)
        return;
    if ([self interactionMode] == SKPresentationMode) {
        if (takingFocus)
            NSBeep();
        return;
    }
    if ([self hasOverview]) {
        [self hideOverviewWithCompletionHandler:^{
            [self showAskWorkPage:page takingFocus:takingFocus];
        }];
        return;
    }

    if (askPageOverlay == nil) {
        askPageOverlay = [[SKAskPageOverlayView alloc] initWithFrame:[[pdfSplitViewController view] frame]];
        [askPageOverlay setTranslatesAutoresizingMaskIntoConstraints:NO];
        [askPageOverlay setDelegate:self];
        // the page keeps the document's zoom when the reader changes it
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleAskPageDocumentScaleChangedNotification:) name:PDFViewScaleChangedNotification object:pdfView];
    }
    [askPageOverlay setDocumentPageCount:[[pdfView document] pageCount]];
    // the document's ground, page breaks and zoom, set before the page so it
    // is laid out once, at the document's scale
    [askPageOverlay matchDocumentView:pdfView];
    [askPageOverlay setPage:page];

    if ([askPageOverlay superview] == nil) {
        NSView *pdfArea = [pdfSplitViewController view];
        NSView *hostView = [pdfArea superview];
        NSView *barView = nil;
        if ([self isFindAskBarVisible] && [[findAskController view] superview] == hostView)
            barView = [findAskController view];
        else if ([findController isViewLoaded] && [[findController view] superview] == hostView)
            barView = [findController view];

        // no fade: as immediate as going from one document page to another
        [askPageOverlay setFrame:[pdfArea frame]];
        // under the bars, whose answer panel and buttons stay on top and usable
        if (barView)
            [hostView addSubview:askPageOverlay positioned:NSWindowBelow relativeTo:barView];
        else
            [hostView addSubview:askPageOverlay positioned:NSWindowAbove relativeTo:pdfArea];

        // Left, right and bottom are the PDF area's. The top is the PDF area's
        // too, except where the title bar or a bar covers the PDF (a full size
        // content view, the answer panel): there the bar constraints hold it lower.
        NSLayoutConstraint *atTopConstraint = [[askPageOverlay topAnchor] constraintEqualToAnchor:[pdfArea topAnchor]];
        [atTopConstraint setPriority:NSLayoutPriorityDefaultLow];
        [NSLayoutConstraint activateConstraints:@[
            [[askPageOverlay leadingAnchor] constraintEqualToAnchor:[pdfArea leadingAnchor]],
            [[pdfArea trailingAnchor] constraintEqualToAnchor:[askPageOverlay trailingAnchor]],
            [[pdfArea bottomAnchor] constraintEqualToAnchor:[askPageOverlay bottomAnchor]],
            [[askPageOverlay topAnchor] constraintGreaterThanOrEqualToAnchor:[pdfArea topAnchor]],
            atTopConstraint]];
        [self askPagesTopBarsDidChange];
        [[self window] recalculateKeyViewLoop];
    }

    NSWindow *window = [self window];
    id firstResponder = [window firstResponder];
    BOOL focusIsOnDocument = firstResponder == nil || firstResponder == window || ([firstResponder isKindOfClass:[NSView class]] && [(NSView *)firstResponder isDescendantOf:[pdfSplitViewController view]]);
    if (takingFocus || focusIsOnDocument)
        [window makeFirstResponder:[askPageOverlay preferredFirstResponder]];

    // one selection across both lists: Claude's row, not the document's thumbnail
    [self setDocumentThumbnailSelectionShown:NO];
    [leftSideController.askPagesListController selectPage:page];
    if ([self leftSidePaneIsOpen])
        [self showAskPagesTabUnlessSearching];
}

// While one of Claude's pages is shown no document thumbnail is selected;
// back on the document, the thumbnail of its current page is, as always.
// The thumbnail table normally forbids an empty selection, so it is allowed
// only while a page of Claude's is shown.
// After the Last Page the shown page of Claude's has a row in that table,
// and that row is the selection.
- (void)setDocumentThumbnailSelectionShown:(BOOL)shown {
    SKTableView *thumbnailTableView = leftSideController.thumbnailTableView;
    if (thumbnailTableView == nil)
        return;
    mwcFlags.updatingThumbnailSelection = 1;
    NSInteger askPageRow = shown ? -1 : [self thumbnailRowOfAskWorkPage:[self displayedAskWorkPage]];
    if (shown) {
        [thumbnailTableView setAllowsEmptySelection:NO];
        PDFPage *currentPage = [pdfView currentPage];
        NSUInteger pageIndex = currentPage ? [currentPage pageIndex] : NSNotFound;
        if (pageIndex != NSNotFound && (NSInteger)pageIndex < [thumbnailTableView numberOfRows])
            [thumbnailTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:pageIndex] byExtendingSelection:NO];
    } else if (askPageRow >= 0 && askPageRow < [thumbnailTableView numberOfRows]) {
        [thumbnailTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:askPageRow] byExtendingSelection:NO];
        [thumbnailTableView setAllowsEmptySelection:NO];
    } else {
        [thumbnailTableView setAllowsEmptySelection:YES];
        [thumbnailTableView deselectAll:nil];
    }
    mwcFlags.updatingThumbnailSelection = 0;
}

- (void)handleAskPageDocumentScaleChangedNotification:(NSNotification *)notification {
    if ([askPageOverlay superview])
        [askPageOverlay matchDocumentView:pdfView];
}

// The thumbnails' proportions and the reader's rule for how many of Claude's
// rows show at a time both come from the document.
- (void)updateAskPagesDocumentMetrics {
    SKAskPagesListController *listController = leftSideController.askPagesListController;
    PDFDocument *document = [pdfView document];
    if (listController == nil || document == nil || [document isLocked])
        return;
    [listController setMaximumVisibleRows:[document pageCount]];
    if ([document pageCount] > 0) {
        PDFPage *firstPage = [document pageAtIndex:0];
        NSSize size = [firstPage boundsForBox:[pdfView displayBox]].size;
        if (([firstPage rotation] % 180) == 90)
            size = NSMakeSize(size.height, size.width);
        if (size.width > 0.0 && size.height > 0.0)
            [listController setPageAspectRatio:size.height / size.width];
    }
    [askPageOverlay setDocumentPageCount:[document pageCount]];
}

- (void)askPagesDocumentDidChange {
    [self updateAskPagesDocumentMetrics];
    // the thumbnails' proportions may have changed
    [self updateAskThumbnailRows];
}

- (void)hideAskWorkPage {
    [self hideAskWorkPageAnimating:YES];
}

- (void)hideAskWorkPageAnimating:(BOOL)animate {
    NSView *hostView = [askPageOverlay superview];
    if (hostView == nil)
        return;
    NSWindow *window = [self window];
    BOOL hadFocus = [window firstResponderIsDescendantOf:askPageOverlay];

    // no fade (animate is kept for the callers; nothing animates now)
    if (askPageOverlayBarConstraints) {
        [NSLayoutConstraint deactivateConstraints:askPageOverlayBarConstraints];
        askPageOverlayBarConstraints = nil;
    }
    [askPageOverlay removeFromSuperview];
    // let go of the typeset document; the page itself stays in the list, no longer selected
    [askPageOverlay setPage:nil];
    [leftSideController.askPagesListController selectPage:nil];
    [self setDocumentThumbnailSelectionShown:YES];
    if (hadFocus)
        [window makeFirstResponder:pdfView];
    [window recalculateKeyViewLoop];
}

#pragma mark Hooks for SKMainWindowController

- (void)askPagesDidCreateFindAskController {
    SKAskSession *session = [findAskController session];
    if (session == nil)
        return;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleAskWorkPagesDidChangeNotification:) name:SKAskSessionWorkPagesDidChangeNotification object:session];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleAskWorkPageDidReplaceNotification:) name:SKAskSessionDidReplaceWorkPageNotification object:session];
    __weak SKMainWindowController *weakSelf = self;
    [leftSideController.askPagesListController setCurrentVersionOfPageHandler:^SKAskWorkPage *(SKAskWorkPage *aPage){
        return [weakSelf currentVersionOfAskWorkPage:aPage];
    }];
    [self updateAskPagesDocumentMetrics];
    [leftSideController.askPagesListController setPages:[session workPages]];
    [self updateAskThumbnailRows];
}

// One rule for the Find and the Find and Ask bar, which share the slot: the
// first bar opens a closed pane and remembers that it did; a swap keeps both
// the pane and that memory; the last bar out closes the pane only if a bar
// opened it and the reader has not closed it since (that clears the memory,
// -askPagesLeftSidePaneDidShowOrHide). A pane already open is never marked,
// so it is left alone. Not in presentation, where the pane is the side
// window; in full screen as in a window, as the Ask bar always did.
- (void)topBarWillShowOpeningLeftSidePane {
    if ([self interactionMode] == SKPresentationMode)
        return;
    if ([[self leftSidePaneItem] isCollapsed]) {
        // without animation: the bar is about to slide in, and one animation at a time
        [self setLeftSidePaneCollapsedForAsk:NO animate:NO];
        mwcFlags.topBarOpenedLeftSidePane = 1;
    }
}

- (void)topBarDidHideClosingLeftSidePaneAllowingAnimation:(BOOL)allowAnimation {
    // a bar was asked for during the slide out: it takes the slot, and the pane with it
    if (pendingTopBarController != nil)
        return;
    if (mwcFlags.topBarOpenedLeftSidePane == 0)
        return;
    mwcFlags.topBarOpenedLeftSidePane = 0;
    if ([self interactionMode] == SKPresentationMode)
        return;
    [self setLeftSidePaneCollapsedForAsk:YES animate:allowAnimation && [self mayAnimateAroundBar] && [self hasOverview] == NO];
}

- (void)askPagesTopBarsDidChange {
    if (askPageOverlayBarConstraints) {
        [NSLayoutConstraint deactivateConstraints:askPageOverlayBarConstraints];
        askPageOverlayBarConstraints = nil;
    }
    if ([askPageOverlay superview] == nil)
        return;

    NSMutableArray<NSLayoutYAxisAnchor *> *anchors = [NSMutableArray array];
    // with a full size content view the PDF area starts under the title bar
    id contentLayoutGuide = [[self window] contentLayoutGuide];
    if (contentLayoutGuide)
        [anchors addObject:[contentLayoutGuide topAnchor]];
    if ([self isFindAskBarVisible]) {
        [anchors addObject:[[findAskController stripView] bottomAnchor]];
        NSView *answerArea = SKAskDescendantWithIdentifier([findAskController view], SKAskAnswerAreaIdentifier);
        if (answerArea)
            [anchors addObject:[answerArea bottomAnchor]];
    }
    if ([findController isViewLoaded] && [[findController view] window])
        [anchors addObject:[[findController view] bottomAnchor]];

    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];
    for (NSLayoutYAxisAnchor *anchor in anchors) {
        NSLayoutConstraint *constraint = [[askPageOverlay topAnchor] constraintGreaterThanOrEqualToAnchor:anchor];
        [constraint setPriority:OVERLAY_BELOW_BARS_PRIORITY];
        [constraints addObject:constraint];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    askPageOverlayBarConstraints = constraints;
}

- (void)askPagesLeftSidePaneDidShowOrHide {
    // the document's list matches the pinned list's scroller only while the pane is open
    [leftSideController scheduleThumbnailScrollerMatch];
    if (mwcFlags.isChangingLeftSidePaneForAsk)
        return;
    // the reader (or full screen) closed the pane: it is no longer ours to close
    if ([[self leftSidePaneItem] isCollapsed])
        mwcFlags.topBarOpenedLeftSidePane = 0;
}

#pragma mark Notifications

- (void)handleAskWorkPagesDidChangeNotification:(NSNotification *)notification {
    [self updateAskPagesWithChangedPage:[[notification userInfo] objectForKey:SKAskSessionWorkPageKey] replacedPage:nil];
}

// The new version is Ready and has taken the old one's place in workPages.
- (void)handleAskWorkPageDidReplaceNotification:(NSNotification *)notification {
    NSDictionary *userInfo = [notification userInfo];
    SKAskWorkPage *oldPage = [userInfo objectForKey:SKAskSessionOldWorkPageKey];
    SKAskWorkPage *newPage = [userInfo objectForKey:SKAskSessionNewWorkPageKey];
    if (newPage)
        [self updateAskPagesWithChangedPage:newPage replacedPage:oldPage];
}

// One path for every change of the pages, from either notification, so it
// does not matter which the session posts, or whether both.
- (void)updateAskPagesWithChangedPage:(SKAskWorkPage *)page replacedPage:(SKAskWorkPage *)oldPage {
    SKAskPagesListController *listController = leftSideController.askPagesListController;
    [self updateAskPagesDocumentMetrics];
    NSArray<SKAskWorkPage *> *pages = [self askWorkPages];
    NSArray<SKAskWorkPage *> *listedPages = [listController pages];
    BOOL isListed = NO;
    for (SKAskWorkPage *listedPage in listedPages) {
        if (listedPage == page || [self currentVersionOfAskWorkPage:listedPage] == page) {
            isListed = YES;
            break;
        }
    }
    // a page new to the list, not a new version of a listed one
    BOOL isNew = page && isListed == NO && [pages indexOfObjectIdenticalTo:page] != NSNotFound;
    BOOL isReplacement = page && isNew == NO && oldPage != nil;
    BOOL pagesOnly = [[findAskController session] pagesOnly];

    [listController setPages:pages];
    if (page && isNew == NO && isReplacement == NO)
        [listController pageDidChange:page];
    [self updateAskPagesSegmentHavingPages:[pages count] > 0];

    if ([pages count] == 0)
        [askPagesToOpen removeAllObjects];

    // the overlay follows: a dropped version gives way to its replacement at
    // the reader's place, a page that is gone closes, a changed state shows
    SKAskWorkPage *displayedPage = [self displayedAskWorkPage];
    if (displayedPage) {
        SKAskWorkPage *currentPage = [self currentVersionOfAskWorkPage:displayedPage];
        if ([pages indexOfObjectIdenticalTo:currentPage] == NSNotFound)
            [self hideAskWorkPageAnimating:NO];
        else if (currentPage != displayedPage)
            [askPageOverlay replacePage:currentPage];
        else if (displayedPage == page)
            [askPageOverlay setPage:page];
    }

    // After the Last Page: the rows follow, once the overlay shows the page whose row is selected
    [self updateAskThumbnailRows];

    // a new page is shown in the list, not opened: the reader may be reading the answer.
    // After the Last Page it is only added at the end: the pane, its tab,
    // its scrolling and its selection stay as they are.
    if (isNew && [self interactionMode] != SKPresentationMode && [SKAskSettings pagesPlacement] == SKAskPagesPlacementTop) {
        if ([self isFindAskBarVisible])
            [self openLeftSidePaneForAskAnimate:YES];
        [self showAskPagesTabUnlessSearching];
        [listController selectPage:page];
    }

    // Pages Only: the question's page opens by itself once it is Ready
    if (pagesOnly && isNew) {
        if (askPagesToOpen == nil)
            askPagesToOpen = [[NSMutableArray alloc] init];
        if ([askPagesToOpen indexOfObjectIdenticalTo:page] == NSNotFound)
            [askPagesToOpen addObject:page];
    }
    // a new version opens once Ready; it can come in still Pending (the same
    // title twice in one reply), and then waits like a new page
    if (pagesOnly && isReplacement && [self displayedAskWorkPage] != page) {
        if ([page state] == SKAskWorkPageStateReady) {
            [self openAskWorkPageByItself:page];
        } else if ([page state] == SKAskWorkPageStatePending) {
            if (askPagesToOpen == nil)
                askPagesToOpen = [[NSMutableArray alloc] init];
            if ([askPagesToOpen indexOfObjectIdenticalTo:page] == NSNotFound)
                [askPagesToOpen addObject:page];
        }
    }
    if (page && [askPagesToOpen indexOfObjectIdenticalTo:page] != NSNotFound) {
        if ([page state] == SKAskWorkPageStateReady) {
            [askPagesToOpen removeObjectIdenticalTo:page];
            // already being written again: its new version opens instead, when Ready
            if ([page isBeingReplaced] == NO)
                [self openAskWorkPageByItself:page];
        } else if ([page state] == SKAskWorkPageStateFailed) {
            [askPagesToOpen removeObjectIdenticalTo:page];
        }
    }
}

// Unless the chat was closed meanwhile; not in the middle of a drag (the
// answer panel's handle, a text selection, a scroller): once the mouse is up.
- (void)openAskWorkPageByItself:(SKAskWorkPage *)page {
    page = [self currentVersionOfAskWorkPage:page];
    if (page == nil || [page state] != SKAskWorkPageStateReady || [self isFindAskBarVisible] == NO || [self interactionMode] == SKPresentationMode)
        return;
    if ([[self askWorkPages] indexOfObjectIdenticalTo:page] == NSNotFound)
        return;
    if ([NSEvent pressedMouseButtons] != 0) {
        [self performSelector:@selector(openAskWorkPageByItself:) withObject:page afterDelay:AUTO_OPEN_RETRY_DELAY];
        return;
    }
    if ([self displayedAskWorkPage] != page)
        [self showAskWorkPage:page takingFocus:NO];
    [self showAskPagesTabUnlessSearching];
    [leftSideController.askPagesListController selectPage:page];
}

// The third tab comes with the first page and goes with the last; the pane
// never points at a tab that is not there, now or after presentation mode.
// After the Last Page there is no third tab, with any number of pages.
- (void)updateAskPagesSegmentHavingPages:(BOOL)hasPages {
    if (hasPages && [SKAskSettings pagesPlacement] == SKAskPagesPlacementTop) {
        [leftSideController setShowsAskPagesSegment:YES];
        return;
    }
    if ([leftSideController showsAskPagesSegment] == NO)
        return;
    if (mwcFlags.leftSidePaneState == SKSidePaneStateAskPages) {
        if ([self displaysFindPane]) {
            [self willChangeValueForKey:@"leftSidePaneState"];
            mwcFlags.leftSidePaneState = SKSidePaneStateThumbnail;
            [self didChangeValueForKey:@"leftSidePaneState"];
        } else {
            [self setLeftSidePaneState:SKSidePaneStateThumbnail];
        }
    }
    if (mwcFlags.savedLeftSidePaneState == SKSidePaneStateAskPages)
        mwcFlags.savedLeftSidePaneState = SKSidePaneStateThumbnail;
    [leftSideController setShowsAskPagesSegment:NO];
}

// A click on the document thumbnail already selected changes no selection,
// so it would not take the reader back from Claude's page to the document.
- (IBAction)askPagesThumbnailTableClicked:(id)sender {
    NSInteger row = [leftSideController.thumbnailTableView clickedRow];
    // a row of Claude's: as selecting it, also when it was already selected
    if ([self isAskPageThumbnailRow:row]) {
        [self activateAskPageThumbnailRow:row];
        return;
    }
    PDFDocument *document = [pdfView document];
    if (row < 0 || (NSUInteger)row >= [document pageCount] || [self displayedAskWorkPage] == nil || [self interactionMode] == SKPresentationMode)
        return;
    [self hideAskWorkPageAnimating:YES];
    [pdfView goAndScrollToPage:[document pageAtIndex:row]];
}

#pragma mark After the Last Page

+ (NSSet *)keyPathsForValuesAffectingAskThumbnailTableContents {
    return [NSSet setWithObject:@"thumbnails"];
}

// The one place that knows the mapping: rows 0 ..< [thumbnails count] are
// the document's pages, the rows after them Claude's. There are rows of
// Claude's only while askThumbnailPages is set (After the Last Page, not in
// presentation) and the document has thumbnails (see the getter below).
- (BOOL)isAskPageThumbnailRow:(NSInteger)row {
    NSUInteger documentRows = [thumbnails count];
    return askThumbnailPages != nil && documentRows > 0 && row >= 0 && (NSUInteger)row >= documentRows;
}

- (SKAskWorkPage *)askWorkPageAtThumbnailRow:(NSInteger)row {
    if ([self isAskPageThumbnailRow:row] == NO)
        return nil;
    NSUInteger i = (NSUInteger)row - [thumbnails count];
    return i < [askThumbnailPages count] ? [askThumbnailPages objectAtIndex:i] : nil;
}

- (NSInteger)thumbnailRowOfAskWorkPage:(SKAskWorkPage *)page {
    if (page == nil || askThumbnailPages == nil || [thumbnails count] == 0)
        return -1;
    NSUInteger i = [askThumbnailPages indexOfObjectIdenticalTo:page];
    if (i == NSNotFound)
        i = [askThumbnailPages indexOfObjectIdenticalTo:[self currentVersionOfAskWorkPage:page]];
    return i == NSNotFound ? -1 : (NSInteger)([thumbnails count] + i);
}

// The numbers in the page column, on from the document's last page.
- (NSArray<NSString *> *)currentAskThumbnailLabels {
    NSUInteger count = [askThumbnailPages count];
    if (count == 0 || [thumbnails count] == 0)
        return @[];
    return SKAskPagesNumberLabels([[thumbnails lastObject] label], [thumbnails count], count);
}

// Built when asked, so the numbers and thumbnails are always those of now.
- (NSArray *)askThumbnailTableContents {
    NSArray *documentRows = thumbnails ?: @[];
    SKAskPagesListController *listController = leftSideController.askPagesListController;
    if ([askThumbnailPages count] == 0 || [documentRows count] == 0 || listController == nil)
        return documentRows;
    NSArray<NSString *> *labels = [self currentAskThumbnailLabels];
    NSMutableArray *rows = [documentRows mutableCopy];
    [askThumbnailPages enumerateObjectsUsingBlock:^(SKAskWorkPage *page, NSUInteger i, BOOL *stop){
        id rowObject = [listController thumbnailRowObjectForPage:page label:i < [labels count] ? [labels objectAtIndex:i] : @""];
        if (rowObject)
            [rows addObject:rowObject];
    }];
    return rows;
}

- (void)updateAskThumbnailRows {
    SKAskPagesListController *listController = leftSideController.askPagesListController;
    BOOL wanted = listController != nil && [SKAskSettings pagesPlacement] == SKAskPagesPlacementAfterLastPage && [self interactionMode] != SKPresentationMode;
    // at the Top none of this exists, and nothing is touched
    if (wanted == NO && askThumbnailPages == nil)
        return;
    // the table reloads with its content, which resets its selection: ignore that, then put back the one selection
    unsigned int wasUpdatingSelection = mwcFlags.updatingThumbnailSelection;
    mwcFlags.updatingThumbnailSelection = 1;
    [self willChangeValueForKey:SKAskThumbnailTableContentsKey];
    askThumbnailPages = wanted ? ([[listController pages] copy] ?: @[]) : nil;
    askThumbnailRendering = NSMakeSize(thumbnailCacheSize, [[self window] backingScaleFactor]);
    [self didChangeValueForKey:SKAskThumbnailTableContentsKey];
    [leftSideController setThumbnailTableShowsAskPages:wanted];
    [self setDocumentThumbnailSelectionShown:[self displayedAskWorkPage] == nil];
    mwcFlags.updatingThumbnailSelection = wasUpdatingSelection;
    // a number of Claude's can be wider than the document's widest label
    NSArray<NSString *> *labels = wanted ? [self currentAskThumbnailLabels] : nil;
    if ((labels != nil || askThumbnailLabels != nil) && [labels isEqualToArray:askThumbnailLabels] == NO) {
        askThumbnailLabels = labels;
        if (leftSideController.thumbnailTableView)
            [self updatePageColumnWidthForTableViews:@[leftSideController.thumbnailTableView]];
    }
}

- (void)askPagesPlacementDidChange {
    BOOL afterLastPage = [SKAskSettings pagesPlacement] == SKAskPagesPlacementAfterLastPage;
    // From the third tab the pane goes to the thumbnails, where the pages now
    // are. Not through -setLeftSidePaneState:, which closes an open page when
    // the tab is left: the reader only moved the list, the page stays open.
    if (afterLastPage && mwcFlags.leftSidePaneState == SKSidePaneStateAskPages) {
        [self willChangeValueForKey:@"leftSidePaneState"];
        mwcFlags.leftSidePaneState = SKSidePaneStateThumbnail;
        [self didChangeValueForKey:@"leftSidePaneState"];
        if ([self displaysFindPane] == NO)
            [leftSideController displayTableAtIndex:SKSidePaneStateThumbnail];
    }
    [self updateAskPagesSegmentHavingPages:[[self askWorkPages] count] > 0];
    [self updateAskThumbnailRows];
    // one selection, in the list the open page is now in
    SKAskWorkPage *displayedPage = [self displayedAskWorkPage];
    if (displayedPage) {
        [self setDocumentThumbnailSelectionShown:NO];
        [leftSideController.askPagesListController selectPage:displayedPage];
    }
}

- (void)askPagesThumbnailsDidReset {
    NSInteger row = [self thumbnailRowOfAskWorkPage:[self displayedAskWorkPage]];
    SKTableView *thumbnailTableView = leftSideController.thumbnailTableView;
    if (row >= 0 && row < [thumbnailTableView numberOfRows])
        [thumbnailTableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
}

// The row objects hold their thumbnails: new ones at another size or scale.
- (void)askPagesThumbnailRenderingDidChange {
    if (askThumbnailPages == nil)
        return;
    NSSize rendering = NSMakeSize(thumbnailCacheSize, [[self window] backingScaleFactor]);
    if (NSEqualSizes(rendering, askThumbnailRendering) == NO)
        [self updateAskThumbnailRows];
}

// No rows of Claude's in presentation, where no page of Claude's can open.
- (void)askPagesInteractionModeDidChange {
    [self updateAskThumbnailRows];
}

- (NSView *)viewForAskPageThumbnailRow:(NSInteger)row tableColumn:(NSTableColumn *)tableColumn {
    SKAskWorkPage *page = [self askWorkPageAtThumbnailRow:row];
    if (page == nil)
        return nil;
    NSArray *rowObjects = [leftSideController.thumbnailArrayController arrangedObjects];
    id rowObject = row >= 0 && (NSUInteger)row < [rowObjects count] ? [rowObjects objectAtIndex:row] : nil;
    return [leftSideController.askPagesListController viewForPage:page inTableView:leftSideController.thumbnailTableView rowObject:rowObject tableColumn:tableColumn owner:self];
}

- (NSSize)sizeOfAskPageThumbnailAtRow:(NSInteger)row {
    SKAskWorkPage *page = [self askWorkPageAtThumbnailRow:row];
    NSImage *image = page ? [leftSideController.askPagesListController thumbnailForPage:page] : nil;
    return image ? [image size] : NSZeroSize;
}

// Selected with the mouse or the keyboard, or clicked when already selected:
// the page opens over the document. The focus stays in the list, so the
// arrow keys go on from there, as from a document row.
- (void)activateAskPageThumbnailRow:(NSInteger)row {
    SKAskWorkPage *page = [self currentVersionOfAskWorkPage:[self askWorkPageAtThumbnailRow:row]];
    if (page && [self interactionMode] != SKPresentationMode) {
        if ([self displayedAskWorkPage] != page)
            [self showAskWorkPage:page takingFocus:NO];
    } else {
        // nothing to open: the one selection goes back where it was
        [self setDocumentThumbnailSelectionShown:[self displayedAskWorkPage] == nil];
    }
}

- (void)addItemsForAskPageThumbnailRow:(NSInteger)row toMenu:(NSMenu *)menu {
    SKAskWorkPage *page = [self askWorkPageAtThumbnailRow:row];
    if (page == nil)
        return;
    NSMenuItem *item = [menu addItemWithTitle:NSLocalizedString(@"Save as PDF…", @"Menu item title") action:@selector(saveAskPageFromThumbnailMenu:) target:self];
    [item setRepresentedObject:page];
}

- (SKAskWorkPage *)askWorkPageForThumbnailMenuItem:(id)sender {
    id page = [sender respondsToSelector:@selector(representedObject)] ? [sender representedObject] : nil;
    return [page isKindOfClass:[SKAskWorkPage class]] ? [self currentVersionOfAskWorkPage:page] : nil;
}

- (IBAction)saveAskPageFromThumbnailMenu:(id)sender {
    SKAskWorkPage *page = [self askWorkPageForThumbnailMenuItem:sender];
    if (page)
        [self askPagesListController:leftSideController.askPagesListController savePageAsPDF:page];
    else
        NSBeep();
}

- (BOOL)validateSaveAskPageFromThumbnailMenuItem:(NSMenuItem *)menuItem {
    SKAskWorkPage *page = [self askWorkPageForThumbnailMenuItem:menuItem];
    return page && [page state] == SKAskWorkPageStateReady && [page PDFData] != nil;
}

- (CGFloat)widthOfAskPageNumbersWithCell:(NSCell *)cell maximumWidth:(CGFloat)maxWidth {
    CGFloat width = 0.0;
    if (askThumbnailPages == nil || cell == nil)
        return width;
    for (NSString *label in [self currentAskThumbnailLabels]) {
        [cell setStringValue:label];
        width = fmax(width, fmin(ceil([cell cellSize].width), maxWidth));
    }
    return width;
}

#pragma mark SKAskPagesListControllerDelegate

- (void)askPagesListController:(SKAskPagesListController *)controller activatePage:(SKAskWorkPage *)page {
    [self showAskWorkPage:page];
}

// a page started or stopped being written again: its spinner in the thumbnail table
- (void)askPagesListController:(SKAskPagesListController *)controller pageDidChangeStatus:(SKAskWorkPage *)page {
    if (askThumbnailPages && [askThumbnailPages indexOfObjectIdenticalTo:page] != NSNotFound)
        [self updateAskThumbnailRows];
}

- (NSString *)suggestedFileNameForAskWorkPage:(SKAskWorkPage *)page {
    NSString *name = [[page title] stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
    name = [name stringByReplacingOccurrencesOfString:@":" withString:@"-"];
    name = [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([name hasPrefix:@"."])
        name = [name substringFromIndex:1];
    if ([name length] > MAX_FILE_NAME_LENGTH)
        name = [name substringWithRange:[name rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, MAX_FILE_NAME_LENGTH)]];
    if ([name length] == 0)
        name = NSLocalizedString(@"Claude's Page", @"Default file name for a page Claude made");
    return [name stringByAppendingPathExtension:@"pdf"] ?: name;
}

// "Save as PDF…" from the row's context menu: the one place in Find and Ask
// that writes a file, where the reader says, when the reader says.
- (void)askPagesListController:(SKAskPagesListController *)controller savePageAsPDF:(SKAskWorkPage *)page {
    page = [self currentVersionOfAskWorkPage:page];
    NSData *data = [page state] == SKAskWorkPageStateReady ? [page PDFData] : nil;
    NSWindow *window = [self window];
    if (data == nil || window == nil || [window attachedSheet]) {
        NSBeep();
        return;
    }
    NSSavePanel *savePanel = [NSSavePanel savePanel];
    [savePanel setAllowedFileTypes:@[@"pdf"]];
    [savePanel setCanSelectHiddenExtension:YES];
    [savePanel setNameFieldStringValue:[self suggestedFileNameForAskWorkPage:page]];
    [savePanel beginSheetModalForWindow:window completionHandler:^(NSModalResponse result){
        if (result != NSModalResponseOK)
            return;
        NSURL *url = [savePanel URL];
        NSError *error = nil;
        if (url && [data writeToURL:url options:NSDataWritingAtomic error:&error] == NO) {
            // after the save panel's sheet has gone
            dispatch_async(dispatch_get_main_queue(), ^{
                NSAlert *alert = error ? [NSAlert alertWithError:error] : [[NSAlert alloc] init];
                [alert beginSheetModalForWindow:window completionHandler:nil];
            });
        }
    }];
}

#pragma mark SKAskPageOverlayViewDelegate

- (void)askPageOverlayViewDidClose:(SKAskPageOverlayView *)overlayView {
    [self hideAskWorkPageAnimating:YES];
}

// A reference such as (p. 12): as a click on that page's thumbnail, the page
// is put away (its row stays to come back to) and the document goes there.
- (void)askPageOverlayView:(SKAskPageOverlayView *)overlayView didClickDocumentPageAtIndex:(NSUInteger)pageIndex {
    PDFDocument *document = [pdfView document];
    if (pageIndex >= [document pageCount] || [self interactionMode] == SKPresentationMode)
        return;
    [self hideAskWorkPageAnimating:YES];
    [pdfView goAndScrollToPage:[document pageAtIndex:pageIndex]];
    [[self window] makeFirstResponder:pdfView];
}

#pragma mark SKFindAskControllerDelegate

- (void)findAskController:(SKFindAskController *)controller showWorkPage:(SKAskWorkPage *)page {
    [self showAskWorkPage:page];
}

@end
