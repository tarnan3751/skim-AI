//
//  SKAskPageOverlayView.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskPageOverlayView.h"
#import <Quartz/Quartz.h>
#import "SKAskWorkPage.h"
#import "SKBasePDFView.h"
#import "PDFView_SKExtensions.h"

#define TEXT_INSET          16.0
#define PENDING_SPACING     6.0
// Below the 490 of the bar's answer height and the 500 at which the window
// holds its size: nothing in the overlay can ask the window for room.
#define CONTENT_PRIORITY    480.0

// A press and a release on the same reference, no further apart than this,
// is a click; a longer drag starts a text selection, which is PDFView's.
#define LINK_CLICK_SLOP     3.0

// Identifiers the self-test finds the views by
static NSString * const SKAskPageOverlayIdentifier = @"SKAskPageOverlay";
static NSString * const SKAskPageOverlayPDFViewIdentifier = @"SKAskPageOverlayPDFView";
static NSString * const SKAskPageOverlayTextViewIdentifier = @"SKAskPageOverlayTextView";

static BOOL SKAskIsEscapeEvent(NSEvent *event) {
    NSEventModifierFlags flags = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
    return [[event charactersIgnoringModifiers] isEqualToString:@"\033"] && (flags & ~NSEventModifierFlagFunction) == 0;
}

static void SKAskSetLowPriorities(NSView *view) {
    [view setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [view setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [view setContentHuggingPriority:CONTENT_PRIORITY forOrientation:NSLayoutConstraintOrientationVertical];
    [view setContentCompressionResistancePriority:CONTENT_PRIORITY forOrientation:NSLayoutConstraintOrientationVertical];
}

// SKBasePDFView's own "to the top of the document": the top of the page
// with its page-break margin above it, as the document shows a page.
@interface SKBasePDFView (SKAskPrivateDeclarations)
- (void)verticallyScrollToTop;
@end

#pragma mark -

// NSTextView binds Esc to completion; here it puts the page away like
// everywhere else in it.
@interface SKAskPageSourceTextView : NSTextView
@end

@implementation SKAskPageSourceTextView

- (void)keyDown:(NSEvent *)event {
    if (SKAskIsEscapeEvent(event))
        [self cancelOperation:self];
    else
        [super keyDown:event];
}

- (void)cancelOperation:(id)sender {
    [[self nextResponder] tryToPerform:@selector(cancelOperation:) with:sender];
}

@end

@interface SKAskPageOverlayView ()
- (void)readerDidInteractWithPage;
- (NSUInteger)documentPageIndexOfLinkAtWindowPoint:(NSPoint)windowPoint;
- (void)followLinkToDocumentPageAtIndex:(NSUInteger)pageIndex;
@end

// PDFView does not promise to turn Esc into -cancelOperation: up the
// responder chain, so this view does it, as the find bar's container does.
// Keys and clicks also tell the overlay the reader has taken over the
// scroll position.
//
// Page references are found by hit-testing the rectangles the typesetter
// reported, in page space (so at any scale and with any margins), not
// through link annotations: nothing in the page can then be a URL, be
// opened elsewhere or be offered as a link to copy, and PDFView keeps doing
// text selection over a reference. The click is tracked in -mouseDown:, as
// SKPDFView tracks its own clicks. Like SKPDFView, the cursor comes from the
// area of interest, and also from a tracking area of the overlay's own, in
// case PDFKit's page view keeps the mouse moves.
@interface SKAskPagePDFView : SKBasePDFView
@property (nonatomic, weak) SKAskPageOverlayView *overlay;
@end

@implementation SKAskPagePDFView

@synthesize overlay;

- (PDFAreaOfInterest)areaOfInterestForMouse:(NSEvent *)event {
    // only the references are clickable: any link annotation of the page itself is not
    PDFAreaOfInterest area = [super areaOfInterestForMouse:event] & ~kPDFLinkArea;
    if ([overlay documentPageIndexOfLinkAtWindowPoint:[event locationInWindow]] != NSNotFound)
        area |= kPDFLinkArea;
    return area;
}

- (void)setCursorForAreaOfInterest:(PDFAreaOfInterest)area {
    if ((area & kPDFLinkArea))
        [[NSCursor pointingHandCursor] set];
    else
        [super setCursorForAreaOfInterest:area];
}

- (void)mouseMoved:(NSEvent *)event {
    [super mouseMoved:event];
    [self setCursorForAreaOfInterest:[self areaOfInterestForMouse:event]];
}

- (void)keyDown:(NSEvent *)event {
    if (SKAskIsEscapeEvent(event)) {
        [self cancelOperation:self];
    } else {
        [overlay readerDidInteractWithPage];
        [super keyDown:event];
    }
}

// A click on a reference. Every press on a page comes here (PDFKit's page
// views pass it up the responder chain, which is how SKPDFView gets its
// own), and the release is taken from the event queue, so this does not
// depend on how PDFView would have tracked the mouse. A press that turns
// into a drag, a double click and a click with a modifier key are PDFView's:
// it selects text, from the original press.
- (void)mouseDown:(NSEvent *)event {
    SKAskPageOverlayView *theOverlay = overlay;
    [theOverlay readerDidInteractWithPage];
    NSPoint downLocation = [event locationInWindow];
    NSEventModifierFlags modifiers = [event modifierFlags] & (NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand);
    NSUInteger pageIndex = ([event clickCount] == 1 && modifiers == 0) ? [theOverlay documentPageIndexOfLinkAtWindowPoint:downLocation] : NSNotFound;
    if (pageIndex != NSNotFound) {
        NSEvent *nextEvent = nil;
        while ((nextEvent = [[self window] nextEventMatchingMask:NSEventMaskLeftMouseUp | NSEventMaskLeftMouseDragged])) {
            NSPoint location = [nextEvent locationInWindow];
            BOOL moved = fabs(location.x - downLocation.x) > LINK_CLICK_SLOP || fabs(location.y - downLocation.y) > LINK_CLICK_SLOP;
            if ([nextEvent type] == NSEventTypeLeftMouseUp) {
                // this may put the page, and this view, away: nothing after it
                if (moved == NO && [theOverlay documentPageIndexOfLinkAtWindowPoint:location] == pageIndex)
                    [theOverlay followLinkToDocumentPageAtIndex:pageIndex];
                return;
            }
            if (moved)
                break;
        }
    }
    [super mouseDown:event];
}

- (void)cancelOperation:(id)sender {
    [[self nextResponder] tryToPerform:@selector(cancelOperation:) with:sender];
}

@end

#pragma mark -

@interface SKAskPageOverlayView () <PDFViewDelegate>
@end

// No chrome of its own: the page is shown as the document shows its pages,
// on the document view's ground, as a sheet with the same page breaks and
// shadow, at the same zoom (-matchDocumentView:).
@implementation SKAskPageOverlayView {
    SKAskPagePDFView *pdfView;
    NSScrollView *textScrollView;
    SKAskPageSourceTextView *textView;
    NSView *pendingView;
    NSProgressIndicator *pendingSpinner;
    NSTextField *pendingLabel;
    SKAskWorkPage *page;
    SKAskWorkPageState shownState;
    BOOL showsPage;
    NSColor *pageBackgroundColor;
    BOOL documentAutoScales;
    CGFloat documentScaleFactor;
    // A newly shown page is held at its top (a new version of the page shown
    // at the reader's place), through the PDF view's first layouts and
    // scaling and while the overlay's height changes, until the reader
    // scrolls. The place is a distance below the top of the page in page
    // space, so it survives a new version of a different height and any zoom.
    BOOL keepsPagePosition;
    CGFloat pagePositionFromTop;
    BOOL pagePositionScrollScheduled;
    NSArray<NSDictionary *> *pageLinks;
}

@synthesize delegate, documentPageCount;
@dynamic page, preferredFirstResponder, pageView;

// One of the PDF view, the source text, the spinner, filling the overlay.
- (void)addContentView:(NSView *)view {
    [view setTranslatesAutoresizingMaskIntoConstraints:NO];
    [view setHidden:YES];
    [self addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [[view topAnchor] constraintEqualToAnchor:[self topAnchor]],
        // never a negative height, however far the answer panel is dragged down
        [[view heightAnchor] constraintGreaterThanOrEqualToConstant:0.0],
        [[view leadingAnchor] constraintEqualToAnchor:[self leadingAnchor]],
        [[self trailingAnchor] constraintEqualToAnchor:[view trailingAnchor]],
        [[self bottomAnchor] constraintEqualToAnchor:[view bottomAnchor]]]];
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        showsPage = NO;
        shownState = SKAskWorkPageStatePending;
        pageBackgroundColor = [PDFView defaultBackgroundColor];
        documentAutoScales = YES;
        documentScaleFactor = 1.0;

        [self setIdentifier:SKAskPageOverlayIdentifier];
        // views no longer clip to their bounds by default since macOS 14; a
        // squeezed overlay must not paint its spinner or label below the PDF area
        if (@available(macOS 14.0, *))
            [self setClipsToBounds:YES];
        [self setAccessibilityElement:YES];
        [self setAccessibilityRole:NSAccessibilityGroupRole];
        [self setAccessibilityLabel:NSLocalizedString(@"Claude's page", @"Accessibility description")];

        // a Ready page: Skim's own PDF view class, so the page gets the reader's
        // color settings (dark mode inversion, sepia) like the document does
        pdfView = [[SKAskPagePDFView alloc] initWithFrame:[self bounds]];
        [pdfView setIdentifier:SKAskPageOverlayPDFViewIdentifier];
        [pdfView setDisplayMode:kPDFDisplaySinglePageContinuous];
        [pdfView setDisplaysPageBreaks:YES];
        [pdfView setAutoScales:YES];
        [pdfView setBackgroundColor:pageBackgroundColor];
        [pdfView setDelegate:self];
        [pdfView setOverlay:self];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleWillStartLiveScrollNotification:) name:NSScrollViewWillStartLiveScrollNotification object:[pdfView embeddedScrollView]];
        // the pointing hand over a reference (see SKAskPagePDFView)
        [pdfView addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect options:NSTrackingMouseMoved | NSTrackingActiveInActiveApp | NSTrackingInVisibleRect owner:self userInfo:nil]];
        SKAskSetLowPriorities(pdfView);
        [self addContentView:pdfView];

        // a Failed page: what Claude wrote, as plain text on the same ground
        textScrollView = [[NSScrollView alloc] initWithFrame:[self bounds]];
        [textScrollView setBorderType:NSNoBorder];
        [textScrollView setHasVerticalScroller:YES];
        [textScrollView setHasHorizontalScroller:NO];
        [textScrollView setAutohidesScrollers:YES];
        [textScrollView setDrawsBackground:NO];
        NSSize contentSize = [textScrollView contentSize];
        textView = [[SKAskPageSourceTextView alloc] initWithFrame:NSMakeRect(0.0, 0.0, contentSize.width, contentSize.height)];
        [textView setIdentifier:SKAskPageOverlayTextViewIdentifier];
        [textView setEditable:NO];
        [textView setSelectable:YES];
        [textView setRichText:NO];
        [textView setImportsGraphics:NO];
        [textView setDrawsBackground:NO];
        [textView setTextContainerInset:NSMakeSize(TEXT_INSET, TEXT_INSET)];
        [textView setMinSize:NSMakeSize(0.0, contentSize.height)];
        [textView setMaxSize:NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX)];
        [textView setVerticallyResizable:YES];
        [textView setHorizontallyResizable:NO];
        [textView setAutoresizingMask:NSViewWidthSizable];
        [[textView textContainer] setContainerSize:NSMakeSize(contentSize.width, CGFLOAT_MAX)];
        [[textView textContainer] setWidthTracksTextView:YES];
        [textView setAccessibilityLabel:NSLocalizedString(@"page source", @"Accessibility description")];
        [textScrollView setDocumentView:textView];
        [self addContentView:textScrollView];

        // a Pending page: a quiet spinner on the ground
        pendingView = [[NSView alloc] initWithFrame:[self bounds]];
        if (@available(macOS 14.0, *))
            [pendingView setClipsToBounds:YES];
        pendingSpinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0.0, 0.0, 32.0, 32.0)];
        [pendingSpinner setTranslatesAutoresizingMaskIntoConstraints:NO];
        [pendingSpinner setStyle:NSProgressIndicatorStyleSpinning];
        [pendingSpinner setIndeterminate:YES];
        [pendingSpinner setDisplayedWhenStopped:NO];
        [pendingView addSubview:pendingSpinner];
        pendingLabel = [NSTextField labelWithString:NSLocalizedString(@"Typesetting…", @"Status of a page Claude made that is not ready yet")];
        [pendingLabel setTranslatesAutoresizingMaskIntoConstraints:NO];
        [pendingLabel setTextColor:[NSColor secondaryLabelColor]];
        SKAskSetLowPriorities(pendingLabel);
        [pendingView addSubview:pendingLabel];
        [NSLayoutConstraint activateConstraints:@[
            [[pendingSpinner centerXAnchor] constraintEqualToAnchor:[pendingView centerXAnchor]],
            [[pendingSpinner centerYAnchor] constraintEqualToAnchor:[pendingView centerYAnchor]],
            [[pendingLabel centerXAnchor] constraintEqualToAnchor:[pendingView centerXAnchor]],
            [[pendingLabel topAnchor] constraintEqualToAnchor:[pendingSpinner bottomAnchor] constant:PENDING_SPACING]]];
        [self addContentView:pendingView];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [pdfView setDelegate:nil];
    [pdfView setOverlay:nil];
}

- (void)drawRect:(NSRect)dirtyRect {
    // The document view's ground, also behind the spinner and the source
    // text. Only within the bounds: views do not clip to them by default
    // since macOS 14, and the dirty rect can reach beyond them.
    [pageBackgroundColor setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, [self bounds]));
}

// so Esc reaches -keyDown: while a page is still being typeset
- (BOOL)acceptsFirstResponder {
    return YES;
}

#pragma mark Like the document

- (PDFView *)pageView {
    return pdfView;
}

- (void)applyDocumentScale {
    if (documentAutoScales) {
        if ([pdfView autoScales] == NO)
            [pdfView setAutoScales:YES];
    } else {
        if ([pdfView autoScales])
            [pdfView setAutoScales:NO];
        if (documentScaleFactor > 0.0 && fabs([pdfView scaleFactor] - documentScaleFactor) > 0.0001)
            [pdfView setScaleFactor:documentScaleFactor];
    }
}

- (void)matchDocumentView:(PDFView *)documentView {
    if (documentView == nil)
        return;
    NSColor *color = [documentView backgroundColor] ?: [PDFView defaultBackgroundColor];
    if ([color isEqual:pageBackgroundColor] == NO) {
        pageBackgroundColor = color;
        [pdfView setBackgroundColor:color];
        [self setNeedsDisplay:YES];
    }
    if ([pdfView displaysPageBreaks] != [documentView displaysPageBreaks])
        [pdfView setDisplaysPageBreaks:[documentView displaysPageBreaks]];
    if ([pdfView interpolationQuality] != [documentView interpolationQuality])
        [pdfView setInterpolationQuality:[documentView interpolationQuality]];
    documentAutoScales = [documentView autoScales];
    documentScaleFactor = [documentView scaleFactor];
    [self applyDocumentScale];
}

#pragma mark Page position

- (void)scrollToKeptPagePosition {
    PDFDocument *document = [pdfView document];
    if ([pdfView isHidden] || [pdfView window] == nil || [document pageCount] == 0)
        return;
    if (pagePositionFromTop <= 0.0) {
        [pdfView verticallyScrollToTop];
        return;
    }
    PDFPage *firstPage = [document pageAtIndex:0];
    NSRect bounds = [firstPage boundsForBox:[pdfView displayBox]];
    // within the page; past its end the clip view stops at the bottom
    CGFloat y = fmax(NSMinY(bounds), NSMaxY(bounds) - pagePositionFromTop);
    // Skim's own positioning: the page point at the top of the clip view, insets included
    SKDestination destination = {0, NSMakePoint(NSMinX(bounds), y)};
    [pdfView scrollToSKDestination:destination];
}

// How far below the top of the page the top of the view is now, in page
// space; 0 when the top of the page (or the margin above it) shows.
- (CGFloat)currentPagePositionFromTop {
    if (keepsPagePosition)
        return pagePositionFromTop;
    PDFDocument *document = [pdfView document];
    if ([pdfView window] == nil || [document pageCount] == 0)
        return 0.0;
    PDFPage *firstPage = [document pageAtIndex:0];
    NSRect viewBounds = [pdfView bounds];
    NSPoint topLeft = NSMakePoint(NSMinX(viewBounds), [pdfView isFlipped] ? NSMinY(viewBounds) : NSMaxY(viewBounds));
    NSPoint point = [pdfView convertPoint:topLeft toPage:firstPage];
    return fmax(0.0, NSMaxY([firstPage boundsForBox:[pdfView displayBox]]) - point.y);
}

// After the layout pass, once the PDF view has its size and its scale
- (void)schedulePagePositionScroll {
    if (keepsPagePosition == NO || pagePositionScrollScheduled)
        return;
    pagePositionScrollScheduled = YES;
    // self is meant to be kept until the block has run (explicit, for -Wimplicit-retain-self)
    dispatch_async(dispatch_get_main_queue(), ^{
        self->pagePositionScrollScheduled = NO;
        if (self->keepsPagePosition)
            [self scrollToKeptPagePosition];
    });
}

- (void)layout {
    [super layout];
    [self schedulePagePositionScroll];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self schedulePagePositionScroll];
}

- (void)readerDidInteractWithPage {
    keepsPagePosition = NO;
}

- (void)handleWillStartLiveScrollNotification:(NSNotification *)notification {
    keepsPagePosition = NO;
}

#pragma mark Page references

- (NSUInteger)documentPageIndexOfLinkAtWindowPoint:(NSPoint)windowPoint {
    PDFDocument *document = [pdfView document];
    if ([pageLinks count] == 0 || [document pageCount] == 0 || [pdfView isHidden])
        return NSNotFound;
    NSPoint viewPoint = [pdfView convertPoint:windowPoint fromView:nil];
    PDFPage *firstPage = [document pageAtIndex:0];
    // the sheet itself, not the margin or the ground around it
    if (NSMouseInRect(viewPoint, [pdfView bounds], [pdfView isFlipped]) == NO || [pdfView pageForPoint:viewPoint nearest:NO] != firstPage)
        return NSNotFound;
    NSPoint point = [pdfView convertPoint:viewPoint toPage:firstPage];
    for (NSDictionary *link in pageLinks) {
        if ([link isKindOfClass:[NSDictionary class]] == NO)
            continue;
        NSNumber *pageNumber = [link objectForKey:@"page"];
        NSNumber *x = [link objectForKey:@"x"], *y = [link objectForKey:@"y"], *w = [link objectForKey:@"w"], *h = [link objectForKey:@"h"];
        if ([pageNumber isKindOfClass:[NSNumber class]] == NO || [x isKindOfClass:[NSNumber class]] == NO || [y isKindOfClass:[NSNumber class]] == NO || [w isKindOfClass:[NSNumber class]] == NO || [h isKindOfClass:[NSNumber class]] == NO)
            continue;
        // a reference to a page the document does not have is plain text
        NSInteger pageIndex = [pageNumber integerValue];
        if (pageIndex < 0 || (NSUInteger)pageIndex >= documentPageCount)
            continue;
        if (NSPointInRect(point, NSMakeRect([x doubleValue], [y doubleValue], [w doubleValue], [h doubleValue])))
            return (NSUInteger)pageIndex;
    }
    return NSNotFound;
}

- (void)followLinkToDocumentPageAtIndex:(NSUInteger)pageIndex {
    if (pageIndex < documentPageCount)
        [delegate askPageOverlayView:self didClickDocumentPageAtIndex:pageIndex];
}

// the overlay's own tracking area on the PDF view (see SKAskPagePDFView)
- (void)mouseMoved:(NSEvent *)event {
    if ([self documentPageIndexOfLinkAtWindowPoint:[event locationInWindow]] != NSNotFound)
        [[NSCursor pointingHandCursor] set];
}

#pragma mark Accessors

- (NSView *)preferredFirstResponder {
    if (showsPage && shownState == SKAskWorkPageStateReady && [pdfView isHidden] == NO)
        return pdfView;
    if (showsPage && [textScrollView isHidden] == NO)
        return textView;
    return self;
}

- (SKAskWorkPage *)page {
    return page;
}

- (void)setPage:(SKAskWorkPage *)newPage {
    if (newPage == page && (page == nil || (showsPage && shownState == [page state])))
        return;
    page = newPage;
    [self updateContentWithPagePositionFromTop:0.0];
}

- (void)replacePage:(SKAskWorkPage *)newPage {
    if (newPage == nil || newPage == page) {
        [self setPage:newPage];
        return;
    }
    CGFloat position = showsPage && shownState == SKAskWorkPageStateReady ? [self currentPagePositionFromTop] : 0.0;
    page = newPage;
    [self updateContentWithPagePositionFromTop:position];
}

- (void)showContentView:(NSView *)view {
    for (NSView *contentView in @[pdfView, textScrollView, pendingView])
        [contentView setHidden:contentView != view];
    if (view == pendingView)
        [pendingSpinner startAnimation:nil];
    else
        [pendingSpinner stopAnimation:nil];
}

- (void)updateContentWithPagePositionFromTop:(CGFloat)position {
    NSWindow *window = [self window];
    BOOL hadFocus = window && [[window firstResponder] isKindOfClass:[NSView class]] && [(NSView *)[window firstResponder] isDescendantOf:self];

    pageLinks = nil;
    if (page == nil) {
        showsPage = NO;
        [pdfView setDocument:nil];
        [textView setString:@""];
        [self setAccessibilityLabel:NSLocalizedString(@"Claude's page", @"Accessibility description")];
        [self showContentView:nil];
        return;
    }

    showsPage = YES;
    shownState = [page state];
    [self setAccessibilityLabel:[page title]];

    PDFDocument *document = nil;
    if (shownState == SKAskWorkPageStateReady && [page PDFData])
        document = [[PDFDocument alloc] initWithData:[page PDFData]];

    if ([document pageCount] > 0) {
        pageLinks = [[page pageLinks] copy];
        [pdfView setDocument:document];
        // setting a document can reset the scale
        [self applyDocumentScale];
        [textView setString:@""];
        [self showContentView:pdfView];
        // a new document: its top (or the reader's place in the version it
        // replaces), now and after PDFKit has done its bookkeeping (as Skim's snapshots wait)
        keepsPagePosition = YES;
        pagePositionFromTop = fmax(0.0, position);
        [self setNeedsLayout:YES];
        [self schedulePagePositionScroll];
        DISPATCH_MAIN_AFTER_SEC(0.25, ^{
            if (self->keepsPagePosition)
                [self scrollToKeptPagePosition];
        });
    } else if (shownState == SKAskWorkPageStatePending) {
        [pdfView setDocument:nil];
        [textView setString:@""];
        [self showContentView:pendingView];
    } else {
        // Failed, or Ready with data PDFKit cannot read: still show what Claude wrote
        [pdfView setDocument:nil];
        [self setSourceText];
        [self showContentView:textScrollView];
    }

    if (hadFocus)
        [window makeFirstResponder:[self preferredFirstResponder]];
}

- (void)setSourceText {
    NSString *reason = [[page error] localizedDescription];
    NSString *note = NSLocalizedString(@"This page could not be typeset. This is what Claude wrote for it:", @"Shown above the source of a page Claude made that failed to typeset");
    NSDictionary *noteAttributes = @{NSFontAttributeName: [NSFont systemFontOfSize:[NSFont systemFontSize]], NSForegroundColorAttributeName: [NSColor secondaryLabelColor]};
    NSDictionary *sourceAttributes = @{NSFontAttributeName: [NSFont userFixedPitchFontOfSize:[NSFont smallSystemFontSize]] ?: [NSFont systemFontOfSize:[NSFont smallSystemFontSize]], NSForegroundColorAttributeName: [NSColor labelColor]};
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:note attributes:noteAttributes];
    if ([reason length] > 0)
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:[@"\n" stringByAppendingString:reason] attributes:noteAttributes]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n\n" attributes:noteAttributes]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:[page content] attributes:sourceAttributes]];
    [[textView textStorage] setAttributedString:text];
    [textView scrollRangeToVisible:NSMakeRange(0, 0)];
}

#pragma mark Actions

- (void)cancelOperation:(id)sender {
    [delegate askPageOverlayViewDidClose:self];
}

- (void)keyDown:(NSEvent *)event {
    if (SKAskIsEscapeEvent(event))
        [self cancelOperation:self];
    else
        [super keyDown:event];
}

#pragma mark PDFViewDelegate

// The page is model output about an arbitrary PDF: a link in it does not get
// to open anything outside the app.
- (void)PDFViewWillClickOnLink:(PDFView *)sender withURL:(NSURL *)url {
}

@end
