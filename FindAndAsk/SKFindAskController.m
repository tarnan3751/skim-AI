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
#import "SKTopBarView.h"
#import "SKSearchFieldCell.h"
#import "NSMenu_SKExtensions.h"
#import "NSView_SKExtensions.h"
#import "NSWindow_SKExtensions.h"

// Same metrics as FindBar.xib
#define STRIP_HEIGHT        36.0
#define BAR_MARGIN          8.0
#define MIN_FIELD_WIDTH     32.0
#define BUTTON_FONT_SIZE    12.0
#define MIN_BUTTON_WIDTH    44.0

#define SHADOW_HEIGHT       4.0
#define MAX_ANSWER_FRACTION 0.45
#define ANSWER_INSET_WIDTH  4.0
#define ANSWER_INSET_HEIGHT 6.0
#define HEIGHT_ANIMATION_DURATION 0.15
#define HEIGHT_ANIMATION_THRESHOLD 40.0
#define MAX_TOOLTIP_LENGTH  300

static NSString * const SKAskCitationLinkPrefix = @"skim-find-and-ask-citation:";

#pragma mark Private classes

// The controller's view. Clicks on its own empty area (the shadow band below
// the bar) go through to the PDF.
@interface SKAskContainerView : NSView
@end

@implementation SKAskContainerView

- (NSView *)hitTest:(NSPoint)point {
    NSView *view = [super hitTest:point];
    return view == self ? nil : view;
}

@end

// A soft shadow along the bottom edge of the answer area.
@interface SKAskShadowView : NSView
@end

@implementation SKAskShadowView

- (NSView *)hitTest:(NSPoint)point {
    return nil;
}

- (void)drawRect:(NSRect)dirtyRect {
    NSColor *shadowColor = [NSColor shadowColor];
    NSGradient *gradient = [[NSGradient alloc] initWithStartingColor:[shadowColor colorWithAlphaComponent:0.12] endingColor:[shadowColor colorWithAlphaComponent:0.0]];
    // 270 degrees: from the top (next to the bar) down
    [gradient drawInRect:[self bounds] angle:270.0];
}

@end

// The answer text. Like SKFieldEditor, it does not take the Find menu actions
// away from the window controller.
@interface SKAskAnswerTextView : NSTextView
@end

@implementation SKAskAnswerTextView

- (BOOL)respondsToSelector:(SEL)aSelector {
    if (aSelector == @selector(performFindPanelAction:) ||
        aSelector == @selector(centerSelectionInVisibleArea:))
        return NO;
    return [super respondsToSelector:aSelector];
}

// NSTextView turns Esc into completion; pass it up to the controller instead
- (void)cancelOperation:(id)sender {
    [[self nextResponder] tryToPerform:@selector(cancelOperation:) with:sender];
}

@end

// A search field drawn like the find bar's (SKSearchFieldCell).
@interface SKAskSearchField : NSSearchField
@end

@implementation SKAskSearchField

+ (Class)cellClass {
    return [SKSearchFieldCell class];
}

@end

// One question and what came of it.
@interface SKAskBarExchange : NSObject
@property (nonatomic, copy) NSString *question;
@property (nonatomic, strong, nullable) SKAskAnswer *answer;
@property (nonatomic, copy, nullable) NSString *errorMessage;
@property (nonatomic) BOOL stopped;
// a failed attempt (API key problem) that the retry replaces
@property (nonatomic) BOOL replaceable;
@end

@implementation SKAskBarExchange
@synthesize question, answer, errorMessage, stopped, replaceable;
@end

#pragma mark -

@interface SKFindAskController () <SKAskSessionDelegate, NSSearchFieldDelegate, NSTextViewDelegate>
- (IBAction)askOrStop:(id)sender;
- (IBAction)selectModel:(id)sender;
- (IBAction)showAPIKeySheet:(id)sender;
- (IBAction)newConversation:(id)sender;
- (void)scheduledHeightUpdate;
- (void)answerTextViewFrameDidChange:(NSNotification *)notification;
@end

@implementation SKFindAskController {
    SKAskSession *session;

    SKTopBarView *barView;
    NSView *strip;
    NSSearchField *field;
    NSButton *askButton;
    NSButton *doneButton;
    NSScrollView *answerScrollView;
    SKAskAnswerTextView *answerTextView;
    NSTextStorage *answerTextStorage;
    SKAskShadowView *shadowView;
    NSLayoutConstraint *barTopConstraint;
    NSLayoutConstraint *answerHeightConstraint;
    NSArray<NSLayoutConstraint *> *superviewConstraints;

    // The transcript: text before frozenLength belongs to finished exchanges
    // and is never touched again; the current exchange is re-rendered after it.
    SKAskBarExchange *currentExchange;
    NSUInteger frozenLength;
    NSMutableArray<SKAskCitation *> *linkedCitations;
    NSUInteger frozenLinkCount;

    NSString *pendingQuestion;
    double indexingProgress;
    BOOL awaitingAnswer;
    BOOL heightUpdateScheduled;
    BOOL isRemovingBar;
}

@synthesize delegate;
@dynamic PDFDocument, topConstraint, height, stripView, questionField;

- (instancetype)initWithPDFDocument:(PDFDocument *)document {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        session = [[SKAskSession alloc] initWithPDFDocument:document];
        [session setDelegate:self];
        linkedCitations = [[NSMutableArray alloc] init];
        frozenLength = 0;
        frozenLinkCount = 0;
        indexingProgress = 0.0;
        awaitingAnswer = NO;
        heightUpdateScheduled = NO;
        isRemovingBar = NO;
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    [session setDelegate:nil];
    [session cancel];
    [answerTextView setDelegate:nil];
    [field setDelegate:nil];
}

- (void)invalidate {
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
    heightUpdateScheduled = NO;
    awaitingAnswer = NO;
    pendingQuestion = nil;
    // also stops indexing, which would otherwise keep reading the closed document
    [session setDelegate:nil];
    [session setPDFDocument:nil];
}

#pragma mark View

- (NSButton *)barButtonWithTitle:(NSString *)title action:(SEL)action {
    NSButton *button = [[NSButton alloc] initWithFrame:NSMakeRect(0.0, 0.0, MIN_BUTTON_WIDTH, 19.0)];
    [button setButtonType:NSButtonTypeMomentaryPushIn];
    [button setBezelStyle:NSBezelStyleRoundRect];
    [button setFont:[NSFont systemFontOfSize:BUTTON_FONT_SIZE]];
    [button setTitle:title];
    [button setTarget:self];
    [button setAction:action];
    [button setTranslatesAutoresizingMaskIntoConstraints:NO];
    [button setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [button setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationVertical];
    [button setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    return button;
}

- (NSMenu *)searchMenu {
    NSMenu *menu = [NSMenu menu];
    // no action, so it is a disabled section title
    [menu addItemWithTitle:NSLocalizedString(@"Model", @"Menu item title") action:NULL target:nil];
    NSArray<NSString *> *models = [SKAskSettings availableModels];
    NSUInteger i, iMax = [models count];
    for (i = 0; i < iMax; i++) {
        NSString *model = [models objectAtIndex:i];
        NSMenuItem *item = [menu addItemWithTitle:[SKAskSettings displayNameForModel:model] action:@selector(selectModel:) target:self tag:(NSInteger)i];
        [item setRepresentedObject:model];
        [item setIndentationLevel:1];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:NSLocalizedString(@"Set API Key\u2026", @"Menu item title") action:@selector(showAPIKeySheet:) target:self];
    [menu addItemWithTitle:NSLocalizedString(@"New Conversation", @"Menu item title") action:@selector(newConversation:) target:self];
    return menu;
}

- (void)loadView {
    NSRect frame = NSMakeRect(0.0, 0.0, 400.0, STRIP_HEIGHT + SHADOW_HEIGHT);
    SKAskContainerView *view = [[SKAskContainerView alloc] initWithFrame:frame];
    [view setTranslatesAutoresizingMaskIntoConstraints:NO];

    // the bar: one surface (material and bottom separator of SKTopBarView) for the strip and the answer area
    barView = [[SKTopBarView alloc] initWithFrame:NSMakeRect(0.0, SHADOW_HEIGHT, NSWidth(frame), STRIP_HEIGHT)];
    [barView setTranslatesAutoresizingMaskIntoConstraints:NO];
    [barView setAccessibilityLabel:NSLocalizedString(@"Find and Ask bar", @"Accessibility description")];
    [view addSubview:barView];

    shadowView = [[SKAskShadowView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frame), SHADOW_HEIGHT)];
    [shadowView setTranslatesAutoresizingMaskIntoConstraints:NO];
    [shadowView setHidden:YES];
    [view addSubview:shadowView];

    // the strip, laid out like FindBar.xib
    strip = [[NSView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frame), STRIP_HEIGHT)];
    [strip setTranslatesAutoresizingMaskIntoConstraints:NO];
    [barView addSubview:strip];

    field = [[SKAskSearchField alloc] initWithFrame:NSMakeRect(BAR_MARGIN, 7.0, 200.0, 22.0)];
    [field setTranslatesAutoresizingMaskIntoConstraints:NO];
    NSSearchFieldCell *cell = (NSSearchFieldCell *)[field cell];
    [cell setScrollable:YES];
    [cell setWraps:NO];
    [cell setLineBreakMode:NSLineBreakByClipping];
    [cell setSendsWholeSearchString:YES];
    [cell setSendsSearchStringImmediately:NO];
    [cell setSendsActionOnEndEditing:NO];
    [field setFont:[NSFont messageFontOfSize:0.0]];
    [field setPlaceholderString:NSLocalizedString(@"Ask about this document", @"placeholder")];
    [field setSearchMenuTemplate:[self searchMenu]];
    [field setDelegate:self];
    [field setAccessibilityLabel:NSLocalizedString(@"Question", @"Accessibility description")];
    [field setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [field setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [field setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationVertical];
    [strip addSubview:field];

    askButton = [self barButtonWithTitle:NSLocalizedString(@"Ask", @"Button title") action:@selector(askOrStop:)];
    [askButton setToolTip:NSLocalizedString(@"Ask about this document", @"Tool tip message")];
    [strip addSubview:askButton];

    doneButton = [self barButtonWithTitle:NSLocalizedString(@"Done", @"Button title") action:@selector(remove:)];
    [doneButton setKeyEquivalent:@"\033"];
    [strip addSubview:doneButton];

    // the answer area
    answerScrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0.0, 0.0, NSWidth(frame), 0.0)];
    [answerScrollView setTranslatesAutoresizingMaskIntoConstraints:NO];
    [answerScrollView setBorderType:NSNoBorder];
    [answerScrollView setDrawsBackground:NO];
    [answerScrollView setHasVerticalScroller:YES];
    [answerScrollView setHasHorizontalScroller:NO];
    [answerScrollView setAutohidesScrollers:YES];

    NSSize contentSize = [answerScrollView contentSize];
    answerTextStorage = [[NSTextStorage alloc] init];
    NSLayoutManager *layoutManager = [[NSLayoutManager alloc] init];
    [answerTextStorage addLayoutManager:layoutManager];
    NSTextContainer *textContainer = [[NSTextContainer alloc] initWithSize:NSMakeSize(contentSize.width, FLT_MAX)];
    [textContainer setWidthTracksTextView:YES];
    [layoutManager addTextContainer:textContainer];
    answerTextView = [[SKAskAnswerTextView alloc] initWithFrame:NSMakeRect(0.0, 0.0, contentSize.width, 0.0) textContainer:textContainer];
    [answerTextView setMinSize:NSMakeSize(0.0, 0.0)];
    [answerTextView setMaxSize:NSMakeSize(FLT_MAX, FLT_MAX)];
    [answerTextView setVerticallyResizable:YES];
    [answerTextView setHorizontallyResizable:NO];
    [answerTextView setAutoresizingMask:NSViewWidthSizable];
    [answerTextView setTextContainerInset:NSMakeSize(ANSWER_INSET_WIDTH, ANSWER_INSET_HEIGHT)];
    [answerTextView setEditable:NO];
    [answerTextView setSelectable:YES];
    [answerTextView setRichText:YES];
    [answerTextView setDrawsBackground:NO];
    [answerTextView setAllowsUndo:NO];
    [answerTextView setLinkTextAttributes:@{NSForegroundColorAttributeName: [NSColor linkColor], NSCursorAttributeName: [NSCursor pointingHandCursor]}];
    [answerTextView setDelegate:self];
    [answerTextView setAccessibilityLabel:NSLocalizedString(@"Answer", @"Accessibility description")];
    [answerTextView setPostsFrameChangedNotifications:YES];
    [answerScrollView setDocumentView:answerTextView];
    [barView addSubview:answerScrollView];

    barTopConstraint = [[barView topAnchor] constraintEqualToAnchor:[view topAnchor]];
    answerHeightConstraint = [[answerScrollView heightAnchor] constraintEqualToConstant:0.0];
    [answerHeightConstraint setPriority:NSLayoutPriorityDefaultHigh];
    // like the find field's leading constraint: gives way before the buttons are pushed out
    NSLayoutConstraint *fieldLeadingConstraint = [[field leadingAnchor] constraintEqualToAnchor:[strip leadingAnchor] constant:BAR_MARGIN];
    [fieldLeadingConstraint setPriority:251.0];

    [NSLayoutConstraint activateConstraints:@[
        barTopConstraint,
        [[barView leadingAnchor] constraintEqualToAnchor:[view leadingAnchor]],
        [[view trailingAnchor] constraintEqualToAnchor:[barView trailingAnchor]],
        [[shadowView topAnchor] constraintEqualToAnchor:[barView bottomAnchor]],
        [[shadowView leadingAnchor] constraintEqualToAnchor:[view leadingAnchor]],
        [[view trailingAnchor] constraintEqualToAnchor:[shadowView trailingAnchor]],
        [[shadowView heightAnchor] constraintEqualToConstant:SHADOW_HEIGHT],
        [[view bottomAnchor] constraintEqualToAnchor:[shadowView bottomAnchor]],
        [[strip topAnchor] constraintEqualToAnchor:[barView topAnchor]],
        [[strip leadingAnchor] constraintEqualToAnchor:[barView leadingAnchor]],
        [[barView trailingAnchor] constraintEqualToAnchor:[strip trailingAnchor]],
        [[strip heightAnchor] constraintEqualToConstant:STRIP_HEIGHT],
        [[answerScrollView topAnchor] constraintEqualToAnchor:[strip bottomAnchor]],
        [[answerScrollView leadingAnchor] constraintEqualToAnchor:[barView leadingAnchor]],
        [[barView trailingAnchor] constraintEqualToAnchor:[answerScrollView trailingAnchor]],
        [[barView bottomAnchor] constraintEqualToAnchor:[answerScrollView bottomAnchor]],
        answerHeightConstraint,
        fieldLeadingConstraint,
        [[field centerYAnchor] constraintEqualToAnchor:[strip centerYAnchor]],
        [[field widthAnchor] constraintGreaterThanOrEqualToConstant:MIN_FIELD_WIDTH],
        [[askButton leadingAnchor] constraintEqualToAnchor:[field trailingAnchor] constant:BAR_MARGIN],
        [[askButton centerYAnchor] constraintEqualToAnchor:[strip centerYAnchor]],
        [[askButton widthAnchor] constraintGreaterThanOrEqualToConstant:MIN_BUTTON_WIDTH],
        [[doneButton leadingAnchor] constraintEqualToAnchor:[askButton trailingAnchor] constant:BAR_MARGIN],
        [[doneButton centerYAnchor] constraintEqualToAnchor:[strip centerYAnchor]],
        [[strip trailingAnchor] constraintEqualToAnchor:[doneButton trailingAnchor] constant:BAR_MARGIN]]];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(answerTextViewFrameDidChange:) name:NSViewFrameDidChangeNotification object:answerTextView];

    [self setView:view];

    [self updateControls];
}

#pragma mark Accessors

- (NSLayoutConstraint *)topConstraint {
    (void)[self view];
    return barTopConstraint;
}

- (CGFloat)height {
    return STRIP_HEIGHT;
}

- (NSView *)stripView {
    (void)[self view];
    return strip;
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
    [session setPDFDocument:document];
    [self clearTranscript];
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
        // the answer area grows up to a fraction of the content area, and never past its bottom
        NSLayoutConstraint *bottomConstraint = [[superview bottomAnchor] constraintGreaterThanOrEqualToAnchor:[barView bottomAnchor]];
        [bottomConstraint setPriority:NSLayoutPriorityDefaultHigh + 1.0];
        superviewConstraints = @[
            [[answerScrollView heightAnchor] constraintLessThanOrEqualToAnchor:[superview heightAnchor] multiplier:MAX_ANSWER_FRACTION],
            bottomConstraint];
        [NSLayoutConstraint activateConstraints:superviewConstraints];
    }

    isRemovingBar = NO;
    [self prepareSession];
    [self updateControls];
    [self updateAnswerAreaHeightAnimating:YES];
}

- (void)willRemoveFindAskBarAnimating:(BOOL)animate {
    // from here on only the collapse below changes the answer area's height
    isRemovingBar = YES;
    [self stopAnswer];
    pendingQuestion = nil;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(scheduledHeightUpdate) object:nil];
    heightUpdateScheduled = NO;
    [shadowView setHidden:YES];
    if (animate)
        [[answerHeightConstraint animator] setConstant:0.0];
    else
        [answerHeightConstraint setConstant:0.0];
}

- (IBAction)remove:(id)sender {
    // Esc (Done's key equivalent) stops an answer in flight; a click closes the bar
    if (sender == doneButton && awaitingAnswer && [[NSApp currentEvent] type] == NSEventTypeKeyDown) {
        [self stopAnswer];
        return;
    }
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

- (NSString *)modelForMenuItem:(NSMenuItem *)menuItem {
    NSArray<NSString *> *models = [SKAskSettings availableModels];
    NSInteger tag = [menuItem tag];
    if (tag >= 0 && (NSUInteger)tag < [models count])
        return [models objectAtIndex:(NSUInteger)tag];
    id model = [menuItem representedObject];
    return [model isKindOfClass:[NSString class]] ? model : nil;
}

- (IBAction)selectModel:(id)sender {
    NSString *model = [self modelForMenuItem:sender];
    if (model)
        [SKAskSettings setModel:model];
}

- (IBAction)showAPIKeySheet:(id)sender {
    pendingQuestion = nil;
    [self beginAPIKeySheetForError:nil];
}

- (IBAction)newConversation:(id)sender {
    awaitingAnswer = NO;
    [session resetConversation];
    [self clearTranscript];
    [self updateControls];
    NSWindow *window = [[self view] window];
    if (window && [window attachedSheet] == nil)
        [window makeFirstResponder:field];
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    SEL action = [menuItem action];
    if (action == @selector(selectModel:)) {
        NSString *model = [self modelForMenuItem:menuItem];
        [menuItem setState:[model isEqualToString:[SKAskSettings model]] ? NSControlStateValueOn : NSControlStateValueOff];
        return YES;
    } else if (action == @selector(newConversation:)) {
        return awaitingAnswer || [answerTextStorage length] > 0 || [[session answers] count] > 0;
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
        [self showMessage:NSLocalizedString(@"Unlock the document to ask about it.", @"Error message")];
        return;
    }

    if ([SKAskSettings hasAPIKey] == NO) {
        pendingQuestion = question;
        [self beginAPIKeySheetForError:nil];
        return;
    }

    if (currentExchange) {
        if ([currentExchange replaceable]) {
            // drop the failed attempt
            currentExchange = nil;
            [self renderCurrentExchangeScrollingToBottom:NO];
        } else {
            // the session cancels the question in flight when asked a new one
            if (awaitingAnswer)
                [currentExchange setStopped:YES];
            awaitingAnswer = NO;
            [self renderCurrentExchangeScrollingToBottom:NO];
            [self freezeCurrentExchange];
        }
    }

    SKAskBarExchange *exchange = [[SKAskBarExchange alloc] init];
    [exchange setQuestion:question];
    currentExchange = exchange;
    awaitingAnswer = YES;
    indexingProgress = 0.0;
    [self updateControls];
    [self renderCurrentExchangeScrollingToBottom:YES];

    [session ask:question];
}

- (void)stopAnswer {
    if (awaitingAnswer == NO)
        return;
    awaitingAnswer = NO;
    [session cancel];
    if (currentExchange) {
        [currentExchange setStopped:YES];
        [self renderCurrentExchangeScrollingToBottom:NO];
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

// Esc from a view of the bar other than the field (the answer text, a focused button)
- (void)cancelOperation:(id)sender {
    [self cancelOrClose];
}

// A locked document has no text yet; indexing it would leave an empty index after unlocking.
- (void)prepareSession {
    if ([[session PDFDocument] isLocked] == NO)
        [session prepare];
}

- (void)freezeCurrentExchange {
    frozenLength = [answerTextStorage length];
    frozenLinkCount = [linkedCitations count];
    currentExchange = nil;
}

- (void)clearTranscript {
    currentExchange = nil;
    pendingQuestion = nil;
    frozenLength = 0;
    frozenLinkCount = 0;
    [linkedCitations removeAllObjects];
    if ([answerTextStorage length] > 0)
        [answerTextStorage setAttributedString:[[NSAttributedString alloc] init]];
    if ([self isViewLoaded])
        [self updateAnswerAreaHeightAnimating:YES];
}

// Shows a message (like a Keychain failure) where answers go.
- (void)showMessage:(NSString *)message {
    if (awaitingAnswer) {
        NSBeep();
        return;
    }
    if (currentExchange && [currentExchange replaceable] == NO)
        [self freezeCurrentExchange];
    SKAskBarExchange *exchange = [[SKAskBarExchange alloc] init];
    [exchange setQuestion:@""];
    [exchange setErrorMessage:message];
    [exchange setReplaceable:YES];
    currentExchange = exchange;
    [self renderCurrentExchangeScrollingToBottom:YES];
}

- (void)updateControls {
    if (askButton == nil)
        return;
    if (awaitingAnswer) {
        [askButton setTitle:NSLocalizedString(@"Stop", @"Button title")];
        [askButton setToolTip:NSLocalizedString(@"Stop answering", @"Tool tip message")];
        [askButton setEnabled:YES];
    } else {
        NSString *question = [[field stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        [askButton setTitle:NSLocalizedString(@"Ask", @"Button title")];
        [askButton setToolTip:NSLocalizedString(@"Ask about this document", @"Tool tip message")];
        [askButton setEnabled:[question length] > 0];
    }
}

- (void)focusQuestionFieldIfAppropriate {
    NSWindow *window = [[self view] window];
    if (window == nil || [window attachedSheet] || [field currentEditor])
        return;
    // don't take the focus away from the PDF or another view the user went to
    id responder = [window firstResponder];
    if (responder == nil || responder == window || [window firstResponderIsDescendantOf:[self view]])
        [window makeFirstResponder:field];
}

#pragma mark API key

- (void)beginAPIKeySheetForError:(NSError *)error {
    NSWindow *window = [[self view] window];
    if (window == nil || [window attachedSheet]) {
        NSBeep();
        return;
    }

    BOOL invalidKey = [[error domain] isEqualToString:SKAskErrorDomain] && [error code] == SKAskErrorInvalidAPIKey;
    NSAlert *alert = [[NSAlert alloc] init];
    [alert setMessageText:invalidKey ? NSLocalizedString(@"Your Anthropic API key was not accepted", @"Message in alert dialog") : NSLocalizedString(@"Anthropic API Key", @"Message in alert dialog")];
    [alert setInformativeText:NSLocalizedString(@"Find and Ask sends your question and the most relevant passages of this document to Anthropic to answer it. Your API key is stored in your macOS Keychain and is sent only to Anthropic. You can create a key at console.anthropic.com.", @"Informative text in alert dialog")];
    [alert addButtonWithTitle:NSLocalizedString(@"Save", @"Button title")];
    [alert addButtonWithTitle:NSLocalizedString(@"Cancel", @"Button title")];
    if ([SKAskSettings hasAPIKey])
        [alert addButtonWithTitle:NSLocalizedString(@"Remove Key", @"Button title")];

    NSSecureTextField *keyField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0.0, 0.0, 300.0, 22.0)];
    [keyField setPlaceholderString:NSLocalizedString(@"API key", @"placeholder")];
    [keyField setAccessibilityLabel:NSLocalizedString(@"API key", @"Accessibility description")];
    [alert setAccessoryView:keyField];
    [alert layout];
    [[alert window] setInitialFirstResponder:keyField];

    __weak SKFindAskController *weakSelf = self;
    [alert beginSheetModalForWindow:window completionHandler:^(NSModalResponse returnCode){
        [weakSelf apiKeySheetDidEndWithReturnCode:returnCode key:[keyField stringValue]];
    }];
}

- (void)apiKeySheetDidEndWithReturnCode:(NSModalResponse)returnCode key:(NSString *)key {
    NSString *question = pendingQuestion;
    pendingQuestion = nil;
    if (returnCode == NSAlertFirstButtonReturn) {
        key = [key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([key length] == 0)
            return;
        if ([SKAskSettings setAPIKey:key] == NO) {
            [self showMessage:NSLocalizedString(@"The API key could not be saved in the Keychain.", @"Error message")];
            return;
        }
        if ([question length] > 0)
            [self askQuestion:question];
    } else if (returnCode == NSAlertThirdButtonReturn) {
        [SKAskSettings setAPIKey:nil];
    }
}

#pragma mark Rendering

- (NSString *)pageReferenceForCitation:(SKAskCitation *)citation {
    NSString *label = [citation pageLabel];
    if ([label length] == 0)
        label = [NSString stringWithFormat:@"%lu", (unsigned long)([citation pageIndex] + 1)];
    NSString *reference = [NSString stringWithFormat:NSLocalizedString(@"p. %@", @"Citation page reference, e.g. p. 12"), label];
    return [reference stringByReplacingOccurrencesOfString:@" " withString:@"\u00A0"];
}

- (NSString *)linkForCitation:(SKAskCitation *)citation {
    [linkedCitations addObject:citation];
    return [NSString stringWithFormat:@"%@%lu", SKAskCitationLinkPrefix, (unsigned long)([linkedCitations count] - 1)];
}

- (NSString *)toolTipForCitation:(SKAskCitation *)citation {
    NSString *text = [[citation citedText] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([text length] > MAX_TOOLTIP_LENGTH)
        text = [[text substringToIndex:[text rangeOfComposedCharacterSequenceAtIndex:MAX_TOOLTIP_LENGTH].location] stringByAppendingString:@"\u2026"];
    return text;
}

- (NSAttributedString *)citationMarkForCitation:(SKAskCitation *)citation {
    NSFont *font = [NSFont systemFontOfSize:[NSFont systemFontSizeForControlSize:NSControlSizeMini]];
    NSMutableAttributedString *mark = [[NSMutableAttributedString alloc] initWithString:@"\u202F" attributes:@{NSFontAttributeName: font}];
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    [attributes setObject:font forKey:NSFontAttributeName];
    [attributes setObject:@4.0 forKey:NSBaselineOffsetAttributeName];
    [attributes setObject:[self linkForCitation:citation] forKey:NSLinkAttributeName];
    NSString *toolTip = [self toolTipForCitation:citation];
    if ([toolTip length] > 0)
        [attributes setObject:toolTip forKey:NSToolTipAttributeName];
    [mark appendAttributedString:[[NSAttributedString alloc] initWithString:[self pageReferenceForCitation:citation] attributes:attributes]];
    return mark;
}

- (NSParagraphStyle *)paragraphStyleWithSpacingBefore:(CGFloat)spacingBefore {
    NSMutableParagraphStyle *style = [[NSParagraphStyle defaultParagraphStyle] mutableCopy];
    [style setParagraphSpacing:3.0];
    [style setParagraphSpacingBefore:spacingBefore];
    [style setLineBreakMode:NSLineBreakByWordWrapping];
    return style;
}

- (NSParagraphStyle *)listParagraphStyleForLevel:(NSUInteger)level {
    CGFloat markerIndent = 4.0 + 16.0 * level;
    CGFloat textIndent = markerIndent + 18.0;
    NSMutableParagraphStyle *style = [[self paragraphStyleWithSpacingBefore:0.0] mutableCopy];
    [style setFirstLineHeadIndent:markerIndent];
    [style setHeadIndent:textIndent];
    [style setTabStops:@[[[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:textIndent options:@{}]]];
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

- (NSAttributedString *)attributedStringForAnswer:(SKAskAnswer *)answer attributes:(NSDictionary *)attributes {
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
            case SKAskMarkdownSpanTypeCode:
                [body addAttribute:NSFontAttributeName value:codeFont range:range];
                [body addAttribute:NSBackgroundColorAttributeName value:[NSColor quaternaryLabelColor] range:range];
                break;
            case SKAskMarkdownSpanTypeListItem:
                [body addAttribute:NSParagraphStyleAttributeName value:[self listParagraphStyleForLevel:[span level]] range:range];
                break;
        }
    }

    // citation references, after the passages they support; insert from the end so earlier indexes stay valid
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
        for (SKAskCitationMark *mark in [marks reverseObjectEnumerator]) {
            if ([mark citationIndex] >= [citations count])
                continue;
            NSUInteger location = MIN([rendering renderedIndexForSourceIndex:[mark sourceIndex]], [body length]);
            [body insertAttributedString:[self citationMarkForCitation:[citations objectAtIndex:[mark citationIndex]]] atIndex:location];
        }
    }

    return body;
}

- (NSAttributedString *)sourcesForCitations:(NSArray<SKAskCitation *> *)citations attributes:(NSDictionary *)attributes {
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
        [linkAttributes setObject:[self linkForCitation:citation] forKey:NSLinkAttributeName];
        [sources appendAttributedString:[[NSAttributedString alloc] initWithString:[self pageReferenceForCitation:citation] attributes:linkAttributes]];
        first = NO;
    }
    return sources;
}

- (NSString *)statusString {
    switch ([session state]) {
        case SKAskSessionStateIndexing:
            if (indexingProgress > 0.0)
                return [NSString stringWithFormat:NSLocalizedString(@"Reading document\u2026 %ld%%", @"Status message, percentage done"), (long)round(100.0 * MIN(indexingProgress, 1.0))];
            return NSLocalizedString(@"Reading document\u2026", @"Status message");
        case SKAskSessionStateRetrieving:
            return NSLocalizedString(@"Finding relevant passages\u2026", @"Status message");
        case SKAskSessionStateWaiting:
            return NSLocalizedString(@"Thinking\u2026", @"Status message");
        case SKAskSessionStateStreaming:
            return [[[currentExchange answer] text] length] > 0 ? nil : NSLocalizedString(@"Thinking\u2026", @"Status message");
        case SKAskSessionStateIdle:
        default:
            return [currentExchange answer] ? nil : NSLocalizedString(@"Thinking\u2026", @"Status message");
    }
}

- (NSAttributedString *)attributedStringForExchange:(SKAskBarExchange *)exchange isFirst:(BOOL)isFirst {
    NSMutableAttributedString *result = [[NSMutableAttributedString alloc] init];
    NSFont *font = [NSFont systemFontOfSize:[NSFont systemFontSize]];
    NSFont *smallFont = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    NSParagraphStyle *style = [self paragraphStyleWithSpacingBefore:0.0];
    NSDictionary *bodyAttributes = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [NSColor labelColor], NSParagraphStyleAttributeName: style};
    NSDictionary *questionAttributes = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [NSColor secondaryLabelColor], NSParagraphStyleAttributeName: [self paragraphStyleWithSpacingBefore:isFirst ? 0.0 : 12.0]};
    NSDictionary *secondaryAttributes = @{NSFontAttributeName: smallFont, NSForegroundColorAttributeName: [NSColor secondaryLabelColor], NSParagraphStyleAttributeName: style};
    NSDictionary *errorAttributes = @{NSFontAttributeName: font, NSForegroundColorAttributeName: [NSColor systemRedColor], NSParagraphStyleAttributeName: style};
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

    if ([[exchange question] length] > 0)
        appendParagraph([[NSAttributedString alloc] initWithString:[exchange question] attributes:questionAttributes]);

    if (exchange == currentExchange && awaitingAnswer) {
        NSString *status = [self statusString];
        if ([status length] > 0)
            appendParagraph([[NSAttributedString alloc] initWithString:status attributes:secondaryAttributes]);
    }

    if ([[answer text] length] > 0)
        appendParagraph([self attributedStringForAnswer:answer attributes:bodyAttributes]);

    if ([answer isComplete] && [[answer citations] count] > 0)
        appendParagraph([self sourcesForCitations:[answer citations] attributes:secondaryAttributes]);

    if ([[exchange errorMessage] length] > 0)
        appendParagraph([[NSAttributedString alloc] initWithString:[exchange errorMessage] attributes:errorAttributes]);
    else if ([exchange stopped])
        appendParagraph([[NSAttributedString alloc] initWithString:NSLocalizedString(@"Stopped", @"Status message") attributes:secondaryAttributes]);

    return result;
}

- (BOOL)isAnswerScrolledToBottom {
    NSRect visibleRect = [[answerScrollView contentView] documentVisibleRect];
    return NSMaxY(visibleRect) >= NSHeight([answerTextView frame]) - 2.0;
}

- (void)scrollAnswerToBottom {
    [answerTextView scrollRangeToVisible:NSMakeRange([answerTextStorage length], 0)];
}

- (void)renderCurrentExchangeScrollingToBottom:(BOOL)forceScroll {
    if ([self isViewLoaded] == NO)
        return;

    BOOL wasAtBottom = forceScroll || [self isAnswerScrolledToBottom];

    NSUInteger linkCount = [linkedCitations count];
    if (frozenLinkCount > linkCount)
        frozenLinkCount = linkCount;
    [linkedCitations removeObjectsInRange:NSMakeRange(frozenLinkCount, linkCount - frozenLinkCount)];

    NSAttributedString *attrString = currentExchange ? [self attributedStringForExchange:currentExchange isFirst:frozenLength == 0] : [[NSAttributedString alloc] init];
    NSUInteger length = [answerTextStorage length];
    if (frozenLength > length)
        frozenLength = length;

    [answerTextStorage beginEditing];
    [answerTextStorage replaceCharactersInRange:NSMakeRange(frozenLength, length - frozenLength) withAttributedString:attrString];
    [answerTextStorage endEditing];

    [self updateAnswerAreaHeightAnimating:YES];

    if (wasAtBottom)
        [self scrollAnswerToBottom];
}

#pragma mark Answer area height

- (CGFloat)desiredAnswerHeight {
    if ([answerTextStorage length] == 0)
        return 0.0;
    NSLayoutManager *layoutManager = [answerTextView layoutManager];
    NSTextContainer *textContainer = [answerTextView textContainer];
    [layoutManager ensureLayoutForTextContainer:textContainer];
    return ceil(NSHeight([layoutManager usedRectForTextContainer:textContainer]) + 2.0 * [answerTextView textContainerInset].height);
}

- (void)updateAnswerAreaHeightAnimating:(BOOL)animate {
    if ([self isViewLoaded] == NO)
        return;

    CGFloat newHeight = [self desiredAnswerHeight];
    CGFloat oldHeight = [answerHeightConstraint constant];
    if (fabs(newHeight - oldHeight) < 0.5)
        return;

    // the bar stays collapsed while it is not in a window or is being removed
    if ([[self view] window] == nil || isRemovingBar)
        return;

    [shadowView setHidden:newHeight < 0.5];

    // animate opening, closing and big jumps; small steps while text streams in follow it directly
    animate = animate && [NSView shouldShowSlideAnimation] &&
        (oldHeight < 0.5 || newHeight < 0.5 || fabs(newHeight - oldHeight) > HEIGHT_ANIMATION_THRESHOLD);

    if (animate) {
        NSLayoutConstraint *constraint = answerHeightConstraint;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context){
                [context setDuration:HEIGHT_ANIMATION_DURATION];
                [[constraint animator] setConstant:newHeight];
            }
            completionHandler:^{}];
    } else {
        [answerHeightConstraint setConstant:newHeight];
    }
}

- (void)scheduledHeightUpdate {
    heightUpdateScheduled = NO;
    [self updateAnswerAreaHeightAnimating:NO];
}

// The text view changes size when its width changes (window resized) or its text is laid out.
- (void)answerTextViewFrameDidChange:(NSNotification *)notification {
    if (heightUpdateScheduled == NO && [[self view] window]) {
        heightUpdateScheduled = YES;
        [self performSelector:@selector(scheduledHeightUpdate) withObject:nil afterDelay:0.0];
    }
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
    }
    return NO;
}

- (void)controlTextDidChange:(NSNotification *)notification {
    if ([notification object] == field)
        [self updateControls];
}

#pragma mark NSTextViewDelegate

- (BOOL)textView:(NSTextView *)textView clickedOnLink:(id)link atIndex:(NSUInteger)charIndex {
    if (textView != answerTextView)
        return NO;
    NSString *string = nil;
    if ([link isKindOfClass:[NSURL class]])
        string = [link absoluteString];
    else if ([link isKindOfClass:[NSString class]])
        string = link;
    if ([string hasPrefix:SKAskCitationLinkPrefix] == NO)
        return NO;
    NSInteger i = [[string substringFromIndex:[SKAskCitationLinkPrefix length]] integerValue];
    if (i >= 0 && (NSUInteger)i < [linkedCitations count])
        [delegate findAskController:self revealCitation:[linkedCitations objectAtIndex:(NSUInteger)i]];
    return YES;
}

#pragma mark SKAskSessionDelegate

- (void)askSessionDidChangeState:(SKAskSession *)aSession {
    if (aSession != session)
        return;
    [self updateControls];
    if (awaitingAnswer && currentExchange)
        [self renderCurrentExchangeScrollingToBottom:NO];
}

- (void)askSession:(SKAskSession *)aSession didUpdateIndexingProgress:(double)fraction {
    if (aSession != session)
        return;
    indexingProgress = fraction;
    if (awaitingAnswer && currentExchange)
        [self renderCurrentExchangeScrollingToBottom:NO];
}

- (void)askSession:(SKAskSession *)aSession didUpdateAnswer:(SKAskAnswer *)answer {
    if (aSession != session || awaitingAnswer == NO || currentExchange == nil)
        return;
    [currentExchange setAnswer:answer];
    [self renderCurrentExchangeScrollingToBottom:NO];
}

- (void)askSession:(SKAskSession *)aSession didFinishAnswer:(SKAskAnswer *)answer {
    if (aSession != session || awaitingAnswer == NO || currentExchange == nil)
        return;
    NSString *question = [currentExchange question];
    awaitingAnswer = NO;
    [currentExchange setAnswer:answer];
    [self renderCurrentExchangeScrollingToBottom:NO];
    [self freezeCurrentExchange];

    // ready for a follow-up question
    NSString *fieldQuestion = [[field stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([fieldQuestion isEqualToString:question])
        [field setStringValue:@""];
    [self updateControls];
    [self focusQuestionFieldIfAppropriate];

    NSAccessibilityPostNotificationWithUserInfo(answerTextView, NSAccessibilityAnnouncementRequestedNotification, @{NSAccessibilityAnnouncementKey: NSLocalizedString(@"Answer ready", @"Accessibility announcement"), NSAccessibilityPriorityKey: @(NSAccessibilityPriorityMedium)});
}

- (void)askSession:(SKAskSession *)aSession didFailWithError:(NSError *)error {
    if (aSession != session)
        return;
    BOOL wasAwaiting = awaitingAnswer;
    awaitingAnswer = NO;

    if (currentExchange == nil || wasAwaiting == NO) {
        // not about a question shown here, e.g. preparing the index
        if (currentExchange && [currentExchange replaceable] == NO)
            [self freezeCurrentExchange];
        SKAskBarExchange *exchange = [[SKAskBarExchange alloc] init];
        [exchange setQuestion:@""];
        currentExchange = exchange;
    }

    NSString *message = [error localizedDescription];
    if ([message length] == 0)
        message = NSLocalizedString(@"The question could not be answered.", @"Error message");
    // the suggestion carries what to do next (set a key, wait and retry, run OCR, ...)
    NSString *suggestion = [error localizedRecoverySuggestion];
    if ([suggestion length] > 0 && [message rangeOfString:suggestion].location == NSNotFound)
        message = [NSString stringWithFormat:@"%@ %@", message, suggestion];
    [currentExchange setErrorMessage:message];

    // a refused answer must not leave its partial text on screen
    if ([[error domain] isEqualToString:SKAskErrorDomain] &&
        [[[error userInfo] objectForKey:SKAskAPIErrorTypeErrorKey] isEqual:@"refusal"])
        [currentExchange setAnswer:nil];

    BOOL keyError = [[error domain] isEqualToString:SKAskErrorDomain] &&
                    ([error code] == SKAskErrorMissingAPIKey || [error code] == SKAskErrorInvalidAPIKey);
    if (keyError) {
        // keep it as the current exchange, so asking again replaces it
        [currentExchange setReplaceable:YES];
        [self renderCurrentExchangeScrollingToBottom:YES];
        if ([[currentExchange question] length] > 0)
            pendingQuestion = [currentExchange question];
        [self updateControls];
        [self beginAPIKeySheetForError:error];
    } else {
        [self renderCurrentExchangeScrollingToBottom:YES];
        [self freezeCurrentExchange];
        [self updateControls];
    }
}

@end
