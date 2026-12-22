//
//  SKFindAskController.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKFindAskController.h"
#import <Quartz/Quartz.h>
#import "SKAskSession.h"
#import "SKAskAnswer.h"
#import "SKAskSettings.h"
#import "SKAskErrors.h"
#import "SKAskMarkdown.h"
#import "SKAskAnswerAreaView.h"
#import "SKAskWorkPage.h"
#import "SKAskPageTypesetter.h"
#import "SKTopBarView.h"
#import "SKSearchFieldCell.h"
#import "NSMenu_SKExtensions.h"
#import "NSSegmentedControl_SKExtensions.h"
#import "NSView_SKExtensions.h"
#import "NSWindow_SKExtensions.h"

// The strip is Skim's own FindBar.xib (see -loadStripFromFindBarNib); these
// only place what the nib does not have.
#define STRIP_HEIGHT        36.0
#define SPINNER_GAP         4.0

#define SHADOW_HEIGHT       4.0
// The panel's height is min(text height, cap); the cap is
// +[SKAskSettings answerHeightFraction] of the content view's height, which
// the user drags. It is computed here and written as the constant of one
// constraint at 490, below NSLayoutPriorityWindowSizeStayPut (500): nothing
// about the answer panel may ever resize the window or the views around it.
// Two backstops, neither of which can ask for height: required
// height <= SKAskMaximumAnswerHeightFraction (1.0) x content height, and
// "the shadow under the panel ends above the content view's bottom" at 495.
// The drag range is in points: from just the resize handle
// (-minimumAnswerHeight) to the whole area under the strip (-maximumAnswerHeight).
#define ANSWER_HEIGHT_PRIORITY 490.0
#define ANSWER_FITS_PRIORITY   495.0
// At most this many renderings of a streaming answer per second
#define RENDER_INTERVAL     (1.0 / 30.0)
#define MAX_TOOLTIP_LENGTH  300
#define PAGE_IMAGES_MODE_TAG_BASE 100
#define WORK_PAGES_MODE_TAG_BASE  200
#define READING_MODE_TAG_BASE     300
#define PAGES_PLACEMENT_TAG_BASE  210
// The status label never gets wider than this (or than Find's "Not found"),
// so a long "Reading pp. 12–30…" truncates instead of squeezing the field.
#define MAX_STATUS_WIDTH    160.0

#define BODY_FONT_SIZE      13.0
#define LINE_SPACING        2.0
#define PARAGRAPH_SPACING   6.0
#define QUESTION_SPACING    16.0

// API keys look like "sk-ant-api03-..."; anything shorter than this is a typo
#define API_KEY_PREFIX      @"sk-ant-"
#define MIN_API_KEY_LENGTH  20

// Links in the transcript: this prefix and an index into linkTargets (a
// citation to reveal, or a question to ask again).
static NSString * const SKAskLinkPrefix = @"skim-find-and-ask:";

static char SKAskPagesOnlyObservationContext;

// Where to create a key; the same domain the error messages name
static NSString * const SKAskAPIKeysURLString = @"https://platform.claude.com/settings/keys";

// Identifiers the self-test finds the views by (FindAndAsk/SKAskSelfTest.m)
static NSString * const SKAskBarIdentifier = @"SKAskBar";
static NSString * const SKAskStripIdentifier = @"SKAskStrip";
static NSString * const SKAskQuestionFieldIdentifier = @"SKAskQuestionField";
static NSString * const SKAskSpinnerIdentifier = @"SKAskSpinner";
static NSString * const SKAskAskButtonIdentifier = @"SKAskAskButton";
static NSString * const SKAskStatusLabelIdentifier = @"SKAskStatusLabel";
static NSString * const SKAskDoneButtonIdentifier = @"SKAskDoneButton";
static NSString * const SKAskAnswerAreaIdentifier = @"SKAskAnswerArea";
static NSString * const SKAskAnswerTextViewIdentifier = @"SKAskAnswerTextView";

// Length of the longest common prefix of two attributed strings, characters
// and attributes both, never splitting a composed character sequence.
static NSUInteger SKAskCommonPrefixLength(NSAttributedString *oldString, NSAttributedString *newString) {
    NSString *oldText = [oldString string];
    NSString *newText = [newString string];
    NSUInteger length = [[oldText commonPrefixWithString:newText options:NSLiteralSearch] length];
    length = MIN(length, MIN([oldText length], [newText length]));
    if (length > 0 && length < [newText length])
        length = [newText rangeOfComposedCharacterSequenceAtIndex:length].location;
    if (length > 0 && length < [oldText length])
        length = MIN(length, [oldText rangeOfComposedCharacterSequenceAtIndex:length].location);
    NSUInteger i = 0;
    while (i < length) {
        NSRange oldRange, newRange;
        NSDictionary *oldAttributes = [oldString attributesAtIndex:i effectiveRange:&oldRange];
        NSDictionary *newAttributes = [newString attributesAtIndex:i effectiveRange:&newRange];
        if ([oldAttributes isEqualToDictionary:newAttributes] == NO)
            return i;
        i = MIN(NSMaxRange(oldRange), NSMaxRange(newRange));
    }
    return length;
}

#pragma mark Private classes

// The controller's view. Clicks on its own empty area (the shadow band below
// the answer panel) go through to the PDF. Esc pressed on a focused control of
// the bar that does not handle it itself (a button) goes to the controller.
@interface SKAskContainerView : NSView
@end

@implementation SKAskContainerView

- (NSView *)hitTest:(NSPoint)point {
    NSView *view = [super hitTest:point];
    return view == self ? nil : view;
}

- (void)keyDown:(NSEvent *)event {
    NSEventModifierFlags flags = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;
    if ([[event charactersIgnoringModifiers] isEqualToString:@"\033"] && (flags & ~NSEventModifierFlagFunction) == 0)
        [self tryToPerform:@selector(cancelOperation:) with:self];
    else
        [super keyDown:event];
}

@end

// The File's Owner while FindBar.xib is loaded for the Ask strip: it answers
// to the outlets, actions and binding the nib names (those of
// SKFindController), so the nib loads exactly as it does for the Find bar.
// The controller then takes the views and rewires them.
@interface SKAskFindBarNibOwner : NSObject
@property (nonatomic, nullable, strong) NSView *view;
@property (nonatomic, nullable, strong) NSSearchField *findField;
@property (nonatomic, nullable, strong) NSTextField *messageField;
@property (nonatomic, nullable, strong) NSButton *doneButton;
@property (nonatomic, nullable, strong) NSSegmentedControl *navigationButton;
@property (nonatomic, nullable, strong) NSLayoutConstraint *topConstraint;
@property (nonatomic, nullable, copy) NSString *findString;
- (IBAction)find:(nullable id)sender;
- (IBAction)remove:(nullable id)sender;
@end

@implementation SKAskFindBarNibOwner
@synthesize view, findField, messageField, doneButton, navigationButton, topConstraint, findString;
- (IBAction)find:(id)sender {}
- (IBAction)remove:(id)sender {}
@end

// One question and what came of it.
@interface SKAskBarExchange : NSObject
@property (nonatomic, copy) NSString *question;
@property (nonatomic, strong, nullable) SKAskAnswer *answer;
@property (nonatomic, copy, nullable) NSString *errorMessage;
@property (nonatomic, copy, nullable) NSString *errorSuggestion;
// shown as a quiet note (secondary text, no warning sign), not as an error
@property (nonatomic) BOOL notice;
// the error may go away when asked again: offer Ask Again
@property (nonatomic) BOOL retryable;
@property (nonatomic) BOOL stopped;
// a failed attempt (API key problem) or a note that the next question replaces
@property (nonatomic) BOOL replaceable;
// where it is in the transcript, and which entries of linkTargets its links use, once frozen
@property (nonatomic) NSRange transcriptRange;
@property (nonatomic) NSRange linkRange;
@end

@implementation SKAskBarExchange
@synthesize question, answer, errorMessage, errorSuggestion, notice, retryable, stopped, replaceable, transcriptRange, linkRange;
@end

#pragma mark -

@interface SKFindAskController () <SKAskSessionDelegate, NSSearchFieldDelegate, NSTextViewDelegate, NSAlertDelegate, SKAskResizeHandleDelegate>
- (IBAction)askOrStop:(id)sender;
- (IBAction)selectModel:(id)sender;
- (IBAction)selectPageImagesMode:(id)sender;
- (IBAction)selectReadingMode:(id)sender;
- (IBAction)selectWorkPagesMode:(id)sender;
- (IBAction)selectPagesPlacement:(id)sender;
- (IBAction)showAPIKeySheet:(id)sender;
- (IBAction)newConversation:(id)sender;
- (IBAction)copyAnswer:(id)sender;
- (IBAction)askAgain:(id)sender;
- (IBAction)questionFieldAction:(id)sender;
- (void)scheduledRender;
- (void)scheduledAnswerAreaUpdate;
- (void)answerTextViewFrameDidChange:(NSNotification *)notification;
- (void)answerClipViewFrameDidChange:(NSNotification *)notification;
- (void)answerClipViewBoundsDidChange:(NSNotification *)notification;
- (void)contentViewFrameDidChange:(NSNotification *)notification;
- (void)workPagesDidChange:(NSNotification *)notification;
- (void)workPageWasReplaced:(NSNotification *)notification;
@end

// The view tree (all Auto Layout except the text view, the scroll view's document view):
//
//   SKAskContainerView "SKAskBar"            top pinned by the window controller
//   |- SKTopBarView "SKAskStrip"              36 high, like the find bar; its top is topConstraint
//   |    |- (FindBar.xib) status "SKAskStatusLabel" with spinner "SKAskSpinner",
//   |       field "SKAskQuestionField", ask/stop "SKAskAskButton", Done "SKAskDoneButton"
//   |- SKAskAnswerAreaView "SKAskAnswerArea"  below the strip; height = one constraint
//   |    |- background, scroll view > SKAskAnswerTextView "SKAskAnswerTextView", separator
//   |- SKAskShadowView                        4 high, below the answer panel
//
// Only the strip takes space from the PDF; the answer panel and the shadow
// overlay it. The panel's top is the strip's bottom, so it can only grow down.
//
// An answer keeps streaming while the bar is hidden (Done, or swapped for the
// find bar); only Stop, Esc while answering, a new question, New
// Conversation, another document and closing the window stop it.
//
// Pages Only (session.pagesOnly): there is no chat and the panel never opens,
// not even for an error (the reader asked for none). The transcript is still
// written, errors included, to a text storage nothing lays out (the text view
// shows an empty one), and comes back when the mode changes. The strip's
// status label and the ask/stop control say what is happening.

@implementation SKFindAskController {
    SKAskSession *session;

    // Pages Only
    BOOL pagesOnly;
    // shown in place of the transcript, so nothing lays the transcript out
    NSTextStorage *blankStorage;


    SKTopBarView *strip;
    NSSearchField *field;
    NSProgressIndicator *spinner;
    NSTextField *statusLabel;
    NSSegmentedControl *askControl;
    NSButton *doneButton;
    // the hidden status label is empty and held at the width Find's "Not
    // found" has, so it takes the same room without holding text that reads
    // like an error
    NSLayoutConstraint *idleStatusWidthConstraint;
    NSLayoutConstraint *spinnerRoomConstraint;
    NSImage *askImage;
    NSImage *stopImage;
    SKAskAnswerAreaView *answerArea;
    SKAskShadowView *shadowView;
    NSLayoutConstraint *stripTopConstraint;
    NSLayoutConstraint *answerHeightConstraint;
    NSArray<NSLayoutConstraint *> *superviewConstraints;

    // The transcript: text before frozenLength belongs to finished exchanges
    // (frozenExchanges) and is never touched again; the current exchange is
    // rendered after it. renderedExchange is what was last put there, so
    // only the changed tail of the text storage is replaced.
    SKAskBarExchange *currentExchange;
    NSMutableArray<SKAskBarExchange *> *frozenExchanges;
    NSUInteger frozenLength;
    NSAttributedString *renderedExchange;
    NSMutableArray *linkTargets;
    NSUInteger frozenLinkCount;
    // while a finished exchange is rendered again: where its links go in linkTargets
    NSUInteger linkCursor;
    NSUInteger linkCursorEnd;
    BOOL linkCursorOverflowed;

    // questions of this conversation, for Up and Down in the field
    NSMutableArray<NSString *> *questionHistory;
    NSUInteger historyIndex;
    NSString *historyDraft;

    // the API key sheet while it is open
    NSSecureTextField *apiKeyField;
    NSButton *apiKeySaveButton;

    NSString *pendingQuestion;
    NSString *retryStatus;
    double indexingProgress;
    NSTimeInterval lastRenderTime;
    CGFloat lastMeasuredWidth;
    NSSize lastClipSize;
    BOOL awaitingAnswer;
    BOOL renderScheduled;
    BOOL answerAreaUpdateScheduled;
    // keep the end of the transcript in view; cleared when the user scrolls up
    BOOL followsAnswer;
    BOOL isScrollingAnswer;
    BOOL isRemovingBar;
    BOOL keySheetIsOpen;

    // dragging the resize handle
    __weak NSView *observedSuperview;
    CGFloat lastTextHeight;
    CGFloat dragStartHeight;
    CGFloat dragStartCap;
    double dragFraction;
    BOOL isDraggingHeight;
    BOOL didDragHeight;
}

@synthesize delegate, session;
@dynamic PDFDocument, topConstraint, height, stripView, answerView, questionField;

- (instancetype)initWithPDFDocument:(PDFDocument *)document {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        session = [[SKAskSession alloc] initWithPDFDocument:document];
        [session setDelegate:self];
        // pages finish typesetting after their answer: their footer links follow
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(workPagesDidChange:) name:SKAskSessionWorkPagesDidChangeNotification object:session];
        // a link to a page that was written again goes to the new version, titled as it is
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(workPageWasReplaced:) name:SKAskSessionDidReplaceWorkPageNotification object:session];
        [session addObserver:self forKeyPath:@"pagesOnly" options:0 context:&SKAskPagesOnlyObservationContext];
        pagesOnly = [session pagesOnly];
        blankStorage = [[NSTextStorage alloc] init];
        linkCursor = NSNotFound;
        frozenExchanges = [[NSMutableArray alloc] init];
        linkTargets = [[NSMutableArray alloc] init];
        questionHistory = [[NSMutableArray alloc] init];
        historyIndex = NSNotFound;
        frozenLength = 0;
        frozenLinkCount = 0;
        indexingProgress = 0.0;
        lastRenderTime = 0.0;
        lastMeasuredWidth = -1.0;
        lastClipSize = NSZeroSize;
        awaitingAnswer = NO;
        renderScheduled = NO;
        answerAreaUpdateScheduled = NO;
        followsAnswer = YES;
        isScrollingAnswer = NO;
        isRemovingBar = NO;
        keySheetIsOpen = NO;
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    @try { [session removeObserver:self forKeyPath:@"pagesOnly" context:&SKAskPagesOnlyObservationContext]; }
    @catch (id e) {}
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [session setDelegate:nil];
    [session cancel];
    [[answerArea textView] setDelegate:nil];
    [field setDelegate:nil];
    [apiKeyField setDelegate:nil];
}

- (void)cancelScheduledUpdates {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(scheduledRender) object:nil];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(scheduledAnswerAreaUpdate) object:nil];
    renderScheduled = NO;
    answerAreaUpdateScheduled = NO;
}

- (void)invalidate {
    [self cancelScheduledUpdates];
    awaitingAnswer = NO;
    pendingQuestion = nil;
    [spinner stopAnimation:nil];
    // also stops indexing, which would otherwise keep reading the closed document
    [session setDelegate:nil];
    [session setPDFDocument:nil];
}

#pragma mark View

- (NSString *)toolTipForModel:(NSString *)model {
    if ([model rangeOfString:@"haiku"].location != NSNotFound)
        return NSLocalizedString(@"Fastest and least expensive", @"Tool tip message");
    if ([model rangeOfString:@"sonnet"].location != NSNotFound)
        return NSLocalizedString(@"Balanced (default)", @"Tool tip message");
    if ([model rangeOfString:@"opus"].location != NSNotFound)
        return NSLocalizedString(@"Most capable; costs the most", @"Tool tip message");
    return nil;
}

// Models from fastest to most capable
- (NSArray<NSString *> *)orderedModels {
    NSArray<NSString *> *models = [SKAskSettings availableModels];
    NSArray<NSString *> *order = @[@"haiku", @"sonnet", @"opus"];
    return [models sortedArrayUsingComparator:^NSComparisonResult(NSString *model1, NSString *model2){
        NSUInteger i1 = NSNotFound, i2 = NSNotFound, i;
        for (i = 0; i < [order count]; i++) {
            if (i1 == NSNotFound && [model1 rangeOfString:[order objectAtIndex:i]].location != NSNotFound)
                i1 = i;
            if (i2 == NSNotFound && [model2 rangeOfString:[order objectAtIndex:i]].location != NSNotFound)
                i2 = i;
        }
        if (i1 < i2)
            return NSOrderedAscending;
        if (i1 > i2)
            return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

// The options: the field's magnifier menu, as Find's holds "Ignore Case".
- (NSMenu *)optionsMenu {
    NSMenu *menu = [NSMenu menu];
    [menu addItemWithTitle:NSLocalizedString(@"Copy Answer", @"Menu item title") action:@selector(copyAnswer:) target:self];
    [menu addItemWithTitle:NSLocalizedString(@"New Conversation", @"Menu item title") action:@selector(newConversation:) target:self];
    [menu addItem:[NSMenuItem separatorItem]];
    // no action, so it is a disabled section title
    [menu addItemWithTitle:NSLocalizedString(@"Model", @"Menu item title") action:NULL target:nil];
    for (NSString *model in [self orderedModels]) {
        NSMenuItem *item = [menu addItemWithTitle:[SKAskSettings displayNameForModel:model] action:@selector(selectModel:) target:self];
        [item setRepresentedObject:model];
        [item setIndentationLevel:1];
        [item setToolTip:[self toolTipForModel:model]];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    // no action, so it is a disabled section title, like "Model"
    [menu addItemWithTitle:NSLocalizedString(@"Reading", @"Menu item title") action:NULL target:nil];
    NSArray<NSArray *> *readingModes = @[
        @[@(SKAskReadingModeMoreWhenNeeded), NSLocalizedString(@"More When Needed", @"Menu item title"), NSLocalizedString(@"Claude can read more of the document, such as whole pages, sections, or search results, when the passages sent with the question are not enough (uses more tokens)", @"Tool tip message")],
        @[@(SKAskReadingModePassagesOnly), NSLocalizedString(@"Passages Only", @"Menu item title"), NSLocalizedString(@"Send only the passages that best match the question", @"Tool tip message")]];
    for (NSArray *modeInfo in readingModes) {
        NSNumber *mode = [modeInfo objectAtIndex:0];
        NSMenuItem *item = [menu addItemWithTitle:[modeInfo objectAtIndex:1] action:@selector(selectReadingMode:) target:self tag:READING_MODE_TAG_BASE + [mode integerValue]];
        [item setRepresentedObject:mode];
        [item setIndentationLevel:1];
        [item setToolTip:[modeInfo objectAtIndex:2]];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:NSLocalizedString(@"Page Images", @"Menu item title") action:NULL target:nil];
    NSArray<NSArray *> *pageImagesModes = @[
        @[@(SKAskPageImagesModeAutomatic), NSLocalizedString(@"Automatic", @"Menu item title"), NSLocalizedString(@"Send images of pages when a question is about a figure, table, or equation, about this page, or when a page has very little text", @"Tool tip message")],
        @[@(SKAskPageImagesModeAlways), NSLocalizedString(@"Always", @"Menu item title"), NSLocalizedString(@"Send images of the most relevant pages with every question (uses more tokens)", @"Tool tip message")],
        @[@(SKAskPageImagesModeNever), NSLocalizedString(@"Never", @"Menu item title"), NSLocalizedString(@"Send text only", @"Tool tip message")]];
    for (NSArray *modeInfo in pageImagesModes) {
        NSNumber *mode = [modeInfo objectAtIndex:0];
        // tags clear of anything else in this menu; the mode itself is the represented object
        NSMenuItem *item = [menu addItemWithTitle:[modeInfo objectAtIndex:1] action:@selector(selectPageImagesMode:) target:self tag:PAGE_IMAGES_MODE_TAG_BASE + [mode integerValue]];
        [item setRepresentedObject:mode];
        [item setIndentationLevel:1];
        [item setToolTip:[modeInfo objectAtIndex:2]];
    }
    // only where pages can be typeset (macOS 11 and later)
    if ([SKAskPageTypesetter isAvailable]) {
        [menu addItem:[NSMenuItem separatorItem]];
        [menu addItemWithTitle:NSLocalizedString(@"Claude’s Pages", @"Menu item title") action:NULL target:nil];
        NSArray<NSArray *> *workPagesModes = @[
            @[@(SKAskWorkPagesModeAutomatic), NSLocalizedString(@"Automatic", @"Menu item title"), NSLocalizedString(@"Claude makes a page when you ask for one, or when a diagram or a worked derivation helps", @"Tool tip message")],
            @[@(SKAskWorkPagesModeWhenAsked), NSLocalizedString(@"Only When Asked", @"Menu item title"), NSLocalizedString(@"Claude makes a page only when you ask for one", @"Tool tip message")],
            @[@(SKAskWorkPagesModeOff), NSLocalizedString(@"Off", @"Menu item title"), NSLocalizedString(@"Answers stay in the chat", @"Tool tip message")],
            // tag 203; the chat panel stays closed and every answer is a page
            @[@(SKAskWorkPagesModePagesOnly), NSLocalizedString(@"Pages Only", @"Menu item title"), NSLocalizedString(@"Claude answers only with pages: no chat, and each question gets a page that opens by itself", @"Tool tip message")]];
        for (NSArray *modeInfo in workPagesModes) {
            NSNumber *mode = [modeInfo objectAtIndex:0];
            NSMenuItem *item = [menu addItemWithTitle:[modeInfo objectAtIndex:1] action:@selector(selectWorkPagesMode:) target:self tag:WORK_PAGES_MODE_TAG_BASE + [mode integerValue]];
            [item setRepresentedObject:mode];
            [item setIndentationLevel:1];
            [item setToolTip:[modeInfo objectAtIndex:2]];
        }
        // where the pages are listed: tags 210 and 211
        [menu addItem:[NSMenuItem separatorItem]];
        [menu addItemWithTitle:NSLocalizedString(@"Claude’s Pages in the Contents Pane", @"Menu item title") action:NULL target:nil];
        NSArray<NSArray *> *placements = @[
            @[@(SKAskPagesPlacementTop), NSLocalizedString(@"At the Top", @"Menu item title"), NSLocalizedString(@"Claude’s pages are pinned above the thumbnails, in a tab of their own", @"Tool tip message")],
            @[@(SKAskPagesPlacementAfterLastPage), NSLocalizedString(@"After the Last Page", @"Menu item title"), NSLocalizedString(@"Claude’s pages follow the document’s last page in the thumbnails, numbered on; the document itself is not changed", @"Tool tip message")]];
        for (NSArray *placementInfo in placements) {
            NSNumber *placement = [placementInfo objectAtIndex:0];
            NSMenuItem *item = [menu addItemWithTitle:[placementInfo objectAtIndex:1] action:@selector(selectPagesPlacement:) target:self tag:PAGES_PLACEMENT_TAG_BASE + [placement integerValue]];
            [item setRepresentedObject:placement];
            [item setIndentationLevel:1];
            [item setToolTip:[placementInfo objectAtIndex:2]];
        }
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:NSLocalizedString(@"Set API Key…", @"Menu item title") action:@selector(showAPIKeySheet:) target:self];
    return menu;
}

// Template images for the one-segment ask/stop control, in the family of
// Find's previous/next arrows: "ask" is Find's next arrow turned to point up.
- (NSImage *)askControlImageForStop:(BOOL)stop {
    NSImage *arrow = [NSImage imageNamed:NSImageNameGoRightTemplate];
    NSSize arrowSize = arrow ? [arrow size] : NSMakeSize(10.0, 14.0);
    NSSize size = NSMakeSize(arrowSize.height, arrowSize.width);
    NSImage *image = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect dstRect){
        if (stop || arrow == nil) {
            CGFloat side = floor(0.6 * MIN(NSWidth(dstRect), NSHeight(dstRect)));
            [[NSColor blackColor] setFill];
            NSRectFill(NSMakeRect(floor(NSMidX(dstRect) - 0.5 * side), floor(NSMidY(dstRect) - 0.5 * side), side, side));
        } else {
            NSAffineTransform *transform = [NSAffineTransform transform];
            [transform translateXBy:NSMidX(dstRect) yBy:NSMidY(dstRect)];
            // counterclockwise: right becomes up
            [transform rotateByDegrees:90.0];
            [transform concat];
            [arrow drawInRect:NSMakeRect(-0.5 * arrowSize.width, -0.5 * arrowSize.height, arrowSize.width, arrowSize.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        }
        return YES;
    }];
    [image setTemplate:YES];
    return image;
}

// The lens of a magnifying glass image: the largest transparent area that is
// enclosed (not reachable from the image's edge through transparent pixels).
// Found from the system's own image, so it is right for whatever glass this
// macOS draws. Returns NO when the image has no enclosed area.
static BOOL SKAskFindLens(NSImage *image, NSPoint *center, CGFloat *radius) {
    NSSize size = [image size];
    const CGFloat scale = 4.0;
    NSInteger width = (NSInteger)ceil(size.width * scale), height = (NSInteger)ceil(size.height * scale);
    if (width < 4 || height < 4 || width > 1024 || height > 1024)
        return NO;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:width * 4 bitsPerPixel:32];
    NSGraphicsContext *context = rep ? [NSGraphicsContext graphicsContextWithBitmapImageRep:rep] : nil;
    if (context == nil)
        return NO;
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:context];
    [[NSColor clearColor] setFill];
    NSRectFillUsingOperation(NSMakeRect(0.0, 0.0, width, height), NSCompositingOperationCopy);
    [image drawInRect:NSMakeRect(0.0, 0.0, width, height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    [NSGraphicsContext restoreGraphicsState];

    const unsigned char *data = [rep bitmapData];
    NSInteger bytesPerRow = [rep bytesPerRow];
    NSInteger count = width * height;
    // 0 = ink, 1 = clear and not yet visited, 2 = reached from the edge, 3+ = enclosed areas
    NSMutableData *labelData = [NSMutableData dataWithLength:(NSUInteger)count];
    NSMutableData *stackData = [NSMutableData dataWithLength:(NSUInteger)count * sizeof(NSInteger)];
    unsigned char *labels = (unsigned char *)[labelData mutableBytes];
    NSInteger *stack = (NSInteger *)[stackData mutableBytes];
    NSInteger x, y, i;
    for (y = 0; y < height; y++)
        for (x = 0; x < width; x++)
            labels[y * width + x] = data[y * bytesPerRow + x * 4 + 3] < 96 ? 1 : 0;

    // fills the clear area around `start` with `label`; returns its size and the sum of its coordinates
    NSInteger (^fill)(NSInteger, unsigned char, double *, double *) = ^NSInteger(NSInteger start, unsigned char label, double *sumX, double *sumY){
        NSInteger top = 0, size = 0;
        stack[top++] = start;
        labels[start] = label;
        while (top > 0) {
            NSInteger p = stack[--top], px = p % width, py = p / width;
            size++;
            *sumX += px;
            *sumY += py;
            NSInteger neighbours[4] = {px > 0 ? p - 1 : -1, px + 1 < width ? p + 1 : -1, py > 0 ? p - width : -1, py + 1 < height ? p + width : -1};
            NSInteger n;
            for (n = 0; n < 4; n++) {
                if (neighbours[n] >= 0 && labels[neighbours[n]] == 1) {
                    labels[neighbours[n]] = label;
                    stack[top++] = neighbours[n];
                }
            }
        }
        return size;
    };
    double ignoredX = 0.0, ignoredY = 0.0;
    for (x = 0; x < width; x++) {
        if (labels[x] == 1) fill(x, 2, &ignoredX, &ignoredY);
        if (labels[(height - 1) * width + x] == 1) fill((height - 1) * width + x, 2, &ignoredX, &ignoredY);
    }
    for (y = 0; y < height; y++) {
        if (labels[y * width] == 1) fill(y * width, 2, &ignoredX, &ignoredY);
        if (labels[y * width + width - 1] == 1) fill(y * width + width - 1, 2, &ignoredX, &ignoredY);
    }
    NSInteger bestSize = 0;
    double bestX = 0.0, bestY = 0.0;
    for (i = 0; i < count; i++) {
        if (labels[i] == 1) {
            double sumX = 0.0, sumY = 0.0;
            NSInteger size = fill(i, 3, &sumX, &sumY);
            if (size > bestSize) {
                bestSize = size;
                bestX = sumX / size;
                bestY = sumY / size;
            }
        }
    }
    // a few pixels between anti-aliased strokes are not a lens
    if (bestSize < 16)
        return NO;
    // bitmap rows run from the top; the image's points from the bottom
    *center = NSMakePoint((bestX + 0.5) / scale, size.height - (bestY + 0.5) / scale);
    *radius = sqrt((double)bestSize / M_PI) / scale;
    return YES;
}

// The Ask field's search button: the system's own glass, as the field shows it
// (with its menu arrow), with a question mark in the lens. A template image,
// so it follows the appearance and the disabled state like the original.
- (void)putQuestionMarkInSearchGlass {
    NSButtonCell *buttonCell = [(NSSearchFieldCell *)[field cell] searchButtonCell];
    NSImage *glass = [buttonCell image];
    NSPoint lensCenter = NSZeroPoint;
    CGFloat lensRadius = 0.0;
    if (glass == nil || SKAskFindLens(glass, &lensCenter, &lensRadius) == NO)
        return;
    // Heavy and rounded: at 1x the lens is only 6 or 7 pixels across, where
    // a thin stroke blurs away; rounded ends keep the hook and dot apart.
    CGFloat targetHeight = 1.5 * lensRadius;
    NSFont *font = [NSFont systemFontOfSize:10.0 weight:NSFontWeightHeavy];
    if (@available(macOS 10.15, *)) {
        NSFontDescriptor *rounded = [[font fontDescriptor] fontDescriptorWithDesign:NSFontDescriptorSystemDesignRounded];
        if (rounded)
            font = [NSFont fontWithDescriptor:rounded size:10.0] ?: font;
    }
    // the glyph through AppKit's text system, which picks it as it would for drawing
    NSTextStorage *glyphStorage = [[NSTextStorage alloc] initWithString:@"?" attributes:@{NSFontAttributeName: font}];
    NSLayoutManager *glyphLayoutManager = [[NSLayoutManager alloc] init];
    [glyphStorage addLayoutManager:glyphLayoutManager];
    if ([glyphLayoutManager numberOfGlyphs] == 0)
        return;
    CGGlyph glyph = [glyphLayoutManager CGGlyphAtIndex:0];
    NSFont *glyphFont = [glyphStorage attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL] ?: font;
    NSBezierPath *mark = [NSBezierPath bezierPath];
    [mark moveToPoint:NSZeroPoint];
    [mark appendBezierPathWithCGGlyph:glyph inFont:glyphFont];
    NSRect bounds = [mark bounds];
    if (NSHeight(bounds) <= 0.0 || NSWidth(bounds) <= 0.0)
        return;
    // as large as the lens allows, centred on the lens, not on the image
    CGFloat factor = MIN(targetHeight / NSHeight(bounds), 1.3 * lensRadius / NSWidth(bounds));
    NSAffineTransform *transform = [NSAffineTransform transform];
    [transform translateXBy:lensCenter.x yBy:lensCenter.y];
    [transform scaleBy:factor];
    [transform translateXBy:-NSMidX(bounds) yBy:-NSMidY(bounds)];
    [mark transformUsingAffineTransform:transform];

    NSSize size = [glass size];
    // At 1x the lens is about 6 pixels across and an outline glyph smears into
    // a blob, so there the mark is drawn pixel by pixel instead: the 3 x 5
    // question mark of small pixel fonts, on whole pixels, centred on the
    // lens. At 2x and above the glyph outline is used.
    CGFloat pixelLeft = round(lensCenter.x - 1.5), pixelBottom = round(lensCenter.y - 2.5);
    BOOL pixelMarkFits = 2.0 * lensRadius >= 5.5;
    NSImage *image = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect dstRect){
        [glass drawInRect:dstRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [[NSColor blackColor] setFill];
        CGContextRef context = [[NSGraphicsContext currentContext] CGContext];
        CGFloat deviceScale = context ? fabs(CGContextGetUserSpaceToDeviceSpaceTransform(context).a) : 2.0;
        if (deviceScale < 1.5 && pixelMarkFits && NSEqualSizes(dstRect.size, size)) {
            // rows from the top: ###, ..#, .#., ..., .#.
            static const char *rows[5] = {"###", "..#", ".#.", "...", ".#."};
            NSInteger row, column;
            for (row = 0; row < 5; row++) {
                for (column = 0; column < 3; column++) {
                    if (rows[row][column] == '#')
                        NSRectFill(NSMakeRect(NSMinX(dstRect) + pixelLeft + column, NSMinY(dstRect) + pixelBottom + 4 - row, 1.0, 1.0));
                }
            }
        } else {
            [mark fill];
        }
        return YES;
    }];
    [image setTemplate:YES];
    // also how it is recognised from outside (the self-test)
    [image setAccessibilityDescription:NSLocalizedString(@"Ask options", @"Accessibility description")];
    [buttonCell setImage:image];
    if ([buttonCell alternateImage])
        [buttonCell setAlternateImage:image];
}

// The strip is the Find bar itself: FindBar.xib is loaded again and its bar
// (SKTopBarView with the "Not found" label, search field, previous/next
// control and Done, and all its constraints) is taken over. So both bars have
// the same classes, sizes, fonts, bezels, margins and localized Done, on every
// macOS, and switching between Cmd-F and Shift-Cmd-F changes only the words.
- (void)loadStripFromFindBarNib {
    SKAskFindBarNibOwner *owner = [[SKAskFindBarNibOwner alloc] init];
    NSNib *nib = [[NSNib alloc] initWithNibNamed:@"FindBar" bundle:nil];
    NSArray *topLevelObjects = nil;
    if ([nib instantiateWithOwner:owner topLevelObjects:&topLevelObjects] == NO || [[[owner view] subviews] count] == 0) {
        NSLog(@"Find and Ask: could not load FindBar.xib");
        strip = [[SKTopBarView alloc] initWithFrame:NSMakeRect(0.0, 0.0, 400.0, STRIP_HEIGHT)];
        [strip setTranslatesAutoresizingMaskIntoConstraints:NO];
        [[[strip heightAnchor] constraintEqualToConstant:STRIP_HEIGHT] setActive:YES];
        field = [[NSSearchField alloc] initWithFrame:NSMakeRect(8.0, 7.0, 200.0, 22.0)];
        [strip addSubview:field];
    } else {
        // like -[SKFindController height]: the bar is the root's first subview
        NSView *bar = [[[owner view] subviews] firstObject];
        strip = [bar isKindOfClass:[SKTopBarView class]] ? (SKTopBarView *)bar : nil;
        // drops the nib root's constraints on the bar; the bar's own (height, controls) stay
        [bar removeFromSuperview];
        if (strip == nil) {
            strip = [[SKTopBarView alloc] initWithFrame:[bar frame]];
            [strip setTranslatesAutoresizingMaskIntoConstraints:NO];
            [[[strip heightAnchor] constraintEqualToConstant:STRIP_HEIGHT] setActive:YES];
        }
        field = [owner findField];
        statusLabel = [owner messageField];
        askControl = [owner navigationButton];
        doneButton = [owner doneButton];
    }
    [strip setTranslatesAutoresizingMaskIntoConstraints:NO];
    [strip setIdentifier:SKAskStripIdentifier];
    [strip setAccessibilityLabel:NSLocalizedString(@"find and ask bar", @"Accessibility description")];

    // the field: Find's, holding a question
    [field unbind:NSValueBinding];
    [field setStringValue:@""];
    [field setIdentifier:SKAskQuestionFieldIdentifier];
    // the same word as the Find bar's field; the magnifying glass with a
    // question mark, and VoiceOver's label, tell the two apart
    [field setPlaceholderString:NSLocalizedString(@"Inquire", @"placeholder")];
    [field setSearchMenuTemplate:[self optionsMenu]];
    [self putQuestionMarkInSearchGlass];
    [field setDelegate:self];
    // sent as the text changes and when it is cleared (Return is handled in -control:textView:doCommandBySelector:)
    [field setTarget:self];
    [field setAction:@selector(questionFieldAction:)];
    [field setAccessibilityLabel:NSLocalizedString(@"Ask", @"Accessibility description")];

    // where Find says "Not found": the short status, shown and hidden the same way
    if (statusLabel) {
        // A status can be longer than "Not found": it truncates (the tool tip
        // has it whole) at a width that is never below the idle text's, so
        // the idle strip measures exactly like Find's.
        [[statusLabel cell] setScrollable:NO];
        [[statusLabel cell] setLineBreakMode:NSLineBreakByTruncatingTail];
        CGFloat idleWidth = [statusLabel intrinsicContentSize].width;
        CGFloat maxWidth = MAX(MAX_STATUS_WIDTH, ceil(idleWidth));
        [[[statusLabel widthAnchor] constraintLessThanOrEqualToConstant:maxWidth] setActive:YES];
        idleStatusWidthConstraint = [[statusLabel widthAnchor] constraintEqualToConstant:idleWidth];
        [idleStatusWidthConstraint setActive:YES];
        [statusLabel setStringValue:@""];
    }
    [statusLabel setIdentifier:SKAskStatusLabelIdentifier];
    [statusLabel setHidden:YES];

    // where Find has previous/next: one segment, ask or stop, as wide as Find's two
    if (askControl) {
        CGFloat findWidth = [askControl intrinsicContentSize].width;
        [askControl setSegmentCount:1];
        [askControl setImage:[self askControlImageForStop:NO] forSegment:0];
        // the nib gives each segment a fixed width (19); what the control adds
        // around its segments is measured, so the one segment fills Find's width
        CGFloat segmentWidth = [askControl widthForSegment:0];
        CGFloat overhead = [askControl intrinsicContentSize].width - segmentWidth;
        if (segmentWidth > 0.0 && findWidth > overhead + 1.0)
            [askControl setWidth:findWidth - overhead forSegment:0];
        [askControl setTarget:self];
        [askControl setAction:@selector(askOrStop:)];
        [askControl setIdentifier:SKAskAskButtonIdentifier];
    }

    // Done closes; no Esc key equivalent (unlike Find's): Esc is handled where
    // the focus is (-cancelOperation:), so it never closes the bar from the PDF
    // and does exactly one thing: stop an answer, or else close the bar.
    [doneButton setTarget:self];
    [doneButton setAction:@selector(remove:)];
    [doneButton setKeyEquivalent:@""];
    [doneButton setIdentifier:SKAskDoneButtonIdentifier];

    // the spinner sits left of the status label and is shown with it, so
    // while the label is hidden it takes nothing from the field
    spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0.0, 0.0, 16.0, 16.0)];
    [spinner setTranslatesAutoresizingMaskIntoConstraints:NO];
    [spinner setIdentifier:SKAskSpinnerIdentifier];
    [spinner setStyle:NSProgressIndicatorStyleSpinning];
    [spinner setControlSize:NSControlSizeSmall];
    [spinner setIndeterminate:YES];
    [spinner setDisplayedWhenStopped:NO];
    [spinner setHidden:YES];
    [strip addSubview:spinner];
    if (statusLabel) {
        // The size the small spinner has anyway, at a priority below its
        // intrinsic size's hugging and compression, so it changes nothing when
        // AppKit gives the spinner an intrinsic size and pins it down when it
        // does not (its leading edge is otherwise free while it is hidden).
        NSLayoutConstraint *spinnerWidth = [[spinner widthAnchor] constraintEqualToConstant:16.0];
        NSLayoutConstraint *spinnerHeight = [[spinner heightAnchor] constraintEqualToConstant:16.0];
        [spinnerWidth setPriority:200.0];
        [spinnerHeight setPriority:200.0];
        [NSLayoutConstraint activateConstraints:@[
            [[spinner trailingAnchor] constraintEqualToAnchor:[statusLabel leadingAnchor] constant:-SPINNER_GAP],
            [[spinner centerYAnchor] constraintEqualToAnchor:[statusLabel centerYAnchor]],
            spinnerWidth,
            spinnerHeight]];
        // keeps the spinner inside the strip while it shows; above the label's
        // own leading constraint (251) and below everything that is required,
        // so it can only give way
        spinnerRoomConstraint = [[spinner leadingAnchor] constraintGreaterThanOrEqualToAnchor:[strip leadingAnchor] constant:8.0];
        [spinnerRoomConstraint setPriority:252.0];
    }
}

- (void)loadView {
    NSRect frame = NSMakeRect(0.0, 0.0, 400.0, STRIP_HEIGHT + SHADOW_HEIGHT);
    SKAskContainerView *view = [[SKAskContainerView alloc] initWithFrame:frame];
    [view setTranslatesAutoresizingMaskIntoConstraints:NO];
    [view setIdentifier:SKAskBarIdentifier];

    [self loadStripFromFindBarNib];
    [view addSubview:strip];

    // the answer panel
    answerArea = [[SKAskAnswerAreaView alloc] initWithFrame:NSMakeRect(0.0, SHADOW_HEIGHT, NSWidth(frame), 0.0)];
    [answerArea setTranslatesAutoresizingMaskIntoConstraints:NO];
    [answerArea setIdentifier:SKAskAnswerAreaIdentifier];
    [answerArea setHidden:YES];
    SKAskAnswerTextView *textView = [answerArea textView];
    [textView setIdentifier:SKAskAnswerTextViewIdentifier];
    [textView setLinkTextAttributes:@{NSForegroundColorAttributeName: [NSColor linkColor], NSCursorAttributeName: [NSCursor pointingHandCursor]}];
    [textView setDelegate:self];
    [textView setAccessibilityLabel:NSLocalizedString(@"answer", @"Accessibility description")];
    [[answerArea resizeHandle] setDelegate:self];
    [view addSubview:answerArea];

    shadowView = [[SKAskShadowView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frame), SHADOW_HEIGHT)];
    [shadowView setTranslatesAutoresizingMaskIntoConstraints:NO];
    [shadowView setHidden:YES];
    [view addSubview:shadowView];

    stripTopConstraint = [[strip topAnchor] constraintEqualToAnchor:[view topAnchor]];
    answerHeightConstraint = [[answerArea heightAnchor] constraintEqualToConstant:0.0];
    [answerHeightConstraint setPriority:ANSWER_HEIGHT_PRIORITY];
    [NSLayoutConstraint activateConstraints:@[
        // vertical chain: strip, answer panel, shadow; the view is as tall as they are
        stripTopConstraint,
        [[answerArea topAnchor] constraintEqualToAnchor:[strip bottomAnchor]],
        answerHeightConstraint,
        [[answerArea heightAnchor] constraintGreaterThanOrEqualToConstant:0.0],
        [[shadowView topAnchor] constraintEqualToAnchor:[answerArea bottomAnchor]],
        [[shadowView heightAnchor] constraintEqualToConstant:SHADOW_HEIGHT],
        [[view bottomAnchor] constraintEqualToAnchor:[shadowView bottomAnchor]],
        // full width
        [[strip leadingAnchor] constraintEqualToAnchor:[view leadingAnchor]],
        [[view trailingAnchor] constraintEqualToAnchor:[strip trailingAnchor]],
        [[answerArea leadingAnchor] constraintEqualToAnchor:[view leadingAnchor]],
        [[view trailingAnchor] constraintEqualToAnchor:[answerArea trailingAnchor]],
        [[shadowView leadingAnchor] constraintEqualToAnchor:[view leadingAnchor]],
        [[view trailingAnchor] constraintEqualToAnchor:[shadowView trailingAnchor]]]];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    NSClipView *clipView = [[answerArea scrollView] contentView];
    [nc addObserver:self selector:@selector(answerTextViewFrameDidChange:) name:NSViewFrameDidChangeNotification object:textView];
    [nc addObserver:self selector:@selector(answerClipViewFrameDidChange:) name:NSViewFrameDidChangeNotification object:clipView];
    [nc addObserver:self selector:@selector(answerClipViewBoundsDidChange:) name:NSViewBoundsDidChangeNotification object:clipView];

    [self setView:view];

    [self updateControls];
}

#pragma mark Accessors

- (NSLayoutConstraint *)topConstraint {
    (void)[self view];
    return stripTopConstraint;
}

- (CGFloat)height {
    return STRIP_HEIGHT;
}

- (NSView *)stripView {
    (void)[self view];
    return strip;
}

- (NSView *)answerView {
    if ([self isViewLoaded] == NO || [answerArea isHidden] || [answerHeightConstraint constant] < 0.5)
        return nil;
    return answerArea;
}

- (NSSearchField *)questionField {
    (void)[self view];
    return field;
}

- (PDFDocument *)PDFDocument {
    return [session PDFDocument];
}

- (void)setPDFDocument:(PDFDocument *)document {
    if (document == [session PDFDocument])
        return;
    awaitingAnswer = NO;
    retryStatus = nil;
    [self cancelScheduledUpdates];
    [session setPDFDocument:document];
    [self clearTranscript];
    if ([self isViewLoaded] && [[self view] window])
        [self prepareSession];
    [self updateControls];
}

- (void)setReloadedPDFDocument:(PDFDocument *)document {
    if (document == [session PDFDocument])
        return;
    if ([session PDFDocument] == nil || document == nil) {
        [self setPDFDocument:document];
        return;
    }
    // the same file, read again: keep the transcript, read the new text
    if (awaitingAnswer) {
        awaitingAnswer = NO;
        retryStatus = nil;
        [currentExchange setStopped:YES];
        [self renderNow];
        [self freezeCurrentExchange];
    } else {
        [self dropReplaceableExchange];
    }
    // keeps the conversation, so follow-up questions still have their context
    [session replacePDFDocumentKeepingConversation:document];
    if ([self isViewLoaded] && [[self view] window])
        [self prepareSession];
    [self updateControls];
}

- (void)documentDidUnlock {
    [session invalidateIndex];
    // the note asking to unlock the document has done its job
    [self dropReplaceableExchange];
    if ([self isViewLoaded] && [[self view] window])
        [self prepareSession];
    [self updateControls];
}

#pragma mark Adding and removing

- (void)didAddFindAskBar {
    NSView *view = [self view];
    NSView *superview = [view superview];

    if (superviewConstraints)
        [NSLayoutConstraint deactivateConstraints:superviewConstraints];
    superviewConstraints = nil;
    if (superview) {
        // The panel's maximum height. Neither can ever ask for more height than
        // the content view has: the first is satisfied by any height of the
        // panel down to 0, the second gives way (below the window's size) when
        // the window is too short for even the strip.
        NSLayoutConstraint *fitsConstraint = [[superview bottomAnchor] constraintGreaterThanOrEqualToAnchor:[shadowView bottomAnchor]];
        [fitsConstraint setPriority:ANSWER_FITS_PRIORITY];
        superviewConstraints = @[
            [[answerArea heightAnchor] constraintLessThanOrEqualToAnchor:[superview heightAnchor] multiplier:SKAskMaximumAnswerHeightFraction],
            fitsConstraint];
        [NSLayoutConstraint activateConstraints:superviewConstraints];
    }

    // the cap is a fraction of the content view's height, so it follows window resizes
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    if (observedSuperview)
        [nc removeObserver:self name:NSViewFrameDidChangeNotification object:observedSuperview];
    observedSuperview = superview;
    if (superview)
        [nc addObserver:self selector:@selector(contentViewFrameDidChange:) name:NSViewFrameDidChangeNotification object:superview];

    isRemovingBar = NO;
    lastMeasuredWidth = -1.0;

    // faded out when the bar last slid away
    if ([answerArea alphaValue] < 1.0 || [shadowView alphaValue] < 1.0) {
        if ([NSView shouldShowSlideAnimation]) {
            [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context){
                    [context setDuration:0.5 * [context duration]];
                    [[self->answerArea animator] setAlphaValue:1.0];
                    [[self->shadowView animator] setAlphaValue:1.0];
                }
                completionHandler:^{}];
        } else {
            [answerArea setAlphaValue:1.0];
            [shadowView setAlphaValue:1.0];
        }
    }

    [self prepareSession];
    [self updateControls];
    // text that streamed in while the bar was hidden
    if (renderScheduled)
        [self renderNow];
    else
        [self updateAnswerArea];
}

- (void)willRemoveFindAskBarAnimating:(BOOL)animate {
    // From here on the panel keeps its height: it slides away with the strip.
    // An answer in flight keeps streaming into the transcript.
    isRemovingBar = YES;
    isDraggingHeight = NO;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(scheduledAnswerAreaUpdate) object:nil];
    answerAreaUpdateScheduled = NO;
    historyIndex = NSNotFound;
    if (animate) {
        [[answerArea animator] setAlphaValue:0.0];
        [[shadowView animator] setAlphaValue:0.0];
    }
}

// Done: always closes the bar. An answer in flight keeps streaming.
- (IBAction)remove:(id)sender {
    if ([[self view] window] == nil)
        return;
    [delegate removeFindAskController];
}

#pragma mark Actions

- (IBAction)askOrStop:(id)sender {
    if (awaitingAnswer)
        [self stopAnswer];
    else
        [self askQuestion:[field stringValue]];
}

- (IBAction)questionFieldAction:(id)sender {
    [self updateControls];
}

- (NSString *)modelForMenuItem:(NSMenuItem *)menuItem {
    id model = [menuItem representedObject];
    return [model isKindOfClass:[NSString class]] ? model : nil;
}

- (IBAction)selectReadingMode:(id)sender {
    id mode = [sender respondsToSelector:@selector(representedObject)] ? [sender representedObject] : nil;
    if ([mode isKindOfClass:[NSNumber class]])
        [SKAskSettings setReadingMode:(SKAskReadingMode)[mode integerValue]];
}

- (IBAction)selectPageImagesMode:(id)sender {
    id mode = [sender respondsToSelector:@selector(representedObject)] ? [sender representedObject] : nil;
    if ([mode isKindOfClass:[NSNumber class]])
        [SKAskSettings setPageImagesMode:(SKAskPageImagesMode)[mode integerValue]];
}

- (IBAction)selectWorkPagesMode:(id)sender {
    id mode = [sender respondsToSelector:@selector(representedObject)] ? [sender representedObject] : nil;
    if ([mode isKindOfClass:[NSNumber class]])
        [SKAskSettings setWorkPagesMode:(SKAskWorkPagesMode)[mode integerValue]];
}

- (IBAction)selectPagesPlacement:(id)sender {
    id placement = [sender respondsToSelector:@selector(representedObject)] ? [sender representedObject] : nil;
    if ([placement isKindOfClass:[NSNumber class]])
        [SKAskSettings setPagesPlacement:(SKAskPagesPlacement)[placement integerValue]];
}

- (IBAction)selectModel:(id)sender {
    NSString *model = [self modelForMenuItem:sender];
    if (model)
        [SKAskSettings setModel:model];
    [self updateControls];
}

- (IBAction)showAPIKeySheet:(id)sender {
    pendingQuestion = nil;
    if ([self beginAPIKeySheetForError:nil] == NO)
        NSBeep();
}

- (IBAction)newConversation:(id)sender {
    awaitingAnswer = NO;
    retryStatus = nil;
    [session resetConversation];
    [questionHistory removeAllObjects];
    historyIndex = NSNotFound;
    [self clearTranscript];
    [self updateControls];
    NSWindow *window = [[self view] window];
    if (window && [window attachedSheet] == nil)
        [window makeFirstResponder:field];
}

// The exchange a menu item is about: its represented object, or the latest one with an answer.
- (SKAskBarExchange *)exchangeForSender:(id)sender {
    id exchange = [sender respondsToSelector:@selector(representedObject)] ? [sender representedObject] : nil;
    if ([exchange isKindOfClass:[SKAskBarExchange class]])
        return exchange;
    if ([[[currentExchange answer] text] length] > 0)
        return currentExchange;
    for (SKAskBarExchange *anExchange in [frozenExchanges reverseObjectEnumerator]) {
        if ([[[anExchange answer] text] length] > 0)
            return anExchange;
    }
    return nil;
}

- (IBAction)copyAnswer:(id)sender {
    SKAskBarExchange *exchange = [self exchangeForSender:sender];
    NSAttributedString *string = [self attributedStringForCopyingExchange:exchange];
    if ([string length] == 0) {
        NSBeep();
        return;
    }
    NSPasteboard *pboard = [NSPasteboard generalPasteboard];
    [pboard clearContents];
    [pboard writeObjects:@[string]];
}

- (IBAction)askAgain:(id)sender {
    SKAskBarExchange *exchange = [self exchangeForSender:sender];
    if ([[exchange question] length] > 0)
        [self askQuestion:[exchange question]];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    SEL action = [menuItem action];
    if (action == @selector(selectReadingMode:)) {
        id mode = [menuItem representedObject];
        BOOL isCurrent = [mode isKindOfClass:[NSNumber class]] && [mode integerValue] == (NSInteger)[SKAskSettings readingMode];
        [menuItem setState:isCurrent ? NSControlStateValueOn : NSControlStateValueOff];
        return YES;
    } else if (action == @selector(selectPageImagesMode:)) {
        id mode = [menuItem representedObject];
        BOOL isCurrent = [mode isKindOfClass:[NSNumber class]] && [mode integerValue] == (NSInteger)[SKAskSettings pageImagesMode];
        [menuItem setState:isCurrent ? NSControlStateValueOn : NSControlStateValueOff];
        return YES;
    } else if (action == @selector(selectWorkPagesMode:)) {
        id mode = [menuItem representedObject];
        BOOL isCurrent = [mode isKindOfClass:[NSNumber class]] && [mode integerValue] == (NSInteger)[SKAskSettings workPagesMode];
        [menuItem setState:isCurrent ? NSControlStateValueOn : NSControlStateValueOff];
        return YES;
    } else if (action == @selector(selectPagesPlacement:)) {
        id placement = [menuItem representedObject];
        BOOL isCurrent = [placement isKindOfClass:[NSNumber class]] && [placement integerValue] == (NSInteger)[SKAskSettings pagesPlacement];
        [menuItem setState:isCurrent ? NSControlStateValueOn : NSControlStateValueOff];
        return YES;
    } else if (action == @selector(selectModel:)) {
        NSString *model = [self modelForMenuItem:menuItem];
        [menuItem setState:[model isEqualToString:[SKAskSettings model]] ? NSControlStateValueOn : NSControlStateValueOff];
        return YES;
    } else if (action == @selector(newConversation:)) {
        return awaitingAnswer || [[answerArea textStorage] length] > 0 || [[session answers] count] > 0;
    } else if (action == @selector(copyAnswer:)) {
        return [[[[self exchangeForSender:menuItem] answer] text] length] > 0;
    } else if (action == @selector(askAgain:)) {
        return [[[self exchangeForSender:menuItem] question] length] > 0;
    }
    return YES;
}

#pragma mark Asking

- (void)askQuestion:(NSString *)question {
    question = [question stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([question length] == 0)
        return;
    if (awaitingAnswer && [[currentExchange question] isEqualToString:question])
        return;

    if ([[session PDFDocument] isLocked]) {
        [self showNotice:NSLocalizedString(@"Unlock the document to ask questions about it.", @"Error message") suggestion:nil];
        return;
    }

    if ([SKAskSettings hasAPIKey] == NO) {
        pendingQuestion = question;
        if ([self beginAPIKeySheetForError:nil] == NO) {
            // another sheet is open: say what is missing where the answer would go
            pendingQuestion = nil;
            NSError *error = [SKAskErrors missingAPIKeyError];
            [self showError:[error localizedDescription] suggestion:[error localizedRecoverySuggestion] question:question];
        }
        return;
    }

    if (currentExchange) {
        if ([currentExchange replaceable]) {
            // drop the failed attempt or note
            currentExchange = nil;
            [self renderNow];
        } else {
            // the session cancels the question in flight when asked a new one
            if (awaitingAnswer)
                [currentExchange setStopped:YES];
            awaitingAnswer = NO;
            [self renderNow];
            [self freezeCurrentExchange];
        }
    }

    if ([[questionHistory lastObject] isEqualToString:question] == NO)
        [questionHistory addObject:question];
    historyIndex = NSNotFound;
    historyDraft = nil;

    SKAskBarExchange *exchange = [[SKAskBarExchange alloc] init];
    [exchange setQuestion:question];
    currentExchange = exchange;
    awaitingAnswer = YES;
    retryStatus = nil;
    indexingProgress = 0.0;
    followsAnswer = YES;
    [self updateControls];
    [self renderNow];

    NSUInteger pageIndex = NSNotFound;
    if ([delegate respondsToSelector:@selector(currentPageIndexForFindAskController:)])
        pageIndex = [delegate currentPageIndexForFindAskController:self];
    [session setCurrentPageIndex:pageIndex];
    [session ask:question];
}

- (void)stopAnswer {
    if (awaitingAnswer == NO)
        return;
    awaitingAnswer = NO;
    retryStatus = nil;
    [session cancel];
    if (currentExchange) {
        // the partial answer stays, marked as stopped, with Ask Again
        [currentExchange setStopped:YES];
        [self renderNow];
        [self freezeCurrentExchange];
    }
    [self updateControls];
}

- (void)cancelOrClose {
    if (awaitingAnswer)
        [self stopAnswer];
    else
        [self remove:nil];
}

// Esc wherever the focus is in the bar: the field (through
// -control:textView:doCommandBySelector:), the answer text
// (SKAskAnswerTextView), a focused button (SKAskContainerView -keyDown:).
// Stops an answer in flight; otherwise closes the bar.
- (void)cancelOperation:(id)sender {
    [self cancelOrClose];
}

// A locked document has no text yet; indexing it would leave an empty index after unlocking.
- (void)prepareSession {
    if ([[session PDFDocument] isLocked] == NO)
        [session prepare];
}

- (void)freezeCurrentExchange {
    NSUInteger length = [[answerArea textStorage] length];
    if (currentExchange) {
        [currentExchange setTranscriptRange:NSMakeRange(MIN(frozenLength, length), length - MIN(frozenLength, length))];
        NSUInteger linkCount = [linkTargets count];
        [currentExchange setLinkRange:NSMakeRange(MIN(frozenLinkCount, linkCount), linkCount - MIN(frozenLinkCount, linkCount))];
        [frozenExchanges addObject:currentExchange];
    }
    frozenLength = length;
    frozenLinkCount = [linkTargets count];
    renderedExchange = nil;
    currentExchange = nil;
}

// Removes a failed attempt or a note that is still the current exchange.
- (void)dropReplaceableExchange {
    if (currentExchange && [currentExchange replaceable] && awaitingAnswer == NO) {
        currentExchange = nil;
        [self renderNow];
    }
}

- (void)clearTranscript {
    currentExchange = nil;
    renderedExchange = nil;
    pendingQuestion = nil;
    frozenLength = 0;
    frozenLinkCount = 0;
    followsAnswer = YES;
    [frozenExchanges removeAllObjects];
    [linkTargets removeAllObjects];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(scheduledRender) object:nil];
    renderScheduled = NO;
    if ([self isViewLoaded] == NO)
        return;
    NSTextStorage *textStorage = [answerArea textStorage];
    if ([textStorage length] > 0)
        [textStorage setAttributedString:[[NSAttributedString alloc] init]];
    [self updateAnswerArea];
}

// Puts a replaceable exchange where answers go (the next question replaces it).
- (void)showReplaceableExchange:(SKAskBarExchange *)exchange {
    if (awaitingAnswer) {
        NSBeep();
        return;
    }
    if (currentExchange && [currentExchange replaceable] == NO)
        [self freezeCurrentExchange];
    [exchange setReplaceable:YES];
    currentExchange = exchange;
    renderedExchange = nil;
    followsAnswer = YES;
    [self renderNow];
}

// A quiet note, like "Unlock the document…" or a scanned document.
- (void)showNotice:(NSString *)message suggestion:(NSString *)suggestion {
    SKAskBarExchange *exchange = [[SKAskBarExchange alloc] init];
    [exchange setQuestion:@""];
    [exchange setErrorMessage:message];
    [exchange setErrorSuggestion:suggestion];
    [exchange setNotice:YES];
    [self showReplaceableExchange:exchange];
}

// An error not from the session, like a Keychain failure.
- (void)showError:(NSString *)message suggestion:(NSString *)suggestion question:(NSString *)question {
    SKAskBarExchange *exchange = [[SKAskBarExchange alloc] init];
    [exchange setQuestion:question ?: @""];
    [exchange setErrorMessage:message];
    [exchange setErrorSuggestion:suggestion];
    [self showReplaceableExchange:exchange];
}

- (void)updateControls {
    if (strip == nil)
        return;
    NSString *question = [[field stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    // tag 1 while an answer is in flight (the control stops it), 0 when it asks
    [askControl setTag:awaitingAnswer ? 1 : 0 forSegment:0];
    if (askImage == nil) {
        askImage = [self askControlImageForStop:NO];
        stopImage = [self askControlImageForStop:YES];
    }
    [askControl setImage:awaitingAnswer ? stopImage : askImage forSegment:0];
    [askControl setHelp:awaitingAnswer ? NSLocalizedString(@"Stop", @"Tool tip message") : NSLocalizedString(@"Ask", @"Tool tip message") forSegment:0];
    [askControl setEnabled:awaitingAnswer || [question length] > 0];

    BOOL busy = awaitingAnswer || [session isIndexing] || (pagesOnly && [self isTypesettingPageOfLastAnswer]);
    NSString *status = busy ? [self shortStatusString] : nil;
    BOOL showsStatus = [status length] > 0;
    // hidden, the label is empty (nothing of an error ever stays in it) and is
    // held at the width of Find's hidden "Not found", so the field does not move
    [statusLabel setStringValue:showsStatus ? status : @""];
    [idleStatusWidthConstraint setActive:showsStatus == NO];
    [statusLabel setHidden:showsStatus == NO];
    [spinner setHidden:showsStatus == NO];
    [spinnerRoomConstraint setActive:showsStatus];
    if (showsStatus)
        [spinner startAnimation:nil];
    else
        [spinner stopAnimation:nil];
    // in Pages Only the strip says it all; the panel's longer wording is for the chat
    NSString *longStatus = showsStatus ? (pagesOnly ? status : [self statusString]) : nil;
    [statusLabel setToolTip:longStatus];
    [spinner setToolTip:longStatus];
    [spinner setAccessibilityLabel:longStatus];
}

// The status label in the strip: a word or two, like Find's "Not found". The
// answer panel says more.
- (NSString *)shortStatusString {
    // what Claude asked to read, while the app fetches it
    NSString *activity = awaitingAnswer ? [session activityDescription] : nil;
    if ([activity length] > 0)
        return activity;
    if (awaitingAnswer && [session isMakingWorkPage])
        return pagesOnly ? NSLocalizedString(@"Writing a page…", @"Short status message") : NSLocalizedString(@"Making a page…", @"Short status message");
    // Pages Only: after the answer, until its page is ready to open
    if (pagesOnly && awaitingAnswer == NO && [self isTypesettingPageOfLastAnswer])
        return NSLocalizedString(@"Typesetting…", @"Short status message");
    switch ([session state]) {
        case SKAskSessionStateIndexing:
            return NSLocalizedString(@"Reading…", @"Short status message");
        case SKAskSessionStateRetrieving:
            return NSLocalizedString(@"Searching…", @"Short status message");
        case SKAskSessionStateWaiting:
            return retryStatus ? NSLocalizedString(@"Busy, retrying…", @"Short status message") : NSLocalizedString(@"Thinking…", @"Short status message");
        case SKAskSessionStateStreaming:
            // in Pages Only no chat text is shown, so "answering" would promise something
            return pagesOnly ? NSLocalizedString(@"Thinking…", @"Short status message") : NSLocalizedString(@"Answering…", @"Short status message");
        case SKAskSessionStateIdle:
        default:
            if (awaitingAnswer)
                return NSLocalizedString(@"Thinking…", @"Short status message");
            return [session isIndexing] ? NSLocalizedString(@"Reading…", @"Short status message") : nil;
    }
}

// After an answer: back to the field for a follow-up, unless the focus is
// somewhere the user put it (the PDF, the answer text to copy from, ...).
- (void)focusQuestionFieldIfAppropriate {
    NSWindow *window = [[self view] window];
    if (window == nil || [window attachedSheet] || [field currentEditor])
        return;
    id responder = [window firstResponder];
    if (responder == nil || responder == window || responder == askControl || responder == doneButton)
        [window makeFirstResponder:field];
}

#pragma mark API key

- (BOOL)isPlausibleAPIKey:(NSString *)key {
    key = [key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [key hasPrefix:API_KEY_PREFIX] && [key length] >= MIN_API_KEY_LENGTH;
}

// Returns NO when the sheet cannot be shown (no window, or another sheet is open).
- (BOOL)beginAPIKeySheetForError:(NSError *)error {
    NSWindow *window = [[self view] window];
    if (window == nil || [window attachedSheet] || keySheetIsOpen)
        return NO;

    BOOL invalidKey = [[error domain] isEqualToString:SKAskErrorDomain] && [error code] == SKAskErrorInvalidAPIKey;
    BOOL hasKey = [SKAskSettings hasAPIKey];
    NSString *message = nil;
    if (invalidKey)
        message = NSLocalizedString(@"Anthropic did not accept your API key.", @"Message in alert dialog");
    else if (hasKey)
        message = NSLocalizedString(@"Change your Anthropic API key.", @"Message in alert dialog");
    else
        message = NSLocalizedString(@"Enter your Anthropic API key to use Find and Ask.", @"Message in alert dialog");
    NSString *information = NSLocalizedString(@"Find and Ask sends your question, the most relevant passages of this document and, when needed, images of its pages to Anthropic. Usage is billed to your Anthropic account. Your key is stored in your Keychain and sent only to Anthropic. To create a key, click the Help button or go to platform.claude.com.", @"Informative text in alert dialog");
    if (hasKey)
        information = [NSString stringWithFormat:@"%@\n\n%@", information, NSLocalizedString(@"A key is already saved. Enter a new key to replace it, or click Remove Key.", @"Informative text in alert dialog")];

    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:message];
    [alert setInformativeText:information];
    NSButton *saveButton = [alert addButtonWithTitle:NSLocalizedString(@"Save", @"Button title")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"Button title")];
    if (hasKey)
        [alert addButtonWithTitle:NSLocalizedString(@"Remove Key", @"Button title")];
    [alert setShowsHelp:YES];
    [alert setDelegate:self];

    NSSecureTextField *keyField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0.0, 0.0, 300.0, 22.0)];
    [keyField setPlaceholderString:NSLocalizedString(@"sk-ant-…", @"placeholder")];
    [keyField setAccessibilityLabel:NSLocalizedString(@"API key", @"Accessibility description")];
    [keyField setDelegate:self];
    [alert setAccessoryView:keyField];
    [alert layout];
    [[alert window] setInitialFirstResponder:keyField];
    // enabled once the field holds something that looks like a key
    [saveButton setEnabled:NO];

    apiKeyField = keyField;
    apiKeySaveButton = saveButton;
    keySheetIsOpen = YES;

    __weak SKFindAskController *weakSelf = self;
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse returnCode){
        [weakSelf apiKeySheetDidEndWithReturnCode:returnCode key:[keyField stringValue]];
    }];
    return YES;
}

// Help button of the key sheet
- (BOOL)alertShowHelp:(NSAlert *)alert {
    NSURL *url = [NSURL URLWithString:SKAskAPIKeysURLString];
    if (url)
        [[NSWorkspace sharedWorkspace] openURL:url];
    return YES;
}

- (void)apiKeySheetDidEndWithReturnCode:(NSModalResponse)returnCode key:(NSString *)key {
    NSString *question = pendingQuestion;
    pendingQuestion = nil;
    [apiKeyField setDelegate:nil];
    apiKeyField = nil;
    apiKeySaveButton = nil;
    keySheetIsOpen = NO;

    if (returnCode == NSAlertFirstButtonReturn) {
        key = [key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([self isPlausibleAPIKey:key] == NO) {
            // Save is only enabled for a plausible key; nothing to do
        } else if ([SKAskSettings setAPIKey:key] == NO) {
            [self showError:NSLocalizedString(@"The API key could not be saved in your Keychain.", @"Error message") suggestion:nil question:nil];
            return;
        } else if ([question length] > 0) {
            [self askQuestion:question];
            return;
        }
    } else if (returnCode == NSAlertThirdButtonReturn) {
        [SKAskSettings setAPIKey:nil];
    }
    // a key error shown without its suggestion while the sheet was open
    if (currentExchange && [currentExchange replaceable])
        [self renderNow];
}

#pragma mark Rendering

- (NSString *)pageReferenceForCitation:(SKAskCitation *)citation {
    NSString *label = [citation pageLabel];
    if ([label length] == 0)
        label = [NSString stringWithFormat:@"%lu", (unsigned long)([citation pageIndex] + 1)];
    NSString *reference = [NSString stringWithFormat:NSLocalizedString(@"p. %@", @"Citation page reference, e.g. p. 12"), label];
    return [reference stringByReplacingOccurrencesOfString:@" " withString:@" "];
}

// A link to a citation (revealed when clicked) or a question (asked again).
- (NSString *)linkForTarget:(id)target {
    NSUInteger i;
    if (linkCursor == NSNotFound) {
        [linkTargets addObject:target];
        i = [linkTargets count] - 1;
    } else if (linkCursor < linkCursorEnd && linkCursor < [linkTargets count]) {
        // rendering a finished exchange again: its links keep their numbers
        i = linkCursor++;
        [linkTargets replaceObjectAtIndex:i withObject:target];
    } else {
        // more links than before; never expected, see -renderFrozenExchangeAgain:
        linkCursorOverflowed = YES;
        i = NSNotFound;
    }
    return [NSString stringWithFormat:@"%@%lu", SKAskLinkPrefix, (unsigned long)i];
}

- (NSString *)toolTipForCitation:(SKAskCitation *)citation {
    NSString *text = [[citation citedText] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([text length] > MAX_TOOLTIP_LENGTH)
        text = [[text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:MAX_TOOLTIP_LENGTH].location] stringByAppendingString:@"…"];
    return text;
}

// A raised "p. 12" link, or for copying a plain " (p. 12)".
- (NSAttributedString *)citationMarkForCitation:(SKAskCitation *)citation attributes:(NSDictionary *)attributes forCopying:(BOOL)forCopying {
    if (forCopying)
        return [[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@" (%@)", [self pageReferenceForCitation:citation]] attributes:attributes];
    NSFont *font = [NSFont systemFontOfSize:[NSFont systemFontSizeForControlSize:NSControlSizeMini]];
    NSMutableDictionary *spaceAttributes = [NSMutableDictionary dictionaryWithObject:font forKey:NSFontAttributeName];
    NSParagraphStyle *paragraphStyle = [attributes objectForKey:NSParagraphStyleAttributeName];
    if (paragraphStyle)
        [spaceAttributes setObject:paragraphStyle forKey:NSParagraphStyleAttributeName];
    NSMutableAttributedString *mark = [[NSMutableAttributedString alloc] initWithString:@" " attributes:spaceAttributes];
    NSMutableDictionary *linkAttributes = [spaceAttributes mutableCopy];
    [linkAttributes setObject:@4.0 forKey:NSBaselineOffsetAttributeName];
    [linkAttributes setObject:[self linkForTarget:citation] forKey:NSLinkAttributeName];
    NSString *toolTip = [self toolTipForCitation:citation];
    if ([toolTip length] > 0)
        [linkAttributes setObject:toolTip forKey:NSToolTipAttributeName];
    [mark appendAttributedString:[[NSAttributedString alloc] initWithString:[self pageReferenceForCitation:citation] attributes:linkAttributes]];
    return mark;
}

- (NSParagraphStyle *)paragraphStyleWithSpacingBefore:(CGFloat)spacingBefore {
    NSMutableParagraphStyle *style = [[NSParagraphStyle defaultParagraphStyle] mutableCopy];
    [style setLineSpacing:LINE_SPACING];
    [style setParagraphSpacing:PARAGRAPH_SPACING];
    [style setParagraphSpacingBefore:spacingBefore];
    [style setLineBreakMode:NSLineBreakByWordWrapping];
    return style;
}

- (NSParagraphStyle *)listParagraphStyleForLevel:(NSUInteger)level {
    CGFloat markerIndent = 4.0 + 16.0 * level;
    CGFloat textIndent = markerIndent + 18.0;
    NSMutableParagraphStyle *style = [[self paragraphStyleWithSpacingBefore:0.0] mutableCopy];
    [style setParagraphSpacing:0.5 * PARAGRAPH_SPACING];
    [style setFirstLineHeadIndent:markerIndent];
    [style setHeadIndent:textIndent];
    // natural, so right-to-left lists indent from the right
    [style setTabStops:@[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentNatural location:textIndent options:@{}]]];
    [style setDefaultTabInterval:16.0];
    return style;
}

- (NSFont *)codeFontOfSize:(CGFloat)size {
    NSFont *font = nil;
    if (@available(macOS 10.15, *))
        font = [NSFont monospacedSystemFontOfSize:size weight:NSFontWeightRegular];
    if (font == nil)
        font = [NSFont userFixedPitchFontOfSize:size];
    return font ?: [NSFont systemFontOfSize:size];
}

- (NSAttributedString *)attributedStringForAnswer:(SKAskAnswer *)answer attributes:(NSDictionary *)attributes forCopying:(BOOL)forCopying {
    NSString *text = [answer text] ?: @"";
    SKAskMarkdownRendering *rendering = [SKAskMarkdownRendering renderingWithMarkdown:text partial:[answer isComplete] == NO];
    NSMutableAttributedString *body = [[NSMutableAttributedString alloc] initWithString:[rendering string] attributes:attributes];
    NSFont *font = [attributes objectForKey:NSFontAttributeName];
    NSFont *codeFont = [self codeFontOfSize:[font pointSize] - 1.0];

    for (SKAskMarkdownSpan *span in [rendering spans]) {
        NSRange range = [span range];
        if (NSMaxRange(range) > [body length])
            continue;
        switch ([span type]) {
            case SKAskMarkdownSpanTypeBold:
            case SKAskMarkdownSpanTypeHeading:
                [body applyFontTraits:NSBoldFontMask range:range];
                break;
            case SKAskMarkdownSpanTypeItalic:
                [body applyFontTraits:NSItalicFontMask range:range];
                break;
            case SKAskMarkdownSpanTypeCode:
                [body addAttribute:NSFontAttributeName value:codeFont range:range];
                if (forCopying == NO)
                    [body addAttribute:NSBackgroundColorAttributeName value:[NSColor quaternaryLabelColor] range:range];
                break;
            case SKAskMarkdownSpanTypeListItem:
                [body addAttribute:NSParagraphStyleAttributeName value:[self listParagraphStyleForLevel:[span level]] range:range];
                break;
        }
    }

    // citation references, after the passages they support
    NSArray<SKAskCitation *> *citations = [answer citations];
    if ([citations count] > 0) {
        NSMutableArray<NSValue *> *answerRanges = [NSMutableArray array];
        NSMutableArray<NSNumber *> *pageIndexes = [NSMutableArray array];
        NSMutableArray<NSValue *> *pageRanges = [NSMutableArray array];
        for (SKAskCitation *citation in citations) {
            [answerRanges addObject:[NSValue valueWithRange:[citation answerRange]]];
            [pageIndexes addObject:[NSNumber numberWithUnsignedInteger:[citation pageIndex]]];
            [pageRanges addObject:[NSValue valueWithRange:[citation pageRange]]];
        }
        NSArray<SKAskCitationMark *> *marks = [SKAskCitationMark marksForText:text answerRanges:answerRanges pageIndexes:pageIndexes pageRanges:pageRanges];
        // Make the marks in reading order, so a mark keeps its link while more
        // citations stream in after it (and the text before them is not
        // rendered again); insert them from the end so earlier indexes stay valid.
        NSMutableArray<NSAttributedString *> *markStrings = [NSMutableArray array];
        NSMutableArray<NSNumber *> *markLocations = [NSMutableArray array];
        NSUInteger bodyLength = [body length];
        for (SKAskCitationMark *mark in marks) {
            if ([mark citationIndex] >= [citations count])
                continue;
            NSUInteger location = MIN([rendering renderedIndexForSourceIndex:[mark sourceIndex]], bodyLength);
            // the mark belongs to the paragraph it ends, so it takes that paragraph's style (a list item's indent)
            NSMutableDictionary *markAttributes = [attributes mutableCopy];
            if (bodyLength > 0) {
                id paragraphStyle = [body attribute:NSParagraphStyleAttributeName atIndex:location < bodyLength ? location : location - 1 effectiveRange:NULL];
                if (paragraphStyle)
                    [markAttributes setObject:paragraphStyle forKey:NSParagraphStyleAttributeName];
            }
            [markStrings addObject:[self citationMarkForCitation:[citations objectAtIndex:[mark citationIndex]] attributes:markAttributes forCopying:forCopying]];
            [markLocations addObject:[NSNumber numberWithUnsignedInteger:location]];
        }
        NSUInteger i = [markStrings count];
        while (i-- > 0)
            [body insertAttributedString:[markStrings objectAtIndex:i] atIndex:[[markLocations objectAtIndex:i] unsignedIntegerValue]];
    }

    return body;
}

- (NSAttributedString *)sourcesForCitations:(NSArray<SKAskCitation *> *)citations attributes:(NSDictionary *)attributes forCopying:(BOOL)forCopying {
    NSMutableDictionary<NSNumber *, SKAskCitation *> *citationForPage = [NSMutableDictionary dictionary];
    for (SKAskCitation *citation in citations) {
        NSNumber *page = [NSNumber numberWithUnsignedInteger:[citation pageIndex]];
        if ([citationForPage objectForKey:page] == nil)
            [citationForPage setObject:citation forKey:page];
    }
    NSArray<NSNumber *> *pages = [[citationForPage allKeys] sortedArrayUsingSelector:@selector(compare:)];

    NSMutableAttributedString *sources = [[NSMutableAttributedString alloc] initWithString:NSLocalizedString(@"Sources:", @"Label before the list of cited pages") attributes:attributes];
    BOOL first = YES;
    for (NSNumber *page in pages) {
        SKAskCitation *citation = [citationForPage objectForKey:page];
        [sources appendAttributedString:[[NSAttributedString alloc] initWithString:first ? @" " : @", " attributes:attributes]];
        NSMutableDictionary *linkAttributes = [attributes mutableCopy];
        if (forCopying == NO)
            [linkAttributes setObject:[self linkForTarget:citation] forKey:NSLinkAttributeName];
        [sources appendAttributedString:[[NSAttributedString alloc] initWithString:[self pageReferenceForCitation:citation] attributes:linkAttributes]];
        first = NO;
    }
    return sources;
}

// "Claude also read: pp. 12–30, p. 41": the pages Claude fetched with its
// tools, consecutive pages as one range, each range a link to its first page
// (a citation without a passage reveals just its page).
- (NSAttributedString *)readPagesLineForAnswer:(SKAskAnswer *)answer attributes:(NSDictionary *)attributes forCopying:(BOOL)forCopying {
    NSArray<NSNumber *> *pageIndexes = [answer readPageIndexes];
    NSArray<NSString *> *pageLabels = [answer readPageLabels];
    NSUInteger count = [pageIndexes count];
    if (count == 0)
        return nil;
    NSString *(^labelAt)(NSUInteger) = ^NSString *(NSUInteger i){
        NSString *label = i < [pageLabels count] ? [pageLabels objectAtIndex:i] : nil;
        if ([label length] == 0)
            label = [NSString stringWithFormat:@"%lu", (unsigned long)([[pageIndexes objectAtIndex:i] unsignedIntegerValue] + 1)];
        return label;
    };
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:NSLocalizedString(@"Claude also read:", @"Label before the list of pages Claude read with its tools") attributes:attributes];
    NSUInteger start = 0;
    while (start < count) {
        // the run of consecutive page indexes from start
        NSUInteger end = start;
        while (end + 1 < count && [[pageIndexes objectAtIndex:end + 1] unsignedIntegerValue] == [[pageIndexes objectAtIndex:end] unsignedIntegerValue] + 1)
            end++;
        NSString *reference = nil;
        if (end == start)
            reference = [NSString stringWithFormat:NSLocalizedString(@"p. %@", @"Citation page reference, e.g. p. 12"), labelAt(start)];
        else
            reference = [NSString stringWithFormat:NSLocalizedString(@"pp. %@–%@", @"Page range, e.g. pp. 12–30"), labelAt(start), labelAt(end)];
        reference = [reference stringByReplacingOccurrencesOfString:@" " withString:@"\u00A0"];
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:start == 0 ? @" " : @", " attributes:attributes]];
        NSMutableDictionary *linkAttributes = [attributes mutableCopy];
        if (forCopying == NO) {
            SKAskCitation *page = [[SKAskCitation alloc] initWithAnswerRange:NSMakeRange(0, 0) pageIndex:[[pageIndexes objectAtIndex:start] unsignedIntegerValue] pageRange:NSMakeRange(0, 0) pageLabel:labelAt(start) citedText:@""];
            [linkAttributes setObject:[self linkForTarget:page] forKey:NSLinkAttributeName];
        }
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:reference attributes:linkAttributes]];
        start = end + 1;
    }
    return line;
}

// "Claude made: Title, Title", each a link that shows the page over the PDF.
// A page still being typeset is not a link yet, but takes its link number
// already, so the exchange's links keep their numbers when it is ready.
- (NSAttributedString *)workPagesLineForAnswer:(SKAskAnswer *)answer attributes:(NSDictionary *)attributes forCopying:(BOOL)forCopying {
    NSArray<SKAskWorkPage *> *pages = [answer workPages];
    if ([pages count] == 0)
        return nil;
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:NSLocalizedString(@"Claude made:", @"Label before the list of pages Claude made") attributes:attributes];
    BOOL first = YES;
    for (SKAskWorkPage *originalPage in pages) {
        // the newest version: a page written again under the same title replaced this one
        SKAskWorkPage *page = [session currentVersionOfWorkPage:originalPage] ?: originalPage;
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:first ? @" " : @", " attributes:attributes]];
        first = NO;
        NSMutableDictionary *titleAttributes = [attributes mutableCopy];
        NSString *title = [page title];
        if (forCopying == NO) {
            NSString *link = [self linkForTarget:page];
            if ([page state] == SKAskWorkPageStatePending)
                title = [NSString stringWithFormat:NSLocalizedString(@"%@ (typesetting…)", @"Title of a page Claude made that is not ready yet"), title];
            else
                [titleAttributes setObject:link forKey:NSLinkAttributeName];
        }
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:title attributes:titleAttributes]];
    }
    return line;
}

// "Pages shown to Claude: p. 3, p. 4", each page a link that goes to the page
// (a citation without a passage reveals just its page).
- (NSAttributedString *)imagePagesLineForAnswer:(SKAskAnswer *)answer attributes:(NSDictionary *)attributes forCopying:(BOOL)forCopying {
    NSArray<NSNumber *> *pageIndexes = [answer imagePageIndexes];
    NSArray<NSString *> *pageLabels = [answer imagePageLabels];
    if ([pageIndexes count] == 0)
        return nil;
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:NSLocalizedString(@"Pages shown to Claude:", @"Label before the list of pages sent as images") attributes:attributes];
    NSUInteger i, count = [pageIndexes count];
    for (i = 0; i < count; i++) {
        NSUInteger pageIndex = [[pageIndexes objectAtIndex:i] unsignedIntegerValue];
        NSString *label = i < [pageLabels count] ? [pageLabels objectAtIndex:i] : @"";
        SKAskCitation *page = [[SKAskCitation alloc] initWithAnswerRange:NSMakeRange(0, 0) pageIndex:pageIndex pageRange:NSMakeRange(0, 0) pageLabel:label citedText:@""];
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:i == 0 ? @" " : @", " attributes:attributes]];
        NSMutableDictionary *linkAttributes = [attributes mutableCopy];
        if (forCopying == NO)
            [linkAttributes setObject:[self linkForTarget:page] forKey:NSLinkAttributeName];
        [line appendAttributedString:[[NSAttributedString alloc] initWithString:[self pageReferenceForCitation:page] attributes:linkAttributes]];
    }
    return line;
}

- (NSString *)statusString {
    NSString *activity = awaitingAnswer ? [session activityDescription] : nil;
    if ([activity length] > 0)
        return activity;
    switch ([session state]) {
        case SKAskSessionStateIndexing:
            if (indexingProgress > 0.0)
                return [NSString stringWithFormat:NSLocalizedString(@"Reading the document… %ld%%", @"Status message, percentage done"), (long)round(100.0 * MIN(indexingProgress, 1.0))];
            return NSLocalizedString(@"Reading the document…", @"Status message");
        case SKAskSessionStateRetrieving:
            return NSLocalizedString(@"Finding relevant passages…", @"Status message");
        case SKAskSessionStateWaiting:
            return retryStatus ?: NSLocalizedString(@"Thinking…", @"Status message");
        case SKAskSessionStateStreaming:
            // "Making a page…" shows under the answer instead
            if ([[[currentExchange answer] text] length] > 0 || [session isMakingWorkPage])
                return nil;
            return NSLocalizedString(@"Thinking…", @"Status message");
        case SKAskSessionStateIdle:
        default:
            if (awaitingAnswer == NO && [session isIndexing])
                return NSLocalizedString(@"Reading the document…", @"Status message");
            return [currentExchange answer] ? nil : NSLocalizedString(@"Thinking…", @"Status message");
    }
}

- (NSFont *)questionFont {
    return [NSFont systemFontOfSize:BODY_FONT_SIZE weight:NSFontWeightSemibold] ?: [NSFont boldSystemFontOfSize:BODY_FONT_SIZE];
}

- (NSAttributedString *)attributedStringForExchange:(SKAskBarExchange *)exchange isFirst:(BOOL)isFirst {
    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] init];
    NSFont *font = [NSFont systemFontOfSize:BODY_FONT_SIZE];
    NSFont *smallFont = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    NSParagraphStyle *style = [self paragraphStyleWithSpacingBefore:0.0];
    NSDictionary *bodyAttributes = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [NSColor labelColor], NSParagraphStyleAttributeName: style};
    NSDictionary *questionAttributes = @{NSFontAttributeName: [self questionFont], NSForegroundColorAttributeName: [NSColor labelColor], NSParagraphStyleAttributeName: [self paragraphStyleWithSpacingBefore:isFirst ? 0.0 : QUESTION_SPACING]};
    NSDictionary *secondaryAttributes = @{NSFontAttributeName: smallFont, NSForegroundColorAttributeName: [NSColor secondaryLabelColor], NSParagraphStyleAttributeName: style};
    NSAttributedString *newline = [[NSAttributedString alloc] initWithString:@"\n" attributes:bodyAttributes];
    SKAskAnswer *answer = [exchange answer];

    // each piece is a paragraph; a newline goes before every piece but the very first one
    __block BOOL needsNewline = isFirst == NO;
    void (^appendParagraph)(NSAttributedString *) = ^(NSAttributedString *paragraph){
        if (needsNewline)
            [result appendAttributedString:newline];
        [result appendAttributedString:paragraph];
        needsNewline = YES;
    };
    // a secondary line, with an Ask Again link after it when the question can be asked again
    NSAttributedString *(^secondaryLine)(NSString *, BOOL) = ^NSAttributedString *(NSString *text, BOOL askAgain){
        NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:text ?: @"" attributes:secondaryAttributes];
        if (askAgain && [[exchange question] length] > 0 && (exchange != self->currentExchange || self->awaitingAnswer == NO)) {
            if ([line length] > 0)
                [line appendAttributedString:[[NSAttributedString alloc] initWithString:@" " attributes:secondaryAttributes]];
            NSMutableDictionary *linkAttributes = [secondaryAttributes mutableCopy];
            [linkAttributes setObject:[self linkForTarget:[exchange question]] forKey:NSLinkAttributeName];
            [line appendAttributedString:[[NSAttributedString alloc] initWithString:NSLocalizedString(@"Ask Again", @"Link title") attributes:linkAttributes]];
        }
        return line;
    };

    if ([[exchange question] length] > 0)
        appendParagraph([[NSAttributedString alloc] initWithString:[exchange question] attributes:questionAttributes]);

    if (exchange == currentExchange && awaitingAnswer) {
        NSString *status = [self statusString];
        if ([status length] > 0)
            appendParagraph([[NSAttributedString alloc] initWithString:status attributes:secondaryAttributes]);
    }

    if ([[answer text] length] > 0)
        appendParagraph([self attributedStringForAnswer:answer attributes:bodyAttributes forCopying:NO]);

    if ([answer isComplete] && [[answer citations] count] > 0)
        appendParagraph([self sourcesForCitations:[answer citations] attributes:secondaryAttributes forCopying:NO]);

    NSAttributedString *readPagesLine = [self readPagesLineForAnswer:answer attributes:secondaryAttributes forCopying:NO];
    if (readPagesLine)
        appendParagraph(readPagesLine);

    NSAttributedString *workPagesLine = [self workPagesLineForAnswer:answer attributes:secondaryAttributes forCopying:NO];
    if (workPagesLine)
        appendParagraph(workPagesLine);

    // from the first snapshot on, so it is there while the answer streams
    NSAttributedString *imagePagesLine = [self imagePagesLineForAnswer:answer attributes:secondaryAttributes forCopying:NO];
    if (imagePagesLine)
        appendParagraph(imagePagesLine);

    // last, so the text above it is not rendered again when it comes and goes
    if (exchange == currentExchange && awaitingAnswer && [session isMakingWorkPage])
        appendParagraph([[NSAttributedString alloc] initWithString:NSLocalizedString(@"Making a page…", @"Status message") attributes:secondaryAttributes]);

    if ([[exchange errorMessage] length] > 0) {
        if ([exchange notice]) {
            appendParagraph([[NSAttributedString alloc] initWithString:[exchange errorMessage] attributes:secondaryAttributes]);
        } else {
            // U+26A0 with the text presentation selector: a plain warning sign
            NSString *message = [@"⚠︎ " stringByAppendingString:[exchange errorMessage]];
            appendParagraph([[NSAttributedString alloc] initWithString:message attributes:bodyAttributes]);
        }
        // the key sheet says what to do while it is open
        BOOL showsSuggestion = [[exchange errorSuggestion] length] > 0 && (keySheetIsOpen == NO || exchange != currentExchange);
        // a replaceable error stays current, so Ask Again would only repeat the Ask button
        BOOL askAgain = [exchange retryable] && [exchange replaceable] == NO;
        if (showsSuggestion || askAgain)
            appendParagraph(secondaryLine(showsSuggestion ? [exchange errorSuggestion] : @"", askAgain));
    } else if ([exchange stopped]) {
        appendParagraph(secondaryLine(NSLocalizedString(@"Stopped.", @"Status message"), YES));
    }

    return result;
}

// Copy Answer: the answer with plain " (p. 12)" references and a Sources
// line, without links (RTF and plain text on the pasteboard).
- (NSAttributedString *)attributedStringForCopyingExchange:(SKAskBarExchange *)exchange {
    SKAskAnswer *answer = [exchange answer];
    if ([[answer text] length] == 0)
        return nil;
    NSFont *font = [NSFont systemFontOfSize:BODY_FONT_SIZE];
    NSDictionary *attributes = @{NSFontAttributeName: font, NSParagraphStyleAttributeName: [self paragraphStyleWithSpacingBefore:0.0]};
    NSMutableAttributedString *result = [[self attributedStringForAnswer:answer attributes:attributes forCopying:YES] mutableCopy];
    if ([answer isComplete] && [[answer citations] count] > 0) {
        [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:attributes]];
        [result appendAttributedString:[self sourcesForCitations:[answer citations] attributes:attributes forCopying:YES]];
    }
    NSAttributedString *readPagesLine = [self readPagesLineForAnswer:answer attributes:attributes forCopying:YES];
    if (readPagesLine) {
        [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:attributes]];
        [result appendAttributedString:readPagesLine];
    }
    NSAttributedString *workPagesLine = [self workPagesLineForAnswer:answer attributes:attributes forCopying:YES];
    if (workPagesLine) {
        [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:attributes]];
        [result appendAttributedString:workPagesLine];
    }
    NSAttributedString *imagePagesLine = [self imagePagesLineForAnswer:answer attributes:attributes forCopying:YES];
    if (imagePagesLine) {
        [result appendAttributedString:[[NSAttributedString alloc] initWithString:@"\n" attributes:attributes]];
        [result appendAttributedString:imagePagesLine];
    }
    return result;
}

#pragma mark Updating the transcript

// Streamed updates are coalesced to RENDER_INTERVAL; state changes that the
// user caused (ask, stop, finish, fail) render right away with -renderNow.
- (void)setNeedsRender {
    if (renderScheduled || [self isViewLoaded] == NO)
        return;
    renderScheduled = YES;
    NSTimeInterval delay = MAX(0.0, lastRenderTime + RENDER_INTERVAL - [NSDate timeIntervalSinceReferenceDate]);
    // common modes, so it also runs while the user scrolls or resizes the window
    [self performSelector:@selector(scheduledRender) withObject:nil afterDelay:delay inModes:@[NSRunLoopCommonModes]];
}

- (void)scheduledRender {
    renderScheduled = NO;
    // don't change the text under a selection being dragged out in it
    NSWindow *window = [[self view] window];
    if (([NSEvent pressedMouseButtons] & 1) != 0 && window && [window firstResponder] == [answerArea textView]) {
        lastRenderTime = [NSDate timeIntervalSinceReferenceDate];
        [self setNeedsRender];
        return;
    }
    [self renderCurrentExchange];
}

- (void)renderNow {
    if (renderScheduled) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(scheduledRender) object:nil];
        renderScheduled = NO;
    }
    [self renderCurrentExchange];
}

// Replaces the text of the current exchange (everything after frozenLength),
// only from the first character or attribute that changed, so a selection in
// the text before it survives and only new text is laid out again. Runs
// while the bar is hidden too; only the panel's height waits for the window.
- (void)renderCurrentExchange {
    if ([self isViewLoaded] == NO)
        return;
    lastRenderTime = [NSDate timeIntervalSinceReferenceDate];

    NSUInteger linkCount = [linkTargets count];
    if (frozenLinkCount > linkCount)
        frozenLinkCount = linkCount;
    [linkTargets removeObjectsInRange:NSMakeRange(frozenLinkCount, linkCount - frozenLinkCount)];

    NSAttributedString *attrString = currentExchange ? [self attributedStringForExchange:currentExchange isFirst:frozenLength == 0] : [[NSAttributedString alloc] init];
    NSTextStorage *textStorage = [answerArea textStorage];
    NSUInteger length = [textStorage length];
    if (frozenLength > length) {
        frozenLength = length;
        renderedExchange = nil;
    }
    NSUInteger oldLength = length - frozenLength;
    NSUInteger prefixLength = 0;
    if (renderedExchange && [renderedExchange length] == oldLength)
        prefixLength = SKAskCommonPrefixLength(renderedExchange, attrString);

    NSRange replaceRange = NSMakeRange(frozenLength + prefixLength, oldLength - prefixLength);
    NSAttributedString *replacement = [attrString attributedSubstringFromRange:NSMakeRange(prefixLength, [attrString length] - prefixLength)];
    if (replaceRange.length > 0 || [replacement length] > 0) {
        // The text can also get shorter: a progress note Claude wrote before
        // reading more is taken back out of the answer. Only the replaced
        // tail changes either way; a selection that ran into it is cut back
        // to the text that is left.
        NSTextView *textView = [answerArea textView];
        // a selection only means something in the storage the text view shows
        BOOL isShown = [answerArea displayedTextStorage] == textStorage;
        NSRange selection = [textView selectedRange];
        [textStorage beginEditing];
        [textStorage replaceCharactersInRange:replaceRange withAttributedString:replacement];
        [textStorage endEditing];
        NSUInteger newLength = [textStorage length];
        if (isShown && (NSMaxRange(selection) > newLength || NSMaxRange([textView selectedRange]) > newLength)) {
            NSUInteger location = MIN(selection.location, newLength);
            [textView setSelectedRange:NSMakeRange(location, MIN(NSMaxRange(selection), newLength) - location)];
        }
    }
    renderedExchange = [attrString copy];

    [self updatePanelAfterTranscriptChange];
}

// After the transcript changed: in Pages Only nothing is shown or laid out
// (a streaming answer costs no layout at all); otherwise the transcript is
// measured as always.
- (void)updatePanelAfterTranscriptChange {
    if (pagesOnly)
        [self updateControls];
    else
        [self updateAnswerArea];
}

// Pages Only came on or went off (the reader changed the setting): hide the
// panel or show the transcript, without animation, through -updateAnswerArea.
- (void)pagesOnlyDidChange {
    BOOL newValue = [session pagesOnly];
    if (newValue == pagesOnly)
        return;
    pagesOnly = newValue;
    followsAnswer = YES;
    [self updateAnswerArea];
    [self updateControls];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == &SKAskPagesOnlyObservationContext) {
        if ([NSThread isMainThread])
            [self pagesOnlyDidChange];
        else
            dispatch_async(dispatch_get_main_queue(), ^{ [self pagesOnlyDidChange]; });
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

// Pages Only: a page of the latest answer is still being typeset, or is the
// new version of a page that is being replaced.
- (BOOL)isTypesettingPageOfLastAnswer {
    SKAskBarExchange *exchange = currentExchange;
    if ([[[exchange answer] workPages] count] == 0)
        exchange = [frozenExchanges lastObject];
    for (SKAskWorkPage *page in [[exchange answer] workPages]) {
        if ([page state] == SKAskWorkPageStatePending)
            return YES;
    }
    return NO;
}

- (void)workPageWasReplaced:(NSNotification *)notification {
    if ([self isViewLoaded] == NO)
        return;
    SKAskWorkPage *oldPage = [[notification userInfo] objectForKey:SKAskSessionOldWorkPageKey];
    if (oldPage == nil)
        return;
    // every exchange that lists a version of it shows the new title and state
    if (currentExchange && [self answer:[currentExchange answer] listsVersionOfWorkPage:oldPage])
        [self setNeedsRender];
    for (SKAskBarExchange *exchange in [frozenExchanges copy]) {
        if ([self answer:[exchange answer] listsVersionOfWorkPage:oldPage])
            [self renderFrozenExchangeAgain:exchange];
    }
    [self updateControls];
}

- (BOOL)answer:(SKAskAnswer *)answer listsVersionOfWorkPage:(SKAskWorkPage *)page {
    SKAskWorkPage *current = [session currentVersionOfWorkPage:page] ?: page;
    for (SKAskWorkPage *listed in [answer workPages]) {
        if (listed == page || ([session currentVersionOfWorkPage:listed] ?: listed) == current)
            return YES;
    }
    return NO;
}

// A finished exchange whose pages changed state (typesetting finished after
// the answer did): replace its text in place. Its links keep their numbers
// (linkRange), and everything after it moves by the change in length.
- (void)renderFrozenExchangeAgain:(SKAskBarExchange *)exchange {
    NSTextStorage *textStorage = [answerArea textStorage];
    NSRange range = [exchange transcriptRange];
    NSRange linkRange = [exchange linkRange];
    if (NSMaxRange(range) > frozenLength || frozenLength > [textStorage length] || NSMaxRange(linkRange) > [linkTargets count])
        return;

    linkCursor = linkRange.location;
    linkCursorEnd = NSMaxRange(linkRange);
    linkCursorOverflowed = NO;
    NSAttributedString *attrString = [self attributedStringForExchange:exchange isFirst:range.location == 0];
    BOOL linksMatch = linkCursorOverflowed == NO && linkCursor == linkCursorEnd;
    linkCursor = NSNotFound;
    if (linksMatch == NO)
        return;

    NSUInteger prefixLength = SKAskCommonPrefixLength([textStorage attributedSubstringFromRange:range], attrString);
    if (prefixLength == range.length && prefixLength == [attrString length])
        return;
    [textStorage beginEditing];
    [textStorage replaceCharactersInRange:NSMakeRange(range.location + prefixLength, range.length - prefixLength) withAttributedString:[attrString attributedSubstringFromRange:NSMakeRange(prefixLength, [attrString length] - prefixLength)]];
    [textStorage endEditing];

    NSInteger delta = (NSInteger)[attrString length] - (NSInteger)range.length;
    [exchange setTranscriptRange:NSMakeRange(range.location, [attrString length])];
    for (SKAskBarExchange *later in frozenExchanges) {
        NSRange laterRange = [later transcriptRange];
        if (later != exchange && laterRange.location >= NSMaxRange(range))
            [later setTranscriptRange:NSMakeRange((NSUInteger)((NSInteger)laterRange.location + delta), laterRange.length)];
    }
    frozenLength = (NSUInteger)((NSInteger)frozenLength + delta);
    [self updatePanelAfterTranscriptChange];
}

- (void)workPagesDidChange:(NSNotification *)notification {
    if ([self isViewLoaded] == NO)
        return;
    // Pages Only says "Typesetting…" until the page is ready
    [self updateControls];
    SKAskWorkPage *page = [[notification userInfo] objectForKey:SKAskSessionWorkPageKey];
    if (page == nil)
        return;
    if (currentExchange) {
        if ([[[currentExchange answer] workPages] containsObject:page] || awaitingAnswer)
            [self setNeedsRender];
        if ([[[currentExchange answer] workPages] containsObject:page])
            return;
    }
    for (SKAskBarExchange *exchange in frozenExchanges) {
        if ([[[exchange answer] workPages] indexOfObjectIdenticalTo:page] != NSNotFound) {
            [self renderFrozenExchangeAgain:exchange];
            break;
        }
    }
}

#pragma mark Answer panel height and scrolling

// The largest cap there is room for: everything from the strip down to the
// content view's bottom, less the shadow under the panel, so the panel's
// bottom edge and its handle stay inside the window. It is exactly the 495
// backstop's limit, so the two never disagree.
- (CGFloat)maximumAnswerHeight {
    NSView *superview = [[self view] superview];
    if (superview == nil)
        return 0.0;
    NSRect bounds = [superview bounds];
    NSRect areaRect = [superview convertRect:[answerArea frame] fromView:[answerArea superview]];
    // from the panel's top edge to the content view's bottom edge
    CGFloat below = [superview isFlipped] ? NSMaxY(bounds) - NSMinY(areaRect) : NSMaxY(areaRect) - NSMinY(bounds);
    CGFloat room = below - SHADOW_HEIGHT;
    return floor(MAX(0.0, MIN(SKAskMaximumAnswerHeightFraction * NSHeight(bounds), room)));
}

// The least cap: just the resize handle, so the panel can always be dragged
// open again (no text has to be readable), unless the window is too short for
// even that (then the panel takes what there is, down to 0).
- (CGFloat)minimumAnswerHeight {
    return MIN([answerArea minimumHeight], [self maximumAnswerHeight]);
}

// The cap for a fraction of the content view's height, clamped.
- (CGFloat)answerHeightCapForFraction:(double)fraction {
    NSView *superview = [[self view] superview];
    CGFloat cap = round(fraction * NSHeight([superview bounds]));
    return MAX([self minimumAnswerHeight], MIN(cap, [self maximumAnswerHeight]));
}

- (CGFloat)answerHeightCap {
    return [self answerHeightCapForFraction:isDraggingHeight ? dragFraction : [SKAskSettings answerHeightFraction]];
}

// The one place that sets the panel's height: the constant of one
// constraint, set directly (never animated), to min(text height, cap).
- (void)updateAnswerArea {
    if ([self isViewLoaded] == NO)
        return;

    // while the bar is hidden or slides away it keeps its height; it is
    // measured again when it comes back
    if (isRemovingBar || [[self view] window] == nil)
        return;

    // what the panel shows: the transcript, or in Pages Only nothing (the
    // transcript keeps no layout manager then, so writing it costs nothing)
    [answerArea showTextStorage:pagesOnly ? blankStorage : nil];
    BOOL hasText = [[answerArea displayedTextStorage] length] > 0;
    if (pagesOnly && hasText == NO && [answerArea isHidden]) {
        // nothing to show and nothing shown: no measuring, no scrolling
        [shadowView setHidden:YES];
        if ([answerHeightConstraint constant] >= 0.5)
            [answerHeightConstraint setConstant:0.0];
        return;
    }
    [answerArea setHidden:hasText == NO];
    [shadowView setHidden:hasText == NO];

    SKAskAnswerTextView *textView = [answerArea textView];
    // never laid out yet: measuring now would wrap at the wrong width
    if (hasText && NSWidth([[answerArea scrollView] frame]) < 1.0)
        [[self view] layoutSubtreeIfNeeded];

    lastTextHeight = hasText ? [answerArea layOutTextAndReturnFittingHeight] : 0.0;
    lastMeasuredWidth = NSWidth([textView frame]);
    CGFloat height = MIN(lastTextHeight, [self answerHeightCap]);
    [answerArea updateForHeight:height];
    if (fabs(height - [answerHeightConstraint constant]) >= 0.5) {
        [answerHeightConstraint setConstant:height];
        // Scrolling to the end needs the panel's new height; without this the
        // scroll would use the old height and be corrected only after a frame
        // was drawn. Only the bar's frames change: nothing else depends on it.
        if (followsAnswer)
            [[[self view] superview] layoutSubtreeIfNeeded];
    }

    if (followsAnswer)
        [self scrollAnswerToBottom];
}

- (void)scrollAnswerToBottom {
    isScrollingAnswer = YES;
    [answerArea scrollToBottom];
    isScrollingAnswer = NO;
    lastClipSize = [[[answerArea scrollView] contentView] bounds].size;
}

- (void)setNeedsAnswerAreaUpdate {
    if (answerAreaUpdateScheduled)
        return;
    answerAreaUpdateScheduled = YES;
    // not from inside the layout pass that changed the frames
    [self performSelector:@selector(scheduledAnswerAreaUpdate) withObject:nil afterDelay:0.0 inModes:@[NSRunLoopCommonModes]];
}

- (void)scheduledAnswerAreaUpdate {
    answerAreaUpdateScheduled = NO;
    [self updateAnswerArea];
}

// The window (or the split view) changed the content view's height: the cap
// is a fraction of it.
- (void)contentViewFrameDidChange:(NSNotification *)notification {
    [self setNeedsAnswerAreaUpdate];
}

#pragma mark SKAskResizeHandleDelegate

// A drag only changes the fraction the cap is computed from; -updateAnswerArea
// stays the only writer of the height constraint. Mouse-up saves it.
- (void)resizeHandleDidBeginDragging:(SKAskResizeHandle *)handle {
    if ([[[self view] superview] bounds].size.height < 1.0)
        return;
    isDraggingHeight = YES;
    didDragHeight = NO;
    dragStartHeight = [answerHeightConstraint constant];
    dragStartCap = [self answerHeightCap];
    dragFraction = [SKAskSettings answerHeightFraction];
}

- (void)resizeHandle:(SKAskResizeHandle *)handle didDragByDistance:(CGFloat)distance {
    if (isDraggingHeight == NO || isRemovingBar)
        return;
    CGFloat contentHeight = NSHeight([[[self view] superview] bounds]);
    if (contentHeight < 1.0)
        return;
    CGFloat minHeight = [self minimumAnswerHeight];
    CGFloat maxHeight = [self maximumAnswerHeight];
    CGFloat cap = MAX(minHeight, MIN(dragStartHeight + distance, maxHeight));
    // Taller than the text there is nothing more to show: the panel stops at
    // the text, and the cap stays what it was (or the text's height, if the
    // cap was shorter), so a short answer does not shrink the saved height.
    if (cap >= lastTextHeight)
        cap = MAX(minHeight, MIN(MAX(dragStartCap, lastTextHeight), maxHeight));
    dragFraction = cap / contentHeight;
    didDragHeight = YES;
    [self updateAnswerArea];
}

- (void)resizeHandleDidEndDragging:(SKAskResizeHandle *)handle {
    if (isDraggingHeight == NO)
        return;
    isDraggingHeight = NO;
    if (didDragHeight)
        [SKAskSettings setAnswerHeightFraction:dragFraction];
    didDragHeight = NO;
    [self updateAnswerArea];
}

- (void)resizeHandleWasDoubleClicked:(SKAskResizeHandle *)handle {
    isDraggingHeight = NO;
    didDragHeight = NO;
    // 0 means the standard height
    [SKAskSettings setAnswerHeightFraction:0.0];
    [self updateAnswerArea];
}

// The panel got narrower or wider with the window, which changes how the
// text wraps: measure again. (Growth from new text is handled where the text
// is added, in -updateAnswerArea.)
- (void)answerTextViewFrameDidChange:(NSNotification *)notification {
    if (fabs(NSWidth([[answerArea textView] frame]) - lastMeasuredWidth) >= 0.5)
        [self setNeedsAnswerAreaUpdate];
}

// The visible part changed size: the panel grew or reached its maximum height.
- (void)answerClipViewFrameDidChange:(NSNotification *)notification {
    if (followsAnswer)
        [self setNeedsAnswerAreaUpdate];
}

// Scrolling by the user (the visible size stayed the same) decides whether
// the transcript keeps following the answer: scrolled up, it stays put;
// scrolled back to the end, it follows again.
- (void)answerClipViewBoundsDidChange:(NSNotification *)notification {
    NSSize clipSize = [[[answerArea scrollView] contentView] bounds].size;
    BOOL sizeChanged = NSEqualSizes(clipSize, lastClipSize) == NO;
    lastClipSize = clipSize;
    if (isScrollingAnswer || sizeChanged)
        return;
    followsAnswer = [answerArea isScrolledToBottom];
}

#pragma mark Question history

// Up and Down in the field step through the questions of this conversation;
// moving down past the newest brings back what was being typed.
- (BOOL)recallQuestionGoingBack:(BOOL)back {
    NSUInteger count = [questionHistory count];
    if (count == 0)
        return NO;
    if (back) {
        if (historyIndex == NSNotFound) {
            historyDraft = [field stringValue];
            historyIndex = count - 1;
        } else if (historyIndex > 0) {
            historyIndex--;
        } else {
            NSBeep();
            return YES;
        }
    } else {
        if (historyIndex == NSNotFound)
            return NO;
        if (historyIndex + 1 < count)
            historyIndex++;
        else
            historyIndex = NSNotFound;
    }
    NSString *string = historyIndex == NSNotFound ? (historyDraft ?: @"") : [questionHistory objectAtIndex:MIN(historyIndex, count - 1)];
    if (historyIndex == NSNotFound)
        historyDraft = nil;
    [field setStringValue:string];
    NSText *editor = [field currentEditor];
    [editor setSelectedRange:NSMakeRange([string length], 0)];
    [self updateControls];
    return YES;
}

#pragma mark NSSearchFieldDelegate

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)command {
    if (control != field)
        return NO;
    if (command == @selector(insertNewline:)) {
        [self askQuestion:[field stringValue]];
        return YES;
    } else if (command == @selector(cancelOperation:)) {
        [self cancelOrClose];
        return YES;
    } else if (command == @selector(scrollPageUp:) || command == @selector(pageUp:)) {
        [answerArea scrollAnswerPageUp:YES];
        return YES;
    } else if (command == @selector(scrollPageDown:) || command == @selector(pageDown:)) {
        [answerArea scrollAnswerPageUp:NO];
        return YES;
    } else if (command == @selector(moveUp:)) {
        return [self recallQuestionGoingBack:YES];
    } else if (command == @selector(moveDown:)) {
        return [self recallQuestionGoingBack:NO];
    }
    return NO;
}

- (void)controlTextDidChange:(NSNotification *)notification {
    id object = [notification object];
    if (object == field) {
        // typing makes the text a new draft
        historyIndex = NSNotFound;
        historyDraft = nil;
        [self updateControls];
    } else if (object == apiKeyField) {
        [apiKeySaveButton setEnabled:[self isPlausibleAPIKey:[apiKeyField stringValue]]];
    }
}

#pragma mark NSTextViewDelegate

- (BOOL)textView:(NSTextView *)textView clickedOnLink:(id)link atIndex:(NSUInteger)charIndex {
    if (textView != [answerArea textView])
        return NO;
    NSString *string = nil;
    if ([link isKindOfClass:[NSURL class]])
        string = [link absoluteString];
    else if ([link isKindOfClass:[NSString class]])
        string = link;
    if ([string hasPrefix:SKAskLinkPrefix] == NO)
        return NO;
    NSArray *targets = linkTargets;
    NSInteger i = [[string substringFromIndex:[SKAskLinkPrefix length]] integerValue];
    if (i < 0 || (NSUInteger)i >= [targets count])
        return YES;
    id target = [targets objectAtIndex:(NSUInteger)i];
    // never a version that was replaced
    if ([target isKindOfClass:[SKAskWorkPage class]])
        target = [session currentVersionOfWorkPage:target] ?: target;
    if ([target isKindOfClass:[NSString class]]) {
        [self askQuestion:target];
    } else if ([target isKindOfClass:[SKAskWorkPage class]]) {
        // a Failed page opens too: the overlay shows its text
        if ([(SKAskWorkPage *)target state] != SKAskWorkPageStatePending && [delegate respondsToSelector:@selector(findAskController:showWorkPage:)])
            [delegate findAskController:self showWorkPage:target];
    } else if ([target isKindOfClass:[SKAskCitation class]]) {
        [delegate findAskController:self revealCitation:target];
    }
    return YES;
}

// The exchange the character at charIndex belongs to.
- (SKAskBarExchange *)exchangeAtIndex:(NSUInteger)charIndex {
    // in Pages Only the panel shows nothing
    if ([answerArea displayedTextStorage] != [answerArea textStorage])
        return nil;
    if (currentExchange && charIndex >= frozenLength)
        return currentExchange;
    for (SKAskBarExchange *exchange in frozenExchanges) {
        NSRange range = [exchange transcriptRange];
        if (charIndex >= range.location && charIndex <= NSMaxRange(range))
            return exchange;
    }
    return nil;
}

- (NSMenu *)textView:(NSTextView *)view menu:(NSMenu *)menu forEvent:(NSEvent *)event atIndex:(NSUInteger)charIndex {
    if (view != [answerArea textView] || menu == nil)
        return menu;
    SKAskBarExchange *exchange = [self exchangeAtIndex:charIndex];
    if (exchange == nil)
        return menu;
    NSInteger index = 0;
    if ([[[exchange answer] text] length] > 0) {
        NSMenuItem *item = [menu insertItemWithTitle:NSLocalizedString(@"Copy Answer", @"Menu item title") action:@selector(copyAnswer:) keyEquivalent:@"" atIndex:index++];
        [item setTarget:self];
        [item setRepresentedObject:exchange];
    }
    if ([[exchange question] length] > 0 && (exchange != currentExchange || awaitingAnswer == NO)) {
        NSMenuItem *item = [menu insertItemWithTitle:NSLocalizedString(@"Ask Again", @"Menu item title") action:@selector(askAgain:) keyEquivalent:@"" atIndex:index++];
        [item setTarget:self];
        [item setRepresentedObject:exchange];
    }
    if (index > 0)
        [menu insertItem:[NSMenuItem separatorItem] atIndex:index];
    return menu;
}

#pragma mark SKAskSessionDelegate

- (void)askSessionDidChangeState:(SKAskSession *)aSession {
    if (aSession != session)
        return;
    if ([session state] != SKAskSessionStateWaiting)
        retryStatus = nil;
    [self updateControls];
    if (awaitingAnswer && currentExchange)
        [self setNeedsRender];
}

- (void)askSession:(SKAskSession *)aSession didUpdateIndexingProgress:(double)fraction {
    if (aSession != session)
        return;
    indexingProgress = fraction;
    [self updateControls];
    if (awaitingAnswer && currentExchange)
        [self setNeedsRender];
}

- (void)askSession:(SKAskSession *)aSession didFinishIndexingWithError:(NSError *)error {
    if (aSession != session)
        return;
    [self updateControls];
    // a quiet note before any question: this document cannot be answered from
    // (a question waiting for the index gets its own error)
    if (error && awaitingAnswer == NO && (currentExchange == nil || [currentExchange replaceable]))
        [self showNotice:[error localizedDescription] suggestion:[error localizedRecoverySuggestion]];
}

- (void)askSession:(SKAskSession *)aSession willRetryAfterError:(NSError *)error delay:(NSTimeInterval)delay {
    if (aSession != session || awaitingAnswer == NO)
        return;
    retryStatus = NSLocalizedString(@"Claude is busy. Trying again…", @"Status message");
    [self updateControls];
    [self setNeedsRender];
}

- (void)askSession:(SKAskSession *)aSession didUpdateAnswer:(SKAskAnswer *)answer {
    if (aSession != session || awaitingAnswer == NO || currentExchange == nil)
        return;
    if ([[answer text] length] > 0)
        retryStatus = nil;
    [currentExchange setAnswer:answer];
    [self setNeedsRender];
}

- (void)askSession:(SKAskSession *)aSession didFinishAnswer:(SKAskAnswer *)answer {
    if (aSession != session || awaitingAnswer == NO || currentExchange == nil)
        return;
    NSString *question = [currentExchange question];
    awaitingAnswer = NO;
    retryStatus = nil;
    [currentExchange setAnswer:answer];
    [self renderNow];
    [self freezeCurrentExchange];

    // ready for a follow-up question
    NSString *fieldQuestion = [[field stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([fieldQuestion isEqualToString:question])
        [field setStringValue:@""];
    [self updateControls];
    [self focusQuestionFieldIfAppropriate];

    NSAccessibilityPostNotificationWithUserInfo([answerArea textView], NSAccessibilityAnnouncementRequestedNotification, @{NSAccessibilityAnnouncementKey: NSLocalizedString(@"Answer ready", @"Accessibility announcement"), NSAccessibilityPriorityKey: @(NSAccessibilityPriorityMedium)});
}

// Writes a page failure under the finished exchange whose answer made the
// page (the latest one with a Failed page, else the latest question). Returns
// NO when there is none, and the error is handled like any other.
- (BOOL)attachPageFailure:(NSError *)error {
    SKAskBarExchange *target = nil;
    for (SKAskBarExchange *exchange in [frozenExchanges reverseObjectEnumerator]) {
        for (SKAskWorkPage *page in [[exchange answer] workPages]) {
            if ([page state] == SKAskWorkPageStateFailed) {
                target = exchange;
                break;
            }
        }
        if (target)
            break;
    }
    if (target == nil) {
        for (SKAskBarExchange *exchange in [frozenExchanges reverseObjectEnumerator]) {
            if ([[exchange question] length] > 0 && [exchange errorMessage] == nil) {
                target = exchange;
                break;
            }
        }
    }
    if (target == nil)
        return NO;
    [target setErrorMessage:[[error localizedDescription] length] > 0 ? [error localizedDescription] : NSLocalizedString(@"The question could not be answered.", @"Error message")];
    NSString *suggestion = [error localizedRecoverySuggestion];
    [target setErrorSuggestion:[suggestion length] > 0 && [[target errorMessage] rangeOfString:suggestion].location == NSNotFound ? suggestion : nil];
    // No Ask Again link: a finished exchange keeps its number of links when it
    // is rendered again; the suggestion says to ask again.
    [target setRetryable:NO];
    [self renderFrozenExchangeAgain:target];
    [self updateControls];
    return YES;
}

// Whether asking the same question again may work (network trouble, a busy
// or failing server), as opposed to a problem with the key, the document,
// the question or the account.
- (BOOL)isRetryableError:(NSError *)error {
    if ([[error domain] isEqualToString:SKAskErrorDomain] == NO)
        return YES;
    NSNumber *shouldRetry = [[error userInfo] objectForKey:SKAskShouldRetryErrorKey];
    if (shouldRetry && [shouldRetry boolValue] == NO)
        return NO;
    switch ((SKAskErrorCode)[error code]) {
        case SKAskErrorNetwork:
        case SKAskErrorRateLimited:
        case SKAskErrorOverloaded:
            return YES;
        case SKAskErrorAPI: {
            if ([[[error userInfo] objectForKey:SKAskAPIErrorTypeErrorKey] isEqual:@"refusal"])
                return NO;
            NSInteger status = [[[error userInfo] objectForKey:SKAskHTTPStatusErrorKey] integerValue];
            // no status: the stream broke off or came back empty
            return status == 0 || status == 408 || status == 429 || status >= 500;
        }
        default:
            return NO;
    }
}

- (void)askSession:(SKAskSession *)aSession didFailWithError:(NSError *)error {
    if (aSession != session)
        return;
    // A page that could not be made is reported after its answer finished,
    // maybe while a later question streams: it belongs to the answer that
    // made the page, so it is written under that question, never as an entry
    // of its own, and nothing about the question in flight changes.
    if ([[error domain] isEqualToString:SKAskErrorDomain] && [error code] == SKAskErrorPageFailed && [self attachPageFailure:error])
        return;
    BOOL wasAwaiting = awaitingAnswer;
    awaitingAnswer = NO;
    retryStatus = nil;

    if (currentExchange == nil || wasAwaiting == NO) {
        // not about a question shown here
        if (currentExchange && [currentExchange replaceable] == NO)
            [self freezeCurrentExchange];
        SKAskBarExchange *exchange = [[SKAskBarExchange alloc] init];
        [exchange setQuestion:@""];
        currentExchange = exchange;
        renderedExchange = nil;
    }

    NSString *message = [error localizedDescription];
    if ([message length] == 0)
        message = NSLocalizedString(@"The question could not be answered.", @"Error message");
    NSString *suggestion = [error localizedRecoverySuggestion];
    if ([suggestion length] > 0 && [message rangeOfString:suggestion].location != NSNotFound)
        suggestion = nil;
    [currentExchange setErrorMessage:message];
    [currentExchange setErrorSuggestion:suggestion];
    [currentExchange setRetryable:[self isRetryableError:error]];

    // a refused answer must not leave its partial text on screen
    if ([[error domain] isEqualToString:SKAskErrorDomain] &&
        [[[error userInfo] objectForKey:SKAskAPIErrorTypeErrorKey] isEqual:@"refusal"])
        [currentExchange setAnswer:nil];

    BOOL keyError = [[error domain] isEqualToString:SKAskErrorDomain] &&
                    ([error code] == SKAskErrorMissingAPIKey || [error code] == SKAskErrorInvalidAPIKey);
    followsAnswer = YES;
    if (keyError) {
        // keep it as the current exchange, so asking again replaces it
        [currentExchange setReplaceable:YES];
        if ([[currentExchange question] length] > 0)
            pendingQuestion = [currentExchange question];
        [self updateControls];
        if ([self beginAPIKeySheetForError:error] == NO)
            pendingQuestion = nil;
        [self renderNow];
    } else {
        [self renderNow];
        [self freezeCurrentExchange];
        [self updateControls];
    }
}

@end
