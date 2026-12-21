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
#import "SKTopBarView.h"
#import "PDFView_SKExtensions.h"

#define HEADER_HEIGHT       28.0
#define HEADER_MARGIN       8.0
#define HEADER_SPACING      6.0
#define TEXT_INSET          16.0
#define MAX_FILE_NAME_LENGTH 100
// Below the 490 of the bar's answer height and the 500 at which the window
// holds its size: nothing in the overlay can ask the window for room.
#define CONTENT_PRIORITY    480.0
// The overlay keeps room for its header (485) over staying below the answer
// panel (the window controller's 480), so a panel dragged nearly to the
// bottom covers the header instead of crushing it; below the answer height
// (490), so it never pushes the panel. The header's own height (488) gives
// way only in a PDF area shorter than the header.
#define MIN_HEIGHT_PRIORITY 485.0
#define HEADER_HEIGHT_PRIORITY 488.0

// Identifiers the self-test finds the views by
static NSString * const SKAskPageOverlayIdentifier = @"SKAskPageOverlay";
static NSString * const SKAskPageOverlayTitleIdentifier = @"SKAskPageOverlayTitle";
static NSString * const SKAskPageOverlayPDFViewIdentifier = @"SKAskPageOverlayPDFView";
static NSString * const SKAskPageOverlayTextViewIdentifier = @"SKAskPageOverlayTextView";
static NSString * const SKAskPageOverlayCloseButtonIdentifier = @"SKAskPageOverlayCloseButton";
static NSString * const SKAskPageOverlaySaveButtonIdentifier = @"SKAskPageOverlaySaveButton";

static BOOL SKAskIsEscapeEvent(NSEvent *event) {
    NSEventModifierFlags flags = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
    return [[event charactersIgnoringModifiers] isEqualToString:@"\033"] && (flags & ~NSEventModifierFlagFunction) == 0;
}

static void SKAskSetLowPriorities(NSView *view, NSLayoutPriority horizontal) {
    [view setContentHuggingPriority:horizontal forOrientation:NSLayoutConstraintOrientationHorizontal];
    [view setContentCompressionResistancePriority:horizontal forOrientation:NSLayoutConstraintOrientationHorizontal];
    [view setContentHuggingPriority:CONTENT_PRIORITY forOrientation:NSLayoutConstraintOrientationVertical];
    [view setContentCompressionResistancePriority:CONTENT_PRIORITY forOrientation:NSLayoutConstraintOrientationVertical];
}

#pragma mark -

// NSTextView binds Esc to completion; here it closes the overlay like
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
@end

// PDFView does not promise to turn Esc into -cancelOperation: up the
// responder chain, so this view does it, as the find bar's container does.
// Keys and clicks also tell the overlay the reader has taken over the
// scroll position.
@interface SKAskPagePDFView : SKBasePDFView
@property (nonatomic, weak) SKAskPageOverlayView *overlay;
@end

@implementation SKAskPagePDFView

@synthesize overlay;

- (void)keyDown:(NSEvent *)event {
    if (SKAskIsEscapeEvent(event)) {
        [self cancelOperation:self];
    } else {
        [overlay readerDidInteractWithPage];
        [super keyDown:event];
    }
}

- (void)mouseDown:(NSEvent *)event {
    [overlay readerDidInteractWithPage];
    [super mouseDown:event];
}

- (void)cancelOperation:(id)sender {
    [[self nextResponder] tryToPerform:@selector(cancelOperation:) with:sender];
}

@end

#pragma mark -

@interface SKAskPageOverlayView () <PDFViewDelegate>
- (IBAction)saveAsPDF:(id)sender;
- (IBAction)close:(id)sender;
@end

@implementation SKAskPageOverlayView {
    SKTopBarView *header;
    NSTextField *titleField;
    NSButton *saveButton;
    NSButton *closeButton;
    SKAskPagePDFView *pdfView;
    NSScrollView *textScrollView;
    SKAskPageSourceTextView *textView;
    NSView *pendingView;
    NSProgressIndicator *pendingSpinner;
    SKAskWorkPage *page;
    SKAskWorkPageState shownState;
    BOOL showsPage;
    // a newly shown page is held at its top, through the PDF view's first
    // layouts and auto-scaling and while the overlay's height changes,
    // until the reader scrolls
    BOOL keepsPageTop;
    BOOL pageTopScrollScheduled;
}

@synthesize delegate;
@dynamic page, preferredFirstResponder;

- (NSButton *)headerButton {
    NSButton *button = [[NSButton alloc] initWithFrame:NSMakeRect(0.0, 0.0, 20.0, 20.0)];
    [button setTranslatesAutoresizingMaskIntoConstraints:NO];
    [button setTarget:self];
    [[button cell] setControlSize:NSControlSizeSmall];
    [button setFont:[NSFont systemFontOfSize:[NSFont smallSystemFontSize]]];
    SKAskSetLowPriorities(button, CONTENT_PRIORITY);
    return button;
}

// the part below the header: one of the PDF view, the source text, the spinner
- (void)addContentView:(NSView *)view {
    [view setTranslatesAutoresizingMaskIntoConstraints:NO];
    [view setHidden:YES];
    [self addSubview:view positioned:NSWindowBelow relativeTo:header];
    [NSLayoutConstraint activateConstraints:@[
        [[view topAnchor] constraintEqualToAnchor:[header bottomAnchor]],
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

        [self setIdentifier:SKAskPageOverlayIdentifier];
        // views no longer clip to their bounds by default since macOS 14; a
        // squeezed overlay must not paint its spinner or label below the PDF area
        if (@available(macOS 14.0, *))
            [self setClipsToBounds:YES];
        [self setAccessibilityElement:YES];
        [self setAccessibilityRole:NSAccessibilityGroupRole];
        [self setAccessibilityLabel:NSLocalizedString(@"Claude's page", @"Accessibility description")];

        // The header: an SKTopBarView like the find bar and the contents
        // pane's top bar, so it reads as one more bar over the PDF.
        header = [[SKTopBarView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frameRect), HEADER_HEIGHT)];
        [header setTranslatesAutoresizingMaskIntoConstraints:NO];
        [header setStyle:SKTopBarStyleSearchBar];

        titleField = [NSTextField labelWithString:@""];
        [titleField setTranslatesAutoresizingMaskIntoConstraints:NO];
        [titleField setIdentifier:SKAskPageOverlayTitleIdentifier];
        [titleField setFont:[NSFont systemFontOfSize:[NSFont systemFontSize] weight:NSFontWeightMedium]];
        [[titleField cell] setLineBreakMode:NSLineBreakByTruncatingTail];
        [[titleField cell] setUsesSingleLineMode:YES];
        // the title gives way first in a narrow window
        SKAskSetLowPriorities(titleField, NSLayoutPriorityDefaultLow);
        [header addSubview:titleField];

        saveButton = [self headerButton];
        [saveButton setIdentifier:SKAskPageOverlaySaveButtonIdentifier];
        [saveButton setTitle:NSLocalizedString(@"Save as PDF…", @"Button title")];
        [saveButton setBezelStyle:NSBezelStyleRecessed];
        [saveButton setShowsBorderOnlyWhileMouseInside:YES];
        [saveButton setAction:@selector(saveAsPDF:)];
        [saveButton setToolTip:NSLocalizedString(@"Save this page as a PDF file", @"Tool tip message")];
        [header addSubview:saveButton];

        closeButton = [self headerButton];
        [closeButton setIdentifier:SKAskPageOverlayCloseButtonIdentifier];
        NSImage *closeImage = nil;
        if (@available(macOS 11.0, *))
            closeImage = [NSImage imageWithSystemSymbolName:@"xmark.circle.fill" accessibilityDescription:NSLocalizedString(@"Close", @"Accessibility description")];
        if (closeImage == nil)
            closeImage = [NSImage imageNamed:NSImageNameStopProgressFreestandingTemplate];
        [closeButton setImage:closeImage];
        [closeButton setImagePosition:NSImageOnly];
        [closeButton setBordered:NO];
        if (@available(macOS 10.14, *))
            [closeButton setContentTintColor:[NSColor secondaryLabelColor]];
        [closeButton setAction:@selector(close:)];
        [closeButton setToolTip:NSLocalizedString(@"Back to the document", @"Tool tip message")];
        [closeButton setAccessibilityLabel:NSLocalizedString(@"Close", @"Accessibility description")];
        [header addSubview:closeButton];

        [self addSubview:header];

        NSLayoutConstraint *headerHeightConstraint = [[header heightAnchor] constraintEqualToConstant:HEADER_HEIGHT];
        [headerHeightConstraint setPriority:HEADER_HEIGHT_PRIORITY];
        NSLayoutConstraint *minHeightConstraint = [[self heightAnchor] constraintGreaterThanOrEqualToConstant:HEADER_HEIGHT];
        [minHeightConstraint setPriority:MIN_HEIGHT_PRIORITY];
        [NSLayoutConstraint activateConstraints:@[
            [[header topAnchor] constraintEqualToAnchor:[self topAnchor]],
            [[header leadingAnchor] constraintEqualToAnchor:[self leadingAnchor]],
            [[self trailingAnchor] constraintEqualToAnchor:[header trailingAnchor]],
            headerHeightConstraint,
            minHeightConstraint,
            [[titleField leadingAnchor] constraintEqualToAnchor:[header leadingAnchor] constant:HEADER_MARGIN],
            [[titleField centerYAnchor] constraintEqualToAnchor:[header centerYAnchor]],
            [[saveButton leadingAnchor] constraintGreaterThanOrEqualToAnchor:[titleField trailingAnchor] constant:HEADER_SPACING],
            [[saveButton centerYAnchor] constraintEqualToAnchor:[header centerYAnchor]],
            [[closeButton leadingAnchor] constraintEqualToAnchor:[saveButton trailingAnchor] constant:HEADER_SPACING],
            [[closeButton centerYAnchor] constraintEqualToAnchor:[header centerYAnchor]],
            [[header trailingAnchor] constraintEqualToAnchor:[closeButton trailingAnchor] constant:HEADER_MARGIN]]];

        // a Ready page: Skim's own PDF view class, so the page gets the reader's
        // color settings (dark mode inversion, sepia) like the document does
        pdfView = [[SKAskPagePDFView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frameRect), fmax(0.0, NSHeight(frameRect) - HEADER_HEIGHT))];
        [pdfView setIdentifier:SKAskPageOverlayPDFViewIdentifier];
        [pdfView setDisplayMode:kPDFDisplaySinglePageContinuous];
        [pdfView setDisplaysPageBreaks:YES];
        [pdfView setAutoScales:YES];
        [pdfView setBackgroundColor:[PDFView defaultBackgroundColor]];
        [pdfView setDelegate:self];
        [pdfView setOverlay:self];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handleWillStartLiveScrollNotification:) name:NSScrollViewWillStartLiveScrollNotification object:[pdfView embeddedScrollView]];
        SKAskSetLowPriorities(pdfView, NSLayoutPriorityDefaultLow);
        [self addContentView:pdfView];

        // a Failed page: what Claude wrote, as plain text
        textScrollView = [[NSScrollView alloc] initWithFrame:[pdfView frame]];
        [textScrollView setBorderType:NSNoBorder];
        [textScrollView setHasVerticalScroller:YES];
        [textScrollView setHasHorizontalScroller:NO];
        [textScrollView setAutohidesScrollers:YES];
        NSSize contentSize = [textScrollView contentSize];
        textView = [[SKAskPageSourceTextView alloc] initWithFrame:NSMakeRect(0.0, 0.0, contentSize.width, contentSize.height)];
        [textView setIdentifier:SKAskPageOverlayTextViewIdentifier];
        [textView setEditable:NO];
        [textView setSelectable:YES];
        [textView setRichText:NO];
        [textView setImportsGraphics:NO];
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

        // a Pending page: it is still being typeset
        pendingView = [[NSView alloc] initWithFrame:[pdfView frame]];
        if (@available(macOS 14.0, *))
            [pendingView setClipsToBounds:YES];
        pendingSpinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0.0, 0.0, 32.0, 32.0)];
        [pendingSpinner setTranslatesAutoresizingMaskIntoConstraints:NO];
        [pendingSpinner setStyle:NSProgressIndicatorStyleSpinning];
        [pendingSpinner setIndeterminate:YES];
        [pendingSpinner setDisplayedWhenStopped:NO];
        [pendingView addSubview:pendingSpinner];
        NSTextField *pendingLabel = [NSTextField labelWithString:NSLocalizedString(@"Typesetting…", @"Status of a page Claude made that is not ready yet")];
        [pendingLabel setTranslatesAutoresizingMaskIntoConstraints:NO];
        [pendingLabel setTextColor:[NSColor secondaryLabelColor]];
        SKAskSetLowPriorities(pendingLabel, NSLayoutPriorityDefaultLow);
        [pendingView addSubview:pendingLabel];
        [NSLayoutConstraint activateConstraints:@[
            [[pendingSpinner centerXAnchor] constraintEqualToAnchor:[pendingView centerXAnchor]],
            [[pendingSpinner centerYAnchor] constraintEqualToAnchor:[pendingView centerYAnchor]],
            [[pendingLabel centerXAnchor] constraintEqualToAnchor:[pendingView centerXAnchor]],
            [[pendingLabel topAnchor] constraintEqualToAnchor:[pendingSpinner bottomAnchor] constant:HEADER_SPACING]]];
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
    // The PDF view's background, also behind the header and the spinner.
    // Only within the bounds: views do not clip to them by default since
    // macOS 14, and the dirty rect can reach beyond them (it painted over
    // the title bar above the bars).
    [[PDFView defaultBackgroundColor] setFill];
    NSRectFill(NSIntersectionRect(dirtyRect, [self bounds]));
}

#pragma mark Page position

- (void)scrollPageToTop {
    PDFDocument *document = [pdfView document];
    if ([pdfView isHidden] || [pdfView window] == nil || [document pageCount] == 0)
        return;
    PDFPage *firstPage = [document pageAtIndex:0];
    NSRect bounds = [firstPage boundsForBox:[pdfView displayBox]];
    // Skim's own positioning: the page point at the top of the clip view, insets included
    SKDestination destination = {0, NSMakePoint(NSMinX(bounds), NSMaxY(bounds))};
    [pdfView scrollToSKDestination:destination];
}

// After the layout pass, once the PDF view has its size and its auto scale
- (void)schedulePageTopScroll {
    if (keepsPageTop == NO || pageTopScrollScheduled)
        return;
    pageTopScrollScheduled = YES;
    // self is meant to be kept until the block has run (explicit, for -Wimplicit-retain-self)
    dispatch_async(dispatch_get_main_queue(), ^{
        self->pageTopScrollScheduled = NO;
        if (self->keepsPageTop)
            [self scrollPageToTop];
    });
}

- (void)layout {
    [super layout];
    [self schedulePageTopScroll];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self schedulePageTopScroll];
}

- (void)readerDidInteractWithPage {
    keepsPageTop = NO;
}

- (void)handleWillStartLiveScrollNotification:(NSNotification *)notification {
    keepsPageTop = NO;
}

#pragma mark Accessors

- (NSView *)preferredFirstResponder {
    if (showsPage && shownState == SKAskWorkPageStateReady && [pdfView isHidden] == NO)
        return pdfView;
    if (showsPage && [textScrollView isHidden] == NO)
        return textView;
    return closeButton;
}

- (SKAskWorkPage *)page {
    return page;
}

- (void)setPage:(SKAskWorkPage *)newPage {
    if (newPage == page && (page == nil || (showsPage && shownState == [page state])))
        return;
    page = newPage;
    [self updateContent];
}

- (void)showContentView:(NSView *)view {
    for (NSView *contentView in @[pdfView, textScrollView, pendingView])
        [contentView setHidden:contentView != view];
    if (view == pendingView)
        [pendingSpinner startAnimation:nil];
    else
        [pendingSpinner stopAnimation:nil];
}

- (void)updateContent {
    NSWindow *window = [self window];
    BOOL hadFocus = window && [[window firstResponder] isKindOfClass:[NSView class]] && [(NSView *)[window firstResponder] isDescendantOf:self];

    if (page == nil) {
        showsPage = NO;
        [pdfView setDocument:nil];
        [textView setString:@""];
        [titleField setStringValue:@""];
        [saveButton setHidden:YES];
        [self showContentView:nil];
        return;
    }

    showsPage = YES;
    shownState = [page state];
    [titleField setStringValue:[page title]];
    [titleField setToolTip:[page title]];

    PDFDocument *document = nil;
    if (shownState == SKAskWorkPageStateReady && [page PDFData])
        document = [[PDFDocument alloc] initWithData:[page PDFData]];

    if ([document pageCount] > 0) {
        [pdfView setDocument:document];
        [textView setString:@""];
        [saveButton setHidden:NO];
        [self showContentView:pdfView];
        // a new document: its top, now and after PDFKit has done its bookkeeping (as Skim's snapshots wait)
        keepsPageTop = YES;
        [self setNeedsLayout:YES];
        [self schedulePageTopScroll];
        DISPATCH_MAIN_AFTER_SEC(0.25, ^{
            if (self->keepsPageTop)
                [self scrollPageToTop];
        });
    } else if (shownState == SKAskWorkPageStatePending) {
        [pdfView setDocument:nil];
        [textView setString:@""];
        [saveButton setHidden:YES];
        [self showContentView:pendingView];
    } else {
        // Failed, or Ready with data PDFKit cannot read: still show what Claude wrote
        [pdfView setDocument:nil];
        [saveButton setHidden:YES];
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
    NSDictionary *sourceAttributes = @{NSFontAttributeName: [NSFont userFixedPitchFontOfSize:[NSFont smallSystemFontSize]] ?: [NSFont systemFontOfSize:[NSFont smallSystemFontSize]], NSForegroundColorAttributeName: [NSColor textColor]};
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] initWithString:note attributes:noteAttributes];
    if ([reason length] > 0)
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:[@"\n" stringByAppendingString:reason] attributes:noteAttributes]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n\n" attributes:noteAttributes]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:[page content] attributes:sourceAttributes]];
    [[textView textStorage] setAttributedString:text];
    [textView scrollRangeToVisible:NSMakeRange(0, 0)];
}

#pragma mark Actions

- (NSString *)suggestedFileName {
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

// The one place in Find and Ask that writes a file: where the reader says, when the reader says.
- (IBAction)saveAsPDF:(id)sender {
    NSData *data = [page state] == SKAskWorkPageStateReady ? [page PDFData] : nil;
    NSWindow *window = [self window];
    if (data == nil || window == nil) {
        NSBeep();
        return;
    }
    NSSavePanel *savePanel = [NSSavePanel savePanel];
    [savePanel setAllowedFileTypes:@[@"pdf"]];
    [savePanel setCanSelectHiddenExtension:YES];
    [savePanel setNameFieldStringValue:[self suggestedFileName]];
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

- (IBAction)close:(id)sender {
    [delegate askPageOverlayViewDidClose:self];
}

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
// to open anything outside the app. Links within the page still work.
- (void)PDFViewWillClickOnLink:(PDFView *)sender withURL:(NSURL *)url {
}

@end
