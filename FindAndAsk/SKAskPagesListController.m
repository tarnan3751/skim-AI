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

// A work page is 612 points wide and as tall as its content; the thumbnail
// shows its top in the proportions of a Letter page, like a PDF page beside it.
#define LETTER_WIDTH        612.0
#define LETTER_HEIGHT       792.0

#define CELL_MARGIN         2.0
#define TITLE_SPACING       1.0
#define TITLE_INSET         2.0
#define WARNING_SIZE        16.0

// Not "page": SKMainWindowController sizes every column with that identifier
// in the left pane's tables to fit page labels.
static NSString * const SKAskPagesColumnIdentifier = @"askPage";
static NSString * const SKAskPageCellIdentifier = @"SKAskPageCell";

// Identifiers the self-test finds the views by
static NSString * const SKAskPagesTableIdentifier = @"SKAskPagesTable";
static NSString * const SKAskPagesPinnedSectionIdentifier = @"SKAskPagesPinnedSection";

static char SKAskPagesListDefaultsObservationContext;
static char SKAskPagesListPageObservationContext;

static NSString * const SKAskWorkPageBeingReplacedKey = @"beingReplaced";

const CGFloat SKAskPagesSectionHairlineHeight = 1.0;

#pragma mark -

// A thumbnail with the title under it. The spinner and the warning sit on
// the middle of the thumbnail.
@interface SKAskPageCellView : NSTableCellView
@property (nonatomic, readonly) NSProgressIndicator *spinner;
@property (nonatomic, readonly) NSImageView *warningView;
@end

@implementation SKAskPageCellView

@synthesize spinner, warningView;

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        SKThumbnailImageView *thumbnailView = [[SKThumbnailImageView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frameRect), NSHeight(frameRect))];
        [thumbnailView setTranslatesAutoresizingMaskIntoConstraints:NO];
        [thumbnailView setImageScaling:NSImageScaleProportionallyDown];
        [thumbnailView setRefusesFirstResponder:YES];
        // the row height decides the thumbnail's size, as in Skim's thumbnail table
        [thumbnailView setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [thumbnailView setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationVertical];
        [thumbnailView setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [thumbnailView setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationVertical];
        [self addSubview:thumbnailView];
        [self setImageView:thumbnailView];

        NSTextField *titleField = [NSTextField labelWithString:@""];
        [titleField setTranslatesAutoresizingMaskIntoConstraints:NO];
        [titleField setFont:[NSFont systemFontOfSize:[NSFont smallSystemFontSize]]];
        [titleField setAlignment:NSTextAlignmentCenter];
        [[titleField cell] setLineBreakMode:NSLineBreakByTruncatingTail];
        [[titleField cell] setUsesSingleLineMode:YES];
        [titleField setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [titleField setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [titleField setContentHuggingPriority:480.0 forOrientation:NSLayoutConstraintOrientationVertical];
        [titleField setContentCompressionResistancePriority:480.0 forOrientation:NSLayoutConstraintOrientationVertical];
        [self addSubview:titleField];
        [self setTextField:titleField];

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
            [[thumbnailView topAnchor] constraintEqualToAnchor:[self topAnchor] constant:CELL_MARGIN],
            [[thumbnailView leadingAnchor] constraintEqualToAnchor:[self leadingAnchor]],
            [[self trailingAnchor] constraintEqualToAnchor:[thumbnailView trailingAnchor]],
            [[titleField topAnchor] constraintEqualToAnchor:[thumbnailView bottomAnchor] constant:TITLE_SPACING],
            [[titleField leadingAnchor] constraintEqualToAnchor:[self leadingAnchor] constant:TITLE_INSET],
            [[self trailingAnchor] constraintEqualToAnchor:[titleField trailingAnchor] constant:TITLE_INSET],
            [[self bottomAnchor] constraintEqualToAnchor:[titleField bottomAnchor] constant:CELL_MARGIN],
            [[spinner centerXAnchor] constraintEqualToAnchor:[thumbnailView centerXAnchor]],
            [[spinner centerYAnchor] constraintEqualToAnchor:[thumbnailView centerYAnchor]],
            [[warningView centerXAnchor] constraintEqualToAnchor:[thumbnailView centerXAnchor]],
            [[warningView centerYAnchor] constraintEqualToAnchor:[thumbnailView centerYAnchor]],
            [[warningView widthAnchor] constraintEqualToConstant:WARNING_SIZE],
            [[warningView heightAnchor] constraintEqualToConstant:WARNING_SIZE]]];
    }
    return self;
}

// Nothing in a row is clickable on its own: clicks go to the table.
- (NSView *)hitTest:(NSPoint)point {
    return nil;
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

@interface SKAskPagesListController () <SKAskPagesTableViewDelegate, NSTableViewDataSource>
- (IBAction)rowActivated:(id)sender;
@end

@implementation SKAskPagesListController {
    NSView *sectionView;
    NSScrollView *scrollView;
    SKAskPagesTableView *tableView;
    NSArray<SKAskWorkPage *> *pages;
    // thumbnails by page (identity), dropped when the page changes or goes
    NSMapTable<SKAskWorkPage *, NSImage *> *thumbnails;
    // the pages whose beingReplaced is observed (the rows' spinners)
    NSMutableArray<SKAskWorkPage *> *observedPages;
    CGFloat titleHeight;
    // set while the list changes the selection itself, which is not the reader picking a page
    BOOL updatingSelection;
}

@synthesize sectionView, scrollView, delegate, contentHeightDidChangeHandler, currentVersionOfPageHandler;
@dynamic tableView, pages, selectedPage, contentHeight;

- (instancetype)initWithTemplateTableView:(NSTableView *)templateTableView {
    self = [super init];
    if (self) {
        pages = @[];
        observedPages = [[NSMutableArray alloc] init];
        thumbnails = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsStrongMemory valueOptions:NSPointerFunctionsStrongMemory];
        updatingSelection = NO;

        NSTextFieldCell *measuringCell = [[NSTextFieldCell alloc] initTextCell:@"Xg"];
        [measuringCell setFont:[NSFont systemFontOfSize:[NSFont smallSystemFontSize]]];
        titleHeight = ceil([measuringCell cellSize].height);

        NSRect frame = NSMakeRect(0.0, 0.0, 200.0, 400.0);

        tableView = [[SKAskPagesTableView alloc] initWithFrame:frame];
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:SKAskPagesColumnIdentifier];
        [column setEditable:NO];
        [column setResizingMask:NSTableColumnAutoresizingMask];
        [column setWidth:NSWidth(frame)];
        [tableView addTableColumn:column];
        [tableView setHeaderView:nil];
        [tableView setColumnAutoresizingStyle:NSTableViewUniformColumnAutoresizingStyle];
        [tableView setAllowsColumnReordering:NO];
        [tableView setAllowsColumnResizing:NO];
        [tableView setAllowsMultipleSelection:NO];
        [tableView setAllowsEmptySelection:YES];
        [tableView setFocusRingType:NSFocusRingTypeNone];
        // the same look as the thumbnail table next to it (LeftSideView.xib)
        if (templateTableView) {
            [tableView setSelectionHighlightStyle:[templateTableView selectionHighlightStyle]];
            [tableView setBackgroundColor:[templateTableView backgroundColor]];
            [tableView setIntercellSpacing:[templateTableView intercellSpacing]];
            [tableView setRowHeight:[templateTableView rowHeight]];
            if (@available(macOS 11.0, *))
                [tableView setStyle:[templateTableView style]];
        }
        [tableView setIdentifier:SKAskPagesTableIdentifier];
        [tableView setAccessibilityLabel:NSLocalizedString(@"Claude's Pages", @"Accessibility description")];
        [tableView setDataSource:self];
        [tableView setDelegate:self];
        // clicks: -askPagesTableView:didClickRow:; this is what SKTableView sends for Return
        [tableView setTarget:self];
        [tableView setDoubleAction:@selector(rowActivated:)];

        scrollView = [[NSScrollView alloc] initWithFrame:frame];
        NSScrollView *templateScrollView = [templateTableView enclosingScrollView];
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
        // the side pane pins it with constraints, like the scroll views from the nib
        [scrollView setTranslatesAutoresizingMaskIntoConstraints:NO];

        // Its insets are its own: it sits below the pane's top bar, never under it.
        [scrollView setAutomaticallyAdjustsContentInsets:NO];
        [scrollView setContentInsets:NSEdgeInsetsMake(0.0, 0.0, 0.0, 0.0)];
        
        // The pinned section: the list over a hairline. Before macOS 26 the
        // pane is a vibrant sidebar whose tables draw no background, so the
        // section gets the sidebar material itself, or the thumbnails
        // scrolling under it would show through.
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
        NSBox *hairline = [[NSBox alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frame), 1.0)];
        [hairline setTranslatesAutoresizingMaskIntoConstraints:NO];
        [hairline setBoxType:NSBoxSeparator];
        [sectionView addSubview:hairline];
        [NSLayoutConstraint activateConstraints:@[
            [[scrollView leadingAnchor] constraintEqualToAnchor:[sectionView leadingAnchor]],
            [[sectionView trailingAnchor] constraintEqualToAnchor:[scrollView trailingAnchor]],
            [[scrollView topAnchor] constraintEqualToAnchor:[sectionView topAnchor]],
            [[hairline topAnchor] constraintEqualToAnchor:[scrollView bottomAnchor]],
            [[hairline leadingAnchor] constraintEqualToAnchor:[sectionView leadingAnchor]],
            [[sectionView trailingAnchor] constraintEqualToAnchor:[hairline trailingAnchor]],
            [[hairline heightAnchor] constraintEqualToConstant:SKAskPagesSectionHairlineHeight],
            [[sectionView bottomAnchor] constraintEqualToAnchor:[hairline bottomAnchor]]]];
        
        [[NSUserDefaults standardUserDefaults] addObserver:self forKeyPath:SKThumbnailSizeKey options:0 context:&SKAskPagesListDefaultsObservationContext];
    }
    return self;
}

- (void)dealloc {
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
        }
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

- (SKTableView *)tableView {
    return tableView;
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
    if (contentHeightDidChangeHandler)
        contentHeightDidChangeHandler();
}

- (void)pageDidChange:(SKAskWorkPage *)page {
    NSUInteger row = [pages indexOfObjectIdenticalTo:page];
    if (row == NSNotFound)
        return;
    [thumbnails removeObjectForKey:page];
    NSIndexSet *rows = [NSIndexSet indexSetWithIndex:row];
    updatingSelection = YES;
    [tableView reloadDataForRowIndexes:rows columnIndexes:[NSIndexSet indexSetWithIndex:0]];
    // the typeset page can be shorter than the Letter-shaped placeholder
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
        [tableView scrollRowToVisible:row];
    }
    updatingSelection = NO;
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

#pragma mark Thumbnails

- (CGFloat)thumbnailSize {
    CGFloat size = round([[NSUserDefaults standardUserDefaults] floatForKey:SKThumbnailSizeKey]);
    return size > 0.0 ? size : DEFAULT_THUMBNAIL_SIZE;
}

// Drawn by Skim's own thumbnail code, with its shadow, at Skim's cache sizes,
// so the rows match the page thumbnails. A page still being typeset (or that
// failed) shows a blank Letter page, like Skim's placeholder thumbnails.
- (NSImage *)thumbnailForPage:(SKAskWorkPage *)page {
    NSImage *image = [thumbnails objectForKey:page];
    if (image)
        return image;

    CGFloat size = CACHE_SIZE_FOR_SIZE([self thumbnailSize]);
    CGFloat scale = [[tableView window] backingScaleFactor];
    if (scale <= 0.0)
        scale = [[NSScreen mainScreen] backingScaleFactor];
    if (scale <= 0.0)
        scale = 2.0;

    PDFDocument *document = nil;
    PDFPage *pdfPage = nil;
    PDFDisplayBox box = kPDFDisplayBoxMediaBox;
    NSData *data = [page state] == SKAskWorkPageStateReady ? [page PDFData] : nil;
    if (data)
        document = [[PDFDocument alloc] initWithData:data];
    if ([document pageCount] > 0) {
        pdfPage = [document pageAtIndex:0];
        NSRect bounds = [pdfPage boundsForBox:kPDFDisplayBoxCropBox];
        CGFloat height = fmin(NSHeight(bounds), round(NSWidth(bounds) * LETTER_HEIGHT / LETTER_WIDTH));
        // PDF space has its origin at the bottom: the top of the page is the top of the bounds
        [pdfPage setBounds:NSMakeRect(NSMinX(bounds), NSMaxY(bounds) - height, NSWidth(bounds), height) forBox:kPDFDisplayBoxCropBox];
        box = kPDFDisplayBoxCropBox;
    } else {
        pdfPage = [[PDFPage alloc] init];
        [pdfPage setBounds:NSMakeRect(0.0, 0.0, LETTER_WIDTH, LETTER_HEIGHT) forBox:kPDFDisplayBoxMediaBox];
    }
    image = [pdfPage thumbnailWithSize:size scale:scale forBox:box hasShadow:YES highlights:nil];
    [image setAccessibilityDescription:[page title]];
    if (image)
        [thumbnails setObject:image forKey:page];
    return image;
}

#pragma mark NSTableView data source and delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv {
    return [pages count];
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    if (row < 0 || (NSUInteger)row >= [pages count])
        return nil;
    SKAskWorkPage *page = [pages objectAtIndex:row];
    SKAskPageCellView *view = [tv makeViewWithIdentifier:SKAskPageCellIdentifier owner:self];
    if (view == nil) {
        view = [[SKAskPageCellView alloc] initWithFrame:NSMakeRect(0.0, 0.0, [tableColumn width], [tv rowHeight])];
        [view setIdentifier:SKAskPageCellIdentifier];
    }
    SKAskWorkPageState state = [page state];
    [[view imageView] setImage:[self thumbnailForPage:page]];
    [[view textField] setStringValue:[page title]];
    [view setToolTip:[page title]];
    [[view warningView] setHidden:state != SKAskWorkPageStateFailed];
    // also while a new version is written: the row keeps its thumbnail and stays openable
    BOOL busy = state == SKAskWorkPageStatePending || [page isBeingReplaced];
    [[view spinner] setHidden:busy == NO];
    if (busy)
        [[view spinner] startAnimation:nil];
    else
        [[view spinner] stopAnimation:nil];
    return view;
}

- (CGFloat)tableView:(NSTableView *)tv heightOfRow:(NSInteger)row {
    CGFloat rowHeight = [tv rowHeight];
    if (row < 0 || (NSUInteger)row >= [pages count])
        return rowHeight;
    // as Skim sizes its thumbnail rows: at most the thumbnail size, at most the column width
    NSSize size = [[self thumbnailForPage:[pages objectAtIndex:row]] size];
    CGFloat maxHeight = [self thumbnailSize];
    CGFloat width = [[[tv tableColumns] firstObject] width];
    CGFloat imageHeight = maxHeight;
    if (size.width > 0.0 && size.height > 0.0)
        imageHeight = fmin(maxHeight, fmin(size.height, ceil(width * size.height / size.width)));
    return fmax(rowHeight, CELL_MARGIN + imageHeight + TITLE_SPACING + titleHeight + CELL_MARGIN);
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
