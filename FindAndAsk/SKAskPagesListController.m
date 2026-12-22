//
//  SKAskPagesListController.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskPagesListController.h"
#import <Quartz/Quartz.h>
#import "SKAskWorkPage.h"
#import "SKTableView.h"
#import "SKThumbnailImageView.h"
#import "SKHighlightingTableRowView.h"
#import "PDFPage_SKExtensions.h"
#import "SKStringConstants.h"

// Skim's thumbnails are rendered at one of these sizes (SKMainWindowController.m)
#define TINY_SIZE  32.0
#define SMALL_SIZE 64.0
#define LARGE_SIZE 128.0
#define HUGE_SIZE  256.0
#define FUDGE_SIZE 0.1
#define CACHE_SIZE_FOR_SIZE(size) (size < TINY_SIZE + FUDGE_SIZE) ? TINY_SIZE : (size < SMALL_SIZE + FUDGE_SIZE) ? SMALL_SIZE : (size < LARGE_SIZE + FUDGE_SIZE) ? LARGE_SIZE : HUGE_SIZE
#define DEFAULT_THUMBNAIL_SIZE 128.0

// A work page is one sheet 612 points wide and as tall as its content
#define SHEET_WIDTH         612.0
#define LETTER_ASPECT_RATIO (11.0 / 8.5)

#define WARNING_SIZE        16.0

// The columns and cell views of Skim's thumbnail table (LeftSideView.xib):
// the rows of Claude's pages are made of the same views
static NSString * const SKThumbnailImageColumnIdentifier = @"image";
static NSString * const SKThumbnailPageColumnIdentifier = @"page";
// Claude's rows, in this list and in the thumbnail table itself (After the
// Last Page): their own reuse identifiers, so a view that shows a spinner, a
// tool tip or no mark is never handed to a document row
static NSString * const SKAskPageThumbnailCellIdentifier = @"SKAskPageThumbnailCell";
static NSString * const SKAskPageNumberCellIdentifier = @"SKAskPageNumberCell";

// Identifiers the self-test finds the views by
static NSString * const SKAskPagesTableIdentifier = @"SKAskPagesTable";
static NSString * const SKAskPagesPinnedSectionIdentifier = @"SKAskPagesPinnedSection";

static char SKAskPagesListDefaultsObservationContext;
static char SKAskPagesListPageObservationContext;

static NSString * const SKAskWorkPageBeingReplacedKey = @"beingReplaced";

const CGFloat SKAskPagesSectionHairlineHeight = 1.0;

#pragma mark -

// One hairline in the separator colour, filling its bounds and nothing else.
@interface SKAskPagesHairlineView : NSView
@end

@implementation SKAskPagesHairlineView

- (void)drawRect:(NSRect)dirtyRect {
    NSColor *color = nil;
    if (@available(macOS 10.14, *))
        color = [NSColor separatorColor];
    else
        color = [NSColor gridColor];
    [color setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, [self bounds]));
}

@end

// What a row shows, in the shape the thumbnail table's cell views are bound
// to (objectValue.image, objectValue.label, as an SKThumbnail): the number
// column stays empty in the pinned list, and holds the number that follows
// the document's in the thumbnail table.
@interface SKAskPageRowItem : NSObject
@property (nonatomic, strong) NSImage *image;
@property (nonatomic, copy) NSString *label;
@property (nonatomic, strong) SKAskWorkPage *page;
@end

@implementation SKAskPageRowItem
@synthesize image, label, page;
@end

#pragma mark -

// The thumbnail table's own image cell view (thumbnail, shadow, colour
// filters, sizing), as in a document row, with the spinner and the warning
// on the middle of the thumbnail. No title: the title is the row's tool tip.
@interface SKAskPageCellView : NSTableCellView
- (instancetype)initWithFrame:(NSRect)frameRect thumbnailCellView:(NSTableCellView *)thumbnailCellView;
@property (nonatomic, readonly) NSTableCellView *thumbnailCellView;
@property (nonatomic, readonly) NSProgressIndicator *spinner;
@property (nonatomic, readonly) NSImageView *warningView;
@end

@implementation SKAskPageCellView

@synthesize thumbnailCellView, spinner, warningView;

- (instancetype)initWithFrame:(NSRect)frameRect thumbnailCellView:(NSTableCellView *)aThumbnailCellView {
    self = [super initWithFrame:frameRect];
    if (self) {
        thumbnailCellView = aThumbnailCellView;
        [thumbnailCellView setTranslatesAutoresizingMaskIntoConstraints:NO];
        [self addSubview:thumbnailCellView];
        [self setImageView:[thumbnailCellView imageView]];

        spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0.0, 0.0, 16.0, 16.0)];
        [spinner setTranslatesAutoresizingMaskIntoConstraints:NO];
        [spinner setStyle:NSProgressIndicatorStyleSpinning];
        [spinner setControlSize:NSControlSizeSmall];
        [spinner setIndeterminate:YES];
        [spinner setDisplayedWhenStopped:NO];
        [self addSubview:spinner];

        warningView = [[NSImageView alloc] initWithFrame:NSMakeRect(0.0, 0.0, WARNING_SIZE, WARNING_SIZE)];
        [warningView setTranslatesAutoresizingMaskIntoConstraints:NO];
        [warningView setImage:[NSImage imageNamed:NSImageNameCaution]];
        [warningView setImageScaling:NSImageScaleProportionallyUpOrDown];
        [warningView setHidden:YES];
        [self addSubview:warningView];

        [NSLayoutConstraint activateConstraints:@[
            [[thumbnailCellView topAnchor] constraintEqualToAnchor:[self topAnchor]],
            [[thumbnailCellView leadingAnchor] constraintEqualToAnchor:[self leadingAnchor]],
            [[self trailingAnchor] constraintEqualToAnchor:[thumbnailCellView trailingAnchor]],
            [[self bottomAnchor] constraintEqualToAnchor:[thumbnailCellView bottomAnchor]],
            [[spinner centerXAnchor] constraintEqualToAnchor:[thumbnailCellView centerXAnchor]],
            [[spinner centerYAnchor] constraintEqualToAnchor:[thumbnailCellView centerYAnchor]],
            [[warningView centerXAnchor] constraintEqualToAnchor:[thumbnailCellView centerXAnchor]],
            [[warningView centerYAnchor] constraintEqualToAnchor:[thumbnailCellView centerYAnchor]],
            [[warningView widthAnchor] constraintEqualToConstant:WARNING_SIZE],
            [[warningView heightAnchor] constraintEqualToConstant:WARNING_SIZE]]];
    }
    return self;
}

// the thumbnail cell is bound to objectValue.image, as in the thumbnail table
- (void)setObjectValue:(id)objectValue {
    [super setObjectValue:objectValue];
    [thumbnailCellView setObjectValue:objectValue];
}

- (void)setBackgroundStyle:(NSBackgroundStyle)backgroundStyle {
    [super setBackgroundStyle:backgroundStyle];
    [thumbnailCellView setBackgroundStyle:backgroundStyle];
}

// Nothing in the cell is clickable on its own (not the spinner, not the
// thumbnail): the cell is the view under the mouse, so its tool tip shows,
// and it passes the clicks on to the table like a document row's. The
// pinned list's table takes every click itself before that
// (SKAskPagesTableView).
- (NSView *)hitTest:(NSPoint)point {
    return [super hitTest:point] != nil ? self : nil;
}

@end

#pragma mark -

@class SKAskPagesTableView;

@protocol SKAskPagesTableViewDelegate <SKTableViewDelegate>
- (void)askPagesTableView:(SKAskPagesTableView *)tableView didClickRow:(NSInteger)row;
@end

// Decides for itself what a click is, rather than relying on NSTableView's
// action: that was not sent for a click on the row already selected in the
// first Mac run (S51), whatever the cause, and the reader's main gesture
// must not depend on it. A click is a mouse-down and a mouse-up in the same
// row; NSTableView's own tracking (selection) runs in between as usual.
@interface SKAskPagesTableView : SKTableView
@property (nonatomic, readonly, getter=isTrackingMouse) BOOL trackingMouse;
@end

@implementation SKAskPagesTableView

@synthesize trackingMouse;

// Every click anywhere in the table is the table's, not a subview's (the
// thumbnail is an NSImageView, a control; the spinner sat over it).
- (NSView *)hitTest:(NSPoint)point {
    return [super hitTest:point] ? self : nil;
}

// The first click on a window that is not key opens the page too; a window
// only passes such a click on to a view that says so here.
- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    NSInteger downRow = [self rowAtPoint:[self convertPoint:[event locationInWindow] fromView:nil]];
    trackingMouse = YES;
    // NSTableView tracks in a loop of its own and returns after the mouse-up
    [super mouseDown:event];
    trackingMouse = NO;
    if (downRow < 0)
        return;
    NSInteger upRow = downRow;
    NSEvent *upEvent = [NSApp currentEvent];
    // only a release that belongs to this press: when super returns without
    // tracking, the current event can be an older mouse-up from another click
    if ([upEvent type] == NSEventTypeLeftMouseUp && [upEvent window] == [self window] && [upEvent timestamp] >= [event timestamp])
        upRow = [self rowAtPoint:[self convertPoint:[upEvent locationInWindow] fromView:nil]];
    if (upRow == downRow && [[self delegate] respondsToSelector:@selector(askPagesTableView:didClickRow:)])
        [(id<SKAskPagesTableViewDelegate>)[self delegate] askPagesTableView:self didClickRow:downRow];
}

@end

#pragma mark -

@interface SKAskPagesListController () <SKAskPagesTableViewDelegate, NSTableViewDataSource, NSMenuItemValidation>
- (IBAction)rowActivated:(id)sender;
- (IBAction)saveAsPDF:(id)sender;
@end

@implementation SKAskPagesListController {
    NSView *sectionView;
    SKAskPagesHairlineView *hairlineView;
    NSLayoutConstraint *hairlineHeightConstraint;
    NSScrollView *scrollView;
    SKAskPagesTableView *tableView;
    __weak NSTableView *templateTableView;
    NSArray<SKAskWorkPage *> *pages;
    // thumbnails by page (identity), dropped when the page changes or goes,
    // and all of them when the size or the screen scale they were drawn at changes
    NSMapTable<SKAskWorkPage *, NSImage *> *thumbnails;
    CGFloat thumbnailsCacheSize;
    CGFloat thumbnailsScale;
    // the pages whose beingReplaced is observed (the rows' spinners)
    NSMutableArray<SKAskWorkPage *> *observedPages;
    CGFloat pageAspectRatio;
    NSUInteger maximumVisibleRows;
    // set while the list changes the selection itself, which is not the reader picking a page
    BOOL updatingSelection;
    // a row to bring into view once the section's height has settled
    NSInteger rowToReveal;
}

@synthesize sectionView, scrollView, delegate, contentHeightDidChangeHandler, currentVersionOfPageHandler;
@dynamic tableView, pages, selectedPage, contentHeight, pageAspectRatio, maximumVisibleRows, showsHairline;

- (instancetype)initWithTemplateTableView:(NSTableView *)aTemplateTableView {
    self = [super init];
    if (self) {
        templateTableView = aTemplateTableView;
        pages = @[];
        observedPages = [[NSMutableArray alloc] init];
        thumbnails = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsStrongMemory valueOptions:NSPointerFunctionsStrongMemory];
        updatingSelection = NO;
        rowToReveal = -1;
        pageAspectRatio = LETTER_ASPECT_RATIO;
        maximumVisibleRows = 0;

        NSRect frame = NSMakeRect(0.0, 0.0, 200.0, 400.0);

        // The columns of the thumbnail table: the thumbnail, then the page
        // number (1, 2, 3, ... in the list's order), as wide as there.
        tableView = [[SKAskPagesTableView alloc] initWithFrame:frame];
        // As the nib's tables, it follows the clip view's width; its columns
        // do not: they are only ever the thumbnail table's widths
        // (-updateColumnsFromTemplate). Resized with our own clip view, the
        // thumbnail column was wider than the document's when the two lists
        // showed different scrollers, and the thumbnails were out of line.
        [tableView setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
        NSTableColumn *imageColumn = [[NSTableColumn alloc] initWithIdentifier:SKThumbnailImageColumnIdentifier];
        [imageColumn setEditable:NO];
        [imageColumn setResizingMask:NSTableColumnNoResizing];
        [tableView addTableColumn:imageColumn];
        NSTableColumn *pageColumn = [[NSTableColumn alloc] initWithIdentifier:SKThumbnailPageColumnIdentifier];
        [pageColumn setEditable:NO];
        [pageColumn setResizingMask:NSTableColumnNoResizing];
        [pageColumn setWidth:0.0];
        [tableView addTableColumn:pageColumn];
        [tableView setHeaderView:nil];
        [tableView setColumnAutoresizingStyle:NSTableViewNoColumnAutoresizing];
        [tableView setAllowsColumnReordering:NO];
        [tableView setAllowsColumnResizing:NO];
        [tableView setAllowsMultipleSelection:NO];
        [tableView setAllowsEmptySelection:YES];
        [tableView setFocusRingType:NSFocusRingTypeNone];
        if (aTemplateTableView) {
            [tableView setSelectionHighlightStyle:[aTemplateTableView selectionHighlightStyle]];
            [tableView setBackgroundColor:[aTemplateTableView backgroundColor]];
            [tableView setIntercellSpacing:[aTemplateTableView intercellSpacing]];
            [tableView setRowHeight:[aTemplateTableView rowHeight]];
            if (@available(macOS 11.0, *))
                [tableView setStyle:[aTemplateTableView style]];
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(templateColumnDidResize:) name:NSTableViewColumnDidResizeNotification object:aTemplateTableView];
        }
        [tableView setIdentifier:SKAskPagesTableIdentifier];
        [tableView setAccessibilityLabel:NSLocalizedString(@"Claude's Pages", @"Accessibility description")];
        [tableView setDataSource:self];
        [tableView setDelegate:self];
        // clicks: -askPagesTableView:didClickRow:; this is what SKTableView sends for Return
        [tableView setTarget:self];
        [tableView setDoubleAction:@selector(rowActivated:)];
        NSMenu *menu = [[NSMenu alloc] init];
        NSMenuItem *saveItem = [menu addItemWithTitle:NSLocalizedString(@"Save as PDF…", @"Menu item title") action:@selector(saveAsPDF:) keyEquivalent:@""];
        [saveItem setTarget:self];
        [tableView setMenu:menu];
        [self updateColumnsFromTemplate];

        scrollView = [[NSScrollView alloc] initWithFrame:frame];
        NSScrollView *templateScrollView = [aTemplateTableView enclosingScrollView];
        [scrollView setBorderType:NSNoBorder];
        [scrollView setHasVerticalScroller:YES];
        [scrollView setHasHorizontalScroller:NO];
        [scrollView setAutohidesScrollers:YES];
        [scrollView setFocusRingType:NSFocusRingTypeNone];
        if (templateScrollView) {
            [scrollView setDrawsBackground:[templateScrollView drawsBackground]];
            [[scrollView contentView] setDrawsBackground:[[templateScrollView contentView] drawsBackground]];
        }
        [scrollView setDocumentView:tableView];
        [scrollView setTranslatesAutoresizingMaskIntoConstraints:NO];
        // Its insets are its own: it sits below the pane's top bar, never under it.
        [scrollView setAutomaticallyAdjustsContentInsets:NO];
        [scrollView setContentInsets:NSEdgeInsetsMake(0.0, 0.0, 0.0, 0.0)];
        // the columns are fitted to the clip's width again when it changes
        // (our own scroller appearing or going)
        [[scrollView contentView] setPostsFrameChangedNotifications:YES];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(clipViewFrameDidChange:) name:NSViewFrameDidChangeNotification object:[scrollView contentView]];

        // The pinned section: the rows over one hairline, nothing else.
        // Before macOS 26 the pane is a vibrant sidebar whose tables draw no
        // background, so the section has the sidebar's own material behind
        // it, or the thumbnails scrolling under it would show through.
        sectionView = [[NSView alloc] initWithFrame:frame];
        [sectionView setTranslatesAutoresizingMaskIntoConstraints:NO];
        [sectionView setIdentifier:SKAskPagesPinnedSectionIdentifier];
        if (@available(macOS 26.0, *)) {
        } else {
            NSVisualEffectView *backgroundView = [[NSVisualEffectView alloc] initWithFrame:frame];
            [backgroundView setTranslatesAutoresizingMaskIntoConstraints:NO];
            [backgroundView setMaterial:NSVisualEffectMaterialSidebar];
            [backgroundView setBlendingMode:NSVisualEffectBlendingModeBehindWindow];
            [backgroundView setState:NSVisualEffectStateFollowsWindowActiveState];
            [sectionView addSubview:backgroundView];
            [NSLayoutConstraint activateConstraints:@[
                [[backgroundView leadingAnchor] constraintEqualToAnchor:[sectionView leadingAnchor]],
                [[sectionView trailingAnchor] constraintEqualToAnchor:[backgroundView trailingAnchor]],
                [[backgroundView topAnchor] constraintEqualToAnchor:[sectionView topAnchor]],
                [[sectionView bottomAnchor] constraintEqualToAnchor:[backgroundView bottomAnchor]]]];
        }
        [sectionView addSubview:scrollView];
        SKAskPagesHairlineView *hairline = [[SKAskPagesHairlineView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frame), 1.0)];
        [hairline setTranslatesAutoresizingMaskIntoConstraints:NO];
        [sectionView addSubview:hairline];
        hairlineView = hairline;
        hairlineHeightConstraint = [[hairline heightAnchor] constraintEqualToConstant:SKAskPagesSectionHairlineHeight];
        [NSLayoutConstraint activateConstraints:@[
            [[scrollView leadingAnchor] constraintEqualToAnchor:[sectionView leadingAnchor]],
            [[sectionView trailingAnchor] constraintEqualToAnchor:[scrollView trailingAnchor]],
            [[scrollView topAnchor] constraintEqualToAnchor:[sectionView topAnchor]],
            [[hairline topAnchor] constraintEqualToAnchor:[scrollView bottomAnchor]],
            [[hairline leadingAnchor] constraintEqualToAnchor:[sectionView leadingAnchor]],
            [[sectionView trailingAnchor] constraintEqualToAnchor:[hairline trailingAnchor]],
            hairlineHeightConstraint,
            [[sectionView bottomAnchor] constraintEqualToAnchor:[hairline bottomAnchor]]]];

        [[NSUserDefaults standardUserDefaults] addObserver:self forKeyPath:SKThumbnailSizeKey options:0 context:&SKAskPagesListDefaultsObservationContext];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    for (SKAskWorkPage *page in observedPages) {
        @try { [page removeObserver:self forKeyPath:SKAskWorkPageBeingReplacedKey context:&SKAskPagesListPageObservationContext]; }
        @catch (id e) {}
    }
    @try { [[NSUserDefaults standardUserDefaults] removeObserver:self forKeyPath:SKThumbnailSizeKey context:&SKAskPagesListDefaultsObservationContext]; }
    @catch (id e) {}
    [tableView setDelegate:nil];
    [tableView setDataSource:nil];
    [tableView setTarget:nil];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == &SKAskPagesListDefaultsObservationContext) {
        [thumbnails removeAllObjects];
        [self reloadKeepingSelection:[self selectedPage]];
    } else if (context == &SKAskPagesListPageObservationContext) {
        // the row's spinner over its thumbnail, which stays: only that row, selection untouched
        NSUInteger row = [pages indexOfObjectIdenticalTo:object];
        if (row != NSNotFound) {
            updatingSelection = YES;
            [tableView reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:row] columnIndexes:[NSIndexSet indexSetWithIndex:0]];
            updatingSelection = NO;
            // the same spinner on the page's row in the thumbnail table (After the Last Page)
            if ([delegate respondsToSelector:@selector(askPagesListController:pageDidChangeStatus:)])
                [delegate askPagesListController:self pageDidChangeStatus:[pages objectAtIndex:row]];
        }
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (SKTableView *)tableView {
    return tableView;
}

#pragma mark Likeness to the thumbnail table

// Both columns exactly as wide as the thumbnail table's, which lies in the
// same pane: the thumbnails and numbers of both lists are then the same
// width and sit in the same place. Set rather than left to the table's own
// column resizing (none: NSTableViewNoColumnAutoresizing), which left the
// thumbnail column at NSTableColumn's default 100 pt, or at our own clip's
// width, on the Mac runs.
//
// One exception: the table never needs more than its clip view. It needs
// the end of its last column plus the inset the table's style leaves after
// it (what the thumbnail table leaves: its clip's width less the end of its
// last column). When that is more than our clip (our list shows a legacy
// scroller and the document's does not), the thumbnail column gives up the
// difference, so no number is under a scroller or cut off; the table then
// sizes itself. The fitted widths are worked out first and set once, so
// the copy and the fit cannot undo each other.
- (void)updateColumnsFromTemplate {
    NSTableColumn *templateImageColumn = [templateTableView tableColumnWithIdentifier:SKThumbnailImageColumnIdentifier];
    NSTableColumn *templatePageColumn = [templateTableView tableColumnWithIdentifier:SKThumbnailPageColumnIdentifier];
    NSTableColumn *imageColumn = [tableView tableColumnWithIdentifier:SKThumbnailImageColumnIdentifier];
    NSTableColumn *pageColumn = [tableView tableColumnWithIdentifier:SKThumbnailPageColumnIdentifier];
    if (templateImageColumn == nil || templatePageColumn == nil || imageColumn == nil || pageColumn == nil)
        return;
    CGFloat imageWidth = [templateImageColumn width];
    CGFloat pageWidth = [templatePageColumn width];
    if (imageWidth < 1.0 || pageWidth < 1.0)
        return;

    NSInteger lastColumn = [tableView numberOfColumns] - 1;
    NSInteger templateLastColumn = [templateTableView numberOfColumns] - 1;
    NSClipView *templateClipView = [[templateTableView enclosingScrollView] contentView];
    CGFloat clipWidth = NSWidth([[scrollView contentView] bounds]);
    if (lastColumn >= 0 && templateLastColumn >= 0 && templateClipView && clipWidth >= 1.0) {
        CGFloat trailingInset = fmax(0.0, NSWidth([templateClipView bounds]) - NSMaxX([templateTableView rectOfColumn:templateLastColumn]));
        // where our last column would end with the template's widths: the
        // columns' positions move with their widths and nothing else
        CGFloat lastColumnEnd = NSMaxX([tableView rectOfColumn:lastColumn]) - [imageColumn width] - [pageColumn width] + imageWidth + pageWidth;
        CGFloat excess = lastColumnEnd + trailingInset - clipWidth;
        if (excess > 0.5)
            imageWidth = fmax(1.0, imageWidth - ceil(excess));
    }

    BOOL changed = NO;
    if (fabs([pageColumn width] - pageWidth) >= 0.5) {
        [pageColumn setMinWidth:fmin([templatePageColumn minWidth], pageWidth)];
        [pageColumn setMaxWidth:fmax([templatePageColumn maxWidth], pageWidth)];
        [pageColumn setWidth:pageWidth];
        changed = YES;
    }
    if (fabs([imageColumn width] - imageWidth) >= 0.5) {
        [imageColumn setMinWidth:fmin([templateImageColumn minWidth], imageWidth)];
        [imageColumn setMaxWidth:fmax([templateImageColumn maxWidth], imageWidth)];
        [imageColumn setWidth:imageWidth];
        changed = YES;
    }
    if (changed) {
        [tableView noteHeightOfRowsChanged];
        [self contentHeightDidChange];
    }
}

- (void)templateColumnDidResize:(NSNotification *)notification {
    [self updateColumnsFromTemplate];
}

// after the layout pass that changed the clip's frame
- (void)clipViewFrameDidChange:(NSNotification *)notification {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(updateColumnsFromTemplate) object:nil];
    [self performSelector:@selector(updateColumnsFromTemplate) withObject:nil afterDelay:0.0 inModes:@[NSRunLoopCommonModes]];
}

- (CGFloat)pageAspectRatio {
    return pageAspectRatio;
}

- (void)setPageAspectRatio:(CGFloat)ratio {
    if (ratio <= 0.0 || fabs(ratio - pageAspectRatio) < 0.001)
        return;
    pageAspectRatio = ratio;
    [thumbnails removeAllObjects];
    [self reloadKeepingSelection:[self selectedPage]];
}

- (NSUInteger)maximumVisibleRows {
    return maximumVisibleRows;
}

- (void)setMaximumVisibleRows:(NSUInteger)count {
    if (count == maximumVisibleRows)
        return;
    maximumVisibleRows = count;
    [self contentHeightDidChange];
}

// The first maximumVisibleRows rows, whole, if they fit in maximumHeight;
// otherwise all of maximumHeight (the section then fills the pane and
// scrolls, with no sliver of the thumbnails under it).
- (CGFloat)preferredHeightWithMaximumHeight:(CGFloat)maximumHeight {
    NSInteger count = [tableView numberOfRows];
    if (count == 0)
        return 0.0;
    if (maximumVisibleRows > 0 && (NSUInteger)count > maximumVisibleRows)
        count = (NSInteger)maximumVisibleRows;
    // The table's style pads it above the first row and below the last, as
    // it pads the thumbnail list. All rows showing: the whole table, with
    // both paddings, so the section is exactly as tall as what it holds
    // and nothing in it can scroll, not even by the padding. More rows
    // than may show: the padding above the first row and whole rows; it
    // then scrolls as any list does, to the last rows over their padding.
    CGFloat height = ceil(NSMaxY([tableView rectOfRow:count - 1]));
    if (count == [tableView numberOfRows])
        height += fmax(0.0, floor(NSMinY([tableView rectOfRow:0])));
    return height <= maximumHeight ? height : fmax(0.0, maximumHeight);
}

- (BOOL)showsHairline {
    return [hairlineView isHidden] == NO;
}

- (void)setShowsHairline:(BOOL)flag {
    if (flag == [self showsHairline])
        return;
    [hairlineView setHidden:flag == NO];
    [hairlineHeightConstraint setConstant:flag ? SKAskPagesSectionHairlineHeight : 0.0];
}

#pragma mark Pages

- (NSArray<SKAskWorkPage *> *)pages {
    return pages;
}

- (SKAskWorkPage *)currentVersionOfPage:(SKAskWorkPage *)page {
    SKAskWorkPage *current = page && currentVersionOfPageHandler ? currentVersionOfPageHandler(page) : nil;
    return current ?: page;
}

// A page replaced by a new version keeps its row: same index, the new
// thumbnail (rendered before the row is drawn, so no blank in between), the
// selection carried over to the new version. Nothing keeps the old version.
- (void)setPages:(NSArray<SKAskWorkPage *> *)newPages {
    SKAskWorkPage *selected = [self selectedPage];
    pages = [newPages copy] ?: @[];
    for (SKAskWorkPage *page in [[thumbnails keyEnumerator] allObjects]) {
        if ([pages indexOfObjectIdenticalTo:page] == NSNotFound)
            [thumbnails removeObjectForKey:page];
    }
    for (SKAskWorkPage *page in [observedPages copy]) {
        if ([pages indexOfObjectIdenticalTo:page] == NSNotFound) {
            @try { [page removeObserver:self forKeyPath:SKAskWorkPageBeingReplacedKey context:&SKAskPagesListPageObservationContext]; }
            @catch (id e) {}
            [observedPages removeObjectIdenticalTo:page];
        }
    }
    for (SKAskWorkPage *page in pages) {
        if ([observedPages indexOfObjectIdenticalTo:page] == NSNotFound) {
            [page addObserver:self forKeyPath:SKAskWorkPageBeingReplacedKey options:0 context:&SKAskPagesListPageObservationContext];
            [observedPages addObject:page];
        }
    }
    [self reloadKeepingSelection:[self currentVersionOfPage:selected]];
}

// The section was put back into the pane (the reader came back to the
// tab): the table makes its rows again, for the place it is now in.
- (void)reloadRows {
    [self updateColumnsFromTemplate];
    [self reloadKeepingSelection:[self selectedPage]];
}

- (void)reloadKeepingSelection:(SKAskWorkPage *)selected {
    updatingSelection = YES;
    [tableView reloadData];
    NSUInteger row = selected ? [pages indexOfObjectIdenticalTo:selected] : NSNotFound;
    if (row != NSNotFound)
        [tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    else
        [tableView deselectAll:nil];
    updatingSelection = NO;
    [self contentHeightDidChange];
}

- (CGFloat)contentHeight {
    NSInteger count = [tableView numberOfRows];
    return count > 0 ? ceil(NSMaxY([tableView rectOfRow:count - 1])) : 0.0;
}

- (void)contentHeightDidChange {
    [self updateRowToolTips];
    if (contentHeightDidChangeHandler)
        contentHeightDidChangeHandler();
}

// A row that shows whole stays where it is. Otherwise its top goes to the
// top (the first row under its padding, as at rest), never its bottom to the
// bottom, which left a cut sliver of the row above it at the top; the clip
// view's constraint then puts the last rows at the end of the list, over the
// padding below them.
- (void)revealRow:(NSInteger)row {
    if (row < 0 || row >= [tableView numberOfRows])
        return;
    NSClipView *clipView = [scrollView contentView];
    NSRect visible = [clipView bounds];
    NSRect rowRect = [tableView rectOfRow:row];
    if (NSMinY(rowRect) >= NSMinY(visible) && NSMaxY(rowRect) <= NSMaxY(visible))
        return;
    visible.origin.y = row == 0 ? 0.0 : NSMinY(rowRect);
    NSPoint origin = [clipView constrainBoundsRect:visible].origin;
    if (NSEqualPoints(origin, [clipView bounds].origin) == NO) {
        [clipView scrollToPoint:origin];
        [scrollView reflectScrolledClipView:clipView];
    }
}

- (void)settleScrollPosition {
    NSClipView *clipView = [scrollView contentView];
    NSPoint origin = [clipView constrainBoundsRect:[clipView bounds]].origin;
    if (NSEqualPoints(origin, [clipView bounds].origin) == NO) {
        [clipView scrollToPoint:origin];
        [scrollView reflectScrolledClipView:clipView];
    }
    if (rowToReveal >= 0) {
        NSInteger row = rowToReveal;
        rowToReveal = -1;
        [self revealRow:row];
    }
}

// The title of a row as its tool tip, anywhere over the row: the table
// takes every mouse event (SKAskPagesTableView), so the cells cannot.
- (void)updateRowToolTips {
    [tableView removeAllToolTips];
    NSInteger row, count = [tableView numberOfRows];
    for (row = 0; row < count; row++)
        [tableView addToolTipRect:[tableView rectOfRow:row] owner:(id)self userData:NULL];
}

- (NSString *)view:(NSView *)view stringForToolTip:(NSToolTipTag)tag point:(NSPoint)point userData:(void *)data {
    NSInteger row = [tableView rowAtPoint:point];
    return row >= 0 && (NSUInteger)row < [pages count] ? [[pages objectAtIndex:row] title] : @"";
}

- (void)pageDidChange:(SKAskWorkPage *)page {
    NSUInteger row = [pages indexOfObjectIdenticalTo:page];
    if (row == NSNotFound)
        return;
    [thumbnails removeObjectForKey:page];
    NSIndexSet *rows = [NSIndexSet indexSetWithIndex:row];
    updatingSelection = YES;
    [tableView reloadDataForRowIndexes:rows columnIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, [tableView numberOfColumns])]];
    // the typeset page can be shorter than the placeholder
    [NSAnimationContext beginGrouping];
    [[NSAnimationContext currentContext] setDuration:0.0];
    [tableView noteHeightOfRowsWithIndexesChanged:rows];
    [NSAnimationContext endGrouping];
    updatingSelection = NO;
    [self contentHeightDidChange];
}

- (SKAskWorkPage *)selectedPage {
    NSInteger row = [tableView selectedRow];
    return row >= 0 && (NSUInteger)row < [pages count] ? [pages objectAtIndex:row] : nil;
}

- (void)selectPage:(SKAskWorkPage *)page {
    NSUInteger row = page ? [pages indexOfObjectIdenticalTo:page] : NSNotFound;
    updatingSelection = YES;
    if (row == NSNotFound) {
        [tableView deselectAll:nil];
    } else {
        [tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
        // revealed once the section's height has settled (-settleScrollPosition)
        rowToReveal = (NSInteger)row;
    }
    updatingSelection = NO;
    if (row != NSNotFound)
        [self contentHeightDidChange];
}

- (void)activatePageAtRow:(NSInteger)row {
    if (row < 0 || (NSUInteger)row >= [pages count])
        return;
    [delegate askPagesListController:self activatePage:[pages objectAtIndex:row]];
}

// One activation per click, also on the row already selected; a
// double-click is two clicks, and its doubleAction is ignored below.
- (void)askPagesTableView:(SKAskPagesTableView *)tv didClickRow:(NSInteger)row {
    [self activatePageAtRow:row];
}

// Return (SKTableView sends the double action for it)
- (IBAction)rowActivated:(id)sender {
    if ([tableView isTrackingMouse])
        return;
    [self activatePageAtRow:[tableView selectedRow]];
}

#pragma mark Context menu

- (SKAskWorkPage *)menuPage {
    NSInteger row = [tableView clickedRow];
    if (row < 0)
        row = [tableView selectedRow];
    return row >= 0 && (NSUInteger)row < [pages count] ? [pages objectAtIndex:row] : nil;
}

- (IBAction)saveAsPDF:(id)sender {
    SKAskWorkPage *page = [self menuPage];
    if (page && [page state] == SKAskWorkPageStateReady && [page PDFData])
        [delegate askPagesListController:self savePageAsPDF:page];
    else
        NSBeep();
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    if ([menuItem action] == @selector(saveAsPDF:)) {
        SKAskWorkPage *page = [self menuPage];
        return page && [page state] == SKAskWorkPageStateReady && [page PDFData] != nil;
    }
    return YES;
}

#pragma mark Thumbnails

- (CGFloat)thumbnailSize {
    CGFloat size = round([[NSUserDefaults standardUserDefaults] floatForKey:SKThumbnailSizeKey]);
    return size > 0.0 ? size : DEFAULT_THUMBNAIL_SIZE;
}

// Drawn by Skim's own thumbnail code, with its shadow, at Skim's cache
// sizes, of the top of the sheet in the document's page proportions, so a
// row is shaped like the document's rows. A page still being typeset (or
// that failed) shows a blank page of that shape, like Skim's placeholders.
// Synchronous: a replaced page's row has its new image before it is drawn.
- (NSImage *)thumbnailForPage:(SKAskWorkPage *)page {
    if (page == nil)
        return nil;
    CGFloat size = CACHE_SIZE_FOR_SIZE([self thumbnailSize]);
    // the screen of this list, or of the thumbnail table when this list is
    // not shown (After the Last Page)
    CGFloat scale = [[tableView window] backingScaleFactor];
    if (scale <= 0.0)
        scale = [[templateTableView window] backingScaleFactor];
    if (scale <= 0.0)
        scale = [[NSScreen mainScreen] backingScaleFactor];
    if (scale <= 0.0)
        scale = 2.0;
    if (fabs(size - thumbnailsCacheSize) > 0.01 || fabs(scale - thumbnailsScale) > 0.01) {
        [thumbnails removeAllObjects];
        thumbnailsCacheSize = size;
        thumbnailsScale = scale;
    }

    NSImage *image = [thumbnails objectForKey:page];
    if (image)
        return image;

    PDFDocument *document = nil;
    PDFPage *pdfPage = nil;
    PDFDisplayBox box = kPDFDisplayBoxMediaBox;
    NSData *data = [page state] == SKAskWorkPageStateReady ? [page PDFData] : nil;
    if (data)
        document = [[PDFDocument alloc] initWithData:data];
    if ([document pageCount] > 0) {
        pdfPage = [document pageAtIndex:0];
        NSRect bounds = [pdfPage boundsForBox:kPDFDisplayBoxCropBox];
        // Always the document's page shape: the top of a long sheet, and a
        // short sheet with white paper below it. PDF space has its origin at
        // the bottom, so the top of the page is the top of the bounds.
        CGFloat height = round(NSWidth(bounds) * pageAspectRatio);
        NSRect pageRect = NSMakeRect(NSMinX(bounds), NSMaxY(bounds) - height, NSWidth(bounds), height);
        [pdfPage setBounds:pageRect forBox:kPDFDisplayBoxMediaBox];
        [pdfPage setBounds:pageRect forBox:kPDFDisplayBoxCropBox];
        box = kPDFDisplayBoxCropBox;
    } else {
        pdfPage = [[PDFPage alloc] init];
        [pdfPage setBounds:NSMakeRect(0.0, 0.0, SHEET_WIDTH, round(SHEET_WIDTH * pageAspectRatio)) forBox:kPDFDisplayBoxMediaBox];
    }
    image = [pdfPage thumbnailWithSize:size scale:scale forBox:box hasShadow:YES highlights:nil];
    [image setAccessibilityDescription:[page title]];
    if (image)
        [thumbnails setObject:image forKey:page];
    return image;
}

- (SKAskPageRowItem *)itemForPage:(SKAskWorkPage *)page label:(NSString *)label {
    SKAskPageRowItem *item = [[SKAskPageRowItem alloc] init];
    [item setImage:[self thumbnailForPage:page]];
    [item setLabel:label ?: @""];
    [item setPage:page];
    return item;
}

// This list's rows are numbered 1, 2, 3, ... in its order; a replaced page
// keeps its place, so its number.
- (SKAskPageRowItem *)itemForRow:(NSInteger)row {
    if (row < 0 || (NSUInteger)row >= [pages count])
        return nil;
    return [self itemForPage:[pages objectAtIndex:row] label:[NSString stringWithFormat:@"%ld", (long)row + 1]];
}

#pragma mark Rows of Claude's pages, in this list and in the thumbnail table

- (id)thumbnailRowObjectForPage:(SKAskWorkPage *)page label:(NSString *)label {
    return [self itemForPage:page label:label];
}

// Claude's cells are built here, by hand, after the nib's prototypes of the
// thumbnail table (LeftSideView.xib), and reused only through the queue of
// the table they are in. Nothing is taken out of the thumbnail table's own
// reuse queue: a view handed out by a table and not put into one of its
// rows is not ours to keep, and a recycled one went blank in a reader's
// list (it drew on the test machine, where the queue was still empty).

// The image column's cell: an NSTableCellView filled by an
// SKThumbnailImageView, as the nib's (layer-backed with Skim's colour
// filters, proportionally down, centred, no frame, never first responder).
- (NSTableCellView *)newThumbnailCellViewWithFrame:(NSRect)frame {
    NSTableCellView *cellView = [[NSTableCellView alloc] initWithFrame:frame];
    SKThumbnailImageView *imageView = [[SKThumbnailImageView alloc] initWithFrame:[cellView bounds]];
    [imageView setTranslatesAutoresizingMaskIntoConstraints:NO];
    [imageView setImageScaling:NSImageScaleProportionallyDown];
    [imageView setImageAlignment:NSImageAlignCenter];
    [imageView setImageFrameStyle:NSImageFrameNone];
    [imageView setEditable:NO];
    [imageView setRefusesFirstResponder:YES];
    [imageView setContentHuggingPriority:251.0 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [imageView setContentHuggingPriority:251.0 forOrientation:NSLayoutConstraintOrientationVertical];
    [imageView setContentCompressionResistancePriority:250.0 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [imageView setContentCompressionResistancePriority:250.0 forOrientation:NSLayoutConstraintOrientationVertical];
    [cellView addSubview:imageView];
    [cellView setImageView:imageView];
    [NSLayoutConstraint activateConstraints:@[
        [[imageView topAnchor] constraintEqualToAnchor:[cellView topAnchor]],
        [[imageView leadingAnchor] constraintEqualToAnchor:[cellView leadingAnchor]],
        [[cellView trailingAnchor] constraintEqualToAnchor:[imageView trailingAnchor]],
        [[cellView bottomAnchor] constraintEqualToAnchor:[imageView bottomAnchor]]]];
    return cellView;
}

// The font of the thumbnail table's page numbers, read when a cell is shown,
// so it follows that table.
- (NSFont *)pageNumberFont {
    NSFont *font = [(NSCell *)[[templateTableView tableColumnWithIdentifier:SKThumbnailPageColumnIdentifier] dataCell] font];
    return font ?: [NSFont systemFontOfSize:[NSFont systemFontSize]];
}

// The page column's cell: an NSTableCellView whose textField outlet is a
// one-line, right-aligned, clipping label in the label colour, centred
// vertically 2 points in from both sides, as the nib's. As the textField of
// a table cell view it takes the row's background style, which is what
// colours a selected document row's number.
- (NSTableCellView *)newNumberCellViewWithFrame:(NSRect)frame {
    NSTableCellView *cellView = [[NSTableCellView alloc] initWithFrame:frame];
    NSTextField *field = [NSTextField labelWithString:@""];
    [field setTranslatesAutoresizingMaskIntoConstraints:NO];
    [field setFont:[self pageNumberFont]];
    [field setTextColor:[NSColor labelColor]];
    [field setAlignment:NSTextAlignmentRight];
    [field setEditable:NO];
    [field setSelectable:NO];
    [field setBezeled:NO];
    [field setBordered:NO];
    [field setDrawsBackground:NO];
    [field setAllowsExpansionToolTips:YES];
    [[field cell] setLineBreakMode:NSLineBreakByClipping];
    [[field cell] setScrollable:YES];
    [[field cell] setUsesSingleLineMode:YES];
    [field setContentHuggingPriority:750.0 forOrientation:NSLayoutConstraintOrientationVertical];
    [field setContentCompressionResistancePriority:250.0 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [cellView addSubview:field];
    [cellView setTextField:field];
    [NSLayoutConstraint activateConstraints:@[
        [[field centerYAnchor] constraintEqualToAnchor:[cellView centerYAnchor]],
        [[field leadingAnchor] constraintEqualToAnchor:[cellView leadingAnchor] constant:2.0],
        [[cellView trailingAnchor] constraintEqualToAnchor:[field trailingAnchor] constant:2.0]]];
    return cellView;
}

// One code path for both placements and both tables: the image column has
// the thumbnail cell with the spinner and the warning on it, the page column
// the number cell. No title anywhere: it is the tool tip.
- (NSView *)viewForPage:(SKAskWorkPage *)page inTableView:(NSTableView *)tv rowObject:(id)rowObject tableColumn:(NSTableColumn *)tableColumn owner:(id)owner {
    if (tv == nil || page == nil)
        return nil;
    NSString *title = [page title] ?: @"";
    NSRect frame = NSMakeRect(0.0, 0.0, fmax(1.0, [tableColumn width]), [tv rowHeight]);
    SKAskPageRowItem *item = [rowObject isKindOfClass:[SKAskPageRowItem class]] ? (SKAskPageRowItem *)rowObject : nil;

    if ([[tableColumn identifier] isEqualToString:SKThumbnailPageColumnIdentifier]) {
        NSTableCellView *view = [tv makeViewWithIdentifier:SKAskPageNumberCellIdentifier owner:owner];
        if ([view isKindOfClass:[NSTableCellView class]] == NO || [view textField] == nil) {
            view = [self newNumberCellViewWithFrame:frame];
            [view setIdentifier:SKAskPageNumberCellIdentifier];
        }
        [view setObjectValue:rowObject];
        [[view textField] setFont:[self pageNumberFont]];
        [[view textField] setStringValue:[item label] ?: @""];
        [view setToolTip:title];
        [[view textField] setToolTip:title];
        return view;
    }

    SKAskPageCellView *view = [tv makeViewWithIdentifier:SKAskPageThumbnailCellIdentifier owner:owner];
    if ([view isKindOfClass:[SKAskPageCellView class]] == NO) {
        view = [[SKAskPageCellView alloc] initWithFrame:frame thumbnailCellView:[self newThumbnailCellViewWithFrame:frame]];
        [view setIdentifier:SKAskPageThumbnailCellIdentifier];
    }
    [self updateStatusOfCellView:view forPage:page];
    [view setObjectValue:rowObject];
    // nothing is bound: the image is set directly
    [[view imageView] setImage:[item image]];
    [view setToolTip:title];
    return view;
}

#pragma mark NSTableView data source and delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv {
    return [pages count];
}

- (id)tableView:(NSTableView *)tv objectValueForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    return [self itemForRow:row];
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    if (row < 0 || (NSUInteger)row >= [pages count])
        return nil;
    return [self viewForPage:[pages objectAtIndex:row] inTableView:tv rowObject:[self itemForRow:row] tableColumn:tableColumn owner:self];
}

- (void)updateStatusOfCellView:(SKAskPageCellView *)view forPage:(SKAskWorkPage *)page {
    SKAskWorkPageState state = [page state];
    [[view warningView] setHidden:state != SKAskWorkPageStateFailed];
    // also while a new version is written: the row keeps its thumbnail and stays openable
    BOOL busy = state == SKAskWorkPageStatePending || [page isBeingReplaced];
    [[view spinner] setHidden:busy == NO];
    if (busy)
        [[view spinner] startAnimation:nil];
    else
        [[view spinner] stopAnimation:nil];
}

// the thumbnail table's row view, with its rounded selection
- (NSTableRowView *)tableView:(NSTableView *)tv rowViewForRow:(NSInteger)row {
    // made here, as the nib's, and reused only through this table's queue
    NSView *rowView = [tv makeViewWithIdentifier:NSTableViewRowViewKey owner:self];
    if ([rowView isKindOfClass:[NSTableRowView class]] == NO) {
        rowView = [[SKHighlightingTableRowView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth([tv bounds]), [tv rowHeight])];
        [rowView setIdentifier:NSTableViewRowViewKey];
    }
    if ([rowView isKindOfClass:[SKHighlightingTableRowView class]])
        [(SKHighlightingTableRowView *)rowView setHighlightLevel:0];
    return (NSTableRowView *)rowView;
}

- (CGFloat)tableView:(NSTableView *)tv heightOfRow:(NSInteger)row {
    CGFloat rowHeight = [tv rowHeight];
    if (row < 0 || (NSUInteger)row >= [pages count])
        return rowHeight;
    // exactly as Skim sizes a document row with this thumbnail (SKMainWindowController_UI.m)
    NSSize size = [[self thumbnailForPage:[pages objectAtIndex:row]] size];
    CGFloat thumbnailHeight = rowHeight;
    if (size.height > rowHeight && size.width > 0.0) {
        CGFloat width = [[tv tableColumnWithIdentifier:SKThumbnailImageColumnIdentifier] width];
        thumbnailHeight = fmax(rowHeight, fmin([self thumbnailSize], fmin(size.height, ceil(width * size.height / size.width))));
    }
    return thumbnailHeight;
}

// The keyboard (and a selection made from outside the app's own code). A
// click is handled when it completes, so not here while the mouse is down.
- (void)tableViewSelectionDidChange:(NSNotification *)notification {
    if (updatingSelection == NO && [tableView isTrackingMouse] == NO)
        [self activatePageAtRow:[tableView selectedRow]];
}

- (void)tableViewColumnDidResize:(NSNotification *)notification {
    [NSAnimationContext beginGrouping];
    [[NSAnimationContext currentContext] setDuration:0.0];
    [tableView noteHeightOfRowsChanged];
    [NSAnimationContext endGrouping];
    [self contentHeightDidChange];
}

@end
