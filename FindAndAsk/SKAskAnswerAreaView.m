//
//  SKAskAnswerAreaView.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskAnswerAreaView.h"

#define ANSWER_INSET_WIDTH  8.0
#define ANSWER_INSET_HEIGHT 8.0
// the text column never gets wider than this, for comfortable line lengths
#define MAX_TEXT_WIDTH      620.0
#define MIN_TEXT_WIDTH      40.0
#define SEPARATOR_WIDTH     1.0
#define BOTTOM_SLOP         2.0

#pragma mark SKAskAnswerTextView

@implementation SKAskAnswerTextView

- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(performFindPanelAction:) ||
        aSelector == @selector(centerSelectionInVisibleArea:))
        return NO;
    return [super respondsToSelector:aSelector];
}

// NSTextView turns Esc into completion; pass it up the responder chain to the
// bar's controller instead (the view controller follows its view in the chain)
- (void)cancelOperation:(id)sender {
    [[self nextResponder] tryToPerform:@selector(cancelOperation:) with:sender];
}

@end

#pragma mark - SKAskShadowView

@implementation SKAskShadowView

- (NSView *)hitTest:(NSPoint)point {
    return nil;
}

- (void)drawRect:(NSRect)dirtyRect {
    NSColor *shadowColor = [NSColor shadowColor];
    NSGradient *gradient = [[NSGradient alloc] initWithStartingColor:[shadowColor colorWithAlphaComponent:0.12] endingColor:[shadowColor colorWithAlphaComponent:0.0]];
    // 270 degrees: from the top (next to the panel) down
    [gradient drawInRect:[self bounds] angle:270.0];
}

@end

#pragma mark - SKAskFillView

// Fills its bounds with a color (a tint over the material before 10.14, or the
// bottom separator). Ignores clicks.
@interface SKAskFillView : NSView {
    NSColor *fillColor;
}
@property (nonatomic, strong, nullable) NSColor *fillColor;
@end

@implementation SKAskFillView

@synthesize fillColor;

- (void)setFillColor:(NSColor *)color {
    fillColor = color;
    [self setNeedsDisplay:YES];
}

- (NSView *)hitTest:(NSPoint)point {
    return nil;
}

- (void)drawRect:(NSRect)dirtyRect {
    if (fillColor) {
        [fillColor setFill];
        NSRectFillUsingOperation([self bounds], NSCompositingOperationSourceOver);
    }
}

@end

#pragma mark - SKAskResizeHandle

#define RESIZE_HANDLE_HEIGHT 6.0
#define GRIP_WIDTH           36.0
#define GRIP_HEIGHT          3.0

@implementation SKAskResizeHandle {
    CGFloat dragStartY;
    BOOL dragging;
}

@synthesize delegate, dragging;

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        [self setAccessibilityElement:YES];
        [self setAccessibilityRole:NSAccessibilitySplitterRole];
        [self setAccessibilityLabel:NSLocalizedString(@"answer height", @"Accessibility description")];
        [self setToolTip:NSLocalizedString(@"Drag to make the answer taller or shorter. Double-click for the standard height.", @"Tool tip message")];
    }
    return self;
}

// A transparent view in a full size content window could otherwise let a
// drag move the window; this drag only ever changes the panel's height.
- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)resetCursorRects {
    [self addCursorRect:[self bounds] cursor:[NSCursor resizeUpDownCursor]];
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect bounds = [self bounds];
    NSRect grip = NSMakeRect(floor(NSMidX(bounds) - 0.5 * GRIP_WIDTH), floor(NSMidY(bounds) - 0.5 * GRIP_HEIGHT), GRIP_WIDTH, GRIP_HEIGHT);
    [[NSColor tertiaryLabelColor] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:grip xRadius:0.5 * GRIP_HEIGHT yRadius:0.5 * GRIP_HEIGHT] fill];
}

- (void)mouseDown:(NSEvent *)event {
    if ([event clickCount] == 2) {
        dragging = NO;
        [delegate resizeHandleWasDoubleClicked:self];
        return;
    }
    dragStartY = [event locationInWindow].y;
    dragging = NO;
}

- (void)mouseDragged:(NSEvent *)event {
    if (dragging == NO) {
        dragging = YES;
        [delegate resizeHandleDidBeginDragging:self];
    }
    // window coordinates grow upward, so moving the mouse down makes the panel taller
    [delegate resizeHandle:self didDragByDistance:dragStartY - [event locationInWindow].y];
}

- (void)mouseUp:(NSEvent *)event {
    if (dragging) {
        dragging = NO;
        [delegate resizeHandleDidEndDragging:self];
    }
}

@end

#pragma mark - SKAskAnswerAreaView

@implementation SKAskAnswerAreaView {
    SKAskFillView *backgroundView;
    SKAskFillView *separatorView;
    NSScrollView *scrollView;
    SKAskAnswerTextView *textView;
    NSTextStorage *textStorage;
    SKAskResizeHandle *resizeHandle;
}

@synthesize scrollView, textView, textStorage, resizeHandle;
@dynamic displayedTextStorage;
@dynamic minimumHeight;
@dynamic scrolledToBottom;

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        NSRect bounds = [self bounds];
        NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];

        // An opaque reading background: translucent material over dense page
        // text is hard to read. The strip above keeps Skim's bar material.
        backgroundView = [[SKAskFillView alloc] initWithFrame:bounds];
        [backgroundView setTranslatesAutoresizingMaskIntoConstraints:NO];
        [backgroundView setFillColor:[NSColor textBackgroundColor]];
        [self addSubview:backgroundView];

        NSColor *separatorColor = nil;
        if (@available(macOS 10.14, *))
            separatorColor = [NSColor separatorColor];
        else
            separatorColor = [NSColor colorWithGenericGamma22White:0.8 alpha:0.35];

        scrollView = [[NSScrollView alloc] initWithFrame:bounds];
        [scrollView setTranslatesAutoresizingMaskIntoConstraints:NO];
        [scrollView setBorderType:NSNoBorder];
        [scrollView setDrawsBackground:NO];
        [scrollView setHasVerticalScroller:YES];
        [scrollView setHasHorizontalScroller:NO];
        [scrollView setAutohidesScrollers:YES];
        // in a full size content window the panel can pass under the title bar
        // while it slides; never let that inset the text
        [scrollView setAutomaticallyAdjustsContentInsets:NO];
        [scrollView setContentInsets:NSEdgeInsetsMake(0.0, 0.0, 0.0, 0.0)];
        [[scrollView contentView] setPostsBoundsChangedNotifications:YES];
        [[scrollView contentView] setPostsFrameChangedNotifications:YES];

        NSSize contentSize = [scrollView contentSize];
        textStorage = [[NSTextStorage alloc] init];
        NSLayoutManager *layoutManager = [[NSLayoutManager alloc] init];
        [textStorage addLayoutManager:layoutManager];
        NSTextContainer *textContainer = [[NSTextContainer alloc] initWithSize:NSMakeSize(contentSize.width, FLT_MAX)];
        // the width is set in -updateTextContainerWidth, from the scroll view's
        // width, so a legacy scroller appearing does not rewrap the text
        [textContainer setWidthTracksTextView:NO];
        [textContainer setHeightTracksTextView:NO];
        [layoutManager addTextContainer:textContainer];
        textView = [[SKAskAnswerTextView alloc] initWithFrame:NSMakeRect(0.0, 0.0, contentSize.width, 0.0) textContainer:textContainer];
        [textView setMinSize:NSMakeSize(0.0, 0.0)];
        [textView setMaxSize:NSMakeSize(FLT_MAX, FLT_MAX)];
        [textView setVerticallyResizable:YES];
        [textView setHorizontallyResizable:NO];
        [textView setAutoresizingMask:NSViewWidthSizable];
        [textView setTextContainerInset:NSMakeSize(ANSWER_INSET_WIDTH, ANSWER_INSET_HEIGHT)];
        [textView setEditable:NO];
        [textView setSelectable:YES];
        [textView setRichText:YES];
        [textView setImportsGraphics:NO];
        [textView setUsesFontPanel:NO];
        [textView setUsesRuler:NO];
        [textView setDrawsBackground:NO];
        [textView setAllowsUndo:NO];
        [textView setPostsFrameChangedNotifications:YES];
        [scrollView setDocumentView:textView];
        [self addSubview:scrollView];

        // on top of the text, so text scrolled under it does not hide it
        separatorView = [[SKAskFillView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(bounds), SEPARATOR_WIDTH)];
        [separatorView setTranslatesAutoresizingMaskIntoConstraints:NO];
        [separatorView setFillColor:separatorColor];
        [self addSubview:separatorView];

        // Nothing here has a fixed height except the separator, which has no
        // top constraint, so every height of this view down to 0 is satisfiable.
        for (NSView *view in @[backgroundView, scrollView]) {
            [constraints addObject:[[view topAnchor] constraintEqualToAnchor:[self topAnchor]]];
            [constraints addObject:[[view leadingAnchor] constraintEqualToAnchor:[self leadingAnchor]]];
            [constraints addObject:[[self trailingAnchor] constraintEqualToAnchor:[view trailingAnchor]]];
            [constraints addObject:[[self bottomAnchor] constraintEqualToAnchor:[view bottomAnchor]]];
        }
        [constraints addObject:[[separatorView leadingAnchor] constraintEqualToAnchor:[self leadingAnchor]]];
        [constraints addObject:[[self trailingAnchor] constraintEqualToAnchor:[separatorView trailingAnchor]]];
        [constraints addObject:[[self bottomAnchor] constraintEqualToAnchor:[separatorView bottomAnchor]]];
        [constraints addObject:[[separatorView heightAnchor] constraintEqualToConstant:SEPARATOR_WIDTH]];

        // on top of everything, over the separator; like the separator it has
        // no top constraint, so a panel shorter than it is still satisfiable
        resizeHandle = [[SKAskResizeHandle alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(bounds), RESIZE_HANDLE_HEIGHT)];
        [resizeHandle setTranslatesAutoresizingMaskIntoConstraints:NO];
        [resizeHandle setIdentifier:@"SKAskResizeHandle"];
        [self addSubview:resizeHandle];
        [constraints addObject:[[resizeHandle leadingAnchor] constraintEqualToAnchor:[self leadingAnchor]]];
        [constraints addObject:[[self trailingAnchor] constraintEqualToAnchor:[resizeHandle trailingAnchor]]];
        [constraints addObject:[[self bottomAnchor] constraintEqualToAnchor:[resizeHandle bottomAnchor]]];
        [constraints addObject:[[resizeHandle heightAnchor] constraintEqualToConstant:RESIZE_HANDLE_HEIGHT]];
        [NSLayoutConstraint activateConstraints:constraints];
    }
    return self;
}

- (BOOL)updateTextContainerWidth {
    CGFloat available = NSWidth([scrollView frame]) - 2.0 * [textView textContainerInset].width;
    // reserve a legacy scroller's width whether or not it shows, so the text
    // wraps the same either way and the height does not flip-flop at the cap
    if ([scrollView scrollerStyle] == NSScrollerStyleLegacy)
        available -= [NSScroller scrollerWidthForControlSize:NSControlSizeRegular scrollerStyle:NSScrollerStyleLegacy];
    CGFloat width = floor(MIN(MAX_TEXT_WIDTH, MAX(MIN_TEXT_WIDTH, available)));
    NSTextContainer *textContainer = [textView textContainer];
    if (fabs([textContainer containerSize].width - width) < 0.5)
        return NO;
    [textContainer setContainerSize:NSMakeSize(width, FLT_MAX)];
    return YES;
}

- (CGFloat)layOutTextAndReturnFittingHeight {
    [self updateTextContainerWidth];
    if ([[self displayedTextStorage] length] == 0)
        return 0.0;
    NSLayoutManager *layoutManager = [textView layoutManager];
    NSTextContainer *textContainer = [textView textContainer];
    [layoutManager ensureLayoutForTextContainer:textContainer];
    // the text view would size itself lazily; do it now so scrolling sees the new height
    [textView sizeToFit];
    return ceil(NSHeight([layoutManager usedRectForTextContainer:textContainer]) + 2.0 * [textView textContainerInset].height);
}

- (NSTextStorage *)displayedTextStorage {
    return [[textView layoutManager] textStorage] ?: textStorage;
}

- (void)showTextStorage:(NSTextStorage *)storage {
    NSLayoutManager *layoutManager = [textView layoutManager];
    if (storage == nil)
        storage = textStorage;
    if (layoutManager && [layoutManager textStorage] != storage) {
        // a selection in the storage going away means nothing in the other one
        [textView setSelectedRange:NSMakeRange(0, 0)];
        [layoutManager replaceTextStorage:storage];
    }
}

- (CGFloat)minimumHeight {
    return RESIZE_HANDLE_HEIGHT;
}

- (void)updateForHeight:(CGFloat)height {
    BOOL showsText = height >= 2.0 * [textView textContainerInset].height;
    if ([scrollView isHidden] == showsText)
        [scrollView setHidden:showsText == NO];
}

- (BOOL)isScrolledToBottom {
    NSRect visibleRect = [[scrollView contentView] documentVisibleRect];
    return NSMaxY(visibleRect) >= NSHeight([textView frame]) - BOTTOM_SLOP;
}

- (void)scrollAnswerPageUp:(BOOL)up {
    NSClipView *clipView = [scrollView contentView];
    NSRect bounds = [clipView bounds];
    CGFloat page = MAX(NSHeight(bounds) - [scrollView verticalPageScroll], 0.5 * NSHeight(bounds));
    CGFloat maxY = MAX(0.0, NSHeight([textView frame]) - NSHeight(bounds));
    CGFloat y = MIN(maxY, MAX(0.0, NSMinY(bounds) + (up ? -page : page)));
    [clipView scrollToPoint:NSMakePoint(NSMinX(bounds), y)];
    [scrollView reflectScrolledClipView:clipView];
}

- (void)scrollToBottom {
    NSClipView *clipView = [scrollView contentView];
    // the text view is flipped, so the end of the text is at its maximum y
    CGFloat y = MAX(0.0, NSHeight([textView frame]) - NSHeight([clipView bounds]));
    if (fabs(NSMinY([clipView bounds]) - y) < 0.5)
        return;
    [clipView scrollToPoint:NSMakePoint(0.0, y)];
    [scrollView reflectScrolledClipView:clipView];
}

@end
