//
//  SKAskSelfTest.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  How it works (see SKAskSelfTest.h for the launch arguments):
//
//  - +load only looks at the process arguments; without `-SKAskSelfTest YES`
//    nothing else happens. With it, it observes
//    NSApplicationDidFinishLaunchingNotification and starts from there, after
//    checking the argument again in NSArgumentDomain.
//  - Everything runs on the main thread from timers and dispatch_after; the
//    main run loop is never blocked. A background watchdog notices a hung main
//    thread and exits with a marker line.
//  - The UI is driven only through the contract with the bar (BUGSWEEP.md):
//    -showFindAskBar, -showFindBar, the `findAskController` ivar (KVC),
//    -remove:, -cancelOperation:, and the views' identifiers. Views are looked
//    up by identifier every time.
//  - Coordinates: every frame in the log is in WINDOW coordinates with the
//    origin at the TOP-LEFT corner of the window frame (title bar included),
//    y growing downwards, in points: "x y w h".
//
//  Log line kinds (all on stderr, prefixed "SKASK-SELFTEST t=<seconds>"):
//    INFO/WARN/ENV/WIN    context
//    BEGIN <scn> / END <scn> RESULT <PASS|FAIL|TIMEOUT|SKIP> ...
//    STEP <scn> <what>    each action
//    WAIT <scn> ok|TIMEOUT <label> after=<s>
//    S <scn>#<n> ...      one per sample (every 100 ms while sampling)
//    V <scn>#<n> <view> x= y= w= h= vis= a= sv=   only when the view changed
//    PASS/FAIL <scn> <check> <numbers>
//    D <scn> ...          recursive dump of the bar's view tree
//    C <scn> ...          constraints affecting a view's vertical layout
//    TEXT <scn> ...       transcript (length, head, tail)
//    SNAPSHOT <name> ...  a snapshot was written
//    SUMMARY ...          final table between SUMMARY-BEGIN and SUMMARY-END
//  The last line of a run that finished is "SKASK-SELFTEST-FINISHED ...".
//

#import "SKAskSelfTest.h"
#import <AppKit/AppKit.h>
#import <Quartz/Quartz.h>
#import <stdatomic.h>
#import <dlfcn.h>
#import "SKMainWindowController.h"
#import "SKFindAskController.h"
#import "SKMainWindowController_Actions.h"
#import "SKAskWorkPage.h"

#define SKST_SAMPLE_INTERVAL     0.1
#define SKST_DEFAULT_TIMEOUT     840.0   // 540 until round 9; 720 in round 9; 840 with round 10 (the workflow allows 20 minutes)
#define SKST_DEFAULT_ANSWER_FRACTION 0.18
// Round 7: the panel's drag range is "the smallest possible draggable range"
// (the user: no text has to be readable) up to "the whole area under the
// strip": floor = min(the handle's height, ceiling); ceiling = floor(room
// from the panel's top to its superview's bottom - 4 pt for the shadow), at
// most the superview's height.
#define SKST_ANSWER_BOTTOM_RESERVE   4.0
#define SKST_ANSWER_BOTTOM_TOLERANCE 1.0
// The bar reports both limits (points, clamping applied): the find-ask
// controller's minimumAnswerHeight / maximumAnswerHeight. The floor is the
// handle, 6 pt, if they cannot be read.
#define SKST_ANSWER_FLOOR_FALLBACK   6.0
// under this height the text's 8 pt top and bottom insets leave no line: the
// answer area hides its scroll view
#define SKST_ANSWER_SCROLL_HIDDEN_BELOW 16.0
#define SKST_ANSWER_FLOOR_BAND_LOW   4.0
#define SKST_ANSWER_FLOOR_BAND_HIGH  12.0
#define SKST_SHADOW_HEIGHT       4.0
#define SKST_TOLERANCE           0.5
#define SKST_MAX_SNAPSHOTS       11
#define SKST_SNAPSHOT_WIDTH      720.0
#define SKST_MIN_STRIP_WIDTH     260.0

static NSString * const SKSTEnableKey = @"SKAskSelfTest";
static NSString * const SKSTOutputKey = @"SKAskSelfTestOutput";
static NSString * const SKSTPDFKey = @"SKAskSelfTestPDF";
static NSString * const SKSTTimeoutKey = @"SKAskSelfTestTimeout";
static NSString * const SKSTOnlyKey = @"SKAskSelfTestOnly";
static NSString * const SKSTEndpointKey = @"SKAskTestEndpoint";
// page images (PAGE-IMAGES.md): the mode's user-defaults key, 0 Automatic, 1 Always, 2 Never
static NSString * const SKSTPageImagesModeKey = @"SKAskPageImagesMode";
// round 4: Claude's pages (CLAUDE-PAGES.md)
static NSString * const SKSTWorkPagesModeKey = @"SKAskWorkPagesMode";            // 0 Automatic, 1 When Asked, 2 Off
static NSString * const SKSTAnswerHeightFractionKey = @"SKAskAnswerHeightFraction";
static NSString * const SKSTResizeHandleID = @"SKAskResizeHandle";
static NSString * const SKSTPagesTableID = @"SKAskPagesTable";
static NSString * const SKSTPagesEmptyID = @"SKAskPagesEmptyLabel";
static NSString * const SKSTOverlayID = @"SKAskPageOverlay";
static NSString * const SKSTOverlayTitleID = @"SKAskPageOverlayTitle";
static NSString * const SKSTOverlayPDFID = @"SKAskPageOverlayPDFView";
static NSString * const SKSTOverlayCloseID = @"SKAskPageOverlayCloseButton";
static NSString * const SKSTWorkFooterText = @"Claude made:";
static NSString * const SKSTReadFooterText = @"Claude also read:";   // round 6
static NSString * const SKSTReadingModeKey = @"SKAskReadingMode";    // 0 More When Needed, 1 Passages Only
static const NSInteger SKSTReadingTagBase = 300;                     // the Reading group's items: 300, 301
// the footer under an answer listing the pages whose images were sent
static NSString * const SKSTPageFooterText = @"Pages shown to Claude";

// contract identifiers
static NSString * const SKSTBarID = @"SKAskBar";
static NSString * const SKSTStripID = @"SKAskStrip";
static NSString * const SKSTFieldID = @"SKAskQuestionField";
static NSString * const SKSTAskID = @"SKAskAskButton";
static NSString * const SKSTDoneID = @"SKAskDoneButton";
static NSString * const SKSTAreaID = @"SKAskAnswerArea";
static NSString * const SKSTTextID = @"SKAskAnswerTextView";
// optional controls (logged when present)
static NSString * const SKSTSpinnerID = @"SKAskSpinner";
static NSString * const SKSTOptionsID = @"SKAskOptionsButton";   // gone in round 5 (must not exist)
static NSString * const SKSTStatusLabelID = @"SKAskStatusLabel";
static NSString * const SKSTPinnedSectionID = @"SKAskPagesPinnedSection";

static CFAbsoluteTime SKSTStartTime = 0.0;
static _Atomic double SKSTHeartbeat = 0.0;      // CFAbsoluteTime of the last main-thread tick
static _Atomic double SKSTDeadline = 0.0;       // overall deadline (absolute)
static _Atomic int SKSTFinished = 0;
static dispatch_source_t SKSTWatchdogSource = NULL;

static id SKSTOrNull(id object) {
    return object ?: [NSNull null];
}

static NSString *SKSTPad(NSString *string, NSUInteger width) {
    return [string length] >= width ? string : [string stringByPaddingToLength:width withString:@" " startingAtIndex:0];
}

static void SKSTWrite(NSString *line) {
    double t = SKSTStartTime > 0.0 ? CFAbsoluteTimeGetCurrent() - SKSTStartTime : 0.0;
    fprintf(stderr, "SKASK-SELFTEST t=%.3f %s\n", t, [line UTF8String] ?: "(unprintable)");
    fflush(stderr);
}

static void SKSTLog(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
static void SKSTLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    SKSTWrite(line);
}

// Single-line, bounded excerpt of arbitrary text.
static NSString *SKSTOneLine(NSString *string, NSUInteger max) {
    if (string == nil)
        return @"(nil)";
    NSString *s = string;
    if ([s length] > max)
        s = [s substringToIndex:max];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return s;
}

static NSString *SKSTTail(NSString *string, NSUInteger max) {
    if (string == nil)
        return @"(nil)";
    if ([string length] <= max)
        return SKSTOneLine(string, max);
    NSRange range = [string rangeOfComposedCharacterSequencesForRange:NSMakeRange([string length] - max, max)];
    return SKSTOneLine([string substringWithRange:range], max + 2);
}

static NSString *SKSTRectString(NSRect r) {
    return [NSString stringWithFormat:@"x=%.1f y=%.1f w=%.1f h=%.1f", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

static id SKSTArgument(NSString *key) {
    NSDictionary *arguments = [[NSUserDefaults standardUserDefaults] volatileDomainForName:NSArgumentDomain];
    return [arguments objectForKey:key];
}

static BOOL SKSTIsNaN(CGFloat value) {
    return isnan(value) ? YES : NO;
}

// U+26A0 WARNING SIGN, which starts every error line in the transcript
static NSString *SKSTWarningSign(void) {
    return [NSString stringWithFormat:@"%C", (unichar)0x26A0];
}

typedef NS_ENUM(NSInteger, SKSTResult) {
    SKSTResultNotRun,
    SKSTResultPass,
    SKSTResultFail,
    SKSTResultTimeout,
    SKSTResultSkip
};

@class SKAskSelfTest;
typedef void (^SKSTStep)(SKAskSelfTest *t);
typedef BOOL (^SKSTCondition)(SKAskSelfTest *t);

#pragma mark - Scenario

@interface SKSTScenario : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) NSTimeInterval timeout;
@property (nonatomic, copy) NSArray<SKSTStep> *steps;
@property (nonatomic) SKSTResult result;
@property (nonatomic) NSUInteger failCount;
@property (nonatomic) CFAbsoluteTime started;
@property (nonatomic) CFAbsoluteTime ended;
@property (nonatomic, copy) NSString *note;
@end

@implementation SKSTScenario
@synthesize name, timeout, steps, result, failCount, started, ended, note;
@end

// Records every value set through a KVO-compliant setter (the status label's
// -setStringValue:, the session's activityDescription), so a value that is
// shown only between two samples is still seen.
@interface SKSTValueRecorder : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *values;
@property (nonatomic, strong) id observed;
@property (nonatomic, copy) NSString *observedKeyPath;
- (instancetype)initWithObject:(id)object keyPath:(NSString *)keyPath;
- (void)stop;
@end

@implementation SKSTValueRecorder

- (instancetype)initWithObject:(id)object keyPath:(NSString *)keyPath {
    self = [super init];
    if (self) {
        _values = [NSMutableArray array];
        _observedKeyPath = [keyPath copy];
        if (object) {
            @try {
                [object addObserver:self forKeyPath:keyPath options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:NULL];
                _observed = object;
            }
            @catch (id exception) {
                SKSTLog(@"WARN could not observe %@ of %@: %@", keyPath, [object className], SKSTOneLine([exception description], 200));
            }
        }
    }
    return self;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey, id> *)change context:(void *)context {
    id value = [change objectForKey:NSKeyValueChangeNewKey];
    NSString *text = [value isKindOfClass:[NSString class]] ? value : ([value isKindOfClass:[NSNumber class]] ? [(NSNumber *)value stringValue] : nil);
    if ([text length] > 0 && [[[self values] lastObject] isEqualToString:text] == NO)
        [[self values] addObject:text];
}

- (void)stop {
    id object = [self observed];
    if (object == nil)
        return;
    [self setObserved:nil];
    @try {
        [object removeObserver:self forKeyPath:[self observedKeyPath]];
    }
    @catch (id exception) {
    }
}

- (void)dealloc {
    [self stop];
}

@end

#pragma mark - Self-test

@interface SKAskSelfTest ()
// run state
@property (nonatomic, strong) NSMutableArray<SKSTScenario *> *scenarios;
@property (nonatomic) NSInteger scenarioIndex;
@property (nonatomic) NSUInteger stepIndex;
@property (nonatomic) NSUInteger generation;
@property (nonatomic, strong) NSTimer *sampleTimer;
@property (nonatomic, strong) NSTimer *waitTimer;
@property (nonatomic) BOOL finishing;
@property (nonatomic) BOOL autolayoutTraceLogged;   // the private trace, once per run, only for a real finding
@property (nonatomic, copy) NSString *outputDirectory;
// the window under test
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, weak) SKMainWindowController *windowController;
@property (nonatomic, weak) NSView *lastBarSuperview;
// sampling and invariants
@property (nonatomic) BOOL sampling;
@property (nonatomic) NSUInteger sampleNumber;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *lastViewLines;
@property (nonatomic) BOOL expectBar;
@property (nonatomic) CGFloat refBarTop;
@property (nonatomic) CGFloat refStripTop;
@property (nonatomic) BOOL streaming;
@property (nonatomic) CGFloat streamAreaTop;
@property (nonatomic) CGFloat streamAreaHeight;
@property (nonatomic) CGFloat streamPDFTop;
@property (nonatomic) CGFloat streamSplitTop;
@property (nonatomic) NSRect baselineSplitFrame;
@property (nonatomic) NSRect baselinePDFFrame;
@property (nonatomic) CGFloat baselineInsetTop;
@property (nonatomic) BOOL hasBaseline;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *failRepeats;
@property (nonatomic) NSUInteger totalFailLines;
@property (nonatomic) NSUInteger totalPassLines;
@property (nonatomic) NSUInteger exceptionCount;
@property (nonatomic) NSUInteger snapshotCount;
@property (nonatomic) CFAbsoluteTime modalSince;
// asking
@property (nonatomic, copy) NSString *idleAskTitle;
@property (nonatomic) NSUInteger lengthBeforeAsk;
@property (nonatomic) CFAbsoluteTime askTime;
@property (nonatomic) NSUInteger lastTextLength;
@property (nonatomic) CFAbsoluteTime lastTextChange;
@property (nonatomic) BOOL sawBusyTitle;
@property (nonatomic) NSUInteger settleCount;
@property (nonatomic) NSRect settleRect;
@property (nonatomic) NSUInteger transcriptLengthAtClose;
@property (nonatomic) NSInteger probesPending;
@property (nonatomic) NSRect originalWindowFrame;
@property (nonatomic, weak) NSWindow *secondWindow;
// window frame tracking
@property (nonatomic) NSUInteger windowResizeCount;
@property (nonatomic) NSUInteger windowMoveCount;
@property (nonatomic) NSRect streamWindowFrame;
@property (nonatomic) NSSize streamSuperviewSize;
@property (nonatomic) BOOL observingWindow;
// questions and the replay server's request counts
@property (nonatomic) NSUInteger askCounter;
@property (nonatomic, copy) NSString *lastAskTag;
@property (nonatomic) NSInteger serverCount;
@property (nonatomic) BOOL countInFlight;
@property (nonatomic) NSUInteger scenarioCounter;
// key events
@property (nonatomic) BOOL keyWasBusy;
@property (nonatomic) BOOL keyBarWasShown;
@property (nonatomic, copy) NSString *keyPath;
@property (nonatomic) CGFloat areaHeightAtClose;
// log volume, circuit breakers
@property (nonatomic, copy) NSString *lastSampleBody;
@property (nonatomic) NSUInteger answerWaitTimeouts;
@property (nonatomic) BOOL tookTimeoutSnapshot;
// the current answer's text is arriving (not only the question and status lines)
@property (nonatomic) BOOL answerGrowing;
@property (nonatomic) NSUInteger minLengthSinceAsk;
@property (nonatomic) NSUInteger lastStreamLength;
@property (nonatomic) CGFloat pinnedClipBeforeWheel;   // round 6: pages-many-pinned
@property (nonatomic, strong) SKSTValueRecorder *paneCollapseRecorder;   // round 7: the left split view item's collapsed
@property (nonatomic, strong) NSTimer *paneWatchTimer;
@property (nonatomic) NSUInteger paneWatchSamples;
@property (nonatomic) NSUInteger paneWatchClosedSamples;
@property (nonatomic, copy) NSArray *serverFigurePages;     // round 8: [{title, file, kinds}] of the replay server's figure pages
@property (nonatomic) CFAbsoluteTime figuresWaitStart;
@property (nonatomic) CFAbsoluteTime figuresFirstDone;
@property (nonatomic) NSUInteger figureNotesOnRenderedFigures;   // rendered figures that carried a note   // round 6: the text may get shorter (a note taken back)
// page images: what the replay server saw for the last question
@property (nonatomic, copy) NSArray<NSString *> *serverImages;
@property (nonatomic, copy) NSArray<NSString *> *serverImageProblems;
@property (nonatomic, copy) NSArray<NSString *> *serverImageSizes;   // "<label>:<w>x<h>"
@property (nonatomic) BOOL modeChanged;
// round 4
@property (nonatomic, copy) NSArray<NSString *> *leakFragments;   // non-nil: the chat is checked for page markup every sample
@property (nonatomic) BOOL sawMakingPage;
@property (nonatomic) BOOL serverPagePrompt;
@property (nonatomic) NSInteger serverHistoryPages;
@property (nonatomic) NSInteger serverBeacons;
@property (nonatomic, copy) NSDictionary *serverToolLoop;            // round 6: the tool loop the replay server saw for the question
@property (nonatomic, strong) SKSTValueRecorder *labelRecorder;      // values set on the status label
@property (nonatomic, strong) SKSTValueRecorder *activityRecorder;   // the session's activityDescription values
@property (nonatomic) CGFloat heightBeforeDrag;
@property (nonatomic) CGFloat heightAfterDrag;
@property (nonatomic) BOOL paneWasOpen;
@property (nonatomic, weak) SKAskWorkPage *pageUnderTest;
@property (nonatomic, copy) NSString *pendingCapture;   // path of the .done file the capture helper writes
@property (nonatomic) NSUInteger captureCount;
@property (nonatomic, copy) NSArray<NSValue *> *paintPoints;    // window top-left coordinates
@property (nonatomic, copy) NSArray<NSString *> *paintBefore;   // "r,g,b" at paintPoints, overlay hidden
@property (nonatomic, copy) NSDictionary<NSString *, NSValue *> *findFrames;   // the Find bar's controls (round 5 twin check)
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSString *> *> *findAmbiguityBySize;   // window size -> Find's ambiguous views (strip-relative paths), after a forced layout pass
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableOrderedSet<NSString *> *> *pendingStripAmbiguity;   // window size -> the Ask strip's ambiguous views, waiting for Find's baseline
// round 9: Pages Only
@property (nonatomic) NSInteger rowsBeforeAsk;
@property (nonatomic) NSUInteger pagesBeforeAsk;
@property (nonatomic) NSInteger rowsAfterFirst;
@property (nonatomic) NSUInteger replacementCount;
@property (nonatomic, strong) NSTimer *panelWatchTimer;
@property (nonatomic) BOOL watchPanel;
@property (nonatomic) NSUInteger panelSamples;
@property (nonatomic) NSUInteger panelShownSamples;
@property (nonatomic) CGFloat panelMaxHeight;
@property (nonatomic, copy) NSString *panelFirstShown;
@property (nonatomic) NSUInteger typesettingSamples;
@property (nonatomic) NSUInteger stopDuringTypesetting;
@property (nonatomic) NSUInteger openedBeforeReady;
@property (nonatomic) NSInteger watchedRow;
@property (nonatomic) NSInteger watchedSelectedRow;
@property (nonatomic) NSUInteger replacingSamples;
@property (nonatomic) NSUInteger replacingSpinnerShown;
@property (nonatomic) NSUInteger rowImageNilSamples;
@property (nonatomic) NSUInteger rowMoves;
@property (nonatomic) CGFloat scrollBeforeReplace;
@property (nonatomic) NSInteger referenceTarget;
@property (nonatomic, copy) NSString *responderBeforeAsk;
@property (nonatomic) BOOL focusWasInField;
@property (nonatomic, copy) NSString *layoutBeforeSwap;
@property (nonatomic) BOOL serverPagesOnlyPrompt;
@property (nonatomic) BOOL serverPagesOnlyPinned;
@property (nonatomic, strong) SKAskWorkPage *heldPage;
@property (nonatomic, copy) NSString *errorWords;   // round 10: the error's text, watched for on every sample
@property (nonatomic) NSUInteger labelErrorSamples;
@property (nonatomic) NSUInteger toolTipSamples;
@property (nonatomic) NSUInteger overlaySamples;
@property (nonatomic) BOOL expectNoWriting;   // a reply with no section: no "Writing a page…"
@property (nonatomic) NSUInteger hiddenErrorSamples;     // the label hidden, but its string held error text
@property (nonatomic) NSUInteger hiddenToolTipSamples;
@property (nonatomic, copy) NSString *labelErrorText;
@property (nonatomic, copy) NSString *labelToolTipText;
@property (nonatomic, strong) NSMutableArray<NSString *> *visibleLabels;   // the status label's strings while visible, in order
@property (nonatomic) BOOL appearanceChanged;
@property (nonatomic) CGFloat zoomBefore;
@property (nonatomic) BOOL sectionFull;
@property (nonatomic, strong) NSTimer *r10WatchTimer;
@property (nonatomic, copy) NSArray *watchedClips;   // [name, clip view, origin]
@property (nonatomic, strong) NSMutableDictionary *clipMoves;
@property (nonatomic) BOOL watchSelection;
@property (nonatomic) NSUInteger selectionSamples;
@property (nonatomic) NSUInteger selectionViolations;
@property (nonatomic, copy) NSString *firstSelectionViolation;
@property (nonatomic, copy) NSString *pendingMenuResult;
@property (nonatomic) BOOL pendingMenuEnabled;
@property (nonatomic) BOOL thumbnailSizeChanged;
@property (nonatomic) BOOL placementChanged;
@property (nonatomic) BOOL quietBarWatch;
@property (nonatomic) BOOL nothingOpensWatch;   // round 11: no page opens by itself
@property (nonatomic) BOOL overlayAtAsk;
@property (nonatomic) NSInteger pageAtAsk;
@property (nonatomic, weak) id responderAtAsk;
@property (nonatomic) NSPoint clipAtAsk;
@property (nonatomic) NSInteger placementAtAsk;
@property (nonatomic) NSUInteger openViolations;
@property (nonatomic) BOOL paneOpenAtAsk;
@property (nonatomic) NSInteger tabAtAsk;
@property (nonatomic, copy) NSIndexSet *pinnedSelectionAtAsk;
@property (nonatomic) NSInteger thumbSelectionAtAsk;
@property (nonatomic) NSUInteger paneViolations;
@property (nonatomic, copy) NSString *firstPaneViolation;
@property (nonatomic, copy) NSString *firstOpenViolation;             // round 11: Pages Only, sampled with the panel
@property (nonatomic, strong) NSImage *idleAskImage;
@property (nonatomic) NSRect idleFieldFrame;
@property (nonatomic) NSUInteger quietViolations;
@property (nonatomic, copy) NSString *firstQuietViolation;
@property (nonatomic, copy) NSArray *serverOutcomes;
@property (nonatomic, copy) NSString *savedAskTag;
@property (nonatomic, copy) NSString *firstQuestionTag;   // the replay server's outcomes for the question
@property (nonatomic) BOOL nibAutohides;          // the thumbnail scroll view's autohidesScrollers before any page of Claude's
@property (nonatomic) BOOL nibAutohidesRecorded;
@property (nonatomic, copy) NSString *documentNumberLook;   // round 11: a selected document row's number (background style, colour)   // round 11: SKAskPagesPlacement set in the argument domain
@property (nonatomic) BOOL watchListState;
@property (nonatomic) BOOL watchedPaneOpen;
@property (nonatomic) NSInteger watchedTab;
@property (nonatomic) NSUInteger paneStateChanges;   // round 10: Claude's section fills the pane   // round 10: the document's scale before a zoom test (-1: auto)   // round 10: put back at the end of the scenario
@property (nonatomic, strong) NSImage *findIcon;   // round 10: the Find field's search-button image, kept from twin-bars   // strong: the old version must outlive its replacement
@end

static void SKSTCollectTextFields(NSView *view, NSMutableArray *fields);   // round 11, defined with the pages-after helpers

@implementation SKAskSelfTest

@synthesize scenarios, scenarioIndex, stepIndex, generation, sampleTimer, waitTimer, finishing, outputDirectory, window, windowController, lastBarSuperview, sampling, sampleNumber, lastViewLines, expectBar, refBarTop, refStripTop, streaming, streamAreaTop, streamAreaHeight, streamPDFTop, streamSplitTop, baselineSplitFrame, baselinePDFFrame, baselineInsetTop, hasBaseline, failRepeats, totalFailLines, totalPassLines, exceptionCount, snapshotCount, modalSince, idleAskTitle, lengthBeforeAsk, askTime, lastTextLength, lastTextChange, sawBusyTitle, settleCount, settleRect, transcriptLengthAtClose, probesPending, originalWindowFrame, secondWindow, windowResizeCount, windowMoveCount, streamWindowFrame, streamSuperviewSize, observingWindow, askCounter, lastAskTag, serverCount, countInFlight, scenarioCounter, keyWasBusy, keyBarWasShown, keyPath, areaHeightAtClose, lastSampleBody, answerWaitTimeouts, tookTimeoutSnapshot, answerGrowing, minLengthSinceAsk, serverImages, serverImageProblems, serverImageSizes, modeChanged, leakFragments, sawMakingPage, serverPagePrompt, serverHistoryPages, serverBeacons, heightBeforeDrag, heightAfterDrag, paneWasOpen, pageUnderTest, pendingCapture, captureCount, paintPoints, paintBefore, findFrames;

#pragma mark Activation

+ (void)load {
    @autoreleasepool {
        // Only the process arguments are consulted here (before main); the
        // argument domain is checked again once the app has launched.
        NSArray *args = [[NSProcessInfo processInfo] arguments];
        NSUInteger i = [args indexOfObject:@"-SKAskSelfTest"];
        if (i == NSNotFound || i + 1 >= [args count])
            return;
        if ([[args objectAtIndex:i + 1] boolValue] == NO)
            return;
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(applicationDidFinishLaunching:) name:NSApplicationDidFinishLaunchingNotification object:nil];
    }
}

+ (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:NSApplicationDidFinishLaunchingNotification object:nil];
    id value = SKSTArgument(SKSTEnableKey);
    if ([value respondsToSelector:@selector(boolValue)] == NO || [value boolValue] == NO)
        return;
    static SKAskSelfTest *selfTest = nil;
    if (selfTest == nil) {
        selfTest = [[SKAskSelfTest alloc] init];
        [selfTest start];
    }
}

#pragma mark Lifecycle

- (instancetype)init {
    self = [super init];
    if (self) {
        scenarios = [[NSMutableArray alloc] init];
        lastViewLines = [[NSMutableDictionary alloc] init];
        failRepeats = [[NSMutableDictionary alloc] init];
        scenarioIndex = -1;
        refBarTop = NAN;
        refStripTop = NAN;
        streamAreaTop = NAN;
        streamAreaHeight = NAN;
        streamPDFTop = NAN;
        streamSplitTop = NAN;
        serverCount = -1;
        _watchedRow = -1;
    }
    return self;
}

- (void)start {
    SKSTStartTime = CFAbsoluteTimeGetCurrent();
    atomic_store(&SKSTHeartbeat, SKSTStartTime);

    NSTimeInterval timeout = SKST_DEFAULT_TIMEOUT;
    id timeoutValue = SKSTArgument(SKSTTimeoutKey);
    if ([timeoutValue respondsToSelector:@selector(doubleValue)] && [timeoutValue doubleValue] > 10.0)
        timeout = [timeoutValue doubleValue];
    atomic_store(&SKSTDeadline, SKSTStartTime + timeout);

    id output = SKSTArgument(SKSTOutputKey);
    if ([output isKindOfClass:[NSString class]] && [(NSString *)output length] > 0)
        [self setOutputDirectory:[(NSString *)output stringByExpandingTildeInPath]];
    else
        [self setOutputDirectory:[NSTemporaryDirectory() stringByAppendingPathComponent:@"skask-selftest"]];
    [[NSFileManager defaultManager] createDirectoryAtPath:[self outputDirectory] withIntermediateDirectories:YES attributes:nil error:NULL];

    SKSTLog(@"INFO self-test starting; coordinates: window frame, origin top-left, y down, points; timeout=%.0fs output=%@", timeout, [self outputDirectory]);
    SKSTLog(@"ENV os=%@ pid=%d endpoint=%@ args=%@", [[NSProcessInfo processInfo] operatingSystemVersionString], [[NSProcessInfo processInfo] processIdentifier], SKSTArgument(SKSTEndpointKey), SKSTOneLine([[[NSProcessInfo processInfo] arguments] componentsJoinedByString:@" "], 600));
    SKSTLog(@"ENV reduceMotion=%d SKDisableAnimations=%d appearance=%@ screens=%lu", [[NSWorkspace sharedWorkspace] accessibilityDisplayShouldReduceMotion], [[NSUserDefaults standardUserDefaults] boolForKey:@"SKDisableAnimations"], [self appearanceName], (unsigned long)[[NSScreen screens] count]);
    for (NSScreen *screen in [NSScreen screens])
        SKSTLog(@"ENV screen frame=%@ visible=%@ scale=%.1f", NSStringFromRect([screen frame]), NSStringFromRect([screen visibleFrame]), [screen backingScaleFactor]);

    [self startWatchdog];
    [self activateApp];

    NSTimer *timer = [NSTimer timerWithTimeInterval:SKST_SAMPLE_INTERVAL target:self selector:@selector(sampleTimerFired:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [self setSampleTimer:timer];

    // overall limit on the main thread (the watchdog covers a hung main thread)
    __weak SKAskSelfTest *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf abortRunWithReason:@"overall timeout"];
    });

    SKSTOriginalModeArgument = SKSTArgument(SKSTPageImagesModeKey);
    SKSTOriginalWorkPagesArgument = SKSTArgument(SKSTWorkPagesModeKey);
    SKSTOriginalReadingArgument = SKSTArgument(SKSTReadingModeKey);
    [self clearStoredAnswerHeight];
    SKSTLog(@"ENV page images mode at launch: argument %@, user defaults %@", SKSTOriginalModeArgument ?: @"(none)", [[NSUserDefaults standardUserDefaults] objectForKey:SKSTPageImagesModeKey] ?: @"(unset)");
    [self buildScenarios];
    [self filterScenarios];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf startNextScenario];
    });
}

// Started from a shell, the app may not be active and its window not key.
// Nothing depends on it (key events fall back to -[NSWindow sendEvent:]),
// but activating makes the run closer to real use.
- (void)activateApp {
    @try {
        if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular)
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        if (@available(macOS 14.0, *))
            [NSApp activate];
        else
            [NSApp activateIgnoringOtherApps:YES];
    }
    @catch (id exception) {
        SKSTLog(@"WARN activating the app raised %@", SKSTOneLine([exception description], 300));
    }
    SKSTLog(@"INFO app active=%d keyWindow=%@", [NSApp isActive], [[NSApp keyWindow] className] ?: @"none");
}

- (NSString *)appearanceName {
    if (@available(macOS 10.14, *))
        return [[NSApp effectiveAppearance] name] ?: @"?";
    return @"(pre-10.14)";
}

- (void)startWatchdog {
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    if (source == NULL)
        return;
    __block double lastStallReport = 0.0;
    dispatch_source_set_timer(source, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(source, ^{
        double now = CFAbsoluteTimeGetCurrent();
        double stale = now - atomic_load(&SKSTHeartbeat);
        if (atomic_load(&SKSTFinished))
            return;
        if (stale > 20.0 && now - lastStallReport > 10.0) {
            lastStallReport = now;
            SKSTLog(@"WARN MAIN-THREAD-STALL main thread has not run the sampler for %.1fs", stale);
        }
        if (stale > 90.0) {
            SKSTLog(@"FAIL watchdog main-thread-hung stale=%.1fs", stale);
            fprintf(stderr, "SKASK-SELFTEST-ABORTED reason=main-thread-hung\n");
            fflush(stderr);
            _exit(3);
        }
        if (now > atomic_load(&SKSTDeadline) + 45.0) {
            fprintf(stderr, "SKASK-SELFTEST-ABORTED reason=deadline-passed-without-finishing\n");
            fflush(stderr);
            _exit(4);
        }
    });
    dispatch_resume(source);
    // the source lives for the rest of the process
    SKSTWatchdogSource = source;
}

#pragma mark Scenario machinery

- (void)addScenario:(NSString *)name timeout:(NSTimeInterval)timeout steps:(NSArray<SKSTStep> *)steps {
    SKSTScenario *scenario = [[SKSTScenario alloc] init];
    [scenario setName:[NSString stringWithFormat:@"S%02lu-%@", (unsigned long)[self scenarioCounter], name]];
    [self setScenarioCounter:[self scenarioCounter] + 1];
    [scenario setTimeout:timeout];
    [scenario setSteps:steps];
    [scenario setResult:SKSTResultNotRun];
    [[self scenarios] addObject:scenario];
}

- (void)filterScenarios {
    id only = SKSTArgument(SKSTOnlyKey);
    if ([only isKindOfClass:[NSString class]] == NO || [(NSString *)only length] == 0)
        return;
    NSArray *parts = [(NSString *)only componentsSeparatedByString:@","];
    for (SKSTScenario *scenario in [self scenarios]) {
        // setup, opening the bar and closing it always run
        if ([[scenario name] hasPrefix:@"S00"] || [[scenario name] hasPrefix:@"S01"] || [[scenario name] hasSuffix:@"-close"])
            continue;
        // each comma-separated part matches as a substring of the full name
        // ("Snn-name"), case-sensitive, spaces around it ignored
        BOOL keep = NO;
        for (NSString *rawPart in parts) {
            NSString *part = [rawPart stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([part length] > 0 && [[scenario name] rangeOfString:part].location != NSNotFound)
                keep = YES;
        }
        if (keep == NO) {
            [scenario setResult:SKSTResultSkip];
            [scenario setNote:@"not selected by -SKAskSelfTestOnly"];
        }
    }
}

- (SKSTScenario *)currentScenario {
    NSInteger i = [self scenarioIndex];
    return i >= 0 && i < (NSInteger)[[self scenarios] count] ? [[self scenarios] objectAtIndex:(NSUInteger)i] : nil;
}

- (NSString *)scn {
    return [[self currentScenario] name] ?: @"-";
}

- (void)startNextScenario {
    if ([self finishing])
        return;
    [self cancelWait];
    NSInteger next = [self scenarioIndex] + 1;
    while (next < (NSInteger)[[self scenarios] count] && [[[self scenarios] objectAtIndex:(NSUInteger)next] result] == SKSTResultSkip) {
        SKSTLog(@"END %@ RESULT SKIP (%@)", [[[self scenarios] objectAtIndex:(NSUInteger)next] name], [[[self scenarios] objectAtIndex:(NSUInteger)next] note]);
        next++;
    }
    [self setScenarioIndex:next];
    if (next >= (NSInteger)[[self scenarios] count]) {
        [self finish];
        return;
    }
    SKSTScenario *scenario = [self currentScenario];
    [self setGeneration:[self generation] + 1];
    [self setStepIndex:0];
    [scenario setStarted:CFAbsoluteTimeGetCurrent()];
    [scenario setResult:SKSTResultPass];
    [[self lastViewLines] removeAllObjects];
    [self setSampleNumber:0];
    [self setWindowResizeCount:0];
    [self setWindowMoveCount:0];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    [formatter setDateFormat:@"HH:mm:ss.SSS"];
    SKSTLog(@"BEGIN %@ timeout=%.0fs wallclock=%@", [scenario name], [scenario timeout], [formatter stringFromDate:[NSDate date]]);
    [self recordNibScrollerSetting];

    NSUInteger gen = [self generation];
    __weak SKAskSelfTest *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([scenario timeout] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SKAskSelfTest *t = weakSelf;
        if (t && [t generation] == gen && [t finishing] == NO) {
            SKSTLog(@"WARN %@ scenario timed out at step %lu", [t scn], (unsigned long)[t stepIndex]);
            [[t currentScenario] setResult:SKSTResultTimeout];
            if ([t tookTimeoutSnapshot] == NO && [t window]) {
                // what the window looked like when the first scenario got stuck
                [t setTookTimeoutSnapshot:YES];
                @try {
                    [t dumpBarTree:@"scenario timed out"];
                    [t snapshot:[@"timeout-" stringByAppendingString:[t scn]]];
                }
                @catch (id exception) {
                    SKSTLog(@"WARN timeout snapshot raised %@", SKSTOneLine([exception description], 300));
                }
            }
            [t endScenario];
        }
    });
    [self runStepForGeneration:gen];
}

- (void)endScenario {
    SKSTScenario *scenario = [self currentScenario];
    if (scenario == nil)
        return;
    [self cancelWait];
    [self setGeneration:[self generation] + 1];  // stale callbacks of this scenario are ignored from now on
    [self setStreaming:NO];
    NSString *name = [scenario name];
    if ([self windowResizeCount] > 0 && [name rangeOfString:@"setup"].location == NSNotFound && [name rangeOfString:@"resize"].location == NSNotFound)
        [self fail:@"window-not-resized-by-the-bar" detail:[NSString stringWithFormat:@"%lu NSWindowDidResizeNotification(s) in this scenario; frame now %@", (unsigned long)[self windowResizeCount], NSStringFromRect([[self window] frame])]];
    if ([self modeChanged])
        [self restorePageImagesMode];
    [self stopPanelWatch];
    [self setErrorWords:nil];
    [self stopPaneWatch];
    if ([self thumbnailSizeChanged])
        [self setThumbnailSizeArgument:-1.0];
    [self setWatchListState:NO];
    if ([self placementChanged])
        [self setPagesPlacementArgument:-1];
    if ([self appearanceChanged])
        [self setDarkAppearance:NO];
    [self setLeakFragments:nil];
    [self logAnswerAreaConstraints];
    [self resolveStripAmbiguity:YES];
    [self reportFailRepeats];
    [scenario setEnded:CFAbsoluteTimeGetCurrent()];
    if ([scenario result] == SKSTResultPass && [scenario failCount] > 0)
        [scenario setResult:SKSTResultFail];
    SKSTLog(@"END %@ RESULT %@ fails=%lu time=%.1fs windowResizes=%lu windowMoves=%lu%@", [scenario name], [self stringForResult:[scenario result]], (unsigned long)[scenario failCount], [scenario ended] - [scenario started], (unsigned long)[self windowResizeCount], (unsigned long)[self windowMoveCount], [scenario note] ? [@" note=" stringByAppendingString:[scenario note]] : @"");
    [self cleanUpAfterScenario];
    __weak SKAskSelfTest *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf startNextScenario];
    });
}

- (NSString *)stringForResult:(SKSTResult)result {
    switch (result) {
        case SKSTResultPass: return @"PASS";
        case SKSTResultFail: return @"FAIL";
        case SKSTResultTimeout: return @"TIMEOUT";
        case SKSTResultSkip: return @"SKIP";
        default: return @"NOT-RUN";
    }
}

- (void)runStepForGeneration:(NSUInteger)gen {
    if (gen != [self generation] || [self finishing])
        return;
    SKSTScenario *scenario = [self currentScenario];
    if (scenario == nil || [scenario ended] > 0.0)
        return; // ended (skipped, timed out) while this step was queued
    NSUInteger i = [self stepIndex];
    if (i >= [[scenario steps] count]) {
        [self endScenario];
        return;
    }
    SKSTStep step = [[scenario steps] objectAtIndex:i];
    @try {
        step(self);
    }
    @catch (id exception) {
        [self setExceptionCount:[self exceptionCount] + 1];
        [self fail:@"exception" detail:[NSString stringWithFormat:@"step %lu raised %@", (unsigned long)i, SKSTOneLine([exception description], 400)]];
        [self next];
    }
}

// Every step ends by calling -next (directly or after a wait).
- (void)next {
    NSUInteger gen = [self generation];
    [self setStepIndex:[self stepIndex] + 1];
    __weak SKAskSelfTest *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf runStepForGeneration:gen];
    });
}

- (void)skipScenario:(NSString *)reason {
    SKSTLog(@"INFO %@ skipped: %@", [self scn], reason);
    [[self currentScenario] setResult:SKSTResultSkip];
    [[self currentScenario] setNote:reason];
    [self endScenario];
}

- (void)cancelWait {
    [[self waitTimer] invalidate];
    [self setWaitTimer:nil];
}

- (void)abortRunWithReason:(NSString *)reason {
    if ([self finishing])
        return;
    SKSTLog(@"FAIL run aborted: %@ (in %@ at step %lu)", reason, [self scn], (unsigned long)[self stepIndex]);
    SKSTScenario *scenario = [self currentScenario];
    if (scenario && [scenario ended] <= 0.0) {
        [scenario setResult:SKSTResultTimeout];
        [scenario setEnded:CFAbsoluteTimeGetCurrent()];
        [scenario setNote:reason];
    }
    [self finish];
}

#pragma mark Step builders

+ (SKSTStep)action:(NSString *)label run:(void (^)(SKAskSelfTest *t))action {
    return ^(SKAskSelfTest *t) {
        SKSTLog(@"STEP %@ %@", [t scn], label);
        @try {
            action(t);
        }
        @catch (id exception) {
            [t setExceptionCount:[t exceptionCount] + 1];
            [t fail:@"exception" detail:[NSString stringWithFormat:@"%@ raised %@", label, SKSTOneLine([exception description], 400)]];
        }
        [t next];
    };
}

+ (SKSTStep)sleep:(NSTimeInterval)seconds {
    return ^(SKAskSelfTest *t) {
        NSUInteger gen = [t generation];
        __weak SKAskSelfTest *weakT = t;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SKAskSelfTest *strongT = weakT;
            if (strongT && [strongT generation] == gen)
                [strongT next];
        });
    };
}

// Polls `condition` every 100 ms; continues when it holds or after `timeout`
// (logging WAIT TIMEOUT, and a FAIL when `required`).
+ (SKSTStep)wait:(NSString *)label timeout:(NSTimeInterval)timeoutLimit required:(BOOL)required until:(SKSTCondition)condition {
    // Waits for an answer to finish: after two of them timed out in a row,
    // answers apparently never finish; shorter waits keep the run inside its
    // time limit so that it still reaches the SUMMARY.
    BOOL answerWait = [label hasPrefix:@"answer finished"] || [label isEqualToString:@"idle"];
    return ^(SKAskSelfTest *t) {
        [t cancelWait];
        NSTimeInterval timeout = timeoutLimit;
        if (answerWait && [t answerWaitTimeouts] >= 2 && timeout > 6.0) {
            timeout = 6.0;
            SKSTLog(@"WARN %@ the last %lu answer waits timed out; waiting at most %.0fs for \"%@\"", [t scn], (unsigned long)[t answerWaitTimeouts], timeout, label);
        }
        CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
        NSUInteger gen = [t generation];
        __weak SKAskSelfTest *weakT = t;
        void (^poll)(NSTimer *) = ^(NSTimer *timer) {
            SKAskSelfTest *strongT = weakT;
            if (strongT == nil || [strongT generation] != gen) {
                [timer invalidate];
                return;
            }
            BOOL done = NO;
            @try {
                done = condition(strongT);
            }
            @catch (id exception) {
                SKSTLog(@"WARN %@ wait condition %@ raised %@", [strongT scn], label, SKSTOneLine([exception description], 300));
            }
            double elapsed = CFAbsoluteTimeGetCurrent() - started;
            if (done || elapsed > timeout) {
                [timer invalidate];
                if ([strongT waitTimer] == timer)
                    [strongT setWaitTimer:nil];
                if (answerWait)
                    [strongT setAnswerWaitTimeouts:done ? 0 : [strongT answerWaitTimeouts] + 1];
                if (done) {
                    SKSTLog(@"WAIT %@ ok %@ after=%.2fs", [strongT scn], label, elapsed);
                } else {
                    SKSTLog(@"WAIT %@ TIMEOUT %@ after=%.2fs", [strongT scn], label, elapsed);
                    if (required)
                        [strongT fail:@"wait-timeout" detail:label];
                }
                [strongT checkAmbiguity];
                [strongT next];
            }
        };
        NSTimer *timer = [NSTimer timerWithTimeInterval:SKST_SAMPLE_INTERVAL repeats:YES block:poll];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        [t setWaitTimer:timer];
    };
}

#pragma mark Pass / fail

- (void)pass:(NSString *)check detail:(NSString *)detail {
    [self setTotalPassLines:[self totalPassLines] + 1];
    SKSTLog(@"PASS %@ %@ %@", [self scn], check, detail ?: @"");
}

// Logs a FAIL; repeats of the same check in one scenario are counted and
// reported once at the end of the scenario.
- (void)fail:(NSString *)check detail:(NSString *)detail {
    SKSTScenario *scenario = [self currentScenario];
    [scenario setFailCount:[scenario failCount] + 1];
    NSString *key = [NSString stringWithFormat:@"%@|%@", [self scn], check];
    NSNumber *repeats = [[self failRepeats] objectForKey:key];
    if (repeats) {
        [[self failRepeats] setObject:@([repeats unsignedIntegerValue] + 1) forKey:key];
        return;
    }
    [[self failRepeats] setObject:@0 forKey:key];
    [self setTotalFailLines:[self totalFailLines] + 1];
    SKSTLog(@"FAIL %@ %@ %@ (sample #%lu)", [self scn], check, detail ?: @"", (unsigned long)[self sampleNumber]);
}

// Logs a line once per scenario and key (the per-scenario view-line cache is reset at each BEGIN).
- (void)noteOnce:(NSString *)line key:(NSString *)key {
    NSString *cacheKey = [@"note:" stringByAppendingString:key];
    if ([[[self lastViewLines] objectForKey:cacheKey] isEqualToString:line])
        return;
    [[self lastViewLines] setObject:line forKey:cacheKey];
    SKSTWrite(line);
}

- (void)reportFailRepeats {
    NSString *prefix = [[self scn] stringByAppendingString:@"|"];
    for (NSString *key in [[[self failRepeats] allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        if ([key hasPrefix:prefix] == NO)
            continue;
        NSUInteger repeats = [[[self failRepeats] objectForKey:key] unsignedIntegerValue];
        if (repeats > 0)
            SKSTLog(@"FAIL %@ %@ repeated %lu more times in this scenario", [self scn], [key substringFromIndex:[prefix length]], (unsigned long)repeats);
    }
}

- (void)check:(BOOL)ok name:(NSString *)name detail:(NSString *)detail {
    if (ok)
        [self pass:name detail:detail];
    else
        [self fail:name detail:detail];
}

#pragma mark Finding things

- (void)findWindowController {
    for (NSWindow *w in [NSApp windows]) {
        id controller = [w windowController];
        if ([controller isKindOfClass:[SKMainWindowController class]] && (w != [self secondWindow])) {
            [self setWindowController:controller];
            [self setWindow:w];
            return;
        }
    }
}

- (SKFindAskController *)askController {
    @try {
        id controller = [[self windowController] valueForKey:@"findAskController"];
        if ([controller isKindOfClass:[SKFindAskController class]])
            return controller;
    }
    @catch (id exception) {
        SKSTLog(@"WARN valueForKey:findAskController raised %@", SKSTOneLine([exception description], 300));
    }
    return nil;
}

static NSView *SKSTFindView(NSView *root, NSString *identifier) {
    if (root == nil)
        return nil;
    if ([[root identifier] isEqualToString:identifier])
        return root;
    for (NSView *subview in [root subviews]) {
        NSView *found = SKSTFindView(subview, identifier);
        if (found)
            return found;
    }
    return nil;
}

static id SKSTFindViewOfClass(NSView *root, Class aClass) {
    if (root == nil)
        return nil;
    if ([root isKindOfClass:aClass])
        return root;
    for (NSView *subview in [root subviews]) {
        id found = SKSTFindViewOfClass(subview, aClass);
        if (found)
            return found;
    }
    return nil;
}

- (NSView *)windowRootView {
    NSView *contentView = [[self window] contentView];
    return [contentView superview] ?: contentView;
}

// The bar's root: by identifier in the window, else the controller's view if it is in the window.
- (NSView *)barView {
    // fast path: the controller's view, if it is in the window (no walk over
    // the window's whole view tree, which includes the PDF view's)
    SKFindAskController *askController = [self askController];
    NSView *controllerView = [askController isViewLoaded] ? [askController view] : nil;
    if (controllerView && [controllerView window] == [self window] && [self window] && [[controllerView identifier] isEqualToString:SKSTBarID]) {
        if ([controllerView superview])
            [self setLastBarSuperview:[controllerView superview]];
        return controllerView;
    }
    NSView *bar = SKSTFindView([self windowRootView], SKSTBarID);
    if (bar == nil) {
        SKFindAskController *controller = [self askController];
        NSView *view = [controller isViewLoaded] ? [controller view] : nil;
        if ([view window] == [self window] && view != nil)
            bar = view;
    }
    if ([bar superview])
        [self setLastBarSuperview:[bar superview]];
    return bar;
}

- (NSView *)barSubview:(NSString *)identifier {
    NSView *bar = [self barView];
    NSView *view = SKSTFindView(bar, identifier);
    if (view == nil) {
        // not in the window: look in the controller's (possibly detached) view
        SKFindAskController *controller = [self askController];
        if ([controller isViewLoaded])
            view = SKSTFindView([controller view], identifier);
    }
    return view;
}

- (NSTextView *)answerTextView {
    NSView *view = [self barSubview:SKSTTextID];
    return [view isKindOfClass:[NSTextView class]] ? (NSTextView *)view : nil;
}

// Round 5: a one-segment ask/stop control (an NSSegmentedControl like the
// Find bar's previous/next), not a button any more.
- (NSControl *)askButton {
    NSView *view = [self barSubview:SKSTAskID];
    return [view isKindOfClass:[NSControl class]] ? (NSControl *)view : nil;
}

- (NSString *)askControlToolTip {
    NSControl *control = [self askButton];
    NSString *tip = nil;
    if ([control isKindOfClass:[NSSegmentedControl class]] && [(NSSegmentedControl *)control segmentCount] > 0)
        tip = [(NSSegmentedControl *)control toolTipForSegment:0];
    return tip ?: [control toolTip];
}

- (NSString *)askControlDescription {
    NSControl *control = [self askButton];
    if (control == nil)
        return @"no SKAskAskButton";
    NSInteger state = -1;
    @try {
        state = [[[self askSession] valueForKey:@"state"] integerValue];
    }
    @catch (id exception) {
    }
    return [NSString stringWithFormat:@"%@%@ tip=%@ enabled=%d session-state=%ld", [control className],
            [control isKindOfClass:[NSSegmentedControl class]] ? [NSString stringWithFormat:@"(%ld)", (long)[(NSSegmentedControl *)control segmentCount]] : @"",
            [self askControlToolTip] ?: @"-", [control isEnabled], (long)state];
}

// Presses the ask/stop control the way a click does: for a segmented control
// its segment 0 is the clicked one while the action is sent.
- (NSString *)pressAskControl {
    NSControl *control = [self askButton];
    if (control == nil)
        return @"no SKAskAskButton";
    if ([control isKindOfClass:[NSButton class]]) {
        [(NSButton *)control performClick:nil];
        return @"performClick:";
    }
    BOOL sent = NO;
    if ([control isKindOfClass:[NSSegmentedControl class]]) {
        NSSegmentedControl *segmented = (NSSegmentedControl *)control;
        [segmented setSelectedSegment:0];
        sent = [segmented sendAction:[segmented action] to:[segmented target]];
        // a momentary control shows no segment selected once the click is over
        if ([segmented trackingMode] == NSSegmentSwitchTrackingMomentary)
            [segmented setSelectedSegment:-1];
    } else {
        sent = [control sendAction:[control action] to:[control target]];
    }
    return sent ? @"segment 0 + action sent" : @"action NOT sent (no target/action?)";
}

// Stops an answer in flight with the control; Esc's -cancelOperation: if that did not.
- (void)stopAnswerInFlight:(NSString *)why {
    if ([self isBusy] == NO)
        return;
    NSString *how = [self pressAskControl];
    SKSTLog(@"INFO %@ %@: pressed the ask/stop control (%@); busy now %d", [self scn], why, how, [self isBusy]);
    if ([self isBusy]) {
        SKSTLog(@"WARN %@ still answering after the stop control; sending -cancelOperation:", [self scn]);
        [(NSResponder *)[self askController] cancelOperation:nil];
    }
}

- (NSString *)transcript {
    return [[[self answerTextView] textStorage] string] ?: @"";
}

- (PDFView *)pdfView {
    @try {
        return [[self windowController] pdfView];
    }
    @catch (id exception) {
        return nil;
    }
}

- (NSView *)pdfSplitView {
    NSView *view = [[self pdfView] superview];
    while (view && [view isKindOfClass:[NSSplitView class]] == NO)
        view = [view superview];
    return view;
}

- (NSScrollView *)pdfScrollView {
    return SKSTFindViewOfClass([self pdfView], [NSScrollView class]);
}

- (BOOL)barIsInWindow {
    NSView *bar = [self barView];
    return bar != nil && [bar window] == [self window] && [self window] != nil;
}

#pragma mark Geometry

// Frame in window coordinates, origin top-left of the window frame, y down.
- (NSRect)windowRectOfView:(NSView *)view {
    NSWindow *w = [self window];
    if (view == nil || w == nil || [view window] != w)
        return NSMakeRect(NAN, NAN, NAN, NAN);
    NSRect r = [view convertRect:[view bounds] toView:nil];
    CGFloat height = NSHeight([w frame]);
    return NSMakeRect(NSMinX(r), height - NSMaxY(r), NSWidth(r), NSHeight(r));
}

- (NSString *)lineForView:(NSView *)view name:(NSString *)name {
    if (view == nil)
        return [NSString stringWithFormat:@"%@ MISSING", name];
    if ([view window] != [self window])
        return [NSString stringWithFormat:@"%@ NOT-IN-WINDOW hidden=%d sv=%@", name, [view isHidden], [[view superview] className] ?: @"nil"];
    NSRect r = [self windowRectOfView:view];
    return [NSString stringWithFormat:@"%@ x=%.1f y=%.1f w=%.1f h=%.1f vis=%d a=%.2f cls=%@ sv=%@", name, NSMinX(r), NSMinY(r), NSWidth(r), NSHeight(r), [view isHiddenOrHasHiddenAncestor] ? 0 : 1, [view alphaValue], [view className], [[view superview] className] ?: @"nil"];
}

- (void)sampleTimerFired:(NSTimer *)timer {
    atomic_store(&SKSTHeartbeat, CFAbsoluteTimeGetCurrent());
    @try {
        [self watchForModalWindows];
        if ([self sampling] && [self window])
            [self takeSample];
    }
    @catch (id exception) {
        [self setExceptionCount:[self exceptionCount] + 1];
        SKSTLog(@"WARN sampler raised %@", SKSTOneLine([exception description], 400));
    }
}

- (void)watchForModalWindows {
    NSWindow *modal = [NSApp modalWindow];
    if (modal == nil) {
        [self setModalSince:0.0];
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if ([self modalSince] <= 0.0) {
        [self setModalSince:now];
        NSMutableArray *texts = [NSMutableArray array];
        [self collectTextIn:[modal contentView] into:texts];
        SKSTLog(@"WARN app-modal window appeared: class=%@ title=%@ text=%@", [modal className], SKSTOneLine([modal title], 100), SKSTOneLine([texts componentsJoinedByString:@" | "], 400));
    } else if (now - [self modalSince] > 2.0) {
        SKSTLog(@"WARN aborting app-modal window %@ after 2s", [modal className]);
        [self setModalSince:0.0];
        [NSApp abortModal];
    }
}

- (void)collectTextIn:(NSView *)view into:(NSMutableArray *)texts {
    if ([view isKindOfClass:[NSTextField class]] && [[(NSTextField *)view stringValue] length] > 0)
        [texts addObject:[(NSTextField *)view stringValue]];
    else if ([view isKindOfClass:[NSTextView class]] && [[(NSTextView *)view string] length] > 0)
        [texts addObject:[(NSTextView *)view string]];
    for (NSView *subview in [view subviews])
        [self collectTextIn:subview into:texts];
}

- (void)takeSample {
    NSWindow *w = [self window];
    [self setSampleNumber:[self sampleNumber] + 1];
    NSUInteger n = [self sampleNumber];
    NSString *tag = [NSString stringWithFormat:@"%@#%lu", [self scn], (unsigned long)n];

    NSView *bar = [self barView];
    NSView *strip = [self barSubview:SKSTStripID];
    NSView *area = [self barSubview:SKSTAreaID];
    NSTextView *textView = [self answerTextView];
    NSScrollView *answerScroll = [textView enclosingScrollView];
    NSView *field = [self barSubview:SKSTFieldID];
    NSView *ask = [self barSubview:SKSTAskID];
    NSView *done = [self barSubview:SKSTDoneID];
    NSView *superview = [bar superview] ?: [self lastBarSuperview];
    PDFView *pdf = [self pdfView];
    NSView *split = [self pdfSplitView];
    NSScrollView *pdfScroll = [self pdfScrollView];

    NSString *text = [[textView textStorage] string] ?: @"";
    if ([text length] != [self lastTextLength]) {
        [self setLastTextLength:[text length]];
        [self setLastTextChange:CFAbsoluteTimeGetCurrent()];
    }
    NSString *title = [self askControlToolTip] ?: @"?";
    NSEdgeInsets insets = pdfScroll ? [pdfScroll contentInsets] : NSEdgeInsetsMake(NAN, NAN, NAN, NAN);
    NSRect visible = [[answerScroll contentView] documentVisibleRect];
    NSRect wf = [w frame];
    NSRect barRect = [self windowRectOfView:bar], stripRect = [self windowRectOfView:strip], areaRect = [self windowRectOfView:area];
    // y and height (window top-left coordinates) of the bar root, strip and answer area
    NSString *body = [NSString stringWithFormat:@"txt=%lu btn=%@ busy=%d bar=%d wframe=%.0f,%.0f,%.0fx%.0f content=%.0fx%.0f barsuper=%.0fx%.0f key=%d barYH=%.1f,%.1f stripYH=%.1f,%.1f areaYH=%.1f,%.1f areaHidden=%d pdfInsetTop=%.1f auto=%d ascrollY=%.1f ascrollH=%.1f docH=%.1f",
            (unsigned long)[text length], SKSTOneLine(title, 20), [self isBusy], [self barIsInWindow],
            NSMinX(wf), NSMinY(wf), NSWidth(wf), NSHeight(wf), NSWidth([[w contentView] frame]), NSHeight([[w contentView] frame]),
            NSWidth([superview frame]), NSHeight([superview frame]), [w isKeyWindow],
            NSMinY(barRect), NSHeight(barRect), NSMinY(stripRect), NSHeight(stripRect), NSMinY(areaRect), NSHeight(areaRect), area ? [area isHiddenOrHasHiddenAncestor] : -1,
            insets.top, pdfScroll ? [pdfScroll automaticallyAdjustsContentInsets] : -1,
            NSMinY(visible), NSHeight(visible), NSHeight([textView frame])];
    // every sample while a question is being answered; otherwise only on a
    // change and once a second, to keep the log small
    if ([self streaming] || [body isEqualToString:[self lastSampleBody]] == NO || n % 10 == 1)
        SKSTLog(@"S %@ %@", tag, body);
    [self setLastSampleBody:body];

    NSDictionary *views = @{@"bar": SKSTOrNull(bar), @"strip": SKSTOrNull(strip), @"area": SKSTOrNull(area),
                            @"ascroll": SKSTOrNull(answerScroll), @"atext": SKSTOrNull(textView),
                            @"field": SKSTOrNull(field), @"ask": SKSTOrNull(ask), @"done": SKSTOrNull(done),
                            @"barsuper": SKSTOrNull(superview), @"pdf": SKSTOrNull(pdf),
                            @"pdfsplit": SKSTOrNull(split), @"pdfscroll": SKSTOrNull(pdfScroll),
                            @"spinner": SKSTOrNull([self barSubview:SKSTSpinnerID]), @"options": SKSTOrNull([self barSubview:SKSTOptionsID]),
                            @"status": SKSTOrNull([self barSubview:SKSTStatusLabelID])};
    for (NSString *name in @[@"bar", @"strip", @"area", @"ascroll", @"atext", @"field", @"ask", @"done", @"spinner", @"status", @"options", @"barsuper", @"pdf", @"pdfsplit", @"pdfscroll"]) {
        id view = [views objectForKey:name];
        if (view == [NSNull null] && ([name isEqualToString:@"spinner"] || [name isEqualToString:@"options"] || [name isEqualToString:@"status"]))
            continue; // optional controls: only logged when present
        NSString *line = [self lineForView:view == [NSNull null] ? nil : view name:name];
        if ([line isEqualToString:[[self lastViewLines] objectForKey:name]] == NO) {
            [[self lastViewLines] setObject:line forKey:name];
            SKSTLog(@"V %@ %@", tag, line);
        }
    }

    if ([self leakFragments])
        [self checkChatForPageMarkup:@"while streaming"];

    if ([self expectBar])
        [self checkBarInvariantsWithBar:bar strip:strip area:area field:field ask:ask done:done superview:superview pdf:pdf split:split];
}

- (BOOL)isInsideWindow:(NSRect)r {
    NSRect frame = [[self window] frame];
    if (SKSTIsNaN(r.origin.x))
        return NO;
    return NSMinX(r) >= -SKST_TOLERANCE && NSMinY(r) >= -SKST_TOLERANCE &&
           NSMaxX(r) <= NSWidth(frame) + SKST_TOLERANCE && NSMaxY(r) <= NSHeight(frame) + SKST_TOLERANCE;
}

- (void)checkBarInvariantsWithBar:(NSView *)bar strip:(NSView *)strip area:(NSView *)area field:(NSView *)field ask:(NSView *)ask done:(NSView *)done superview:(NSView *)superview pdf:(NSView *)pdf split:(NSView *)split {
    NSWindow *w = [self window];
    CGFloat windowHeight = NSHeight([w frame]);
    if (bar == nil || [bar window] != w) {
        [self fail:@"bar-in-window" detail:[NSString stringWithFormat:@"bar=%@ barWindow=%p", bar ? @"present" : @"MISSING", (__bridge void *)[bar window]]];
        return;
    }
    NSRect barRect = [self windowRectOfView:bar];
    NSRect stripRect = [self windowRectOfView:strip];
    if (SKSTIsNaN([self refBarTop]) == NO && fabs(NSMinY(barRect) - [self refBarTop]) > SKST_TOLERANCE)
        [self fail:@"bar-top-fixed" detail:[NSString stringWithFormat:@"bar top %.1f, reference %.1f (delta %.1f)", NSMinY(barRect), [self refBarTop], NSMinY(barRect) - [self refBarTop]]];
    if (strip == nil) {
        [self fail:@"strip-present" detail:@"no view with identifier SKAskStrip"];
    } else {
        if (SKSTIsNaN([self refStripTop]) == NO && fabs(NSMinY(stripRect) - [self refStripTop]) > SKST_TOLERANCE)
            [self fail:@"strip-top-fixed" detail:[NSString stringWithFormat:@"strip top %.1f, reference %.1f (delta %.1f)", NSMinY(stripRect), [self refStripTop], NSMinY(stripRect) - [self refStripTop]]];
        if (fabs(NSHeight(stripRect) - 36.0) > SKST_TOLERANCE)
            [self fail:@"strip-height-36" detail:[NSString stringWithFormat:@"strip height %.1f", NSHeight(stripRect)]];
        NSView *inner = [[strip subviews] lastObject];
        if (inner && NSEqualRects(NSIntegralRect([inner frame]), NSIntegralRect([strip bounds])) == NO)
            [self fail:@"strip-inner-content-view-fills-strip" detail:[NSString stringWithFormat:@"%@ frame %@, strip bounds %@", [inner className], NSStringFromRect([inner frame]), NSStringFromRect([strip bounds])]];
        if ([self isInsideWindow:stripRect] == NO || NSWidth(stripRect) < 1.0 || NSHeight(stripRect) < 1.0 || [strip isHiddenOrHasHiddenAncestor])
            [self fail:@"strip-visible-inside-window" detail:[NSString stringWithFormat:@"strip %@ hidden=%d window %.0fx%.0f", SKSTRectString(stripRect), [strip isHiddenOrHasHiddenAncestor], NSWidth([w frame]), windowHeight]];
    }
    NSDictionary *controls = @{@"field": SKSTOrNull(field), @"ask": SKSTOrNull(ask), @"done": SKSTOrNull(done)};
    for (NSString *name in @[@"field", @"ask", @"done"]) {
        id control = [controls objectForKey:name];
        if (control == [NSNull null]) {
            [self fail:[name stringByAppendingString:@"-present"] detail:@"missing"];
            continue;
        }
        NSRect r = [self windowRectOfView:control];
        // In a pane narrower than the strip's minimum the field slides out to
        // the left by design (like Skim's find bar): only Done must stay
        // fully inside the strip there.
        BOOL wideStrip = NSWidth(stripRect) >= SKST_MIN_STRIP_WIDTH;
        if ([self isInsideWindow:r] == NO || NSWidth(r) < 1.0 || NSHeight(r) < 1.0 || [(NSView *)control isHiddenOrHasHiddenAncestor])
            [self fail:[name stringByAppendingString:@"-visible-inside-window"] detail:[NSString stringWithFormat:@"%@ %@ hidden=%d", name, SKSTRectString(r), [(NSView *)control isHiddenOrHasHiddenAncestor]]];
        else if (strip && NSContainsRect(NSInsetRect(stripRect, -SKST_TOLERANCE, -SKST_TOLERANCE), r) == NO) {
            if (wideStrip || [name isEqualToString:@"done"])
                [self fail:[name stringByAppendingString:@"-inside-strip"] detail:[NSString stringWithFormat:@"%@ %@ strip %@", name, SKSTRectString(r), SKSTRectString(stripRect)]];
            else
                [self noteOnce:[NSString stringWithFormat:@"INFO %@ narrow strip (%.0f < %.0f): %@ %@ is not inside the strip %@ (by design)", [self scn], NSWidth(stripRect), SKST_MIN_STRIP_WIDTH, name, SKSTRectString(r), SKSTRectString(stripRect)] key:[name stringByAppendingString:@"-narrow"]];
        }
    }
    // no two visible controls of the strip overlap
    NSMutableArray *visibleNames = [NSMutableArray array];
    NSMutableArray *visibleRects = [NSMutableArray array];
    NSDictionary *allControls = @{@"field": SKSTOrNull(field), @"spinner": SKSTOrNull([self barSubview:SKSTSpinnerID]), @"ask": SKSTOrNull(ask), @"options": SKSTOrNull([self barSubview:SKSTOptionsID]), @"done": SKSTOrNull(done)};
    for (NSString *name in @[@"field", @"spinner", @"ask", @"options", @"done"]) {
        id control = [allControls objectForKey:name];
        if (control == [NSNull null] || [(NSView *)control window] != w || [(NSView *)control isHiddenOrHasHiddenAncestor])
            continue;
        NSRect r = [self windowRectOfView:control];
        if (NSWidth(r) < 1.0 || NSHeight(r) < 1.0)
            continue;
        for (NSUInteger i = 0; i < [visibleRects count]; i++) {
            NSRect other = [[visibleRects objectAtIndex:i] rectValue];
            NSRect overlap = NSIntersectionRect(NSInsetRect(r, SKST_TOLERANCE, SKST_TOLERANCE), NSInsetRect(other, SKST_TOLERANCE, SKST_TOLERANCE));
            if (NSWidth(overlap) > 0.0 && NSHeight(overlap) > 0.0)
                [self fail:@"strip-controls-do-not-overlap" detail:[NSString stringWithFormat:@"%@ %@ overlaps %@ %@", name, SKSTRectString(r), [visibleNames objectAtIndex:i], SKSTRectString(other)]];
        }
        [visibleNames addObject:name];
        [visibleRects addObject:[NSValue valueWithRect:r]];
    }
    if (area && [area window] == w && [area isHiddenOrHasHiddenAncestor] == NO) {
        NSRect areaRect = [self windowRectOfView:area];
        if (NSHeight(areaRect) > SKST_TOLERANCE) {
            if (strip && fabs(NSMinY(areaRect) - NSMaxY(stripRect)) > SKST_TOLERANCE)
                [self fail:@"answer-top-equals-strip-bottom" detail:[NSString stringWithFormat:@"answer top %.1f, strip bottom %.1f (delta %.1f)", NSMinY(areaRect), NSMaxY(stripRect), NSMinY(areaRect) - NSMaxY(stripRect)]];
            if (NSMaxY(areaRect) > windowHeight + SKST_TOLERANCE || NSMinX(areaRect) < -SKST_TOLERANCE || NSMaxX(areaRect) > NSWidth([w frame]) + SKST_TOLERANCE)
                [self fail:@"answer-inside-window" detail:[NSString stringWithFormat:@"answer %@ window height %.1f", SKSTRectString(areaRect), windowHeight]];
            // round 7: no fraction ceiling any more; the panel stays inside
            // the area under the strip (its superview), never past its bottom
            NSRect superRect = superview ? [self windowRectOfView:superview] : [self windowRectOfView:[w contentView]];
            if (NSMaxY(areaRect) > NSMaxY(superRect) - SKST_ANSWER_BOTTOM_RESERVE + 1.0)
                [self fail:@"answer-panel-inside-area-under-strip" detail:[NSString stringWithFormat:@"answer %@ ends at %.1f, the area under the strip at %.1f (%.0f pt kept for the shadow)", SKSTRectString(areaRect), NSMaxY(areaRect), NSMaxY(superRect), SKST_ANSWER_BOTTOM_RESERVE]];
        }
        if ([self streaming]) {
            // Asking replaces a failed attempt or note and swaps the status
            // line for the answer, so the panel may shrink before the answer
            // text arrives: heights are compared only once it grows.
            NSUInteger length = [[self transcript] length];
            // Round 6: a progress note written before a tool call is taken
            // back out of the answer, so the text (and the panel) may get
            // shorter mid-answer; heights are compared again once it grows.
            if (length < [self lastStreamLength] && [self answerGrowing]) {
                SKSTLog(@"INFO %@ the answer text got shorter while streaming (%lu -> %lu characters): a note taken back; answer heights are compared again once it grows", [self scn], (unsigned long)[self lastStreamLength], (unsigned long)length);
                [self setAnswerGrowing:NO];
                [self setMinLengthSinceAsk:length];
                [self setStreamAreaHeight:NAN];
            }
            [self setLastStreamLength:length];
            if (length < [self minLengthSinceAsk])
                [self setMinLengthSinceAsk:length];
            if ([self answerGrowing] == NO && length > [self minLengthSinceAsk] + 20)
                [self setAnswerGrowing:YES];
            if (NSHeight(areaRect) > SKST_TOLERANCE) {
                if (SKSTIsNaN([self streamAreaTop]))
                    [self setStreamAreaTop:NSMinY(areaRect)];
                else if (fabs(NSMinY(areaRect) - [self streamAreaTop]) > SKST_TOLERANCE)
                    [self fail:@"answer-top-fixed-while-streaming" detail:[NSString stringWithFormat:@"answer top %.1f, was %.1f", NSMinY(areaRect), [self streamAreaTop]]];
            }
            // A status line ("Thinking...") replaced by the first answer text
            // may legitimately shrink the panel by a line: only more is a FAIL.
            if ([self answerGrowing] && SKSTIsNaN([self streamAreaHeight]) == NO && NSHeight(areaRect) < [self streamAreaHeight] - 24.0)
                [self fail:@"answer-height-never-decreases-while-streaming" detail:[NSString stringWithFormat:@"answer height %.1f after %.1f", NSHeight(areaRect), [self streamAreaHeight]]];
            else if ([self answerGrowing] && SKSTIsNaN([self streamAreaHeight]) == NO && NSHeight(areaRect) < [self streamAreaHeight] - SKST_TOLERANCE)
                SKSTLog(@"INFO %@ answer area shrank by %.1f while streaming (%.1f -> %.1f; tolerated up to 24)", [self scn], [self streamAreaHeight] - NSHeight(areaRect), [self streamAreaHeight], NSHeight(areaRect));
            if ([self answerGrowing])
                [self setStreamAreaHeight:NSHeight(areaRect)];
        }
    } else if ([self streaming] && SKSTIsNaN([self streamAreaHeight]) == NO && [self streamAreaHeight] > SKST_TOLERANCE && [self sessionPagesOnly] == NO) {
        // (round 11: entering Pages Only while a question streams hides the panel on purpose)
        [self fail:@"answer-area-vanished-while-streaming" detail:[NSString stringWithFormat:@"area %@ (was %.1f high)", area ? ([area window] ? @"hidden" : @"not in window") : @"missing", [self streamAreaHeight]]];
    }
    if ([self streaming]) {
        if (NSEqualRects([w frame], [self streamWindowFrame]) == NO)
            [self fail:@"window-frame-unchanged-while-streaming" detail:[NSString stringWithFormat:@"window %@, was %@ when the question was asked", NSStringFromRect([w frame]), NSStringFromRect([self streamWindowFrame])]];
        if (superview && NSEqualSizes([superview frame].size, [self streamSuperviewSize]) == NO)
            [self fail:@"bar-superview-size-unchanged-while-streaming" detail:[NSString stringWithFormat:@"%@ size %@, was %@", [superview className], NSStringFromSize([superview frame].size), NSStringFromSize([self streamSuperviewSize])]];
        NSRect pdfRect = [self windowRectOfView:pdf];
        NSRect splitRect = [self windowRectOfView:split];
        if (SKSTIsNaN([self streamPDFTop]) == NO && fabs(NSMinY(pdfRect) - [self streamPDFTop]) > SKST_TOLERANCE)
            [self fail:@"pdf-top-fixed-while-streaming" detail:[NSString stringWithFormat:@"pdf view top %.1f, was %.1f", NSMinY(pdfRect), [self streamPDFTop]]];
        if (SKSTIsNaN([self streamSplitTop]) == NO && fabs(NSMinY(splitRect) - [self streamSplitTop]) > SKST_TOLERANCE)
            [self fail:@"pdf-split-top-fixed-while-streaming" detail:[NSString stringWithFormat:@"pdf split view top %.1f, was %.1f", NSMinY(splitRect), [self streamSplitTop]]];
    }
}

- (void)logAnswerAreaConstraints {
    NSView *area = [self barSubview:SKSTAreaID];
    if ([area window] == nil) {
        SKSTLog(@"C %@ [end] answer area not in a window", [self scn]);
        return;
    }
    SKSTLog(@"C %@ [end] answer area hidden=%d ambiguous=%d frame=%@", [self scn], [area isHidden], [area hasAmbiguousLayout], SKSTRectString([self windowRectOfView:area]));
    for (NSLayoutConstraint *constraint in [area constraintsAffectingLayoutForOrientation:NSLayoutConstraintOrientationVertical])
        SKSTLog(@"C %@ [end] area vertical: %@ priority=%.0f", [self scn], SKSTOneLine([constraint description], 300), [constraint priority]);
    [self checkAmbiguity];
}

// Ambiguous layout, told apart:
// - ambiguous only before a forced layout pass: transient (layout was dirty),
//   an INFO line;
// - still ambiguous after it, in a view the Find bar does not have (the
//   container, the answer area, the handle): a FAIL;
// - still ambiguous after it, inside the strip (loaded from the Find nib):
//   compared with Find's strip at the same window size (a baseline the
//   scenario records with -recordFindAmbiguity:); views Find has ambiguous
//   too are "same as Find" (INFO), others FAIL. Without a baseline at that
//   size the scenario's end fails it, saying so.
- (NSString *)windowSizeKey {
    NSSize size = [[[self window] contentView] bounds].size;
    return [NSString stringWithFormat:@"%.0fx%.0f", size.width, size.height];
}

- (NSArray<NSView *> *)ambiguousViewsIn:(NSView *)root {
    NSMutableArray *result = [NSMutableArray array];
    NSMutableArray *queue = root ? [NSMutableArray arrayWithObject:root] : [NSMutableArray array];
    while ([queue count] > 0) {
        NSView *view = [queue objectAtIndex:0];
        [queue removeObjectAtIndex:0];
        // AppKit's own views inside a field that has the keyboard (the insertion
        // point, its overlay, the field editor and what it holds): not our layout
        NSString *name = NSStringFromClass([view class]);
        if ([name isEqualToString:@"NSTextInsertionIndicator"] || [name isEqualToString:@"NSTextIndicatorOverlay"] || ([view isKindOfClass:[NSTextView class]] && [(NSTextView *)view isFieldEditor]))
            continue;
        if ([view hasAmbiguousLayout])
            [result addObject:view];
        [queue addObjectsFromArray:[view subviews]];
    }
    return result;
}

// class path from `root` down to `view` (root's class first); nil if view is not under root
- (NSString *)pathOfView:(NSView *)view under:(NSView *)root {
    NSMutableArray *names = [NSMutableArray array];
    for (NSView *v = view; v; v = [v superview]) {
        [names insertObject:[v className] atIndex:0];
        if (v == root)
            return [names componentsJoinedByString:@"/"];
    }
    return nil;
}

// path below a strip, without the strip's own class (Ask's strip and Find's
// may be different classes): "(strip)" for the strip itself
- (NSString *)stripRelativePathOfView:(NSView *)view strip:(NSView *)strip {
    NSString *path = [self pathOfView:view under:strip];
    if (path == nil)
        return nil;
    NSRange slash = [path rangeOfString:@"/"];
    return slash.location == NSNotFound ? @"(strip)" : [path substringFromIndex:NSMaxRange(slash)];
}

- (NSString *)describeAmbiguousViews:(NSArray<NSView *> *)views under:(NSView *)root {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSView *view in views)
        [parts addObject:[NSString stringWithFormat:@"%@ id=%@ %@", [self pathOfView:view under:root] ?: [view className], [view identifier] ?: @"-", SKSTRectString([self windowRectOfView:view])]];
    return [parts componentsJoinedByString:@"; "];
}

- (void)logConstraintsOfAmbiguousView:(NSView *)view label:(NSString *)label {
    NSString *key = [NSString stringWithFormat:@"ambiguous-constraints|%@|%@", label, [self windowSizeKey]];
    if ([[self lastViewLines] objectForKey:key])
        return;
    [[self lastViewLines] setObject:@"logged" forKey:key];
    SKSTLog(@"AMBIG %@ constraints of %@ (%@ id=%@, frame %@), window %@:", [self scn], label, [view className], [view identifier] ?: @"-", SKSTRectString([self windowRectOfView:view]), [self windowSizeKey]);
    for (NSLayoutConstraint *c in [view constraintsAffectingLayoutForOrientation:NSLayoutConstraintOrientationHorizontal])
        SKSTLog(@"AMBIG %@   horizontal: %@ priority=%.0f", [self scn], SKSTOneLine([c description], 300), [c priority]);
    for (NSLayoutConstraint *c in [view constraintsAffectingLayoutForOrientation:NSLayoutConstraintOrientationVertical])
        SKSTLog(@"AMBIG %@   vertical: %@ priority=%.0f", [self scn], SKSTOneLine([c description], 300), [c priority]);
}

// The views above and beside the bar whose layout decides the bar
// container's frame: the bar's ancestors (centerContentView, the split view
// item wrappers, the main split view), the PDF view and its ancestors, and
// the left pane's view and its ancestors; each once, nearest the bar first.
- (NSArray<NSView *> *)layoutAncestorsOfBar:(NSView *)bar {
    NSMutableOrderedSet *views = [NSMutableOrderedSet orderedSet];
    NSView *top = [[self window] contentView];
    NSView *leftPane = nil;
    @try {
        id controller = [[self windowController] valueForKey:@"leftSideController"];
        leftPane = [controller isKindOfClass:[NSViewController class]] && [controller isViewLoaded] ? [controller view] : nil;
    }
    @catch (id exception) {
    }
    for (NSView *start in @[[bar superview] ?: (id)[NSNull null], [self pdfView] ?: (id)[NSNull null], leftPane ?: (id)[NSNull null]]) {
        if ((id)start == [NSNull null])
            continue;
        for (NSView *v = start; v; v = [v superview]) {
            [views addObject:v];
            if (v == top)
                break;
        }
    }
    return [views array];
}

- (NSString *)describeLayoutAncestors:(NSArray<NSView *> *)ancestors {
    NSMutableArray *parts = [NSMutableArray array];
    for (NSView *v in ancestors)
        [parts addObject:[NSString stringWithFormat:@"%@%@%@=%d %@", [v className], [v identifier] ? @" id=" : @"", [v identifier] ?: @"", [v hasAmbiguousLayout], SKSTRectString([self windowRectOfView:v])]];
    return [parts componentsJoinedByString:@"; "];
}

- (void)logAutolayoutTraceOnce {
    if ([self autolayoutTraceLogged])
        return;
    [self setAutolayoutTraceLogged:YES];
    NSView *root = [[[self window] contentView] superview];
    SEL selector = NSSelectorFromString(@"_autolayoutTrace");
    if (root == nil || [root respondsToSelector:selector] == NO) {
        SKSTLog(@"AMBIG %@ no _autolayoutTrace available", [self scn]);
        return;
    }
    NSString *(*trace)(id, SEL) = (NSString *(*)(id, SEL))[root methodForSelector:selector];
    NSString *text = trace ? trace(root, selector) : nil;
    NSUInteger count = 0;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line length] == 0)
            continue;
        if (++count > 120) {
            SKSTLog(@"AMBIG %@ trace: (cut after 120 lines)", [self scn]);
            break;
        }
        SKSTLog(@"AMBIG %@ trace: %@", [self scn], SKSTOneLine(line, 300));
    }
}

- (void)checkAmbiguity {
    NSView *bar = [self barView];
    if (bar == nil || [bar window] == nil)
        return;
    NSArray *before = [self ambiguousViewsIn:bar];
    if ([before count] == 0)
        return;
    NSArray *ancestors = [self layoutAncestorsOfBar:bar];
    NSString *ancestorsBefore = [self describeLayoutAncestors:ancestors];
    [[self window] layoutIfNeeded];
    NSArray *after = [self ambiguousViewsIn:bar];
    NSString *ancestorsAfter = [self describeLayoutAncestors:ancestors];
    NSString *ancestorKey = [NSString stringWithFormat:@"ambiguity-ancestors|%lu|%lu|%@|%@", (unsigned long)[before count], (unsigned long)[after count], ancestorsBefore, ancestorsAfter];
    [self noteOnce:[NSString stringWithFormat:@"AMBIG %@ bar ambiguous: %lu view(s) before, %lu after [window layoutIfNeeded]; window %@; hasAmbiguousLayout of the views above the bar BEFORE: %@ || AFTER: %@", [self scn], (unsigned long)[before count], (unsigned long)[after count], [self windowSizeKey], ancestorsBefore, ancestorsAfter] key:ancestorKey];
    NSView *topmost = nil;
    for (NSView *v in ancestors) {
        if ([v hasAmbiguousLayout] && (topmost == nil || [topmost isDescendantOf:v]))
            topmost = v;
    }
    if (topmost) {
        // the bar's views read ambiguous because something above it is: a
        // finding about the window's split views, not about the bar
        [self logConstraintsOfAmbiguousView:topmost label:@"the topmost ambiguous view above the bar"];
        [self logAutolayoutTraceOnce];
        [self fail:@"no-ambiguous-layout-above-bar" detail:[NSString stringWithFormat:@"after [window layoutIfNeeded], window %@: topmost ambiguous %@ id=%@ %@; bar views ambiguous: %lu", [self windowSizeKey], [topmost className], [topmost identifier] ?: @"-", SKSTRectString([self windowRectOfView:topmost]), (unsigned long)[after count]]];
        return;
    }
    if ([after count] == 0) {
        [self noteOnce:[NSString stringWithFormat:@"INFO %@ transient: layout was dirty; ambiguous before a forced layout pass, none after: %@", [self scn], [self describeAmbiguousViews:before under:bar]] key:[@"transient-ambiguity|" stringByAppendingString:[self describeAmbiguousViews:before under:bar]]];
        return;
    }
    NSView *strip = [self barSubview:SKSTStripID];
    NSMutableArray *outside = [NSMutableArray array];
    NSMutableArray *inside = [NSMutableArray array];
    for (NSView *view in after) {
        if (strip && (view == strip || [view isDescendantOf:strip]))
            [inside addObject:view];
        else
            [outside addObject:view];
    }
    if ([outside count] > 0) {
        [self logConstraintsOfAmbiguousView:[outside firstObject] label:@"the first ambiguous view outside the strip"];
        [self logAutolayoutTraceOnce];
        [self fail:@"no-ambiguous-layout" detail:[NSString stringWithFormat:@"after a forced layout pass, in views the Find bar does not have (window %@): %@", [self windowSizeKey], [self describeAmbiguousViews:outside under:bar]]];
    }
    if ([inside count] > 0) {
        [self logConstraintsOfAmbiguousView:[inside firstObject] label:@"the first ambiguous view in the Ask strip"];
        if ([self pendingStripAmbiguity] == nil)
            [self setPendingStripAmbiguity:[NSMutableDictionary dictionary]];
        NSString *size = [self windowSizeKey];
        NSMutableOrderedSet *pending = [[self pendingStripAmbiguity] objectForKey:size];
        if (pending == nil) {
            pending = [NSMutableOrderedSet orderedSet];
            [[self pendingStripAmbiguity] setObject:pending forKey:size];
        }
        for (NSView *view in inside) {
            NSString *path = [self stripRelativePathOfView:view strip:strip];
            if (path && [pending containsObject:path] == NO) {
                [pending addObject:path];
                SKSTLog(@"AMBIG %@ Ask strip view ambiguous after a forced layout pass, window %@: %@ id=%@ %@ (compared with Find at this size)", [self scn], size, path, [view identifier] ?: @"-", SKSTRectString([self windowRectOfView:view]));
            }
        }
        if ([[self findAmbiguityBySize] objectForKey:size])
            [self resolveStripAmbiguity:NO];
    }
}

// Find's bar at the current window size: which of its views are ambiguous
// after a forced layout pass. Call while the Find bar is shown.
- (void)recordFindAmbiguity:(NSString *)moment {
    NSViewController *controller = [self findController];
    NSView *root = [controller isKindOfClass:[NSViewController class]] && [controller isViewLoaded] ? [controller view] : nil;
    NSView *strip = [self findStrip];
    if (root == nil || [root window] == nil || strip == nil) {
        SKSTLog(@"WARN %@ no Find bar in the window to record its ambiguity (%@)", [self scn], moment);
        return;
    }
    [[self window] layoutIfNeeded];
    NSArray *views = [self ambiguousViewsIn:root];
    NSMutableArray *paths = [NSMutableArray array];
    for (NSView *view in views)
        [paths addObject:[self stripRelativePathOfView:view strip:strip] ?: [@"outside-strip:" stringByAppendingString:[self pathOfView:view under:root] ?: [view className]]];
    if ([self findAmbiguityBySize] == nil)
        [self setFindAmbiguityBySize:[NSMutableDictionary dictionary]];
    [[self findAmbiguityBySize] setObject:paths forKey:[self windowSizeKey]];
    SKSTLog(@"AMBIG %@ Find baseline (%@), window %@, strip %@: %@", [self scn], moment, [self windowSizeKey], SKSTRectString([self windowRectOfView:strip]), [views count] ? [self describeAmbiguousViews:views under:strip] : @"no ambiguous view after a forced layout pass");
    if ([views count] > 0)
        [self logConstraintsOfAmbiguousView:[views firstObject] label:@"the first ambiguous view of the Find bar"];
}

// Compares the Ask strip's ambiguous views with Find's at the same size.
// atEnd: sizes with no Find baseline fail now.
- (void)resolveStripAmbiguity:(BOOL)atEnd {
    for (NSString *size in [[[self pendingStripAmbiguity] allKeys] copy]) {
        NSOrderedSet *pending = [[self pendingStripAmbiguity] objectForKey:size];
        NSArray *find = [[self findAmbiguityBySize] objectForKey:size];
        if (find == nil) {
            if (atEnd)
                [self fail:@"no-ambiguous-layout" detail:[NSString stringWithFormat:@"Ask strip ambiguous after a forced layout pass at window %@ and no Find baseline at that size: %@", size, [[pending array] componentsJoinedByString:@"; "]]];
            if (atEnd)
                [[self pendingStripAmbiguity] removeObjectForKey:size];
            continue;
        }
        NSMutableArray *same = [NSMutableArray array];
        NSMutableArray *onlyAsk = [NSMutableArray array];
        for (NSString *path in pending)
            [([find containsObject:path] ? same : onlyAsk) addObject:path];
        if ([same count] > 0)
            SKSTLog(@"INFO %@ ambiguous layout same as Find at window %@: %@ (Find's strip has these ambiguous too)", [self scn], size, [same componentsJoinedByString:@"; "]);
        if ([onlyAsk count] > 0)
            [self fail:@"no-ambiguous-layout" detail:[NSString stringWithFormat:@"Ask strip ambiguous where Find's is not, window %@: %@; Find's ambiguous views there: %@", size, [onlyAsk componentsJoinedByString:@"; "], [find count] ? [find componentsJoinedByString:@"; "] : @"none"]];
        [[self pendingStripAmbiguity] removeObjectForKey:size];
    }
}

+ (NSArray<SKSTStep> *)findAmbiguityBaseline:(NSString *)moment {
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObject:[SKAskSelfTest action:[@"show the Find bar for its layout baseline " stringByAppendingString:moment] run:^(SKAskSelfTest *t) {
        [t setExpectBar:NO];
        [[t windowController] showFindBar];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"ask bar replaced by the find bar" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"Find's ambiguity" run:^(SKAskSelfTest *t) {
        [t recordFindAmbiguity:moment];
        [t resolveStripAmbiguity:NO];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:[NSString stringWithFormat:@"(after the Find baseline %@)", moment]]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"Ask bar back at the same size" run:^(SKAskSelfTest *t) { [t checkAmbiguity]; }]];
    return steps;
}

#pragma mark Reference points

- (void)markReference {
    NSView *bar = [self barView];
    NSView *strip = [self barSubview:SKSTStripID];
    [self setRefBarTop:[bar window] ? NSMinY([self windowRectOfView:bar]) : NAN];
    [self setRefStripTop:[strip window] ? NSMinY([self windowRectOfView:strip]) : NAN];
    SKSTLog(@"INFO %@ reference: bar top %.1f, strip top %.1f", [self scn], [self refBarTop], [self refStripTop]);
}

- (void)captureClosedBaseline {
    NSView *split = [self pdfSplitView];
    NSScrollView *pdfScroll = [self pdfScrollView];
    [self setBaselineSplitFrame:[self windowRectOfView:split]];
    [self setBaselinePDFFrame:[self windowRectOfView:[self pdfView]]];
    [self setBaselineInsetTop:pdfScroll ? [pdfScroll contentInsets].top : NAN];
    [self setHasBaseline:YES];
    SKSTLog(@"INFO %@ closed baseline: pdfsplit %@ pdf %@ pdfInsetTop %.1f", [self scn], SKSTRectString([self baselineSplitFrame]), SKSTRectString([self baselinePDFFrame]), [self baselineInsetTop]);
}

- (void)checkClosedState {
    BOOL barGone = [self barIsInWindow] == NO;
    [self check:barGone name:@"bar-removed-after-close" detail:barGone ? @"bar root is out of the window" : [NSString stringWithFormat:@"bar still in window at %@", SKSTRectString([self windowRectOfView:[self barView]])]];
    if ([self hasBaseline] == NO)
        return;
    NSRect split = [self windowRectOfView:[self pdfSplitView]];
    NSRect pdf = [self windowRectOfView:[self pdfView]];
    NSScrollView *pdfScroll = [self pdfScrollView];
    CGFloat insetTop = pdfScroll ? [pdfScroll contentInsets].top : NAN;
    BOOL splitOK = fabs(NSMinY(split) - NSMinY([self baselineSplitFrame])) <= SKST_TOLERANCE && fabs(NSHeight(split) - NSHeight([self baselineSplitFrame])) <= SKST_TOLERANCE;
    BOOL pdfOK = fabs(NSMinY(pdf) - NSMinY([self baselinePDFFrame])) <= SKST_TOLERANCE && fabs(NSHeight(pdf) - NSHeight([self baselinePDFFrame])) <= SKST_TOLERANCE;
    BOOL insetOK = (SKSTIsNaN(insetTop) && SKSTIsNaN([self baselineInsetTop])) || fabs(insetTop - [self baselineInsetTop]) <= SKST_TOLERANCE;
    [self check:splitOK name:@"pdf-split-restored-after-close" detail:[NSString stringWithFormat:@"now %@ baseline %@", SKSTRectString(split), SKSTRectString([self baselineSplitFrame])]];
    [self check:pdfOK name:@"pdf-view-restored-after-close" detail:[NSString stringWithFormat:@"now %@ baseline %@", SKSTRectString(pdf), SKSTRectString([self baselinePDFFrame])]];
    [self check:insetOK name:@"pdf-inset-restored-after-close" detail:[NSString stringWithFormat:@"now %.1f baseline %.1f", insetTop, [self baselineInsetTop]]];
}

#pragma mark Logging helpers

- (void)logWindows {
    for (NSWindow *w in [NSApp windows]) {
        SKSTLog(@"WIN class=%@ controller=%@ title=%@ visible=%d key=%d main=%d frame=%@ number=%ld occlusionVisible=%d styleMask=0x%lx fullSizeContent=%d",
                [w className], [[w windowController] className] ?: @"-", SKSTOneLine([w title], 80), [w isVisible], [w isKeyWindow], [w isMainWindow],
                NSStringFromRect([w frame]), (long)[w windowNumber], ([w occlusionState] & NSWindowOcclusionStateVisible) != 0,
                (unsigned long)[w styleMask], ([w styleMask] & NSWindowStyleMaskFullSizeContentView) != 0);
    }
}

- (void)dumpBarTree:(NSString *)moment {
    NSView *bar = [self barView];
    SKFindAskController *controller = [self askController];
    if (bar == nil && [controller isViewLoaded])
        bar = [controller view];
    if (bar == nil) {
        SKSTLog(@"D %@ [%@] no bar view to dump", [self scn], moment);
        return;
    }
    SKSTLog(@"D %@ [%@] bar subtree (frame=in superview coords; wtl=window top-left coords) inWindow=%d superview=%@ superviewFrame=%@", [self scn], moment, [bar window] == [self window], [[bar superview] className], NSStringFromRect([[bar superview] frame]));
    NSMutableArray *zeroSized = [NSMutableArray array];
    NSMutableArray *offWindow = [NSMutableArray array];
    [self dumpView:bar depth:0 zeroSized:zeroSized offWindow:offWindow];
    SKSTLog(@"D %@ [%@] visible views with zero size: %@", [self scn], moment, [zeroSized count] ? [zeroSized componentsJoinedByString:@", "] : @"none");
    SKSTLog(@"D %@ [%@] visible views outside the window: %@", [self scn], moment, [offWindow count] ? [offWindow componentsJoinedByString:@", "] : @"none");
    NSDictionary *named = @{@"bar": bar, @"strip": SKSTOrNull([self barSubview:SKSTStripID]), @"area": SKSTOrNull([self barSubview:SKSTAreaID])};
    for (NSString *name in @[@"bar", @"strip", @"area"]) {
        id view = [named objectForKey:name];
        if (view == [NSNull null] || [(NSView *)view window] == nil)
            continue;
        for (NSLayoutConstraint *constraint in [(NSView *)view constraintsAffectingLayoutForOrientation:NSLayoutConstraintOrientationVertical])
            SKSTLog(@"C %@ [%@] %@ vertical: %@ priority=%.0f", [self scn], moment, name, SKSTOneLine([constraint description], 300), [constraint priority]);
    }
    [self checkAmbiguity];
}

- (void)dumpView:(NSView *)view depth:(NSUInteger)depth zeroSized:(NSMutableArray *)zeroSized offWindow:(NSMutableArray *)offWindow {
    if (depth > 40)
        return;
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    NSRect wtl = [self windowRectOfView:view];
    BOOL visible = [view isHiddenOrHasHiddenAncestor] == NO && [view window] != nil;
    NSString *name = [NSString stringWithFormat:@"%@(%@)", [view className], [view identifier] ?: @"-"];
    SKSTLog(@"D %@ %@%@ frame=%@ wtl=%@ hidden=%d tamic=%d amb=%d flipped=%d layer=%d alpha=%.2f autoresizing=%lu",
            [self scn], indent, name, NSStringFromRect([view frame]), SKSTRectString(wtl), [view isHidden],
            [view translatesAutoresizingMaskIntoConstraints], [view hasAmbiguousLayout], [view isFlipped], [view wantsLayer], [view alphaValue],
            (unsigned long)[view autoresizingMask]);
    if (visible && (NSWidth([view frame]) < 0.5 || NSHeight([view frame]) < 0.5))
        [zeroSized addObject:name];
    if (visible && SKSTIsNaN(wtl.origin.x) == NO && NSIntersectsRect(wtl, NSMakeRect(0.0, 0.0, NSWidth([[self window] frame]), NSHeight([[self window] frame]))) == NO && NSWidth(wtl) > 0.0 && NSHeight(wtl) > 0.0)
        [offWindow addObject:name];
    // the text view's own subviews are not interesting
    if ([view isKindOfClass:[NSTextView class]])
        return;
    for (NSView *subview in [view subviews])
        [self dumpView:subview depth:depth + 1 zeroSized:zeroSized offWindow:offWindow];
}

- (void)logTranscript:(NSString *)moment {
    NSString *text = [self transcript];
    SKSTLog(@"TEXT %@ [%@] length=%lu", [self scn], moment, (unsigned long)[text length]);
    SKSTLog(@"TEXT %@ [%@] head=%@", [self scn], moment, SKSTOneLine(text, 200));
    SKSTLog(@"TEXT %@ [%@] tail=%@", [self scn], moment, SKSTTail(text, 200));
}

#pragma mark Snapshots

- (void)snapshot:(NSString *)name {
    if ([self snapshotCount] >= SKST_MAX_SNAPSHOTS) {
        SKSTLog(@"INFO snapshot %@ skipped (limit %d reached)", name, SKST_MAX_SNAPSHOTS);
        return;
    }
    NSWindow *w = [self window];
    // The frame view (content view's superview) includes the title bar. Views
    // drawn by the window server (NSVisualEffectView blur) may come out as a
    // flat colour: cacheDisplayInRect: redraws the views, it does not read
    // the screen.
    NSView *view = [self windowRootView];
    NSRect bounds = [view bounds];
    if (view == nil || NSIsEmptyRect(bounds)) {
        SKSTLog(@"WARN snapshot %@: no view to draw", name);
        return;
    }
    NSBitmapImageRep *rep = nil;
    @try {
        rep = [view bitmapImageRepForCachingDisplayInRect:bounds];
        [view cacheDisplayInRect:bounds toBitmapImageRep:rep];
    }
    @catch (id exception) {
        SKSTLog(@"WARN snapshot %@ of the frame view raised %@; trying the content view", name, SKSTOneLine([exception description], 300));
        view = [w contentView];
        bounds = [view bounds];
        rep = [view bitmapImageRepForCachingDisplayInRect:bounds];
        [view cacheDisplayInRect:bounds toBitmapImageRep:rep];
    }
    if (rep == nil) {
        SKSTLog(@"WARN snapshot %@: could not render", name);
        return;
    }
    CGFloat scale = MIN(1.0, SKST_SNAPSHOT_WIDTH / NSWidth(bounds));
    NSInteger width = (NSInteger)round(NSWidth(bounds) * scale), height = (NSInteger)round(NSHeight(bounds) * scale);
    NSBitmapImageRep *small = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext *context = small ? [NSGraphicsContext graphicsContextWithBitmapImageRep:small] : nil;
    if (context == nil) {
        SKSTLog(@"WARN snapshot %@: no bitmap context", name);
        return;
    }
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:context];
    [context setImageInterpolation:NSImageInterpolationHigh];
    [[NSColor whiteColor] setFill];
    NSRect target = NSMakeRect(0.0, 0.0, (CGFloat)width, (CGFloat)height);
    NSRectFill(target);
    [rep drawInRect:target fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0 respectFlipped:NO hints:nil];
    [NSGraphicsContext restoreGraphicsState];
    NSData *data = [small representationUsingType:NSBitmapImageFileTypeJPEG properties:@{NSImageCompressionFactor: @0.5}];
    [self setSnapshotCount:[self snapshotCount] + 1];
    NSString *file = [NSString stringWithFormat:@"%02lu-%@.jpg", (unsigned long)[self snapshotCount], name];
    NSString *path = [[self outputDirectory] stringByAppendingPathComponent:file];
    BOOL written = [data writeToFile:path atomically:YES];
    SKSTLog(@"SNAPSHOT %@ file=%@ written=%d bytes=%lu size=%ldx%ld source=%@ %.0fx%.0f", name, file, written, (unsigned long)[data length], (long)width, (long)height, [view className], NSWidth(bounds), NSHeight(bounds));
}

#pragma mark Driving the bar

// An answer is in flight while the session is not idle (Indexing, Retrieving,
// Waiting, Streaming); the control's tool tip is the fallback.
- (BOOL)isBusy {
    id session = [self askSession];
    if (session) {
        @try {
            return [[session valueForKey:@"state"] integerValue] != 0;   // SKAskSessionStateIdle
        }
        @catch (id exception) {
        }
    }
    NSControl *control = [self askButton];
    if ([control isKindOfClass:[NSSegmentedControl class]] && [(NSSegmentedControl *)control segmentCount] > 0)
        return [(NSSegmentedControl *)control tagForSegment:0] == 1;   // 1: Stop
    return [[self askControlToolTip] isEqualToString:@"Stop"];
}

- (void)rememberIdleTitle {
    if ([self idleAskTitle] == nil) {
        [self setIdleAskTitle:[self askControlToolTip] ?: @"?"];
        SKSTLog(@"INFO ask/stop control: %@", [self askControlDescription]);
    }
}

- (BOOL)typeQuestion:(NSString *)question {
    NSWindow *w = [self window];
    NSView *fieldView = [self barSubview:SKSTFieldID];
    if ([fieldView isKindOfClass:[NSTextField class]] == NO) {
        [self fail:@"question-field-present" detail:@"no NSTextField with identifier SKAskQuestionField"];
        return NO;
    }
    NSTextField *field = (NSTextField *)fieldView;
    [w makeFirstResponder:field];
    NSText *editor = [field currentEditor];
    if ([editor isKindOfClass:[NSTextView class]]) {
        // like typing: the field editor reports the change to the field's delegate
        NSTextView *textView = (NSTextView *)editor;
        [textView setSelectedRange:NSMakeRange(0, [[textView string] length])];
        [textView insertText:question replacementRange:NSMakeRange(0, [[textView string] length])];
    } else {
        [field setStringValue:question];
        [[NSNotificationCenter defaultCenter] postNotificationName:NSControlTextDidChangeNotification object:field];
    }
    SKSTLog(@"STEP %@ typed question (editor=%@) field now \"%@\"", [self scn], [editor className] ?: @"none", SKSTOneLine([field stringValue], 120));
    return YES;
}

- (void)noteAskStart {
    [self setLengthBeforeAsk:[[self transcript] length]];
    [self setAskTime:CFAbsoluteTimeGetCurrent()];
    [self setLastTextChange:CFAbsoluteTimeGetCurrent()];
    [self setSawBusyTitle:NO];
}

// Each question gets a unique tag, so the replay server can count the
// requests (first try and retries) made for it: see -queryServerCount:.
- (NSString *)taggedQuestion:(NSString *)question {
    [self setAskCounter:[self askCounter] + 1];
    [self setLastAskTag:[NSString stringWithFormat:@"[q-%@-%lu]", [self scn], (unsigned long)[self askCounter]]];
    return [NSString stringWithFormat:@"%@ %@", question, [self lastAskTag]];
}

- (void)askWithButton:(NSString *)question {
    question = [self taggedQuestion:question];
    [self rememberIdleTitle];
    if ([self typeQuestion:question] == NO)
        return;
    // Round 5: there is no Ask button; Return in the field asks
    NSView *fieldView = [self barSubview:SKSTFieldID];
    NSText *editor = [fieldView isKindOfClass:[NSTextField class]] ? [(NSTextField *)fieldView currentEditor] : nil;
    [self noteAskStart];
    [self beginStreamPhase];
    if ([editor isKindOfClass:[NSTextView class]]) {
        [(NSTextView *)editor doCommandBySelector:@selector(insertNewline:)];
        SKSTLog(@"STEP %@ asked with Return in the field; control %@", [self scn], [self askControlDescription]);
    } else {
        SKSTLog(@"WARN %@ no field editor; pressing the ask control instead (%@)", [self scn], [self pressAskControl]);
    }
}

// Types the question and asks with the ask/stop control.
- (void)askWithControl:(NSString *)question {
    question = [self taggedQuestion:question];
    [self rememberIdleTitle];
    if ([self typeQuestion:question] == NO)
        return;
    NSControl *control = [self askButton];
    if (control == nil) {
        [self fail:@"ask-control-present" detail:@"no control with identifier SKAskAskButton"];
        return;
    }
    SKSTLog(@"STEP %@ ask control before: %@", [self scn], [self askControlDescription]);
    [self noteAskStart];
    [self beginStreamPhase];
    NSString *how = [self pressAskControl];
    SKSTLog(@"STEP %@ pressed the ask control (%@); now %@", [self scn], how, [self askControlDescription]);
}

- (void)askWithReturn:(NSString *)question {
    question = [self taggedQuestion:question];
    [self rememberIdleTitle];
    if ([self typeQuestion:question] == NO)
        return;
    NSView *fieldView = [self barSubview:SKSTFieldID];
    NSText *editor = [fieldView isKindOfClass:[NSTextField class]] ? [(NSTextField *)fieldView currentEditor] : nil;
    [self noteAskStart];
    [self beginStreamPhase];
    if ([editor isKindOfClass:[NSTextView class]]) {
        [(NSTextView *)editor doCommandBySelector:@selector(insertNewline:)];
        SKSTLog(@"STEP %@ sent insertNewline: (Return) to the field editor", [self scn]);
    } else {
        SKSTLog(@"WARN %@ no field editor; pressing the ask control instead of Return (%@)", [self scn], [self pressAskControl]);
    }
}

- (void)beginStreamPhase {
    NSRect pdf = [self windowRectOfView:[self pdfView]];
    NSRect split = [self windowRectOfView:[self pdfSplitView]];
    [self setStreamPDFTop:NSMinY(pdf)];
    [self setStreamSplitTop:NSMinY(split)];
    [self setStreamAreaTop:NAN];
    [self setStreamAreaHeight:NAN];
    [self setAnswerGrowing:NO];
    [self setMinLengthSinceAsk:[[self transcript] length]];
    [self setLastStreamLength:[[self transcript] length]];
    [self setStreamWindowFrame:[[self window] frame]];
    NSView *superview = [[self barView] superview] ?: [self lastBarSuperview];
    [self setStreamSuperviewSize:superview ? [superview frame].size : NSZeroSize];
    [self setStreaming:YES];
}

- (void)endStreamPhase {
    [self setStreaming:NO];
}

- (BOOL)answerStarted {
    if ([self isBusy])
        [self setSawBusyTitle:YES];
    return [self isBusy] || [[self transcript] length] != [self lengthBeforeAsk];
}

// Idle again: button back to its idle title and no text change for 1 s.
- (BOOL)answerFinished {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if ([self isBusy]) {
        [self setSawBusyTitle:YES];
        return NO;
    }
    return now - [self askTime] > 1.0 && now - [self lastTextChange] > 1.0;
}

+ (NSArray<SKSTStep> *)askAndWait:(NSString *)question label:(NSString *)label timeout:(NSTimeInterval)timeout {
    return @[
        [self action:[NSString stringWithFormat:@"ask %@", label] run:^(SKAskSelfTest *t) { [t askWithButton:question]; }],
        [self wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }],
        [self wait:@"answer finished" timeout:timeout required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }],
        [self action:@"after answer" run:^(SKAskSelfTest *t) { [t afterAnswer]; }]];
}

- (void)checkWindowFrameSinceAsk {
    NSRect now = [[self window] frame];
    [self check:NSEqualRects(now, [self streamWindowFrame]) name:@"window-frame-same-before-and-after" detail:[NSString stringWithFormat:@"before %@ after %@", NSStringFromRect([self streamWindowFrame]), NSStringFromRect(now)]];
}

- (void)afterAnswer {
    [self endStreamPhase];
    [self checkWindowFrameSinceAsk];
    if ([self sawBusyTitle] == NO)
        SKSTLog(@"WARN %@ the session was never seen busy while answering; completion was detected from the text alone", [self scn]);
    BOOL inWindow = [self barIsInWindow];
    [self check:inWindow name:@"bar-still-shown-after-answer" detail:inWindow ? @"" : @"the bar left the window while answering"];
    NSView *area = [self barSubview:SKSTAreaID];
    NSRect areaRect = [self windowRectOfView:area];
    BOOL visible = [area window] && [area isHiddenOrHasHiddenAncestor] == NO && NSHeight(areaRect) > 10.0;
    [self check:visible name:@"answer-area-shown-after-answer" detail:[NSString stringWithFormat:@"area %@ hidden=%d textLength=%lu", SKSTRectString(areaRect), [area isHiddenOrHasHiddenAncestor], (unsigned long)[[self transcript] length]]];
    [self logTranscript:@"answer done"];
}

- (void)showAskBar {
    SKMainWindowController *controller = [self windowController];
    if (controller == nil) {
        [self fail:@"window-controller" detail:@"no SKMainWindowController"];
        return;
    }
    [controller showFindAskBar];
}

- (BOOL)barSettled {
    if ([self barIsInWindow] == NO) {
        [self setSettleCount:0];
        return NO;
    }
    NSRect strip = [self windowRectOfView:[self barSubview:SKSTStripID] ?: [self barView]];
    if (NSEqualRects(strip, [self settleRect])) {
        [self setSettleCount:[self settleCount] + 1];
    } else {
        [self setSettleCount:0];
        [self setSettleRect:strip];
    }
    return [self settleCount] >= 4;
}

+ (NSArray<SKSTStep> *)openBar:(NSString *)label {
    return @[
        [self action:[@"showFindAskBar " stringByAppendingString:label] run:^(SKAskSelfTest *t) {
            if ([[t window] isKeyWindow] == NO) {
                [t activateApp];
                [[t window] makeKeyAndOrderFront:nil];
            }
            [t setExpectBar:NO];
            [t setSettleCount:0];
            [t showAskBar];
        }],
        [self wait:@"bar shown and settled" timeout:5.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barSettled]; }],
        [self action:@"bar settled" run:^(SKAskSelfTest *t) {
            [t rememberIdleTitle];
            [t markReference];
            [t setExpectBar:[t barIsInWindow]];
        }]];
}

// Opens the bar if needed and stops an answer in flight, so a scenario
// starts from a known state even if the previous one failed.
+ (NSArray<SKSTStep> *)ensureIdleBarOpen {
    return @[
        [self action:@"ensure bar open and idle" run:^(SKAskSelfTest *t) {
            NSWindow *sheet = [[t window] attachedSheet];
            if (sheet) {
                SKSTLog(@"WARN %@ a sheet (%@) is still attached; ending it", [t scn], [sheet className]);
                [[t window] endSheet:sheet returnCode:NSModalResponseCancel];
                if ([[t window] attachedSheet] == sheet)
                    [sheet orderOut:nil];
            }
            if ([t barIsInWindow] == NO) {
                SKSTLog(@"INFO %@ bar not shown; opening it", [t scn]);
                [t setSettleCount:0];
                [t showAskBar];
            }
            [t stopAnswerInFlight:@"an answer is still running"];
        }],
        [self wait:@"bar shown, settled and idle" timeout:6.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barSettled] && [t isBusy] == NO; }],
        [self action:@"reference" run:^(SKAskSelfTest *t) {
            // without the bar nothing in the scenario can work: do not spend its timeouts
            if ([t barIsInWindow] == NO) {
                [t skipScenario:@"the bar could not be opened"];
                return;
            }
            if ([t isBusy]) {
                [t skipScenario:[NSString stringWithFormat:@"still answering 6s after Stop (%@)", [t askControlDescription]]];
                return;
            }
            [t rememberIdleTitle];
            [t markReference];
            [t setExpectBar:YES];
        }]];
}

// The bar open and idle, with an empty transcript.
+ (NSArray<SKSTStep> *)ensureIdleBarOpenAndClean {
    NSMutableArray *steps = [NSMutableArray arrayWithArray:[self ensureIdleBarOpen]];
    [steps addObject:[self action:@"New Conversation (clean start)" run:^(SKAskSelfTest *t) { [t newConversationSkippingIfMissing:NO]; }]];
    [steps addObject:[self sleep:0.3]];
    [steps addObject:[self action:@"reference after New Conversation" run:^(SKAskSelfTest *t) { [t markReference]; }]];
    return steps;
}

+ (NSArray<SKSTStep> *)closeWith:(NSString *)how action:(void (^)(SKAskSelfTest *t))close expectClosed:(BOOL)expectClosed {
    return @[
        [self action:how run:^(SKAskSelfTest *t) {
            [t setTranscriptLengthAtClose:[[t transcript] length]];
            NSView *area = [t barSubview:SKSTAreaID];
            [t setAreaHeightAtClose:[area window] && [area isHiddenOrHasHiddenAncestor] == NO ? NSHeight([t windowRectOfView:area]) : 0.0];
            [t setExpectBar:NO];
            [t endStreamPhase];
            close(t);
        }],
        [self wait:@"bar removed" timeout:3.0 required:expectClosed until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }],
        [self sleep:0.4],
        [self action:@"check closed state" run:^(SKAskSelfTest *t) { if (expectClosed) [t checkClosedState]; }]];
}

- (void)cleanUpAfterScenario {
    NSWindow *w = [self window];
    NSWindow *sheet = [w attachedSheet];
    if (sheet) {
        NSMutableArray *texts = [NSMutableArray array];
        [self collectTextIn:[sheet contentView] into:texts];
        SKSTLog(@"INFO dismissing sheet %@ text=%@", [sheet className], SKSTOneLine([texts componentsJoinedByString:@" | "], 300));
        [w endSheet:sheet returnCode:NSModalResponseCancel];
    }
    [self endStreamPhase];
}

#pragma mark ATS probe

- (void)probeURL:(NSURL *)url {
    if (url == nil)
        return;
    [self setProbesPending:[self probesPending] + 1];
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    [configuration setTimeoutIntervalForRequest:5.0];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:nil delegateQueue:[NSOperationQueue mainQueue]];
    __weak SKAskSelfTest *weakSelf = self;
    NSURLSessionDataTask *task = [session dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        SKAskSelfTest *t = weakSelf;
        [t setProbesPending:[t probesPending] - 1];
        if (error) {
            BOOL ats = [[error domain] isEqualToString:NSURLErrorDomain] && [error code] == NSURLErrorAppTransportSecurityRequiresSecureConnection;
            // only the host the questions go to matters; the other one is information
            id endpoint = SKSTArgument(SKSTEndpointKey);
            NSURL *endpointURL = [endpoint isKindOfClass:[NSString class]] ? [NSURL URLWithString:(NSString *)endpoint] : nil;
            BOOL endpointHost = [[url host] isEqualToString:[endpointURL host]];
            SKSTLog(@"%@ probe %@ error domain=%@ code=%ld %@%@", ats && endpointHost ? @"FAIL" : @"WARN", url, [error domain], (long)[error code], SKSTOneLine([error localizedDescription], 200),
                    ats ? @" => App Transport Security blocked plain http to this host: Info.plist needs NSAppTransportSecurity/NSAllowsLocalNetworking=YES" : @"");
        } else {
            SKSTLog(@"INFO probe %@ status=%ld bytes=%lu (plain http to this host works; ATS does not block it)", url, (long)[(NSHTTPURLResponse *)response statusCode], (unsigned long)[data length]);
        }
    }];
    [task resume];
    [session finishTasksAndInvalidate];
}

- (void)startProbes {
    id endpoint = SKSTArgument(SKSTEndpointKey);
    NSURL *url = [endpoint isKindOfClass:[NSString class]] ? [NSURL URLWithString:endpoint] : nil;
    if (url == nil || [url port] == nil) {
        SKSTLog(@"WARN no -SKAskTestEndpoint argument with a port: questions go to the real API (or fail); error scenarios will not match");
        return;
    }
    for (NSString *host in @[@"localhost", @"127.0.0.1"]) {
        NSURLComponents *components = [[NSURLComponents alloc] init];
        [components setScheme:@"http"];
        [components setHost:host];
        [components setPort:[url port]];
        [components setPath:@"/health"];
        [self probeURL:[components URL]];
    }
}

#pragma mark Second window

- (void)openSecondDocument {
    id pdfPath = SKSTArgument(SKSTPDFKey);
    NSURL *source = [pdfPath isKindOfClass:[NSString class]] ? [NSURL fileURLWithPath:[(NSString *)pdfPath stringByExpandingTildeInPath]] : [[[[self windowController] document] fileURL] copy];
    if (source == nil) {
        SKSTLog(@"WARN no PDF to copy for a second window");
        return;
    }
    NSURL *copy = [NSURL fileURLWithPath:[[self outputDirectory] stringByAppendingPathComponent:@"selftest-second-window.pdf"]];
    [[NSFileManager defaultManager] removeItemAtURL:copy error:NULL];
    NSError *error = nil;
    if ([[NSFileManager defaultManager] copyItemAtURL:source toURL:copy error:&error] == NO) {
        SKSTLog(@"WARN could not copy %@: %@", source, [error localizedDescription]);
        return;
    }
    __weak SKAskSelfTest *weakSelf = self;
    [[NSDocumentController sharedDocumentController] openDocumentWithContentsOfURL:copy display:YES completionHandler:^(NSDocument *document, BOOL alreadyOpen, NSError *openError) {
        SKAskSelfTest *t = weakSelf;
        NSWindowController *controller = [[document windowControllers] firstObject];
        SKSTLog(@"INFO second document opened=%d alreadyOpen=%d controller=%@ error=%@", document != nil, alreadyOpen, [controller className], [openError localizedDescription] ?: @"-");
        if ([controller isKindOfClass:[SKMainWindowController class]] && [controller window] != [t window])
            [t setSecondWindow:[controller window]];
    }];
}


#pragma mark Window frame

// Skim restores saved window frames; start every run from the same frame.
- (void)setKnownWindowFrame {
    NSWindow *w = [self window];
    NSScreen *screen = [w screen] ?: [NSScreen mainScreen];
    NSRect visible = [screen visibleFrame];
    NSRect frame = NSMakeRect(NSMinX(visible) + 40.0, NSMaxY(visible) - 40.0 - 700.0, 900.0, 700.0);
    if (NSWidth(visible) > 0.0) {
        frame.size.width = MIN(frame.size.width, NSWidth(visible) - 40.0);
        frame.size.height = MIN(frame.size.height, NSHeight(visible) - 40.0);
        frame.origin.y = NSMaxY(visible) - 40.0 - NSHeight(frame);
    }
    NSRect before = [w frame];
    [w setFrame:frame display:YES animate:NO];
    SKSTLog(@"INFO window frame (screen coordinates): was %@, asked %@, got %@; screen visibleFrame %@", NSStringFromRect(before), NSStringFromRect(frame), NSStringFromRect([w frame]), NSStringFromRect(visible));
}

- (void)observeWindow {
    if ([self observingWindow] || [self window] == nil)
        return;
    [self setObservingWindow:YES];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(windowDidResizeOrMove:) name:NSWindowDidResizeNotification object:[self window]];
    [nc addObserver:self selector:@selector(windowDidResizeOrMove:) name:NSWindowDidMoveNotification object:[self window]];
}

- (void)windowDidResizeOrMove:(NSNotification *)notification {
    BOOL resize = [[notification name] isEqualToString:NSWindowDidResizeNotification];
    if (resize)
        [self setWindowResizeCount:[self windowResizeCount] + 1];
    else
        [self setWindowMoveCount:[self windowMoveCount] + 1];
    SKSTLog(@"WINEVENT %@ %@ frame=%@ streaming=%d textLength=%lu", [self scn], resize ? @"resize" : @"move", NSStringFromRect([[notification object] frame]), [self streaming], (unsigned long)[[self transcript] length]);
    if ([self streaming])
        SKSTLog(@"WARN WINDOW-FRAME-CHANGED-WHILE-STREAMING %@ %@ frame=%@ (was %@ when the question was asked) textLength=%lu", [self scn], resize ? @"resize" : @"move", NSStringFromRect([[notification object] frame]), NSStringFromRect([self streamWindowFrame]), (unsigned long)[[self transcript] length]);
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark Key events and menu actions

// A genuine key-down/key-up pair, through NSApp when the window is key (as
// typing does, key equivalents included), else straight to the window.
- (NSString *)sendKey:(NSString *)characters keyCode:(unsigned short)keyCode modifiers:(NSEventModifierFlags)modifiers {
    NSWindow *w = [self window];
    BOOL viaApp = [NSApp keyWindow] == w;
    for (NSNumber *type in @[@(NSEventTypeKeyDown), @(NSEventTypeKeyUp)]) {
        NSEvent *event = [NSEvent keyEventWithType:(NSEventType)[type unsignedIntegerValue] location:NSZeroPoint modifierFlags:modifiers timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[w windowNumber] context:nil characters:characters charactersIgnoringModifiers:characters isARepeat:NO keyCode:keyCode];
        if (event == nil)
            return @"event creation failed";
        if (viaApp)
            [NSApp sendEvent:event];
        else
            [w sendEvent:event];
    }
    return viaApp ? @"NSApp sendEvent: (window is key)" : [NSString stringWithFormat:@"NSWindow sendEvent: (window is not key; key window is %@)", [[NSApp keyWindow] className] ?: @"none"];
}

- (NSResponder *)focus:(NSString *)focus {
    NSResponder *target = nil;
    if ([focus isEqualToString:@"field"])
        target = [self barSubview:SKSTFieldID];
    else if ([focus isEqualToString:@"text"])
        target = [self answerTextView];
    else if ([focus isEqualToString:@"pdf"])
        target = [self pdfView];
    BOOL made = target ? [[self window] makeFirstResponder:target] : NO;
    SKSTLog(@"STEP %@ focus %@: makeFirstResponder(%@)=%d first responder now %@", [self scn], focus, [target className] ?: @"nil", made, [[[self window] firstResponder] className]);
    return target;
}

+ (NSArray<SKSTStep> *)escape:(NSString *)focus streaming:(BOOL)streaming question:(NSString *)question {
    NSMutableArray *steps = [NSMutableArray arrayWithArray:[self ensureIdleBarOpen]];
    if (streaming) {
        [steps addObject:[self action:@"ask slow" run:^(SKAskSelfTest *t) { [t askWithButton:question]; }]];
        [steps addObject:[self wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
        [steps addObject:[self sleep:1.5]];
    } else {
        [steps addObject:[self action:@"note frame" run:^(SKAskSelfTest *t) { [t setStreamWindowFrame:[[t window] frame]]; }]];
    }
    [steps addObject:[self action:[NSString stringWithFormat:@"focus %@ and press Esc (%@)", focus, streaming ? @"streaming" : @"idle"] run:^(SKAskSelfTest *t) {
        [t endStreamPhase];
        [t setKeyWasBusy:[t isBusy]];
        [t setKeyBarWasShown:[t barIsInWindow]];
        [t setExpectBar:NO];
        [t focus:focus];
        [t setKeyPath:[t sendKey:@"\x1b" keyCode:53 modifiers:0]];
    }]];
    [steps addObject:[self sleep:1.2]];
    [steps addObject:[self action:@"result of Esc" run:^(SKAskSelfTest *t) {
        BOOL shown = [t barIsInWindow], busy = [t isBusy];
        NSString *outcome = [NSString stringWithFormat:@"bar %@, answer %@", shown ? @"shown" : @"CLOSED", busy ? @"still running" : ([t keyWasBusy] ? @"STOPPED" : @"idle")];
        SKSTLog(@"KEY %@ Esc focus=%@ state=%@ via=%@ -> %@; first responder now %@", [t scn], focus, streaming ? @"streaming" : @"idle", [t keyPath], outcome, [[[t window] firstResponder] className]);
        [t logTranscript:@"after Esc"];
        [t checkWindowFrameSinceAsk];
        if ([focus isEqualToString:@"pdf"]) {
            // with the PDF focused, Esc does not touch the bar (nor the answer)
            [t check:shown && busy == [t keyWasBusy] name:@"esc-with-pdf-focused-leaves-bar-alone" detail:outcome];
        } else if (streaming) {
            [t check:shown && busy == NO name:@"esc-while-streaming-stops-and-keeps-bar" detail:outcome];
        } else {
            [t check:shown == NO name:@"esc-when-idle-closes-bar" detail:outcome];
        }
        if (busy)
            [t stopAnswerInFlight:@"after the Esc check"];
    }]];
    return steps;
}

static NSMenuItem *SKSTFindMenuItem(NSMenu *menu, SEL action, NSInteger tag) {
    for (NSMenuItem *item in [menu itemArray]) {
        if ([item action] == action && (tag < 0 || [item tag] == tag))
            return item;
        NSMenuItem *found = [item submenu] ? SKSTFindMenuItem([item submenu], action, tag) : nil;
        if (found)
            return found;
    }
    return nil;
}

// Sends a main-menu item's action the way the menu does (to the first
// responder), falling back to the window controller if nobody handles it.
- (void)performMenuAction:(NSString *)actionName tag:(NSInteger)tag {
    SEL action = NSSelectorFromString(actionName);
    NSMenuItem *item = SKSTFindMenuItem([NSApp mainMenu], action, tag);
    id sender = item;
    if (sender == nil) {
        NSMenuItem *fake = [[NSMenuItem alloc] initWithTitle:actionName action:action keyEquivalent:@""];
        [fake setTag:tag < 0 ? 0 : tag];
        sender = fake;
    }
    BOOL sent = [NSApp sendAction:action to:[item target] from:sender];
    SKSTLog(@"STEP %@ menu %@ tag=%ld item=%@ (\"%@\" key=%@) first responder=%@ handled=%d", [self scn], actionName, (long)tag, item ? @"found" : @"NOT FOUND, used a stand-in sender", [item title] ?: @"-", [item keyEquivalent] ?: @"-", [[[self window] firstResponder] className], sent);
    if (sent == NO) {
        // With no key or main window (the app is not active on the runner),
        // NSApp has no responder chain to send to: use this window's chain,
        // from its first responder, as the menu would if the window were key.
        NSResponder *first = [[self window] firstResponder];
        BOOL viaWindow = first ? [first tryToPerform:action with:sender] : NO;
        SKSTLog(@"INFO %@ %@ sent through the window's responder chain from %@ (the window is not key): handled=%d", [self scn], actionName, [first className] ?: @"nil", viaWindow);
        if (viaWindow == NO) {
            BOOL direct = [NSApp sendAction:action to:[self windowController] from:sender];
            SKSTLog(@"WARN %@ nobody in the window's responder chain handled %@; sent to the window controller directly: %d", [self scn], actionName, direct);
        }
    }
}

#pragma mark Replay server request counts

- (void)queryServerCount {
    NSString *tag = [self lastAskTag];
    id endpoint = SKSTArgument(SKSTEndpointKey);
    NSURL *url = [endpoint isKindOfClass:[NSString class]] ? [NSURL URLWithString:endpoint] : nil;
    if (tag == nil || url == nil || [url port] == nil) {
        [self setServerCount:-2];
        return;
    }
    NSURLComponents *components = [[NSURLComponents alloc] init];
    [components setScheme:@"http"];
    [components setHost:[url host]];
    [components setPort:[url port]];
    [components setPath:@"/count"];
    [components setQueryItems:@[[NSURLQueryItem queryItemWithName:@"contains" value:tag]]];
    [self setCountInFlight:YES];
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    [configuration setTimeoutIntervalForRequest:4.0];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:nil delegateQueue:[NSOperationQueue mainQueue]];
    __weak SKAskSelfTest *weakSelf = self;
    [[session dataTaskWithURL:[components URL] completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        SKAskSelfTest *t = weakSelf;
        [t setCountInFlight:NO];
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        id count = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"count"] : nil;
        [t setServerCount:[count respondsToSelector:@selector(integerValue)] ? [count integerValue] : -2];
        id images = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"images"] : nil;
        id problems = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"image_problems"] : nil;
        [t setServerImages:[images isKindOfClass:[NSArray class]] ? images : nil];
        [t setServerImageProblems:[problems isKindOfClass:[NSArray class]] ? problems : nil];
        id sizes = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"image_sizes"] : nil;
        [t setServerImageSizes:[sizes isKindOfClass:[NSArray class]] ? sizes : nil];
        id prompt = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"page_prompt"] : nil;
        id history = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"history_pages"] : nil;
        id beacons = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"beacons"] : nil;
        [t setServerPagePrompt:[prompt respondsToSelector:@selector(boolValue)] ? [prompt boolValue] : NO];
        [t setServerHistoryPages:[history respondsToSelector:@selector(integerValue)] ? [history integerValue] : -1];
        [t setServerBeacons:[beacons respondsToSelector:@selector(integerValue)] ? [beacons integerValue] : -1];
        id figurePages = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"figure_pages"] : nil;
        [t setServerFigurePages:[figurePages isKindOfClass:[NSArray class]] ? figurePages : nil];
        id loop = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"tool_loop"] : nil;
        [t setServerToolLoop:[loop isKindOfClass:[NSDictionary class]] ? loop : nil];
        id outcomes = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"outcomes"] : nil;
        [t setServerOutcomes:[outcomes isKindOfClass:[NSArray class]] ? outcomes : nil];
        id pagesOnly = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"pages_only_prompt"] : nil;
        id pinned = [json isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)json objectForKey:@"pages_only_pinned"] : nil;
        [t setServerPagesOnlyPrompt:[pagesOnly respondsToSelector:@selector(boolValue)] ? [pagesOnly boolValue] : NO];
        [t setServerPagesOnlyPinned:[pinned respondsToSelector:@selector(boolValue)] ? [pinned boolValue] : NO];
        if (error)
            SKSTLog(@"WARN count query failed: %@", [error localizedDescription]);
    }] resume];
    [session finishTasksAndInvalidate];
}

- (BOOL)serverCountAtLeast:(NSInteger)count {
    if ([self countInFlight] == NO && [self serverCount] < count)
        [self queryServerCount];
    return [self serverCount] >= count || [self serverCount] == -2;
}

+ (NSArray<SKSTStep> *)expectRequests:(NSInteger)expected why:(NSString *)why {
    return @[
        [self action:@"ask the replay server how many requests this question made" run:^(SKAskSelfTest *t) { [t setServerCount:-1]; [t queryServerCount]; }],
        [self wait:@"request count" timeout:6.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t countInFlight] == NO && [t serverCount] != -1; }],
        [self action:@"check request count" run:^(SKAskSelfTest *t) {
            [t check:[t serverCount] == expected name:@"requests-for-question" detail:[NSString stringWithFormat:@"%ld request(s) for %@, expected %ld (%@)", (long)[t serverCount], [t lastAskTag], (long)expected, why]];
        }]];
}

// Like -expectRequests:why:, but only logs the count (no expectation).
+ (NSArray<SKSTStep> *)logRequests:(NSString *)note {
    return @[
        [self action:@"ask the replay server how many requests this question made" run:^(SKAskSelfTest *t) { [t setServerCount:-1]; [t queryServerCount]; }],
        [self wait:@"request count" timeout:6.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t countInFlight] == NO && [t serverCount] != -1; }],
        [self action:@"log request count" run:^(SKAskSelfTest *t) {
            SKSTLog(@"INFO %@ requests-for-question %ld for %@ (observed only; %@)", [t scn], (long)[t serverCount], [t lastAskTag], note);
        }]];
}

// The part of the transcript that belongs to the last question asked: from
// its tag (in the question line) to the end; the whole transcript if the tag
// is not there.
- (NSString *)currentExchangeText {
    NSString *text = [self transcript];
    NSString *tag = [self lastAskTag];
    NSRange range = [tag length] > 0 ? [text rangeOfString:tag options:NSLiteralSearch | NSBackwardsSearch] : NSMakeRange(NSNotFound, 0);
    return range.location == NSNotFound ? text : [text substringFromIndex:range.location];
}

// Literal search: the app writes U+26A0 followed by U+FE0E, and a
// non-literal search does not find a base character inside a composed
// character sequence.
static BOOL SKSTContains(NSString *text, NSString *fragment) {
    // round 10 fix: [nil rangeOfString:] returns {0, 0}, which read as "found"
    return text != nil && [fragment length] > 0 && [text rangeOfString:fragment options:NSLiteralSearch | NSCaseInsensitiveSearch].location != NSNotFound;
}

- (void)checkTranscriptTailContains:(NSString *)alternatives name:(NSString *)name {
    NSString *segment = [self currentExchangeText];
    BOOL found = NO;
    for (NSString *candidate in [alternatives componentsSeparatedByString:@"|"]) {
        if (SKSTContains(segment, candidate))
            found = YES;
    }
    [self check:found name:name detail:[NSString stringWithFormat:@"expected one of \"%@\" in the text of the current question (%lu characters, tail: %@)", alternatives, (unsigned long)[segment length], SKSTTail(segment, 160)]];
}

- (void)checkCitationSelectionPosition {
    PDFView *pdf = [self pdfView];
    PDFSelection *selection = [pdf currentSelection];
    PDFPage *page = [[selection pages] firstObject];
    if (page == nil) {
        SKSTLog(@"INFO %@ no selection to locate", [self scn]);
        return;
    }
    NSRect viewRect = [pdf convertRect:[selection boundsForPage:page] fromPage:page];
    NSRect base = [pdf convertRect:viewRect toView:nil];
    CGFloat height = NSHeight([[self window] frame]);
    NSRect selectionRect = NSMakeRect(NSMinX(base), height - NSMaxY(base), NSWidth(base), NSHeight(base));
    NSView *area = [self barSubview:SKSTAreaID];
    NSRect areaRect = [self windowRectOfView:area];
    CGFloat areaBottom = ([area window] && [area isHiddenOrHasHiddenAncestor] == NO && NSHeight(areaRect) > SKST_TOLERANCE) ? NSMaxY(areaRect) : NSMaxY([self windowRectOfView:[self barSubview:SKSTStripID]]);
    SKSTLog(@"INFO %@ selection %@ (window top-left coords); answer area %@; covered edge %.1f", [self scn], SKSTRectString(selectionRect), SKSTRectString(areaRect), areaBottom);
    [self check:NSMinY(selectionRect) >= areaBottom - SKST_TOLERANCE name:@"citation-selection-below-answer-area" detail:[NSString stringWithFormat:@"selection top %.1f, answer area bottom %.1f", NSMinY(selectionRect), areaBottom]];
    [self check:NSMaxY(selectionRect) <= height + SKST_TOLERANCE && NSMinY(selectionRect) >= 0.0 name:@"citation-selection-inside-window" detail:SKSTRectString(selectionRect)];
}

#pragma mark Scenarios

- (void)buildScenarios {
    // SKEXPECT-BRIEF / SKEXPECT-DEEP: the answer style the client should pick
    // (effort/max_tokens), checked by the replay server (REQ-EXPECT lines)
    // SKEXPECT-NOPIX: an ordinary question about a text page gets no page
    // images (the first run attached the chart page here, over a stray "1")
    NSString *shortQ = @"SKTEST-SHORT SKEXPECT-BRIEF SKEXPECT-NOPIX How was the lighthouse at Corran Point kept burning?";
    NSString *longQ = @"SKTEST-LONG SKEXPECT-DEEP Give me a detailed overview of everything this document covers.";
    NSString *slowQ = @"SKTEST-SLOW Explain each page of this document in detail.";

    // find the document window, probe the endpoint
    [self addScenario:@"setup" timeout:50.0 steps:@[
        [SKAskSelfTest action:@"log windows" run:^(SKAskSelfTest *t) { [t logWindows]; [t findWindowController]; }],
        [SKAskSelfTest wait:@"document window (from the launch arguments)" timeout:10.0 required:NO until:^BOOL(SKAskSelfTest *t) { [t findWindowController]; return [t window] != nil && [[t window] isVisible]; }],
        [SKAskSelfTest action:@"open the PDF if no window appeared" run:^(SKAskSelfTest *t) {
            if ([t window])
                return;
            id pdfPath = SKSTArgument(SKSTPDFKey);
            if ([pdfPath isKindOfClass:[NSString class]] == NO) {
                SKSTLog(@"WARN no document window and no -SKAskSelfTestPDF");
                return;
            }
            NSURL *url = [NSURL fileURLWithPath:[(NSString *)pdfPath stringByExpandingTildeInPath]];
            SKSTLog(@"INFO no document window after 10s; opening %@ with NSDocumentController", url);
            [[NSDocumentController sharedDocumentController] openDocumentWithContentsOfURL:url display:YES completionHandler:^(NSDocument *document, BOOL alreadyOpen, NSError *error) {
                SKSTLog(@"INFO open document finished: document=%@ error=%@", [document className] ?: @"nil", [error localizedDescription] ?: @"-");
            }];
        }],
        [SKAskSelfTest wait:@"document window" timeout:20.0 required:YES until:^BOOL(SKAskSelfTest *t) { [t findWindowController]; return [t window] != nil && [[t window] isVisible]; }],
        [SKAskSelfTest action:@"prepare window" run:^(SKAskSelfTest *t) {
            if ([t window] == nil) {
                [t abortRunWithReason:@"no document window"];
                return;
            }
            [t activateApp];
            [[t window] makeKeyAndOrderFront:nil];
            [t logWindows];
            [t setKnownWindowFrame];
            [t observeWindow];
            [t setOriginalWindowFrame:[[t window] frame]];
            // Round 6: the fixture has an outline, so Skim opens the left pane
            // on Outline; the earlier rounds' scenarios were written for the
            // Thumbnails tab it showed before. Put it back there.
            @try {
                NSInteger state = [[[t windowController] valueForKey:@"leftSidePaneState"] integerValue];
                if (state == 1)
                    [[t windowController] setValue:[NSNumber numberWithInteger:0] forKey:@"leftSidePaneState"];
                SKSTLog(@"INFO left pane state at launch %ld (1 = Outline: the PDF has one)%@", (long)state, state == 1 ? @"; set to Thumbnails as in earlier rounds" : @"");
            }
            @catch (id exception) {
                SKSTLog(@"WARN %@ leftSidePaneState raised %@", [t scn], SKSTOneLine([exception description], 200));
            }
            SKSTLog(@"INFO window under test: %@ frame=%@ contentLayoutRect=%@ fullSizeContent=%d document=%@", [[t window] className], NSStringFromRect([[t window] frame]), NSStringFromRect([[t window] contentLayoutRect]), ([[t window] styleMask] & NSWindowStyleMaskFullSizeContentView) != 0, [[[[t windowController] document] fileURL] lastPathComponent]);
            [t startProbes];
            [t setSampling:YES];
        }],
        [SKAskSelfTest wait:@"endpoint probes" timeout:7.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t probesPending] <= 0; }],
        [SKAskSelfTest sleep:0.5],
        [SKAskSelfTest action:@"closed baseline" run:^(SKAskSelfTest *t) {
            [t captureClosedBaseline];
            [t check:[t barIsInWindow] == NO name:@"bar-initially-closed" detail:@""];
        }]]];

    // open the bar
    NSMutableArray *steps = [NSMutableArray arrayWithArray:[SKAskSelfTest openBar:@"(first time)"]];
    [steps addObject:[SKAskSelfTest action:@"inspect opened bar" run:^(SKAskSelfTest *t) {
        for (NSString *identifier in @[SKSTBarID, SKSTStripID, SKSTFieldID, SKSTAskID, SKSTDoneID, SKSTAreaID, SKSTTextID]) {
            NSView *view = [identifier isEqualToString:SKSTBarID] ? [t barView] : [t barSubview:identifier];
            [t check:view != nil name:[@"identifier-" stringByAppendingString:identifier] detail:view ? [view className] : @"no view with this identifier"];
        }
        SKFindAskController *controller = [t askController];
        [t check:controller != nil name:@"kvc-findAskController" detail:[controller className] ?: @"nil"];
        [t check:[controller isViewLoaded] && [controller view] == [t barView] name:@"controller-view-is-bar-root" detail:@""];
        NSView *area = [t barSubview:SKSTAreaID];
        NSRect areaRect = [t windowRectOfView:area];
        [t check:[area isHiddenOrHasHiddenAncestor] || NSHeight(areaRect) < SKST_TOLERANCE || SKSTIsNaN(NSHeight(areaRect)) name:@"answer-area-empty-when-no-answer" detail:SKSTRectString(areaRect)];
        id firstResponder = [[t window] firstResponder];
        SKSTLog(@"INFO first responder after opening: %@ (field editor of the question field: %d)", [firstResponder className], [firstResponder isKindOfClass:[NSText class]] && [(NSText *)firstResponder delegate] == (id)[t barSubview:SKSTFieldID]);
        [t dumpBarTree:@"just opened"];
        [t snapshot:@"bar-open"];
    }]];
    [self addScenario:@"open-ask-bar" timeout:15.0 steps:steps];

    // round 5: the Ask strip is the Find strip's twin, in one grey band with the pane's top bar
    [self buildTwinBarsScenario];

    // short answer
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:shortQ label:@"short" timeout:20.0]];
    [steps addObject:[SKAskSelfTest action:@"check citations" run:^(SKAskSelfTest *t) { [t logLinks]; }]];
    [self addScenario:@"short-answer" timeout:40.0 steps:steps];

    // round 5: the one-segment ask/stop control
    [self buildAskControlScenario];

    // long answer, sampled while it streams and for a second after
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask long" run:^(SKAskSelfTest *t) { [t askWithButton:longQ]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest wait:@"about 1,200 characters streamed" timeout:10.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [[t transcript] length] > [t lengthBeforeAsk] + 1200; }]];
    [steps addObject:[SKAskSelfTest action:@"mid-stream" run:^(SKAskSelfTest *t) { [t dumpBarTree:@"mid-stream"]; [t snapshot:@"long-midstream"]; [t logTranscript:@"mid-stream"]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer finished" timeout:25.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"after long answer" run:^(SKAskSelfTest *t) { [t afterAnswer]; [t dumpBarTree:@"long answer complete"]; [t snapshot:@"long-complete"]; [t logLinks]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"long-answer-default-cap"]];
    [self addScenario:@"long-answer" timeout:62.0 steps:steps];

    // drag the answer panel's handle (needs the long answer's text)
    [self buildResizeHandleScenario];

    // follow-up asked with Return
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask follow-up with Return" run:^(SKAskSelfTest *t) { [t askWithReturn:@"SKTEST-FOLLOWUP And what happened in the winter of 1893?"]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer finished" timeout:12.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest action:@"after follow-up" run:^(SKAskSelfTest *t) { [t afterAnswer]; }]];
    [self addScenario:@"follow-up-return" timeout:30.0 steps:steps];

    // Markdown edge cases
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-MARKDOWN Show me some formatting from the lighthouse page." label:@"markdown" timeout:12.0]];
    [steps addObject:[SKAskSelfTest action:@"markdown rendering" run:^(SKAskSelfTest *t) { [t logMarkdownRendering]; }]];
    [self addScenario:@"markdown" timeout:30.0 steps:steps];

    // click a citation
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"click first citation link" run:^(SKAskSelfTest *t) { [t clickFirstCitation]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"after citation click" run:^(SKAskSelfTest *t) {
        PDFView *pdf = [t pdfView];
        PDFSelection *selection = [pdf currentSelection];
        PDFPage *page = [pdf currentPage];
        SKSTLog(@"INFO %@ after reveal: current page index=%ld label=%@ selection=\"%@\"", [t scn], (long)(page ? (NSInteger)[[pdf document] indexForPage:page] : -1), [page label], SKSTOneLine([selection string], 200));
        [t check:[[selection string] length] > 0 name:@"citation-selects-passage" detail:SKSTOneLine([selection string], 80)];
        [t checkCitationSelectionPosition];
        [t check:[t barIsInWindow] name:@"bar-still-shown-after-citation" detail:@""];
    }]];
    [self addScenario:@"citation-reveal" timeout:15.0 steps:steps];

    // Esc while streaming (stops), then Esc when idle (closes)
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask slow" run:^(SKAskSelfTest *t) { [t askWithButton:slowQ]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest sleep:2.5]];
    [steps addObject:[SKAskSelfTest action:@"cancelOperation: while streaming" run:^(SKAskSelfTest *t) { [t endStreamPhase]; [(NSResponder *)[t askController] cancelOperation:nil]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"after Esc while streaming" run:^(SKAskSelfTest *t) {
        [t check:[t barIsInWindow] name:@"esc-while-streaming-keeps-bar" detail:@"Esc during an answer should stop it, not close the bar"];
        [t check:[t isBusy] == NO name:@"esc-while-streaming-stops-answer" detail:[t askControlDescription]];
        [t checkTranscriptTailContains:@"Stopped" name:@"stopped-answer-says-stopped"];
        [t logTranscript:@"after Esc"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest closeWith:@"cancelOperation: when idle" action:^(SKAskSelfTest *t) { [(NSResponder *)[t askController] cancelOperation:nil]; } expectClosed:YES]];
    [self addScenario:@"esc-streaming-then-idle" timeout:30.0 steps:steps];

    // reopen with the transcript
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest openBar:@"(reopen with transcript)"]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"inspect reopened bar" run:^(SKAskSelfTest *t) {
        NSUInteger length = [[t transcript] length];
        NSView *area = [t barSubview:SKSTAreaID];
        NSRect areaRect = [t windowRectOfView:area];
        SKSTLog(@"INFO %@ transcript length before close %lu, after reopen %lu; answer area %@", [t scn], (unsigned long)[t transcriptLengthAtClose], (unsigned long)length, SKSTRectString(areaRect));
        if (length > 0) {
            [t check:[area isHiddenOrHasHiddenAncestor] == NO && NSHeight(areaRect) > 10.0 name:@"reopened-transcript-visible" detail:SKSTRectString(areaRect)];
            [t check:fabs([area alphaValue] - 1.0) < 0.01 name:@"reopened-area-alpha-1" detail:[NSString stringWithFormat:@"alpha %.2f", [area alphaValue]]];
            [t check:fabs(NSHeight(areaRect) - [t areaHeightAtClose]) <= SKST_TOLERANCE name:@"reopened-area-height-restored" detail:[NSString stringWithFormat:@"height %.1f, %.1f when closed", NSHeight(areaRect), [t areaHeightAtClose]]];
        }
        [t dumpBarTree:@"reopened"];
    }]];
    [self addScenario:@"reopen-with-transcript" timeout:15.0 steps:steps];

    // Done while streaming
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask slow" run:^(SKAskSelfTest *t) { [t askWithButton:slowQ]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest sleep:2.0]];
    [steps addObjectsFromArray:[SKAskSelfTest closeWith:@"remove: (Done) while streaming" action:^(SKAskSelfTest *t) { [[t askController] remove:nil]; } expectClosed:YES]];
    [steps addObject:[SKAskSelfTest sleep:2.0]];
    [steps addObject:[SKAskSelfTest action:@"after Done" run:^(SKAskSelfTest *t) {
        [t check:[t barIsInWindow] == NO name:@"bar-stays-closed-after-done" detail:@"no late update reopened it"];
        // hiding the bar does not stop the answer: it keeps streaming into the transcript
        NSUInteger length = [[t transcript] length];
        [t check:[t isBusy] || length > [t transcriptLengthAtClose] name:@"answer-keeps-streaming-while-hidden" detail:[NSString stringWithFormat:@"busy=%d transcript %lu -> %lu", [t isBusy], (unsigned long)[t transcriptLengthAtClose], (unsigned long)length]];
        [t logTranscript:@"after Done"];
    }]];
    [self addScenario:@"done-while-streaming" timeout:30.0 steps:steps];

    // the Done button itself (performClick:), while streaming: observed and logged
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask slow" run:^(SKAskSelfTest *t) { [t askWithButton:slowQ]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.5]];
    [steps addObject:[SKAskSelfTest action:@"performClick: on Done while streaming" run:^(SKAskSelfTest *t) {
        [t endStreamPhase];
        [t setExpectBar:NO];
        [t setKeyWasBusy:[t isBusy]];
        NSView *done = [t barSubview:SKSTDoneID];
        if ([done isKindOfClass:[NSButton class]])
            [(NSButton *)done performClick:nil];
        else
            [t fail:@"done-button-present" detail:@"no NSButton with identifier SKAskDoneButton"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.5]];
    [steps addObject:[SKAskSelfTest action:@"result of clicking Done" run:^(SKAskSelfTest *t) {
        BOOL shown = [t barIsInWindow], busy = [t isBusy];
        SKSTLog(@"INFO %@ after clicking Done while streaming: bar %@, answer %@", [t scn], shown ? @"SHOWN" : @"closed", busy ? @"still running" : ([t keyWasBusy] ? @"stopped" : @"idle"));
        [t check:shown == NO name:@"done-click-closes-bar" detail:shown ? @"a click on Done did not close the bar" : @""];
        [t checkWindowFrameSinceAsk];
    }]];
    [self addScenario:@"done-button-click-streaming" timeout:30.0 steps:steps];

    // swap ask -> find -> ask, idle
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"showFindBar (idle)" run:^(SKAskSelfTest *t) { [t setTranscriptLengthAtClose:[[t transcript] length]]; [t setExpectBar:NO]; [[t windowController] showFindBar]; }]];
    [steps addObject:[SKAskSelfTest wait:@"ask bar replaced" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"find bar shown" run:^(SKAskSelfTest *t) { SKSTLog(@"INFO %@ first responder with the find bar: %@", [t scn], [[[t window] firstResponder] className]); }]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(swap back)"]];
    [steps addObject:[SKAskSelfTest action:@"after swap back" run:^(SKAskSelfTest *t) {
        [t check:[[t transcript] length] == [t transcriptLengthAtClose] name:@"transcript-kept-across-swap" detail:[NSString stringWithFormat:@"%lu -> %lu", (unsigned long)[t transcriptLengthAtClose], (unsigned long)[[t transcript] length]]];
        [t dumpBarTree:@"after swap"];
    }]];
    [self addScenario:@"swap-idle" timeout:25.0 steps:steps];

    // swap while streaming
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask slow" run:^(SKAskSelfTest *t) { [t askWithButton:slowQ]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest sleep:2.0]];
    [steps addObject:[SKAskSelfTest action:@"showFindBar while streaming" run:^(SKAskSelfTest *t) { [t endStreamPhase]; [t setExpectBar:NO]; [t setTranscriptLengthAtClose:[[t transcript] length]]; [[t windowController] showFindBar]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.5]];
    [steps addObject:[SKAskSelfTest action:@"state with find bar" run:^(SKAskSelfTest *t) {
        [t check:[t barIsInWindow] == NO name:@"ask-bar-replaced-mid-stream" detail:@""];
        // swapping does not stop the answer: it keeps streaming into the hidden transcript
        NSUInteger length = [[t transcript] length];
        [t check:length > [t transcriptLengthAtClose] name:@"answer-keeps-streaming-while-swapped" detail:[NSString stringWithFormat:@"transcript %lu -> %lu while the find bar was shown; busy=%d", (unsigned long)[t transcriptLengthAtClose], (unsigned long)length, [t isBusy]]];
        [t logTranscript:@"find bar shown mid-stream"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(back mid-stream)"]];
    [steps addObject:[SKAskSelfTest action:@"ask bar back" run:^(SKAskSelfTest *t) {
        NSView *area = [t barSubview:SKSTAreaID];
        NSRect areaRect = [t windowRectOfView:area];
        [t check:[area isHiddenOrHasHiddenAncestor] == NO && NSHeight(areaRect) > 10.0 name:@"answer-area-visible-after-swap-back" detail:[NSString stringWithFormat:@"area %@ busy=%d", SKSTRectString(areaRect), [t isBusy]]];
    }]];
    // the SLOW reply lasts about 12.5 s; about 5 s of it have passed here
    [steps addObject:[SKAskSelfTest wait:@"idle" timeout:25.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest action:@"after swap mid-stream" run:^(SKAskSelfTest *t) {
        [t logTranscript:@"after swap back"];
        // swapping does not stop the answer: it finishes (last words of the replayed answer)
        [t checkTranscriptTailContains:@"first migration" name:@"answer-completed-across-swap"];
        [t dumpBarTree:@"after swap mid-stream"];
    }]];
    [self addScenario:@"swap-mid-stream" timeout:50.0 steps:steps];

    // window resizing with a tall answer showing
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:longQ label:@"long (tall answer for resizing)" timeout:25.0]];
    NSArray *sizes = @[@[@"narrower", @(-300.0), @0.0], @[@"wider", @(200.0), @0.0], @[@"much shorter", @0.0, @(-1.0)], @[@"back to original", @0.0, @0.0]];
    for (NSArray *size in sizes) {
        NSString *label = [size objectAtIndex:0];
        CGFloat dw = [[size objectAtIndex:1] doubleValue], dh = [[size objectAtIndex:2] doubleValue];
        [steps addObject:[SKAskSelfTest action:[@"resize " stringByAppendingString:label] run:^(SKAskSelfTest *t) { [t resizeWindowBy:dw height:dh label:label]; }]];
        [steps addObject:[SKAskSelfTest sleep:0.8]];
        [steps addObject:[SKAskSelfTest action:[@"after resize " stringByAppendingString:label] run:^(SKAskSelfTest *t) {
            [t checkAmbiguity];
            if ([label isEqualToString:@"much shorter"]) {
                [t dumpBarTree:@"much shorter window"];
                [t snapshot:@"after-resize-short"];
            }
        }]];
    }
    [self addScenario:@"resize" timeout:50.0 steps:steps];

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask long" run:^(SKAskSelfTest *t) { [t askWithButton:longQ]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.5]];
    [steps addObject:[SKAskSelfTest action:@"resize to 400 x 300 while streaming" run:^(SKAskSelfTest *t) {
        [t endStreamPhase];
        NSWindow *w = [t window];
        NSRect frame = [w frame];
        NSRect asked = NSMakeRect(NSMinX(frame), NSMaxY(frame) - 300.0, 400.0, 300.0);
        [w setFrame:asked display:YES animate:NO];
        SKSTLog(@"INFO %@ asked %@, got %@ (minSize %@)", [t scn], NSStringFromRect(asked), NSStringFromRect([w frame]), NSStringFromSize([w minSize]));
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.3]];
    [steps addObject:[SKAskSelfTest action:@"new baseline at the small size" run:^(SKAskSelfTest *t) { [t beginStreamPhase]; [t snapshot:@"small-window-streaming"]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer finished" timeout:25.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest action:@"after answer in the small window" run:^(SKAskSelfTest *t) { [t afterAnswer]; [t dumpBarTree:@"small window, answer complete"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest findAmbiguityBaseline:@"in the small window"]];
    [steps addObject:[SKAskSelfTest action:@"restore window frame" run:^(SKAskSelfTest *t) { [t resizeWindowBy:0.0 height:0.0 label:@"back to original"]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [self addScenario:@"resize-small-while-streaming" timeout:50.0 steps:steps];

    // New Conversation from the field's menu
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"New Conversation" run:^(SKAskSelfTest *t) { [t newConversation]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"after New Conversation" run:^(SKAskSelfTest *t) {
        if ([[t currentScenario] result] == SKSTResultSkip)
            return;
        NSView *area = [t barSubview:SKSTAreaID];
        NSRect areaRect = [t windowRectOfView:area];
        [t check:[[t transcript] length] == 0 name:@"new-conversation-clears-transcript" detail:[NSString stringWithFormat:@"length %lu", (unsigned long)[[t transcript] length]]];
        [t check:[area isHiddenOrHasHiddenAncestor] || NSHeight(areaRect) < SKST_TOLERANCE name:@"new-conversation-collapses-answer-area" detail:SKSTRectString(areaRect)];
    }]];
    [self addScenario:@"new-conversation" timeout:15.0 steps:steps];

    // Errors from the replay server. The wording of error messages is not
    // checked (it is being revised): an error shows as a line starting with
    // a warning sign, and the transcript is logged. E429/E529 are retried
    // twice by the session before the error shows (a few seconds).
    // expected: "warning" = a warning-sign line; otherwise a fragment of the
    // replay server's own answer text that must be there.
    NSArray *errors = @[@[@"E401", @"warning"], @[@"E429", @"warning"], @[@"E529", @"warning"],
                        @[@"MIDERROR", @"warning"], @[@"REFUSAL", @"warning"], @[@"MAXTOKENS", @"over decades"], @[@"STALL", @"warning"]];
    for (NSArray *error in errors) {
        NSString *code = [error objectAtIndex:0];
        NSString *expected = [error objectAtIndex:1];
        steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
        [steps addObjectsFromArray:[SKAskSelfTest askAndWait:[NSString stringWithFormat:@"SKTEST-%@ What does the bakery page say about rye bread?", code] label:code timeout:15.0]];
        [steps addObject:[SKAskSelfTest action:@"error shown" run:^(SKAskSelfTest *t) {
            [t logTranscript:[@"after " stringByAppendingString:code]];
            if ([expected isEqualToString:@"warning"])
                [t checkTranscriptTailContains:SKSTWarningSign() name:@"error-shown-with-warning-sign"];
            else
                [t checkTranscriptTailContains:expected name:@"partial-answer-kept"];
            if ([code isEqualToString:@"REFUSAL"])
                [t check:SKSTContains([t transcript], @"I can start to answer this, but") == NO name:@"refusal-partial-text-removed" detail:@""];
            NSWindow *sheet = [[t window] attachedSheet];
            SKSTLog(@"INFO %@ attached sheet: %@", [t scn], [sheet className] ?: @"none");
            if ([code isEqualToString:@"E401"])
                [t check:sheet != nil name:@"api-key-sheet-opened-on-401" detail:[sheet className] ?: @"no sheet"];
            if ([code isEqualToString:@"E529"])
                [t snapshot:@"error-shown"];
        }]];
        if ([code isEqualToString:@"E529"] || [code isEqualToString:@"E429"])
            [steps addObjectsFromArray:[SKAskSelfTest logRequests:@"1 + 2 retries expected"]];
        [self addScenario:[@"error-" stringByAppendingString:code] timeout:40.0 steps:steps];
    }

    // Retries and new error mapping (the replay server counts the requests per question)
    NSString *bakery = @"What does the bakery page say about rye bread?";
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:[@"SKTEST-RETRY529 " stringByAppendingString:bakery] label:@"529 then success" timeout:15.0]];
    [steps addObject:[SKAskSelfTest action:@"answer after retry" run:^(SKAskSelfTest *t) { [t checkTranscriptTailContains:@"whale oil|keepers" name:@"answer-after-retry"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:2 why:@"one retry after HTTP 529"]];
    [self addScenario:@"retry-529-then-ok" timeout:40.0 steps:steps];

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:[@"SKTEST-RETRY429 " stringByAppendingString:bakery] label:@"429 retry-after 1 then success" timeout:15.0]];
    [steps addObject:[SKAskSelfTest action:@"answer after retry" run:^(SKAskSelfTest *t) { [t checkTranscriptTailContains:@"whale oil|keepers" name:@"answer-after-retry"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:2 why:@"one retry after HTTP 429 with retry-after: 1"]];
    [self addScenario:@"retry-429-then-ok" timeout:40.0 steps:steps];

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:[@"SKTEST-SPENDLIMIT " stringByAppendingString:bakery] label:@"spend limit" timeout:15.0]];
    [steps addObject:[SKAskSelfTest action:@"spend limit message" run:^(SKAskSelfTest *t) { [t logTranscript:@"spend limit"]; [t checkTranscriptTailContains:SKSTWarningSign() name:@"spend-limit-error-shown"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:1 why:@"a spending limit is not retried"]];
    [self addScenario:@"error-spend-limit" timeout:40.0 steps:steps];

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:[@"SKTEST-MIDERRRETRY " stringByAppendingString:bakery] label:@"error event before text, then success" timeout:15.0]];
    [steps addObject:[SKAskSelfTest action:@"answer after retry" run:^(SKAskSelfTest *t) { [t checkTranscriptTailContains:@"whale oil|keepers" name:@"answer-after-retry"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:2 why:@"one retry after an overloaded error event before any text"]];
    [self addScenario:@"retry-error-event-then-ok" timeout:40.0 steps:steps];

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:[@"SKTEST-CUT " stringByAppendingString:bakery] label:@"connection closed mid-answer" timeout:15.0]];
    [steps addObject:[SKAskSelfTest action:@"cut message" run:^(SKAskSelfTest *t) { [t logTranscript:@"cut"]; [t checkTranscriptTailContains:SKSTWarningSign() name:@"connection-ended-error-shown"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:1 why:@"no retry once text has arrived"]];
    [self addScenario:@"error-cut-no-retry" timeout:40.0 steps:steps];

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:[@"SKTEST-HTML " stringByAppendingString:bakery] label:@"captive portal HTML" timeout:15.0]];
    [steps addObject:[SKAskSelfTest action:@"HTML message" run:^(SKAskSelfTest *t) { [t logTranscript:@"captive portal"]; [t check:SKSTContains([t currentExchangeText], @"<html") == NO name:@"html-not-shown-raw" detail:@""]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:1 why:@"an HTML page is not retried"]];
    [self addScenario:@"error-captive-portal" timeout:40.0 steps:steps];

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"ask (529 every time)" run:^(SKAskSelfTest *t) { [t askWithButton:[@"SKTEST-ALWAYS529 " stringByAppendingString:bakery]]; [t setServerCount:-1]; }]];
    [steps addObject:[SKAskSelfTest wait:@"first request reached the server" timeout:10.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t serverCountAtLeast:1]; }]];
    [steps addObject:[SKAskSelfTest action:@"cancel during the retry wait" run:^(SKAskSelfTest *t) {
        SKSTLog(@"INFO %@ cancelling %.2fs after asking; busy=%d", [t scn], CFAbsoluteTimeGetCurrent() - [t askTime], [t isBusy]);
        [t endStreamPhase];
        [(NSResponder *)[t askController] cancelOperation:nil];
    }]];
    [steps addObject:[SKAskSelfTest sleep:4.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:1 why:@"cancelled before the retry"]];
    [steps addObject:[SKAskSelfTest action:@"after cancel" run:^(SKAskSelfTest *t) {
        [t check:[t isBusy] == NO name:@"idle-after-cancel" detail:@""];
        [t check:[t barIsInWindow] name:@"bar-shown-after-cancel" detail:@""];
        [t logTranscript:@"after cancel"];
    }]];
    [self addScenario:@"cancel-during-retry-wait" timeout:30.0 steps:steps];

    // Genuine key events: Esc with each focus, streaming and idle; Return in the field
    for (NSString *focus in @[@"field", @"text", @"pdf"]) {
        [self addScenario:[NSString stringWithFormat:@"key-esc-%@-streaming", focus] timeout:30.0 steps:[SKAskSelfTest escape:focus streaming:YES question:slowQ]];
        [self addScenario:[NSString stringWithFormat:@"key-esc-%@-idle", focus] timeout:20.0 steps:[SKAskSelfTest escape:focus streaming:NO question:slowQ]];
    }
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"type and press Return" run:^(SKAskSelfTest *t) {
        [t rememberIdleTitle];
        if ([t typeQuestion:[t taggedQuestion:shortQ]] == NO)
            return;
        [t noteAskStart];
        [t beginStreamPhase];
        SKSTLog(@"KEY %@ Return in the field via %@", [t scn], [t sendKey:@"\r" keyCode:36 modifiers:0]);
    }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer finished" timeout:12.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest action:@"after Return" run:^(SKAskSelfTest *t) { [t afterAnswer]; }]];
    [self addScenario:@"key-return-in-field" timeout:30.0 steps:steps];

    // Cmd+F and Cmd+Shift+F through the main menu's actions
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"menu Find... (Cmd+F)" run:^(SKAskSelfTest *t) {
        [t setTranscriptLengthAtClose:[[t transcript] length]];
        [t setStreamWindowFrame:[[t window] frame]];
        [t setExpectBar:NO];
        [t performMenuAction:@"performFindPanelAction:" tag:1]; // NSFindPanelActionShowFindPanel
    }]];
    [steps addObject:[SKAskSelfTest wait:@"ask bar replaced by the find bar" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"menu Find and Ask (Cmd+Shift+F)" run:^(SKAskSelfTest *t) { [t setSettleCount:0]; [t performMenuAction:@"showFindAndAsk:" tag:-1]; }]];
    [steps addObject:[SKAskSelfTest wait:@"ask bar back and settled" timeout:5.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barSettled]; }]];
    [steps addObject:[SKAskSelfTest action:@"after menu swap" run:^(SKAskSelfTest *t) {
        [t markReference];
        [t setExpectBar:YES];
        [t check:[[t transcript] length] == [t transcriptLengthAtClose] name:@"transcript-kept-across-menu-swap" detail:[NSString stringWithFormat:@"%lu -> %lu", (unsigned long)[t transcriptLengthAtClose], (unsigned long)[[t transcript] length]]];
        [t checkWindowFrameSinceAsk];
        SKSTLog(@"INFO %@ first responder after Cmd+Shift+F: %@", [t scn], [[[t window] firstResponder] className]);
        [t performMenuAction:@"showFindAndAsk:" tag:-1]; // again, with the bar shown: should just focus the field
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"after second Cmd+Shift+F" run:^(SKAskSelfTest *t) { [t check:[t barIsInWindow] name:@"cmd-shift-f-with-bar-shown-keeps-it" detail:@""]; }]];
    [self addScenario:@"menu-find-and-ask-swap" timeout:20.0 steps:steps];

    // a second document window
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"open a second document" run:^(SKAskSelfTest *t) { [t setTranscriptLengthAtClose:[[t transcript] length]]; [t openSecondDocument]; }]];
    [steps addObject:[SKAskSelfTest wait:@"second window" timeout:15.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [[t secondWindow] isVisible]; }]];
    [steps addObject:[SKAskSelfTest action:@"open the bar in the second window" run:^(SKAskSelfTest *t) {
        SKMainWindowController *second = [[t secondWindow] windowController];
        if ([second isKindOfClass:[SKMainWindowController class]])
            [second showFindAskBar];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.5]];
    [steps addObject:[SKAskSelfTest action:@"check both windows" run:^(SKAskSelfTest *t) {
        NSWindow *second = [t secondWindow];
        NSView *secondBar = SKSTFindView([[second contentView] superview], SKSTBarID);
        [t check:secondBar != nil name:@"second-window-has-its-own-bar" detail:@""];
        [t check:[t barIsInWindow] name:@"first-window-bar-unaffected" detail:@""];
        [t check:[[t transcript] length] == [t transcriptLengthAtClose] name:@"first-window-transcript-unaffected" detail:@""];
        [second performClose:nil];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"second window closed" timeout:5.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [[t secondWindow] isVisible] == NO; }]];
    [steps addObject:[SKAskSelfTest action:@"refocus first window" run:^(SKAskSelfTest *t) { [[t window] makeKeyAndOrderFront:nil]; }]];
    [self addScenario:@"second-window" timeout:35.0 steps:steps];

    [self buildPageImageScenarios];
    [self buildClaudePagesScenarios];
    // round 6: Claude reads more of the document (tools)
    [self buildToolScenarios];

    // close for good
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest closeWith:@"remove: (Done)" action:^(SKAskSelfTest *t) { [[t askController] remove:nil]; } expectClosed:YES]];
    [self addScenario:@"close" timeout:15.0 steps:steps];
}

#pragma mark Page images

// The value of -SKAskPageImagesMode given at launch (run-selftest.sh passes 0), restored at the end.
static id SKSTOriginalModeArgument = nil;
// The value of -SKAskWorkPagesMode given at launch (run-selftest.sh passes 0).
static id SKSTOriginalWorkPagesArgument = nil;
// The value of -SKAskReadingMode given at launch (run-selftest.sh passes 0).
static id SKSTOriginalReadingArgument = nil;
// The answer height the user had saved before the run (removed for the run, put back at the end).
static id SKSTOriginalFraction = nil;

// +[SKAskSettings pageImagesMode] looked up at run time, so that this file
// does not depend on the new API to compile; -1 when it is not there.
- (NSInteger)reportedPageImagesMode {
    return [self reportedIntegerSetting:@"pageImagesMode"];
}

- (NSInteger)reportedIntegerSetting:(NSString *)getter {
    Class settings = NSClassFromString(@"SKAskSettings");
    SEL selector = NSSelectorFromString(getter);
    if (settings == Nil || [settings respondsToSelector:selector] == NO)
        return -1;
    NSInteger (*function)(id, SEL) = (NSInteger (*)(id, SEL))[settings methodForSelector:selector];
    return function ? function(settings, selector) : -1;
}

// Changes the mode in the launch-argument domain only. That domain is kept in
// memory and outranks stored defaults, so nothing is written to the user's
// preferences (not even on a developer's Mac), and a crash leaves nothing behind.
- (BOOL)setPageImagesMode:(NSInteger)mode {
    return [self setLaunchArgument:SKSTPageImagesModeKey integer:mode getter:@"pageImagesMode"];
}

- (BOOL)setWorkPagesMode:(NSInteger)mode {
    return [self setLaunchArgument:SKSTWorkPagesModeKey integer:mode getter:@"workPagesMode"];
}

- (BOOL)setLaunchArgument:(NSString *)key integer:(NSInteger)mode getter:(NSString *)getter {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *arguments = [[defaults volatileDomainForName:NSArgumentDomain] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (mode < 0)
        [arguments removeObjectForKey:key];
    else
        [arguments setObject:[NSNumber numberWithInteger:mode] forKey:key];
    @try {
        [defaults removeVolatileDomainForName:NSArgumentDomain];
        [defaults setVolatileDomain:arguments forName:NSArgumentDomain];
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ changing the argument domain raised %@", [self scn], SKSTOneLine([exception description], 300));
        return NO;
    }
    [self setModeChanged:YES];
    id stored = [defaults objectForKey:key];
    NSInteger read = [stored respondsToSelector:@selector(integerValue)] ? [stored integerValue] : -1;
    NSInteger reported = [self reportedIntegerSetting:getter];
    SKSTLog(@"MODE %@ %@ set to %ld in the argument domain (nothing stored); user defaults now read %@; +[SKAskSettings %@] reports %ld", [self scn], key, (long)mode, stored ?: @"(unset)", getter, (long)reported);
    if (mode < 0)
        return stored == nil;
    return read == mode && (reported == mode || reported == -1);
}

// Both modes (page images, Claude's pages) back to their launch values.
- (void)restorePageImagesMode {
    id original = SKSTOriginalModeArgument;
    BOOL ok = [self setPageImagesMode:[original respondsToSelector:@selector(integerValue)] ? [original integerValue] : -1];
    id originalWork = SKSTOriginalWorkPagesArgument;
    BOOL okWork = [self setWorkPagesMode:[originalWork respondsToSelector:@selector(integerValue)] ? [originalWork integerValue] : -1];
    [self restoreReadingMode];
    [self setModeChanged:NO];
    SKSTLog(@"MODE %@ modes restored to the launch values: page images %@ (%@), Claude's pages %@ (%@)", [self scn], original ?: @"(none: Automatic)", ok ? @"ok" : @"NOT CONFIRMED", originalWork ?: @"(none: Automatic)", okWork ? @"ok" : @"NOT CONFIRMED");
}

+ (SKSTStep)setMode:(NSInteger)mode name:(NSString *)name {
    return [self action:[@"page images mode " stringByAppendingString:name] run:^(SKAskSelfTest *t) {
        if ([t setPageImagesMode:mode] == NO)
            [t skipScenario:[NSString stringWithFormat:@"could not set the page images mode to %@ (see the MODE line)", name]];
    }];
}

- (void)goToPageIndex:(NSUInteger)index {
    PDFView *pdf = [self pdfView];
    PDFDocument *document = [pdf document];
    PDFPage *page = index < [document pageCount] ? [document pageAtIndex:index] : nil;
    if (page)
        [pdf goToPage:page];
    SKSTLog(@"STEP %@ go to page index %lu (%@): current page now %@ of %lu", [self scn], (unsigned long)index, page ? [page label] : @"no such page", [[pdf currentPage] label] ?: @"?", (unsigned long)[document pageCount]);
}

+ (NSArray<SKSTStep> *)goToPageIndex:(NSUInteger)index {
    return @[[self action:[NSString stringWithFormat:@"go to page index %lu", (unsigned long)index] run:^(SKAskSelfTest *t) { [t goToPageIndex:index]; }],
             [self sleep:0.5]];
}

// expectation: "none", "some", "only:<label>" or "has:<label>"
+ (NSArray<SKSTStep> *)expectPageImages:(NSString *)expectation {
    return @[
        [self action:@"ask the replay server which page images the question carried" run:^(SKAskSelfTest *t) {
            [t setServerCount:-1];
            [t setServerImages:nil];
            [t setServerImageProblems:nil];
            [t setServerImageSizes:nil];
            [t queryServerCount];
        }],
        [self wait:@"request count" timeout:6.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t countInFlight] == NO && [t serverCount] != -1; }],
        [self action:@"check page images" run:^(SKAskSelfTest *t) { [t checkPageImages:expectation]; }]];
}

- (void)checkPageImages:(NSString *)expectation {
    NSArray *labels = [self serverImages];
    NSArray *problems = [self serverImageProblems];
    NSString *list = [NSString stringWithFormat:@"[%@]", [labels componentsJoinedByString:@", "] ?: @""];
    SKSTLog(@"PIX %@ requests=%ld images=%lu pages=%@ sizes=[%@] problems=%@ expected=%@ (%@)", [self scn], (long)[self serverCount], (unsigned long)[labels count], list, [[self serverImageSizes] componentsJoinedByString:@", "] ?: @"",
            [problems count] ? [problems componentsJoinedByString:@"; "] : @"none", expectation, [self lastAskTag]);
    if ([self serverCount] <= 0 || labels == nil) {
        [self fail:@"page-images-server-answer" detail:[NSString stringWithFormat:@"no answer from the replay server about %@ (count %ld)", [self lastAskTag], (long)[self serverCount]]];
        return;
    }
    // Page 7 is the figure page with very little text. In this small document
    // every page is retrieved, and with semantic search every passage ranks,
    // so rule 3 may attach it to any question: say so where it explains a FAIL.
    NSString *sparseNote = [labels containsObject:@"7"] || [labels containsObject:@"8"] ? @" (7 and 8 are the sparse pages: rule 3 fired although the question is not about them)" : @"";
    if ([expectation isEqualToString:@"none"]) {
        [self check:[labels count] == 0 name:@"page-images-none" detail:[list stringByAppendingString:sparseNote]];
        return;
    }
    [self check:[labels count] > 0 name:@"page-images-sent" detail:list];
    [self check:[problems count] == 0 name:@"page-images-valid" detail:[problems count] ? [problems componentsJoinedByString:@"; "] : list];
    if ([expectation hasPrefix:@"only:"]) {
        NSString *label = [expectation substringFromIndex:5];
        [self check:[labels isEqualToArray:@[label]] name:@"page-images-exactly-current-page" detail:[NSString stringWithFormat:@"%@, expected [%@]%@", list, label, sparseNote]];
    } else if ([expectation hasPrefix:@"has:"]) {
        NSString *label = [expectation substringFromIndex:4];
        [self check:[labels containsObject:label] name:@"page-images-include-sparse-page" detail:[NSString stringWithFormat:@"%@, expected page %@ among them", list, label]];
    }
}

// The image of a page shown landscape (/Rotate 90) must be wider than high.
- (void)checkLandscapeImageOfPage:(NSString *)label {
    NSString *size = nil;
    for (NSString *item in [self serverImageSizes]) {
        if ([item hasPrefix:[label stringByAppendingString:@":"]])
            size = [item substringFromIndex:[label length] + 1];
    }
    NSArray *parts = [size componentsSeparatedByString:@"x"];
    NSInteger width = [parts count] == 2 ? [[parts objectAtIndex:0] integerValue] : 0, height = [parts count] == 2 ? [[parts objectAtIndex:1] integerValue] : 0;
    SKSTLog(@"PIX %@ image of page %@: %ld x %ld px", [self scn], label, (long)width, (long)height);
    [self check:width > height && height > 0 name:@"page-image-landscape" detail:[NSString stringWithFormat:@"page %@ image %@ (the page is shown landscape)", label, size ?: @"not sent"]];
    [self check:MAX(width, height) >= 1300 && MAX(width, height) <= 1500 name:@"page-image-long-edge" detail:[NSString stringWithFormat:@"%ld x %ld px, long edge expected about 1400", (long)width, (long)height]];
}

// Ranges of the links in the page footer of the last answer (after its question's tag).
- (NSArray<NSValue *> *)pageFooterLinkRanges {
    NSTextStorage *storage = [[self answerTextView] textStorage];
    NSString *text = [storage string];
    NSString *tag = [self lastAskTag];
    NSRange tagRange = [tag length] > 0 ? [text rangeOfString:tag options:NSLiteralSearch | NSBackwardsSearch] : NSMakeRange(NSNotFound, 0);
    NSUInteger start = tagRange.location == NSNotFound ? 0 : tagRange.location;
    NSRange footer = [text rangeOfString:SKSTPageFooterText options:NSLiteralSearch | NSCaseInsensitiveSearch range:NSMakeRange(start, [text length] - start)];
    NSMutableArray *ranges = [NSMutableArray array];
    if (footer.location == NSNotFound)
        return ranges;
    [storage enumerateAttribute:NSLinkAttributeName inRange:NSMakeRange(footer.location, [storage length] - footer.location) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value)
            [ranges addObject:[NSValue valueWithRange:range]];
    }];
    return ranges;
}

- (void)checkPageFooter:(BOOL)expected {
    NSString *segment = [self currentExchangeText];
    BOOL present = SKSTContains(segment, SKSTPageFooterText);
    NSArray *links = [self pageFooterLinkRanges];
    NSRange footer = [segment rangeOfString:SKSTPageFooterText options:NSLiteralSearch | NSCaseInsensitiveSearch];
    SKSTLog(@"PIX %@ footer present=%d links=%lu text=%@", [self scn], present, (unsigned long)[links count], footer.location == NSNotFound ? @"-" : SKSTOneLine([segment substringFromIndex:footer.location], 160));
    if (expected) {
        [self check:present name:@"page-footer-shown" detail:[NSString stringWithFormat:@"\"%@\" in the answer; tail: %@", SKSTPageFooterText, SKSTTail(segment, 160)]];
        [self check:[links count] > 0 name:@"page-footer-has-page-links" detail:[NSString stringWithFormat:@"%lu links", (unsigned long)[links count]]];
    } else {
        [self check:present == NO name:@"page-footer-absent" detail:SKSTTail(segment, 160)];
    }
}

static NSString *SKSTDigits(NSString *string) {
    NSString *digits = [[string componentsSeparatedByCharactersInSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]] componentsJoinedByString:@""];
    return [digits length] > 0 ? digits : nil;
}

// Clicks a footer link to a page other than the current one (the last such link).
- (void)clickPageFooterLink {
    NSTextView *textView = [self answerTextView];
    NSTextStorage *storage = [textView textStorage];
    NSArray *links = [self pageFooterLinkRanges];
    if ([links count] == 0) {
        [self skipScenario:@"no page link in the footer of the last answer"];
        return;
    }
    NSString *current = [[[self pdfView] currentPage] label];
    NSRange chosen = [[links lastObject] rangeValue];
    for (NSValue *value in [links reverseObjectEnumerator]) {
        NSRange range = [value rangeValue];
        if ([SKSTDigits([[storage string] substringWithRange:range]) isEqualToString:current] == NO) {
            chosen = range;
            break;
        }
    }
    NSString *linkText = [[storage string] substringWithRange:chosen];
    id link = [storage attribute:NSLinkAttributeName atIndex:chosen.location effectiveRange:NULL];
    [self setKeyPath:SKSTDigits(linkText) ?: @""];
    SKSTLog(@"STEP %@ clicking footer link \"%@\" (%@) at %lu; current page %@", [self scn], SKSTOneLine(linkText, 40), SKSTOneLine([link description], 80), (unsigned long)chosen.location, current ?: @"?");
    [textView clickedOnLink:link atIndex:chosen.location];
}

- (void)buildPageImageScenarios {
    // None of these questions or markers may contain a visual word except
    // where intended: the client looks for words such as figure, chart,
    // diagram or image (which is why the markers say PIX).
    // The SKTEST-<NAME> token is also searched as a word (Kestrel, ferry):
    // only the questions about pages 7 and 8 use those names.
    NSString *ordinaryQ = @"SKTEST-SHORT SKEXPECT-NOPIX How many keepers lived at the lighthouse station?";
    NSString *visualQ = @"SKTEST-KESTREL SKEXPECT-PIX What does the diagram of rainfall at Kestrel Bay show?";
    NSString *currentQ = @"SKTEST-GLANCE SKEXPECT-ONLYPIXPAGE-3 What does this page say?";
    NSString *sparseQ = @"SKTEST-KESTREL SKEXPECT-PIXPAGE-7 Which month was the wettest at Kestrel Bay?";
    NSString *rotatedQ = @"SKTEST-FERRY SKEXPECT-PIXPAGE-8 SKEXPECT-LANDSCAPE-8 When does the Quillon ferry leave the north jetty?";
    NSString *neverQ = @"SKTEST-KESTREL SKEXPECT-NOPIX What does the chart of rainfall at Kestrel Bay show?";
    NSString *alwaysQ = @"SKTEST-SHORT SKEXPECT-PIX How many keepers lived at the lighthouse station?";
    NSMutableArray *steps;

    // ordinary question: no images, no footer
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:0]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:ordinaryQ label:@"ordinary (no page images)" timeout:15.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectPageImages:@"none"]];
    [steps addObject:[SKAskSelfTest action:@"no page footer" run:^(SKAskSelfTest *t) { [t checkPageFooter:NO]; }]];
    [self addScenario:@"pix-ordinary" timeout:40.0 steps:steps];

    // visual question: images and the footer
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:0]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:visualQ label:@"visual (page images)" timeout:15.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectPageImages:@"some"]];
    [steps addObject:[SKAskSelfTest action:@"page footer" run:^(SKAskSelfTest *t) {
        [t checkPageFooter:YES];
        [t logTranscript:@"visual answer"];
        [t snapshot:@"answer-with-page-footer"];
    }]];
    [self addScenario:@"pix-visual" timeout:40.0 steps:steps];

    // a link in that footer goes to its page
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:0]];
    [steps addObject:[SKAskSelfTest action:@"click a page link in the footer" run:^(SKAskSelfTest *t) { [t clickPageFooterLink]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"page after the click" run:^(SKAskSelfTest *t) {
        NSString *now = [[[t pdfView] currentPage] label];
        NSString *expected = [t keyPath];
        SKSTLog(@"PIX %@ after the footer link: current page %@, link page %@", [t scn], now ?: @"?", [expected length] ? expected : @"(no number in the link text)");
        if ([expected length] > 0)
            [t check:[now isEqualToString:expected] name:@"page-footer-link-goes-to-page" detail:[NSString stringWithFormat:@"current page %@, link to page %@", now ?: @"?", expected]];
        else
            [t check:[now isEqualToString:@"1"] == NO name:@"page-footer-link-goes-to-page" detail:[NSString stringWithFormat:@"current page %@ (was 1)", now ?: @"?"]];
        [t check:[t barIsInWindow] name:@"bar-still-shown-after-page-link" detail:@""];
    }]];
    [self addScenario:@"pix-footer-link" timeout:20.0 steps:steps];

    // "this page" with the reader on page 3: exactly that page's image
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:2]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:currentQ label:@"this page (page 3)" timeout:15.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectPageImages:@"only:3"]];
    [self addScenario:@"pix-reader-page" timeout:40.0 steps:steps];

    // best passage on the figure page (very little text): its image
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:0]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:sparseQ label:@"sparse figure page" timeout:15.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectPageImages:@"has:7"]];
    [self addScenario:@"pix-sparse-page" timeout:40.0 steps:steps];

    // the rotated page (/Rotate 90, crop box not at the origin): its image, landscape
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:0]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:rotatedQ label:@"rotated sparse page" timeout:15.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectPageImages:@"has:8"]];
    [steps addObject:[SKAskSelfTest action:@"landscape image" run:^(SKAskSelfTest *t) { [t checkLandscapeImageOfPage:@"8"]; }]];
    [self addScenario:@"pix-rotated-page" timeout:40.0 steps:steps];

    // mode Never with a visual question: no images
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:0]];
    [steps addObject:[SKAskSelfTest setMode:2 name:@"Never"]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:neverQ label:@"visual, mode Never" timeout:15.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectPageImages:@"none"]];
    [steps addObject:[SKAskSelfTest action:@"restore Automatic" run:^(SKAskSelfTest *t) { [t restorePageImagesMode]; }]];
    [self addScenario:@"pix-mode-never" timeout:40.0 steps:steps];

    // mode Always with an ordinary question: images
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest goToPageIndex:0]];
    [steps addObject:[SKAskSelfTest setMode:1 name:@"Always"]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:alwaysQ label:@"ordinary, mode Always" timeout:15.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectPageImages:@"some"]];
    [steps addObject:[SKAskSelfTest action:@"restore Automatic" run:^(SKAskSelfTest *t) { [t restorePageImagesMode]; }]];
    [self addScenario:@"pix-mode-always" timeout:40.0 steps:steps];
}

#pragma mark Claude's pages (round 4)

// Messages to API that other agents are writing in parallel: looked up at run
// time, so that this file compiles whatever their final names are.
static id SKSTCall(id target, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (target == nil || [target respondsToSelector:selector] == NO)
        return nil;
    id (*function)(id, SEL) = (id (*)(id, SEL))[target methodForSelector:selector];
    return function ? function(target, selector) : nil;
}

static BOOL SKSTCallVoid(id target, NSString *name, id argument) {
    SEL selector = NSSelectorFromString(name);
    if (target == nil || [target respondsToSelector:selector] == NO)
        return NO;
    if ([name hasSuffix:@":"]) {
        void (*function)(id, SEL, id) = (void (*)(id, SEL, id))[target methodForSelector:selector];
        if (function)
            function(target, selector, argument);
    } else {
        void (*function)(id, SEL) = (void (*)(id, SEL))[target methodForSelector:selector];
        if (function)
            function(target, selector);
    }
    return YES;
}

static BOOL SKSTClassBool(NSString *className, NSString *name, BOOL fallback) {
    Class aClass = NSClassFromString(className);
    SEL selector = NSSelectorFromString(name);
    if (aClass == Nil || [aClass respondsToSelector:selector] == NO)
        return fallback;
    BOOL (*function)(id, SEL) = (BOOL (*)(id, SEL))[aClass methodForSelector:selector];
    return function ? function(aClass, selector) : fallback;
}

static double SKSTClassDouble(NSString *className, NSString *name, double fallback) {
    Class aClass = NSClassFromString(className);
    SEL selector = NSSelectorFromString(name);
    if (aClass == Nil || [aClass respondsToSelector:selector] == NO)
        return fallback;
    double (*function)(id, SEL) = (double (*)(id, SEL))[aClass methodForSelector:selector];
    return function ? function(aClass, selector) : fallback;
}

// A page of PDF data rendered into an RGB bitmap, `pixelWidth` wide, the top
// of the page first, at most `maxPixelHeight` high.
static NSBitmapImageRep *SKSTRenderPDFPage(PDFPage *page, CGFloat pixelWidth, CGFloat maxPixelHeight) {
    NSRect box = [page boundsForBox:kPDFDisplayBoxMediaBox];
    if (page == nil || NSWidth(box) < 1.0 || NSHeight(box) < 1.0)
        return nil;
    CGFloat scale = pixelWidth / NSWidth(box);
    NSInteger width = (NSInteger)round(pixelWidth);
    NSInteger height = (NSInteger)MIN(round(NSHeight(box) * scale), maxPixelHeight);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext *context = rep ? [NSGraphicsContext graphicsContextWithBitmapImageRep:rep] : nil;
    CGContextRef cg = [context CGContext];
    if (cg == NULL)
        return nil;
    CGContextSaveGState(cg);
    CGContextSetRGBFillColor(cg, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(cg, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height));
    // the top of the page at the top of the bitmap
    CGContextTranslateCTM(cg, 0.0, (CGFloat)height - NSHeight(box) * scale);
    CGContextScaleCTM(cg, scale, scale);
    CGContextTranslateCTM(cg, -NSMinX(box), -NSMinY(box));
    [page drawWithBox:kPDFDisplayBoxMediaBox toContext:cg];
    CGContextRestoreGState(cg);
    return rep;
}

// Share of pixels that are not (nearly) white.
static double SKSTInkShare(NSBitmapImageRep *rep) {
    unsigned char *data = [rep bitmapData];
    NSInteger width = [rep pixelsWide], height = [rep pixelsHigh], bytesPerRow = [rep bytesPerRow], samples = [rep samplesPerPixel];
    if (data == NULL || width <= 0 || height <= 0 || samples < 3)
        return -1.0;
    NSUInteger ink = 0;
    for (NSInteger y = 0; y < height; y++) {
        unsigned char *row = data + y * bytesPerRow;
        for (NSInteger x = 0; x < width; x++) {
            unsigned char *pixel = row + x * samples;
            if (MIN(pixel[0], MIN(pixel[1], pixel[2])) < 230)
                ink++;
        }
    }
    return (double)ink / (double)(width * height);
}

- (BOOL)typesetterAvailable {
    return SKSTClassBool(@"SKAskPageTypesetter", @"isAvailable", NO);
}

+ (SKSTStep)requireTypesetter {
    return [self action:@"typesetter available?" run:^(SKAskSelfTest *t) {
        if ([t typesetterAvailable] == NO)
            [t skipScenario:@"+[SKAskPageTypesetter isAvailable] is NO or the class is missing: Claude's pages are off"];
    }];
}

- (id)askSession {
    @try {
        return [[self askController] valueForKey:@"session"];
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ valueForKey:session raised %@", [self scn], SKSTOneLine([exception description], 200));
        return nil;
    }
}

- (NSArray *)sessionWorkPages {
    @try {
        id pages = [[self askSession] valueForKey:@"workPages"];
        return [pages isKindOfClass:[NSArray class]] ? pages : nil;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ valueForKey:workPages raised %@", [self scn], SKSTOneLine([exception description], 200));
        return nil;
    }
}

- (BOOL)workPagesSettled:(NSUInteger)count {
    NSArray *pages = [self sessionWorkPages];
    if ([pages count] < count)
        return NO;
    for (SKAskWorkPage *page in pages) {
        if ([page state] == SKAskWorkPageStatePending)
            return NO;
    }
    return YES;
}

- (NSString *)describeWorkPages {
    NSMutableArray *items = [NSMutableArray array];
    for (SKAskWorkPage *page in [self sessionWorkPages]) {
        NSString *state = [page state] == SKAskWorkPageStateReady ? @"Ready" : [page state] == SKAskWorkPageStateFailed ? @"Failed" : @"Pending";
        [items addObject:[NSString stringWithFormat:@"#%lu \"%@\" %@ pdf=%lu bytes%@", (unsigned long)[page number], [page title], state, (unsigned long)[[page PDFData] length], [page error] ? [@" error=" stringByAppendingString:SKSTOneLine([[page error] localizedDescription], 120)] : @""]];
    }
    return [items count] ? [items componentsJoinedByString:@"; "] : @"none";
}

+ (SKSTStep)waitForWorkPages:(NSUInteger)count {
    return [self wait:[NSString stringWithFormat:@"%lu work page(s) typeset (Ready or Failed)", (unsigned long)count] timeout:25.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t workPagesSettled:count]; }];
}

#pragma mark Answer height (round 4)

- (double)answerHeightFraction {
    return SKSTClassDouble(@"SKAskSettings", @"answerHeightFraction", SKST_DEFAULT_ANSWER_FRACTION);
}

- (id)storedAnswerHeightFraction {
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier];
    return bundle ? [[[NSUserDefaults standardUserDefaults] persistentDomainForName:bundle] objectForKey:SKSTAnswerHeightFractionKey] : nil;
}

// The cap test needs the default height. A value the user saved is put aside
// for the run and written back at the end (on a developer's Mac; on CI there
// is none). If the run crashes in between, the user's value stays removed.
- (void)clearStoredAnswerHeight {
    SKSTOriginalFraction = [self storedAnswerHeightFraction];
    if (SKSTOriginalFraction)
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKSTAnswerHeightFractionKey];
    SKSTLog(@"FRACTION stored answer height before the run: %@ (removed for the run, restored at the end); argument: %@", SKSTOriginalFraction ?: @"(none)", SKSTArgument(SKSTAnswerHeightFractionKey) ?: @"(none)");
}

- (void)restoreStoredAnswerHeight {
    id now = [self storedAnswerHeightFraction];
    if (SKSTOriginalFraction)
        [[NSUserDefaults standardUserDefaults] setObject:SKSTOriginalFraction forKey:SKSTAnswerHeightFractionKey];
    else if (now)
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKSTAnswerHeightFractionKey];
    SKSTLog(@"FRACTION stored answer height at the end: %@, put back: %@", now ?: @"(none)", SKSTOriginalFraction ?: @"(none)");
}

// What the bar should show for `fraction` with a text taller than the cap:
// round(fraction x H), clamped (round 7) between the floor and the room from
// the panel's top to the bottom of the bar's superview (Skim's
// centerContentView, height H) less what is kept free there.
- (CGFloat)expectedAnswerHeightForFraction:(double)fraction contentHeight:(CGFloat *)contentHeight {
    NSView *area = [self barSubview:SKSTAreaID];
    NSView *superview = [[self barView] superview];
    if (superview == nil || area == nil || [area window] == nil)
        return NAN;
    NSRect bounds = [superview bounds];
    CGFloat height = NSHeight(bounds);
    NSRect areaRect = [superview convertRect:[area frame] fromView:[area superview]];
    CGFloat below = [superview isFlipped] ? NSMaxY(bounds) - NSMinY(areaRect) : NSMaxY(areaRect) - NSMinY(bounds);
    CGFloat maximum = floor(MIN(height, MAX(0.0, below - SKST_ANSWER_BOTTOM_RESERVE)));
    CGFloat minimum = MIN([self answerFloorHeight:NULL], maximum);
    if (contentHeight)
        *contentHeight = height;
    return MAX(minimum, MIN(round(fraction * height), maximum));
}

- (CGFloat)answerAreaHeight {
    NSView *area = [self barSubview:SKSTAreaID];
    return [area window] && [area isHiddenOrHasHiddenAncestor] == NO ? NSHeight([area frame]) : 0.0;
}

- (void)checkAnswerHeightIsCap:(NSString *)name fraction:(double)fraction {
    CGFloat contentHeight = 0.0;
    CGFloat expected = [self expectedAnswerHeightForFraction:fraction contentHeight:&contentHeight];
    CGFloat height = [self answerAreaHeight];
    CGFloat textHeight = NSHeight([[self answerTextView] frame]);
    SKSTLog(@"HEIGHT %@ %@: panel %.1f, expected %.1f (fraction %.3f of content %.1f = %.1f, unclamped round %.0f), text %.1f, stored %@", [self scn], name, height, expected, fraction, contentHeight, fraction * contentHeight, round(fraction * contentHeight), textHeight, [self storedAnswerHeightFraction] ?: @"(none)");
    if (textHeight < expected)
        SKSTLog(@"INFO %@ the text (%.1f) is shorter than the cap (%.1f): the panel is the text's height", [self scn], textHeight, expected);
    CGFloat target = MIN(expected, MAX(textHeight, 0.0));
    [self check:SKSTIsNaN(expected) == NO && fabs(height - target) <= 1.5 name:name detail:[NSString stringWithFormat:@"panel %.1f, expected %.1f (%.3f x %.1f, clamped; text %.1f)", height, target, fraction, contentHeight, textHeight]];
}

// Real mouse events through the window (the window need not be key: the
// handle accepts the first mouse). distance > 0: down, so the panel grows.
- (BOOL)sendMouseToResizeHandleDragBy:(CGFloat)distance clickCount:(NSInteger)clicks {
    NSWindow *w = [self window];
    NSView *handle = [self barSubview:SKSTResizeHandleID];
    if (handle == nil || [handle window] != w) {
        [self fail:@"resize-handle-present" detail:@"no view with identifier SKAskResizeHandle in the window"];
        return NO;
    }
    NSPoint start = [handle convertPoint:NSMakePoint(NSMidX([handle bounds]), NSMidY([handle bounds])) toView:nil];
    NSView *frameView = [[w contentView] superview];
    NSView *hit = [frameView hitTest:start];
    SKSTLog(@"STEP %@ handle %@ at window point %.1f,%.1f; hit test there: %@(%@)", [self scn], SKSTRectString([self windowRectOfView:handle]), start.x, start.y, [hit className], [hit identifier] ?: @"-");
    [self check:hit == handle || [hit isDescendantOf:handle] name:@"resize-handle-receives-clicks" detail:[NSString stringWithFormat:@"hit test at the handle's centre: %@(%@)", [hit className], [hit identifier] ?: @"-"]];
    NSInteger number = [w windowNumber];
    NSTimeInterval time = [[NSProcessInfo processInfo] systemUptime];
    NSEvent *(^mouse)(NSEventType, NSPoint, NSInteger) = ^NSEvent *(NSEventType type, NSPoint point, NSInteger count) {
        return [NSEvent mouseEventWithType:type location:point modifierFlags:0 timestamp:time windowNumber:number context:nil eventNumber:0 clickCount:count pressure:type == NSEventTypeLeftMouseUp ? 0.0f : 1.0f];
    };
    [w sendEvent:mouse(NSEventTypeLeftMouseDown, start, clicks)];
    NSPoint end = start;
    if (clicks == 1) {
        for (NSInteger i = 1; i <= 4; i++) {
            end = NSMakePoint(start.x, start.y - distance * (CGFloat)i / 4.0);
            [w sendEvent:mouse(NSEventTypeLeftMouseDragged, end, 1)];
        }
    }
    [w sendEvent:mouse(NSEventTypeLeftMouseUp, end, clicks)];
    return YES;
}

// The same drag through the handle's delegate (the bar), if real events did nothing.
- (void)dragResizeHandleViaDelegateBy:(CGFloat)distance {
    id controller = [self askController];
    NSView *handle = [self barSubview:SKSTResizeHandleID];
    SEL dragSelector = NSSelectorFromString(@"resizeHandle:didDragByDistance:");
    if ([controller respondsToSelector:dragSelector] == NO || handle == nil) {
        SKSTLog(@"WARN %@ the bar does not implement resizeHandle:didDragByDistance:", [self scn]);
        return;
    }
    SKSTCallVoid(controller, @"resizeHandleDidBeginDragging:", handle);
    void (*drag)(id, SEL, id, CGFloat) = (void (*)(id, SEL, id, CGFloat))[controller methodForSelector:dragSelector];
    if (drag)
        drag(controller, dragSelector, handle, distance);
    SKSTCallVoid(controller, @"resizeHandleDidEndDragging:", handle);
    SKSTLog(@"STEP %@ dragged by %.0f through the handle's delegate", [self scn], distance);
}

#pragma mark Side pane, list and overlay (round 4)

- (NSView *)windowViewWithIdentifier:(NSString *)identifier {
    return SKSTFindView([self windowRootView], identifier);
}

- (BOOL)viewIsShown:(NSView *)view {
    if (view == nil || [view window] != [self window] || [view isHiddenOrHasHiddenAncestor] || [view alphaValue] < 0.01)
        return NO;
    NSRect r = [self windowRectOfView:view];
    return NSWidth(r) >= 10.0 && NSHeight(r) >= 10.0 && NSIsEmptyRect([view visibleRect]) == NO;
}

- (BOOL)leftPaneOpen {
    return [[self windowController] leftSidePaneIsOpen];
}

- (void)toggleLeftPane {
    SKSTLog(@"STEP %@ toggle the left side pane (open=%d before)", [self scn], [self leftPaneOpen]);
    [[self windowController] toggleLeftSidePane:nil];
}

- (NSString *)leftPaneStateDescription {
    NSInteger state = -1;
    @try {
        state = [[[self windowController] valueForKey:@"leftSidePaneState"] integerValue];
    }
    @catch (id exception) {
    }
    return [NSString stringWithFormat:@"open=%d state=%ld", [self leftPaneOpen], (long)state];
}

// The list may carry the identifier itself or on its scroll view.
- (NSTableView *)pagesTableView {
    NSView *view = [self windowViewWithIdentifier:SKSTPagesTableID];
    if ([view isKindOfClass:[NSTableView class]])
        return (NSTableView *)view;
    return view ? SKSTFindViewOfClass(view, [NSTableView class]) : nil;
}

- (NSInteger)pagesRowCount {
    NSTableView *table = [self pagesTableView];
    if (table)
        return [table numberOfRows];
    NSView *view = [self windowViewWithIdentifier:SKSTPagesTableID];
    NSCollectionView *collection = [view isKindOfClass:[NSCollectionView class]] ? (NSCollectionView *)view : (view ? SKSTFindViewOfClass(view, [NSCollectionView class]) : nil);
    if (collection && [collection numberOfSections] > 0)
        return [collection numberOfItemsInSection:0];
    return -1;
}

- (void)logPagesList:(NSString *)moment {
    NSView *list = [self windowViewWithIdentifier:SKSTPagesTableID];
    NSView *empty = [self windowViewWithIdentifier:SKSTPagesEmptyID];
    NSTableView *table = [self pagesTableView];
    SKSTLog(@"PANE %@ [%@] pane %@; list %@ shown=%d rows=%ld selected=%ld; empty label %@ shown=%d; session pages: %@", [self scn], moment, [self leftPaneStateDescription],
            list ? [list className] : @"MISSING", [self viewIsShown:list], (long)[self pagesRowCount], table ? (long)[table selectedRow] : -2L,
            empty ? [empty className] : @"MISSING", [self viewIsShown:empty], [self describeWorkPages]);
}

- (void)checkPagesTabWithRows:(NSInteger)rows {
    [self logPagesList:@"check"];
    NSView *list = [self windowViewWithIdentifier:SKSTPagesTableID];
    [self check:[self leftPaneOpen] && [self viewIsShown:list] name:@"pages-tab-selected" detail:[NSString stringWithFormat:@"%@, list shown=%d", [self leftPaneStateDescription], [self viewIsShown:list]]];
    [self check:[self pagesRowCount] == rows name:@"pages-rows" detail:[NSString stringWithFormat:@"%ld rows, expected %ld", (long)[self pagesRowCount], (long)rows]];
    NSTableView *table = [self pagesTableView];
    if (table && rows > 0)
        [self check:[table selectedRow] == rows - 1 name:@"pages-newest-row-selected" detail:[NSString stringWithFormat:@"selected row %ld of %ld", (long)[table selectedRow], (long)rows]];
}

- (SKAskWorkPage *)displayedWorkPage {
    id page = SKSTCall([self windowController], @"displayedAskWorkPage");
    return [page isKindOfClass:NSClassFromString(@"SKAskWorkPage")] ? page : nil;
}

- (BOOL)overlayIsShown {
    return [self viewIsShown:[self windowViewWithIdentifier:SKSTOverlayID]];
}

- (void)checkOverlayShownForPage:(SKAskWorkPage *)page how:(NSString *)how {
    NSView *overlay = [self windowViewWithIdentifier:SKSTOverlayID];
    NSRect o = [self windowRectOfView:overlay];
    NSRect pdf = [self windowRectOfView:[self pdfView]];
    NSRect strip = [self windowRectOfView:[self barSubview:SKSTStripID]];
    NSRect area = [self windowRectOfView:[self barSubview:SKSTAreaID]];
    SKSTLog(@"OVERLAY %@ [%@] overlay %@ shown=%d; pdf view %@; strip %@; answer area %@; displayed page %@", [self scn], how, SKSTRectString(o), [self overlayIsShown], SKSTRectString(pdf), SKSTRectString(strip), SKSTRectString(area), [[self displayedWorkPage] title] ?: @"nil");
    [self check:[self overlayIsShown] name:@"overlay-shown" detail:how];
    if ([self overlayIsShown] == NO)
        return;
    BOOL sides = fabs(NSMinX(o) - NSMinX(pdf)) <= 1.0 && fabs(NSMaxX(o) - NSMaxX(pdf)) <= 1.0 && fabs(NSMaxY(o) - NSMaxY(pdf)) <= 1.0;
    [self check:sides && NSMinY(o) >= NSMinY(pdf) - 1.0 name:@"overlay-covers-pdf-area" detail:[NSString stringWithFormat:@"overlay %@, pdf view %@", SKSTRectString(o), SKSTRectString(pdf)]];
    if (SKSTIsNaN(NSMinY(strip)) == NO)
        [self check:NSMinY(o) >= NSMaxY(strip) - 0.5 name:@"overlay-below-bar-strip" detail:[NSString stringWithFormat:@"overlay top %.1f, strip bottom %.1f", NSMinY(o), NSMaxY(strip)]];
    // the bar is still on top and usable: hit tests land in it, not in the overlay
    NSView *frameView = [[[self window] contentView] superview];
    NSControl *ask = [self askButton];
    if (ask) {
        NSPoint p = [ask convertPoint:NSMakePoint(NSMidX([ask bounds]), NSMidY([ask bounds])) toView:nil];
        NSView *hit = [frameView hitTest:p];
        [self check:hit == ask || [hit isDescendantOf:ask] name:@"bar-usable-over-overlay" detail:[NSString stringWithFormat:@"hit test on the ask/stop control: %@(%@)", [hit className], [hit identifier] ?: @"-"]];
    }
    NSView *areaView = [self barSubview:SKSTAreaID];
    if ([areaView window] && [areaView isHiddenOrHasHiddenAncestor] == NO && NSHeight([areaView bounds]) > 20.0) {
        NSPoint p = [areaView convertPoint:NSMakePoint(NSMidX([areaView bounds]), NSMidY([areaView bounds])) toView:nil];
        NSView *hit = [frameView hitTest:p];
        [self check:[hit isDescendantOf:areaView] name:@"answer-panel-above-overlay" detail:[NSString stringWithFormat:@"hit test in the answer panel: %@(%@)", [hit className], [hit identifier] ?: @"-"]];
    }
    // round 10: no header; the page on the document's ground at its zoom
    NSView *title = [self windowViewWithIdentifier:SKSTOverlayTitleID];
    NSView *close = [self windowViewWithIdentifier:SKSTOverlayCloseID];
    NSView *save = [self windowViewWithIdentifier:@"SKAskPageOverlaySaveButton"];
    [self check:title == nil && close == nil && save == nil name:@"overlay-has-no-header" detail:[NSString stringWithFormat:@"title %@, close %@, save %@", title ? @"PRESENT" : @"absent", close ? @"PRESENT" : @"absent", save ? @"PRESENT" : @"absent"]];
    [self checkOverlayMatchesDocument:how];
    NSView *pdfView = [self windowViewWithIdentifier:SKSTOverlayPDFID];
    PDFDocument *document = [pdfView isKindOfClass:[PDFView class]] ? [(PDFView *)pdfView document] : nil;
    if ([pdfView isKindOfClass:[PDFView class]]) {
        // not just a PDF view: one that shows the page (a blank overlay would pass the other checks)
        NSView *documentView = [(PDFView *)pdfView documentView];
        NSArray *visible = [(PDFView *)pdfView visiblePages];
        PDFPage *first = [document pageCount] > 0 ? [document pageAtIndex:0] : nil;
        [self check:NSWidth([documentView frame]) >= 100.0 && NSHeight([documentView frame]) >= 100.0 && first != nil && [visible containsObject:first] name:@"overlay-pdf-shows-page" detail:[NSString stringWithFormat:@"document view %@, visible pages %lu (page 0 %@)", NSStringFromRect([documentView frame]), (unsigned long)[visible count], first && [visible containsObject:first] ? @"among them" : @"NOT visible"]];
    }
    [self check:[self viewIsShown:pdfView] && [document pageCount] >= 1 name:@"overlay-shows-typeset-page" detail:[NSString stringWithFormat:@"%@ shown=%d pages=%lu", [pdfView className] ?: @"no SKAskPageOverlayPDFView", [self viewIsShown:pdfView], (unsigned long)[document pageCount]]];
    [self check:page == nil || [self displayedWorkPage] == page name:@"overlay-displayed-page" detail:[NSString stringWithFormat:@"displayedAskWorkPage %@", [[self displayedWorkPage] title] ?: @"nil"]];
}

// The open page looks like a page of the document (-[SKAskPageOverlayView
// matchDocumentView:]): same background, page breaks (and with them the
// shadow), interpolation, and zoom (auto-scaling, or the same scale factor).
- (void)checkOverlayMatchesDocument:(NSString *)how {
    PDFView *overlayPDF = (PDFView *)[self windowViewWithIdentifier:SKSTOverlayPDFID];
    PDFView *main = [self pdfView];
    if ([overlayPDF isKindOfClass:[PDFView class]] == NO || main == nil) {
        SKSTLog(@"OVERLAY %@ [%@] no overlay PDF view to compare with the document's", [self scn], how);
        return;
    }
    NSColor *a = [[overlayPDF backgroundColor] colorUsingColorSpace:[NSColorSpace genericRGBColorSpace]];
    NSColor *b = [[main backgroundColor] colorUsingColorSpace:[NSColorSpace genericRGBColorSpace]];
    BOOL sameGround = (a == nil && b == nil) || (a && b && fabs([a redComponent] - [b redComponent]) < 0.01 && fabs([a greenComponent] - [b greenComponent]) < 0.01 && fabs([a blueComponent] - [b blueComponent]) < 0.01 && fabs([a alphaComponent] - [b alphaComponent]) < 0.01);
    BOOL sameBreaks = [overlayPDF displaysPageBreaks] == [main displaysPageBreaks];
    BOOL sameZoom = [overlayPDF autoScales] == [main autoScales] && ([main autoScales] || fabs([overlayPDF scaleFactor] - [main scaleFactor]) <= 0.01 * MAX([main scaleFactor], 0.01));
    SKSTLog(@"OVERLAY %@ [%@] overlay vs document: background %@ / %@; page breaks %d / %d; autoScales %d / %d; scale %.3f / %.3f; interpolation %ld / %ld", [self scn], how, [a description] ?: @"nil", [b description] ?: @"nil", [overlayPDF displaysPageBreaks], [main displaysPageBreaks], [overlayPDF autoScales], [main autoScales], [overlayPDF scaleFactor], [main scaleFactor], (long)[overlayPDF interpolationQuality], (long)[main interpolationQuality]);
    [self check:sameGround name:@"overlay-on-document-ground" detail:[NSString stringWithFormat:@"%@ vs %@", [a description] ?: @"nil", [b description] ?: @"nil"]];
    [self check:sameBreaks && [overlayPDF interpolationQuality] == [main interpolationQuality] name:@"overlay-page-breaks-like-document" detail:[NSString stringWithFormat:@"page breaks %d / %d, interpolation %ld / %ld", [overlayPDF displaysPageBreaks], [main displaysPageBreaks], (long)[overlayPDF interpolationQuality], (long)[main interpolationQuality]]];
    [self check:sameZoom name:@"overlay-zoom-like-document" detail:[NSString stringWithFormat:@"autoScales %d / %d, scale %.3f / %.3f", [overlayPDF autoScales], [main autoScales], [overlayPDF scaleFactor], [main scaleFactor]]];
}

- (void)checkOverlayClosed:(NSString *)how {
    BOOL closed = [self overlayIsShown] == NO && [self displayedWorkPage] == nil;
    SKSTLog(@"OVERLAY %@ [after %@] shown=%d displayed=%@ pdf view shown=%d", [self scn], how, [self overlayIsShown], [[self displayedWorkPage] title] ?: @"nil", [self viewIsShown:[self pdfView]]);
    [self check:closed && [self viewIsShown:[self pdfView]] name:[NSString stringWithFormat:@"overlay-closed-by-%@", how] detail:[NSString stringWithFormat:@"overlay shown=%d, displayed page %@", [self overlayIsShown], [[self displayedWorkPage] title] ?: @"nil"]];
}

static NSString *SKSTViewChain(NSView *view, NSView *stop) {
    NSMutableArray *names = [NSMutableArray array];
    for (NSView *v = view; v != nil && [names count] < 12; v = [v superview]) {
        [names addObject:[v identifier] ? [NSString stringWithFormat:@"%@(%@)", [v className], [v identifier]] : [v className]];
        if (v == stop)
            break;
    }
    return [names componentsJoinedByString:@" < "];
}

// A real click (mouse-down through the window, mouse-up queued) at a point of
// a row, with everything that explains a click that did nothing. Returns NO
// when there is no such row.
// A click delivered the way the system delivers one: a mouse-down and then a
// mouse-up posted to the application's queue, with real, increasing
// timestamps, dispatched by the run loop after this step returns. So while a
// view handles the mouse-down, [NSApp currentEvent] is that mouse-down (a
// table reads it after its tracking), and no synthetic mouse-up is left as
// the current event of a later click. What happened is logged 0.4 s later.
- (void)postClickAt:(NSPoint)p table:(NSTableView *)table what:(NSString *)what {
    NSWindow *w = [self window];
    NSTimeInterval time = [[NSProcessInfo processInfo] systemUptime];
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p modifierFlags:0 timestamp:time windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
    NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:p modifierFlags:0 timestamp:time + 0.05 windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:0.0f];
    if (down == nil || up == nil) {
        SKSTLog(@"WARN %@ could not create the mouse events for %@", [self scn], what);
        return;
    }
    [NSApp postEvent:down atStart:NO];
    [NSApp postEvent:up atStart:NO];
    __weak SKAskSelfTest *weakSelf = self;
    __weak NSTableView *weakTable = table;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SKAskSelfTest *strongSelf = weakSelf;
        NSTableView *strongTable = weakTable;
        NSEvent *current = [NSApp currentEvent];
        SKSTLog(@"STEP %@ after the %@: clickedRow %ld, selectedRow %ld; displayed page %@; NSApp's current event now type %ld at %.1f,%.1f", [strongSelf scn], what,
                strongTable ? (long)[strongTable clickedRow] : -2L, strongTable ? (long)[strongTable selectedRow] : -2L, [[strongSelf displayedWorkPage] title] ?: @"nil",
                current ? (long)[current type] : -1L, current ? [current locationInWindow].x : 0.0, current ? [current locationInWindow].y : 0.0);
    });
}

- (BOOL)clickPagesRow:(NSInteger)row atRowFraction:(CGFloat)xFraction {
    NSTableView *table = [self pagesTableView];
    NSWindow *w = [self window];
    if (table == nil || row < 0 || row >= [table numberOfRows])
        return NO;
    NSRect rect = [table rectOfRow:row];
    NSPoint p = [table convertPoint:NSMakePoint(NSMinX(rect) + xFraction * NSWidth(rect), NSMidY(rect)) toView:nil];
    NSView *hit = [[[w contentView] superview] hitTest:p];
    NSEvent *probe = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
    SKSTLog(@"STEP %@ click row %ld of %ld of the pages list at %.1f,%.1f (%.0f%% across); window key=%d app active=%d; hit %@; acceptsFirstMouse: hit=%d table=%d; selected row before %ld",
            [self scn], (long)row, (long)[table numberOfRows], p.x, p.y, 100.0 * xFraction, [w isKeyWindow], [NSApp isActive], SKSTViewChain(hit, table),
            probe ? [hit acceptsFirstMouse:probe] : -1, probe ? [table acceptsFirstMouse:probe] : -1, (long)[table selectedRow]);
    [self postClickAt:p table:table what:[NSString stringWithFormat:@"click on row %ld of the pages list", (long)row]];
    return YES;
}

- (BOOL)clickPagesRow:(NSInteger)row {
    return [self clickPagesRow:row atRowFraction:0.5];
}

// A point of the row whose hit view is in the table but is not a control
// (a spinner or button left over the row would take the click): where to
// click to tell "the click is swallowed by a view in the row" from "a click
// on the row does nothing". -1 when there is none.
- (CGFloat)rowFractionAvoidingControlsInRow:(NSInteger)row {
    NSTableView *table = [self pagesTableView];
    NSView *frameView = [[[self window] contentView] superview];
    if (table == nil || row < 0 || row >= [table numberOfRows])
        return -1.0;
    NSRect rect = [table rectOfRow:row];
    NSMutableArray *notes = [NSMutableArray array];
    CGFloat found = -1.0;
    for (NSNumber *number in @[@0.08, @0.25, @0.5, @0.75, @0.92]) {
        CGFloat fraction = [number doubleValue];
        NSPoint p = [table convertPoint:NSMakePoint(NSMinX(rect) + fraction * NSWidth(rect), NSMidY(rect)) toView:nil];
        NSView *hit = [frameView hitTest:p];
        BOOL usable = (hit == table || [hit isDescendantOf:table]) && ([hit isKindOfClass:[NSControl class]] == NO || hit == table) && [hit isKindOfClass:[NSProgressIndicator class]] == NO;
        [notes addObject:[NSString stringWithFormat:@"%.0f%%: %@%@", 100.0 * fraction, [hit className], usable ? @"" : @" (no)"]];
        if (usable && found < 0.0)
            found = fraction;
    }
    SKSTLog(@"INFO %@ hit views across row %ld: %@", [self scn], (long)row, [notes componentsJoinedByString:@"; "]);
    return found;
}

// Links of the footer that starts with `label` in the last answer.
- (NSArray<NSValue *> *)linkRangesAfterLabel:(NSString *)label {
    NSTextStorage *storage = [[self answerTextView] textStorage];
    NSString *text = [storage string];
    NSString *tag = [self lastAskTag];
    NSRange tagRange = [tag length] > 0 ? [text rangeOfString:tag options:NSLiteralSearch | NSBackwardsSearch] : NSMakeRange(NSNotFound, 0);
    NSUInteger start = tagRange.location == NSNotFound ? 0 : tagRange.location;
    NSRange footer = [text rangeOfString:label options:NSLiteralSearch range:NSMakeRange(start, [text length] - start)];
    NSMutableArray *ranges = [NSMutableArray array];
    if (footer.location == NSNotFound)
        return ranges;
    NSUInteger end = [text length];
    NSRange lineEnd = [text rangeOfString:@"\n" options:NSLiteralSearch range:NSMakeRange(footer.location, [text length] - footer.location)];
    if (lineEnd.location != NSNotFound)
        end = lineEnd.location;
    [storage enumerateAttribute:NSLinkAttributeName inRange:NSMakeRange(footer.location, end - footer.location) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value)
            [ranges addObject:[NSValue valueWithRange:range]];
    }];
    return ranges;
}

// The text of the last answer between two fragments, without the characters
// that are links (citation marks); nil when a fragment is missing.
- (NSString *)textWithoutLinksBetween:(NSString *)first and:(NSString *)second {
    NSTextStorage *storage = [[self answerTextView] textStorage];
    NSString *text = [storage string];
    NSString *tag = [self lastAskTag];
    NSRange tagRange = [tag length] > 0 ? [text rangeOfString:tag options:NSLiteralSearch | NSBackwardsSearch] : NSMakeRange(NSNotFound, 0);
    NSUInteger start = tagRange.location == NSNotFound ? 0 : tagRange.location;
    NSRange a = [text rangeOfString:first options:NSLiteralSearch range:NSMakeRange(start, [text length] - start)];
    if (a.location == NSNotFound)
        return nil;
    NSRange b = [text rangeOfString:second options:NSLiteralSearch range:NSMakeRange(NSMaxRange(a), [text length] - NSMaxRange(a))];
    if (b.location == NSNotFound)
        return nil;
    NSMutableString *result = [NSMutableString string];
    [storage enumerateAttribute:NSLinkAttributeName inRange:NSMakeRange(NSMaxRange(a), b.location - NSMaxRange(a)) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value == nil)
            [result appendString:[text substringWithRange:range]];
    }];
    return result;
}

- (BOOL)clickLinkRange:(NSRange)range what:(NSString *)what {
    NSTextView *textView = [self answerTextView];
    NSTextStorage *storage = [textView textStorage];
    if (NSMaxRange(range) > [storage length] || range.length == 0)
        return NO;
    id link = [storage attribute:NSLinkAttributeName atIndex:range.location effectiveRange:NULL];
    SKSTLog(@"STEP %@ clicking %@ \"%@\" (%@)", [self scn], what, SKSTOneLine([[storage string] substringWithRange:range], 60), SKSTOneLine([link description], 80));
    [textView clickedOnLink:link atIndex:range.location];
    return YES;
}

// The first citation link of the last answer (before its footers).
- (BOOL)clickFirstCitationOfLastAnswer {
    NSTextStorage *storage = [[self answerTextView] textStorage];
    NSString *text = [storage string];
    NSString *tag = [self lastAskTag];
    NSRange tagRange = [tag length] > 0 ? [text rangeOfString:tag options:NSLiteralSearch | NSBackwardsSearch] : NSMakeRange(NSNotFound, 0);
    NSUInteger start = tagRange.location == NSNotFound ? 0 : NSMaxRange(tagRange);
    NSUInteger end = [text length];
    for (NSString *label in @[@"Sources:", SKSTReadFooterText, SKSTWorkFooterText, SKSTPageFooterText]) {
        NSRange r = [text rangeOfString:label options:NSLiteralSearch range:NSMakeRange(start, [text length] - start)];
        if (r.location != NSNotFound && r.location < end)
            end = r.location;
    }
    __block NSRange found = NSMakeRange(NSNotFound, 0);
    if (end > start) {
        [storage enumerateAttribute:NSLinkAttributeName inRange:NSMakeRange(start, end - start) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
            if (value) {
                found = range;
                *stop = YES;
            }
        }];
    }
    if (found.location == NSNotFound) {
        SKSTLog(@"WARN %@ no citation link in the last answer", [self scn]);
        return NO;
    }
    return [self clickLinkRange:found what:@"citation"];
}

#pragma mark Typeset pages and the chat (round 4)

#pragma mark Overlay paint and scroll guards (round 4)

// Points that the overlay must never paint: the band above the ask bar (from
// the PDF area's left edge to the window's right edge, from the window's top
// down to the strip), one in the left pane below its rows, one in the status
// bar. Window coordinates, origin top left. Clear of toolbar items and text.
- (NSArray<NSValue *> *)paintProbePoints {
    NSWindow *w = [self window];
    CGFloat width = NSWidth([w frame]), height = NSHeight([w frame]);
    NSRect pdf = [self windowRectOfView:[self pdfView]];
    NSRect strip = [self windowRectOfView:[self barSubview:SKSTStripID]];
    CGFloat left = SKSTIsNaN(NSMinX(pdf)) ? 0.0 : NSMinX(pdf);
    CGFloat stripTop = SKSTIsNaN(NSMinY(strip)) ? 40.0 : NSMinY(strip);
    NSMutableArray *points = [NSMutableArray array];
    for (NSNumber *y in @[@4.0, @8.0, @(stripTop - 2.0)]) {
        for (NSNumber *x in @[@(left + 30.0), @(0.5 * (left + width)), @(width - 30.0)])
            [points addObject:[NSValue valueWithPoint:NSMakePoint([x doubleValue], [y doubleValue])]];
    }
    if (left > 60.0)
        [points addObject:[NSValue valueWithPoint:NSMakePoint(0.5 * left, height - 60.0)]];
    [points addObject:[NSValue valueWithPoint:NSMakePoint(width - 6.0, height - 5.0)]];
    return points;
}

// The colours at `points` in a fresh in-app rendering of the whole window
// (cacheDisplayInRect: shows what drawRect: paints, which is the bug to catch).
- (NSArray<NSString *> *)paintSamplesAt:(NSArray<NSValue *> *)points {
    NSView *frameView = [[[self window] contentView] superview] ?: [[self window] contentView];
    NSRect bounds = [frameView bounds];
    NSBitmapImageRep *rep = nil;
    @try {
        rep = [frameView bitmapImageRepForCachingDisplayInRect:bounds];
        [frameView cacheDisplayInRect:bounds toBitmapImageRep:rep];
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ rendering the window raised %@", [self scn], SKSTOneLine([exception description], 200));
        return nil;
    }
    if (rep == nil || NSWidth(bounds) < 1.0)
        return nil;
    CGFloat scale = (CGFloat)[rep pixelsWide] / NSWidth(bounds);
    NSMutableArray *samples = [NSMutableArray array];
    for (NSValue *value in points) {
        NSPoint p = [value pointValue];
        NSInteger x = (NSInteger)floor(p.x * scale), y = (NSInteger)floor(p.y * scale);
        NSColor *color = x >= 0 && y >= 0 && x < [rep pixelsWide] && y < [rep pixelsHigh] ? [[rep colorAtX:x y:y] colorUsingColorSpace:[NSColorSpace deviceRGBColorSpace]] : nil;
        [samples addObject:color ? [NSString stringWithFormat:@"%ld,%ld,%ld", (long)round(255.0 * [color redComponent]), (long)round(255.0 * [color greenComponent]), (long)round(255.0 * [color blueComponent])] : @"-"];
    }
    return samples;
}

- (void)capturePaintBaseline {
    [self setPaintPoints:[self paintProbePoints]];
    [self setPaintBefore:[self paintSamplesAt:[self paintPoints]]];
    NSMutableArray *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < [[self paintPoints] count]; i++)
        [items addObject:[NSString stringWithFormat:@"%.0f,%.0f=%@", [[[self paintPoints] objectAtIndex:i] pointValue].x, [[[self paintPoints] objectAtIndex:i] pointValue].y, i < [[self paintBefore] count] ? [[self paintBefore] objectAtIndex:i] : @"-"]];
    SKSTLog(@"PAINT %@ [before the overlay] %@", [self scn], [items componentsJoinedByString:@" "]);
}

- (void)checkPaintUnchanged:(NSString *)name moment:(NSString *)moment {
    NSArray *before = [self paintBefore];
    if ([before count] == 0) {
        SKSTLog(@"INFO %@ no paint baseline: %@ not checked", [self scn], name);
        return;
    }
    NSArray *now = [self paintSamplesAt:[self paintPoints]];
    NSMutableArray *changed = [NSMutableArray array], *items = [NSMutableArray array];
    for (NSUInteger i = 0; i < [before count] && i < [now count]; i++) {
        NSPoint p = [[[self paintPoints] objectAtIndex:i] pointValue];
        NSArray *a = [[before objectAtIndex:i] componentsSeparatedByString:@","], *b = [[now objectAtIndex:i] componentsSeparatedByString:@","];
        NSInteger diff = 0;
        if ([a count] == 3 && [b count] == 3) {
            for (NSUInteger c = 0; c < 3; c++)
                diff = MAX(diff, labs([[a objectAtIndex:c] integerValue] - [[b objectAtIndex:c] integerValue]));
        }
        NSString *item = [NSString stringWithFormat:@"%.0f,%.0f=%@->%@", p.x, p.y, [before objectAtIndex:i], [now objectAtIndex:i]];
        [items addObject:item];
        if (diff > 12)
            [changed addObject:item];
    }
    SKSTLog(@"PAINT %@ [%@] %@", [self scn], moment, [items componentsJoinedByString:@" "]);
    [self check:[now count] == [before count] && [changed count] == 0 name:name detail:[changed count] ? [NSString stringWithFormat:@"%lu point(s) outside the overlay changed colour: %@", (unsigned long)[changed count], [changed componentsJoinedByString:@" "]] : [NSString stringWithFormat:@"%lu points unchanged %@", (unsigned long)[now count], moment]];
}

// The page opens at its top: the top-left corner of the overlay's PDF view
// maps to the top-left corner of page 0 (within the page break margin).
- (void)checkOverlayPageAtTop:(NSString *)moment {
    NSView *view = [self windowViewWithIdentifier:SKSTOverlayPDFID];
    if ([view isKindOfClass:[PDFView class]] == NO || [self viewIsShown:view] == NO) {
        [self fail:@"overlay-page-opens-at-top" detail:[NSString stringWithFormat:@"%@: no overlay PDF view shown", moment]];
        return;
    }
    PDFView *pdf = (PDFView *)view;
    PDFDocument *document = [pdf document];
    PDFPage *first = [document pageCount] > 0 ? [document pageAtIndex:0] : nil;
    if (first == nil) {
        [self fail:@"overlay-page-opens-at-top" detail:[NSString stringWithFormat:@"%@: no page in the overlay", moment]];
        return;
    }
    NSRect bounds = [pdf bounds];
    // the overlay's PDF view has no content insets: its bounds are the visible area
    NSPoint corner = NSMakePoint(NSMinX(bounds), [pdf isFlipped] ? NSMinY(bounds) : NSMaxY(bounds));
    PDFPage *pageAtCorner = [pdf pageForPoint:corner nearest:YES];
    NSPoint p = [pdf convertPoint:corner toPage:first];
    NSRect box = [first boundsForBox:[pdf displayBox]];
    SKSTLog(@"OVERLAY %@ [%@] view %@ (flipped=%d) top-left -> page 0 point %.1f,%.1f; page box %@ (top %.1f); page at the corner %@; scale %.3f",
            [self scn], moment, NSStringFromRect(bounds), [pdf isFlipped], p.x, p.y, NSStringFromRect(box), NSMaxY(box),
            pageAtCorner == first ? @"0" : (pageAtCorner ? @"another page" : @"none"), [pdf scaleFactor]);
    // round 10: the page is a sheet on the document's ground, so the view's
    // top may lie above the page's top by the page-break margin (in page
    // points: the margin over the scale); x depends on centring: logged only
    CGFloat scale = MAX([pdf scaleFactor], 0.05);
    CGFloat allowance = 4.0 + ([pdf displaysPageBreaks] ? 24.0 / scale : 0.0);
    BOOL top = p.y >= NSMaxY(box) - 4.0 && p.y <= NSMaxY(box) + allowance;
    [self check:top name:@"overlay-page-opens-at-top" detail:[NSString stringWithFormat:@"%@: the view's top edge is at y=%.1f in page coordinates, the page's top at %.1f, allowed above it %.1f (x %.1f, page left %.1f)", moment, p.y, NSMaxY(box), allowance, p.x, NSMinX(box)]];
}

#pragma mark Real screen captures (round 4)

// The in-app snapshots draw the views again and cannot show PDF content or
// the side pane. A real capture can, but the app is not allowed to record
// the screen: it asks run-selftest.sh, which can (it already captures the
// screen), through a file per request in <output>/../capture-requests.
- (NSString *)captureDirectory {
    return [[[self outputDirectory] stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"capture-requests"];
}

- (void)requestScreenCapture:(NSString *)name {
    [self requestScreenCaptureOfWindow:[self window] rect:NSZeroRect name:name];
}

// A real capture of a part of a window: rect in the window's base
// coordinates (NSZeroRect: the whole window). Region captures are named
// "...-region-..." so the report prints them at full size.
- (void)requestScreenCaptureOfView:(NSView *)view inset:(CGFloat)inset name:(NSString *)name {
    if (view == nil || [view window] == nil) {
        SKSTLog(@"SCREEN %@ %@: no view to capture", [self scn], name);
        return;
    }
    NSRect r = NSInsetRect([view convertRect:[view visibleRect] toView:nil], -inset, -inset);
    [self requestScreenCaptureOfWindow:[view window] rect:r name:[@"region-" stringByAppendingString:name]];
}

- (void)requestScreenCaptureOfWindow:(NSWindow *)w rect:(NSRect)region name:(NSString *)name {
    [self setPendingCapture:nil];
    NSString *directory = [self captureDirectory];
    BOOL isDirectory = NO;
    if ([[NSFileManager defaultManager] fileExistsAtPath:directory isDirectory:&isDirectory] == NO || isDirectory == NO) {
        SKSTLog(@"SCREEN %@ %@: no capture helper (%@ does not exist); skipped", [self scn], name, directory);
        return;
    }
    // in front of every other window, without taking the focus from anyone
    [w orderFrontRegardless];
    [w displayIfNeeded];
    NSScreen *mainScreen = [[NSScreen screens] firstObject];
    NSRect frame = [w frame];
    if (NSIsEmptyRect(region) == NO)
        frame = NSIntersectionRect([w convertRectToScreen:region], frame);
    // screencapture -R takes points from the top left of the main display
    CGFloat top = NSMaxY([mainScreen frame]) - NSMaxY(frame);
    [self setCaptureCount:[self captureCount] + 1];
    NSString *file = [NSString stringWithFormat:@"%02lu-screen-%@", (unsigned long)[self captureCount], name];
    NSString *request = [NSString stringWithFormat:@"%.0f %.0f %.0f %.0f\n", NSMinX(frame), top, NSWidth(frame), NSHeight(frame)];
    NSString *path = [directory stringByAppendingPathComponent:[file stringByAppendingPathExtension:@"req"]];
    NSString *temporary = [path stringByAppendingString:@".tmp"];
    BOOL written = [request writeToFile:temporary atomically:NO encoding:NSUTF8StringEncoding error:NULL] && [[NSFileManager defaultManager] moveItemAtPath:temporary toPath:path error:NULL];
    if (written)
        [self setPendingCapture:[directory stringByAppendingPathComponent:[file stringByAppendingPathExtension:@"done"]]];
    SKSTLog(@"SCREEN %@ %@ requested as %@ (window %@ on screen; top-left %@): %@", [self scn], name, file, NSStringFromRect(frame), SKSTOneLine(request, 60), written ? @"ok" : @"COULD NOT WRITE THE REQUEST");
}

// A real capture of one view's area (the field's left end: the view's
// first 130 pt). Waits like -screenCapture:.
+ (NSArray<SKSTStep> *)screenCaptureOfView:(NSView *(^)(SKAskSelfTest *t))viewBlock name:(NSString *)name {
    return @[
        [self action:[@"screen capture of a region " stringByAppendingString:name] run:^(SKAskSelfTest *t) {
            NSView *view = viewBlock(t);
            if ([name hasSuffix:@"left-end"] && view && [view window]) {
                NSRect r = [view convertRect:[view bounds] toView:nil];
                r = NSInsetRect(NSMakeRect(NSMinX(r), NSMinY(r), MIN(NSWidth(r), 130.0), NSHeight(r)), -8.0, -6.0);
                [t requestScreenCaptureOfWindow:[view window] rect:r name:[@"region-" stringByAppendingString:name]];
            }
            else {
                [t requestScreenCaptureOfView:view inset:4.0 name:name];
            }
        }],
        [self wait:[@"screen capture " stringByAppendingString:name] timeout:8.0 required:NO until:^BOOL(SKAskSelfTest *t) {
            return [t pendingCapture] == nil || [[NSFileManager defaultManager] fileExistsAtPath:[t pendingCapture]];
        }],
        [self action:@"screen capture result" run:^(SKAskSelfTest *t) {
            if ([t pendingCapture] == nil)
                return;
            NSString *result = [NSString stringWithContentsOfFile:[t pendingCapture] encoding:NSUTF8StringEncoding error:NULL];
            SKSTLog(@"SCREEN %@ %@: %@", [t scn], name, result ? SKSTOneLine(result, 120) : @"no answer from the capture helper within 8 s (note only)");
            [t setPendingCapture:nil];
        }]];
}

// A real capture of the window, now. A capture that fails or takes too long
// is a logged note, never a failed check.
+ (NSArray<SKSTStep> *)screenCapture:(NSString *)name {
    return @[
        [self action:[@"screen capture " stringByAppendingString:name] run:^(SKAskSelfTest *t) { [t requestScreenCapture:name]; }],
        [self wait:[@"screen capture " stringByAppendingString:name] timeout:8.0 required:NO until:^BOOL(SKAskSelfTest *t) {
            return [t pendingCapture] == nil || [[NSFileManager defaultManager] fileExistsAtPath:[t pendingCapture]];
        }],
        [self action:@"screen capture result" run:^(SKAskSelfTest *t) {
            if ([t pendingCapture] == nil)
                return;
            NSString *result = [NSString stringWithContentsOfFile:[t pendingCapture] encoding:NSUTF8StringEncoding error:NULL];
            SKSTLog(@"SCREEN %@ %@: %@", [t scn], name, result ? SKSTOneLine(result, 120) : @"no answer from the capture helper within 8 s (note only)");
            [t setPendingCapture:nil];
        }]];
}

- (void)checkChatForPageMarkup:(NSString *)moment {
    NSString *segment = [self currentExchangeText];
    NSView *status = [self barSubview:SKSTStatusLabelID];
    // the status label shows "Making a page…" while a section streams; hidden, its text is a placeholder
    BOOL statusSays = [status isKindOfClass:[NSTextField class]] && [status isHiddenOrHasHiddenAncestor] == NO && SKSTContains([(NSTextField *)status stringValue], @"Making a page");
    if ([self sawMakingPage] == NO && (statusSays || SKSTContains(segment, @"Making a page"))) {
        [self setSawMakingPage:YES];
        SKSTLog(@"INFO %@ \"Making a page…\" shown while a section streams", [self scn]);
    }
    for (NSString *fragment in [self leakFragments]) {
        NSRange r = [segment rangeOfString:fragment options:NSLiteralSearch | NSCaseInsensitiveSearch];
        if (r.location == NSNotFound)
            continue;
        NSUInteger from = r.location > 60 ? r.location - 60 : 0;
        NSString *context = [segment substringWithRange:NSMakeRange(from, MIN([segment length] - from, (NSUInteger)140))];
        [self fail:@"chat-never-shows-page-markup" detail:[NSString stringWithFormat:@"\"%@\" in the chat %@: …%@…", fragment, moment, SKSTOneLine(context, 140)]];
    }
}

+ (SKSTStep)watchChatForMarkup:(NSArray<NSString *> *)pageOnlyWords {
    return [self action:@"watch the chat for page markup" run:^(SKAskSelfTest *t) {
        // tags, entities of tags and words that only occur inside a section
        [t setLeakFragments:[@[@"<skim", @"skim_page", @"</", @"&lt;", @"/skim"] arrayByAddingObjectsFromArray:pageOnlyWords]];
        [t setSawMakingPage:NO];
    }];
}

+ (SKSTStep)stopWatchingChat {
    return [self action:@"chat after the answer" run:^(SKAskSelfTest *t) {
        [t checkChatForPageMarkup:@"after the answer"];
        [t setLeakFragments:nil];
        SKSTLog(@"INFO %@ \"Making a page…\" seen during the stream: %d", [t scn], [t sawMakingPage]);
    }];
}

// Lossless, for small images judged pixel by pixel (round 10: the bars' icons).
- (BOOL)writePNGSnapshotRep:(NSBitmapImageRep *)rep name:(NSString *)name {
    if ([self snapshotCount] >= SKST_MAX_SNAPSHOTS || rep == nil) {
        SKSTLog(@"INFO snapshot %@ skipped (%@)", name, rep ? @"limit reached" : @"nothing rendered");
        return NO;
    }
    NSData *data = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [self setSnapshotCount:[self snapshotCount] + 1];
    NSString *file = [NSString stringWithFormat:@"%02lu-%@.png", (unsigned long)[self snapshotCount], name];
    BOOL written = [data writeToFile:[[self outputDirectory] stringByAppendingPathComponent:file] atomically:YES];
    SKSTLog(@"SNAPSHOT %@ file=%@ written=%d bytes=%lu size=%ldx%ld source=view drawing", name, file, written, (unsigned long)[data length], (long)[rep pixelsWide], (long)[rep pixelsHigh]);
    return written;
}

- (BOOL)writeSnapshotRep:(NSBitmapImageRep *)rep name:(NSString *)name {
    if ([self snapshotCount] >= SKST_MAX_SNAPSHOTS || rep == nil) {
        SKSTLog(@"INFO snapshot %@ skipped (%@)", name, rep ? @"limit reached" : @"nothing rendered");
        return NO;
    }
    NSData *data = [rep representationUsingType:NSBitmapImageFileTypeJPEG properties:@{NSImageCompressionFactor: @0.5}];
    [self setSnapshotCount:[self snapshotCount] + 1];
    NSString *file = [NSString stringWithFormat:@"%02lu-%@.jpg", (unsigned long)[self snapshotCount], name];
    BOOL written = [data writeToFile:[[self outputDirectory] stringByAppendingPathComponent:file] atomically:YES];
    SKSTLog(@"SNAPSHOT %@ file=%@ written=%d bytes=%lu size=%ldx%ld source=PDF data", name, file, written, (unsigned long)[data length], (long)[rep pixelsWide], (long)[rep pixelsHigh]);
    return written;
}

- (void)checkTypesetPage:(SKAskWorkPage *)page titleWord:(NSString *)titleWord bodyWord:(NSString *)bodyWord snapshot:(NSString *)snapshotName {
    if (page == nil) {
        [self fail:@"work-page-made" detail:[NSString stringWithFormat:@"no work page; session pages: %@", [self describeWorkPages]]];
        return;
    }
    [self check:[page state] == SKAskWorkPageStateReady name:@"work-page-ready" detail:[NSString stringWithFormat:@"\"%@\": %@", [page title], [self describeWorkPages]]];
    NSData *data = [page PDFData];
    PDFDocument *document = [data length] > 0 ? [[PDFDocument alloc] initWithData:data] : nil;
    PDFPage *pdfPage = [document pageCount] > 0 ? [document pageAtIndex:0] : nil;
    NSRect box = [pdfPage boundsForBox:kPDFDisplayBoxMediaBox];
    NSString *text = [pdfPage string] ?: @"";
    SKSTLog(@"WORKPAGE %@ #%lu \"%@\" bytes=%lu pages=%lu size=%.1fx%.1f text(%lu chars)=%@", [self scn], (unsigned long)[page number], [page title], (unsigned long)[data length], (unsigned long)[document pageCount], NSWidth(box), NSHeight(box), (unsigned long)[text length], SKSTOneLine(text, 160));
    if (pdfPage == nil) {
        [self fail:@"work-page-pdf-readable" detail:[NSString stringWithFormat:@"%lu bytes of PDF data, no page", (unsigned long)[data length]]];
        return;
    }
    [self check:[document pageCount] == 1 name:@"work-page-pdf-one-page" detail:[NSString stringWithFormat:@"%lu pages", (unsigned long)[document pageCount]]];
    [self check:fabs(NSWidth(box) - 612.0) <= 1.0 name:@"work-page-pdf-612-wide" detail:[NSString stringWithFormat:@"%.1f x %.1f pt", NSWidth(box), NSHeight(box)]];
    [self check:NSHeight(box) >= 199.0 && NSHeight(box) <= 14401.0 name:@"work-page-pdf-height" detail:[NSString stringWithFormat:@"%.1f pt (200 to 14,400)", NSHeight(box)]];
    [self check:SKSTContains(text, titleWord) && SKSTContains(text, bodyWord) name:@"work-page-pdf-has-text" detail:[NSString stringWithFormat:@"title word \"%@\" %@, body word \"%@\" %@", titleWord, SKSTContains(text, titleWord) ? @"found" : @"MISSING", bodyWord, SKSTContains(text, bodyWord) ? @"found" : @"MISSING"]];
    NSBitmapImageRep *small = SKSTRenderPDFPage(pdfPage, 306.0, 2000.0);
    double ink = small ? SKSTInkShare(small) : -1.0;
    [self check:ink >= 0.003 && ink <= 0.6 name:@"work-page-ink-share" detail:[NSString stringWithFormat:@"%.2f%% of the pixels are not white (expected 0.3%% to 60%%)", 100.0 * ink]];
    if (snapshotName)
        [self writeSnapshotRep:SKSTRenderPDFPage(pdfPage, 600.0, 900.0) name:snapshotName];
}

+ (NSArray<SKSTStep> *)serverCheck:(void (^)(SKAskSelfTest *t))check {
    return @[
        [self action:@"ask the replay server what the request carried" run:^(SKAskSelfTest *t) {
            [t setServerCount:-1];
            [t setServerBeacons:-1];
            [t queryServerCount];
        }],
        [self wait:@"request count" timeout:6.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t countInFlight] == NO && [t serverCount] != -1; }],
        [self action:@"check what the server saw" run:^(SKAskSelfTest *t) {
            SKSTLog(@"PAGES %@ server: requests=%ld page_prompt=%d history_sections=%ld beacons=%ld (%@)", [t scn], (long)[t serverCount], [t serverPagePrompt], (long)[t serverHistoryPages], (long)[t serverBeacons], [t lastAskTag]);
            check(t);
        }]];
}

- (SKAskWorkPage *)lastWorkPage {
    return [[self sessionWorkPages] lastObject];
}

- (void)buildResizeHandleScenario {
    // right after the long answer: its text is taller than any cap
    NSMutableArray *steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"default height" run:^(SKAskSelfTest *t) {
        [t check:[t storedAnswerHeightFraction] == nil name:@"no-stored-answer-height" detail:[NSString stringWithFormat:@"stored %@", [t storedAnswerHeightFraction] ?: @"(none)"]];
        [t checkAnswerHeightIsCap:@"answer-height-default-cap" fraction:[t answerHeightFraction]];
        [t setHeightBeforeDrag:[t answerAreaHeight]];
        [t setStreamWindowFrame:[[t window] frame]];
        [t sendMouseToResizeHandleDragBy:80.0 clickCount:1];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"after the drag" run:^(SKAskSelfTest *t) {
        CGFloat height = [t answerAreaHeight];
        BOOL moved = height >= [t heightBeforeDrag] + 40.0;
        SKSTLog(@"HEIGHT %@ real-event drag by 80: %.1f -> %.1f", [t scn], [t heightBeforeDrag], height);
        [t check:moved && fabs(height - ([t heightBeforeDrag] + 80.0)) <= 2.0 name:@"drag-real-events-change-height" detail:[NSString stringWithFormat:@"%.1f -> %.1f, expected %.1f", [t heightBeforeDrag], height, [t heightBeforeDrag] + 80.0]];
        if (moved == NO) {
            // the rest of the scenario still tests the height logic
            [t dragResizeHandleViaDelegateBy:80.0];
        }
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.4]];
    [steps addObject:[SKAskSelfTest action:@"height saved" run:^(SKAskSelfTest *t) {
        CGFloat height = [t answerAreaHeight];
        [t setHeightAfterDrag:height];
        CGFloat contentHeight = NSHeight([[[t barView] superview] bounds]);
        id stored = [t storedAnswerHeightFraction];
        double expected = contentHeight > 0.0 ? height / contentHeight : 0.0;
        [t check:height >= [t heightBeforeDrag] + 40.0 name:@"drag-changes-answer-height" detail:[NSString stringWithFormat:@"%.1f -> %.1f", [t heightBeforeDrag], height]];
        [t check:NSEqualRects([[t window] frame], [t streamWindowFrame]) name:@"window-frame-unchanged-by-drag" detail:[NSString stringWithFormat:@"%@ -> %@", NSStringFromRect([t streamWindowFrame]), NSStringFromRect([[t window] frame])]];
        [t check:[stored respondsToSelector:@selector(doubleValue)] && fabs([stored doubleValue] - expected) <= 0.006 name:@"drag-saves-fraction" detail:[NSString stringWithFormat:@"stored %@, panel %.1f / content %.1f = %.4f", stored ?: @"(none)", height, contentHeight, expected]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest closeWith:@"remove: (Done) to reopen" action:^(SKAskSelfTest *t) { [[t askController] remove:nil]; } expectClosed:YES]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(height restored?)"]];
    [steps addObject:[SKAskSelfTest sleep:0.4]];
    [steps addObject:[SKAskSelfTest action:@"height after reopening; double-click" run:^(SKAskSelfTest *t) {
        CGFloat height = [t answerAreaHeight];
        [t check:fabs(height - [t heightAfterDrag]) <= 1.5 name:@"saved-height-restored-on-reopen" detail:[NSString stringWithFormat:@"%.1f, %.1f before closing", height, [t heightAfterDrag]]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest dragToTheEnds]];
    [steps addObject:[SKAskSelfTest action:@"double-click the handle" run:^(SKAskSelfTest *t) { [t sendMouseToResizeHandleDragBy:0.0 clickCount:2]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"after the double-click" run:^(SKAskSelfTest *t) {
        id stored = [t storedAnswerHeightFraction];
        if (stored && fabs([stored doubleValue] - SKST_DEFAULT_ANSWER_FRACTION) > 0.0005) {
            // keep the rest of the run on the default height whatever happened
            SKSTLog(@"WARN %@ a non-default height is still stored (%@): removing it", [t scn], stored);
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKSTAnswerHeightFractionKey];
            [t fail:@"double-click-resets-stored-height" detail:[NSString stringWithFormat:@"stored %@ after the double-click", stored]];
        } else {
            [t pass:@"double-click-resets-stored-height" detail:[NSString stringWithFormat:@"stored %@", stored ?: @"(none)"]];
        }
        [t checkAnswerHeightIsCap:@"double-click-resets-height" fraction:SKST_DEFAULT_ANSWER_FRACTION];
    }]];
    [self addScenario:@"answer-resize-handle" timeout:55.0 steps:steps];
}

- (void)buildClaudePagesScenarios {
    // SKTEST-<NAME> picks the replay script; SKEXPECT-* are checked by the
    // replay server (REQ-EXPECT lines). No visual words here.
    NSString *pageOneQ = @"SKTEST-PAGEONE SKEXPECT-PAGEPROMPT SKEXPECT-NOHISTORYPAGE How does the period of a pendulum depend on its length?";
    NSString *historyQ = @"SKTEST-SHORT SKEXPECT-PAGEPROMPT SKEXPECT-HISTORYPAGE How many keepers lived at the lighthouse station?";
    NSString *pageTwoQ = @"SKTEST-PAGETWO SKEXPECT-PAGEPROMPT SKEXPECT-NOHISTORYPAGE Put the pendulum and the glacier valley on pages for me.";
    NSString *pageMidQ = @"SKTEST-PAGEMID SKEXPECT-PAGEPROMPT How does a glacier change the shape of a valley?";
    NSString *pageCutQ = @"SKTEST-PAGECUT SKEXPECT-PAGEPROMPT Work out the period of a one metre pendulum.";
    NSString *hostileQ = @"SKTEST-PAGEHOSTILE SKEXPECT-PAGEPROMPT Make me a page about the lighthouse keepers.";
    NSString *offQ = @"SKTEST-SHORT SKEXPECT-BRIEF SKEXPECT-NOPAGEPROMPT How was the lighthouse at Corran Point kept burning?";
    NSString *whenAskedQ = @"SKTEST-SHORT SKEXPECT-PAGEPROMPT How was the lighthouse at Corran Point kept burning?";
    NSMutableArray *steps;

    // the left pane opens with the bar and closes with it, but only if the bar opened it
    steps = [NSMutableArray array];
    [steps addObject:[SKAskSelfTest action:@"close the bar, then the left pane" run:^(SKAskSelfTest *t) {
        [t setPaneWasOpen:[t leftPaneOpen]];
        [t setExpectBar:NO];
        [t logPagesList:@"start"];
        if ([t barIsInWindow])
            [[t askController] remove:nil];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"bar removed" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest action:@"close the left pane" run:^(SKAskSelfTest *t) { if ([t leftPaneOpen]) [t toggleLeftPane]; }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane closed" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen] == NO; }]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(pane closed)"]];
    [steps addObject:[SKAskSelfTest wait:@"left pane opened with the bar" timeout:3.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen]; }]];
    [steps addObject:[SKAskSelfTest action:@"pane after opening the bar" run:^(SKAskSelfTest *t) {
        [t check:[t leftPaneOpen] name:@"pane-opens-with-bar" detail:[t leftPaneStateDescription]];
        [t setExpectBar:NO];
        [[t askController] remove:nil];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"bar removed" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane closed with the bar" timeout:3.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen] == NO; }]];
    [steps addObject:[SKAskSelfTest action:@"pane after closing the bar; open it" run:^(SKAskSelfTest *t) {
        [t check:[t leftPaneOpen] == NO name:@"pane-closes-with-bar" detail:[t leftPaneStateDescription]];
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane open" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(pane already open)"]];
    [steps addObject:[SKAskSelfTest action:@"close the bar again" run:^(SKAskSelfTest *t) {
        [t check:[t leftPaneOpen] name:@"open-pane-stays-open-with-bar" detail:[t leftPaneStateDescription]];
        [t setExpectBar:NO];
        [[t askController] remove:nil];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"bar removed" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"pane the user opened stays" run:^(SKAskSelfTest *t) {
        [t check:[t leftPaneOpen] name:@"open-pane-left-alone" detail:[t leftPaneStateDescription]];
        if ([t leftPaneOpen] != [t paneWasOpen])
            [t toggleLeftPane];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [self addScenario:@"pane-follows-bar" timeout:35.0 steps:steps];

    // round 7: Find opens the pane too, and a swap never closes it
    [self buildFindOpensPaneScenario];

    // Off: no page instructions; Only When Asked: instructions
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"Claude's pages Off" run:^(SKAskSelfTest *t) {
        if ([t setWorkPagesMode:2] == NO)
            [t skipScenario:@"could not set the Claude's pages mode (see the MODE line)"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:offQ label:@"mode Off" timeout:12.0]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        [t check:[t serverPagePrompt] == NO name:@"page-instructions-absent-when-off" detail:@"system prompt mentions skim_page"];
    }]];
    [steps addObject:[SKAskSelfTest action:@"Claude's pages Only When Asked" run:^(SKAskSelfTest *t) { [t setWorkPagesMode:1]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:whenAskedQ label:@"mode Only When Asked" timeout:12.0]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        [t check:[t serverPagePrompt] name:@"page-instructions-present-when-asked" detail:@"system prompt mentions skim_page"];
    }]];
    [steps addObject:[SKAskSelfTest action:@"restore the modes" run:^(SKAskSelfTest *t) { [t restorePageImagesMode]; }]];
    [self addScenario:@"pages-modes" timeout:45.0 steps:steps];

    // one page: tab, row, typeset PDF, footer, no markup in the chat
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest watchChatForMarkup:@[@"isochronous"]]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:pageOneQ label:@"one page" timeout:15.0]];
    [steps addObject:[SKAskSelfTest stopWatchingChat]];
    [steps addObject:[SKAskSelfTest waitForWorkPages:1]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"the page" run:^(SKAskSelfTest *t) {
        NSArray *pages = [t sessionWorkPages];
        [t check:[pages count] == 1 name:@"one-page-made" detail:[t describeWorkPages]];
        [t checkPagesTabWithRows:1];
        SKAskWorkPage *page = [t lastWorkPage];
        [t setPageUnderTest:page];
        [t check:[[page title] isEqualToString:@"Pendulum period worked out"] name:@"work-page-title" detail:[page title] ?: @"nil"];
        [t checkTypesetPage:page titleWord:@"Pendulum" bodyWord:@"isochronous" snapshot:@"work-page-typeset"];
        NSString *segment = [t currentExchangeText];
        [t check:SKSTContains(segment, @"depends mainly on its length") name:@"chat-answer-kept" detail:SKSTTail(segment, 200)];
        [t check:[[t linkRangesAfterLabel:SKSTWorkFooterText] count] == 1 name:@"work-footer-link" detail:[NSString stringWithFormat:@"%lu link(s) after \"%@\"", (unsigned long)[[t linkRangesAfterLabel:SKSTWorkFooterText] count], SKSTWorkFooterText]];
        [t check:SKSTContains(segment, @"typesetting") == NO name:@"footer-not-pending-after-ready" detail:SKSTTail(segment, 160)];
        [t logTranscript:@"one page"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        [t check:[t serverPagePrompt] name:@"page-instructions-present-automatic" detail:@"system prompt mentions skim_page"];
    }]];
    [self addScenario:@"page-one" timeout:58.0 steps:steps];

    // the overlay: row click, Esc, footer link, close button, citation
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"click the row" run:^(SKAskSelfTest *t) {
        if ([t lastWorkPage] == nil) {
            [t skipScenario:@"no work page from the previous scenario"];
            return;
        }
        [t setPageUnderTest:[t lastWorkPage]];
        [t logPagesList:@"before the click"];
        [t capturePaintBaseline];
        if ([t clickPagesRow:[t pagesRowCount] - 1] == NO)
            SKSTLog(@"WARN %@ no row to click", [t scn]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"overlay from the row" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t pageUnderTest] name:@"row-click-opens-overlay" detail:[NSString stringWithFormat:@"shown=%d displayed page %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        if ([t overlayIsShown] == NO) {
            // diagnosis only: does a click where no control of the row sits open it?
            CGFloat fraction = [t rowFractionAvoidingControlsInRow:[t pagesRowCount] - 1];
            if (fraction >= 0.0 && fabs(fraction - 0.5) > 0.01) {
                [t clickPagesRow:[t pagesRowCount] - 1 atRowFraction:fraction];
                SKSTLog(@"INFO %@ diagnosis: posted a second click %.0f%% across the row (no control there); see the next step", [t scn], 100.0 * fraction);
            }
        }
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"overlay for the overlay checks" run:^(SKAskSelfTest *t) {
        SKSTLog(@"INFO %@ overlay shown=%d before the overlay checks", [t scn], [t overlayIsShown]);
        if ([t overlayIsShown] == NO) {
            SKSTLog(@"WARN %@ the row click showed no overlay; showing it with -showAskWorkPage: to test the overlay itself", [t scn]);
            if (SKSTCallVoid([t windowController], @"showAskWorkPage:", [t pageUnderTest]) == NO)
                SKSTLog(@"WARN %@ the window controller has no -showAskWorkPage:", [t scn]);
        }
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"overlay geometry" run:^(SKAskSelfTest *t) {
        [t checkOverlayShownForPage:[t pageUnderTest] how:@"row click"];
        [t checkPaintUnchanged:@"overlay-paints-nothing-outside" moment:@"while the overlay is shown"];
        [t checkOverlayPageAtTop:@"after the row click"];
        [t dumpBarTree:@"overlay shown"];
        [t snapshot:@"window-with-overlay"];
    }]];
    // the overlay's height changes when the answer panel above it grows: the page stays at its top
    [steps addObject:[SKAskSelfTest action:@"grow the answer panel over the overlay" run:^(SKAskSelfTest *t) {
        [t setHeightBeforeDrag:[t answerAreaHeight]];
        [t sendMouseToResizeHandleDragBy:60.0 clickCount:1];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"page top after the overlay got shorter" run:^(SKAskSelfTest *t) {
        SKSTLog(@"OVERLAY %@ answer panel %.1f -> %.1f; overlay now %@", [t scn], [t heightBeforeDrag], [t answerAreaHeight], SKSTRectString([t windowRectOfView:[t windowViewWithIdentifier:SKSTOverlayID]]));
        [t checkOverlayPageAtTop:@"after the answer panel grew"];
        [t sendMouseToResizeHandleDragBy:0.0 clickCount:2];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"page top after the overlay got taller" run:^(SKAskSelfTest *t) {
        SKSTLog(@"OVERLAY %@ answer panel back to %.1f; overlay now %@", [t scn], [t answerAreaHeight], SKSTRectString([t windowRectOfView:[t windowViewWithIdentifier:SKSTOverlayID]]));
        [t checkOverlayPageAtTop:@"after the answer panel went back to the default height"];
        if ([t storedAnswerHeightFraction])
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:SKSTAnswerHeightFractionKey];
    }]];
    [steps addObject:[SKAskSelfTest action:@"press Esc" run:^(SKAskSelfTest *t) {
        NSView *pdf = [t windowViewWithIdentifier:SKSTOverlayPDFID];
        BOOL focused = pdf ? [[t window] makeFirstResponder:pdf] : NO;
        SKSTLog(@"KEY %@ Esc on the overlay (focus %@: %d) via %@", [t scn], [pdf className] ?: @"none", focused, [t sendKey:@"\x1b" keyCode:53 modifiers:0]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"after Esc; click the footer link" run:^(SKAskSelfTest *t) {
        [t checkOverlayClosed:@"esc"];
        [t checkPaintUnchanged:@"overlay-leaves-no-paint-after-hide" moment:@"after the overlay was hidden"];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        NSArray *links = [t linkRangesAfterLabel:SKSTWorkFooterText];
        if ([links count] == 0 || [t clickLinkRange:[[links firstObject] rangeValue] what:@"footer link"] == NO)
            [t fail:@"work-footer-link" detail:@"no link after \"Claude made:\""];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"overlay from the footer; close button" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t pageUnderTest] name:@"footer-link-opens-overlay" detail:[NSString stringWithFormat:@"shown=%d displayed %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        if ([t overlayIsShown])
            [t checkOverlayPageAtTop:@"after the footer link"];
        // round 10: the open page follows the document's zoom
        PDFView *main = [t pdfView];
        [t setZoomBefore:[main autoScales] ? -1.0 : [main scaleFactor]];
        [main setAutoScales:NO];
        [main setScaleFactor:[main scaleFactor] * 1.25];
        SKSTLog(@"OVERLAY %@ document zoomed to %.3f (was %@)", [t scn], [main scaleFactor], [t zoomBefore] < 0.0 ? @"auto" : [NSString stringWithFormat:@"%.3f", [t zoomBefore]]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"the page follows the zoom; zoom back; Esc in the page" run:^(SKAskSelfTest *t) {
        [t checkOverlayMatchesDocument:@"after the document was zoomed"];
        PDFView *main = [t pdfView];
        if ([t zoomBefore] < 0.0)
            [main setAutoScales:YES];
        else
            [main setScaleFactor:[t zoomBefore]];
        // round 10: no close button; Esc with the focus in the page puts it away
        NSView *overlayPDF = [t windowViewWithIdentifier:SKSTOverlayPDFID];
        if (overlayPDF)
            [[t window] makeFirstResponder:overlayPDF];
        SKSTLog(@"STEP %@ Esc in the page (first responder %@): %@", [t scn], [[[t window] firstResponder] className], [t sendKey:@"\033" keyCode:53 modifiers:0]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"after Esc; show again, click a citation" run:^(SKAskSelfTest *t) {
        [t checkOverlayClosed:@"esc-in-page"];
        SKSTCallVoid([t windowController], @"showAskWorkPage:", [t pageUnderTest]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"click a citation" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown] == NO)
            SKSTLog(@"WARN %@ -showAskWorkPage: showed no overlay", [t scn]);
        if ([t clickFirstCitationOfLastAnswer] == NO)
            [t fail:@"citation-link-present" detail:@"no citation link in the answer"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"after the citation" run:^(SKAskSelfTest *t) {
        [t checkOverlayClosed:@"citation"];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
    }]];
    [self addScenario:@"page-overlay" timeout:50.0 steps:steps];

    // round 5: Claude's pages pinned over the document's thumbnails
    [self buildCombinedTabScenario];

    // the next question carries the earlier section; New Conversation empties the list
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:historyQ label:@"question after a page" timeout:12.0]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        [t check:[t serverHistoryPages] >= 1 name:@"earlier-page-sent-in-history" detail:[NSString stringWithFormat:@"%ld <skim_page section(s) in earlier assistant turns", (long)[t serverHistoryPages]]];
    }]];
    [steps addObject:[SKAskSelfTest action:@"New Conversation" run:^(SKAskSelfTest *t) { [t newConversationSkippingIfMissing:NO]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"list emptied" run:^(SKAskSelfTest *t) {
        [t logPagesList:@"after New Conversation"];
        [t check:[[t sessionWorkPages] count] == 0 name:@"new-conversation-clears-pages" detail:[t describeWorkPages]];
        [t check:[t pagesRowCount] <= 0 name:@"pages-list-emptied" detail:[NSString stringWithFormat:@"%ld rows", (long)[t pagesRowCount]]];
        // round 5: the third tab goes away with the last page
        NSInteger state = -1;
        @try {
            state = [[[t windowController] valueForKey:@"leftSidePaneState"] integerValue];
        }
        @catch (id exception) {
        }
        [t check:[t askPagesSegmentShown] == NO && state != 2 && [t viewIsShown:[t windowViewWithIdentifier:SKSTPinnedSectionID]] == NO name:@"new-conversation-leaves-two-tabs" detail:[t leftPaneTabsDescription]];
    }]];
    [self addScenario:@"page-history-and-clear" timeout:35.0 steps:steps];

    // two pages, two rows
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest watchChatForMarkup:@[@"isochronous", @"drumlinoid"]]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:pageTwoQ label:@"two pages" timeout:15.0]];
    [steps addObject:[SKAskSelfTest stopWatchingChat]];
    [steps addObject:[SKAskSelfTest waitForWorkPages:2]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"two pages" run:^(SKAskSelfTest *t) {
        NSArray *pages = [t sessionWorkPages];
        [t check:[pages count] == 2 name:@"two-pages-made" detail:[t describeWorkPages]];
        [t checkPagesTabWithRows:2];
        [t check:[[t linkRangesAfterLabel:SKSTWorkFooterText] count] == 2 name:@"work-footer-two-links" detail:[NSString stringWithFormat:@"%lu link(s)", (unsigned long)[[t linkRangesAfterLabel:SKSTWorkFooterText] count]]];
        if ([pages count] == 2)
            [t checkTypesetPage:[pages lastObject] titleWord:@"Glacier" bodyWord:@"drumlinoid" snapshot:nil];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"two-rows"]];
    // the other path: a real click on the row that is not selected (the newest is)
    [steps addObject:[SKAskSelfTest action:@"click the first row (not selected)" run:^(SKAskSelfTest *t) {
        NSArray *pages = [t sessionWorkPages];
        [t setPageUnderTest:[pages count] == 2 ? [pages firstObject] : nil];
        [t logPagesList:@"before clicking the first row"];
        if ([t pageUnderTest] == nil || [t clickPagesRow:0] == NO)
            [t fail:@"row-click-unselected-row-opens-its-page" detail:[NSString stringWithFormat:@"no first row to click (%ld rows, %lu pages)", (long)[t pagesRowCount], (unsigned long)[pages count]]];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"overlay of the first page" run:^(SKAskSelfTest *t) {
        if ([t pageUnderTest] == nil)
            return;
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t pageUnderTest] name:@"row-click-unselected-row-opens-its-page" detail:[NSString stringWithFormat:@"shown=%d displayed %@, expected %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil", [[t pageUnderTest] title]]];
        if ([t overlayIsShown]) {
            [t checkOverlayShownForPage:[t pageUnderTest] how:@"first row"];
            [t checkOverlayPageAtTop:@"after clicking the first row"];
        }
    }]];
    [steps addObject:[SKAskSelfTest action:@"hide the overlay" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown] && SKSTCallVoid([t windowController], @"hideAskWorkPage", nil) == NO)
            SKSTLog(@"WARN %@ no -hideAskWorkPage", [t scn]);
    }]];
    [self addScenario:@"page-two" timeout:70.0 steps:steps];

    // a section in the middle of the chat text
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest watchChatForMarkup:@[@"drumlinoid"]]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:pageMidQ label:@"section mid-answer" timeout:15.0]];
    [steps addObject:[SKAskSelfTest stopWatchingChat]];
    [steps addObject:[SKAskSelfTest waitForWorkPages:1]];
    [steps addObject:[SKAskSelfTest action:@"text around the section" run:^(SKAskSelfTest *t) {
        NSString *segment = [t currentExchangeText];
        [t check:[[t sessionWorkPages] count] == 1 name:@"one-page-made" detail:[t describeWorkPages]];
        [t check:SKSTContains(segment, @"Before the page") && SKSTContains(segment, @"After the page") name:@"chat-text-around-section-kept" detail:SKSTTail(segment, 240)];
        // the gap between the two parts, without citation marks (links): the
        // cited sentence before the section is followed by its mark
        NSString *gap = [t textWithoutLinksBetween:@"U-shaped trough." and:@"After the page"];
        [t check:gap != nil && [[gap stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0 && [gap length] <= 3 name:@"no-gap-where-section-was" detail:[NSString stringWithFormat:@"between the two parts: %@", gap ? SKSTOneLine(gap, 40) : @"(not found)"]];
        [t logTranscript:@"section mid-answer"];
    }]];
    [self addScenario:@"page-mid-answer" timeout:45.0 steps:steps];

    // cut off by max_tokens inside a section: no page, the chat stands
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest watchChatForMarkup:@[@"isochronous"]]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:pageCutQ label:@"section cut off" timeout:12.0]];
    [steps addObject:[SKAskSelfTest stopWatchingChat]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"no page" run:^(SKAskSelfTest *t) {
        NSString *segment = [t currentExchangeText];
        [t check:[[t sessionWorkPages] count] == 0 name:@"cut-section-makes-no-page" detail:[t describeWorkPages]];
        [t check:[t pagesRowCount] <= 0 name:@"cut-section-no-row" detail:[NSString stringWithFormat:@"%ld rows", (long)[t pagesRowCount]]];
        [t check:SKSTContains(segment, @"depends on its length") name:@"chat-answer-kept-when-cut" detail:SKSTTail(segment, 200)];
        [t check:SKSTContains(segment, @"Making a page") == NO name:@"no-making-page-status-left" detail:SKSTTail(segment, 160)];
        [t logTranscript:@"section cut off"];
    }]];
    [self addScenario:@"page-cut-off" timeout:35.0 steps:steps];

    // hostile content: typeset, and nothing reaches the network
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest watchChatForMarkup:@[@"quarantinewort", @"beacon"]]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:hostileQ label:@"hostile page" timeout:15.0]];
    [steps addObject:[SKAskSelfTest stopWatchingChat]];
    [steps addObject:[SKAskSelfTest waitForWorkPages:1]];
    // anything the page managed to start would arrive within a few seconds
    [steps addObject:[SKAskSelfTest sleep:3.0]];
    [steps addObject:[SKAskSelfTest action:@"hostile page typeset" run:^(SKAskSelfTest *t) {
        [t checkTypesetPage:[t lastWorkPage] titleWord:@"Harmless" bodyWord:@"quarantinewort" snapshot:nil];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        [t check:[t serverBeacons] == 0 name:@"no-beacon-request" detail:[NSString stringWithFormat:@"%ld request(s) for /beacon reached the replay server (see the BEACON lines)", (long)[t serverBeacons]]];
    }]];
    [self addScenario:@"page-hostile" timeout:50.0 steps:steps];

    // six pages: the pinned section reaches its cap and scrolls on its own
    [self buildManyPinnedPagesScenario];

    // round 8: a page with a figure of every kind (WKWebView's WebAssembly, worker and fetch)
    [self buildFiguresPageScenario];

    // round 9: Pages Only mode
    [self buildPagesOnlyScenarios];

    // round 10: the list capped by the document's page count
    [self buildOnePageDocumentScenario];

    // round 11: a question replaces a running one in Pages Only; a list in use
    [self buildPagesOnlyReplaceScenarios];
    [self buildPagesUsedListScenario];

    // round 11: Claude's pages after the last page (before an At the Top scenario,
    // pages-rows-and-selection, which shows the default path intact afterwards)
    [self buildPagesAfterScenarios];

    // round 10: the rows, Save as PDF, one selection, independent scrolling
    [self buildRound10PaneScenarios];

    // round 10: what the user will judge by eye, and the icon at the end of the run
    [self buildLookScenario];
}

#pragma mark Round 9: Pages Only mode

// What the replay server's Pages Only replies carry (sse_replay_server.py)
static NSString * const SKSTChatMarker = @"chatterbloom";
static NSString * const SKSTFallbackMarker = @"moonwrackle";
static NSString * const SKSTVersionTwoMarker = @"anchorvane";
static NSString * const SKSTReplaceNotification = @"SKAskSessionDidReplaceWorkPageNotification";
static const NSInteger SKSTWorkPagesModePagesOnly = 3;
static NSString * const SKSTLighthouseQuestionText = @"SKTEST-PAGESONLY SKEXPECT-PAGESONLY When was the lighthouse at Corran Point built?";
static const NSInteger SKSTPagesOnlyMenuTag = 203;
static const NSInteger SKSTPagesOffMenuTag = 202;

static NSScrollView *SKSTFirstScrollView(NSView *root) {
    for (NSView *view in [root subviews]) {
        if ([view isKindOfClass:[NSScrollView class]])
            return (NSScrollView *)view;
        NSScrollView *inner = SKSTFirstScrollView(view);
        if (inner)
            return inner;
    }
    return nil;
}

// The question field or its field editor has the keyboard.
- (BOOL)focusInQuestionField {
    NSView *field = [self barSubview:SKSTFieldID];
    id responder = [[self window] firstResponder];
    if (field == nil || responder == nil)
        return NO;
    if (responder == field)
        return YES;
    return [responder isKindOfClass:[NSTextView class]] && [(NSTextView *)responder isFieldEditor] && [(NSTextView *)responder delegate] == (id)field;
}

- (id)sessionValue:(NSString *)key {
    @try {
        return [[self askSession] valueForKey:key];
    }
    @catch (id exception) {
        return nil;
    }
}

- (BOOL)sessionPagesOnly {
    return [[self sessionValue:@"pagesOnly"] boolValue];
}

- (id)workPage:(SKAskWorkPage *)page value:(NSString *)key {
    @try {
        return page ? [page valueForKey:key] : nil;
    }
    @catch (id exception) {
        return nil;
    }
}

// Every page settled: nothing being written, none Pending, none being replaced.
- (BOOL)allWorkPagesSettled {
    if ([[self sessionValue:@"makingWorkPage"] boolValue])
        return NO;
    for (SKAskWorkPage *page in [self sessionWorkPages] ?: @[]) {
        if ([page state] == SKAskWorkPageStatePending || [[self workPage:page value:@"beingReplaced"] boolValue])
            return NO;
    }
    return YES;
}

- (id)currentVersionOf:(SKAskWorkPage *)page {
    SEL selector = NSSelectorFromString(@"currentVersionOfWorkPage:");
    id session = [self askSession];
    if (page == nil || [session respondsToSelector:selector] == NO)
        return nil;
    id (*current)(id, SEL, id) = (id (*)(id, SEL, id))[session methodForSelector:selector];
    return current ? current(session, selector, page) : nil;
}

- (void)replacementNoted:(NSNotification *)notification {
    [self setReplacementCount:[self replacementCount] + 1];
    SKSTLog(@"PAGESONLY %@ replacement notification %lu: keys %@", [self scn], (unsigned long)[self replacementCount], SKSTOneLine([[[notification userInfo] allKeys] componentsJoinedByString:@", "], 200));
}

- (void)observeReplacements:(BOOL)on {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:SKSTReplaceNotification object:nil];
    if (on)
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(replacementNoted:) name:SKSTReplaceNotification object:nil];
}

- (NSString *)describePage:(SKAskWorkPage *)page {
    if (page == nil)
        return @"(no page)";
    NSArray *links = [self workPage:page value:@"pageLinks"];
    return [NSString stringWithFormat:@"#%lu \"%@\" %@ made-from-reply-text=%@ being-replaced=%@ links=%lu content=%luch",
            (unsigned long)[page number], SKSTOneLine([page title], 50), [page state] == SKAskWorkPageStateReady ? @"Ready" : ([page state] == SKAskWorkPageStateFailed ? @"Failed" : @"Pending"),
            [self workPage:page value:@"madeFromReplyText"] ?: @"?", [self workPage:page value:@"beingReplaced"] ?: @"?", (unsigned long)[links count], (unsigned long)[[page content] length]];
}

- (BOOL)setPagesOnly:(BOOL)on {
    return [self setWorkPagesMode:on ? SKSTWorkPagesModePagesOnly : 0];
}

- (NSUInteger)shownTextLength {
    return [[[self answerTextView] textStorage] length];
}

// The panel as the Bar owner fixed it for Pages Only: SKAskAnswerArea hidden
// with height 0 and an empty text storage.
- (BOOL)panelSuppressed {
    NSView *area = [self barSubview:SKSTAreaID];
    return (area == nil || [area isHidden]) && [self answerAreaHeight] < 0.5 && [self shownTextLength] == 0;
}

- (NSInteger)askButtonSegmentTag {
    NSView *ask = [self barSubview:SKSTAskID];
    return [ask isKindOfClass:[NSSegmentedControl class]] ? [(NSSegmentedControl *)ask tagForSegment:0] : -1;
}

- (NSString *)statusLabelText {
    NSView *label = [self barSubview:SKSTStatusLabelID];
    if ([label isKindOfClass:[NSTextField class]] == NO || [label isHiddenOrHasHiddenAncestor])
        return nil;
    return [(NSTextField *)label stringValue];
}

- (NSInteger)rowOfWorkPage:(SKAskWorkPage *)page {
    NSUInteger index = page ? [[self sessionWorkPages] indexOfObjectIdenticalTo:page] : NSNotFound;
    return index == NSNotFound ? -1 : (NSInteger)index;
}

// Round 10: Claude's rows have an "image" and a "page" column; the image
// column's view is an SKAskPageCellView around the thumbnail table's own
// image cell (thumbnailCellView), whose imageView it also exposes.
- (NSTableCellView *)pagesCellAtRow:(NSInteger)row {
    NSTableView *table = [self pagesTableView];
    if (row < 0 || row >= [table numberOfRows])
        return nil;
    NSInteger column = [table columnWithIdentifier:@"image"];
    id cell = [table viewAtColumn:column >= 0 ? column : 0 row:row makeIfNecessary:NO];
    return [cell isKindOfClass:[NSTableCellView class]] ? cell : nil;
}

- (NSTableCellView *)thumbnailCellInPagesCell:(NSTableCellView *)cell {
    id inner = nil;
    @try {
        inner = [cell valueForKey:@"thumbnailCellView"];
    }
    @catch (id exception) {
    }
    return [inner isKindOfClass:[NSTableCellView class]] ? inner : nil;
}

- (NSImageView *)imageViewInPagesCell:(NSTableCellView *)cell {
    return [cell imageView] ?: [[self thumbnailCellInPagesCell:cell] imageView];
}

- (NSProgressIndicator *)spinnerInPagesCell:(NSTableCellView *)cell {
    id spinner = nil;
    @try {
        spinner = [cell valueForKey:@"spinner"];
    }
    @catch (id exception) {
    }
    return [spinner isKindOfClass:[NSProgressIndicator class]] ? spinner : [self progressInCell:cell];
}

- (NSProgressIndicator *)progressInCell:(NSView *)cell {
    for (NSView *view in [cell subviews]) {
        if ([view isKindOfClass:[NSProgressIndicator class]])
            return (NSProgressIndicator *)view;
        NSProgressIndicator *inner = [self progressInCell:view];
        if (inner)
            return inner;
    }
    return nil;
}

// Every 50 ms while a question runs: the panel, the Ask control against the
// label, and (when a page is under test) its row across a replacement.
- (void)startPanelWatch {
    [self setPanelSamples:0];
    [self setPanelShownSamples:0];
    [self setPanelMaxHeight:0.0];
    [self setPanelFirstShown:nil];
    [self setStopDuringTypesetting:0];
    [self setTypesettingSamples:0];
    [self setReplacingSamples:0];
    [self setReplacingSpinnerShown:0];
    [self setRowImageNilSamples:0];
    [self setRowMoves:0];
    [self setOpenedBeforeReady:0];
    [self setLabelErrorSamples:0];
    [self setToolTipSamples:0];
    [self setHiddenErrorSamples:0];
    [self setHiddenToolTipSamples:0];
    [self setLabelErrorText:nil];
    [self setLabelToolTipText:nil];
    [self setOverlaySamples:0];
    [[self panelWatchTimer] invalidate];
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.05 target:self selector:@selector(panelWatchTick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [self setPanelWatchTimer:timer];
}

- (void)panelWatchTick:(NSTimer *)timer {
    [self setPanelSamples:[self panelSamples] + 1];
    if ([self watchPanel] && [self panelSuppressed] == NO) {
        NSView *area = [self barSubview:SKSTAreaID];
        [self setPanelShownSamples:[self panelShownSamples] + 1];
        [self setPanelMaxHeight:MAX([self panelMaxHeight], [self answerAreaHeight])];
        if ([self panelFirstShown] == nil)
            [self setPanelFirstShown:[NSString stringWithFormat:@"sample %lu: hidden=%d height %.1f, %lu characters shown \"%@\"", (unsigned long)[self panelSamples], [area isHidden], [self answerAreaHeight], (unsigned long)[self shownTextLength], SKSTOneLine([[self answerTextView] string], 80)]];
    }
    if ([self quietBarWatch])
        [self sampleQuietBar];
    if ([self nothingOpensWatch])
        [self sampleNothingOpens];
    NSString *label = [self statusLabelText];
    if (label && [label isEqualToString:[[self visibleLabels] lastObject] ?: @""] == NO)
        [[self visibleLabels] addObject:label];
    if ([self errorWords]) {
        NSView *labelView = [self barSubview:SKSTStatusLabelID];
        NSString *string = [labelView isKindOfClass:[NSTextField class]] ? [(NSTextField *)labelView stringValue] : nil;
        NSString *toolTip = [labelView toolTip];
        BOOL errorText = SKSTContains(string, @"\u26A0") || SKSTContains(string, [self errorWords]);
        BOOL errorTip = SKSTContains(toolTip, @"\u26A0") || SKSTContains(toolTip, [self errorWords]);
        // the user's rule is about what shows: visible error text fails;
        // error text kept in a hidden label is reported only
        if (errorText && label) {
            [self setLabelErrorSamples:[self labelErrorSamples] + 1];
            [self setLabelErrorText:string];
        }
        else if (errorText) {
            [self setHiddenErrorSamples:[self hiddenErrorSamples] + 1];
            [self setLabelErrorText:string];
        }
        // a visible status with its own tool tip (so a truncated status can be
        // read) is fine; a tool tip on a hidden label, or one with error
        // wording, is not
        if ([toolTip length] > 0 && (label == nil || errorTip)) {
            if (label == nil)
                [self setHiddenToolTipSamples:[self hiddenToolTipSamples] + 1];
            else
                [self setToolTipSamples:[self toolTipSamples] + 1];
            [self setLabelToolTipText:toolTip];
        }
        if ([self overlayIsShown] || [self displayedWorkPage] != nil)
            [self setOverlaySamples:[self overlaySamples] + 1];
    }
    if ([label hasPrefix:@"Typesetting"]) {
        [self setTypesettingSamples:[self typesettingSamples] + 1];
        if ([self askButtonSegmentTag] == 1)
            [self setStopDuringTypesetting:[self stopDuringTypesetting] + 1];
    }
    // nothing covers the document while Claude writes
    SKAskWorkPage *shown = [self displayedWorkPage];
    if (shown && [shown state] != SKAskWorkPageStateReady)
        [self setOpenedBeforeReady:[self openedBeforeReady] + 1];
    SKAskWorkPage *old = [self heldPage];
    if (old && [self watchedRow] >= 0) {
        NSInteger row = [self watchedRow];
        NSTableCellView *cell = [self pagesCellAtRow:row];
        if ([[self workPage:old value:@"beingReplaced"] boolValue]) {
            NSProgressIndicator *spinner = [self spinnerInPagesCell:cell];
            [self setReplacingSamples:[self replacingSamples] + 1];
            if (spinner && [spinner isHiddenOrHasHiddenAncestor] == NO)
                [self setReplacingSpinnerShown:[self replacingSpinnerShown] + 1];
        }
        if (cell && [[self imageViewInPagesCell:cell] image] == nil)
            [self setRowImageNilSamples:[self rowImageNilSamples] + 1];
        if ([[self pagesTableView] selectedRow] != [self watchedSelectedRow])
            [self setRowMoves:[self rowMoves] + 1];
    }
}

- (void)stopPanelWatch {
    [self setQuietBarWatch:NO];
    [self setNothingOpensWatch:NO];
    [[self panelWatchTimer] invalidate];
    [self setPanelWatchTimer:nil];
}

// Asks in Pages Only mode without the chat checks of -askAndWait: (there is
// no answer panel), watching the panel and the status label throughout.
+ (NSArray<SKSTStep> *)askOnPage:(NSString *)question label:(NSString *)label {
    return @[
        [self action:[@"ask (Pages Only) " stringByAppendingString:label] run:^(SKAskSelfTest *t) {
            [t setRowsBeforeAsk:MAX([t pagesRowCount], (NSInteger)0)];   // -1: no list yet, so no rows
            [t setPagesBeforeAsk:[[t sessionWorkPages] count]];
            [t setReplacementCount:0];
            [t setWatchPanel:YES];
            [t setVisibleLabels:[NSMutableArray array]];
            [t startQuietBarWatch];
            [t startNothingOpensWatch];
            id responder = [[t window] firstResponder];
            [t setResponderBeforeAsk:responder ? NSStringFromClass([responder class]) : @"nil"];
            [t setFocusWasInField:[t focusInQuestionField]];
            [t startActivityRecorders];
            [t startPanelWatch];
            SKSTLog(@"PAGESONLY %@ asking (%@): first responder %@; pressedMouseButtons %lu", [t scn], label, [t responderBeforeAsk], (unsigned long)[NSEvent pressedMouseButtons]);
            [t askWithButton:question];
        }],
        [self wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }],
        [self wait:@"question finished" timeout:25.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }],
        [self wait:@"every page settled" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled]; }],
        [self wait:@"status label hidden" timeout:5.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t statusLabelText] == nil; }],
        [self sleep:1.0],
        [self action:@"after the question" run:^(SKAskSelfTest *t) {
            [t endStreamPhase];
            [t stopPanelWatch];
            id responder = [[t window] firstResponder];
            SKSTLog(@"PAGESONLY %@ %@: session pagesOnly=%d; panel suppressed on %lu of %lu samples (first shown: %@); rows %ld -> %ld; pages %lu -> %lu; newest %@; overlay shown=%d displaying %@; pages list selected row %ld; first responder %@ -> %@; status label %@",
                    [t scn], label, [t sessionPagesOnly], (unsigned long)([t panelSamples] - [t panelShownSamples]), (unsigned long)[t panelSamples], [t panelFirstShown] ?: @"never",
                    (long)[t rowsBeforeAsk], (long)[t pagesRowCount], (unsigned long)[t pagesBeforeAsk], (unsigned long)[[t sessionWorkPages] count], [t describePage:[t lastWorkPage]],
                    [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nothing", (long)[[t pagesTableView] selectedRow], [t responderBeforeAsk], responder ? NSStringFromClass([responder class]) : @"nil", [t statusLabelText] ?: @"hidden");
        }]];
}

// The status label's values in a Pages Only run, in the order the Bar owner gave.
// The status label in a Pages Only run, judged on the strings it showed
// while visible (the recorder also sees strings set on the hidden label,
// such as an old "Not found"): alive from the first moment with a
// retrieval or thinking status, "Writing a page…" while a section is
// written (not for a reply with no section), "Typesetting…" after it,
// never "Answering…", hidden at the end. Both sequences are printed.
- (void)checkPagesOnlyStatus:(NSString *)label {
    [self checkPagesOnlyStatus:label expectWriting:YES];
}

- (void)checkPagesOnlyStatus:(NSString *)label expectWriting:(BOOL)expectWriting {
    // round 11 (the reader): in Pages Only the bar stays quiet from the question
    // to the page: no status, no spinner, the Ask control as when idle, the field
    // unmoved. The status sequence is still checked in other modes (tool scenarios).
    NSArray *recorded = [[self labelRecorder] values] ?: @[];
    [[self labelRecorder] stop];
    [[self activityRecorder] stop];
    SKSTLog(@"STATUS %@ %@: quiet bar broken on %lu of %lu samples (first: %@); strings set on the label [%@]; shown [%@]", [self scn], label, (unsigned long)[self quietViolations], (unsigned long)[self panelSamples], [self firstQuietViolation] ?: @"never", [recorded componentsJoinedByString:@" | "], [[self visibleLabels] componentsJoinedByString:@" | "]);
    [self check:[self quietViolations] == 0 && [self panelSamples] > 0 name:[@"pages-only-quiet-bar-" stringByAppendingString:label] detail:[NSString stringWithFormat:@"broken on %lu of %lu samples; first: %@", (unsigned long)[self quietViolations], (unsigned long)[self panelSamples], [self firstQuietViolation] ?: @"never"]];
}

// One sample of the quiet bar (Pages Only), against the idle state recorded at the question.
- (void)sampleQuietBar {
    NSView *labelView = [self barSubview:SKSTStatusLabelID];
    NSString *string = [labelView isKindOfClass:[NSTextField class]] ? [(NSTextField *)labelView stringValue] : @"";
    NSView *spinner = [self barSubview:SKSTSpinnerID];
    NSControl *control = [self askButton];
    NSSegmentedControl *segments = [control isKindOfClass:[NSSegmentedControl class]] ? (NSSegmentedControl *)control : nil;
    NSImage *image = [segments imageForSegment:0];
    NSRect field = [self windowRectOfView:[self barSubview:SKSTFieldID]];
    NSMutableArray *broken = [NSMutableArray array];
    if (labelView && ([labelView isHiddenOrHasHiddenAncestor] == NO || [string length] > 0))
        [broken addObject:[NSString stringWithFormat:@"status label %@ \"%@\"", [labelView isHiddenOrHasHiddenAncestor] ? @"hidden" : @"SHOWN", string]];
    if (spinner && [spinner isHiddenOrHasHiddenAncestor] == NO)
        [broken addObject:@"spinner SHOWN"];
    if (segments && [segments tagForSegment:0] != 0)
        [broken addObject:[NSString stringWithFormat:@"control tag %ld", (long)[segments tagForSegment:0]]];
    // the same image as when idle: the same object, an equal one, or one of the same name or description
    BOOL sameImage = image == [self idleAskImage] || [image isEqual:[self idleAskImage]] || ([image name] && [[image name] isEqualToString:[[self idleAskImage] name] ?: @""]) || ([image accessibilityDescription] && [[image accessibilityDescription] isEqualToString:[[self idleAskImage] accessibilityDescription] ?: @""]);
    if (segments && sameImage == NO)
        [broken addObject:[NSString stringWithFormat:@"control image %@ (idle %@)", [image name] ?: [image description], [[self idleAskImage] name] ?: @"unnamed"]];
    if (NSEqualRects(field, [self idleFieldFrame]) == NO)
        [broken addObject:[NSString stringWithFormat:@"field %@ (idle %@)", SKSTFrameString(field), SKSTFrameString([self idleFieldFrame])]];
    if ([broken count]) {
        [self setQuietViolations:[self quietViolations] + 1];
        if ([self firstQuietViolation] == nil)
            [self setFirstQuietViolation:[NSString stringWithFormat:@"sample %lu: %@", (unsigned long)[self panelSamples], [broken componentsJoinedByString:@"; "]]];
    }
}

- (void)startQuietBarWatch {
    NSControl *control = [self askButton];
    [self setIdleAskImage:[control isKindOfClass:[NSSegmentedControl class]] ? [(NSSegmentedControl *)control imageForSegment:0] : nil];
    [self setIdleFieldFrame:[self windowRectOfView:[self barSubview:SKSTFieldID]]];
    [self setQuietViolations:0];
    [self setFirstQuietViolation:nil];
    [self setQuietBarWatch:YES];
}

- (void)checkPagesOnlyAnswer:(NSString *)label {
    SKAskWorkPage *newest = [self lastWorkPage];
    SKAskWorkPage *current = [self currentVersionOf:newest] ?: newest;
    NSString *before = [self responderBeforeAsk];
    id responder = [[self window] firstResponder];
    NSString *after = responder ? NSStringFromClass([responder class]) : @"nil";
    [self check:[self sessionPagesOnly] name:@"pages-only-in-effect" detail:@"session.pagesOnly"];
    [self check:[self panelShownSamples] == 0 && [self panelSuppressed] name:[@"panel-stays-closed-" stringByAppendingString:label] detail:[NSString stringWithFormat:@"panel not suppressed on %lu of %lu samples (max %.1f pt); first: %@", (unsigned long)[self panelShownSamples], (unsigned long)[self panelSamples], [self panelMaxHeight], [self panelFirstShown] ?: @"never"]];
    [self check:newest && [newest state] == SKAskWorkPageStateReady name:[@"page-ready-" stringByAppendingString:label] detail:[self describePage:newest]];
    [self check:[self openedBeforeReady] == 0 name:[@"nothing-opens-before-ready-" stringByAppendingString:label] detail:[NSString stringWithFormat:@"a page not Ready was displayed on %lu sample(s)", (unsigned long)[self openedBeforeReady]]];
    // round 11 (the reader): no page opens by itself; the finished page is added to the list
    [self checkNothingOpened:label page:current];
    if ([self focusWasInField])
        [self check:[self focusInQuestionField] name:[@"focus-stays-in-question-field-" stringByAppendingString:label] detail:[NSString stringWithFormat:@"first responder %@ before, %@ after", before, after]];
    else
        SKSTLog(@"INFO %@ first responder %@ before, %@ after (not the question field before)", [self scn], before, after);
    [self checkPagesOnlyStatus:label expectWriting:[self expectNoWriting] == NO];
}

+ (NSArray<SKSTStep> *)pagesOnlyStart {
    NSMutableArray *steps = [NSMutableArray arrayWithObject:[self requireTypesetter]];
    [steps addObjectsFromArray:[self ensureIdleBarOpenAndClean]];
    [steps addObject:[self action:@"Pages Only mode; pane open; focus in the question field" run:^(SKAskSelfTest *t) {
        if ([t setPagesOnly:YES] == NO)
            [t skipScenario:@"could not set Pages Only mode (see the MODE line)"];
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
        // round 11: start on the thumbnails tab; a new page must leave the pane as it is
        [t selectLeftPaneTab:SKSTTabThumbnails];
        [t observeReplacements:YES];
        NSView *field = [t barSubview:SKSTFieldID];
        if (field)
            [[t window] makeFirstResponder:field];
    }]];
    [steps addObject:[self sleep:0.5]];
    return steps;
}

+ (SKSTStep)pagesOnlyEnd {
    return [self action:@"close the overlay; New Conversation" run:^(SKAskSelfTest *t) {
        [t stopPanelWatch];
        [t setWatchedRow:-1];
        [t setHeldPage:nil];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t newConversationSkippingIfMissing:NO];
        [t observeReplacements:NO];
    }];
}

- (void)checkPagesOnlyMenu {
    NSMenu *menu = [self fieldMenu];
    [menu update];
    NSMenuItem *item = [menu itemWithTag:SKSTPagesOnlyMenuTag];
    NSInteger index = item ? [menu indexOfItem:item] : -1;
    NSInteger off = [menu indexOfItemWithTag:SKSTPagesOffMenuTag];
    id represented = [item representedObject];
    SKSTLog(@"MENU %@ Pages Only item: \"%@\" at %ld (Off at %ld), represented %@, action %@, state %ld", [self scn], [item title] ?: @"MISSING", (long)index, (long)off, represented ?: @"nil", item ? NSStringFromSelector([item action]) : @"-", (long)[item state]);
    [self check:item != nil && [[item title] isEqualToString:@"Pages Only"] && off >= 0 && index == off + 1 && [represented isEqual:@3] name:@"pages-only-menu-item" detail:[NSString stringWithFormat:@"\"%@\" at %ld, Off at %ld, represented object %@", [item title] ?: @"missing", (long)index, (long)off, represented ?: @"nil"]];
}

- (NSInteger)menuStateOfTag:(NSInteger)tag {
    NSMenu *menu = [self fieldMenu];
    [menu update];
    return [[menu itemWithTag:tag] state];
}

// Chooses Pages Only from the menu, then puts the stored value back.
- (void)choosePagesOnlyThenRestore {
    NSMenu *menu = [self fieldMenu];
    [menu update];
    NSInteger index = [menu indexOfItemWithTag:SKSTPagesOnlyMenuTag];
    if (index < 0) {
        [self fail:@"pages-only-menu-choose" detail:@"no item #203"];
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *domain = [[NSBundle mainBundle] bundleIdentifier];
    id stored = domain ? [[defaults persistentDomainForName:domain] objectForKey:SKSTWorkPagesModeKey] : nil;
    [self setWorkPagesMode:-1];   // the menu writes the stored value; the argument domain must not mask it
    [menu performActionForItemAtIndex:index];
    NSInteger chosen = [self reportedIntegerSetting:@"workPagesMode"];
    NSInteger state = [self menuStateOfTag:SKSTPagesOnlyMenuTag];
    BOOL on = [self sessionPagesOnly];
    if (stored)
        [defaults setObject:stored forKey:SKSTWorkPagesModeKey];
    else
        [defaults removeObjectForKey:SKSTWorkPagesModeKey];
    [self setWorkPagesMode:0];
    SKSTLog(@"MENU %@ chose Pages Only: +workPagesMode %ld, item state %ld, session pagesOnly %d; stored value put back to %@; now +workPagesMode %ld, session pagesOnly %d", [self scn], (long)chosen, (long)state, on, stored ?: @"(unset)", (long)[self reportedIntegerSetting:@"workPagesMode"], [self sessionPagesOnly]);
    [self check:chosen == SKSTWorkPagesModePagesOnly && state == NSControlStateValueOn && on name:@"pages-only-menu-choose" detail:[NSString stringWithFormat:@"mode %ld, check mark %ld, session pagesOnly %d", (long)chosen, (long)state, on]];
}

// Chooses a Claude's pages item from the field's menu (200 + mode), as the
// reader would; then the stored value is put back and the mode kept for the
// rest of the scenario in the argument domain (restored at its end).
- (void)chooseWorkPagesModeFromMenu:(NSInteger)mode {
    NSMenu *menu = [self fieldMenu];
    [menu update];
    NSInteger index = [menu indexOfItemWithTag:200 + mode];
    if (index < 0) {
        [self fail:@"work-pages-menu-choose" detail:[NSString stringWithFormat:@"no item #%ld", (long)(200 + mode)]];
        [self setWorkPagesMode:mode];
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *domain = [[NSBundle mainBundle] bundleIdentifier];
    id stored = domain ? [[defaults persistentDomainForName:domain] objectForKey:SKSTWorkPagesModeKey] : nil;
    [self setWorkPagesMode:-1];
    [menu performActionForItemAtIndex:index];
    NSInteger chosen = [self reportedIntegerSetting:@"workPagesMode"];
    if (stored)
        [defaults setObject:stored forKey:SKSTWorkPagesModeKey];
    else
        [defaults removeObjectForKey:SKSTWorkPagesModeKey];
    [self setWorkPagesMode:mode];
    SKSTLog(@"MENU %@ chose #%ld from the menu: +workPagesMode %ld; stored value put back to %@; session pagesOnly %d", [self scn], (long)(200 + mode), (long)chosen, stored ?: @"(unset)", [self sessionPagesOnly]);
    [self check:chosen == mode name:@"work-pages-menu-choose" detail:[NSString stringWithFormat:@"+workPagesMode %ld after choosing #%ld", (long)chosen, (long)(200 + mode)]];
}

- (NSRect)rectOfLink:(NSDictionary *)link {
    return NSMakeRect([[link objectForKey:@"x"] doubleValue], [[link objectForKey:@"y"] doubleValue], [[link objectForKey:@"w"] doubleValue], [[link objectForKey:@"h"] doubleValue]);
}

// Each link rectangle against the reference's text found by PDFKit in the
// typeset PDF; both rectangles logged for every link, with the media box.
// The replayed page (SKTEST-PAGEREFS) has "(p. 3)", "(pp. 4-5)", "(p. 1)" at
// the end of a long line and "(p. 99)", which must stay plain. A link is the
// line box of its text (Figures owner): the glyph bounds' centre must lie
// inside it and most of the glyph bounds' area must be covered.
- (void)checkReferencesOfPage:(SKAskWorkPage *)page {
    NSArray *links = [self workPage:page value:@"pageLinks"];
    PDFDocument *document = [[page PDFData] length] > 0 ? [[PDFDocument alloc] initWithData:[page PDFData]] : nil;
    PDFPage *pdfPage = [document pageCount] > 0 ? [document pageAtIndex:0] : nil;
    NSRect media = pdfPage ? [pdfPage boundsForBox:kPDFDisplayBoxMediaBox] : NSZeroRect;
    NSDictionary *expected = @{@"p. 3": @2, @"pp. 4-5": @3, @"pp. 4\u20135": @3, @"p. 1": @0, @"p. 99": @-1};
    NSMutableArray *referenceRects = [NSMutableArray array];
    for (NSString *reference in @[@"p. 3", @"pp. 4-5", @"pp. 4\u20135", @"p. 1", @"p. 99"]) {
        for (PDFSelection *selection in [document findString:reference withOptions:NSLiteralSearch] ?: @[]) {
            NSArray *lines = [selection selectionsByLine];
            NSRect bounds = [selection boundsForPage:pdfPage];
            [referenceRects addObject:@[reference, [NSValue valueWithRect:bounds]]];
            SKSTLog(@"PAGESONLY %@ reference text \"%@\" at %@ on %lu line(s)", [self scn], reference, NSStringFromRect(bounds), (unsigned long)MAX([lines count], (NSUInteger)1));
        }
    }
    SKSTLog(@"PAGESONLY %@ typeset page media box origin %@ size %@; %lu link(s)", [self scn], NSStringFromPoint(media.origin), NSStringFromSize(media.size), (unsigned long)[links count]);
    NSUInteger documentPages = [[[self pdfView] document] pageCount];
    NSMutableArray *linkedPages = [NSMutableArray array];
    NSMutableArray *problems = [NSMutableArray array];
    NSUInteger covering = 0, beyond = 0, insideMedia = 0;
    for (NSUInteger i = 0; i < [links count]; i++) {
        NSDictionary *link = [[links objectAtIndex:i] isKindOfClass:[NSDictionary class]] ? [links objectAtIndex:i] : @{};
        NSRect r = [self rectOfLink:link];
        NSInteger target = [[link objectForKey:@"page"] integerValue];
        if (target < 0 || (NSUInteger)target >= documentPages)
            beyond++;
        [linkedPages addObject:[NSNumber numberWithInteger:target]];
        if (NSContainsRect(NSInsetRect(media, -0.5, -0.5), r))
            insideMedia++;
        NSString *covers = @"nothing";
        NSRect best = NSZeroRect;
        CGFloat bestShare = 0.0;
        BOOL centreInside = NO;
        for (NSArray *entry in referenceRects) {
            NSRect text = [[entry objectAtIndex:1] rectValue];
            NSRect both = NSIntersectionRect(r, text);
            CGFloat area = NSWidth(text) * NSHeight(text);
            CGFloat share = area > 0.0 ? NSWidth(both) * NSHeight(both) / area : 0.0;
            if (share > bestShare) {
                bestShare = share;
                best = text;
                covers = [entry objectAtIndex:0];
                centreInside = NSPointInRect(NSMakePoint(NSMidX(text), NSMidY(text)), r);
            }
        }
        BOOL oneLine = NSHeight(best) > 0.0 && NSHeight(r) <= 2.0 * NSHeight(best);
        BOOL ok = centreInside && bestShare >= 0.7 && oneLine && [[expected objectForKey:covers] integerValue] == target;
        if (ok)
            covering++;
        else
            [problems addObject:[NSString stringWithFormat:@"link %lu (page %ld) over \"%@\": centre inside %d, %.0f%% covered, one line %d", (unsigned long)i + 1, (long)target, covers, centreInside, 100.0 * bestShare, oneLine]];
        SKSTLog(@"PAGESONLY %@ link %lu -> page index %ld: link rect %@; nearest reference text \"%@\" %@; glyph centre inside %d; %.0f%% of the glyph bounds inside the link; link %.1f pt tall for %.1f pt of glyphs", [self scn], (unsigned long)i + 1, (long)target, NSStringFromRect(r), covers, NSStringFromRect(best), centreInside, 100.0 * bestShare, NSHeight(r), NSHeight(best));
    }
    NSArray *sortedPages = [linkedPages sortedArrayUsingSelector:@selector(compare:)];
    SKSTLog(@"PAGESONLY %@ %lu link(s) to pages %@; %lu cover their reference; %lu inside the media box; %lu point past the document (%lu pages); reference text found at %lu place(s)", [self scn], (unsigned long)[links count], [sortedPages componentsJoinedByString:@","], (unsigned long)covering, (unsigned long)insideMedia, (unsigned long)beyond, (unsigned long)documentPages, (unsigned long)[referenceRects count]);
    [self check:[links count] == 3 && covering == 3 name:@"reference-links-cover-their-text" detail:[problems count] ? [problems componentsJoinedByString:@"; "] : [NSString stringWithFormat:@"%lu of %lu links cover their reference", (unsigned long)covering, (unsigned long)[links count]]];
    [self check:[sortedPages isEqualToArray:@[@0, @2, @3]] && beyond == 0 name:@"reference-links-point-at-their-pages" detail:[NSString stringWithFormat:@"pages %@ (expected 0, 2, 3: one link per reference, the first page of a range, nothing for p. 99)", [sortedPages componentsJoinedByString:@","]]];
    [self check:insideMedia == [links count] name:@"reference-links-inside-page" detail:[NSString stringWithFormat:@"%lu of %lu inside the media box", (unsigned long)insideMedia, (unsigned long)[links count]]];
    NSBitmapImageRep *band = pdfPage ? SKSTRenderPDFPage(pdfPage, 1224.0, 2400.0) : nil;
    if (band)
        [self writeSnapshotRep:band name:@"pages-only-references-typeset"];
}

// A press the way the Pane owner asked: the later events queued, the
// mouse-down sent with -sendEvent: (PDFView tracks the drag in its own loop).
- (void)pressAt:(NSPoint)p releaseAt:(NSPoint)q what:(NSString *)what {
    [self deliverPressAt:p releaseAt:q window:[self window] table:nil what:what];
}

static NSString *SKSTResponderChain(NSResponder *responder) {
    NSMutableArray *names = [NSMutableArray array];
    while (responder && [names count] < 14) {
        [names addObject:NSStringFromClass([responder class])];
        responder = [responder nextResponder];
    }
    return [names componentsJoinedByString:@" > "];
}

// A real press, round 10. The later events (a drag if q differs from p,
// then the mouse-up) are queued first, so whatever tracking loop the press
// starts finds them and never waits. On CI the app is never active: a view
// that refuses the first mouse would have the click spent on activating the
// window (the first-mouse gate), so then -mouseDown: is called on the hit
// view directly, as the window does for a reader whose window is key, and
// a CLICK line says the gate was bypassed. Everything after the gate is the
// app's own code: the responder chain, tracking loops, clickedRow, actions.
- (NSString *)deliverPressAt:(NSPoint)p releaseAt:(NSPoint)q window:(NSWindow *)w table:(NSTableView *)table what:(NSString *)what {
    NSTimeInterval time = [[NSProcessInfo processInfo] systemUptime];
    NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p modifierFlags:0 timestamp:time windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
    NSEvent *drag = NSEqualPoints(p, q) ? nil : [NSEvent mouseEventWithType:NSEventTypeLeftMouseDragged location:q modifierFlags:0 timestamp:time + 0.03 windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
    NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:q modifierFlags:0 timestamp:time + 0.06 windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:0.0f];
    if (down == nil || up == nil) {
        SKSTLog(@"WARN %@ could not create the mouse events for %@", [self scn], what);
        return @"no events";
    }
    NSView *hit = [[[w contentView] superview] hitTest:p];
    BOOL firstMouse = [hit acceptsFirstMouse:down];
    BOOL gated = ([w isKeyWindow] == NO || [NSApp isActive] == NO) && firstMouse == NO;
    NSString *chain = SKSTResponderChain(hit);
    if (drag)
        [NSApp postEvent:drag atStart:NO];
    [NSApp postEvent:up atStart:NO];
    NSString *how;
    if (gated && table && (hit == table || [hit isDescendantOf:table])) {
        // a reader's click on a row: during a real mouse-down NSTableView's
        // hitTest: returns the table itself for a cell's image view (it looks
        // at the current event), so the window calls -mouseDown: on the table;
        // a stand-alone hitTest: has no current event and returns the subview
        how = [NSString stringWithFormat:@"gate bypassed: -mouseDown: called on the table %@ (the hit view was %@)", [table className], [hit className] ?: @"nil"];
        [table mouseDown:down];
    } else if (gated) {
        how = [NSString stringWithFormat:@"gate bypassed: -mouseDown: called on the hit view %@", [hit className] ?: @"nil"];
        [hit mouseDown:down];
    } else {
        how = @"through -[NSApplication sendEvent:]";
        [NSApp sendEvent:down];
    }
    SKSTLog(@"CLICK %@ %@: down at %@, up at %@%@; window key=%d app active=%d; hit %@ acceptsFirstMouse=%d; %@; responder chain %@ (SKAskPagePDFView in it: %d); pressedMouseButtons %lu", [self scn], what, NSStringFromPoint(p), NSStringFromPoint(q), drag ? @" (dragged)" : @"", [w isKeyWindow], [NSApp isActive], [hit className] ?: @"nil", firstMouse, how, chain, SKSTContains(chain, @"SKAskPagePDFView"), (unsigned long)[NSEvent pressedMouseButtons]);
    if (table) {
        __weak SKAskSelfTest *weakSelf = self;
        __weak NSTableView *weakTable = table;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SKAskSelfTest *strongSelf = weakSelf;
            NSTableView *strongTable = weakTable;
            SKSTLog(@"CLICK %@ after the %@: clickedRow %ld, selectedRow %ld; displayed page %@", [strongSelf scn], what, strongTable ? (long)[strongTable clickedRow] : -2L, strongTable ? (long)[strongTable selectedRow] : -2L, [[strongSelf displayedWorkPage] title] ?: @"nil");
        });
    }
    return how;
}

- (NSDictionary *)linkToPage:(NSInteger)pageIndex of:(SKAskWorkPage *)page {
    for (NSDictionary *link in [self workPage:page value:@"pageLinks"] ?: @[]) {
        if ([link isKindOfClass:[NSDictionary class]] && [[link objectForKey:@"page"] integerValue] == pageIndex)
            return link;
    }
    return nil;
}

// The link's centre in window coordinates (Pane owner's steps 1 and 2).
- (BOOL)windowPointOfLink:(NSDictionary *)link point:(NSPoint *)point {
    PDFView *overlayPDF = (PDFView *)[self windowViewWithIdentifier:SKSTOverlayPDFID];
    if (link == nil || [overlayPDF isKindOfClass:[PDFView class]] == NO || [[overlayPDF document] pageCount] == 0)
        return NO;
    NSRect r = [self rectOfLink:link];
    NSPoint centre = NSMakePoint(NSMidX(r), NSMidY(r));
    NSPoint inView = [overlayPDF convertPoint:centre fromPage:[[overlayPDF document] pageAtIndex:0]];
    *point = [overlayPDF convertPoint:inView toView:nil];
    SKSTLog(@"PAGESONLY %@ link to page index %@: centre %@ on the typeset page -> %@ in the overlay's view (inside %d) -> %@ in the window", [self scn], [link objectForKey:@"page"], NSStringFromPoint(centre), NSStringFromPoint(inView), NSPointInRect(inView, [overlayPDF visibleRect]), NSStringFromPoint(*point));
    return YES;
}

- (void)logDocumentState:(NSString *)moment {
    id responder = [[self window] firstResponder];
    SKSTLog(@"PAGESONLY %@ [%@] overlay shown=%d displaying %@; document page index %ld; first responder %@ (the PDF view: %d); thumbnails selected row %ld; pages list selected row %ld; pinned section %@", [self scn], moment, [self overlayIsShown], [[self displayedWorkPage] title] ?: @"nil", (long)[self currentPageIndex], responder ? NSStringFromClass([responder class]) : @"nil", responder == [self pdfView], (long)[[self thumbnailTable] selectedRow], (long)[[self pagesTableView] selectedRow], [self pinnedSection] ? ([self viewIsShown:[self pinnedSection]] ? @"shown" : @"hidden") : @"absent");
}

- (void)buildPagesOnlyScenarios {
    NSMutableArray *steps;

    // the menu item and its check mark; choosing it, with the stored value put back
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"the Pages Only item" run:^(SKAskSelfTest *t) {
        [t checkPagesOnlyMenu];
        [t setPagesOnly:YES];
        NSInteger on = [t menuStateOfTag:SKSTPagesOnlyMenuTag], automatic = [t menuStateOfTag:200];
        BOOL sessionOn = [t sessionPagesOnly];
        [t setPagesOnly:NO];
        NSInteger off = [t menuStateOfTag:SKSTPagesOnlyMenuTag];
        BOOL sessionOff = [t sessionPagesOnly];
        [t check:on == NSControlStateValueOn && automatic != NSControlStateValueOn && off != NSControlStateValueOn name:@"pages-only-checkmark-follows-mode" detail:[NSString stringWithFormat:@"Pages Only %ld (Automatic %ld) in the mode, %ld out of it", (long)on, (long)automatic, (long)off]];
        [t check:sessionOn && sessionOff == NO name:@"session-pages-only-follows-mode" detail:[NSString stringWithFormat:@"pagesOnly %d in the mode, %d out of it", sessionOn, sessionOff]];
        [t choosePagesOnlyThenRestore];
    }]];
    [self addScenario:@"pages-only-menu" timeout:15.0 steps:steps];

    // a question: no panel, a quiet bar, a row; nothing opens by itself (round 11)
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGESONLY SKEXPECT-PAGESONLY When was the lighthouse at Corran Point built?" label:@"page only"]];
    [steps addObject:[SKAskSelfTest action:@"the page; the pane as it was; the reader chooses the third tab" run:^(SKAskSelfTest *t) {
        [t checkPagesOnlyAnswer:@"page-only"];
        // round 11: the third segment appears but is not chosen; the pinned section is not shown
        [t check:[t askPagesSegmentShown] && [[t leftPaneTabs] selectedSegment] == SKSTTabThumbnails && [t viewIsShown:[t pinnedSection]] == NO name:@"pages-only-third-tab-appears-not-chosen" detail:[NSString stringWithFormat:@"%@; pinned section shown %d", [t leftPaneTabsDescription], [t viewIsShown:[t pinnedSection]]]];
        [t selectLeftPaneTab:SKSTTabPages];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"the row is there" run:^(SKAskSelfTest *t) {
        [t check:MAX([t pagesRowCount], (NSInteger)0) == [t rowsBeforeAsk] + 1 name:@"pages-only-row-appears" detail:[NSString stringWithFormat:@"rows %ld -> %ld", (long)[t rowsBeforeAsk], (long)[t pagesRowCount]]];
        id answerText = [[t lastAnswer] valueForKey:@"text"];
        [t check:[answerText length] == 0 name:@"pages-only-answer-text-empty" detail:[NSString stringWithFormat:@"answer.text %lu characters", (unsigned long)[answerText length]]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        if ([t serverPagesOnlyPinned])
            [t check:[t serverPagesOnlyPrompt] name:@"pages-only-prompt-sent" detail:@"the request's system prompt has the mode's wording"];
        else
            SKSTLog(@"INFO %@ the mode's prompt wording is not pinned in the replay server yet (found=%d)", [t scn], [t serverPagesOnlyPrompt]);
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest openNewestPageByRow]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-only-page-open"]];
    // round 10: the short page's row is as tall as a long page's (page-shaped thumbnails)
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGEV1 SKEXPECT-PAGESONLY Make study notes on the pendulum." label:@"a second, longer page"]];
    [steps addObject:[SKAskSelfTest action:@"rows of equal height, whole in the section" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        NSTableView *table = [t pagesTableView];
        NSInteger rows = [table numberOfRows];
        CGFloat first = rows > 0 ? NSHeight([table rectOfRow:0]) : 0.0, second = rows > 1 ? NSHeight([table rectOfRow:1]) : 0.0;
        NSIndexSet *whole = [t wholeRowsShownIn:table];
        SKSTLog(@"ROW %@ %ld rows: \"%@\" %.1f high, \"%@\" %.1f high; wholly shown %@; section %@", [t scn], (long)rows, [[[t sessionWorkPages] firstObject] title] ?: @"?", first, [[[t sessionWorkPages] lastObject] title] ?: @"?", second, whole, SKSTFrameString([t windowRectOfView:[t pinnedSection]]));
        [t check:rows == 2 && fabs(first - second) <= 0.5 name:@"short-page-row-as-tall-as-others" detail:[NSString stringWithFormat:@"%.1f and %.1f", first, second]];
        [t check:[whole containsIndex:0] && [whole containsIndex:1] name:@"short-page-row-whole-in-section" detail:[NSString stringWithFormat:@"wholly shown %@", whole]];
        // round 11: numbered rows, the title only as tool tips
        for (NSInteger row = 0; row < rows && row < 2; row++)
            [t checkPinnedRowCells:row moment:@"pages-only"];
        [t checkPinnedListWidths:@"pages-only"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"pages-only-two-rows"]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-answer" timeout:95.0 steps:steps];

    // chat text beside the page is shown nowhere
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGESCHAT SKEXPECT-PAGESONLY When was the lighthouse at Corran Point built?" label:@"chat beside the page"]];
    [steps addObject:[SKAskSelfTest action:@"the chat text is nowhere" run:^(SKAskSelfTest *t) {
        [t checkPagesOnlyAnswer:@"chat-beside"];
        NSString *shown = [[t answerTextView] string] ?: @"";
        NSString *content = [[t lastWorkPage] content] ?: @"";
        NSString *answerText = [[t lastAnswer] valueForKey:@"text"] ?: @"";
        [t check:SKSTContains(shown, SKSTChatMarker) == NO && SKSTContains(content, SKSTChatMarker) == NO && [answerText length] == 0 name:@"chat-text-outside-page-not-shown" detail:[NSString stringWithFormat:@"shown %d, on the page %d, answer.text %lu characters", SKSTContains(shown, SKSTChatMarker), SKSTContains(content, SKSTChatMarker), (unsigned long)[answerText length]]];
        [t setPagesOnly:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"not in the transcript either" run:^(SKAskSelfTest *t) {
        NSString *text = [[t answerTextView] string] ?: @"";
        [t check:SKSTContains(text, SKSTChatMarker) == NO && SKSTContains(text, SKSTWorkFooterText) name:@"chat-text-not-in-transcript" detail:[NSString stringWithFormat:@"marker %@, \"Claude made:\" %@", SKSTContains(text, SKSTChatMarker) ? @"FOUND" : @"absent", SKSTContains(text, SKSTWorkFooterText) ? @"there" : @"MISSING"]];
    }]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-chat-hidden" timeout:70.0 steps:steps];

    // a reply with no page becomes a page
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGESNONE SKEXPECT-PAGESONLY How was the lighthouse kept burning?" label:@"no page in the reply"]];
    [steps addObject:[SKAskSelfTest action:@"the page made from the reply" run:^(SKAskSelfTest *t) {
        [t setExpectNoWriting:YES];
        [t checkPagesOnlyAnswer:@"fallback"];
        [t setExpectNoWriting:NO];
        [t selectLeftPaneTab:SKSTTabPages];
        [[t pinnedSection] layoutSubtreeIfNeeded];
        SKAskWorkPage *page = [t lastWorkPage];
        [t check:[[t workPage:page value:@"madeFromReplyText"] boolValue] && SKSTContains([page content], SKSTFallbackMarker) name:@"reply-without-page-becomes-page" detail:[t describePage:page]];
        [t check:MAX([t pagesRowCount], (NSInteger)0) == [t rowsBeforeAsk] + 1 name:@"fallback-row-appears" detail:[NSString stringWithFormat:@"rows %ld -> %ld", (long)[t rowsBeforeAsk], (long)[t pagesRowCount]]];
    }]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-fallback" timeout:70.0 steps:steps];

    // the same title written again replaces the page in place (Pages Only)
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGEV1 SKEXPECT-PAGESONLY Make study notes on the pendulum." label:@"first version"]];
    [steps addObject:[SKAskSelfTest action:@"first version (nothing opens)" run:^(SKAskSelfTest *t) {
        [t checkPagesOnlyAnswer:@"version-one"];
        SKAskWorkPage *first = [t lastWorkPage];
        [t setHeldPage:first];
        [t setWatchedRow:[t rowOfWorkPage:first]];
    }]];
    // round 11: the reader opens it; the new version then follows the open page
    [steps addObjectsFromArray:[SKAskSelfTest openNewestPageByRow]];
    [steps addObject:[SKAskSelfTest action:@"the page open; scroll the overlay down a little" run:^(SKAskSelfTest *t) {
        [t setRowsAfterFirst:[t pagesRowCount]];
        [t setWatchedSelectedRow:[[t pagesTableView] selectedRow]];
        PDFView *overlayPDF = (PDFView *)[t windowViewWithIdentifier:SKSTOverlayPDFID];
        NSScrollView *scroll = [overlayPDF isKindOfClass:[PDFView class]] ? SKSTFirstScrollView(overlayPDF) : nil;
        NSClipView *clip = [scroll contentView];
        CGFloat room = NSHeight([[scroll documentView] frame]) - NSHeight([clip bounds]);
        [t setScrollBeforeReplace:-1.0];
        if (clip && room > 40.0) {
            CGFloat y = [[scroll documentView] isFlipped] ? 40.0 : NSMaxY([[scroll documentView] frame]) - NSHeight([clip bounds]) - 40.0;
            [clip scrollToPoint:NSMakePoint(NSMinX([clip bounds]), y)];
            [scroll reflectScrolledClipView:clip];
            [t setScrollBeforeReplace:40.0];
        }
        SKSTLog(@"PAGESONLY %@ before the replacement: row %ld, selected row %ld; overlay scroll room %.1f pt, scrolled %.1f pt below the page top", [t scn], (long)[t watchedRow], (long)[t watchedSelectedRow], room, [t scrollBeforeReplace]);
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGEV2 SKEXPECT-PAGESONLY Add the escapement to that page." label:@"second version"]];
    [steps addObject:[SKAskSelfTest action:@"replaced in place" run:^(SKAskSelfTest *t) {
        SKAskWorkPage *newest = [t lastWorkPage];
        id current = [t currentVersionOf:[t heldPage]];
        NSInteger row = [t watchedRow];
        id atRow = row >= 0 && row < (NSInteger)[[t sessionWorkPages] count] ? [[t sessionWorkPages] objectAtIndex:(NSUInteger)row] : nil;
        [t checkPagesOnlyStatus:@"version-two"];
        [t check:[t panelShownSamples] == 0 name:@"panel-stays-closed-version-two" detail:[t panelFirstShown] ?: @"never shown"];
        [t check:[t pagesRowCount] == [t rowsAfterFirst] && [[t sessionWorkPages] count] == [t pagesBeforeAsk] name:@"replacement-keeps-one-row" detail:[NSString stringWithFormat:@"rows %ld after the first version, %ld after the second; pages %lu", (long)[t rowsAfterFirst], (long)[t pagesRowCount], (unsigned long)[[t sessionWorkPages] count]]];
        [t check:atRow == newest && newest != [t heldPage] && SKSTContains([newest content], SKSTVersionTwoMarker) && [t replacementCount] == 1 name:@"replacement-new-version-in-place" detail:[NSString stringWithFormat:@"row %ld holds %@; %lu replacement notification(s)", (long)row, [t describePage:atRow], (unsigned long)[t replacementCount]]];
        [t check:current == newest name:@"current-version-of-old-page" detail:[NSString stringWithFormat:@"currentVersionOfWorkPage: gives %@", current ? [t describePage:current] : @"nil"]];
        [t check:[t overlayIsShown] && [t displayedWorkPage] == newest name:@"overlay-follows-replacement" detail:[NSString stringWithFormat:@"overlay shown=%d displaying %@", [t overlayIsShown], [t describePage:[t displayedWorkPage]]]];
        [t check:[t replacingSamples] == 0 || [t replacingSpinnerShown] == [t replacingSamples] name:@"replacing-row-shows-spinner" detail:[NSString stringWithFormat:@"spinner shown on %lu of %lu samples while beingReplaced", (unsigned long)[t replacingSpinnerShown], (unsigned long)[t replacingSamples]]];
        if ([t replacingSamples] == 0)
            SKSTLog(@"INFO %@ beingReplaced was never seen on a sample", [t scn]);
        [t check:[t rowImageNilSamples] == 0 name:@"replacing-row-image-never-nil" detail:[NSString stringWithFormat:@"no image on %lu of %lu samples", (unsigned long)[t rowImageNilSamples], (unsigned long)[t panelSamples]]];
        [t check:[t rowMoves] == 0 && [[t pagesTableView] selectedRow] == [t watchedSelectedRow] name:@"replacement-keeps-selected-row" detail:[NSString stringWithFormat:@"selected row %ld before, %ld after; changed on %lu sample(s)", (long)[t watchedSelectedRow], (long)[[t pagesTableView] selectedRow], (unsigned long)[t rowMoves]]];
        PDFView *overlayPDF = (PDFView *)[t windowViewWithIdentifier:SKSTOverlayPDFID];
        NSScrollView *scroll = [overlayPDF isKindOfClass:[PDFView class]] ? SKSTFirstScrollView(overlayPDF) : nil;
        NSRect visible = [[scroll contentView] bounds];
        CGFloat below = [[scroll documentView] isFlipped] ? NSMinY(visible) : NSMaxY([[scroll documentView] frame]) - NSMaxY(visible);
        SKSTLog(@"PAGESONLY %@ after the replacement: %.1f pt below the page top (%.1f before)", [t scn], below, [t scrollBeforeReplace]);
        if ([t scrollBeforeReplace] > 0.0)
            [t check:fabs(below - [t scrollBeforeReplace]) <= 2.0 name:@"replacement-keeps-scroll-place" detail:[NSString stringWithFormat:@"%.1f pt below the top, %.1f before", below, [t scrollBeforeReplace]]];
        else
            SKSTLog(@"INFO %@ the first version did not scroll: scroll place not checked", [t scn]);
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-only-replaced"]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-replace" timeout:110.0 steps:steps];

    // round 11: written again while NOT open: nothing opens, one row, the new version once Ready
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGEV1 SKEXPECT-PAGESONLY Make study notes on the pendulum." label:@"first version, left closed"]];
    [steps addObject:[SKAskSelfTest action:@"first version, not opened" run:^(SKAskSelfTest *t) {
        [t checkPagesOnlyAnswer:@"closed-version-one"];
        [t setHeldPage:[t lastWorkPage]];
        [t setWatchedRow:[t rowOfWorkPage:[t lastWorkPage]]];
        [t selectLeftPaneTab:SKSTTabPages];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"the row, not opened" run:^(SKAskSelfTest *t) { [t setRowsAfterFirst:[t pagesRowCount]]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGEV2 SKEXPECT-PAGESONLY Add the escapement to that page." label:@"second version, page closed"]];
    [steps addObject:[SKAskSelfTest action:@"nothing opened; the row holds the new version" run:^(SKAskSelfTest *t) {
        NSInteger row = [t watchedRow];
        SKAskWorkPage *atRow = row >= 0 && row < (NSInteger)[[t sessionWorkPages] count] ? [[t sessionWorkPages] objectAtIndex:(NSUInteger)row] : nil;
        [t checkNothingOpened:@"closed-version-two" page:atRow];
        [t checkPagesOnlyStatus:@"closed-version-two"];
        SKSTLog(@"PAGESONLY %@ written again while closed: rows %ld -> %ld; row %ld holds %@; overlay %d", [t scn], (long)[t rowsAfterFirst], (long)[t pagesRowCount], (long)row, [t describePage:atRow], [t overlayIsShown]);
        [t check:[t overlayIsShown] == NO && [t pagesRowCount] == [t rowsAfterFirst] && atRow != [t heldPage] && [atRow state] == SKAskWorkPageStateReady && SKSTContains([atRow content], SKSTVersionTwoMarker) && [t currentVersionOf:[t heldPage]] == atRow name:@"replacement-while-closed-stays-closed" detail:[NSString stringWithFormat:@"overlay %d; rows %ld -> %ld; row %ld %@", [t overlayIsShown], (long)[t rowsAfterFirst], (long)[t pagesRowCount], (long)row, [t describePage:atRow]]];
    }]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-replace-closed" timeout:70.0 steps:steps];

    // round 11: Pages Only with the pane closed: it stays closed; the reader opens it, chooses the tab, the row
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObject:[SKAskSelfTest action:@"close the pane" run:^(SKAskSelfTest *t) {
        if ([t leftPaneOpen])
            [t toggleLeftPane];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"pane closed" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:SKSTLighthouseQuestionText label:@"pane closed"]];
    [steps addObject:[SKAskSelfTest action:@"the pane stayed closed; the reader opens it on the third tab" run:^(SKAskSelfTest *t) {
        [t checkPagesOnlyAnswer:@"pane-closed"];
        [t check:[t leftPaneOpen] == NO name:@"pages-only-pane-stays-closed" detail:[t leftPaneStateDescription]];
        [t toggleLeftPane];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"pane open" timeout:3.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen]; }]];
    [steps addObject:[SKAskSelfTest action:@"the third tab" run:^(SKAskSelfTest *t) { [t selectLeftPaneTab:SKSTTabPages]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the pinned row is there; select it" run:^(SKAskSelfTest *t) {
        [t check:[t pagesRowCount] == 1 && [t rowOfWorkPage:[t lastWorkPage]] == 0 name:@"pages-only-pinned-row-there-after-choosing-tab" detail:[NSString stringWithFormat:@"%ld row(s); %@", (long)[t pagesRowCount], [t leftPaneTabsDescription]]];
        [t clickPagesRow:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"the page opens" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t lastWorkPage] name:@"pages-only-selecting-pinned-row-opens-page" detail:[NSString stringWithFormat:@"overlay %d displaying %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
    }]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-pane-closed" timeout:60.0 steps:steps];

    // the same in Automatic mode: one row, nothing opens by itself, the panel as before
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"Automatic; watch for replacements" run:^(SKAskSelfTest *t) {
        [t setPagesOnly:NO];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t setReplacementCount:0];
        [t observeReplacements:YES];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEV1 Make study notes on the pendulum." label:@"first version (Automatic)" timeout:20.0]];
    [steps addObject:[SKAskSelfTest wait:@"page settled" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"first version" run:^(SKAskSelfTest *t) {
        [t setHeldPage:[t lastWorkPage]];
        [t setRowsAfterFirst:[t pagesRowCount]];
        // round 11: outside Pages Only a new page at the Top still brings the pages tab forward, its row selected
        [t check:[t leftPaneOpen] && [[t leftPaneTabs] selectedSegment] == SKSTTabPages && [[t pagesTableView] selectedRow] == [t rowOfWorkPage:[t lastWorkPage]] name:@"automatic-new-page-brings-pages-tab-forward" detail:[NSString stringWithFormat:@"%@; pinned selected %ld, the page's row %ld", [t leftPaneStateDescription], (long)[[t pagesTableView] selectedRow], (long)[t rowOfWorkPage:[t lastWorkPage]]]];
        [t check:[t overlayIsShown] == NO && [t displayedWorkPage] == nil name:@"automatic-nothing-opens-by-itself" detail:[NSString stringWithFormat:@"overlay shown=%d", [t overlayIsShown]]];
        [t check:[t panelSuppressed] == NO && SKSTContains([[t answerTextView] string], SKSTWorkFooterText) name:@"automatic-panel-as-before" detail:[NSString stringWithFormat:@"panel %.1f pt, %lu characters", [t answerAreaHeight], (unsigned long)[t shownTextLength]]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEV2 Add the escapement to that page." label:@"second version (Automatic)" timeout:20.0]];
    [steps addObject:[SKAskSelfTest wait:@"page settled" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"replaced in place, panel as before" run:^(SKAskSelfTest *t) {
        SKAskWorkPage *newest = [t lastWorkPage];
        NSString *text = [[t answerTextView] string] ?: @"";
        NSString *title = [newest title] ?: @"Pendulum study notes";
        NSUInteger titleMentions = [[text componentsSeparatedByString:title] count] - 1;
        SKSTLog(@"PAGESONLY %@ Automatic: rows %ld -> %ld; pages %lu; newest %@; %lu replacement(s); overlay shown=%d; \"%@\" appears %lu time(s) in the transcript", [t scn], (long)[t rowsAfterFirst], (long)[t pagesRowCount], (unsigned long)[[t sessionWorkPages] count], [t describePage:newest], (unsigned long)[t replacementCount], [t overlayIsShown], title, (unsigned long)titleMentions);
        [t check:[t pagesRowCount] == [t rowsAfterFirst] && SKSTContains([newest content], SKSTVersionTwoMarker) && [t replacementCount] == 1 && [t currentVersionOf:[t heldPage]] == newest name:@"automatic-replacement-keeps-one-row" detail:[NSString stringWithFormat:@"rows %ld -> %ld, newest %@, %lu replacement(s)", (long)[t rowsAfterFirst], (long)[t pagesRowCount], [t describePage:newest], (unsigned long)[t replacementCount]]];
        [t check:[t overlayIsShown] == NO && [t sessionPagesOnly] == NO name:@"automatic-replacement-opens-nothing" detail:[NSString stringWithFormat:@"overlay shown=%d", [t overlayIsShown]]];
        [t observeReplacements:NO];
        [t newConversationSkippingIfMissing:NO];
    }]];
    [self addScenario:@"pages-replace-automatic" timeout:110.0 steps:steps];

    // references: rectangles over their text; a real click shows the document page; a drag does not
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGEREFS SKEXPECT-PAGESONLY Where in the document are the topics described?" label:@"references"]];
    [steps addObject:[SKAskSelfTest action:@"the references; the document at page 6" run:^(SKAskSelfTest *t) {
        [t checkPagesOnlyAnswer:@"references"];
        [t checkReferencesOfPage:[t lastWorkPage]];
        [t goToPageIndex:5];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    // round 11: nothing opens by itself; the reader opens the page from its row
    [steps addObjectsFromArray:[SKAskSelfTest openNewestPageByRow]];
    [steps addObject:[SKAskSelfTest action:@"drag from the reference to pp. 4-5" run:^(SKAskSelfTest *t) {
        NSPoint p = NSZeroPoint;
        if ([t windowPointOfLink:[t linkToPage:3 of:[t lastWorkPage]] point:&p])
            [t pressAt:p releaseAt:NSMakePoint(p.x + 12.0, p.y - 6.0) what:@"drag of 13 pt starting on a reference"];
        else
            SKSTLog(@"INFO %@ no link to page index 3: drag not tried", [t scn]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the drag left the overlay; click the reference to p. 3" run:^(SKAskSelfTest *t) {
        [t logDocumentState:@"after the drag"];
        [t check:[t overlayIsShown] && [t currentPageIndex] == 5 name:@"reference-drag-keeps-overlay" detail:[NSString stringWithFormat:@"overlay shown=%d, document page index %ld", [t overlayIsShown], (long)[t currentPageIndex]]];
        if ([t overlayIsShown] == NO)
            SKSTCallVoid([t windowController], @"showAskWorkPage:", [t lastWorkPage]);
        NSDictionary *link = [t linkToPage:2 of:[t lastWorkPage]];
        NSPoint p = NSZeroPoint;
        [t setReferenceTarget:2];
        if ([t windowPointOfLink:link point:&p])
            [t pressAt:p releaseAt:p what:@"click on the reference to p. 3"];
        else
            [t fail:@"reference-click" detail:@"no link to page index 2 or no overlay PDF view to click in"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"the document at that page" run:^(SKAskSelfTest *t) {
        [t logDocumentState:@"after the click"];
        NSInteger target = [t referenceTarget];
        [t check:[t overlayIsShown] == NO && [t displayedWorkPage] == nil name:@"reference-click-puts-overlay-away" detail:[NSString stringWithFormat:@"overlay shown=%d displaying %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        [t check:[t currentPageIndex] == target && [[t window] firstResponder] == [t pdfView] name:@"reference-click-shows-document-page" detail:[NSString stringWithFormat:@"document page index %ld (expected %ld); PDF view first responder %d", (long)[t currentPageIndex], (long)target, [[t window] firstResponder] == [t pdfView]]];
        [t check:[[t thumbnailTable] selectedRow] == target name:@"reference-click-selects-thumbnail" detail:[NSString stringWithFormat:@"thumbnail selected row %ld (expected %ld)", (long)[[t thumbnailTable] selectedRow], (long)target]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-only-reference-clicked"]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-references" timeout:75.0 steps:steps];

    // an error in Pages Only shows nothing at all (the user's rule, round 10):
    // no panel, no label text, no tool tip, no row, nothing over the document;
    // switching back to Automatic through the menu shows it in the transcript
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObject:[SKAskSelfTest action:@"ask; the API refuses" run:^(SKAskSelfTest *t) {
        [t setRowsBeforeAsk:MAX([t pagesRowCount], (NSInteger)0)];
        [t setWatchPanel:YES];
        [t setVisibleLabels:[NSMutableArray array]];
        [t setErrorWords:@"refused this request on purpose"];
        [t startPanelWatch];
        [t askWithButton:@"SKTEST-PAGESERROR SKEXPECT-PAGESONLY When was the lighthouse built?"];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest wait:@"finished" timeout:15.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest sleep:3.0]];   // well after the failure
    [steps addObject:[SKAskSelfTest action:@"nothing shown" run:^(SKAskSelfTest *t) {
        [t endStreamPhase];
        [t stopPanelWatch];
        NSView *label = [t barSubview:SKSTStatusLabelID];
        NSString *toolTip = [label toolTip];
        SKSTLog(@"PAGESONLY %@ after the error: panel not suppressed on %lu of %lu samples (first: %@); label with error text on %lu, tool tip on %lu, something displayed over the document on %lu; label now %@, tool tip \"%@\"; control tag %ld; rows %ld -> %ld",
                [t scn], (unsigned long)[t panelShownSamples], (unsigned long)[t panelSamples], [t panelFirstShown] ?: @"never", (unsigned long)[t labelErrorSamples], (unsigned long)[t toolTipSamples], (unsigned long)[t overlaySamples],
                [t statusLabelText] ?: @"hidden", toolTip ?: @"", (long)[t askButtonSegmentTag], (long)[t rowsBeforeAsk], (long)[t pagesRowCount]);
        [t check:[t panelShownSamples] == 0 && [t panelSuppressed] name:@"pages-only-error-panel-stays-closed" detail:[NSString stringWithFormat:@"not suppressed on %lu of %lu samples; first: %@", (unsigned long)[t panelShownSamples], (unsigned long)[t panelSamples], [t panelFirstShown] ?: @"never"]];
        SKSTLog(@"PAGESONLY %@ label while the request failed: visible with error text on %lu sample(s), hidden but holding error text on %lu; text \"%@\"; tool tip on %lu visible / %lu hidden sample(s): \"%@\"; visible strings [%@]", [t scn], (unsigned long)[t labelErrorSamples], (unsigned long)[t hiddenErrorSamples], [t labelErrorText] ?: @"", (unsigned long)[t toolTipSamples], (unsigned long)[t hiddenToolTipSamples], [t labelToolTipText] ?: @"", [[t visibleLabels] componentsJoinedByString:@" | "]);
        if ([t hiddenErrorSamples] > 0)
            SKSTLog(@"INFO %@ the hidden label's string kept error text (not shown, so not a failure): \"%@\"", [t scn], [t labelErrorText] ?: @"");
        [t check:[t labelErrorSamples] == 0 && [t statusLabelText] == nil name:@"pages-only-error-label-silent" detail:[NSString stringWithFormat:@"visible with error text on %lu sample(s) (\"%@\"); label now %@", (unsigned long)[t labelErrorSamples], [t labelErrorText] ?: @"", [t statusLabelText] ?: @"hidden"]];
        [t check:[t toolTipSamples] == 0 && [t hiddenToolTipSamples] == 0 && ([t statusLabelText] != nil || [toolTip length] == 0) name:@"pages-only-error-no-tooltip" detail:[NSString stringWithFormat:@"tool tip with error wording on a visible label on %lu sample(s), any tool tip on the hidden label on %lu (\"%@\"); now \"%@\"", (unsigned long)[t toolTipSamples], (unsigned long)[t hiddenToolTipSamples], [t labelToolTipText] ?: @"", toolTip ?: @""]];
        [t check:[t askButtonSegmentTag] == 0 && [t isBusy] == NO name:@"pages-only-error-control-back-to-ask" detail:[t askControlDescription]];
        NSView *spinner = [t barSubview:SKSTSpinnerID];
        [t check:spinner == nil || [spinner isHiddenOrHasHiddenAncestor] name:@"pages-only-error-spinner-hidden" detail:spinner ? @"shown" : @"no SKAskSpinner"];
        [t check:MAX([t pagesRowCount], (NSInteger)0) == [t rowsBeforeAsk] && [t overlaySamples] == 0 && [t overlayIsShown] == NO name:@"pages-only-error-no-page" detail:[NSString stringWithFormat:@"rows %ld -> %ld; displayed over the document on %lu sample(s)", (long)[t rowsBeforeAsk], (long)[t pagesRowCount], (unsigned long)[t overlaySamples]]];
        [t setErrorWords:nil];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-only-error-nothing-shown"]];
    [steps addObject:[SKAskSelfTest action:@"Automatic through the menu" run:^(SKAskSelfTest *t) { [t chooseWorkPagesModeFromMenu:0]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"the error in the transcript" run:^(SKAskSelfTest *t) {
        NSTextView *view = [t answerTextView];
        NSString *text = [view string] ?: @"";
        BOOL shown = [t viewIsShown:[t barSubview:SKSTAreaID]] && [t answerAreaHeight] > 10.0;
        BOOL atEnd = NSMaxY([view visibleRect]) >= NSHeight([view bounds]) - 2.0;
        SKSTLog(@"PAGESONLY %@ Automatic again: panel shown=%d %.1f pt; scrolled to the end %d; Ask Again %@ (a 400 is not retryable); tail \"%@\"", [t scn], shown, [t answerAreaHeight], atEnd, SKSTContains(text, @"Ask Again") ? @"shown" : @"absent", SKSTTail(text, 200));
        [t check:shown && SKSTContains(text, [t lastAskTag]) && SKSTContains(text, @"refused this request on purpose") name:@"pages-only-error-in-transcript-after-switch" detail:[NSString stringWithFormat:@"panel shown=%d; question %@; error text %@", shown, SKSTContains(text, [t lastAskTag]) ? @"there" : @"MISSING", SKSTContains(text, @"refused this request on purpose") ? @"there" : @"MISSING"]];
        [t check:atEnd name:@"pages-only-error-transcript-scrolled-to-end" detail:NSStringFromRect([view visibleRect])];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-only-error-after-switch"]];
    [steps addObject:[SKAskSelfTest action:@"Pages Only again" run:^(SKAskSelfTest *t) { [t setPagesOnly:YES]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGESONLY SKEXPECT-PAGESONLY When was the lighthouse at Corran Point built?" label:@"after the error"]];
    [steps addObject:[SKAskSelfTest action:@"the next question works, no panel" run:^(SKAskSelfTest *t) { [t checkPagesOnlyAnswer:@"after-error"]; }]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-error" timeout:90.0 steps:steps];

    // switching the mode back shows the transcript, laid out as before the swap
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"Automatic" run:^(SKAskSelfTest *t) { [t setPagesOnly:NO]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-SHORT What is this document about?" label:@"a chat answer to lay out" timeout:20.0]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"layout; Pages Only" run:^(SKAskSelfTest *t) {
        [t setLayoutBeforeSwap:[t transcriptLayout]];
        SKSTLog(@"PAGESONLY %@ transcript layout before Pages Only: %@", [t scn], [t layoutBeforeSwap]);
        [t setPagesOnly:YES];
        [t observeReplacements:YES];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"panel suppressed; Automatic again" run:^(SKAskSelfTest *t) {
        [t check:[t panelSuppressed] name:@"pages-only-switch-hides-transcript" detail:[NSString stringWithFormat:@"panel hidden=%d height %.1f, %lu characters shown", [[t barSubview:SKSTAreaID] isHidden], [t answerAreaHeight], (unsigned long)[t shownTextLength]]];
        [t setPagesOnly:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"same layout after the storage swap" run:^(SKAskSelfTest *t) {
        NSString *after = [t transcriptLayout];
        SKSTLog(@"PAGESONLY %@ transcript layout after switching back: %@", [t scn], after);
        [t check:[after isEqualToString:[t layoutBeforeSwap]] name:@"storage-swap-keeps-layout" detail:[NSString stringWithFormat:@"before %@; after %@", [t layoutBeforeSwap], after]];
        [t setPagesOnly:YES];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGESCHAT SKEXPECT-PAGESONLY When was the lighthouse at Corran Point built?" label:@"before switching back"]];
    [steps addObject:[SKAskSelfTest action:@"Automatic again" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t setPagesOnly:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"the transcript is back" run:^(SKAskSelfTest *t) {
        NSTextView *view = [t answerTextView];
        NSString *text = [view string] ?: @"";
        BOOL shown = [t viewIsShown:[t barSubview:SKSTAreaID]] && [t answerAreaHeight] > 10.0;
        NSRect visible = [view visibleRect];
        BOOL atEnd = NSMaxY(visible) >= NSHeight([view bounds]) - 2.0;
        SKSTLog(@"PAGESONLY %@ after switching back: panel shown=%d %.1f pt; transcript %lu characters, scrolled to the end %d, tail \"%@\"", [t scn], shown, [t answerAreaHeight], (unsigned long)[text length], atEnd, SKSTTail(text, 160));
        [t check:shown && SKSTContains(text, [t lastAskTag]) && SKSTContains(text, SKSTWorkFooterText) && SKSTContains(text, SKSTChatMarker) == NO name:@"switching-back-shows-transcript" detail:[NSString stringWithFormat:@"panel shown=%d, the question %@, \"Claude made:\" %@, chat text %@", shown, SKSTContains(text, [t lastAskTag]) ? @"there" : @"MISSING", SKSTContains(text, SKSTWorkFooterText) ? @"there" : @"MISSING", SKSTContains(text, SKSTChatMarker) ? @"SHOWN" : @"absent"]];
        [t check:atEnd name:@"switching-back-scrolled-to-end" detail:[NSString stringWithFormat:@"visible %@ of %@", NSStringFromRect(visible), NSStringFromRect([view bounds])]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-only-switched-back"]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-switch-back" timeout:100.0 steps:steps];
}

// Width, container and laid-out size of the shown transcript.
- (NSString *)transcriptLayout {
    NSTextView *view = [self answerTextView];
    NSLayoutManager *layout = [view layoutManager];
    NSTextContainer *container = [view textContainer];
    if (layout == nil || container == nil)
        return @"no layout";
    [layout ensureLayoutForTextContainer:container];
    NSUInteger lines = 0, glyphs = [layout numberOfGlyphs];
    for (NSUInteger index = 0; index < glyphs; lines++) {
        NSRange range;
        [layout lineFragmentRectForGlyphAtIndex:index effectiveRange:&range];
        index = NSMaxRange(range);
    }
    return [NSString stringWithFormat:@"view width %.1f, container %.1f wide, %lu characters, %lu lines, %.1f pt tall", NSWidth([view frame]), [container size].width, (unsigned long)[[view textStorage] length], (unsigned long)lines, NSHeight([layout usedRectForTextContainer:container])];
}

#pragma mark Round 10: the cap by count (a one-page document)

- (SKMainWindowController *)secondController {
    id controller = [[self secondWindow] windowController];
    return [controller isKindOfClass:[SKMainWindowController class]] ? controller : nil;
}

- (id)secondSession {
    @try {
        return [[[self secondController] valueForKey:@"findAskController"] valueForKey:@"session"];
    }
    @catch (id exception) {
        return nil;
    }
}

- (NSArray *)secondWorkPages {
    id pages = nil;
    @try {
        pages = [[self secondSession] valueForKey:@"workPages"];
    }
    @catch (id exception) {
    }
    return [pages isKindOfClass:[NSArray class]] ? pages : @[];
}

- (BOOL)secondPagesSettled:(NSUInteger)count {
    NSArray *pages = [self secondWorkPages];
    if ([pages count] < count)
        return NO;
    for (SKAskWorkPage *page in pages) {
        if ([page state] == SKAskWorkPageStatePending)
            return NO;
    }
    return YES;
}

- (NSTableView *)secondPagesTable {
    NSView *view = SKSTFindView([[[self secondWindow] contentView] superview], SKSTPagesTableID);
    if ([view isKindOfClass:[NSTableView class]])
        return (NSTableView *)view;
    return view ? (NSTableView *)SKSTFindViewOfClass(view, [NSTableView class]) : nil;
}

// Page 1 of the self-test document on its own, written next to the snapshots.
- (NSURL *)writeOnePageDocument {
    PDFDocument *source = [[self pdfView] document];
    PDFPage *first = [source pageCount] > 0 ? [[source pageAtIndex:0] copy] : nil;
    if (first == nil)
        return nil;
    PDFDocument *one = [[PDFDocument alloc] init];
    [one insertPage:first atIndex:0];
    NSURL *url = [NSURL fileURLWithPath:[[self outputDirectory] stringByAppendingPathComponent:@"selftest-one-page.pdf"]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:NULL];
    BOOL written = [one writeToURL:url];
    SKSTLog(@"STEP %@ one-page document written=%d (%lu page)", [self scn], written, (unsigned long)[one pageCount]);
    return written ? url : nil;
}

- (void)askInSecondWindow:(NSString *)question {
    NSWindow *w = [self secondWindow];
    NSView *fieldView = SKSTFindView([[w contentView] superview], SKSTFieldID);
    if ([fieldView isKindOfClass:[NSTextField class]] == NO) {
        [self fail:@"one-page-question-field" detail:@"no question field in the one-page window"];
        return;
    }
    NSTextField *field = (NSTextField *)fieldView;
    [w makeFirstResponder:field];
    NSText *editor = [field currentEditor];
    if ([editor isKindOfClass:[NSTextView class]]) {
        NSTextView *textView = (NSTextView *)editor;
        [textView setSelectedRange:NSMakeRange(0, [[textView string] length])];
        [textView insertText:question replacementRange:NSMakeRange(0, [[textView string] length])];
        [textView doCommandBySelector:@selector(insertNewline:)];
        SKSTLog(@"STEP %@ asked in the one-page window: %@", [self scn], SKSTOneLine(question, 80));
    }
    else {
        [self fail:@"one-page-question-field" detail:@"no field editor in the one-page window"];
    }
}

// Rows of the list wholly inside its visible part.
- (NSIndexSet *)wholeRowsShownIn:(NSTableView *)table {
    // judged vertically (round 11): the row's top and bottom inside the clip's bounds
    NSMutableIndexSet *rows = [NSMutableIndexSet indexSet];
    NSRect visible = [[[table enclosingScrollView] contentView] bounds];
    if (NSIsEmptyRect(visible))
        visible = [table visibleRect];
    for (NSInteger row = 0; row < [table numberOfRows]; row++) {
        NSRect r = [table rectOfRow:row];
        if (NSMinY(r) >= NSMinY(visible) - 0.5 && NSMaxY(r) <= NSMaxY(visible) + 0.5)
            [rows addIndex:(NSUInteger)row];
    }
    return rows;
}

- (NSString *)describeListIn:(NSTableView *)table {
    NSScrollView *scroll = [table enclosingScrollView];
    NSView *pinned = SKSTFindView([[[table window] contentView] superview], SKSTPinnedSectionID);
    NSView *pane = [pinned superview];
    return [NSString stringWithFormat:@"%ld rows (%@ wholly shown); row height %.1f; visible %@ of %@; scroll view %@ (scroller shown %d); pinned section %@ in %@",
            (long)[table numberOfRows], [self wholeRowsShownIn:table], [table numberOfRows] > 0 ? NSHeight([table rectOfRow:0]) : 0.0, NSStringFromRect([table visibleRect]), NSStringFromRect([table bounds]),
            scroll ? NSStringFromRect([scroll frame]) : @"none", [[scroll verticalScroller] isHidden] == NO && [scroll hasVerticalScroller], pinned ? NSStringFromRect([pinned frame]) : @"none", pane ? NSStringFromRect([pane bounds]) : @"-"];
}

- (void)buildOnePageDocumentScenario {
    NSMutableArray *steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"open a one-page document; Pages Only" run:^(SKAskSelfTest *t) {
        [t setSecondWindow:nil];
        [t setPagesOnly:YES];
        NSURL *url = [t writeOnePageDocument];
        if (url == nil) {
            [t skipScenario:@"could not write the one-page document"];
            return;
        }
        __weak SKAskSelfTest *weakT = t;
        [[NSDocumentController sharedDocumentController] openDocumentWithContentsOfURL:url display:YES completionHandler:^(NSDocument *document, BOOL alreadyOpen, NSError *openError) {
            SKAskSelfTest *strongT = weakT;
            NSWindowController *controller = [[document windowControllers] firstObject];
            SKSTLog(@"INFO one-page document opened=%d controller=%@ error=%@", document != nil, [controller className], [openError localizedDescription] ?: @"-");
            if ([controller isKindOfClass:[SKMainWindowController class]] && [controller window] != [strongT window])
                [strongT setSecondWindow:[controller window]];
        }];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"one-page window" timeout:15.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [[t secondWindow] isVisible]; }]];
    [steps addObject:[SKAskSelfTest action:@"the bar and the pane in the one-page window" run:^(SKAskSelfTest *t) {
        SKMainWindowController *second = [t secondController];
        if ([second leftSidePaneIsOpen] == NO)
            [second toggleLeftSidePane:nil];
        [second showFindAskBar];
        SKSTLog(@"STEP %@ one-page window: %lu page(s); session pagesOnly %@", [t scn], (unsigned long)[[[second pdfView] document] pageCount], [[t secondSession] valueForKey:@"pagesOnly"] ?: @"?");
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"first page of Claude's" run:^(SKAskSelfTest *t) { [t askInSecondWindow:@"SKTEST-PAGESONLY SKEXPECT-PAGESONLY onepage-1 When was the lighthouse at Corran Point built?"]; }]];
    [steps addObject:[SKAskSelfTest wait:@"first page ready" timeout:60.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t secondPagesSettled:1]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.5]];
    [steps addObject:[SKAskSelfTest action:@"second page of Claude's" run:^(SKAskSelfTest *t) { [t askInSecondWindow:@"SKTEST-PAGEV1 SKEXPECT-PAGESONLY onepage-2 Make study notes on the pendulum."]; }]];
    [steps addObject:[SKAskSelfTest wait:@"second page ready" timeout:60.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t secondPagesSettled:2]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.5]];
    // round 11: in Pages Only the pane stays on its tab: the reader chooses the pages tab
    [steps addObject:[SKAskSelfTest action:@"the pages tab in the one-page window" run:^(SKAskSelfTest *t) {
        @try {
            [[t secondController] setValue:@(SKSTTabPages) forKey:@"leftSidePaneState"];
        }
        @catch (id exception) {
            SKSTLog(@"WARN %@ choosing the pages tab in the one-page window raised %@", [t scn], SKSTOneLine([exception description], 200));
        }
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"one row visible; it scrolls" run:^(SKAskSelfTest *t) {
        // the page opened by itself (Pages Only): put it away so the list is what is measured
        if (SKSTCall([t secondController], @"displayedAskWorkPage") != nil)
            SKSTCallVoid([t secondController], @"hideAskWorkPage", nil);
        NSTableView *table = [t secondPagesTable];
        [table scrollRowToVisible:0];
        [[table superview] layoutSubtreeIfNeeded];
        NSIndexSet *shown = [t wholeRowsShownIn:table];
        SKSTLog(@"CAP %@ one-page document, 2 pages of Claude's: %@", [t scn], [t describeListIn:table]);
        // round 11: widths apart from the vertical "wholly shown"
        NSScrollView *scroll = [table enclosingScrollView];
        CGFloat lastMaxX = [table numberOfColumns] > 0 ? NSMaxX([table rectOfColumn:[table numberOfColumns] - 1]) : 0.0;
        NSTableView *docThumbs = (NSTableView *)SKSTFindView([[[t secondWindow] contentView] superview], @"SKThumbnailTable");
        CGFloat trailing = 0.0;
        if ([docThumbs isKindOfClass:[NSTableView class]] && [docThumbs numberOfColumns] > 0)
            trailing = MAX(NSWidth([[[docThumbs enclosingScrollView] contentView] bounds]) - NSMaxX([docThumbs rectOfColumn:[docThumbs numberOfColumns] - 1]), 0.0);
        [t check:NSWidth([table frame]) <= NSWidth([[scroll contentView] frame]) + 0.5 && lastMaxX + trailing <= NSWidth([[scroll contentView] bounds]) + 0.5 name:@"one-page-table-fits-its-clip" detail:[NSString stringWithFormat:@"table %@, clip %@, last column ends %.1f + the thumbnails' trailing %.1f (scroller style %ld, logged only)", NSStringFromRect([table frame]), NSStringFromRect([[scroll contentView] frame]), lastMaxX, trailing, (long)[scroll scrollerStyle]]];
        [t check:[table numberOfRows] == 2 name:@"one-page-two-rows" detail:[NSString stringWithFormat:@"%ld rows", (long)[table numberOfRows]]];
        [t check:[shown count] == 1 && [shown containsIndex:0] name:@"one-page-cap-one-row-visible" detail:[NSString stringWithFormat:@"rows wholly shown %@", shown]];
        NSInteger imageColumn = [table columnWithIdentifier:@"image"];
        id firstCell = imageColumn >= 0 ? [table viewAtColumn:imageColumn row:0 makeIfNecessary:NO] : nil;
        [t checkThumbnailDrawnInCell:[firstCell isKindOfClass:[NSTableCellView class]] ? firstCell : nil name:@"pinned-thumbnail-drawn-one-page" what:@"pinned row 1 in the one-page window"];
        [t check:NSHeight([table bounds]) > NSHeight([table visibleRect]) + 1.0 name:@"one-page-list-scrolls" detail:[NSString stringWithFormat:@"list %.1f pt tall, %.1f pt shown", NSHeight([table bounds]), NSHeight([table visibleRect])]];
        // the app's own reveal (-[SKAskPagesListController revealRow:]): a row not
        // whole in view gets its top at the clip's top; AppKit's if it is missing
        id list = nil;
        @try {
            list = [[[t secondController] valueForKey:@"leftSideController"] valueForKey:@"askPagesListController"];
        }
        @catch (id exception) {
        }
        SEL reveal = NSSelectorFromString(@"revealRow:");
        if ([list respondsToSelector:reveal]) {
            void (*revealRow)(id, SEL, NSInteger) = (void (*)(id, SEL, NSInteger))[list methodForSelector:reveal];
            revealRow(list, reveal, 1);
            SKSTLog(@"CAP %@ row 1 revealed with -[%@ revealRow:]", [t scn], [list className]);
        }
        else {
            SKSTLog(@"INFO %@ no -revealRow: on %@: scrolling with AppKit's scrollRowToVisible:", [t scn], [list className] ?: @"nil");
            [table scrollRowToVisible:1];
        }
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"scrolled to the other row" run:^(SKAskSelfTest *t) {
        NSTableView *table = [t secondPagesTable];
        NSIndexSet *shown = [t wholeRowsShownIn:table];
        SKSTLog(@"CAP %@ after scrolling: %@", [t scn], [t describeListIn:table]);
        [t check:[shown count] == 1 && [shown containsIndex:1] name:@"one-page-scroll-shows-other-row" detail:[NSString stringWithFormat:@"rows wholly shown %@", shown]];
        // its top at the clip's top, or the end of the list: no sliver of row 0's title
        NSClipView *clip = [[table enclosingScrollView] contentView];
        CGFloat clipY = NSMinY([clip bounds]);
        CGFloat end = NSHeight([[clip documentView] frame]) - NSHeight([clip bounds]);
        CGFloat rowTop = [table numberOfRows] > 1 ? NSMinY([table rectOfRow:1]) : -1.0;
        [t check:fabs(clipY - rowTop) <= 0.5 || fabs(clipY - end) <= 0.5 name:@"one-page-revealed-row-at-clip-top" detail:[NSString stringWithFormat:@"clip y %.1f; row 1 top %.1f; end of the list %.1f", clipY, rowTop, end]];
        // the capture is of the one-page window
        [t requestScreenCaptureOfWindow:[t secondWindow] rect:NSZeroRect name:@"one-page-document-cap"];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"capture" timeout:8.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t pendingCapture] == nil || [[NSFileManager defaultManager] fileExistsAtPath:[t pendingCapture]]; }]];
    [steps addObject:[SKAskSelfTest action:@"capture result" run:^(SKAskSelfTest *t) { [t setPendingCapture:nil]; }]];
    [steps addObject:[SKAskSelfTest action:@"both lists the same width; thumbnails in line" run:^(SKAskSelfTest *t) {
        NSView *root = [[[t secondWindow] contentView] superview];
        NSTableView *pinned = [t secondPagesTable];
        NSTableView *docThumbs = (NSTableView *)SKSTFindView(root, @"SKThumbnailTable");
        if ([docThumbs isKindOfClass:[NSTableView class]] == NO)
            docThumbs = nil;
        NSScrollView *docScroll = [docThumbs enclosingScrollView];
        NSClipView *pinnedClip = [[pinned enclosingScrollView] contentView], *docClip = [docScroll contentView];
        SKSTLog(@"CAP %@ clips: pinned %.1f wide, thumbnails %.1f wide; scroller style %ld; thumbnails autohidesScrollers %d, vertical scroller hidden %d", [t scn], NSWidth([pinnedClip frame]), NSWidth([docClip frame]), (long)[docScroll scrollerStyle], [docScroll autohidesScrollers], [[docScroll verticalScroller] isHidden]);
        [t check:pinnedClip && docClip && fabs(NSWidth([pinnedClip frame]) - NSWidth([docClip frame])) <= 0.5 name:@"one-page-lists-same-width" detail:[NSString stringWithFormat:@"pinned clip %.1f, thumbnails' clip %.1f", NSWidth([pinnedClip frame]), NSWidth([docClip frame])]];
        // the pinned row now in view (row 2 after the reveal) against the document's row
        NSIndexSet *shown = [t wholeRowsShownIn:pinned];
        NSInteger row = [shown count] ? (NSInteger)[shown firstIndex] : 0;
        NSInteger image = [pinned columnWithIdentifier:@"image"], page = [pinned columnWithIdentifier:@"page"];
        NSInteger docImage = [docThumbs columnWithIdentifier:@"image"], docPage = [docThumbs columnWithIdentifier:@"page"];
        id a = image >= 0 ? [pinned viewAtColumn:image row:row makeIfNecessary:YES] : nil;
        id b = page >= 0 ? [pinned viewAtColumn:page row:row makeIfNecessary:YES] : nil;
        id c = docImage >= 0 ? [docThumbs viewAtColumn:docImage row:0 makeIfNecessary:YES] : nil;
        id d = docPage >= 0 ? [docThumbs viewAtColumn:docPage row:0 makeIfNecessary:YES] : nil;
        BOOL cells = [a isKindOfClass:[NSTableCellView class]] && [c isKindOfClass:[NSTableCellView class]];
        if (cells)
            [t checkPinnedRow:a number:[b isKindOfClass:[NSTableCellView class]] ? b : nil inLineWith:c number:[d isKindOfClass:[NSTableCellView class]] ? d : nil name:@"one-page-thumbnails-in-line"];
        else
            [t fail:@"one-page-thumbnails-in-line" detail:[NSString stringWithFormat:@"cells missing: pinned %@, document %@", [a className] ?: @"nil", [c className] ?: @"nil"]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [[t secondPagesTable] enclosingScrollView]; } name:@"one-page-list"]];
    [steps addObject:[SKAskSelfTest action:@"close the one-page window" run:^(SKAskSelfTest *t) {
        [t setPendingCapture:nil];
        [[t secondWindow] performClose:nil];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"one-page window closed" timeout:5.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [[t secondWindow] isVisible] == NO; }]];
    [steps addObject:[SKAskSelfTest action:@"refocus the first window; its thumbnail scroller as the nib made it" run:^(SKAskSelfTest *t) {
        [[t window] makeKeyAndOrderFront:nil];
        [t checkThumbnailScrollerAsNib:@"after-one-page"];
    }]];
    [self addScenario:@"one-page-document-cap" timeout:150.0 steps:steps];
}

// The list (Claude's rows above the document's) as one view: the pane's
// content under its top bar, found from the pages table upwards.
- (NSView *)leftPaneListArea {
    NSView *view = [[self pagesTableView] enclosingScrollView];
    NSView *thumbs = [[self thumbnailTable] enclosingScrollView];
    while (view && thumbs && [thumbs isDescendantOf:view] == NO)
        view = [view superview];
    return view ?: [[self pagesTableView] enclosingScrollView];
}

// Draws a view at 2x into a bitmap (whatever the screen's scale).
- (void)snapshotView:(NSView *)view at2xName:(NSString *)name {
    NSRect r = [view visibleRect];
    NSInteger w = (NSInteger)ceil(2.0 * NSWidth(r)), h = (NSInteger)ceil(2.0 * NSHeight(r));
    NSBitmapImageRep *rep = w > 1 && h > 1 ? [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0] : nil;
    if (rep == nil)
        return;
    [rep setSize:r.size];
    [view cacheDisplayInRect:r toBitmapImageRep:rep];
    [self writePNGSnapshotRep:rep name:name];
}

- (BOOL)setDarkAppearance:(BOOL)dark {
    if (@available(macOS 10.14, *)) {
        [NSApp setAppearance:dark ? [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua] : nil];
        [self setAppearanceChanged:dark];
        SKSTLog(@"STEP %@ app appearance %@", [self scn], dark ? @"dark (for the captures)" : @"back to the system's");
        return YES;
    }
    return NO;
}

- (void)buildLookScenario {
    NSMutableArray *steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest askOnPage:@"SKTEST-PAGEREFS SKEXPECT-PAGESONLY Where in the document are the topics described?" label:@"a page to look at"]];
    [steps addObjectsFromArray:[SKAskSelfTest openNewestPageByRow]];
    [steps addObject:[SKAskSelfTest action:@"the page open beside the list" run:^(SKAskSelfTest *t) {
        SKSTLog(@"LOOK %@ page open: %@; overlay shown=%d; list %@", [t scn], [t describePage:[t displayedWorkPage]], [t overlayIsShown], NSStringFromRect([[t leftPaneListArea] frame]));
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"look-page-open-light"]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"look-list-light"]];
    [steps addObject:[SKAskSelfTest action:@"the list at 2x; dark" run:^(SKAskSelfTest *t) {
        [t snapshotView:[t leftPaneListArea] at2xName:@"look-list-2x-light"];
        if ([t setDarkAppearance:YES] == NO)
            SKSTLog(@"INFO %@ no dark appearance before macOS 10.14", [t scn]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"look-page-open-dark"]];
    [steps addObject:[SKAskSelfTest action:@"icon in dark; light again" run:^(SKAskSelfTest *t) {
        [t snapshotView:[t leftPaneListArea] at2xName:@"look-list-2x-dark"];
        [t checkAskIcon:@"after-dark"];
        [t setDarkAppearance:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    // the icon after the bar was closed and opened again
    [steps addObjectsFromArray:[SKAskSelfTest closeWith:@"Done" action:^(SKAskSelfTest *t) { [(NSResponder *)[t askController] cancelOperation:nil]; } expectClosed:YES]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(icon check after reopening)"]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"the icon after reopening" run:^(SKAskSelfTest *t) {
        [t checkAskIcon:@"after-reopen"];
        [t snapshotIconSheet:@"icon-sheet-end-of-run"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t barSubview:SKSTFieldID]; } name:@"ask-bar-left-end-end-of-run"]];
    [self addScenario:@"look-captures" timeout:90.0 steps:steps];
}

#pragma mark Round 10: the list's rows, Save as PDF, one selection, independent scrolling

static const NSInteger SKSTTabThumbnails = 0, SKSTTabOutline = 1, SKSTTabPages = 2;

// One timer for this group: clip views whose bounds origin must not move,
// and the one-selection rule across Claude's rows and the thumbnails.
- (void)startPaneWatchWithClips:(NSDictionary<NSString *, NSClipView *> *)clips selection:(BOOL)selection {
    [[self r10WatchTimer] invalidate];
    NSMutableArray *watched = [NSMutableArray array];
    for (NSString *name in clips) {
        NSClipView *clip = [clips objectForKey:name];
        if ([clip isKindOfClass:[NSClipView class]])
            [watched addObject:@[name, clip, [NSValue valueWithPoint:[clip bounds].origin]]];
    }
    [self setWatchedClips:watched];
    [self setClipMoves:[NSMutableDictionary dictionary]];
    [self setWatchSelection:selection];
    [self setSelectionSamples:0];
    [self setSelectionViolations:0];
    [self setFirstSelectionViolation:nil];
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.05 target:self selector:@selector(r10WatchTick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [self setR10WatchTimer:timer];
}

- (void)r10WatchTick:(NSTimer *)timer {
    for (NSArray *entry in [self watchedClips]) {
        NSClipView *clip = [entry objectAtIndex:1];
        NSPoint origin = [[entry objectAtIndex:2] pointValue];
        NSPoint now = [clip bounds].origin;
        if (fabs(now.x - origin.x) > 0.5 || fabs(now.y - origin.y) > 0.5) {
            NSString *name = [entry objectAtIndex:0];
            NSArray *seen = [[self clipMoves] objectForKey:name];
            NSUInteger count = [[seen firstObject] unsignedIntegerValue] + 1;
            [[self clipMoves] setObject:@[@(count), [seen lastObject] ?: NSStringFromPoint(now)] forKey:name];
        }
    }
    if ([self watchListState] && ([self leftPaneOpen] != [self watchedPaneOpen] || [[self leftPaneTabs] selectedSegment] != [self watchedTab]))
        [self setPaneStateChanges:[self paneStateChanges] + 1];
    if ([self watchSelection] && [self viewIsShown:[self pagesTableView]]) {
        NSUInteger thumbs = [[[self thumbnailTable] selectedRowIndexes] count];
        NSUInteger pages = [[[self pagesTableView] selectedRowIndexes] count];
        [self setSelectionSamples:[self selectionSamples] + 1];
        if ((thumbs == 1) == (pages == 1) || thumbs > 1 || pages > 1) {
            [self setSelectionViolations:[self selectionViolations] + 1];
            if ([self firstSelectionViolation] == nil)
                [self setFirstSelectionViolation:[NSString stringWithFormat:@"sample %lu: %lu thumbnail row(s) and %lu of Claude's rows selected; page shown %@", (unsigned long)[self selectionSamples], (unsigned long)thumbs, (unsigned long)pages, [[self displayedWorkPage] title] ?: @"none"]];
        }
    }
}

- (NSString *)clipMovesSince:(NSString *)name {
    NSArray *seen = [[self clipMoves] objectForKey:name];
    return seen ? [NSString stringWithFormat:@"moved on %@ sample(s), first to %@", [seen firstObject], [seen lastObject]] : @"never moved";
}

- (void)rebaseClipWatch {
    NSMutableArray *watched = [NSMutableArray array];
    for (NSArray *entry in [self watchedClips])
        [watched addObject:@[[entry objectAtIndex:0], [entry objectAtIndex:1], [NSValue valueWithPoint:[(NSClipView *)[entry objectAtIndex:1] bounds].origin]]];
    [self setWatchedClips:watched];
    [self setClipMoves:[NSMutableDictionary dictionary]];
}

- (void)stopPaneWatch {
    [[self r10WatchTimer] invalidate];
    [self setR10WatchTimer:nil];
}

- (NSClipView *)thumbnailClip {
    return [[[self thumbnailTable] enclosingScrollView] contentView];
}

- (NSClipView *)pinnedClip {
    return [[[self pagesTableView] enclosingScrollView] contentView];
}

- (NSClipView *)documentClip {
    NSScrollView *scroll = SKSTFirstScrollView([self pdfView]);
    return [scroll contentView];
}

// Real scroll-wheel events handed to the view under the middle of `view`.
- (void)wheelOver:(NSView *)view lines:(int32_t)lines times:(NSUInteger)times what:(NSString *)what {
    if (view == nil || [view window] == nil) {
        SKSTLog(@"WARN %@ nothing to scroll for %@", [self scn], what);
        return;
    }
    NSRect visible = [view visibleRect];
    NSPoint inWindow = [view convertPoint:NSMakePoint(NSMidX(visible), NSMidY(visible)) toView:nil];
    NSView *hit = [[[[view window] contentView] superview] hitTest:inWindow];
    NSRect screenRect = [[view window] convertRectToScreen:NSMakeRect(inWindow.x, inWindow.y, 1.0, 1.0)];
    CGFloat mainHeight = NSHeight([[[NSScreen screens] firstObject] frame]);
    CGPoint global = CGPointMake(NSMinX(screenRect), mainHeight - NSMinY(screenRect));
    NSUInteger sent = 0;
    for (NSUInteger i = 0; i < times; i++) {
        CGEventRef cg = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, lines);
        if (cg == NULL)
            break;
        CGEventSetLocation(cg, global);
        NSEvent *event = [NSEvent eventWithCGEvent:cg];
        CFRelease(cg);
        if (event == nil)
            break;
        [hit scrollWheel:event];
        sent++;
    }
    SKSTLog(@"WHEEL %@ %@: %lu event(s) of %d line(s) to %@", [self scn], what, (unsigned long)sent, lines, [hit className] ?: @"nil");
}

- (NSTableCellView *)documentThumbnailCellAtRow:(NSInteger)row {
    NSTableView *thumbs = [self thumbnailTable];
    NSInteger column = [thumbs columnWithIdentifier:@"image"];
    if (row < 0 || row >= [thumbs numberOfRows])
        return nil;
    id cell = [thumbs viewAtColumn:column >= 0 ? column : 0 row:row makeIfNecessary:YES];
    return [cell isKindOfClass:[NSTableCellView class]] ? cell : nil;
}

// A pinned row of Claude's against a row of the document. Since round 11 a
// pinned row is the After the Last Page row: an image cell
// (SKAskPageThumbnailCell, no text field, the title as its tool tip) and a
// number cell (SKAskPageNumberCell, "1", "2", ..., the title as tool tip),
// the document row's height, no title text anywhere in the row.
- (void)checkRowLikeness:(NSString *)moment {
    NSTableView *pages = [self pagesTableView];
    NSTableView *thumbs = [self thumbnailTable];
    NSTableCellView *cell = [self pagesCellAtRow:0];
    NSTableCellView *docCell = [self documentThumbnailCellAtRow:0];
    id pageRowView = [pages rowViewAtRow:0 makeIfNecessary:NO];
    id docRowView = [thumbs rowViewAtRow:0 makeIfNecessary:NO];
    NSImageView *image = [cell imageView];
    NSImageView *docImage = [docCell imageView];
    CGFloat pageRow = [pages numberOfRows] > 0 ? NSHeight([pages rectOfRow:0]) : 0.0;
    CGFloat docRow = [thumbs numberOfRows] > 0 ? NSHeight([thumbs rectOfRow:0]) : 0.0;
    id size = [[NSUserDefaults standardUserDefaults] objectForKey:@"SKThumbnailSize"];
    SKSTLog(@"ROW %@ [%@] thumbnail size %@; Claude's row: image cell %@ (%@), row view %@, image view %@ (%@), row %.1f high; document row: cell %@, row view %@, image view %@ (%@), row %.1f high",
            [self scn], moment, size ?: @"(default)", [cell className] ?: @"nil", [cell identifier] ?: @"-", [pageRowView className] ?: @"nil", NSStringFromRect([image frame]), NSStringFromSize([[image image] size]), pageRow,
            [docCell className] ?: @"nil", [docRowView className] ?: @"nil", NSStringFromRect([docImage frame]), NSStringFromSize([[docImage image] size]), docRow);
    [self check:pageRowView && docRowView && [pageRowView class] == [docRowView class] name:[@"claude-row-view-like-document-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"%@ / %@", [pageRowView className] ?: @"nil", [docRowView className] ?: @"nil"]];
    [self check:image && docImage && fabs(NSWidth([image frame]) - NSWidth([docImage frame])) <= 0.5 name:[@"claude-thumbnail-width-like-document-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"%.1f / %.1f", NSWidth([image frame]), NSWidth([docImage frame])]];
    [self check:fabs(pageRow - docRow) <= 0.5 name:[@"claude-row-height-like-document-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"row %.1f, document row %.1f (no title line)", pageRow, docRow]];
    NSSize ownSize = [[image image] size], docSize = [[docImage image] size];
    [self check:[image image] && [docImage image] && fabs(ownSize.width - docSize.width) <= 1.0 && fabs(ownSize.height - docSize.height) <= 1.0 name:[@"claude-thumbnail-image-size-like-document-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"%@ / %@", NSStringFromSize(ownSize), NSStringFromSize(docSize)]];
    // page-shaped: the first document page's proportions (rotation swaps them)
    PDFPage *first = [[[self pdfView] document] pageCount] > 0 ? [[[self pdfView] document] pageAtIndex:0] : nil;
    NSRect box = [first boundsForBox:[[self pdfView] displayBox]];
    BOOL swapped = ([first rotation] % 180) != 0;
    CGFloat pageRatio = NSWidth(box) > 0.0 ? (swapped ? NSWidth(box) / NSHeight(box) : NSHeight(box) / NSWidth(box)) : 0.0;
    CGFloat thumbRatio = ownSize.width > 0.0 ? ownSize.height / ownSize.width : 0.0;
    [self check:pageRatio > 0.0 && fabs(thumbRatio - pageRatio) <= 0.04 * pageRatio name:[@"claude-thumbnail-page-shaped-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"thumbnail %.3f (h/w of %@), first page %.3f", thumbRatio, NSStringFromSize(ownSize), pageRatio]];
    // in line with the document's rows (both in view): same image view minX and width, numbers ending together
    NSInteger pageColumn = [pages columnWithIdentifier:@"page"], docPageColumn = [thumbs columnWithIdentifier:@"page"];
    id pinnedNumber = pageColumn >= 0 && [pages numberOfRows] > 0 ? [pages viewAtColumn:pageColumn row:0 makeIfNecessary:NO] : nil;
    id docNumber = docPageColumn >= 0 && [thumbs numberOfRows] > 0 ? [thumbs viewAtColumn:docPageColumn row:0 makeIfNecessary:NO] : nil;
    if (cell && docCell && [cell window] && [docCell window])
        [self checkPinnedRow:cell number:[pinnedNumber isKindOfClass:[NSTableCellView class]] ? pinnedNumber : nil inLineWith:docCell number:[docNumber isKindOfClass:[NSTableCellView class]] ? docNumber : nil name:[@"claude-row-in-line-with-document-" stringByAppendingString:moment]];
    for (NSInteger row = 0; row < [pages numberOfRows] && row < 3; row++)
        [self checkPinnedRowCells:row moment:moment];
    [self checkPinnedListWidths:moment];
}

// One pinned row's cells: identifiers, the number, the tool tips, no title text.
- (void)checkPinnedRowCells:(NSInteger)row moment:(NSString *)moment {
    NSTableView *pages = [self pagesTableView];
    NSInteger imageColumn = [pages columnWithIdentifier:@"image"], pageColumn = [pages columnWithIdentifier:@"page"];
    NSTableCellView *image = imageColumn >= 0 ? [pages viewAtColumn:imageColumn row:row makeIfNecessary:YES] : nil;
    NSTableCellView *number = pageColumn >= 0 ? [pages viewAtColumn:pageColumn row:row makeIfNecessary:YES] : nil;
    SKAskWorkPage *page = row < (NSInteger)[[self sessionWorkPages] count] ? [[self sessionWorkPages] objectAtIndex:(NSUInteger)row] : nil;
    NSString *title = [page title] ?: @"";
    NSString *expected = [NSString stringWithFormat:@"%ld", (long)row + 1];
    NSMutableArray *fields = [NSMutableArray array];
    if ([image isKindOfClass:[NSView class]])
        SKSTCollectTextFields(image, fields);
    if ([number isKindOfClass:[NSView class]])
        SKSTCollectTextFields(number, fields);
    BOOL titleShown = NO;
    for (NSTextField *field in fields) {
        if (SKSTContains([field stringValue], title))
            titleShown = YES;
    }
    // the row's tool tip from the table's delegate, at a point in the row
    NSString *rowTip = nil;
    id delegate = [pages delegate];
    SEL tipSelector = NSSelectorFromString(@"view:stringForToolTip:point:userData:");
    if ([delegate respondsToSelector:tipSelector]) {
        NSRect rect = [pages rectOfRow:row];
        NSString *(*tip)(id, SEL, id, NSInteger, NSPoint, void *) = (NSString *(*)(id, SEL, id, NSInteger, NSPoint, void *))[delegate methodForSelector:tipSelector];
        rowTip = tip(delegate, tipSelector, pages, 0, NSMakePoint(NSMidX(rect), NSMidY(rect)), NULL);
    }
    NSString *n = [NSString stringWithFormat:@"%@-row%ld", moment, (long)row + 1];
    SKSTLog(@"ROW %@ pinned row %ld: image cell %@ (%@) text field %@, tool tip \"%@\"; number cell %@ (%@) \"%@\" tool tips \"%@\" / \"%@\", image %@; row tool tip \"%@\"; title \"%@\" shown %d", [self scn], (long)row, [image className] ?: @"nil", [image identifier] ?: @"-", [image textField] ? @"PRESENT" : @"none", [image toolTip] ?: @"", [number className] ?: @"nil", [number identifier] ?: @"-", [[number textField] stringValue] ?: @"", [number toolTip] ?: @"", [[number textField] toolTip] ?: @"", [[number imageView] image] ? @"SET" : @"empty", rowTip ?: @"(none)", title, titleShown);
    [self check:[[image identifier] isEqualToString:@"SKAskPageThumbnailCell"] && [image textField] == nil && [[image imageView] image] != nil && [[image toolTip] isEqualToString:title] name:[@"pinned-image-cell-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"%@, text field %@, image %@, tool tip \"%@\"", [image identifier] ?: @"-", [image textField] ? @"present" : @"none", [[image imageView] image] ? @"set" : @"MISSING", [image toolTip] ?: @""]];
    [self check:[[number identifier] isEqualToString:@"SKAskPageNumberCell"] && [[[number textField] stringValue] isEqualToString:expected] && [[number toolTip] isEqualToString:title] && [[[number textField] toolTip] isEqualToString:title] && [[number imageView] image] == nil name:[@"pinned-number-cell-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"%@ \"%@\" (expected %@), tool tips \"%@\" / \"%@\"", [number identifier] ?: @"-", [[number textField] stringValue] ?: @"", expected, [number toolTip] ?: @"", [[number textField] toolTip] ?: @""]];
    [self check:titleShown == NO name:[@"pinned-row-no-title-text-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"%lu text field(s) in the row; the title \"%@\" shown %d", (unsigned long)[fields count], title, titleShown]];
    [self check:[rowTip isEqualToString:title] name:[@"pinned-row-tooltip-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"\"%@\" from %@", rowTip ?: @"(none)", [delegate className] ?: @"no delegate"]];
    // round 11: drawn on screen, not only present
    [self checkThumbnailDrawnInCell:image name:[@"pinned-thumbnail-drawn-" stringByAppendingString:n] what:[NSString stringWithFormat:@"pinned row %ld [%@]", (long)row + 1, moment]];
    if (row == 0)
        [self logDocumentThumbnailForComparison];
}

// The pinned table fits its clip: overlay scrollers, columns like the thumbnail table's.
- (void)checkPinnedListWidths:(NSString *)moment {
    NSTableView *pages = [self pagesTableView];
    NSTableView *thumbs = [self thumbnailTable];
    NSScrollView *scroll = [pages enclosingScrollView];
    NSClipView *clip = [scroll contentView];
    NSTableColumn *pageColumn = [pages tableColumnWithIdentifier:@"page"], *docPageColumn = [thumbs tableColumnWithIdentifier:@"page"];
    CGFloat lastMaxX = [pages numberOfColumns] > 0 ? NSMaxX([pages rectOfColumn:[pages numberOfColumns] - 1]) : 0.0;
    // the trailing room the thumbnail table leaves after its last column
    NSClipView *thumbClip = [[thumbs enclosingScrollView] contentView];
    CGFloat thumbLastMaxX = [thumbs numberOfColumns] > 0 ? NSMaxX([thumbs rectOfColumn:[thumbs numberOfColumns] - 1]) : 0.0;
    CGFloat trailing = MAX(NSWidth([thumbClip bounds]) - thumbLastMaxX, 0.0);
    SKSTLog(@"ROW %@ [%@] pinned table %@ in clip %@; page column %.1f (thumbnails' %.1f); last column ends at %.1f, + the thumbnails' trailing %.1f = %.1f; scroller style %ld (logged only)", [self scn], moment, NSStringFromRect([pages frame]), NSStringFromRect([clip frame]), [pageColumn width], [docPageColumn width], lastMaxX, trailing, lastMaxX + trailing, (long)[scroll scrollerStyle]);
    [self check:pageColumn && docPageColumn && fabs([pageColumn width] - [docPageColumn width]) <= 0.5 name:[@"pinned-page-column-like-document-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"%.1f / %.1f", [pageColumn width], [docPageColumn width]]];
    [self check:lastMaxX + trailing <= NSWidth([clip bounds]) + 0.5 && NSWidth([pages frame]) <= NSWidth([clip frame]) + 0.5 name:[@"pinned-table-fits-its-clip-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"last column ends %.1f + trailing %.1f, table %.1f wide, clip %.1f", lastMaxX, trailing, NSWidth([pages frame]), NSWidth([clip frame])]];
}

// The number of a selected row as drawn: the row view's state, and from the
// window server's image the most bluish pixel in the number field (a
// selected number is drawn in the accent colour, an unselected one dark).
- (NSString *)numberLookOfTable:(NSTableView *)table row:(NSInteger)row {
    NSInteger column = [table columnWithIdentifier:@"page"];
    NSTableCellView *cell = column >= 0 && row >= 0 ? [table viewAtColumn:column row:row makeIfNecessary:NO] : nil;
    NSTextField *field = [cell textField];
    NSTableRowView *rowView = row >= 0 ? [table rowViewAtRow:row makeIfNecessary:NO] : nil;
    NSWindow *w = [field window];
    if (field == nil || w == nil || rowView == nil)
        return nil;
    NSRect r = [field convertRect:[field bounds] toView:nil];
    NSRect topLeft = NSMakeRect(NSMinX(r), NSHeight([w frame]) - NSMaxY(r), NSWidth(r), NSHeight(r));
    NSMutableArray *points = [NSMutableArray array];
    for (CGFloat x = NSMinX(topLeft) + 0.5; x < NSMaxX(topLeft); x += 1.0) {
        for (CGFloat y = NSMinY(topLeft) + 0.5; y < NSMaxY(topLeft); y += 1.0)
            [points addObject:[NSValue valueWithPoint:NSMakePoint(x, y)]];
    }
    NSString *source = nil;
    NSArray *samples = [self screenSamplesIn:w at:points source:&source];
    double rgb[3], best = -255.0, darkest = 255.0 * 3.0;
    NSString *bluest = @"-";
    for (NSString *sample in samples) {
        if (SKSTParseColour(sample, rgb) == NO)
            continue;
        if (rgb[2] - rgb[0] > best) {
            best = rgb[2] - rgb[0];
            bluest = sample;
        }
        darkest = MIN(darkest, rgb[0] + rgb[1] + rgb[2]);
    }
    NSString *ink = best >= 40.0 ? @"accent" : (darkest < 3.0 * 160.0 ? @"dark" : @"none seen");
    return [NSString stringWithFormat:@"row view selected %d emphasized %d interior style %ld; cell style %ld; number ink %@ (bluest %@, %@)", [rowView isSelected], [rowView isEmphasized], (long)[rowView interiorBackgroundStyle], (long)[cell backgroundStyle], ink, bluest, source];
}

// The row's context menu (a right-click on it), and the state of its Save as PDF item.
- (NSString *)saveItemStateForRow:(NSInteger)row enabled:(BOOL *)enabled {
    NSTableView *table = [self pagesTableView];
    if (row < 0 || row >= [table numberOfRows])
        return @"no such row";
    NSRect rect = [table rectOfRow:row];
    NSPoint p = [table convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil];
    NSEvent *right = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[[self window] windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
    NSMenu *menu = right ? [table menuForEvent:right] : [table menu];
    NSMenuItem *save = nil;
    for (NSMenuItem *item in [menu itemArray]) {
        if ([item action] == NSSelectorFromString(@"saveAsPDF:"))
            save = item;
    }
    if (save == nil)
        return [NSString stringWithFormat:@"no Save as PDF item (menu %@ with %ld items; clicked row %ld)", menu ? @"present" : @"MISSING", (long)[menu numberOfItems], (long)[table clickedRow]];
    id target = [save target];
    BOOL on = [target respondsToSelector:@selector(validateMenuItem:)] ? [(id<NSMenuItemValidation>)target validateMenuItem:save] : [save isEnabled];
    *enabled = on;
    return [NSString stringWithFormat:@"\"%@\" %@ for row %ld (clicked row %ld)", [save title], on ? @"enabled" : @"disabled", (long)row, (long)[table clickedRow]];
}

// Pending rows are short-lived: the menu is looked at on the first sample that sees one.
- (void)pendingMenuTick:(NSTimer *)timer {
    if ([self pendingMenuResult])
        return;
    NSArray *pages = [self sessionWorkPages];
    for (NSUInteger i = 0; i < [pages count]; i++) {
        if ([[pages objectAtIndex:i] state] == SKAskWorkPageStatePending && (NSInteger)i < [[self pagesTableView] numberOfRows]) {
            BOOL enabled = YES;
            NSString *state = [self saveItemStateForRow:(NSInteger)i enabled:&enabled];
            [self setPendingMenuResult:state];
            [self setPendingMenuEnabled:enabled];
            return;
        }
    }
}

// A thumbnail click that selected nothing. NSTableView does not track a
// press while its window is not key, and the app is never active on the
// runner: stock AppKit, not our code, so an INFO and the row is selected
// as the stand-in. With a key window it would be an app problem: a WARN.
- (void)noteUnselectingClickOn:(NSView *)hit row:(NSInteger)row {
    if ([[self window] isKeyWindow] && [NSApp isActive])
        SKSTLog(@"INFO %@ STAND-IN USED with a key window: the click on row %ld (hit %@, chain %@) selected nothing; selecting the row through the table (the check that follows tells whether the app is at fault)", [self scn], (long)row, [hit className] ?: @"nil", SKSTResponderChain(hit));
    else
        SKSTLog(@"INFO %@ the click on row %ld selected nothing: NSTableView does not track a press while its window is not key (app active=%d, window key=%d), stock AppKit on the runner; selecting the row through the table as the stand-in", [self scn], (long)row, [NSApp isActive], [[self window] isKeyWindow]);
}

// CI's window is never key, and the thumbnail's image view does not accept
// the first mouse, so AppKit spends the click on activating the window (as
// for any background window). Only a click that had no effect, in that
// situation, is replaced by selecting the row through the table; logged.
+ (SKSTStep)thumbnailClickFallback {
    return [self action:@"if the click could not reach the thumbnail, select it" run:^(SKAskSelfTest *t) {
        NSInteger row = [t referenceTarget];
        NSTableView *thumbs = [t thumbnailTable];
        if (row < 0 || row >= [thumbs numberOfRows] || [thumbs selectedRow] == row)
            return;
        NSRect rect = [thumbs rectOfRow:row];
        NSPoint p = [thumbs convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil];
        NSView *hit = [[[[t window] contentView] superview] hitTest:p];
        NSEvent *probe = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[[t window] windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
        BOOL firstMouse = probe && [hit acceptsFirstMouse:probe];
        SKSTLog(@"CLICK %@ thumbnail row %ld: selected row %ld after the click; window key=%d, app active=%d; %@ acceptsFirstMouse=%d", [t scn], (long)row, (long)[thumbs selectedRow], [[t window] isKeyWindow], [NSApp isActive], [hit className] ?: @"nil", firstMouse);
        [t noteUnselectingClickOn:hit row:row];
        [thumbs selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    }];
}

- (void)buildRound10PaneScenarios {
    NSMutableArray *steps;

    // the rows look like the document's, at two thumbnail sizes; Save as PDF;
    // one selection across both lists through every switch
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"Automatic; the pages tab" run:^(SKAskSelfTest *t) {
        [t setPagesOnly:NO];
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
        [t setThumbnailSizeArgument:-1.0];
        [t setPendingMenuResult:nil];
        NSTimer *timer = [NSTimer timerWithTimeInterval:0.05 target:t selector:@selector(pendingMenuTick:) userInfo:nil repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        [t setR10WatchTimer:timer];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEONE How does the period of a pendulum depend on its length?" label:@"a page for the rows" timeout:20.0]];
    [steps addObject:[SKAskSelfTest wait:@"page ready" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] > 0; }]];
    [steps addObject:[SKAskSelfTest action:@"pages tab" run:^(SKAskSelfTest *t) {
        [t stopPaneWatch];
        SKSTLog(@"MENU %@ Save as PDF while the page was Pending: %@", [t scn], [t pendingMenuResult] ?: @"no Pending row was seen on a sample");
        if ([t pendingMenuResult])
            [t check:[t pendingMenuEnabled] == NO name:@"save-as-pdf-disabled-while-pending" detail:[t pendingMenuResult]];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t selectLeftPaneTab:SKSTTabPages];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"rows at the reader's thumbnail size; Save as PDF when Ready" run:^(SKAskSelfTest *t) {
        [t checkRowLikeness:@"size-as-set"];
        [t checkThumbnailScrollerAsNib:@"pinned-not-scrolling"];
        BOOL enabled = NO;
        NSString *state = [t saveItemStateForRow:0 enabled:&enabled];
        SKSTLog(@"MENU %@ Save as PDF for a Ready page: %@", [t scn], state);
        [t check:enabled name:@"save-as-pdf-enabled-when-ready" detail:state];
        CGFloat now = [[NSUserDefaults standardUserDefaults] floatForKey:@"SKThumbnailSize"];
        [t setThumbnailSizeArgument:now > 100.0 ? now - 48.0 : now + 48.0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"rows at another thumbnail size" run:^(SKAskSelfTest *t) {
        [t checkRowLikeness:@"other-size"];
        [t setThumbnailSizeArgument:-1.0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    // a second page of Claude's (a title of its own), for the captures: two of
    // Claude's rows above the document's, unselected, then one selected
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEONE SKTITLE-second How does the period of a pendulum depend on its length?" label:@"a second page for the captures" timeout:20.0]];
    [steps addObject:[SKAskSelfTest wait:@"second page ready" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] >= 2; }]];
    [steps addObject:[SKAskSelfTest action:@"the document page shown, the pages tab, the thumbnails at the top" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t selectLeftPaneTab:SKSTTabPages];
        [t goToPageIndex:0];
        [t scrollThumbnailsToTop];
        SKSTLog(@"LOOK %@ list for the captures: %ld of Claude's rows (selected %@), %ld document rows (selected %@)", [t scn], (long)[[t pagesTableView] numberOfRows], [[t pagesTableView] selectedRowIndexes], (long)[[t thumbnailTable] numberOfRows], [[t thumbnailTable] selectedRowIndexes]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.4]];
    [steps addObject:[SKAskSelfTest action:@"a selected document row's number" run:^(SKAskSelfTest *t) {
        NSTableView *thumbs = [t thumbnailTable];
        [t setDocumentNumberLook:[t numberLookOfTable:thumbs row:[thumbs selectedRow]]];
        SKSTLog(@"ROW %@ selected document row %ld's number: %@", [t scn], (long)[thumbs selectedRow], [t documentNumberLook] ?: @"no cell");
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"rows-two-claude-unselected"]];
    [steps addObject:[SKAskSelfTest action:@"select Claude's first row" run:^(SKAskSelfTest *t) { [t clickPagesRow:0]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"rows-two-claude-selected"]];
    [steps addObject:[SKAskSelfTest action:@"a selected pinned row's number against a document row's" run:^(SKAskSelfTest *t) {
        NSTableView *pages = [t pagesTableView];
        NSString *pinned = [t numberLookOfTable:pages row:[pages selectedRow]];
        SKSTLog(@"ROW %@ selected pinned row %ld's number: %@; selected document row's: %@", [t scn], (long)[pages selectedRow], pinned ?: @"no cell", [t documentNumberLook] ?: @"no cell");
        // compared only on what was drawn: both row views selected, and the ink of the numbers
        NSString *document = [t documentNumberLook];
        BOOL bothSelected = SKSTContains(pinned, @"row view selected 1") && SKSTContains(document, @"row view selected 1");
        if (bothSelected == NO)
            SKSTLog(@"INFO %@ the selected numbers cannot be compared: a row view does not report itself selected (pinned: %@; document: %@)", [t scn], pinned ?: @"no cell", document ?: @"no cell");
        else {
            NSString *pinnedInk = [[pinned componentsSeparatedByString:@"number ink "] lastObject];
            NSString *documentInk = [[document componentsSeparatedByString:@"number ink "] lastObject];
            BOOL same = [[[pinnedInk componentsSeparatedByString:@" "] firstObject] isEqualToString:[[documentInk componentsSeparatedByString:@" "] firstObject]] && [pinnedInk hasPrefix:@"none"] == NO;
            [t check:same name:@"pinned-selected-number-like-document" detail:[NSString stringWithFormat:@"pinned: %@; document: %@", pinned, document]];
        }
    }]];
    [steps addObject:[SKAskSelfTest action:@"put the page away" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    // one selection through every switch
    [steps addObject:[SKAskSelfTest action:@"watch the selection; open Claude's row" run:^(SKAskSelfTest *t) {
        [t startPaneWatchWithClips:@{} selection:YES];
        [t clickPagesRow:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"page shown: only Claude's row selected; Esc in the page" run:^(SKAskSelfTest *t) {
        SKSTLog(@"SELECT %@ page shown=%d: thumbnails %lu selected, Claude's %lu", [t scn], [t overlayIsShown], (unsigned long)[[[t thumbnailTable] selectedRowIndexes] count], (unsigned long)[[[t pagesTableView] selectedRowIndexes] count]);
        [t check:[t overlayIsShown] && [[[t thumbnailTable] selectedRowIndexes] count] == 0 && [[[t pagesTableView] selectedRowIndexes] count] == 1 name:@"one-selection-claude-page-shown" detail:[NSString stringWithFormat:@"thumbnails %lu, Claude's %lu", (unsigned long)[[[t thumbnailTable] selectedRowIndexes] count], (unsigned long)[[[t pagesTableView] selectedRowIndexes] count]]];
        NSView *overlayPDF = [t windowViewWithIdentifier:SKSTOverlayPDFID];
        if (overlayPDF)
            [[t window] makeFirstResponder:overlayPDF];
        [t sendKey:@"\033" keyCode:53 modifiers:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"after Esc: the thumbnail selected; open again; a thumbnail click" run:^(SKAskSelfTest *t) {
        NSIndexSet *thumbs = [[t thumbnailTable] selectedRowIndexes];
        [t check:[t overlayIsShown] == NO && [[[t pagesTableView] selectedRowIndexes] count] == 0 && [thumbs count] == 1 && (NSInteger)[thumbs firstIndex] == [t currentPageIndex] name:@"one-selection-after-esc" detail:[NSString stringWithFormat:@"overlay %d; thumbnails %@, current page %ld; Claude's %lu", [t overlayIsShown], thumbs, (long)[t currentPageIndex], (unsigned long)[[[t pagesTableView] selectedRowIndexes] count]]];
        [t clickPagesRow:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"click a document thumbnail" run:^(SKAskSelfTest *t) {
        NSTableView *thumbs = [t thumbnailTable];
        NSRect visible = [thumbs visibleRect];
        NSInteger row = 0;
        for (NSInteger r = 0; r < [thumbs numberOfRows]; r++) {
            if (NSContainsRect(visible, [thumbs rectOfRow:r]))
                row = r;
        }
        [t setReferenceTarget:row];
        [t clickTable:thumbs row:row];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest thumbnailClickFallback]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"after the thumbnail: it alone selected; open again; leave the tab" run:^(SKAskSelfTest *t) {
        NSIndexSet *thumbs = [[t thumbnailTable] selectedRowIndexes];
        [t check:[t overlayIsShown] == NO && [[[t pagesTableView] selectedRowIndexes] count] == 0 && [thumbs count] == 1 && (NSInteger)[thumbs firstIndex] == [t referenceTarget] && [t currentPageIndex] == [t referenceTarget] name:@"one-selection-after-thumbnail-click" detail:[NSString stringWithFormat:@"overlay %d; thumbnails %@ (clicked %ld, document on %ld); Claude's %lu", [t overlayIsShown], thumbs, (long)[t referenceTarget], (long)[t currentPageIndex], (unsigned long)[[[t pagesTableView] selectedRowIndexes] count]]];
        [t clickPagesRow:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"leave the pages tab" run:^(SKAskSelfTest *t) { [t selectLeftPaneTab:SKSTTabThumbnails]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"back to the pages tab" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] == NO name:@"leaving-pages-tab-puts-page-away" detail:[NSString stringWithFormat:@"overlay %d", [t overlayIsShown]]];
        [t selectLeftPaneTab:SKSTTabPages];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObjectsFromArray:[SKAskSelfTest pinnedRowsDrawnSteps:@"rows-after-return" capture:YES]];
    [steps addObject:[SKAskSelfTest action:@"no sample with two or no selections" run:^(SKAskSelfTest *t) {
        [t stopPaneWatch];
        NSIndexSet *thumbs = [[t thumbnailTable] selectedRowIndexes];
        SKSTLog(@"SELECT %@ %lu samples with the pages tab showing; %lu broke the one-selection rule (first: %@)", [t scn], (unsigned long)[t selectionSamples], (unsigned long)[t selectionViolations], [t firstSelectionViolation] ?: @"none");
        [t check:[t selectionViolations] == 0 && [t selectionSamples] > 0 name:@"one-selection-on-every-sample" detail:[NSString stringWithFormat:@"%lu of %lu samples broke it; first: %@", (unsigned long)[t selectionViolations], (unsigned long)[t selectionSamples], [t firstSelectionViolation] ?: @"none"]];
        [t check:[thumbs count] == 1 && [[[t pagesTableView] selectedRowIndexes] count] == 0 name:@"one-selection-after-tab-switch" detail:[NSString stringWithFormat:@"thumbnails %@, Claude's %lu", thumbs, (unsigned long)[[[t pagesTableView] selectedRowIndexes] count]]];
    }]];
    [self addScenario:@"pages-rows-and-selection" timeout:150.0 steps:steps];

    // scrolling the document never moves the pane; scrolling the pane never moves the document
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"thumbnails tab, page 1, the list at the top" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
        [t selectLeftPaneTab:SKSTTabThumbnails];
        [t goToPageIndex:0];
        [t scrollThumbnailsToTop];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"watch the thumbnails' clip; wheel the document to the end" run:^(SKAskSelfTest *t) {
        NSClipView *clip = [t thumbnailClip];
        CGFloat need = NSHeight([[clip documentView] frame]), shown = NSHeight([clip bounds]);
        SKSTLog(@"SCROLL %@ thumbnails need %.1f, %.1f shown (all fit: %d); clip origin %@", [t scn], need, shown, need <= shown + 1.0, NSStringFromPoint([clip bounds].origin));
        if (need <= shown + 1.0)
            SKSTLog(@"INFO %@ all thumbnails fit: the list cannot scroll, so following would not show (the window is not resized by the test)", [t scn]);
        [t startPaneWatchWithClips:@{@"thumbnails": clip} selection:NO];
        for (NSUInteger round = 0; round < 6 && [t currentPageIndex] < (NSInteger)[[[t pdfView] document] pageCount] - 1; round++)
            [t wheelOver:[t pdfView] lines:-12 times:40 what:@"the document"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"thumbnails unmoved; the selection followed" run:^(SKAskSelfTest *t) {
        NSTableView *thumbs = [t thumbnailTable];
        NSInteger current = [t currentPageIndex];
        BOOL onScreen = current >= 0 && NSIntersectsRect([thumbs visibleRect], [thumbs rectOfRow:current]);
        SKSTLog(@"SCROLL %@ document now on page index %ld; thumbnails' clip %@; selected row %ld (on screen %d)", [t scn], (long)current, [t clipMovesSince:@"thumbnails"], (long)[thumbs selectedRow], onScreen);
        [t check:current >= 4 name:@"wheel-moved-the-document" detail:[NSString stringWithFormat:@"page index %ld", (long)current]];
        [t check:[[t clipMoves] objectForKey:@"thumbnails"] == nil name:@"document-scroll-leaves-thumbnails" detail:[t clipMovesSince:@"thumbnails"]];
        [t check:[thumbs selectedRow] == current name:@"thumbnail-selection-follows-page" detail:[NSString stringWithFormat:@"selected %ld, page %ld", (long)[thumbs selectedRow], (long)current]];
        [t goToPageIndex:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"after a jump to page 1; Page Down in the document" run:^(SKAskSelfTest *t) {
        [t check:[[t clipMoves] objectForKey:@"thumbnails"] == nil && [t currentPageIndex] == 0 name:@"page-jump-leaves-thumbnails" detail:[t clipMovesSince:@"thumbnails"]];
        [[t window] makeFirstResponder:[t pdfView]];
        for (NSUInteger i = 0; i < 6; i++)
            [t sendKey:[NSString stringWithFormat:@"%C", (unichar)NSPageDownFunctionKey] keyCode:121 modifiers:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"after Page Down; wheel the thumbnails" run:^(SKAskSelfTest *t) {
        SKSTLog(@"SCROLL %@ after Page Down: page index %ld; thumbnails' clip %@", [t scn], (long)[t currentPageIndex], [t clipMovesSince:@"thumbnails"]);
        [t check:[[t clipMoves] objectForKey:@"thumbnails"] == nil name:@"page-down-leaves-thumbnails" detail:[t clipMovesSince:@"thumbnails"]];
        [t stopPaneWatch];
        [t setReferenceTarget:[t currentPageIndex]];
        [t startPaneWatchWithClips:@{@"document": [t documentClip] ?: (id)[NSNull null]} selection:NO];
        [t wheelOver:[t thumbnailTable] lines:-6 times:10 what:@"the thumbnail list"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"document unmoved; click a thumbnail" run:^(SKAskSelfTest *t) {
        SKSTLog(@"SCROLL %@ after wheeling the thumbnails: their clip %@; document on %ld (was %ld), its clip %@", [t scn], NSStringFromPoint([[t thumbnailClip] bounds].origin), (long)[t currentPageIndex], (long)[t referenceTarget], [t clipMovesSince:@"document"]);
        [t check:[t currentPageIndex] == [t referenceTarget] && [[t clipMoves] objectForKey:@"document"] == nil name:@"thumbnail-scroll-leaves-document" detail:[NSString stringWithFormat:@"page %ld (was %ld); document clip %@", (long)[t currentPageIndex], (long)[t referenceTarget], [t clipMovesSince:@"document"]]];
        [t stopPaneWatch];
        NSTableView *thumbs = [t thumbnailTable];
        NSInteger row = -1;
        for (NSInteger r = 0; r < [thumbs numberOfRows]; r++) {
            if (NSContainsRect([thumbs visibleRect], [thumbs rectOfRow:r]) && r != [t currentPageIndex])
                row = r;
        }
        [t setReferenceTarget:row];
        if (row >= 0)
            [t clickTable:thumbs row:row];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest thumbnailClickFallback]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"the document went to the clicked page; scroll the list away; switch tabs" run:^(SKAskSelfTest *t) {
        [t check:[t referenceTarget] < 0 || [t currentPageIndex] == [t referenceTarget] name:@"thumbnail-click-goes-to-page" detail:[NSString stringWithFormat:@"clicked %ld, document on %ld", (long)[t referenceTarget], (long)[t currentPageIndex]]];
        [t goToPageIndex:6];
        [t scrollThumbnailsToTop];
        [t selectLeftPaneTab:SKSTTabOutline];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"outline; back to thumbnails" run:^(SKAskSelfTest *t) {
        NSOutlineView *outline = (NSOutlineView *)SKSTFindViewOfClass([[[t window] contentView] superview], [NSOutlineView class]);
        NSClipView *clip = [[outline enclosingScrollView] contentView];
        SKSTLog(@"SCROLL %@ outline: %ld rows, %.1f pt needed, %.1f shown: %@", [t scn], (long)[outline numberOfRows], NSHeight([[clip documentView] frame]), NSHeight([clip bounds]), NSHeight([[clip documentView] frame]) > NSHeight([clip bounds]) + 1.0 ? @"it scrolls" : @"too short to scroll: the outline part is left out");
        [t selectLeftPaneTab:SKSTTabThumbnails];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the current page revealed on the tab switch; type 5 in the document" run:^(SKAskSelfTest *t) {
        NSString *revealed = nil;
        [t check:[t currentThumbnailRevealed:&revealed] name:@"tab-switch-reveals-current-page" detail:revealed];
        [t scrollThumbnailsToTop];
        [[t window] makeFirstResponder:[t pdfView]];
        [t startPaneWatchWithClips:@{@"thumbnails": [t thumbnailClip]} selection:NO];
        // Skim's thumbnail type-select matches the full string: it acts when its
        // timer fires (2 x the key repeat delay, at most 2 s), waiting for more digits
        NSString *path = [t sendKey:@"5" keyCode:23 modifiers:0];
        SKSTLog(@"SCROLL %@ typed 5: first responder %@, delivered %@; key repeat delay %.2f s, so the type-select acts after %.2f s", [t scn], [[[t window] firstResponder] className], path, [NSEvent keyRepeatDelay], fmin(2.0 * [NSEvent keyRepeatDelay], 2.0));
    }]];
    [steps addObject:[SKAskSelfTest wait:@"the typed page number acted" timeout:3.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t currentPageIndex] == 4; }]];
    [steps addObject:[SKAskSelfTest sleep:0.3]];
    [steps addObject:[SKAskSelfTest action:@"typed 5" run:^(SKAskSelfTest *t) {
        SKSTLog(@"SCROLL %@ typed 5 in the document: page index %ld, selected row %ld, thumbnails' clip %@", [t scn], (long)[t currentPageIndex], (long)[[t thumbnailTable] selectedRow], [t clipMovesSince:@"thumbnails"]);
        [t check:[[t clipMoves] objectForKey:@"thumbnails"] == nil && [t currentPageIndex] == 4 && [[t thumbnailTable] selectedRow] == 4 name:@"typed-page-number-leaves-thumbnails" detail:[NSString stringWithFormat:@"page %ld, selected %ld; clip %@", (long)[t currentPageIndex], (long)[[t thumbnailTable] selectedRow], [t clipMovesSince:@"thumbnails"]]];
        [t stopPaneWatch];
    }]];
    // the same with a page of Claude's pinned, in the pages tab
    [steps addObject:[SKAskSelfTest requireTypesetter]];
    [steps addObject:[SKAskSelfTest action:@"a page of Claude's" run:^(SKAskSelfTest *t) { [t setPagesOnly:NO]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEONE How does the period of a pendulum depend on its length?" label:@"a page to pin" timeout:20.0]];
    [steps addObject:[SKAskSelfTest wait:@"page ready" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] > 0; }]];
    [steps addObject:[SKAskSelfTest action:@"pages tab, page 1" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t goToPageIndex:3];
        [t selectLeftPaneTab:SKSTTabThumbnails];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"scroll the thumbnails away; switch to the pages tab" run:^(SKAskSelfTest *t) {
        [t scrollThumbnailsToTop];
        [t selectLeftPaneTab:SKSTTabPages];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObjectsFromArray:[SKAskSelfTest pinnedRowsDrawnSteps:@"pages-tab-after-switch-revealed" capture:YES]];
    [steps addObject:[SKAskSelfTest action:@"back to page 1 for the document scroll" run:^(SKAskSelfTest *t) {
        NSString *revealed = nil;
        BOOL shown = [t currentThumbnailRevealed:&revealed];
        SKSTLog(@"SCROLL %@ after switching to the pages tab on page index %ld: %@", [t scn], (long)[t currentPageIndex], revealed);
        [t check:[t sectionCoversPane] || shown name:@"pages-tab-switch-reveals-current-page" detail:revealed];
        [t goToPageIndex:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the revealed row is not under the section; wheel the document" run:^(SKAskSelfTest *t) {
        // (the reveal was checked right after the tab switch; a jump reveals nothing)
        SKSTLog(@"SCROLL %@ pages tab: section %@, current page's thumbnail %@ (window)", [t scn], SKSTFrameString([t windowRectOfView:[t pinnedSection]]), SKSTFrameString([t windowRectOfThumbnailRow:[t currentPageIndex]]));
        [t startPaneWatchWithClips:@{@"thumbnails": [t thumbnailClip], @"pinned": [t pinnedClip] ?: (id)[NSNull null]} selection:NO];
        for (NSUInteger round = 0; round < 6 && [t currentPageIndex] < (NSInteger)[[[t pdfView] document] pageCount] - 1; round++)
            [t wheelOver:[t pdfView] lines:-12 times:40 what:@"the document (pages tab)"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"neither the section nor the thumbnails moved" run:^(SKAskSelfTest *t) {
        [t stopPaneWatch];
        SKSTLog(@"SCROLL %@ pages tab after the document scrolled to page index %ld: thumbnails %@; pinned section %@", [t scn], (long)[t currentPageIndex], [t clipMovesSince:@"thumbnails"], [t clipMovesSince:@"pinned"]);
        [t check:[[t clipMoves] objectForKey:@"thumbnails"] == nil && [[t clipMoves] objectForKey:@"pinned"] == nil && [t currentPageIndex] >= 4 name:@"document-scroll-leaves-pages-tab" detail:[NSString stringWithFormat:@"page %ld; thumbnails %@; pinned %@", (long)[t currentPageIndex], [t clipMovesSince:@"thumbnails"], [t clipMovesSince:@"pinned"]]];
        [t newConversationSkippingIfMissing:NO];
    }]];
    [self addScenario:@"pane-scrolls-independently" timeout:135.0 steps:steps];
}

// Round 10 (Pane owner): the current page's thumbnail is revealed when its
// top is at or below the clip's top plus the content inset (which, in the
// pages tab, is the pinned section) and inside the clip.
- (BOOL)currentThumbnailRevealed:(NSString **)description {
    NSTableView *thumbs = [self thumbnailTable];
    NSScrollView *scroll = [thumbs enclosingScrollView];
    NSRect clip = [[scroll contentView] bounds];
    CGFloat inset = [scroll contentInsets].top;
    NSInteger current = [self currentPageIndex];
    NSRect row = current >= 0 && current < [thumbs numberOfRows] ? [thumbs rectOfRow:current] : NSZeroRect;
    BOOL revealed = current >= 0 && NSMinY(row) >= NSMinY(clip) + inset - 0.5 && NSMinY(row) < NSMaxY(clip);
    if (description)
        *description = [NSString stringWithFormat:@"row %ld top %.1f; clip %@, inset top %.1f, so rows from %.1f to %.1f show", (long)current, NSMinY(row), NSStringFromRect(clip), inset, NSMinY(clip) + inset, NSMaxY(clip)];
    return revealed;
}

- (NSString *)rowTopsOf:(NSTableView *)table {
    NSMutableArray *tops = [NSMutableArray array];
    for (NSInteger r = 0; r < [table numberOfRows] && r < 12; r++)
        [tops addObject:[NSString stringWithFormat:@"%.1f", NSMinY([table rectOfRow:r])]];
    return [tops componentsJoinedByString:@","];
}

// Round 10 (lead's item 5): after a return to the pages tab, every one of
// Claude's rows that intersects the pinned clip view has a row view in the
// window, not hidden, whose thumbnail has an image; one line of the list's
// state, and row 0's thumbnail centre against the section's background
// (sampled from the window's own drawing).
- (void)checkPinnedRowsDrawn:(NSString *)moment {
    NSTableView *table = [self pagesTableView];
    NSScrollView *scroll = [table enclosingScrollView];
    NSClipView *clip = [scroll contentView];
    __block NSUInteger rowViews = 0;
    [table enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *rowView, NSInteger row) { rowViews++; }];
    NSMutableArray *problems = [NSMutableArray array];
    NSUInteger checked = 0;
    for (NSInteger row = 0; row < [table numberOfRows]; row++) {
        if (NSIntersectsRect([table rectOfRow:row], [clip bounds]) == NO)
            continue;
        checked++;
        NSView *rowView = [table rowViewAtRow:row makeIfNecessary:NO];
        NSImageView *image = [self imageViewInPagesCell:[self pagesCellAtRow:row]];
        if (rowView == nil)
            [problems addObject:[NSString stringWithFormat:@"row %ld: no row view", (long)row]];
        else if ([rowView window] != [self window] || [rowView isHiddenOrHasHiddenAncestor])
            [problems addObject:[NSString stringWithFormat:@"row %ld: row view %@ (in the window %d, hidden %d)", (long)row, [rowView className], [rowView window] == [self window], [rowView isHiddenOrHasHiddenAncestor]]];
        else if ([image image] == nil)
            [problems addObject:[NSString stringWithFormat:@"row %ld: no thumbnail image (image view %@)", (long)row, image ? @"present" : @"missing"]];
    }
    NSString *colours = @"no row 0";
    BOOL differs = NO;
    NSImageView *firstImage = [self imageViewInPagesCell:[self pagesCellAtRow:0]];
    NSRect thumb = firstImage ? [self windowRectOfView:firstImage] : NSZeroRect;
    NSRect section = [self windowRectOfView:[self pinnedSection]];
    if (NSIsEmptyRect(thumb) == NO && NSIsEmptyRect(section) == NO) {
        // the mean over a 5 x 5 grid inside the thumbnail, against the section's background
        NSMutableArray *points = [NSMutableArray array];
        for (NSInteger i = 0; i < 5; i++) {
            for (NSInteger j = 0; j < 5; j++)
                [points addObject:[NSValue valueWithPoint:NSMakePoint(NSMinX(thumb) + NSWidth(thumb) * (0.1 + 0.2 * i), NSMinY(thumb) + NSHeight(thumb) * (0.1 + 0.2 * j))]];
        }
        [points addObject:[NSValue valueWithPoint:NSMakePoint(NSMinX(section) + 3.0, NSMinY(thumb) + 2.0)]];
        NSArray *samples = [self paintSamplesAt:points];
        if ([samples count] == 26) {
            double mean[3] = {0.0, 0.0, 0.0};
            NSUInteger counted = 0;
            for (NSUInteger k = 0; k < 25; k++) {
                NSArray *parts = [[samples objectAtIndex:k] componentsSeparatedByString:@","];
                if ([parts count] != 3)
                    continue;
                for (NSUInteger c = 0; c < 3; c++)
                    mean[c] += [[parts objectAtIndex:c] doubleValue];
                counted++;
            }
            NSArray *background = [[samples lastObject] componentsSeparatedByString:@","];
            if (counted > 0 && [background count] == 3) {
                NSInteger largest = 0;
                for (NSUInteger c = 0; c < 3; c++) {
                    mean[c] /= (double)counted;
                    largest = MAX(largest, (NSInteger)llround(fabs(mean[c] - [[background objectAtIndex:c] doubleValue])));
                }
                differs = largest >= 4;
                colours = [NSString stringWithFormat:@"thumbnail mean %.0f,%.0f,%.0f over %lu points, section background %@: %@ (largest channel difference %ld)", mean[0], mean[1], mean[2], (unsigned long)counted, [samples lastObject], differs ? @"different" : @"THE SAME (blank?)", (long)largest];
            }
        }
    }
    SKSTLog(@"PINNED %@ [%@] pinned table frame %@, clip bounds %@ frame %@ (%@), %ld rows, row 0 %@, %lu row view(s), table visibleRect %@, hidden %d; %lu row(s) in the clip checked; %@; %@", [self scn], moment, NSStringFromRect([table frame]), NSStringFromRect([clip bounds]), NSStringFromRect([clip frame]), [clip className] ?: @"no clip view", (long)[table numberOfRows], [table numberOfRows] > 0 ? NSStringFromRect([table rectOfRow:0]) : @"-", (unsigned long)rowViews, NSStringFromRect([table visibleRect]), [table isHiddenOrHasHiddenAncestor], (unsigned long)checked, [problems count] ? [problems componentsJoinedByString:@"; "] : @"every row drawn", colours);
    [self check:[table numberOfRows] > 0 && checked > 0 && [problems count] == 0 && [table isHiddenOrHasHiddenAncestor] == NO name:[@"pinned-rows-drawn-after-tab-switch" stringByAppendingString:moment] detail:[problems count] ? [problems componentsJoinedByString:@"; "] : [NSString stringWithFormat:@"%lu row(s) in the clip (structure); the pixels are checked per row by pinned-thumbnail-drawn", (unsigned long)checked]];
    // round 11: each row's thumbnail drawn on screen (the window server's image)
    NSIndexSet *whole = [self wholeRowsShownIn:table];
    for (NSInteger row = 0; row < [table numberOfRows]; row++) {
        if ([whole containsIndex:(NSUInteger)row] == NO)
            continue;
        [self checkThumbnailDrawnInCell:[self pagesCellAtRow:row] name:[NSString stringWithFormat:@"pinned-thumbnail-drawn-after-tab-switch%@-row%ld", moment, (long)row + 1] what:[NSString stringWithFormat:@"pinned row %ld after the tab switch%@", (long)row + 1, moment]];
    }
    [self logDocumentThumbnailForComparison];
}

// Called after a return to the pages tab (the caller has waited 0.8 s):
// checked at once and 1.5 s later, captured both times when asked.
+ (NSArray<SKSTStep> *)pinnedRowsDrawnSteps:(NSString *)name capture:(BOOL)capture {
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObject:[self action:@"Claude's rows drawn after the tab switch" run:^(SKAskSelfTest *t) { [t checkPinnedRowsDrawn:@""]; }]];
    if (capture)
        [steps addObjectsFromArray:[self screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:[name stringByAppendingString:@"-at-once"]]];
    [steps addObject:[self sleep:1.5]];
    [steps addObject:[self action:@"Claude's rows drawn 1.5 s later" run:^(SKAskSelfTest *t) { [t checkPinnedRowsDrawn:@"-later"]; }]];
    if (capture)
        [steps addObjectsFromArray:[self screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:[name stringByAppendingString:@"-later"]]];
    return steps;
}

- (BOOL)sectionCoversPane {
    NSRect pinned = [self windowRectOfView:[self pinnedSection]];
    NSRect pane = [self paneSideRect];
    return NSMaxY(pinned) >= NSMaxY(pane) - 1.0;   // reaches the pane's bottom (it starts under the pane's top bar)
}

// The reader's thumbnail size for this scenario only, in the argument domain (< 0: back to the stored value).
- (void)setThumbnailSizeArgument:(CGFloat)size {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *arguments = [[defaults volatileDomainForName:NSArgumentDomain] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (size < 0.0)
        [arguments removeObjectForKey:@"SKThumbnailSize"];
    else
        [arguments setObject:[NSNumber numberWithDouble:size] forKey:@"SKThumbnailSize"];
    [defaults removeVolatileDomainForName:NSArgumentDomain];
    [defaults setVolatileDomain:arguments forName:NSArgumentDomain];
    // KVO observers of the key are told through the user defaults object itself
    [defaults willChangeValueForKey:@"SKThumbnailSize"];
    [defaults didChangeValueForKey:@"SKThumbnailSize"];
    [self setThumbnailSizeChanged:size >= 0.0];
    SKSTLog(@"MODE %@ SKThumbnailSize %@ in the argument domain; reads %.1f", [self scn], size < 0.0 ? @"removed" : [NSString stringWithFormat:@"set to %.1f", size], [defaults floatForKey:@"SKThumbnailSize"]);
}

#pragma mark Round 11: Claude's pages after the last page

static const NSInteger SKSTPlacementTopTag = 210, SKSTPlacementAfterTag = 211;

// The placement for this scenario only, in the argument domain (< 0: removed,
// back to the stored value, At the Top unless the reader stored another).
// The window controllers observe the key in user defaults: told through it.
- (void)setPagesPlacementArgument:(NSInteger)placement {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *arguments = [[defaults volatileDomainForName:NSArgumentDomain] mutableCopy] ?: [NSMutableDictionary dictionary];
    [defaults willChangeValueForKey:@"SKAskPagesPlacement"];
    if (placement < 0)
        [arguments removeObjectForKey:@"SKAskPagesPlacement"];
    else
        [arguments setObject:[NSNumber numberWithInteger:placement] forKey:@"SKAskPagesPlacement"];
    [defaults removeVolatileDomainForName:NSArgumentDomain];
    [defaults setVolatileDomain:arguments forName:NSArgumentDomain];
    [defaults didChangeValueForKey:@"SKAskPagesPlacement"];
    [self setPlacementChanged:placement >= 0];
    SKSTLog(@"MODE %@ SKAskPagesPlacement %@ in the argument domain; +[SKAskSettings pagesPlacement] reports %ld", [self scn], placement < 0 ? @"removed" : [NSString stringWithFormat:@"set to %ld", (long)placement], (long)[self reportedIntegerSetting:@"pagesPlacement"]);
}

- (BOOL)thumbnailRowIsClaudes:(NSInteger)row {
    SEL selector = NSSelectorFromString(@"isAskPageThumbnailRow:");
    id controller = [self windowController];
    if ([controller respondsToSelector:selector] == NO)
        return NO;
    BOOL (*call)(id, SEL, NSInteger) = (BOOL (*)(id, SEL, NSInteger))[controller methodForSelector:selector];
    return call(controller, selector, row);
}

- (SKAskWorkPage *)workPageAtThumbnailRow:(NSInteger)row {
    SEL selector = NSSelectorFromString(@"askWorkPageAtThumbnailRow:");
    id controller = [self windowController];
    if ([controller respondsToSelector:selector] == NO)
        return nil;
    id (*call)(id, SEL, NSInteger) = (id (*)(id, SEL, NSInteger))[controller methodForSelector:selector];
    return call(controller, selector, row);
}

- (NSInteger)thumbnailRowOfWorkPage:(SKAskWorkPage *)page {
    SEL selector = NSSelectorFromString(@"thumbnailRowOfAskWorkPage:");
    id controller = [self windowController];
    if (page == nil || [controller respondsToSelector:selector] == NO)
        return -1;
    NSInteger (*call)(id, SEL, id) = (NSInteger (*)(id, SEL, id))[controller methodForSelector:selector];
    return call(controller, selector, page);
}

- (NSInteger)documentPageCount {
    return (NSInteger)[[[self pdfView] document] pageCount];
}

- (NSTableCellView *)thumbnailCellAtRow:(NSInteger)row column:(NSString *)identifier {
    NSTableView *thumbs = [self thumbnailTable];
    NSInteger column = [thumbs columnWithIdentifier:identifier];
    if (column < 0 || row < 0 || row >= [thumbs numberOfRows])
        return nil;
    id cell = [thumbs viewAtColumn:column row:row makeIfNecessary:YES];
    return [cell isKindOfClass:[NSTableCellView class]] ? cell : nil;
}

static void SKSTCollectTextFields(NSView *view, NSMutableArray *fields) {
    if ([view isKindOfClass:[NSTextField class]])
        [fields addObject:view];
    for (NSView *subview in [view subviews])
        SKSTCollectTextFields(subview, fields);
}

- (NSString *)describeThumbnailRow:(NSInteger)row {
    NSTableView *thumbs = [self thumbnailTable];
    NSTableCellView *image = [self thumbnailCellAtRow:row column:@"image"];
    NSTableCellView *number = [self thumbnailCellAtRow:row column:@"page"];
    return [NSString stringWithFormat:@"row %ld: %.1f high; image cell %@ (%@), image view %@ image %@; number cell %@ (%@) \"%@\" tool tip \"%@\"; Claude's %d", (long)row, row < [thumbs numberOfRows] ? NSHeight([thumbs rectOfRow:row]) : -1.0, [image className] ?: @"nil", [image identifier] ?: @"-", NSStringFromRect([[image imageView] frame]), NSStringFromSize([[[image imageView] image] size]), [number className] ?: @"nil", [number identifier] ?: @"-", [[number textField] stringValue] ?: @"", [[number textField] toolTip] ?: [number toolTip] ?: @"", [self thumbnailRowIsClaudes:row]];
}

// The list's state the "never moves" rule is about, on every sample.
- (void)startListWatch {
    NSClipView *clip = [self thumbnailClip];
    [self startPaneWatchWithClips:clip ? @{@"thumbnails": clip} : @{} selection:NO];
    [self setWatchedPaneOpen:[self leftPaneOpen]];
    [self setWatchedTab:[[self leftPaneTabs] selectedSegment]];
    [self setPaneStateChanges:0];
    [self setWatchListState:YES];
}

- (BOOL)setUpPagesAfter {
    [self setPagesPlacementArgument:1];
    if ([self reportedIntegerSetting:@"pagesPlacement"] != 1) {
        [self skipScenario:@"After the Last Page could not be set (see the MODE line)"];
        return NO;
    }
    if ([self leftPaneOpen] == NO)
        [self toggleLeftPane];
    [self selectLeftPaneTab:SKSTTabThumbnails];
    return YES;
}

+ (SKSTStep)pagesAfterEnd {
    return [self action:@"put the page away; New Conversation; At the Top" run:^(SKAskSelfTest *t) {
        [t setWatchListState:NO];
        [t stopPaneWatch];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t newConversationSkippingIfMissing:NO];
        [t setPagesPlacementArgument:-1];
        [t scrollThumbnailsToTop];
    }];
}

// Two pages of distinct titles (PAGETWO with a title suffix), Automatic mode.
+ (NSArray<SKSTStep> *)askTwoPagesAfter:(NSString *)suffix {
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObjectsFromArray:[self askAndWait:[NSString stringWithFormat:@"SKTEST-PAGETWO SKTITLE-%@ Put the pendulum and the glacier valley on pages for me.", suffix] label:[@"two pages, " stringByAppendingString:suffix] timeout:20.0]];
    [steps addObject:[self wait:@"two pages ready" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] >= 2; }]];
    [steps addObject:[self sleep:0.6]];
    return steps;
}

- (void)buildPagesAfterScenarios {
    NSMutableArray *steps;

    // a. the menu: heading, two items, check marks, choosing one
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"the placement items" run:^(SKAskSelfTest *t) {
        NSMenu *menu = [t fieldMenu];
        [menu update];
        NSMenuItem *top = [menu itemWithTag:SKSTPlacementTopTag], *after = [menu itemWithTag:SKSTPlacementAfterTag];
        NSInteger topIndex = top ? [menu indexOfItem:top] : -1;
        NSMenuItem *heading = topIndex > 0 ? [menu itemAtIndex:topIndex - 1] : nil;
        NSMenuItem *separator = topIndex > 1 ? [menu itemAtIndex:topIndex - 2] : nil;
        SKSTLog(@"MENU %@ placement: separator %d, heading \"%@\" enabled %d, \"%@\" (%@) at %ld, \"%@\" (%@) at %ld", [t scn], [separator isSeparatorItem], [heading title] ?: @"-", [heading isEnabled], [top title] ?: @"MISSING", [top representedObject] ?: @"nil", (long)topIndex, [after title] ?: @"MISSING", [after representedObject] ?: @"nil", (long)(after ? [menu indexOfItem:after] : -1));
        [t check:top && after && [after isEqual:[menu itemAtIndex:topIndex + 1]] && [[top representedObject] isEqual:@0] && [[after representedObject] isEqual:@1] && [[top title] isEqualToString:@"At the Top"] && [[after title] isEqualToString:@"After the Last Page"] name:@"pages-after-menu-items" detail:[NSString stringWithFormat:@"\"%@\" %@, \"%@\" %@", [top title] ?: @"missing", [top representedObject] ?: @"nil", [after title] ?: @"missing", [after representedObject] ?: @"nil"]];
        [t check:heading && [heading isSeparatorItem] == NO && [heading isEnabled] == NO && [separator isSeparatorItem] name:@"pages-after-menu-heading" detail:[NSString stringWithFormat:@"heading \"%@\" enabled %d, separator above %d", [heading title] ?: @"-", [heading isEnabled], [separator isSeparatorItem]]];
        [t setPagesPlacementArgument:1];
        NSInteger topOn = [t menuStateOfTag:SKSTPlacementTopTag], afterOn = [t menuStateOfTag:SKSTPlacementAfterTag];
        [t setPagesPlacementArgument:0];
        NSInteger topOff = [t menuStateOfTag:SKSTPlacementTopTag], afterOff = [t menuStateOfTag:SKSTPlacementAfterTag];
        [t check:afterOn == NSControlStateValueOn && topOn != NSControlStateValueOn && topOff == NSControlStateValueOn && afterOff != NSControlStateValueOn name:@"pages-after-menu-checkmarks" detail:[NSString stringWithFormat:@"After set: Top %ld After %ld; Top set: Top %ld After %ld", (long)topOn, (long)afterOn, (long)topOff, (long)afterOff]];
        // choosing the item, with the stored value put back
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *domain = [[NSBundle mainBundle] bundleIdentifier];
        id stored = domain ? [[defaults persistentDomainForName:domain] objectForKey:@"SKAskPagesPlacement"] : nil;
        [t setPagesPlacementArgument:-1];
        [menu update];
        NSInteger index = [menu indexOfItemWithTag:SKSTPlacementAfterTag];
        if (index >= 0)
            [menu performActionForItemAtIndex:index];
        NSInteger chosen = [t reportedIntegerSetting:@"pagesPlacement"];
        if (stored)
            [defaults setObject:stored forKey:@"SKAskPagesPlacement"];
        else
            [defaults removeObjectForKey:@"SKAskPagesPlacement"];
        [t setPagesPlacementArgument:0];
        SKSTLog(@"MENU %@ chose After the Last Page: +pagesPlacement %ld; stored value put back to %@; now %ld", [t scn], (long)chosen, stored ?: @"(unset)", (long)[t reportedIntegerSetting:@"pagesPlacement"]);
        [t check:chosen == 1 name:@"pages-after-menu-choose" detail:[NSString stringWithFormat:@"+pagesPlacement %ld after choosing tag 211", (long)chosen]];
        [t setPagesPlacementArgument:-1];
    }]];
    [self addScenario:@"pages-after-menu" timeout:15.0 steps:steps];

    // b. the rows: count, no third tab, no pinned section, like document rows, numbered on; captures
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"After the Last Page; Automatic; thumbnails tab" run:^(SKAskSelfTest *t) {
        [t setPagesOnly:NO];
        [t setUpPagesAfter];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askTwoPagesAfter:@"after"]];
    [steps addObject:[SKAskSelfTest action:@"Claude's rows after the document's" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        NSTableView *thumbs = [t thumbnailTable];
        NSInteger pages = [t documentPageCount], rows = [thumbs numberOfRows];
        NSArray *work = [t sessionWorkPages];
        NSMutableArray *claudes = [NSMutableArray array];
        for (NSInteger r = 0; r < rows; r++) {
            if ([t thumbnailRowIsClaudes:r])
                [claudes addObject:@(r)];
        }
        SKSTLog(@"AFTER %@ %ld rows for %ld document pages; Claude's rows %@; tabs %@; pinned section %@", [t scn], (long)rows, (long)pages, [claudes componentsJoinedByString:@","], [t leftPaneTabsDescription], [t pinnedSection] ? ([t viewIsShown:[t pinnedSection]] ? @"SHOWN" : @"hidden") : @"absent");
        for (NSInteger r = MAX(pages - 1, 0); r < rows; r++)
            SKSTLog(@"AFTER %@ %@", [t scn], [t describeThumbnailRow:r]);
        [t check:rows == pages + 2 name:@"pages-after-row-count" detail:[NSString stringWithFormat:@"%ld rows, %ld document pages", (long)rows, (long)pages]];
        [t checkThumbnailScrollerAsNib:@"after-the-last-page"];
        [t check:[t askPagesSegmentShown] == NO && [[t leftPaneTabs] segmentCount] == 2 name:@"pages-after-no-third-tab" detail:[t leftPaneTabsDescription]];
        [t check:[t viewIsShown:[t pinnedSection]] == NO name:@"pages-after-no-pinned-section" detail:[t pinnedSection] ? @"present and shown" : @"absent"];
        [t check:[claudes isEqualToArray:@[@(pages), @(pages + 1)]] name:@"pages-after-claudes-rows-last" detail:[NSString stringWithFormat:@"Claude's rows %@, expected %ld,%ld", [claudes componentsJoinedByString:@","], (long)pages, (long)(pages + 1)]];
        [t check:[work count] >= 2 && [t workPageAtThumbnailRow:pages] == [work objectAtIndex:0] && [t workPageAtThumbnailRow:pages + 1] == [work objectAtIndex:1] && [t thumbnailRowOfWorkPage:[work objectAtIndex:1]] == pages + 1 name:@"pages-after-row-mapping" detail:[NSString stringWithFormat:@"row %ld %@, row %ld %@", (long)pages, [[t workPageAtThumbnailRow:pages] title] ?: @"nil", (long)(pages + 1), [[t workPageAtThumbnailRow:pages + 1] title] ?: @"nil"]];
        NSTableCellView *docImage = [t thumbnailCellAtRow:0 column:@"image"];
        for (NSInteger i = 0; i < 2 && i < (NSInteger)[work count]; i++) {
            NSInteger r = pages + i;
            NSString *label = [NSString stringWithFormat:@"%ld", (long)(r + 1)];
            NSTableCellView *image = [t thumbnailCellAtRow:r column:@"image"];
            NSTableCellView *number = [t thumbnailCellAtRow:r column:@"page"];
            NSString *title = [[work objectAtIndex:(NSUInteger)i] title] ?: @"";
            NSString *tip = [[number textField] toolTip] ?: [number toolTip];
            NSMutableArray *fields = [NSMutableArray array];
            SKSTCollectTextFields(image, fields);
            SKSTCollectTextFields(number, fields);
            BOOL titleShown = NO;
            for (NSTextField *field in fields) {
                if (SKSTContains([field stringValue], title))
                    titleShown = YES;
            }
            NSString *n = [NSString stringWithFormat:@"%ld", (long)i + 1];
            [t check:fabs(NSHeight([thumbs rectOfRow:r]) - NSHeight([thumbs rectOfRow:0])) <= 0.5 name:[@"pages-after-row-height-like-document-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"%.1f / %.1f", NSHeight([thumbs rectOfRow:r]), NSHeight([thumbs rectOfRow:0])]];
            [t check:image && docImage && NSEqualRects([[image imageView] frame], [[docImage imageView] frame]) && fabs([[[image imageView] image] size].width - [[[docImage imageView] image] size].width) <= 1.0 && fabs([[[image imageView] image] size].height - [[[docImage imageView] image] size].height) <= 1.0 name:[@"pages-after-thumbnail-like-document-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"image view %@ / %@; image %@ / %@", NSStringFromRect([[image imageView] frame]), NSStringFromRect([[docImage imageView] frame]), NSStringFromSize([[[image imageView] image] size]), NSStringFromSize([[[docImage imageView] image] size])]];
            [t check:[[[number textField] stringValue] isEqualToString:label] name:[@"pages-after-numbered-on-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"\"%@\", expected %@", [[number textField] stringValue] ?: @"", label]];

            [t check:[tip isEqualToString:title] && titleShown == NO name:[@"pages-after-title-only-as-tooltip-" stringByAppendingString:n] detail:[NSString stringWithFormat:@"tool tip \"%@\", title \"%@\", title shown in the row %d", tip ?: @"", title, titleShown]];
        }
        [thumbs scrollRowToVisible:rows - 1];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"Claude's thumbnails drawn at the end of the list" run:^(SKAskSelfTest *t) {
        NSInteger pages = [t documentPageCount];
        for (NSInteger i = 0; i < 2; i++)
            [t checkThumbnailDrawnInCell:[t thumbnailCellAtRow:pages + i column:@"image"] name:[NSString stringWithFormat:@"after-thumbnail-drawn-%ld", (long)i + 1] what:[NSString stringWithFormat:@"After the Last Page row %ld", (long)(pages + i + 1)]];
        [t checkThumbnailDrawnInCell:[t thumbnailCellAtRow:pages - 1 column:@"image"] name:@"after-document-thumbnail-drawn" what:@"the document's last row (for comparison)"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [[t thumbnailTable] enclosingScrollView]; } name:@"pages-after-list-end-unselected"]];
    [steps addObject:[SKAskSelfTest action:@"select Claude's first row" run:^(SKAskSelfTest *t) {
        [[t thumbnailTable] selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)[t documentPageCount]] byExtendingSelection:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [[t thumbnailTable] enclosingScrollView]; } name:@"pages-after-list-end-selected"]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-after-page-open"]];
    [steps addObject:[SKAskSelfTest pagesAfterEnd]];
    [self addScenario:@"pages-after-rows" timeout:45.0 steps:steps];

    // c. selecting: Claude's row opens its page; a document row puts it away; arrows; Esc
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"After the Last Page" run:^(SKAskSelfTest *t) { [t setPagesOnly:NO]; [t setUpPagesAfter]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest askTwoPagesAfter:@"select"]];
    [steps addObject:[SKAskSelfTest action:@"select Claude's first row" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [[t thumbnailTable] selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)[t documentPageCount]] byExtendingSelection:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"its page open, the only selection; select document row 4" run:^(SKAskSelfTest *t) {
        NSInteger pages = [t documentPageCount];
        NSIndexSet *selected = [[t thumbnailTable] selectedRowIndexes];
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t workPageAtThumbnailRow:pages] && [selected count] == 1 && (NSInteger)[selected firstIndex] == pages name:@"pages-after-select-opens-page" detail:[NSString stringWithFormat:@"overlay %d displaying %@; selected %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil", selected]];
        [[t thumbnailTable] selectRowIndexes:[NSIndexSet indexSetWithIndex:3] byExtendingSelection:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"page away, document on page 4; the last document row; arrow down" run:^(SKAskSelfTest *t) {
        NSIndexSet *selected = [[t thumbnailTable] selectedRowIndexes];
        [t check:[t overlayIsShown] == NO && [t currentPageIndex] == 3 && [selected count] == 1 && [selected firstIndex] == 3 name:@"pages-after-document-row-puts-page-away" detail:[NSString stringWithFormat:@"overlay %d; page %ld; selected %@", [t overlayIsShown], (long)[t currentPageIndex], selected]];
        NSInteger last = [t documentPageCount] - 1;
        [[t thumbnailTable] selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)last] byExtendingSelection:NO];
        [[t window] makeFirstResponder:[t thumbnailTable]];
        SKSTLog(@"KEY %@ arrow down in the thumbnails (first responder %@): %@", [t scn], [[[t window] firstResponder] className], [t sendKey:[NSString stringWithFormat:@"%C", (unichar)0xF701] keyCode:125 modifiers:0]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"Claude's first page open; arrow up" run:^(SKAskSelfTest *t) {
        NSInteger pages = [t documentPageCount];
        [t check:[[t thumbnailTable] selectedRow] == pages && [t overlayIsShown] && [t displayedWorkPage] == [t workPageAtThumbnailRow:pages] name:@"pages-after-arrow-down-opens-page" detail:[NSString stringWithFormat:@"selected %ld; overlay %d displaying %@", (long)[[t thumbnailTable] selectedRow], [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        [[t window] makeFirstResponder:[t thumbnailTable]];
        SKSTLog(@"KEY %@ arrow up: %@", [t scn], [t sendKey:[NSString stringWithFormat:@"%C", (unichar)0xF700] keyCode:126 modifiers:0]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"back on the last document page; open Claude's page; Esc in it" run:^(SKAskSelfTest *t) {
        NSInteger last = [t documentPageCount] - 1;
        [t check:[[t thumbnailTable] selectedRow] == last && [t overlayIsShown] == NO && [t currentPageIndex] == last name:@"pages-after-arrow-up-comes-back" detail:[NSString stringWithFormat:@"selected %ld; overlay %d; page %ld", (long)[[t thumbnailTable] selectedRow], [t overlayIsShown], (long)[t currentPageIndex]]];
        [[t thumbnailTable] selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)[t documentPageCount]] byExtendingSelection:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"Esc in the open page" run:^(SKAskSelfTest *t) {
        NSView *overlayPDF = [t windowViewWithIdentifier:SKSTOverlayPDFID];
        if (overlayPDF)
            [[t window] makeFirstResponder:overlayPDF];
        SKSTLog(@"KEY %@ Esc in the page (overlay %d): %@", [t scn], [t overlayIsShown], [t sendKey:@"\033" keyCode:53 modifiers:0]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"page away, the current page's row selected" run:^(SKAskSelfTest *t) {
        NSIndexSet *selected = [[t thumbnailTable] selectedRowIndexes];
        [t check:[t overlayIsShown] == NO && [selected count] == 1 && (NSInteger)[selected firstIndex] == [t currentPageIndex] name:@"pages-after-esc-selects-current-page" detail:[NSString stringWithFormat:@"overlay %d; selected %@; page %ld", [t overlayIsShown], selected, (long)[t currentPageIndex]]];
    }]];
    [steps addObject:[SKAskSelfTest pagesAfterEnd]];
    [self addScenario:@"pages-after-select" timeout:45.0 steps:steps];

    // d. the list never moves by itself
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"After the Last Page; the list at the top; watch it" run:^(SKAskSelfTest *t) {
        [t setPagesOnly:NO];
        [t setUpPagesAfter];
        [t scrollThumbnailsToTop];
        [t goToPageIndex:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"watch" run:^(SKAskSelfTest *t) {
        [t startListWatch];
        SKSTLog(@"AFTER %@ watching: clip %@, pane open %d, tab %ld", [t scn], NSStringFromRect([[t thumbnailClip] bounds]), [t watchedPaneOpen], (long)[t watchedTab]);
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEONE SKTITLE-nm How does the period of a pendulum depend on its length?" label:@"a page in Automatic" timeout:20.0]];
    [steps addObject:[SKAskSelfTest wait:@"page ready" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] >= 1; }]];
    [steps addObject:[SKAskSelfTest action:@"Pages Only" run:^(SKAskSelfTest *t) {
        [t setPagesOnly:YES];
        [t askWithButton:@"SKTEST-PAGESONLY SKEXPECT-PAGESONLY When was the lighthouse at Corran Point built?"];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"finished" timeout:25.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest wait:@"the page Ready in the list" timeout:40.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] >= 2; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"nothing moved; the page open, its row selected out of view; tabs away and back" run:^(SKAskSelfTest *t) {
        [t endStreamPhase];
        [t setWatchListState:NO];
        [t stopPaneWatch];
        NSTableView *thumbs = [t thumbnailTable];
        NSInteger row = [t thumbnailRowOfWorkPage:[t displayedWorkPage]];
        BOOL inView = row >= 0 && NSIntersectsRect([thumbs rectOfRow:row], [[t thumbnailClip] bounds]);
        SKSTLog(@"AFTER %@ after two pages: clip %@; pane open %d, tab %ld; %lu pane/tab change(s); open page %@ at row %ld (in view %d); selected %@", [t scn], [t clipMovesSince:@"thumbnails"], [t leftPaneOpen], (long)[[t leftPaneTabs] selectedSegment], (unsigned long)[t paneStateChanges], [[t displayedWorkPage] title] ?: @"none", (long)row, inView, [thumbs selectedRowIndexes]);
        [t check:[[t clipMoves] objectForKey:@"thumbnails"] == nil && [t paneStateChanges] == 0 name:@"pages-after-list-never-moves" detail:[NSString stringWithFormat:@"clip %@; %lu pane/tab change(s)", [t clipMovesSince:@"thumbnails"], (unsigned long)[t paneStateChanges]]];
        // round 11: nothing opens by itself; the row is not selected
        SKAskWorkPage *newest = [t lastWorkPage];
        NSInteger newRow = [t thumbnailRowOfWorkPage:newest];
        [t check:[t overlayIsShown] == NO && newRow >= 0 && [thumbs selectedRow] == [t currentPageIndex] name:@"pages-after-pages-only-nothing-opens" detail:[NSString stringWithFormat:@"overlay %d; the new row %ld (in view %d); selected %ld, document page %ld", [t overlayIsShown], (long)newRow, newRow >= 0 && NSIntersectsRect([thumbs rectOfRow:newRow], [[t thumbnailClip] bounds]), (long)[thumbs selectedRow], (long)[t currentPageIndex]]];
        // the reader's way: scroll down to it and select it
        [t openPageByItsRow:newest];
        (void)row;
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"it opened; the list back to the top; tabs away" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t lastWorkPage] name:@"pages-after-selecting-the-row-opens-it" detail:[NSString stringWithFormat:@"overlay %d displaying %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        [t scrollThumbnailsToTop];
        [t selectLeftPaneTab:SKSTTabOutline];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"back to the thumbnails" run:^(SKAskSelfTest *t) { [t selectLeftPaneTab:SKSTTabThumbnails]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the open page's row revealed" run:^(SKAskSelfTest *t) {
        NSTableView *thumbs = [t thumbnailTable];
        NSInteger row = [t thumbnailRowOfWorkPage:[t displayedWorkPage]];
        NSScrollView *scroll = [thumbs enclosingScrollView];
        NSRect clip = [[scroll contentView] bounds];
        NSRect rect = row >= 0 ? [thumbs rectOfRow:row] : NSZeroRect;
        [t check:[t overlayIsShown] && row >= 0 && NSMinY(rect) >= NSMinY(clip) + [scroll contentInsets].top - 0.5 && NSMinY(rect) < NSMaxY(clip) name:@"pages-after-tab-switch-reveals-open-page" detail:[NSString stringWithFormat:@"overlay %d; row %ld at %@; clip %@, inset %.1f", [t overlayIsShown], (long)row, NSStringFromRect(rect), NSStringFromRect(clip), [scroll contentInsets].top]];
    }]];
    [steps addObject:[SKAskSelfTest pagesAfterEnd]];
    [self addScenario:@"pages-after-never-moves" timeout:60.0 steps:steps];

    // e. switching the option with pages made
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"At the Top" run:^(SKAskSelfTest *t) {
        [t setPagesOnly:NO];
        [t setPagesPlacementArgument:0];
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEONE SKTITLE-sw How does the period of a pendulum depend on its length?" label:@"a page at the Top" timeout:20.0]];
    [steps addObject:[SKAskSelfTest wait:@"page ready" timeout:40.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] >= 1; }]];
    [steps addObject:[SKAskSelfTest action:@"third tab; open the page" run:^(SKAskSelfTest *t) {
        [t selectLeftPaneTab:SKSTTabPages];
        [t clickPagesRow:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"turn After the Last Page on" run:^(SKAskSelfTest *t) {
        [t setHeldPage:[t displayedWorkPage]];
        SKSTLog(@"AFTER %@ before: tabs %@; overlay %d displaying %@", [t scn], [t leftPaneTabsDescription], [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil");
        [t setPagesPlacementArgument:1];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"thumbnails tab, rows at the end, the page still open" run:^(SKAskSelfTest *t) {
        NSInteger pages = [t documentPageCount];
        NSTableView *thumbs = [t thumbnailTable];
        SKSTLog(@"AFTER %@ option on: tabs %@; pinned %@; %ld rows; overlay %d displaying %@; selected %@", [t scn], [t leftPaneTabsDescription], [t viewIsShown:[t pinnedSection]] ? @"SHOWN" : @"not shown", (long)[thumbs numberOfRows], [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil", [thumbs selectedRowIndexes]);
        [t check:[[t leftPaneTabs] selectedSegment] == SKSTTabThumbnails && [t askPagesSegmentShown] == NO && [t viewIsShown:[t pinnedSection]] == NO name:@"pages-after-switch-on-thumbnails-tab" detail:[t leftPaneTabsDescription]];
        [t check:[thumbs numberOfRows] == pages + 1 && [t thumbnailRowIsClaudes:pages] name:@"pages-after-switch-on-rows-at-end" detail:[NSString stringWithFormat:@"%ld rows", (long)[thumbs numberOfRows]]];
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t heldPage] && [thumbs selectedRow] == pages && [[thumbs selectedRowIndexes] count] == 1 name:@"pages-after-switch-on-page-stays-open" detail:[NSString stringWithFormat:@"overlay %d; selected %@", [t overlayIsShown], [thumbs selectedRowIndexes]]];
        [t setPagesPlacementArgument:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"At the Top again: the third tab back; the document's rows only" run:^(SKAskSelfTest *t) {
        NSInteger pages = [t documentPageCount];
        [t check:[t askPagesSegmentShown] && [[t thumbnailTable] numberOfRows] == pages name:@"pages-after-switch-off-third-tab-back" detail:[NSString stringWithFormat:@"%@; %ld thumbnail rows", [t leftPaneTabsDescription], (long)[[t thumbnailTable] numberOfRows]]];
        [t selectLeftPaneTab:SKSTTabPages];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the pinned section with the same page; option on; New Conversation" run:^(SKAskSelfTest *t) {
        [t check:[t viewIsShown:[t pinnedSection]] && [t pagesRowCount] == 1 name:@"pages-after-switch-off-pinned-back" detail:[NSString stringWithFormat:@"pinned %d, %ld row(s)", [t viewIsShown:[t pinnedSection]], (long)[t pagesRowCount]]];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t setPagesPlacementArgument:1];
        [t newConversationSkippingIfMissing:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"New Conversation removed Claude's rows" run:^(SKAskSelfTest *t) {
        [t check:[[t thumbnailTable] numberOfRows] == [t documentPageCount] name:@"pages-after-new-conversation-removes-rows" detail:[NSString stringWithFormat:@"%ld rows, %ld pages", (long)[[t thumbnailTable] numberOfRows], (long)[t documentPageCount]]];
    }]];
    [steps addObject:[SKAskSelfTest pagesAfterEnd]];
    [self addScenario:@"pages-after-switch" timeout:45.0 steps:steps];

    // f. Skim's own commands on a row of Claude's
    steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"After the Last Page" run:^(SKAskSelfTest *t) { [t setPagesOnly:NO]; [t setUpPagesAfter]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest askTwoPagesAfter:@"safe"]];
    [steps addObject:[SKAskSelfTest action:@"menu, drag, copy, snapshot, page count" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        NSTableView *thumbs = [t thumbnailTable];
        NSInteger row = [t documentPageCount];
        id delegate = [thumbs delegate];
        @try {
            // the context menu for that clicked row
            NSRect rect = [thumbs rectOfRow:row];
            NSPoint p = [thumbs convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil];
            NSEvent *right = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:p modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[[t window] windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
            NSMenu *menu = right ? [thumbs menuForEvent:right] : nil;
            menu = menu ?: [thumbs menu];
            if ([[menu delegate] respondsToSelector:@selector(menuNeedsUpdate:)])
                [[menu delegate] menuNeedsUpdate:menu];
            NSMutableArray *titles = [NSMutableArray array];
            for (NSMenuItem *item in [menu itemArray]) {
                if ([item isSeparatorItem] == NO)
                    [titles addObject:[item title]];
            }
            SKSTLog(@"AFTER %@ context menu for row %ld (clicked row %ld): [%@]", [t scn], (long)row, (long)[thumbs clickedRow], [titles componentsJoinedByString:@" | "]);
            [t check:[titles count] == 1 && [[titles firstObject] hasPrefix:@"Save as PDF"] name:@"pages-after-menu-only-save" detail:[titles componentsJoinedByString:@" | "]];
            SEL writer = NSSelectorFromString(@"tableView:pasteboardWriterForRow:");
            id pasteboardWriter = [delegate respondsToSelector:writer] ? ((id (*)(id, SEL, id, NSInteger))[delegate methodForSelector:writer])(delegate, writer, thumbs, row) : nil;
            [t check:pasteboardWriter == nil name:@"pages-after-no-drag" detail:[pasteboardWriter className] ?: @"nil"];
            SEL canCopy = NSSelectorFromString(@"tableView:canCopyRowsWithIndexes:");
            BOOL copyable = [delegate respondsToSelector:canCopy] ? ((BOOL (*)(id, SEL, id, id))[delegate methodForSelector:canCopy])(delegate, canCopy, thumbs, [NSIndexSet indexSetWithIndex:(NSUInteger)row]) : NO;
            [t check:copyable == NO name:@"pages-after-no-copy" detail:copyable ? @"YES" : @"NO"];
            NSUInteger snapshotsBefore = [[[t windowController] valueForKey:@"snapshots"] count];
            SEL commandSelect = NSSelectorFromString(@"tableView:commandSelectRow:");
            BOOL handled = [delegate respondsToSelector:commandSelect] ? ((BOOL (*)(id, SEL, id, NSInteger))[delegate methodForSelector:commandSelect])(delegate, commandSelect, thumbs, row) : NO;
            NSUInteger snapshotsAfter = [[[t windowController] valueForKey:@"snapshots"] count];
            [t check:handled && snapshotsAfter == snapshotsBefore name:@"pages-after-no-snapshot" detail:[NSString stringWithFormat:@"handled %d; snapshots %lu -> %lu", handled, (unsigned long)snapshotsBefore, (unsigned long)snapshotsAfter]];
        }
        @catch (id exception) {
            [t fail:@"pages-after-commands-do-not-throw" detail:SKSTOneLine([exception description], 300)];
        }
        id field = nil;
        @try {
            field = [[[t windowController] valueForKey:@"toolbarController"] valueForKey:@"pageNumberField"];
        }
        @catch (id exception) {
        }
        SKSTLog(@"AFTER %@ document %ld pages; toolbar page field %@ \"%@\"", [t scn], (long)[t documentPageCount], [field className] ?: @"not reached", [field respondsToSelector:@selector(stringValue)] ? [field stringValue] : @"");
        [t check:[t documentPageCount] == 8 name:@"pages-after-document-still-8-pages" detail:[NSString stringWithFormat:@"%ld", (long)[t documentPageCount]]];
        CGFloat now = [[NSUserDefaults standardUserDefaults] floatForKey:@"SKThumbnailSize"];
        [t setThumbnailSizeArgument:now > 100.0 ? now - 48.0 : now + 48.0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"another thumbnail size: Claude's rows still there" run:^(SKAskSelfTest *t) {
        NSTableView *thumbs = [t thumbnailTable];
        NSInteger pages = [t documentPageCount];
        NSString *first = [[[t thumbnailCellAtRow:pages column:@"page"] textField] stringValue] ?: @"";
        NSString *second = [[[t thumbnailCellAtRow:pages + 1 column:@"page"] textField] stringValue] ?: @"";
        SKSTLog(@"AFTER %@ after the size change: %ld rows; %@; %@", [t scn], (long)[thumbs numberOfRows], [t describeThumbnailRow:pages], [t describeThumbnailRow:0]);
        [t check:[thumbs numberOfRows] == pages + 2 && [first isEqualToString:@"9"] && [second isEqualToString:@"10"] && fabs(NSHeight([thumbs rectOfRow:pages]) - NSHeight([thumbs rectOfRow:0])) <= 0.5 name:@"pages-after-rows-survive-size-change" detail:[NSString stringWithFormat:@"%ld rows; numbers \"%@\", \"%@\"; heights %.1f / %.1f", (long)[thumbs numberOfRows], first, second, NSHeight([thumbs rectOfRow:pages]), NSHeight([thumbs rectOfRow:0])]];
        [t setThumbnailSizeArgument:-1.0];
        SKSTLog(@"INFO %@ not covered here: the Overview's item count (no cheap way to reach it) and a document reload (no helper in the self-test)", [t scn]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest pagesAfterEnd]];
    [self addScenario:@"pages-after-safety" timeout:45.0 steps:steps];
}

#pragma mark Round 11: the thumbnail list's scroller as the nib made it

// Once, before any page of Claude's exists: the thumbnail scroll view's
// autohidesScrollers as the nib gave it.
- (void)recordNibScrollerSetting {
    if ([self nibAutohidesRecorded])
        return;
    NSScrollView *scroll = [[self thumbnailTable] enclosingScrollView];
    if (scroll == nil || [[self sessionWorkPages] count] > 0)
        return;
    [self setNibAutohides:[scroll autohidesScrollers]];
    [self setNibAutohidesRecorded:YES];
    SKSTLog(@"INFO thumbnail scroll view as the nib made it: autohidesScrollers %d, scroller style %ld", [scroll autohidesScrollers], (long)[scroll scrollerStyle]);
}

- (void)checkThumbnailScrollerAsNib:(NSString *)moment {
    NSScrollView *scroll = [[self thumbnailTable] enclosingScrollView];
    if ([self nibAutohidesRecorded] == NO) {
        SKSTLog(@"INFO %@ the nib's autohidesScrollers was not recorded: thumbnail-scroller-as-the-nib-made-it not checked (%@)", [self scn], moment);
        return;
    }
    [self check:scroll && [scroll autohidesScrollers] == [self nibAutohides] name:[@"thumbnail-scroller-as-the-nib-made-it-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"autohidesScrollers %d, the nib's %d; scroller style %ld, vertical scroller hidden %d", [scroll autohidesScrollers], [self nibAutohides], (long)[scroll scrollerStyle], [[scroll verticalScroller] isHidden]]];
}

// A pinned row's thumbnail and number in line with a document row's, in window coordinates.
- (void)checkPinnedRow:(NSTableCellView *)pinnedImage number:(NSTableCellView *)pinnedNumber inLineWith:(NSTableCellView *)docImage number:(NSTableCellView *)docNumber name:(NSString *)name {
    NSRect a = [[pinnedImage imageView] convertRect:[[pinnedImage imageView] bounds] toView:nil];
    NSRect b = [[docImage imageView] convertRect:[[docImage imageView] bounds] toView:nil];
    NSRect c = [[pinnedNumber textField] convertRect:[[pinnedNumber textField] bounds] toView:nil];
    NSRect d = [[docNumber textField] convertRect:[[docNumber textField] bounds] toView:nil];
    SKSTLog(@"ROW %@ in line? pinned image view %@, document image view %@; pinned number %@, document number %@ (window)", [self scn], NSStringFromRect(a), NSStringFromRect(b), pinnedNumber ? NSStringFromRect(c) : @"-", docNumber ? NSStringFromRect(d) : @"-");
    BOOL images = [pinnedImage imageView] && [docImage imageView] && fabs(NSMinX(a) - NSMinX(b)) <= 0.5 && fabs(NSWidth(a) - NSWidth(b)) <= 0.5;
    BOOL numbers = pinnedNumber == nil || docNumber == nil || fabs(NSMaxX(c) - NSMaxX(d)) <= 0.5;
    [self check:images && numbers name:name detail:[NSString stringWithFormat:@"image views x %.1f / %.1f, widths %.1f / %.1f; numbers end at %.1f / %.1f", NSMinX(a), NSMinX(b), NSWidth(a), NSWidth(b), NSMaxX(c), NSMaxX(d)]];
}

#pragma mark Round 11: no page opens by itself

// Recorded at the question: the overlay, the document's page, the first
// responder, and After the Last Page the thumbnails' clip and selection.
- (void)startNothingOpensWatch {
    [self setOverlayAtAsk:[self overlayIsShown]];
    [self setPageAtAsk:[self currentPageIndex]];
    id responder = [[self window] firstResponder];
    [self setResponderAtAsk:responder];
    [self setClipAtAsk:[[self thumbnailClip] bounds].origin];
    [self setPlacementAtAsk:[self reportedIntegerSetting:@"pagesPlacement"]];
    [self setPaneOpenAtAsk:[self leftPaneOpen]];
    [self setTabAtAsk:[[self leftPaneTabs] selectedSegment]];
    [self setPinnedSelectionAtAsk:[[[self pagesTableView] selectedRowIndexes] copy] ?: [NSIndexSet indexSet]];
    [self setThumbSelectionAtAsk:[[self thumbnailTable] selectedRow]];
    [self setPaneViolations:0];
    [self setFirstPaneViolation:nil];
    [self setOpenViolations:0];
    [self setFirstOpenViolation:nil];
    [self setNothingOpensWatch:YES];
}

- (void)sampleNothingOpens {
    NSMutableArray *broken = [NSMutableArray array];
    if ([self overlayIsShown] && [self overlayAtAsk] == NO)
        [broken addObject:[NSString stringWithFormat:@"the page \"%@\" OPENED", [[self displayedWorkPage] title] ?: @"?"]];
    if ([self currentPageIndex] != [self pageAtAsk])
        [broken addObject:[NSString stringWithFormat:@"document page %ld (was %ld)", (long)[self currentPageIndex], (long)[self pageAtAsk]]];
    if ([self overlayAtAsk] == NO && [[self window] firstResponder] != [self responderAtAsk])
        [broken addObject:[NSString stringWithFormat:@"first responder %@ (was %@)", [[[self window] firstResponder] className], [[self responderAtAsk] className]]];
    if ([self placementAtAsk] == 1) {
        NSPoint origin = [[self thumbnailClip] bounds].origin;
        if (fabs(origin.y - [self clipAtAsk].y) > 0.5 || fabs(origin.x - [self clipAtAsk].x) > 0.5)
            [broken addObject:[NSString stringWithFormat:@"thumbnails' clip %@ (was %@)", NSStringFromPoint(origin), NSStringFromPoint([self clipAtAsk])]];
        if ([self overlayAtAsk] == NO && [[self thumbnailTable] selectedRow] != [self pageAtAsk])
            [broken addObject:[NSString stringWithFormat:@"thumbnail row %ld selected (the document's page is %ld)", (long)[[self thumbnailTable] selectedRow], (long)[self pageAtAsk]]];
    }
    // round 11 (the reader): at the Top in Pages Only the pane is left as it was
    if ([self placementAtAsk] == 0) {
        NSMutableArray *pane = [NSMutableArray array];
        if ([self leftPaneOpen] != [self paneOpenAtAsk])
            [pane addObject:[NSString stringWithFormat:@"pane open %d (was %d)", [self leftPaneOpen], [self paneOpenAtAsk]]];
        if ([[self leftPaneTabs] selectedSegment] != [self tabAtAsk])
            [pane addObject:[NSString stringWithFormat:@"tab %ld (was %ld)", (long)[[self leftPaneTabs] selectedSegment], (long)[self tabAtAsk]]];
        NSIndexSet *pinned = [[self pagesTableView] selectedRowIndexes] ?: [NSIndexSet indexSet];
        if ([self overlayAtAsk] == NO && [pinned isEqualToIndexSet:[self pinnedSelectionAtAsk]] == NO)
            [pane addObject:[NSString stringWithFormat:@"pinned selection %@ (was %@)", pinned, [self pinnedSelectionAtAsk]]];
        if ([self overlayAtAsk] == NO && [self thumbSelectionAtAsk] == [self pageAtAsk] && [[self thumbnailTable] selectedRow] != [self pageAtAsk])
            [pane addObject:[NSString stringWithFormat:@"thumbnail row %ld selected (the document's page is %ld)", (long)[[self thumbnailTable] selectedRow], (long)[self pageAtAsk]]];
        if ([pane count]) {
            [self setPaneViolations:[self paneViolations] + 1];
            if ([self firstPaneViolation] == nil)
                [self setFirstPaneViolation:[NSString stringWithFormat:@"sample %lu: %@", (unsigned long)[self panelSamples], [pane componentsJoinedByString:@"; "]]];
        }
    }
    if ([broken count]) {
        [self setOpenViolations:[self openViolations] + 1];
        if ([self firstOpenViolation] == nil)
            [self setFirstOpenViolation:[NSString stringWithFormat:@"sample %lu: %@", (unsigned long)[self panelSamples], [broken componentsJoinedByString:@"; "]]];
    }
}

- (void)checkNothingOpened:(NSString *)label page:(SKAskWorkPage *)page {
    [self setNothingOpensWatch:NO];
    [self check:[self openViolations] == 0 name:[@"pages-only-nothing-opens-" stringByAppendingString:label] detail:[NSString stringWithFormat:@"broken on %lu of %lu samples; first: %@", (unsigned long)[self openViolations], (unsigned long)[self panelSamples], [self firstOpenViolation] ?: @"never"]];
    if ([self placementAtAsk] == 1)
        return;
    // at the Top (round 11): the pane as it was, sampled; the new page only added to the pinned list
    NSInteger row = [self rowOfWorkPage:page];
    SKSTLog(@"PAGESONLY %@ %@: pane open %d (was %d), tab %ld (was %ld); the new row %ld, pinned selected %@; third segment shown %d; pinned section shown %d; document thumbnails selected %@", [self scn], label, [self leftPaneOpen], [self paneOpenAtAsk], (long)[[self leftPaneTabs] selectedSegment], (long)[self tabAtAsk], (long)row, [[self pagesTableView] selectedRowIndexes], [self askPagesSegmentShown], [self viewIsShown:[self pinnedSection]], [[self thumbnailTable] selectedRowIndexes]);
    [self check:[self paneViolations] == 0 name:[@"pages-only-pane-unchanged-" stringByAppendingString:label] detail:[NSString stringWithFormat:@"broken on %lu of %lu samples; first: %@", (unsigned long)[self paneViolations], (unsigned long)[self panelSamples], [self firstPaneViolation] ?: @"never"]];
}

// The reader's way to open a page: select its row (pinned at the Top, a
// thumbnail row After the Last Page).
- (void)openPageByItsRow:(SKAskWorkPage *)page {
    if (page == nil)
        page = [self lastWorkPage];
    if ([self reportedIntegerSetting:@"pagesPlacement"] == 1) {
        NSInteger row = [self thumbnailRowOfWorkPage:page];
        SKSTLog(@"STEP %@ open \"%@\" by selecting thumbnail row %ld", [self scn], [page title] ?: @"?", (long)row);
        if (row >= 0) {
            [[self thumbnailTable] scrollRowToVisible:row];
            [[self thumbnailTable] selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
        }
        return;
    }
    if ([[self leftPaneTabs] selectedSegment] != SKSTTabPages)
        [self selectLeftPaneTab:SKSTTabPages];
    NSInteger row = [self rowOfWorkPage:[self currentVersionOf:page] ?: page];
    SKSTLog(@"STEP %@ open \"%@\" by clicking pinned row %ld", [self scn], [page title] ?: @"?", (long)row);
    if (row >= 0)
        [self clickPagesRow:row];
}

+ (NSArray<SKSTStep> *)openNewestPageByRow {
    return @[[self action:@"open the page the reader's way: its row" run:^(SKAskSelfTest *t) { [t openPageByItsRow:nil]; }],
             [self wait:@"the page open" timeout:4.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t overlayIsShown]; }],
             [self sleep:0.5]];
}

#pragma mark Round 11: is a thumbnail really drawn?

// The window as the window server composited it (layers, vibrancy and all),
// through CGWindowListCreateImage looked up at run time (deprecated in newer
// SDKs, so not linked by name); nil when it is not there or returns nothing,
// and then the caller falls back to the window's own drawing.
- (NSBitmapImageRep *)windowServerImageOf:(NSWindow *)w {
    typedef CGImageRef (*SKSTWindowImageFunction)(CGRect, uint32_t, uint32_t, uint32_t);
    static SKSTWindowImageFunction function = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        function = (SKSTWindowImageFunction)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    });
    if (function == NULL || w == nil)
        return nil;
    // kCGWindowListOptionIncludingWindow = 1 << 3; kCGWindowImageBoundsIgnoreFraming = 1 << 0, kCGWindowImageBestResolution = 1 << 3
    CGImageRef image = function(CGRectNull, 1 << 3, (uint32_t)[w windowNumber], (1 << 0) | (1 << 3));
    if (image == NULL)
        return nil;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
    CGImageRelease(image);
    return rep;
}

// Colours at points in window top-left coordinates, from the window server's
// image if it can be had, else from the window's own drawing; `source` says which.
- (NSArray<NSString *> *)screenSamplesIn:(NSWindow *)w at:(NSArray<NSValue *> *)points source:(NSString **)source {
    NSBitmapImageRep *rep = [self windowServerImageOf:w];
    if (rep && [rep pixelsWide] > 0 && NSWidth([w frame]) > 0.0) {
        CGFloat scale = (CGFloat)[rep pixelsWide] / NSWidth([w frame]);
        NSMutableArray *samples = [NSMutableArray array];
        for (NSValue *value in points) {
            NSPoint p = [value pointValue];
            NSInteger x = (NSInteger)floor(p.x * scale), y = (NSInteger)floor(p.y * scale);
            NSColor *color = x >= 0 && y >= 0 && x < [rep pixelsWide] && y < [rep pixelsHigh] ? [[rep colorAtX:x y:y] colorUsingColorSpace:[NSColorSpace deviceRGBColorSpace]] : nil;
            [samples addObject:color ? [NSString stringWithFormat:@"%ld,%ld,%ld", (long)round(255.0 * [color redComponent]), (long)round(255.0 * [color greenComponent]), (long)round(255.0 * [color blueComponent])] : @"-"];
        }
        if (source)
            *source = [NSString stringWithFormat:@"window server image %ldx%ld", (long)[rep pixelsWide], (long)[rep pixelsHigh]];
        return samples;
    }
    if (source)
        *source = @"the window's own drawing (no window server image)";
    return w == [self window] ? [self paintSamplesAt:points] : nil;
}

static BOOL SKSTParseColour(NSString *sample, double rgb[3]) {
    NSArray *parts = [sample componentsSeparatedByString:@","];
    if ([parts count] != 3)
        return NO;
    for (NSUInteger c = 0; c < 3; c++)
        rgb[c] = [[parts objectAtIndex:c] doubleValue];
    return YES;
}

// Drawn: over 9 x 9 grids on the centred sheet and on the whole image view,
// the spread (max - min, any channel) is 12 or more; the mean and the
// background beside it are logged only (run 29: a drawn thumbnail's mean is
// within 1 or 2 of the ground, its spread 34 to 64; a blank one's spread 0).
- (BOOL)thumbnailInImageView:(NSImageView *)imageView isDrawn:(NSString **)description {
    NSWindow *w = [imageView window];
    if (imageView == nil || w == nil) {
        if (description)
            *description = imageView ? @"the image view is not in a window" : @"no image view";
        return NO;
    }
    NSRect r = [imageView convertRect:[imageView bounds] toView:nil];
    NSRect topLeft = NSMakeRect(NSMinX(r), NSHeight([w frame]) - NSMaxY(r), NSWidth(r), NSHeight(r));
    NSRect content = NSMakeRect(0.0, 0.0, NSWidth([w frame]), NSHeight([w frame]));
    NSRect visible = [imageView convertRect:[imageView visibleRect] toView:nil];
    if (NSContainsRect(NSInsetRect(content, -0.5, -0.5), topLeft) == NO || NSIsEmptyRect([imageView visibleRect]) || NSHeight(visible) < NSHeight(r) - 0.5) {
        if (description)
            *description = [NSString stringWithFormat:@"MEASUREMENT ERROR, not a verdict: the image view at %@ (window, top left) is not wholly in view (window %@, visible part %@): scroll it into view before sampling", NSStringFromRect(topLeft), NSStringFromSize(content.size), NSStringFromRect(visible)];
        return NO;
    }
    // the sheet itself: the image's size fitted and centred in the image view
    NSSize imageSize = [[imageView image] size];
    NSRect sheet = topLeft;
    if (imageSize.width > 0.0 && imageSize.height > 0.0) {
        CGFloat fit = MIN(NSWidth(topLeft) / imageSize.width, NSHeight(topLeft) / imageSize.height);
        NSSize shown = NSMakeSize(imageSize.width * fit, imageSize.height * fit);
        sheet = NSMakeRect(NSMidX(topLeft) - 0.5 * shown.width, NSMidY(topLeft) - 0.5 * shown.height, shown.width, shown.height);
    }
    // a 9 x 9 grid over the sheet and one over the whole image view (paper, ink, edge, ground)
    NSMutableArray *points = [NSMutableArray array];
    for (NSValue *area in @[[NSValue valueWithRect:sheet], [NSValue valueWithRect:topLeft]]) {
        NSRect a = [area rectValue];
        for (NSInteger i = 0; i < 9; i++) {
            for (NSInteger j = 0; j < 9; j++)
                [points addObject:[NSValue valueWithPoint:NSMakePoint(NSMinX(a) + NSWidth(a) * (0.05 + 0.1125 * i), NSMinY(a) + NSHeight(a) * (0.05 + 0.1125 * j))]];
        }
    }
    // beside it in the row: just right of the image view, near its top (the number sits at the bottom)
    [points addObject:[NSValue valueWithPoint:NSMakePoint(NSMaxX(topLeft) + 2.0, NSMinY(topLeft) + 10.0)]];
    NSString *source = nil;
    NSArray *samples = [self screenSamplesIn:w at:points source:&source];
    if ([samples count] != 163) {
        if (description)
            *description = [NSString stringWithFormat:@"no samples (%@)", source ?: @"-"];
        return NO;
    }
    double mean[3] = {0.0, 0.0, 0.0}, low[3] = {255.0, 255.0, 255.0}, high[3] = {0.0, 0.0, 0.0}, background[3] = {0.0, 0.0, 0.0}, rgb[3];
    NSUInteger counted = 0;
    for (NSUInteger k = 0; k < 162; k++) {
        if (SKSTParseColour([samples objectAtIndex:k], rgb) == NO)
            continue;
        for (NSUInteger c = 0; c < 3; c++) {
            mean[c] += rgb[c];
            low[c] = MIN(low[c], rgb[c]);
            high[c] = MAX(high[c], rgb[c]);
        }
        counted++;
    }
    BOOL haveBackground = SKSTParseColour([samples lastObject], background);
    double difference = 0.0, spread = 0.0;
    for (NSUInteger c = 0; c < 3 && counted > 0; c++) {
        mean[c] /= (double)counted;
        difference = MAX(difference, fabs(mean[c] - background[c]));
        spread = MAX(spread, high[c] - low[c]);
    }
    // run 29: the mean over a sheet centred in a wider view is within 1 or 2 of
    // the ground even when drawn; the spread tells (34 to 64 drawn, 0 blank)
    if (counted == 0) {
        if (description)
            *description = [NSString stringWithFormat:@"MEASUREMENT ERROR, not a verdict: no point of the thumbnail could be sampled (%@)", source];
        return NO;
    }
    BOOL drawn = spread >= 12.0;
    if (description)
        *description = [NSString stringWithFormat:@"sheet %@ in the image view %@ (window, top left): mean %.0f,%.0f,%.0f over %lu points, spread %.0f (12 needed; min %.0f,%.0f,%.0f max %.0f,%.0f,%.0f); background beside it %@ (%@), largest mean difference %.0f: %@; from %@", NSStringFromRect(sheet), NSStringFromRect(topLeft), mean[0], mean[1], mean[2], (unsigned long)counted, spread, low[0], low[1], low[2], high[0], high[1], high[2], [samples lastObject], haveBackground ? @"read" : @"not read", difference, drawn ? @"drawn" : @"BLANK", source];
    return drawn;
}

// One line about an image cell (the wrapper) and its image view: where the
// thumbnail can be lost between the cell and the screen.
- (void)logImageCell:(NSTableCellView *)cell what:(NSString *)what {
    NSImageView *imageView = [cell imageView];
    NSTableView *table = nil;
    NSMutableArray *chain = [NSMutableArray array];
    for (NSView *view = imageView; view; view = [view superview]) {
        [chain addObject:[NSString stringWithFormat:@"%@(alpha %.2f%@)", [view className], [view alphaValue], [view isHidden] ? @", HIDDEN" : @""]];
        if ([view isKindOfClass:[NSTableView class]]) {
            table = (NSTableView *)view;
            break;
        }
    }
    CALayer *layer = [imageView layer];
    NSMutableArray *subviews = [NSMutableArray array];
    for (NSView *subview in [cell subviews])
        [subviews addObject:[NSString stringWithFormat:@"%@ %@", [subview className], NSStringFromRect([subview frame])]];
    BOOL inside = imageView && [imageView isDescendantOf:cell];
    SKSTLog(@"THUMB %@ %@: cell %@ (%@) frame in the row %@, subviews [%@]; image view %@ in a window %d, hidden %d, frame in the window %@; chain to the table %@; layer %@; image %@ with %lu representation(s)%@",
            [self scn], what, [cell className] ?: @"nil", [cell identifier] ?: @"-", NSStringFromRect([cell frame]), [subviews componentsJoinedByString:@"; "],
            [imageView className] ?: @"nil", [imageView window] != nil, [imageView isHiddenOrHasHiddenAncestor], imageView ? NSStringFromRect([imageView convertRect:[imageView bounds] toView:nil]) : @"-",
            [chain componentsJoinedByString:@" < "],
            layer ? [NSString stringWithFormat:@"hidden %d opacity %.2f bounds %@", [layer isHidden], [layer opacity], NSStringFromRect(NSRectFromCGRect([layer bounds]))] : @"none",
            NSStringFromSize([[imageView image] size]), (unsigned long)[[[imageView image] representations] count],
            imageView == nil ? @"" : (inside ? @"" : @"; THE IMAGE VIEW IS NOT A DESCENDANT OF ITS CELL"));
    if (table == nil && imageView)
        SKSTLog(@"THUMB %@ %@: the image view's superview chain does not reach a table", [self scn], what);
}

// The hard check, with the diagnostic lines for the row and a document row.
- (void)checkThumbnailDrawnInCell:(NSTableCellView *)cell name:(NSString *)name what:(NSString *)what {
    [self logImageCell:cell what:what];
    NSString *description = nil;
    BOOL drawn = [self thumbnailInImageView:[cell imageView] isDrawn:&description];
    SKSTLog(@"THUMB %@ %@: %@", [self scn], what, description);
    [self check:drawn name:name detail:description];
}

- (void)logDocumentThumbnailForComparison {
    NSTableCellView *docCell = [self documentThumbnailCellAtRow:MAX([[self thumbnailTable] selectedRow], (NSInteger)0)];
    [self logImageCell:docCell what:@"document row (for comparison)"];
    NSString *description = nil;
    [self thumbnailInImageView:[docCell imageView] isDrawn:&description];
    SKSTLog(@"THUMB %@ document row (for comparison): %@", [self scn], description);
}

#pragma mark Round 11: a question replaces a running one in Pages Only; a list in use

static NSString * const SKSTSlowQuestion = @"SKTEST-PAGESLOW SKEXPECT-PAGESONLY Write me a page slowly.";
static NSString * const SKSTLighthouseQuestion = @"SKTEST-PAGESONLY SKEXPECT-PAGESONLY When was the lighthouse at Corran Point built?";

// The replay server's outcomes for a question tag, logged.
+ (NSArray<SKSTStep> *)serverOutcomesForTagOf:(NSString *(^)(SKAskSelfTest *t))tagBlock what:(NSString *)what {
    return @[
        [self action:[@"ask the replay server about " stringByAppendingString:what] run:^(SKAskSelfTest *t) {
            [t setSavedAskTag:[t lastAskTag]];
            [t setLastAskTag:tagBlock(t)];
            [t setServerCount:-1];
            [t setServerOutcomes:nil];
            [t queryServerCount];
        }],
        [self wait:@"request count" timeout:6.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t countInFlight] == NO && [t serverCount] != -1; }],
        [self action:[@"what the replay server saw for " stringByAppendingString:what] run:^(SKAskSelfTest *t) {
            SKSTLog(@"REPLACE %@ %@ (%@): %ld request(s), outcomes [%@]", [t scn], what, [t lastAskTag], (long)[t serverCount], [[t serverOutcomes] componentsJoinedByString:@" | "]);
            BOOL cancelled = NO;
            for (NSString *outcome in [t serverOutcomes] ?: @[]) {
                if (SKSTContains(outcome, @"went away"))
                    cancelled = YES;
            }
            if (cancelled == NO)
                SKSTLog(@"INFO %@ the replay server saw no closed connection for %@ (it may have been cancelled before the server wrote again)", [t scn], what);
            [t setLastAskTag:[t savedAskTag]];
        }]];
}

// One pass: a slow question, then a second asked while it runs (Return or the control).
+ (NSArray<SKSTStep> *)replacePass:(NSString *)pass withControl:(BOOL)withControl {
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObject:[self action:[@"a slow question, " stringByAppendingString:pass] run:^(SKAskSelfTest *t) {
        [t setPagesBeforeAsk:[[t sessionWorkPages] count]];
        [t setWatchPanel:YES];
        [t setVisibleLabels:[NSMutableArray array]];
        [t startQuietBarWatch];
        [t startNothingOpensWatch];
        [t startPanelWatch];
        [t setErrorWords:@"cancel"];
        [t askWithButton:SKSTSlowQuestion];
        [t setFirstQuestionTag:[t lastAskTag]];
    }]];
    [steps addObject:[self wait:@"the slow answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[self sleep:1.5]];
    [steps addObject:[self action:[@"a second question while it runs, " stringByAppendingString:pass] run:^(SKAskSelfTest *t) {
        SKSTLog(@"REPLACE %@ asking the second question by %@ while the first runs (busy %d, control %@)", [t scn], withControl ? @"the control" : @"Return", [t isBusy], [t askControlDescription]);
        if (withControl)
            [t askWithControl:SKSTLighthouseQuestion];
        else
            [t askWithButton:SKSTLighthouseQuestion];
    }]];
    [steps addObject:[self wait:@"the second question finished" timeout:25.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[self wait:@"its page Ready in the list" timeout:40.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t allWorkPagesSettled] && [[t sessionWorkPages] count] > [t pagesBeforeAsk]; }]];
    [steps addObject:[self sleep:1.0]];
    [steps addObject:[self action:[@"one page, the second question's; the bar quiet; " stringByAppendingString:pass] run:^(SKAskSelfTest *t) {
        [t endStreamPhase];
        [t stopPanelWatch];
        [t checkNothingOpened:[@"replace-" stringByAppendingString:pass] page:[t lastWorkPage]];
        [t selectLeftPaneTab:SKSTTabPages];
        [[t pinnedSection] layoutSubtreeIfNeeded];
        NSArray *pages = [t sessionWorkPages];
        NSUInteger made = [pages count] > [t pagesBeforeAsk] ? [pages count] - [t pagesBeforeAsk] : 0;
        SKAskWorkPage *newest = [pages lastObject];
        BOOL slowSeen = NO;
        for (SKAskWorkPage *page in pages) {
            if (SKSTContains([page title], @"slow page"))
                slowSeen = YES;
        }
        SKSTLog(@"REPLACE %@ %@: %lu page(s) made (%@); overlay %d displaying %@; quiet bar broken on %lu sample(s) (first: %@); error text on the label %lu, tool tips %lu/%lu", [t scn], pass, (unsigned long)made, [t describeWorkPages], [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil", (unsigned long)[t quietViolations], [t firstQuietViolation] ?: @"never", (unsigned long)[t labelErrorSamples], (unsigned long)[t toolTipSamples], (unsigned long)[t hiddenToolTipSamples]);
        [t check:made == 1 && SKSTContains([newest content], @"Corran Point") && slowSeen == NO name:[@"pages-only-second-question-replaces-first-" stringByAppendingString:pass] detail:[NSString stringWithFormat:@"%lu page(s) made; newest \"%@\"; a slow page among them %d", (unsigned long)made, [newest title] ?: @"nil", slowSeen]];
        // round 11: nothing opens; the one page Ready, with its row in the list
        [t check:[t overlayIsShown] == NO && [newest state] == SKAskWorkPageStateReady && [t rowOfWorkPage:newest] >= 0 && [t pagesRowCount] == (NSInteger)[pages count] name:[@"pages-only-second-page-ready-in-list-nothing-open-" stringByAppendingString:pass] detail:[NSString stringWithFormat:@"overlay %d displaying %@; newest %@ at row %ld; %ld rows for %lu pages", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil", [t describePage:newest], (long)[t rowOfWorkPage:newest], (long)[t pagesRowCount], (unsigned long)[pages count]]];
        [t check:[t quietViolations] == 0 && [t labelErrorSamples] == 0 && [t toolTipSamples] == 0 && [t hiddenToolTipSamples] == 0 name:[@"pages-only-replacing-keeps-bar-quiet-" stringByAppendingString:pass] detail:[NSString stringWithFormat:@"quiet bar broken on %lu sample(s) (first: %@); error text %lu; tool tips %lu/%lu", (unsigned long)[t quietViolations], [t firstQuietViolation] ?: @"never", (unsigned long)[t labelErrorSamples], (unsigned long)[t toolTipSamples], (unsigned long)[t hiddenToolTipSamples]]];
        [t setErrorWords:nil];
    }]];
    [steps addObjectsFromArray:[self serverOutcomesForTagOf:^NSString *(SKAskSelfTest *t) { return [t firstQuestionTag]; } what:[@"the first (slow) question, " stringByAppendingString:pass]]];
    return steps;
}

- (void)buildPagesOnlyReplaceScenarios {
    NSMutableArray *steps;

    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObjectsFromArray:[SKAskSelfTest replacePass:@"return" withControl:NO]];
    [steps addObject:[SKAskSelfTest action:@"New Conversation for the second pass" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t newConversationSkippingIfMissing:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObjectsFromArray:[SKAskSelfTest replacePass:@"control" withControl:YES]];
    [steps addObject:[SKAskSelfTest action:@"Pages Only off: the transcript" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t setPagesOnly:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"what the transcript says of the first question" run:^(SKAskSelfTest *t) {
        SKSTLog(@"REPLACE %@ transcript after Pages Only off: %@", [t scn], SKSTTail([[t answerTextView] string] ?: @"", 400));
    }]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-ask-replaces" timeout:90.0 steps:steps];

    // leaving and entering Pages Only while a question runs
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest pagesOnlyStart]];
    [steps addObject:[SKAskSelfTest action:@"a slow question in Pages Only" run:^(SKAskSelfTest *t) { [t askWithButton:SKSTSlowQuestion]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"quiet; leave Pages Only" run:^(SKAskSelfTest *t) {
        SKSTLog(@"MIDWAY %@ in Pages Only while it runs: label %@, control tag %ld", [t scn], [t statusLabelText] ?: @"hidden", (long)[t askButtonSegmentTag]);
        [t check:[t statusLabelText] == nil && [t askButtonSegmentTag] == 0 name:@"pages-only-midway-quiet" detail:[NSString stringWithFormat:@"label %@, control tag %ld", [t statusLabelText] ?: @"hidden", (long)[t askButtonSegmentTag]]];
        // the panel appears and goes as the mode changes under a running question: on purpose here
        [t endStreamPhase];
        [t setPagesOnly:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.4]];
    [steps addObject:[SKAskSelfTest action:@"status and Stop at once; enter Pages Only again" run:^(SKAskSelfTest *t) {
        SKSTLog(@"MIDWAY %@ after leaving Pages Only: label %@, control tag %ld, busy %d", [t scn], [t statusLabelText] ?: @"hidden", (long)[t askButtonSegmentTag], [t isBusy]);
        [t check:[t isBusy] == NO || ([[t statusLabelText] length] > 0 && [t askButtonSegmentTag] == 1) name:@"pages-only-midway-leaving-shows-status-and-stop" detail:[NSString stringWithFormat:@"busy %d; label %@, control tag %ld", [t isBusy], [t statusLabelText] ?: @"hidden", (long)[t askButtonSegmentTag]]];
        [t setPagesOnly:YES];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.4]];
    [steps addObject:[SKAskSelfTest action:@"quiet again at once" run:^(SKAskSelfTest *t) {
        SKSTLog(@"MIDWAY %@ after entering Pages Only: label %@, control tag %ld, busy %d", [t scn], [t statusLabelText] ?: @"hidden", (long)[t askButtonSegmentTag], [t isBusy]);
        [t check:[t statusLabelText] == nil && [t askButtonSegmentTag] == 0 name:@"pages-only-midway-entering-quiets-bar" detail:[NSString stringWithFormat:@"busy %d; label %@, control tag %ld", [t isBusy], [t statusLabelText] ?: @"hidden", (long)[t askButtonSegmentTag]]];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"the slow page finished" timeout:15.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t answerFinished] && [t allWorkPagesSettled]; }]];
    [steps addObject:[SKAskSelfTest pagesOnlyEnd]];
    [self addScenario:@"pages-only-mode-midway" timeout:40.0 steps:steps];
}

// Every visible pinned row's thumbnail drawn (THUMB lines for each).
- (void)checkPinnedThumbnailsDrawn:(NSString *)moment {
    NSTableView *pages = [self pagesTableView];
    for (NSInteger row = 0; row < [pages numberOfRows] && row < 4; row++)
        [self checkThumbnailDrawnInCell:[self pagesCellAtRow:row] name:[NSString stringWithFormat:@"pinned-thumbnail-drawn-used-%@-row%ld", moment, (long)row + 1] what:[NSString stringWithFormat:@"pinned row %ld [%@]", (long)row + 1, moment]];
}

- (void)checkAfterThumbnailsDrawn:(NSString *)moment {
    NSInteger pages = [self documentPageCount];
    for (NSInteger i = 0; i < 2; i++)
        [self checkThumbnailDrawnInCell:[self thumbnailCellAtRow:pages + i column:@"image"] name:[NSString stringWithFormat:@"after-thumbnail-drawn-used-%@-%ld", moment, (long)i + 1] what:[NSString stringWithFormat:@"After the Last Page row %ld [%@]", (long)(pages + i + 1), moment]];
}

- (void)logThumbnailRowViews:(NSString *)moment {
    __block NSUInteger rowViews = 0;
    [[self thumbnailTable] enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *rowView, NSInteger row) { rowViews++; }];
    SKSTLog(@"USED %@ [%@] thumbnail table: %ld rows, %lu row view(s) in use; its reuse queue is private (not read)", [self scn], moment, (long)[[self thumbnailTable] numberOfRows], (unsigned long)rowViews);
}

// Wheel the thumbnail list to the end and back, `times` times (real wheel events).
+ (NSArray<SKSTStep> *)wheelThumbnailsDownAndUp:(NSUInteger)times {
    NSMutableArray *steps = [NSMutableArray array];
    for (NSUInteger i = 0; i < times; i++) {
        [steps addObject:[self action:@"wheel the thumbnails down" run:^(SKAskSelfTest *t) { [t wheelOver:[t thumbnailTable] lines:-12 times:60 what:@"the thumbnail list, down"]; }]];
        [steps addObject:[self sleep:0.4]];
        [steps addObject:[self action:@"wheel the thumbnails up" run:^(SKAskSelfTest *t) { [t wheelOver:[t thumbnailTable] lines:12 times:60 what:@"the thumbnail list, up"]; }]];
        [steps addObject:[self sleep:0.4]];
    }
    return steps;
}

- (void)buildPagesUsedListScenario {
    NSMutableArray *steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObject:[SKAskSelfTest action:@"no pages; the thumbnails tab; use the list" run:^(SKAskSelfTest *t) {
        [t setPagesOnly:NO];
        [t setPagesPlacementArgument:0];
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
        [t selectLeftPaneTab:SKSTTabThumbnails];
        [t logThumbnailRowViews:@"before use"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObjectsFromArray:[SKAskSelfTest wheelThumbnailsDownAndUp:2]];
    [steps addObject:[SKAskSelfTest action:@"tabs away and back" run:^(SKAskSelfTest *t) { [t selectLeftPaneTab:SKSTTabOutline]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"thumbnails; another thumbnail size" run:^(SKAskSelfTest *t) {
        [t selectLeftPaneTab:SKSTTabThumbnails];
        CGFloat now = [[NSUserDefaults standardUserDefaults] floatForKey:@"SKThumbnailSize"];
        [t setThumbnailSizeArgument:now > 100.0 ? now - 48.0 : now + 48.0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the size back" run:^(SKAskSelfTest *t) { [t setThumbnailSizeArgument:-1.0]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"the list after use" run:^(SKAskSelfTest *t) { [t logThumbnailRowViews:@"after use"]; }]];
    // two pages at the Top, the pages tab
    [steps addObjectsFromArray:[SKAskSelfTest askTwoPagesAfter:@"used"]];
    [steps addObject:[SKAskSelfTest action:@"the pages tab" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t selectLeftPaneTab:SKSTTabPages];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"pinned rows drawn at once" run:^(SKAskSelfTest *t) { [t checkPinnedThumbnailsDrawn:@"at-once"]; [t logDocumentThumbnailForComparison]; }]];
    [steps addObject:[SKAskSelfTest sleep:2.0]];
    [steps addObject:[SKAskSelfTest action:@"pinned rows drawn 2 s later" run:^(SKAskSelfTest *t) { [t checkPinnedThumbnailsDrawn:@"later"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"pages-used-pinned"]];
    [steps addObjectsFromArray:[SKAskSelfTest wheelThumbnailsDownAndUp:1]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"pinned rows drawn after the thumbnails scrolled" run:^(SKAskSelfTest *t) { [t checkPinnedThumbnailsDrawn:@"after-scroll"]; [t selectLeftPaneTab:SKSTTabThumbnails]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"pages-used-pinned-after-scroll"]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"back to the pages tab" run:^(SKAskSelfTest *t) { [t selectLeftPaneTab:SKSTTabPages]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"pinned rows drawn after the return" run:^(SKAskSelfTest *t) { [t checkPinnedThumbnailsDrawn:@"after-return"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"pages-used-pinned-after-return"]];
    // After the Last Page
    [steps addObject:[SKAskSelfTest action:@"After the Last Page; the end of the list" run:^(SKAskSelfTest *t) {
        [t setPagesPlacementArgument:1];
        [[t thumbnailTable] scrollRowToVisible:[[t thumbnailTable] numberOfRows] - 1];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"Claude's rows drawn at the end" run:^(SKAskSelfTest *t) { [t checkAfterThumbnailsDrawn:@"first"]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [[t thumbnailTable] enclosingScrollView]; } name:@"pages-used-after"]];
    for (NSUInteger i = 1; i <= 3; i++) {
        NSString *round = [NSString stringWithFormat:@"round%lu", (unsigned long)i];
        [steps addObject:[SKAskSelfTest action:@"scroll away" run:^(SKAskSelfTest *t) { [t wheelOver:[t thumbnailTable] lines:12 times:80 what:@"the thumbnail list, to the top"]; }]];
        [steps addObject:[SKAskSelfTest sleep:0.4]];
        [steps addObject:[SKAskSelfTest action:@"and back to the end" run:^(SKAskSelfTest *t) { [t wheelOver:[t thumbnailTable] lines:-12 times:80 what:@"the thumbnail list, to the end"]; }]];
        [steps addObject:[SKAskSelfTest sleep:0.4]];
        [steps addObject:[SKAskSelfTest action:@"the end of the list, wholly" run:^(SKAskSelfTest *t) { [[t thumbnailTable] scrollRowToVisible:[[t thumbnailTable] numberOfRows] - 1]; }]];
        [steps addObject:[SKAskSelfTest sleep:0.6]];
        [steps addObject:[SKAskSelfTest action:@"still drawn" run:^(SKAskSelfTest *t) { [t checkAfterThumbnailsDrawn:round]; }]];
    }
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [[t thumbnailTable] enclosingScrollView]; } name:@"pages-used-after-scrolled"]];
    // as in the reader's screenshot: Claude's row selected, the window key (as far as the runner allows)
    [steps addObject:[SKAskSelfTest action:@"key window; select Claude's first row" run:^(SKAskSelfTest *t) {
        [NSApp activateIgnoringOtherApps:YES];
        [[t window] makeKeyAndOrderFront:nil];
        NSInteger row = [t documentPageCount];
        [[t thumbnailTable] scrollRowToVisible:row + 1];
        [[t thumbnailTable] selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"drawn while selected" run:^(SKAskSelfTest *t) {
        SKSTLog(@"USED %@ selected row %ld; window key %d, app active %d; overlay %d", [t scn], (long)[[t thumbnailTable] selectedRow], [[t window] isKeyWindow], [NSApp isActive], [t overlayIsShown]);
        [t checkAfterThumbnailsDrawn:@"selected"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [[t thumbnailTable] enclosingScrollView]; } name:@"pages-used-after-selected"]];
    [steps addObject:[SKAskSelfTest action:@"put the page away" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
    }]];
    // dark, and the window as key as the runner allows
    [steps addObject:[SKAskSelfTest action:@"At the Top, the pages tab, dark, key" run:^(SKAskSelfTest *t) {
        [t setPagesPlacementArgument:0];
        [t selectLeftPaneTab:SKSTTabPages];
        if ([t setDarkAppearance:YES] == NO)
            SKSTLog(@"INFO %@ no dark appearance before macOS 10.14", [t scn]);
        [NSApp activateIgnoringOtherApps:YES];
        [[t window] makeKeyAndOrderFront:nil];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"pinned rows drawn in dark" run:^(SKAskSelfTest *t) {
        SKSTLog(@"USED %@ dark: window key %d, app active %d", [t scn], [[t window] isKeyWindow], [NSApp isActive]);
        [t checkPinnedThumbnailsDrawn:@"dark-key"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t leftPaneListArea]; } name:@"pages-used-pinned-dark"]];
    [steps addObject:[SKAskSelfTest action:@"light again; clean up" run:^(SKAskSelfTest *t) {
        [t setDarkAppearance:NO];
        [t newConversationSkippingIfMissing:NO];
        [t setPagesPlacementArgument:-1];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [self addScenario:@"pages-used-list" timeout:110.0 steps:steps];
}

#pragma mark Round 5: twin bars, flush pane, combined tab

static void SKSTCollectViews(NSView *root, Class aClass, NSMutableArray *result) {
    if (root == nil || aClass == Nil)
        return;
    if ([root isKindOfClass:aClass])
        [result addObject:root];
    for (NSView *subview in [root subviews])
        SKSTCollectViews(subview, aClass, result);
}

static NSString *SKSTFrameString(NSRect r) {
    return [NSString stringWithFormat:@"%.1f,%.1f %.1fx%.1f", NSMinX(r), NSMinY(r), NSWidth(r), NSHeight(r)];
}

- (id)findController {
    @try {
        return [[self windowController] valueForKey:@"findController"];
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ valueForKey:findController raised %@", [self scn], SKSTOneLine([exception description], 200));
        return nil;
    }
}

- (NSView *)findControllerOutlet:(NSString *)name {
    @try {
        id view = [[self findController] valueForKey:name];
        return [view isKindOfClass:[NSView class]] ? view : nil;
    }
    @catch (id exception) {
        return nil;
    }
}

// The Find bar's strip: the SKTopBarView in the Find controller's view.
- (NSView *)findStrip {
    NSViewController *controller = [self findController];
    NSView *root = [controller isKindOfClass:[NSViewController class]] && [controller isViewLoaded] ? [controller view] : nil;
    NSMutableArray *bars = [NSMutableArray array];
    SKSTCollectViews(root, NSClassFromString(@"SKTopBarView"), bars);
    return [bars firstObject];
}

// The left pane's top bar: a shown SKTopBarView left of the PDF area.
- (NSView *)leftPaneTopBar {
    // the top bar that holds the tabs (and the find pane's alternate button)
    Class barClass = NSClassFromString(@"SKTopBarView");
    for (NSView *v = [[self leftPaneTabs] superview]; v && barClass; v = [v superview]) {
        if ([v isKindOfClass:barClass])
            return v;
    }
    NSMutableArray *bars = [NSMutableArray array];
    SKSTCollectViews([self windowRootView], NSClassFromString(@"SKTopBarView"), bars);
    NSRect pdf = [self windowRectOfView:[self pdfView]];
    NSView *best = nil;
    for (NSView *bar in bars) {
        NSRect r = [self windowRectOfView:bar];
        if ([self viewIsShown:bar] == NO || SKSTIsNaN(NSMinX(pdf)) || NSMaxX(r) > NSMinX(pdf) + 1.0)
            continue;
        if (best == nil || NSMinY(r) < NSMinY([self windowRectOfView:best]))
            best = bar;
    }
    return best;
}

// The Claude's-pages segment exists: the tabs have three segments, or the
// left side controller says it shows it.
- (BOOL)askPagesSegmentShown {
    if ([[self leftPaneTabs] segmentCount] == 3)
        return YES;
    @try {
        return [[[[self windowController] valueForKey:@"leftSideController"] valueForKey:@"showsAskPagesSegment"] boolValue];
    }
    @catch (id exception) {
        return NO;
    }
}

// The tabs: the left side controller's `button` (its top bar also holds
// `alternateButton`, the find pane's two-segment control).
- (NSSegmentedControl *)leftPaneTabs {
    @try {
        id button = [[[self windowController] valueForKey:@"leftSideController"] valueForKey:@"button"];
        return [button isKindOfClass:[NSSegmentedControl class]] ? button : nil;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ leftSideController.button raised %@", [self scn], SKSTOneLine([exception description], 200));
        return nil;
    }
}

- (NSString *)leftPaneTabsDescription {
    NSSegmentedControl *tabs = [self leftPaneTabs];
    if (tabs == nil)
        return @"no segmented control in the left pane's top bar";
    id shows = nil;
    @try {
        shows = [[[self windowController] valueForKey:@"leftSideController"] valueForKey:@"showsAskPagesSegment"];
    }
    @catch (id exception) {
    }
    return [NSString stringWithFormat:@"%ld segment(s), selected %ld, showsAskPagesSegment %@; %@", (long)[tabs segmentCount], (long)[tabs selectedSegment], shows ?: @"?", [self leftPaneStateDescription]];
}

// The document's thumbnail table in the left pane (not Claude's pinned table).
- (NSTableView *)thumbnailTable {
    NSView *identified = [self windowViewWithIdentifier:@"SKThumbnailTable"];
    if ([identified isKindOfClass:[NSTableView class]] && [self viewIsShown:identified])
        return (NSTableView *)identified;
    NSMutableArray *tables = [NSMutableArray array];
    SKSTCollectViews([self windowRootView], [NSTableView class], tables);
    NSTableView *pages = [self pagesTableView];
    NSRect pdf = [self windowRectOfView:[self pdfView]];
    NSTableView *best = nil;
    for (NSTableView *table in tables) {
        NSRect r = [self windowRectOfView:table];
        if (table == pages || [self viewIsShown:table] == NO || SKSTIsNaN(NSMinX(pdf)) || NSMinX(r) >= NSMinX(pdf))
            continue;
        if (best == nil || [table numberOfRows] > [best numberOfRows])
            best = table;
    }
    return best;
}

// The frames of a bar's controls, window coordinates, origin top left.
- (NSDictionary<NSString *, NSValue *> *)findBarFrames {
    NSMutableDictionary *frames = [NSMutableDictionary dictionary];
    NSDictionary *views = @{@"strip": SKSTOrNull([self findStrip]), @"field": SKSTOrNull([self findControllerOutlet:@"findField"]),
                            @"control": SKSTOrNull([self findControllerOutlet:@"navigationButton"]), @"done": SKSTOrNull([self findControllerOutlet:@"doneButton"]),
                            @"message": SKSTOrNull([self findControllerOutlet:@"messageField"])};
    for (NSString *name in views) {
        id view = [views objectForKey:name];
        if (view != [NSNull null] && [view window] == [self window])
            [frames setObject:[NSValue valueWithRect:[self windowRectOfView:view]] forKey:name];
    }
    NSView *message = [self findControllerOutlet:@"messageField"];
    [frames setObject:[NSValue valueWithRect:NSMakeRect([message isHiddenOrHasHiddenAncestor] ? 0.0 : 1.0, 0.0, 0.0, 0.0)] forKey:@"messageShown"];
    return frames;
}

- (NSDictionary<NSString *, NSValue *> *)askBarFrames {
    NSMutableDictionary *frames = [NSMutableDictionary dictionary];
    NSDictionary *views = @{@"strip": SKSTOrNull([self barSubview:SKSTStripID]), @"field": SKSTOrNull([self barSubview:SKSTFieldID]),
                            @"control": SKSTOrNull([self barSubview:SKSTAskID]), @"done": SKSTOrNull([self barSubview:SKSTDoneID]),
                            @"message": SKSTOrNull([self barSubview:SKSTStatusLabelID])};
    for (NSString *name in views) {
        id view = [views objectForKey:name];
        if (view != [NSNull null] && [view window] == [self window])
            [frames setObject:[NSValue valueWithRect:[self windowRectOfView:view]] forKey:name];
    }
    NSView *status = [self barSubview:SKSTStatusLabelID];
    [frames setObject:[NSValue valueWithRect:NSMakeRect(status && [status isHiddenOrHasHiddenAncestor] == NO && NSWidth([status frame]) > 0.5 ? 1.0 : 0.0, 0.0, 0.0, 0.0)] forKey:@"messageShown"];
    return frames;
}

- (NSString *)describeBarFrames:(NSDictionary<NSString *, NSValue *> *)frames {
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *name in @[@"strip", @"field", @"control", @"done", @"message"]) {
        NSValue *value = [frames objectForKey:name];
        [items addObject:[NSString stringWithFormat:@"%@ %@", name, value ? SKSTFrameString([value rectValue]) : @"MISSING"]];
    }
    [items addObject:[NSString stringWithFormat:@"message shown %d", NSMinX([[frames objectForKey:@"messageShown"] rectValue]) > 0.5]];
    return [items componentsJoinedByString:@"; "];
}

// The Ask strip is the Find strip's twin: same strip, same heights and
// vertical positions, same right-hand edges for Done and the control, and
// the same field left edge when neither shows its message.
- (void)checkTwinOfFindFrames:(NSDictionary<NSString *, NSValue *> *)find askFrames:(NSDictionary<NSString *, NSValue *> *)ask {
    SKSTLog(@"TWIN %@ find: %@", [self scn], [self describeBarFrames:find]);
    SKSTLog(@"TWIN %@ ask:  %@", [self scn], [self describeBarFrames:ask]);
    for (NSString *name in @[@"strip", @"field", @"control", @"done"]) {
        NSValue *f = [find objectForKey:name], *a = [ask objectForKey:name];
        if (f == nil || a == nil) {
            [self fail:[NSString stringWithFormat:@"twin-%@", name] detail:[NSString stringWithFormat:@"%@ missing in the %@ bar", name, f == nil ? @"Find" : @"Ask"]];
            continue;
        }
        NSRect fr = [f rectValue], ar = [a rectValue];
        BOOL same = fabs(NSMinY(fr) - NSMinY(ar)) <= 0.5 && fabs(NSHeight(fr) - NSHeight(ar)) <= 0.5;
        if ([name isEqualToString:@"strip"])
            same = same && fabs(NSMinX(fr) - NSMinX(ar)) <= 0.5 && fabs(NSWidth(fr) - NSWidth(ar)) <= 0.5;
        else if ([name isEqualToString:@"done"])
            same = same && fabs(NSMaxX(fr) - NSMaxX(ar)) <= 0.5;
        else if ([name isEqualToString:@"control"]) {
            // the one-segment control is sized to be as wide as Find's two-segment one
            SKSTLog(@"TWIN %@ control: Find %@, Ask %@; width difference %.1f, right edge difference %.1f", [self scn], SKSTFrameString(fr), SKSTFrameString(ar), NSWidth(ar) - NSWidth(fr), NSMaxX(ar) - NSMaxX(fr));
            same = same && fabs(NSMaxX(fr) - NSMaxX(ar)) <= 0.5 && fabs(NSWidth(fr) - NSWidth(ar)) <= 0.5;
        }
        else if ([name isEqualToString:@"field"]) {
            BOOL messages = NSMinX([[find objectForKey:@"messageShown"] rectValue]) > 0.5 || NSMinX([[ask objectForKey:@"messageShown"] rectValue]) > 0.5;
            if (messages == NO)
                same = same && fabs(NSMinX(fr) - NSMinX(ar)) <= 0.5;
        }
        [self check:same name:[NSString stringWithFormat:@"twin-%@", name] detail:[NSString stringWithFormat:@"Find %@, Ask %@", SKSTFrameString(fr), SKSTFrameString(ar)]];
    }
    // the strip is loaded from FindBar.xib: a silent fallback strip would have no Find Done button
    NSView *findDone = [self findControllerOutlet:@"doneButton"], *askDone = [self barSubview:SKSTDoneID];
    NSString *findDoneTitle = [findDone isKindOfClass:[NSButton class]] ? [(NSButton *)findDone title] : nil;
    NSString *askDoneTitle = [askDone isKindOfClass:[NSButton class]] ? [(NSButton *)askDone title] : nil;
    [self check:askDoneTitle && [askDoneTitle isEqualToString:findDoneTitle] && [self askButton] != nil && [[askDone className] isEqualToString:[findDone className]] name:@"ask-strip-from-find-nib" detail:[NSString stringWithFormat:@"Done: Find %@ \"%@\", Ask %@ \"%@\"; ask control %@", [findDone className] ?: @"-", findDoneTitle ?: @"-", [askDone className] ?: @"-", askDoneTitle ?: @"-", [[self askButton] className] ?: @"MISSING"]];
    // round 10: both empty fields say "Inquire"
    NSView *field = [self barSubview:SKSTFieldID];
    NSString *placeholder = [field isKindOfClass:[NSTextField class]] ? [(NSTextField *)field placeholderString] : nil;
    NSString *findPlaceholder = [self findPlaceholder];
    [self check:[placeholder isEqualToString:@"Inquire"] name:@"ask-field-placeholder" detail:[NSString stringWithFormat:@"\"%@\"", placeholder ?: @"(none)"]];
    [self check:[findPlaceholder isEqualToString:@"Inquire"] name:@"find-field-placeholder" detail:[NSString stringWithFormat:@"\"%@\"", findPlaceholder ?: @"(none)"]];
}

#pragma mark Round 10: the bars' icons

- (NSString *)findPlaceholder {
    NSView *field = [self findControllerOutlet:@"findField"];
    return [field isKindOfClass:[NSTextField class]] ? [(NSTextField *)field placeholderString] : nil;
}

// The left end of a bar's field (icon, menu arrow, the start of the
// placeholder) drawn by the view itself at 2x, whatever the screen's scale.
- (void)snapshotLeftEndOfField:(NSView *)field name:(NSString *)name {
    NSView *strip = [field superview];
    if (field == nil || strip == nil) {
        SKSTLog(@"WARN %@ no field for the %@ snapshot", [self scn], name);
        return;
    }
    NSRect r = [strip convertRect:[field frame] fromView:[field superview]];
    r = NSInsetRect(NSMakeRect(NSMinX(r), NSMinY(r), MIN(NSWidth(r), 110.0), NSHeight(r)), -6.0, -4.0);
    r = NSIntersectionRect(r, [strip bounds]);
    NSInteger w = (NSInteger)ceil(2.0 * NSWidth(r)), h = (NSInteger)ceil(2.0 * NSHeight(r));
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    if (rep == nil || w < 2 || h < 2)
        return;
    [rep setSize:r.size];
    [strip cacheDisplayInRect:r toBitmapImageRep:rep];
    SKSTLog(@"ICON %@ %@: the field's left end %@ in the strip, drawn at 2x (%ldx%ld px); placeholder \"%@\"", [self scn], name, NSStringFromRect(r), (long)w, (long)h, [field isKindOfClass:[NSTextField class]] ? [(NSTextField *)field placeholderString] ?: @"" : @"-");
    [self writePNGSnapshotRep:rep name:name];
}

static NSImage *SKSTSearchIcon(NSView *field) {
    id cell = [field isKindOfClass:[NSSearchField class]] ? [(NSSearchField *)field cell] : nil;
    return [cell isKindOfClass:[NSSearchFieldCell class]] ? [[(NSSearchFieldCell *)cell searchButtonCell] image] : nil;
}

// The icon drawn at `scale` pixels per point, with `pad` points around it,
// on white (a template in near-black) or on dark grey (in near-white).
static NSBitmapImageRep *SKSTIconBitmap(NSImage *image, CGFloat scale, BOOL dark, CGFloat pad) {
    NSSize size = [image size];
    if (image == nil || size.width < 1.0 || size.height < 1.0 || size.width > 64.0 || size.height > 64.0)
        return nil;
    NSSize points = NSMakeSize(ceil(size.width) + 2.0 * pad, ceil(size.height) + 2.0 * pad);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)(scale * points.width) pixelsHigh:(NSInteger)(scale * points.height) bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    if (rep == nil)
        return nil;
    [rep setSize:points];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:rep]];
    [(dark ? [NSColor colorWithCalibratedWhite:0.12 alpha:1.0] : [NSColor whiteColor]) setFill];
    NSRectFill(NSMakeRect(0.0, 0.0, points.width, points.height));
    NSRect target = NSMakeRect(pad, pad, size.width, size.height);
    if ([image isTemplate]) {
        NSImage *tinted = [[NSImage alloc] initWithSize:size];
        [tinted lockFocus];
        [image drawInRect:NSMakeRect(0.0, 0.0, size.width, size.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [[NSColor colorWithCalibratedWhite:(dark ? 0.9 : 0.1) alpha:1.0] set];
        NSRectFillUsingOperation(NSMakeRect(0.0, 0.0, size.width, size.height), NSCompositingOperationSourceAtop);
        [tinted unlockFocus];
        [tinted drawInRect:target fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    }
    else {
        [image drawInRect:target fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    }
    [[NSGraphicsContext currentContext] flushGraphics];
    [NSGraphicsContext restoreGraphicsState];
    return rep;
}

- (NSString *)describeIcon:(NSImage *)image {
    if (image == nil)
        return @"no image";
    return [NSString stringWithFormat:@"%.1fx%.1f pt, template=%d, description \"%@\", %lu representation(s)", [image size].width, [image size].height, [image isTemplate], [image accessibilityDescription] ?: @"", (unsigned long)[[image representations] count]];
}

// The Ask icon is the glass with a question mark: "Ask options", a template,
// the Find glass's size; the Find glass is not "Ask options".
- (void)checkAskIcon:(NSString *)moment {
    NSImage *ask = SKSTSearchIcon([self barSubview:SKSTFieldID]);
    NSImage *find = [self findIcon] ?: SKSTSearchIcon([self findControllerOutlet:@"findField"]);
    SKSTLog(@"ICON %@ [%@] Ask: %@; Find: %@", [self scn], moment, [self describeIcon:ask], [self describeIcon:find]);
    [self check:[[ask accessibilityDescription] isEqualToString:@"Ask options"] && [ask isTemplate] name:[@"ask-icon-is-question-glass-" stringByAppendingString:moment] detail:[self describeIcon:ask]];
    if (find) {
        [self check:NSEqualSizes([ask size], [find size]) name:[@"ask-icon-same-size-as-find-" stringByAppendingString:moment] detail:[NSString stringWithFormat:@"Ask %@, Find %@", NSStringFromSize([ask size]), NSStringFromSize([find size])]];
        [self check:[[find accessibilityDescription] isEqualToString:@"Ask options"] == NO name:[@"find-icon-plain-glass-" stringByAppendingString:moment] detail:[self describeIcon:find]];
    }
}

// One sheet: Find 1x, Find 2x, Ask 1x, Ask 2x, each enlarged eight times
// pixel for pixel; a white row, then a dark row.
- (void)snapshotIconSheet:(NSString *)name {
    NSImage *find = [self findIcon];
    NSImage *ask = SKSTSearchIcon([self barSubview:SKSTFieldID]);
    NSMutableArray *rows = [NSMutableArray array];
    for (NSNumber *dark in @[@NO, @YES]) {
        NSMutableArray *row = [NSMutableArray array];
        for (NSImage *image in @[find ?: (id)[NSNull null], ask ?: (id)[NSNull null]]) {
            for (NSNumber *scale in @[@1.0, @2.0]) {
                NSBitmapImageRep *rep = [image isKindOfClass:[NSImage class]] ? SKSTIconBitmap(image, [scale doubleValue], [dark boolValue], 2.0) : nil;
                if (rep)
                    [row addObject:rep];
            }
        }
        if ([row count])
            [rows addObject:row];
    }
    if ([rows count] == 0) {
        SKSTLog(@"ICON %@ no icon images to draw (Find %@, Ask %@)", [self scn], find ? @"yes" : @"no", ask ? @"yes" : @"no");
        return;
    }
    NSInteger gap = 16, width = gap, height = gap;
    for (NSArray *row in rows) {
        NSInteger rowWidth = gap, rowHeight = 0;
        for (NSBitmapImageRep *rep in row) {
            rowWidth += 8 * [rep pixelsWide] + gap;
            rowHeight = MAX(rowHeight, 8 * [rep pixelsHigh]);
        }
        width = MAX(width, rowWidth);
        height += rowHeight + gap;
    }
    NSBitmapImageRep *sheet = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    if (sheet == nil)
        return;
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:sheet]];
    [[NSGraphicsContext currentContext] setImageInterpolation:NSImageInterpolationNone];
    [[NSColor colorWithCalibratedWhite:0.75 alpha:1.0] setFill];
    NSRectFill(NSMakeRect(0.0, 0.0, (CGFloat)width, (CGFloat)height));
    NSInteger top = height - gap;
    for (NSArray *row in rows) {
        NSInteger x = gap, rowHeight = 0;
        for (NSBitmapImageRep *rep in row)
            rowHeight = MAX(rowHeight, 8 * [rep pixelsHigh]);
        for (NSBitmapImageRep *rep in row) {
            NSRect target = NSMakeRect((CGFloat)x, (CGFloat)(top - 8 * [rep pixelsHigh]), (CGFloat)(8 * [rep pixelsWide]), (CGFloat)(8 * [rep pixelsHigh]));
            [rep drawInRect:target fromRect:NSZeroRect operation:NSCompositingOperationCopy fraction:1.0 respectFlipped:NO hints:@{NSImageHintInterpolation: @(NSImageInterpolationNone)}];
            x += 8 * [rep pixelsWide] + gap;
        }
        top -= rowHeight + gap;
    }
    [[NSGraphicsContext currentContext] flushGraphics];
    [NSGraphicsContext restoreGraphicsState];
    SKSTLog(@"ICON %@ sheet %@: left to right Find 1x, Find 2x, Ask 1x, Ask 2x, each enlarged 8x pixel for pixel; top row on white, bottom row on dark grey", [self scn], name);
    [self writePNGSnapshotRep:sheet name:name];
}

// One unbroken grey band: the left pane's top bar has the strip's top and
// bottom edges, starts at the window's left edge, meets the strip with only
// the divider between, and has the same colour along one line.
- (void)checkBarsAlignedWithStrip:(NSView *)strip which:(NSString *)which {
    NSView *paneBar = [self leftPaneTopBar];
    NSRect s = [self windowRectOfView:strip], p = [self windowRectOfView:paneBar];
    SKSTLog(@"BARS %@ [%@] pane top bar %@ %@; strip %@; %@", [self scn], which, paneBar ? [paneBar className] : @"MISSING", paneBar ? SKSTFrameString(p) : @"-", strip ? SKSTFrameString(s) : @"MISSING", [self leftPaneTabsDescription]);
    if (paneBar == nil || strip == nil || [self leftPaneOpen] == NO) {
        [self fail:[@"pane-bar-and-strip-" stringByAppendingString:which] detail:[NSString stringWithFormat:@"pane open=%d, pane top bar %@, strip %@", [self leftPaneOpen], paneBar ? @"found" : @"not found", strip ? @"found" : @"not found"]];
        return;
    }
    [self check:fabs(NSMinY(p) - NSMinY(s)) <= 0.5 && fabs(NSMaxY(p) - NSMaxY(s)) <= 0.5 name:[@"pane-bar-edges-match-" stringByAppendingString:which] detail:[NSString stringWithFormat:@"pane bar top %.1f bottom %.1f; strip top %.1f bottom %.1f", NSMinY(p), NSMaxY(p), NSMinY(s), NSMaxY(s)]];
    [self check:NSMinX(p) <= 0.5 name:@"pane-flush-with-window-left-edge" detail:[NSString stringWithFormat:@"pane top bar starts at x=%.1f", NSMinX(p)]];
    [self check:NSMinX(s) - NSMaxX(p) <= 1.5 && NSMinX(s) - NSMaxX(p) >= -0.5 name:[@"no-gap-between-pane-bar-and-" stringByAppendingString:which] detail:[NSString stringWithFormat:@"pane bar ends at %.1f, strip starts at %.1f", NSMaxX(p), NSMinX(s)]];
    // colour along the band's middle line, clear of the controls at both ends of each bar
    CGFloat y = NSMidY(s);
    NSArray *points = @[[NSValue valueWithPoint:NSMakePoint(NSMinX(p) + 3.0, y)], [NSValue valueWithPoint:NSMakePoint(NSMaxX(p) - 3.0, y)],
                        [NSValue valueWithPoint:NSMakePoint(NSMinX(s) + 3.0, y)], [NSValue valueWithPoint:NSMakePoint(NSMaxX(s) - 3.0, y)]];
    NSArray *samples = [self paintSamplesAt:points];
    NSInteger worst = 0;
    NSArray *reference = [[samples firstObject] componentsSeparatedByString:@","];
    for (NSString *sample in samples) {
        NSArray *c = [sample componentsSeparatedByString:@","];
        if ([c count] != 3 || [reference count] != 3) {
            worst = 999;
            continue;
        }
        for (NSUInteger i = 0; i < 3; i++)
            worst = MAX(worst, labs([[c objectAtIndex:i] integerValue] - [[reference objectAtIndex:i] integerValue]));
    }
    SKSTLog(@"BARS %@ [%@] colour at y=%.1f: pane bar left %@, pane bar right %@, strip left %@, strip right %@ (largest difference %ld)", [self scn], which, y,
            [samples count] > 0 ? [samples objectAtIndex:0] : @"-", [samples count] > 1 ? [samples objectAtIndex:1] : @"-",
            [samples count] > 2 ? [samples objectAtIndex:2] : @"-", [samples count] > 3 ? [samples objectAtIndex:3] : @"-", (long)worst);
    [self check:[samples count] == 4 && worst <= 6 name:[@"pane-bar-colour-matches-" stringByAppendingString:which] detail:[NSString stringWithFormat:@"%@ (largest channel difference %ld, at most 6)", [samples componentsJoinedByString:@" "], (long)worst]];
}

- (void)checkFieldMenuHoldsOptions {
    NSView *fieldView = [self barSubview:SKSTFieldID];
    NSMenu *menu = [fieldView isKindOfClass:[NSSearchField class]] ? [(NSSearchField *)fieldView searchMenuTemplate] : nil;
    NSMutableArray *titles = [NSMutableArray array];
    for (NSMenuItem *item in [menu itemArray])
        [titles addObject:[item isSeparatorItem] ? @"—" : [item title]];
    SKSTLog(@"MENU %@ the question field's magnifier menu: %@", [self scn], [titles componentsJoinedByString:@" | "]);
    NSString *all = [titles componentsJoinedByString:@"\n"];
    BOOL holds = SKSTContains(all, @"Copy Answer") && SKSTContains(all, @"New Conversation") && SKSTContains(all, @"Set API Key");
    [self check:holds name:@"field-menu-holds-options" detail:[NSString stringWithFormat:@"%lu items: %@", (unsigned long)[titles count], SKSTOneLine([titles componentsJoinedByString:@" | "], 300)]];
    [self check:[self barSubview:SKSTOptionsID] == nil name:@"no-options-button" detail:[[self barSubview:SKSTOptionsID] className] ?: @"none"];
    NSControl *control = [self askButton];
    BOOL oneSegment = [control isKindOfClass:[NSSegmentedControl class]] && [(NSSegmentedControl *)control segmentCount] == 1;
    [self check:oneSegment name:@"ask-control-is-one-segment" detail:[self askControlDescription]];
    [self check:[[self askControlToolTip] isEqualToString:@"Ask"] name:@"ask-control-tooltip-ask-when-idle" detail:[self askControlDescription]];
    NSView *status = [self barSubview:SKSTStatusLabelID];
    SKSTLog(@"INFO %@ status label: %@", [self scn], status ? [NSString stringWithFormat:@"%@ hidden=%d \"%@\"", [status className], [status isHiddenOrHasHiddenAncestor], [status isKindOfClass:[NSTextField class]] ? [(NSTextField *)status stringValue] : @"-"] : @"no SKAskStatusLabel");
}

- (BOOL)selectLeftPaneTab:(NSInteger)segment {
    NSSegmentedControl *tabs = [self leftPaneTabs];
    if (tabs == nil || segment >= [tabs segmentCount])
        return NO;
    // The tabs have no action: their selectedTag is bound to the window
    // controller's leftSidePaneState, and a click pushes the new tag through
    // that binding. Do the same.
    [tabs setSelectedSegment:segment];
    NSInteger tag = [[tabs cell] tagForSegment:segment];
    NSDictionary *info = [tabs infoForBinding:@"selectedTag"];
    id observed = [info objectForKey:NSObservedObjectKey];
    NSString *boundKeyPath = [info objectForKey:NSObservedKeyPathKey];
    BOOL pushed = NO;
    @try {
        if (observed && boundKeyPath) {
            [observed setValue:[NSNumber numberWithInteger:tag] forKeyPath:boundKeyPath];
            pushed = YES;
        } else {
            [[self windowController] setValue:[NSNumber numberWithInteger:tag] forKey:@"leftSidePaneState"];
        }
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ setting the tab raised %@", [self scn], SKSTOneLine([exception description], 200));
    }
    SKSTLog(@"STEP %@ select left pane tab %ld (tag %ld) %@; now %@", [self scn], (long)segment, (long)tag, pushed ? [NSString stringWithFormat:@"through the selectedTag binding (%@)", boundKeyPath] : @"with setLeftSidePaneState:", [self leftPaneTabsDescription]);
    return YES;
}

- (void)checkCombinedTab {
    NSSegmentedControl *tabs = [self leftPaneTabs];
    NSView *pinned = [self windowViewWithIdentifier:SKSTPinnedSectionID];
    NSTableView *thumbs = [self thumbnailTable];
    NSRect pinnedRect = [self windowRectOfView:pinned], thumbsScroll = [self windowRectOfView:[thumbs enclosingScrollView]];
    SKSTLog(@"TAB %@ %@; pinned %@ %@; thumbnails %@ rows=%ld scroll view %@", [self scn], [self leftPaneTabsDescription], pinned ? [pinned className] : @"MISSING", pinned ? SKSTFrameString(pinnedRect) : @"-", thumbs ? [thumbs className] : @"MISSING", (long)[thumbs numberOfRows], thumbs ? SKSTFrameString(thumbsScroll) : @"-");
    [self check:[self askPagesSegmentShown] && [tabs selectedSegment] == 2 name:@"pane-third-tab-with-pages" detail:[self leftPaneTabsDescription]];
    [self check:[self viewIsShown:pinned] && [self pagesRowCount] >= 1 name:@"claude-row-pinned" detail:[NSString stringWithFormat:@"pinned section shown=%d, rows %ld", [self viewIsShown:pinned], (long)[self pagesRowCount]]];
    if (thumbs == nil) {
        [self fail:@"thumbnails-inset-below-pinned" detail:@"no document thumbnail table shown in the left pane"];
        return;
    }
    // By design the thumbnails' scroll view spans the pane and the section lies
    // over its top; the scroll view's top content inset keeps the thumbnails
    // clear of it: inset = title bar + pane top bar + section, which is the
    // section's bottom edge measured from the scroll view's top.
    NSScrollView *thumbScroll = [thumbs enclosingScrollView];
    CGFloat inset = [thumbScroll contentInsets].top;
    CGFloat expectedInset = NSMaxY(pinnedRect) - NSMinY(thumbsScroll);
    NSRect paneBar = [self windowRectOfView:[self leftPaneTopBar]];
    CGFloat titleBar = NSHeight([[self window] frame]) - NSMaxY([[self window] contentLayoutRect]);
    SKSTLog(@"TAB %@ thumbnail inset top %.1f; section bottom - scroll top = %.1f; title bar %.1f + pane bar %.1f + section %.1f = %.1f; section top %.1f, pane bar bottom %.1f; section x %.1f-%.1f, scroll view x %.1f-%.1f",
            [self scn], inset, expectedInset, titleBar, NSHeight(paneBar), NSHeight(pinnedRect), titleBar + NSHeight(paneBar) + NSHeight(pinnedRect), NSMinY(pinnedRect), NSMaxY(paneBar),
            NSMinX(pinnedRect), NSMaxX(pinnedRect), NSMinX(thumbsScroll), NSMaxX(thumbsScroll));
    [self check:[thumbs numberOfRows] >= 6 && fabs(inset - expectedInset) <= 1.0 name:@"thumbnails-inset-below-pinned" detail:[NSString stringWithFormat:@"%ld thumbnails; content inset top %.1f, section bottom %.1f pt below the scroll view's top", (long)[thumbs numberOfRows], inset, expectedInset]];
    [self check:fabs(NSMinY(pinnedRect) - NSMaxY(paneBar)) <= 1.0 && fabs(NSMinX(pinnedRect) - NSMinX(thumbsScroll)) <= 1.0 && fabs(NSMaxX(pinnedRect) - NSMaxX(thumbsScroll)) <= 1.0 name:@"pinned-section-placed-under-pane-bar" detail:[NSString stringWithFormat:@"section %@, pane bar bottom %.1f, scroll view %@", SKSTFrameString(pinnedRect), NSMaxY(paneBar), SKSTFrameString(thumbsScroll)]];
    [thumbs scrollRowToVisible:0];
    [[thumbs enclosingScrollView] reflectScrolledClipView:[[thumbs enclosingScrollView] contentView]];
    NSRect row0 = [thumbs rectOfRow:0];
    NSRect visible = [thumbs visibleRect];
    NSRect row0Window = [self windowRectOfView:thumbs];
    row0Window = NSMakeRect(NSMinX(row0Window), NSMinY(row0Window) + (NSMinY(row0) - NSMinY([thumbs bounds])) * ([thumbs isFlipped] ? 1.0 : -1.0), NSWidth(row0), NSHeight(row0));
    [self check:NSContainsRect(NSInsetRect(visible, -0.5, -0.5), row0) && NSMinY(row0Window) >= NSMaxY(pinnedRect) - 0.5 name:@"first-thumbnail-fully-visible" detail:[NSString stringWithFormat:@"row 0 %@ in the table, visible %@; row 0 top in the window %.1f, pinned bottom %.1f", NSStringFromRect(row0), NSStringFromRect(visible), NSMinY(row0Window), NSMaxY(pinnedRect)]];
    NSScrollView *scroll = [thumbs enclosingScrollView];
    CGFloat documentHeight = NSHeight([[scroll documentView] frame]), clipHeight = NSHeight([[scroll contentView] bounds]);
    [self check:documentHeight > clipHeight + 10.0 name:@"thumbnails-scrollable" detail:[NSString stringWithFormat:@"document %.1f, visible %.1f", documentHeight, clipHeight]];
}

- (void)scrollThumbnailsBy:(CGFloat)distance {
    NSTableView *thumbs = [self thumbnailTable];
    NSScrollView *scroll = [thumbs enclosingScrollView];
    NSClipView *clip = [scroll contentView];
    if (clip == nil)
        return;
    NSPoint origin = [clip bounds].origin;
    origin.y += [clip isFlipped] ? distance : -distance;
    [clip scrollToPoint:origin];
    [scroll reflectScrolledClipView:clip];
}

// A real click in a table (the window is not key on CI: the view under the
// mouse must accept the first mouse, as Claude's rows do).
- (NSView *)clickTable:(NSTableView *)table row:(NSInteger)row {
    NSWindow *w = [self window];
    if (table == nil || row < 0 || row >= [table numberOfRows])
        return nil;
    NSRect rect = [table rectOfRow:row];
    NSPoint p = [table convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil];
    NSView *hit = [[[w contentView] superview] hitTest:p];
    NSEvent *probe = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
    SKSTLog(@"STEP %@ click row %ld of %@ at %.1f,%.1f; hit %@; acceptsFirstMouse hit=%d", [self scn], (long)row, [table className], p.x, p.y, SKSTViewChain(hit, table), probe ? [hit acceptsFirstMouse:probe] : -1);
    [self deliverPressAt:p releaseAt:p window:w table:table what:[NSString stringWithFormat:@"click on row %ld of %@", (long)row, [table identifier] ?: [table className]]];
    return hit;
}

- (void)buildTwinBarsScenario {
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObject:[SKAskSelfTest action:@"left pane open" run:^(SKAskSelfTest *t) {
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane open" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen]; }]];
    [steps addObject:[SKAskSelfTest action:@"show the Find bar" run:^(SKAskSelfTest *t) {
        [t check:[t leftPaneTabs] && [t askPagesSegmentShown] == NO name:@"pane-has-two-tabs-before-pages" detail:[t leftPaneTabsDescription]];
        [t setExpectBar:NO];
        [[t windowController] showFindBar];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"ask bar replaced by the find bar" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"Find bar frames" run:^(SKAskSelfTest *t) {
        NSDictionary *frames = [t findBarFrames];
        [t setFindFrames:frames];
        SKSTLog(@"TWIN %@ Find bar: %@", [t scn], [t describeBarFrames:frames]);
        [t checkBarsAlignedWithStrip:[t findStrip] which:@"find-strip"];
        [t recordFindAmbiguity:@"twin-bars, normal size"];
        NSView *findField = [t findControllerOutlet:@"findField"];
        [t setFindIcon:SKSTSearchIcon(findField)];
        [t snapshotLeftEndOfField:findField name:@"icon-find-bar-left-end-2x"];
        NSString *label = [findField accessibilityLabel];
        [t check:[label isEqualToString:@"Find"] name:@"find-field-accessibility-label" detail:[NSString stringWithFormat:@"\"%@\"", label ?: @"(none)"]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"find-bar-pane-open"]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t findControllerOutlet:@"findField"]; } name:@"find-bar-left-end"]];
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(after the Find bar)"]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"Ask bar frames: the twin" run:^(SKAskSelfTest *t) {
        [t checkTwinOfFindFrames:[t findFrames] askFrames:[t askBarFrames]];
        [t checkBarsAlignedWithStrip:[t barSubview:SKSTStripID] which:@"ask-strip"];
        [t checkFieldMenuHoldsOptions];
        NSView *askField = [t barSubview:SKSTFieldID];
        [t snapshotLeftEndOfField:askField name:@"icon-ask-bar-left-end-2x"];
        [t snapshotIconSheet:@"icon-sheet-find-ask"];
        [t checkAskIcon:@"twin-bars"];
        NSString *label = [askField accessibilityLabel];
        [t check:[label isEqualToString:@"Ask"] name:@"ask-field-accessibility-label" detail:[NSString stringWithFormat:@"\"%@\"", label ?: @"(none)"]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"ask-bar-pane-open"]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCaptureOfView:^NSView *(SKAskSelfTest *t) { return [t barSubview:SKSTFieldID]; } name:@"ask-bar-left-end"]];
    [self addScenario:@"twin-bars" timeout:35.0 steps:steps];
}

- (void)buildAskControlScenario {
    NSString *slowQ = @"SKTEST-SLOW Explain each page of this document in detail.";
    NSMutableArray *steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask with the control" run:^(SKAskSelfTest *t) { [t askWithControl:slowQ]; }]];
    [steps addObject:[SKAskSelfTest wait:@"answer started" timeout:8.0 required:NO until:^BOOL(SKAskSelfTest *t) { return [t answerStarted]; }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"what the capture should show" run:^(SKAskSelfTest *t) {
        NSView *status = [t barSubview:SKSTStatusLabelID];
        NSString *text = [status isKindOfClass:[NSTextField class]] ? [(NSTextField *)status stringValue] : nil;
        SKSTLog(@"SCREEN %@ ask-bar-answering: status label shown=%d \"%@\"; control %@; busy=%d", [t scn], [t viewIsShown:status], SKSTOneLine(text ?: @"", 120), [t askControlDescription], [t isBusy]);
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"ask-bar-answering"]];
    [steps addObject:[SKAskSelfTest action:@"while answering; press the control to stop" run:^(SKAskSelfTest *t) {
        [t check:[t isBusy] name:@"ask-control-asks" detail:[t askControlDescription]];
        [t check:[[t askControlToolTip] isEqualToString:@"Stop"] name:@"ask-control-tooltip-stop-while-answering" detail:[t askControlDescription]];
        SKSTLog(@"STEP %@ pressed the control to stop (%@)", [t scn], [t pressAskControl]);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"after stopping" run:^(SKAskSelfTest *t) {
        [t check:[t isBusy] == NO name:@"ask-control-stops" detail:[t askControlDescription]];
        [t checkTranscriptTailContains:@"Stopped" name:@"stopped-answer-says-stopped"];
        [t check:[[t askControlToolTip] isEqualToString:@"Ask"] name:@"ask-control-tooltip-ask-after-stop" detail:[t askControlDescription]];
        if ([t isBusy])
            [(NSResponder *)[t askController] cancelOperation:nil];
    }]];
    [self addScenario:@"ask-control-stop" timeout:38.0 steps:steps];
}

- (void)buildCombinedTabScenario {
    NSMutableArray *steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"the combined tab" run:^(SKAskSelfTest *t) {
        if ([t lastWorkPage] == nil) {
            [t skipScenario:@"no work page from the previous scenarios"];
            return;
        }
        [t setPageUnderTest:[t lastWorkPage]];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        if ([[t leftPaneTabs] selectedSegment] != 2)
            SKSTCallVoid([t windowController], @"selectAskPagesTab", nil);
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"layout; scroll the thumbnails" run:^(SKAskSelfTest *t) {
        [t checkCombinedTab];
        NSView *pinned = [t windowViewWithIdentifier:SKSTPinnedSectionID];
        NSTableView *thumbs = [t thumbnailTable];
        [t setSettleRect:[t windowRectOfView:pinned]];
        [t setStreamWindowFrame:thumbs ? [thumbs convertRect:[thumbs rectOfRow:0] toView:nil] : NSZeroRect];
        [t scrollThumbnailsBy:200.0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [steps addObject:[SKAskSelfTest action:@"after scrolling" run:^(SKAskSelfTest *t) {
        NSView *pinned = [t windowViewWithIdentifier:SKSTPinnedSectionID];
        NSTableView *thumbs = [t thumbnailTable];
        NSRect pinnedNow = [t windowRectOfView:pinned];
        NSRect rowNow = thumbs ? [thumbs convertRect:[thumbs rectOfRow:0] toView:nil] : NSZeroRect;
        CGFloat moved = NSMinY([t streamWindowFrame]) - NSMinY(rowNow);   // window coordinates, y up: scrolling down moves the row up
        SKSTLog(@"TAB %@ scrolled the thumbnails by 200: row 0 moved %.1f; pinned %@ -> %@", [t scn], -moved, SKSTRectString([t settleRect]), SKSTRectString(pinnedNow));
        [t check:NSEqualRects(NSIntegralRect(pinnedNow), NSIntegralRect([t settleRect])) && fabs(moved) >= 50.0 name:@"scrolling-thumbnails-keeps-pinned-row" detail:[NSString stringWithFormat:@"thumbnail row 0 moved %.1f pt; pinned %@ -> %@", fabs(moved), SKSTRectString([t settleRect]), SKSTRectString(pinnedNow)]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"combined-tab-scrolled"]];
    [steps addObject:[SKAskSelfTest action:@"click the Claude row" run:^(SKAskSelfTest *t) {
        [[t thumbnailTable] scrollRowToVisible:0];
        [t clickPagesRow:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"overlay over the PDF, page pinned" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t pageUnderTest] name:@"claude-row-opens-page-in-combined-tab" detail:[NSString stringWithFormat:@"shown=%d displayed %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        if ([t overlayIsShown])
            [t checkOverlayPageAtTop:@"from the combined tab"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"combined-tab-overlay-open"]];
    [steps addObject:[SKAskSelfTest action:@"click a document thumbnail" run:^(SKAskSelfTest *t) {
        [t clickTable:[t thumbnailTable] row:2];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"if the click could not reach the thumbnail, select it" run:^(SKAskSelfTest *t) {
        // CI's window is never key: a view that does not accept the first
        // mouse never sees the click there, whatever the app does with it.
        // Decided after the posted click was dispatched, so only a click that
        // had no effect is replaced.
        NSTableView *thumbs = [t thumbnailTable];
        NSWindow *w = [t window];
        NSRect rect = thumbs && [thumbs numberOfRows] > 2 ? [thumbs rectOfRow:2] : NSZeroRect;
        NSPoint p = [thumbs convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil];
        NSView *hit = thumbs ? [[[w contentView] superview] hitTest:p] : nil;
        NSEvent *probe = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[w windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
        // round 10: the click goes past the first-mouse gate (-deliverPressAt:...);
        // if it still changed nothing, that is the app's code: say so, then select
        if ([t overlayIsShown] && hit && probe && [thumbs selectedRow] != 2) {
            [t noteUnselectingClickOn:hit row:2];
            [thumbs selectRowIndexes:[NSIndexSet indexSetWithIndex:2] byExtendingSelection:NO];
        }
    }]];
    [steps addObject:[SKAskSelfTest action:@"page 3 shown, overlay closed" run:^(SKAskSelfTest *t) {
        PDFPage *page = [[t pdfView] currentPage];
        NSUInteger index = page ? [[[t pdfView] document] indexForPage:page] : NSNotFound;
        [t check:[t overlayIsShown] == NO && [t displayedWorkPage] == nil && index == 2 name:@"document-thumbnail-closes-page-and-goes-to-it" detail:[NSString stringWithFormat:@"overlay shown=%d, PDF on page index %ld", [t overlayIsShown], index == NSNotFound ? -1L : (long)index]];
        [t clickPagesRow:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"Claude row again; then the first tab" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t pageUnderTest] name:@"claude-row-opens-page-again" detail:[NSString stringWithFormat:@"shown=%d displayed %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        [t selectLeftPaneTab:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"first tab: document only" run:^(SKAskSelfTest *t) {
        NSView *pinned = [t windowViewWithIdentifier:SKSTPinnedSectionID];
        [t check:[t viewIsShown:pinned] == NO && [t overlayIsShown] == NO && [t displayedWorkPage] == nil name:@"first-tab-hides-pinned-and-closes-page" detail:[NSString stringWithFormat:@"pinned shown=%d, overlay shown=%d; %@", [t viewIsShown:pinned], [t overlayIsShown], [t leftPaneTabsDescription]]];
        [t check:[t askPagesSegmentShown] name:@"third-tab-stays-while-pages-exist" detail:[t leftPaneTabsDescription]];
        [t goToPageIndex:0];
        // round 10: back to the pages tab: the section is put back into the pane
        [t selectLeftPaneTab:2];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObjectsFromArray:[SKAskSelfTest pinnedRowsDrawnSteps:@"combined-tab-return" capture:YES]];
    [self addScenario:@"pages-combined-tab" timeout:60.0 steps:steps];
}

#pragma mark Scenario helpers

- (void)logLinks {
    NSTextStorage *storage = [[self answerTextView] textStorage];
    __block NSUInteger count = 0;
    NSMutableArray *samples = [NSMutableArray array];
    [storage enumerateAttribute:NSLinkAttributeName inRange:NSMakeRange(0, [storage length]) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value == nil)
            return;
        count++;
        if ([samples count] < 6)
            [samples addObject:[NSString stringWithFormat:@"%@=\"%@\"", SKSTOneLine([value description], 60), SKSTOneLine([[storage string] substringWithRange:range], 30)]];
    }];
    SKSTLog(@"INFO %@ citation links in transcript: %lu %@", [self scn], (unsigned long)count, [samples componentsJoinedByString:@" "]);
    [self check:count > 0 name:@"citation-links-present" detail:[NSString stringWithFormat:@"%lu links", (unsigned long)count]];
}

- (void)logMarkdownRendering {
    NSTextStorage *storage = [[self answerTextView] textStorage];
    NSString *string = [storage string];
    NSUInteger asterisks = [[string componentsSeparatedByString:@"**"] count] - 1;
    NSUInteger backticks = [[string componentsSeparatedByString:@"`"] count] - 1;
    __block NSUInteger boldRuns = 0, fixedRuns = 0;
    [storage enumerateAttribute:NSFontAttributeName inRange:NSMakeRange(0, [storage length]) options:0 usingBlock:^(id font, NSRange range, BOOL *stop) {
        NSFontDescriptorSymbolicTraits traits = [[(NSFont *)font fontDescriptor] symbolicTraits];
        if (traits & NSFontDescriptorTraitBold)
            boldRuns++;
        if (traits & NSFontDescriptorTraitMonoSpace)
            fixedRuns++;
    }];
    SKSTLog(@"INFO %@ rendering: literal ** pairs=%lu, literal backticks=%lu, bold runs=%lu, monospaced runs=%lu (the last ** is deliberately unclosed)", [self scn], (unsigned long)asterisks, (unsigned long)backticks, (unsigned long)boldRuns, (unsigned long)fixedRuns);
    [self check:backticks == 0 name:@"markdown-code-rendered" detail:[NSString stringWithFormat:@"%lu literal backticks", (unsigned long)backticks]];
    [self check:boldRuns > 0 name:@"markdown-bold-rendered" detail:[NSString stringWithFormat:@"%lu bold runs", (unsigned long)boldRuns]];
    [self logTranscript:@"markdown"];
}

- (void)clickFirstCitation {
    NSTextView *textView = [self answerTextView];
    NSTextStorage *storage = [textView textStorage];
    __block id link = nil;
    __block NSUInteger index = NSNotFound;
    [storage enumerateAttribute:NSLinkAttributeName inRange:NSMakeRange(0, [storage length]) options:0 usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value) {
            link = value;
            index = range.location;
            *stop = YES;
        }
    }];
    if (link == nil) {
        [self skipScenario:@"no citation link in the transcript"];
        return;
    }
    SKSTLog(@"INFO %@ clicking link %@ at %lu (\"%@\")", [self scn], SKSTOneLine([link description], 80), (unsigned long)index, SKSTOneLine([[storage string] substringWithRange:NSMakeRange(index, MIN((NSUInteger)20, [storage length] - index))], 20));
    [textView clickedOnLink:link atIndex:index];
}

- (void)newConversation {
    [self newConversationSkippingIfMissing:YES];
}

// Through the question field's menu item, like a user. With skip NO a
// missing item is only logged (used to start error scenarios from a clean
// transcript, which keeps their snapshots readable).
- (void)newConversationSkippingIfMissing:(BOOL)skip {
    NSView *fieldView = [self barSubview:SKSTFieldID];
    NSMenu *menu = nil;
    if ([fieldView isKindOfClass:[NSSearchField class]])
        menu = [(NSSearchFieldCell *)[(NSSearchField *)fieldView cell] searchMenuTemplate];
    SEL action = NSSelectorFromString(@"newConversation:");
    NSMenuItem *item = nil;
    for (NSMenuItem *candidate in [menu itemArray]) {
        if ([candidate action] == action || [[candidate title] isEqualToString:@"New Conversation"])
            item = candidate;
    }
    if (item == nil || [item action] == NULL) {
        if (skip)
            [self skipScenario:@"no \"New Conversation\" item in the question field's menu"];
        else
            SKSTLog(@"WARN %@ no \"New Conversation\" item in the question field's menu; the transcript is kept", [self scn]);
        return;
    }
    BOOL sent = [NSApp sendAction:[item action] to:[item target] from:item];
    SKSTLog(@"INFO %@ sent %@ to %@: %d", [self scn], NSStringFromSelector([item action]), [[item target] className] ?: @"first responder", sent);
}

- (void)resizeWindowBy:(CGFloat)dw height:(CGFloat)dh label:(NSString *)label {
    NSWindow *w = [self window];
    NSRect original = [self originalWindowFrame];
    NSRect visible = [[w screen] visibleFrame];
    NSRect frame = [w frame];
    if ([label isEqualToString:@"back to original"]) {
        frame = original;
    } else {
        frame.size.width = MAX(520.0, frame.size.width + dw);
        if (NSWidth(visible) > 0.0)
            frame.size.width = MIN(frame.size.width, NSWidth(visible));
        if (dh < 0.0) {
            CGFloat newHeight = 340.0;
            frame.origin.y += NSHeight(frame) - newHeight;
            frame.size.height = newHeight;
        }
        if (NSWidth(visible) > 0.0 && NSMaxX(frame) > NSMaxX(visible))
            frame.origin.x = MAX(NSMinX(visible), NSMaxX(visible) - NSWidth(frame));
    }
    [w setFrame:frame display:YES animate:NO];
    SKSTLog(@"INFO %@ resized (%@) to %@ (asked %@)", [self scn], label, NSStringFromRect([w frame]), NSStringFromRect(frame));
}

#pragma mark Finish

- (void)finish {
    if ([self finishing])
        return;
    [self setFinishing:YES];
    [self cancelWait];
    [self setSampling:NO];
    if ([self modeChanged])
        [self restorePageImagesMode];
    [self restoreStoredAnswerHeight];

    NSUInteger pass = 0, fail = 0, timeout = 0, skip = 0, notRun = 0;
    SKSTWrite(@"SUMMARY-BEGIN");
    SKSTWrite([NSString stringWithFormat:@"SUMMARY %@ %@ fails    time", SKSTPad(@"scenario", 34), SKSTPad(@"result", 8)]);
    for (SKSTScenario *scenario in [self scenarios]) {
        SKSTResult result = [scenario result];
        double seconds = [scenario ended] > 0.0 ? [scenario ended] - [scenario started] : 0.0;
        switch (result) {
            case SKSTResultPass: pass++; break;
            case SKSTResultFail: fail++; break;
            case SKSTResultTimeout: timeout++; break;
            case SKSTResultSkip: skip++; break;
            default: notRun++; break;
        }
        SKSTWrite([NSString stringWithFormat:@"SUMMARY %@ %@ %5lu %6.1fs%@", SKSTPad([scenario name], 34), SKSTPad([self stringForResult:result], 8), (unsigned long)[scenario failCount], seconds, [scenario note] ? [@"  " stringByAppendingString:[scenario note]] : @""]);
    }
    SKSTWrite([NSString stringWithFormat:@"SUMMARY totals: scenarios=%lu pass=%lu fail=%lu timeout=%lu skip=%lu not-run=%lu; check lines PASS=%lu FAIL=%lu (repeats folded); exceptions=%lu; snapshots=%lu; Auto Layout conflicts are counted by the workflow from stderr",
               (unsigned long)[[self scenarios] count], (unsigned long)pass, (unsigned long)fail, (unsigned long)timeout, (unsigned long)skip, (unsigned long)notRun,
               (unsigned long)[self totalPassLines], (unsigned long)[self totalFailLines], (unsigned long)[self exceptionCount], (unsigned long)[self snapshotCount]]);
    SKSTWrite(@"SUMMARY-END");

    [[self sampleTimer] invalidate];
    [self setSampleTimer:nil];
    atomic_store(&SKSTFinished, 1);
    BOOL ok = fail == 0 && timeout == 0 && notRun == 0;
    fprintf(stderr, "SKASK-SELFTEST-FINISHED verdict=%s pass=%lu fail=%lu timeout=%lu skip=%lu\n", ok ? "PASS" : "FAIL", (unsigned long)pass, (unsigned long)fail, (unsigned long)timeout, (unsigned long)skip);
    fflush(stderr);

    // Quit; if something (a save prompt...) stops termination, exit anyway.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        fprintf(stderr, "SKASK-SELFTEST INFO terminate did not finish within 10s; exiting\n");
        fflush(stderr);
        _exit(0);
    });
    [NSApp terminate:nil];
}

- (id)lastAnswer {
    @try {
        id answers = [[self askSession] valueForKey:@"answers"];
        return [answers isKindOfClass:[NSArray class]] ? [(NSArray *)answers lastObject] : nil;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ valueForKey:answers raised %@", [self scn], SKSTOneLine([exception description], 200));
        return nil;
    }
}

- (NSArray *)lastAnswerArray:(NSString *)key {
    @try {
        id value = [[self lastAnswer] valueForKey:key];
        return [value isKindOfClass:[NSArray class]] ? value : nil;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ the answer has no %@ (%@)", [self scn], key, SKSTOneLine([exception description], 120));
        return nil;
    }
}

- (NSInteger)sessionToolRoundCount {
    @try {
        id value = [[self askSession] valueForKey:@"toolRoundCount"];
        return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : -1;
    }
    @catch (id exception) {
        return -1;
    }
}

- (void)startActivityRecorders {
    [[self labelRecorder] stop];
    [[self activityRecorder] stop];
    [self setLabelRecorder:[[SKSTValueRecorder alloc] initWithObject:[self barSubview:SKSTStatusLabelID] keyPath:@"stringValue"]];
    [self setActivityRecorder:[[SKSTValueRecorder alloc] initWithObject:[self askSession] keyPath:@"activityDescription"]];
}

// The status label showed what the session was fetching: a value the session
// reported as its activityDescription (or, if the session's changes could
// not be observed, a "Reading ..." text) went through the label.
- (void)checkStatusShowedActivity:(NSString *)pageWord {
    NSArray *labels = [[self labelRecorder] values] ?: @[];
    NSArray *activities = [[self activityRecorder] values] ?: @[];
    [[self labelRecorder] stop];
    [[self activityRecorder] stop];
    SKSTLog(@"STATUS %@ label values: [%@]; session activityDescription values: [%@]", [self scn], [labels componentsJoinedByString:@" | "], [activities componentsJoinedByString:@" | "]);
    BOOL shown = NO;
    for (NSString *activity in activities) {
        if ([labels containsObject:activity])
            shown = YES;
    }
    if ([activities count] == 0) {
        for (NSString *label in labels) {
            if (SKSTContains(label, @"Read") && SKSTContains(label, pageWord))
                shown = YES;
        }
    }
    if ([activities count] == 0)
        SKSTLog(@"INFO %@ no activityDescription change was observed through KVO (the contract promises -askSessionDidChangeState:, not KVO); checking the label alone", [self scn]);
    [self check:shown name:@"status-label-shows-activity" detail:[NSString stringWithFormat:@"label values [%@], activities [%@]", [labels componentsJoinedByString:@" | "], [activities componentsJoinedByString:@" | "]]];
}

// "Claude also read:" footer: its link count and text, and readPageIndexes.
- (void)checkReadFooterLinks:(NSUInteger)links pages:(NSArray<NSNumber *> *)pages {
    NSArray *ranges = [self linkRangesAfterLabel:SKSTReadFooterText];
    NSString *text = [[[self answerTextView] textStorage] string] ?: @"";
    NSRange footer = [text rangeOfString:SKSTReadFooterText options:NSLiteralSearch | NSBackwardsSearch];
    NSString *line = footer.location == NSNotFound ? @"(none)" : SKSTOneLine([text substringFromIndex:footer.location], 80);
    NSArray *read = [self lastAnswerArray:@"readPageIndexes"];
    SKSTLog(@"READ %@ footer \"%@\" with %lu link(s); readPageIndexes %@; readPageLabels %@", [self scn], line, (unsigned long)[ranges count], [read componentsJoinedByString:@","] ?: @"nil", [[self lastAnswerArray:@"readPageLabels"] componentsJoinedByString:@","] ?: @"nil");
    [self check:[ranges count] == links name:@"read-footer-links" detail:[NSString stringWithFormat:@"%lu link(s) after \"%@\", expected %lu: %@", (unsigned long)[ranges count], SKSTReadFooterText, (unsigned long)links, line]];
    [self check:[read isEqualToArray:pages] name:@"read-page-indexes" detail:[NSString stringWithFormat:@"%@, expected %@", [read componentsJoinedByString:@","] ?: @"nil", [pages componentsJoinedByString:@","]]];
}

- (NSInteger)currentPageIndex {
    PDFView *pdf = [self pdfView];
    PDFPage *page = [pdf currentPage];
    return page ? (NSInteger)[[pdf document] indexForPage:page] : -1;
}

- (NSDictionary *)toolResultAt:(NSUInteger)index {
    NSArray *results = [[self serverToolLoop] objectForKey:@"results"];
    id result = [results isKindOfClass:[NSArray class]] && index < [results count] ? [results objectAtIndex:index] : nil;
    return [result isKindOfClass:[NSDictionary class]] ? result : nil;
}

- (NSString *)describeToolLoop {
    NSDictionary *loop = [self serverToolLoop];
    if (loop == nil)
        return @"(the server saw no tool loop for this question)";
    NSMutableArray *results = [NSMutableArray array];
    for (NSDictionary *r in [loop objectForKey:@"results"]) {
        if ([r isKindOfClass:[NSDictionary class]])
            [results addObject:[NSString stringWithFormat:@"%@%@ %@", [r objectForKey:@"name"], [[r objectForKey:@"error"] boolValue] ? @" ERROR" : @"", [[r objectForKey:@"kinds"] componentsJoinedByString:@"+"] ?: @""]];
    }
    return [NSString stringWithFormat:@"rounds %@, forced round %@, map %@, tools [%@], results [%@], fetched %@ chars", [loop objectForKey:@"rounds"], [loop objectForKey:@"forced_round"], [loop objectForKey:@"map"], [[loop objectForKey:@"tools"] componentsJoinedByString:@","], [results componentsJoinedByString:@"; "], [loop objectForKey:@"fetched_chars"]];
}

- (void)checkToolResult:(NSUInteger)index name:(NSString *)name error:(BOOL)error check:(NSString *)check {
    NSDictionary *r = [self toolResultAt:index];
    BOOL ok = [[r objectForKey:@"name"] isEqual:name] && [[r objectForKey:@"error"] boolValue] == error;
    [self check:ok name:check detail:[NSString stringWithFormat:@"result %lu: %@ (expected %@%@); %@", (unsigned long)index, r ?: @"none", name, error ? @" with is_error" : @"", [self describeToolLoop]]];
}

- (void)checkNoteGone:(NSString *)note {
    NSString *segment = [self currentExchangeText];
    [self check:SKSTContains(segment, note) == NO name:@"note-taken-back" detail:[NSString stringWithFormat:@"\"%@\" %@ in the answer (tail: %@)", SKSTOneLine(note, 50), SKSTContains(segment, note) ? @"STILL" : @"not", SKSTTail(segment, 120)]];
}

// Reading mode through the launch-argument domain (nothing stored).
- (BOOL)setReadingMode:(NSInteger)mode {
    return [self setLaunchArgument:SKSTReadingModeKey integer:mode getter:@"readingMode"];
}

// Back to the value given at launch (run-selftest.sh passes 0).
- (void)restoreReadingMode {
    id original = SKSTOriginalReadingArgument;
    BOOL ok = [self setReadingMode:[original respondsToSelector:@selector(integerValue)] ? [original integerValue] : -1];
    SKSTLog(@"MODE %@ reading mode restored to the launch value %@ (%@)", [self scn], original ?: @"(none: More When Needed)", ok ? @"ok" : @"NOT CONFIRMED");
}

- (NSMenu *)fieldMenu {
    NSView *fieldView = [self barSubview:SKSTFieldID];
    return [fieldView isKindOfClass:[NSSearchField class]] ? [(NSSearchField *)fieldView searchMenuTemplate] : nil;
}

- (NSString *)readingMenuState {
    NSMenu *menu = [self fieldMenu];
    [menu update];
    NSMenuItem *more = [menu itemWithTag:SKSTReadingTagBase];
    NSMenuItem *passages = [menu itemWithTag:SKSTReadingTagBase + 1];
    return [NSString stringWithFormat:@"More When Needed %@, Passages Only %@ (+readingMode %ld)", [more state] == NSControlStateValueOn ? @"ON" : @"off", [passages state] == NSControlStateValueOn ? @"ON" : @"off", (long)[self reportedIntegerSetting:@"readingMode"]];
}

- (void)checkReadingMenu {
    NSMenu *menu = [self fieldMenu];
    [menu update];
    NSMutableArray *titles = [NSMutableArray array];
    for (NSMenuItem *item in [menu itemArray])
        [titles addObject:[item isSeparatorItem] ? @"—" : [NSString stringWithFormat:@"%@%@", [item title], [item tag] ? [NSString stringWithFormat:@"#%ld", (long)[item tag]] : @""]];
    SKSTLog(@"MENU %@ %@", [self scn], [titles componentsJoinedByString:@" | "]);
    NSMenuItem *header = nil;
    for (NSMenuItem *item in [menu itemArray]) {
        if ([[item title] isEqualToString:@"Reading"])
            header = item;
    }
    NSMenuItem *more = [menu itemWithTag:SKSTReadingTagBase];
    NSMenuItem *passages = [menu itemWithTag:SKSTReadingTagBase + 1];
    NSInteger readingIndex = more ? [menu indexOfItem:more] : -1;
    NSInteger imagesIndex = [menu indexOfItemWithTag:100];
    [self check:header != nil && [header isEnabled] == NO && [header action] == NULL name:@"reading-menu-header" detail:header ? [NSString stringWithFormat:@"\"%@\" enabled=%d", [header title], [header isEnabled]] : @"no \"Reading\" item"];
    [self check:[[more title] isEqualToString:@"More When Needed"] && [[passages title] isEqualToString:@"Passages Only"] && [more action] == NSSelectorFromString(@"selectReadingMode:") && [passages action] == [more action] name:@"reading-menu-items" detail:[NSString stringWithFormat:@"#300 \"%@\", #301 \"%@\"", [more title] ?: @"missing", [passages title] ?: @"missing"]];
    [self check:readingIndex >= 0 && imagesIndex >= 0 && readingIndex < imagesIndex name:@"reading-menu-above-page-images" detail:[NSString stringWithFormat:@"More When Needed at %ld, first Page Images item at %ld", (long)readingIndex, (long)imagesIndex]];
}

// Performs the Passages Only item as a click does; its action stores the
// mode, so the stored value is put back right after (launch-argument value
// set aside meanwhile, then restored).
- (void)chooseReadingItemThenRestore:(NSInteger)tag {
    NSMenu *menu = [self fieldMenu];
    [menu update];
    NSInteger index = [menu indexOfItemWithTag:tag];
    if (index < 0) {
        [self fail:@"reading-menu-choose" detail:[NSString stringWithFormat:@"no item #%ld", (long)tag]];
        return;
    }
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSString *domain = [[NSBundle mainBundle] bundleIdentifier];
    id stored = domain ? [[defaults persistentDomainForName:domain] objectForKey:SKSTReadingModeKey] : nil;
    [self setReadingMode:-1];
    [menu performActionForItemAtIndex:index];
    NSInteger chosen = [self reportedIntegerSetting:@"readingMode"];
    NSString *state = [self readingMenuState];
    if (stored)
        [defaults setObject:stored forKey:SKSTReadingModeKey];
    else
        [defaults removeObjectForKey:SKSTReadingModeKey];
    [self restoreReadingMode];
    SKSTLog(@"MENU %@ chose #%ld: +readingMode %ld, menu %@; stored value put back to %@; now +readingMode %ld", [self scn], (long)tag, (long)chosen, state, stored ?: @"(unset)", (long)[self reportedIntegerSetting:@"readingMode"]);
    [self check:chosen == tag - SKSTReadingTagBase && SKSTContains(state, @"Passages Only ON") name:@"reading-menu-choose-passages-only" detail:state];
}

- (void)buildToolScenarios {
    NSMutableArray *steps;

    // one round: status, note taken back, footer, map
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"watch the status label and the session" run:^(SKAskSelfTest *t) { [t startActivityRecorders]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-TOOLONE How do glaciers shape valleys, and how is the bakery's sourdough kept?" label:@"one tool round" timeout:20.0]];
    [steps addObject:[SKAskSelfTest action:@"status, note, answer, footer" run:^(SKAskSelfTest *t) {
        [t checkStatusShowedActivity:@"2"];
        [t checkNoteGone:@"Let me read pages 2 and 3 first"];
        [t checkTranscriptTailContains:@"terminal moraines" name:@"answer-from-fetched-pages"];
        [t checkReadFooterLinks:1 pages:@[@1, @2]];
        [t check:[t sessionToolRoundCount] == 1 name:@"tool-round-count-one" detail:[NSString stringWithFormat:@"toolRoundCount %ld", (long)[t sessionToolRoundCount]]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"tool-answer-read-footer"]];
    [steps addObject:[SKAskSelfTest action:@"away from the pages read" run:^(SKAskSelfTest *t) { [t goToPageIndex:5]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        SKSTLog(@"TOOLS %@ server: %@", [t scn], [t describeToolLoop]);
        [t check:[[[t serverToolLoop] objectForKey:@"map"] boolValue] name:@"map-sent-in-more-when-needed" detail:[t describeToolLoop]];
        [t check:[[[t serverToolLoop] objectForKey:@"rounds"] integerValue] == 2 name:@"two-requests-for-one-tool-round" detail:[t describeToolLoop]];
        [t checkToolResult:0 name:@"read_pages" error:NO check:@"read-pages-result"];
        NSArray *ranges = [t linkRangesAfterLabel:SKSTReadFooterText];
        if ([ranges count] > 0)
            [t clickLinkRange:[[ranges firstObject] rangeValue] what:@"the \"Claude also read\" link"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.0]];
    [steps addObject:[SKAskSelfTest action:@"the footer link went to the first page read" run:^(SKAskSelfTest *t) {
        [t check:[t currentPageIndex] == 1 name:@"read-footer-link-goes-to-page" detail:[NSString stringWithFormat:@"current page index %ld, expected 1", (long)[t currentPageIndex]]];
    }]];
    [self addScenario:@"tool-one-round" timeout:40.0 steps:steps];

    // two rounds, two calls in parallel; a citation into fetched text
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-TOOLTWO Read the section on the trades and tell me about the clock maker's trick." label:@"two tool rounds" timeout:20.0]];
    [steps addObject:[SKAskSelfTest action:@"answer, footer; click the first citation" run:^(SKAskSelfTest *t) {
        [t checkTranscriptTailContains:@"gridiron" name:@"answer-from-section-and-search"];
        [t checkReadFooterLinks:2 pages:@[@0, @2, @3]];
        [t goToPageIndex:6];
        if ([t clickFirstCitationOfLastAnswer] == NO)
            [t fail:@"citation-into-fetched-text-present" detail:@"no citation link in the answer"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"the citation revealed the fetched passage" run:^(SKAskSelfTest *t) {
        NSString *selection = [[[t pdfView] currentSelection] string] ?: @"";
        SKSTLog(@"INFO %@ after the citation: page index %ld, selection \"%@\"", [t scn], (long)[t currentPageIndex], SKSTOneLine(selection, 160));
        [t check:[t currentPageIndex] == 3 && SKSTContains(selection, @"gridiron") name:@"citation-into-fetched-text-reveals-passage" detail:[NSString stringWithFormat:@"page index %ld (expected 3), selection \"%@\"", (long)[t currentPageIndex], SKSTOneLine(selection, 100)]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        SKSTLog(@"TOOLS %@ server: %@", [t scn], [t describeToolLoop]);
        [t check:[[[t serverToolLoop] objectForKey:@"rounds"] integerValue] == 3 name:@"three-requests-for-two-tool-rounds" detail:[t describeToolLoop]];
        [t checkToolResult:0 name:@"read_section" error:NO check:@"read-section-result"];
        [t checkToolResult:1 name:@"search_document" error:NO check:@"search-result"];
        [t checkToolResult:2 name:@"read_pages" error:NO check:@"parallel-read-pages-result"];
    }]];
    [self addScenario:@"tool-two-rounds" timeout:45.0 steps:steps];

    // view_page: an image comes back; it joins the pages shown, not the pages read
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-TOOLVIEW Look at the rainfall chart and tell me the wettest month." label:@"view a page" timeout:20.0]];
    [steps addObject:[SKAskSelfTest action:@"pages shown, not read" run:^(SKAskSelfTest *t) {
        NSArray *images = [t lastAnswerArray:@"imagePageIndexes"];
        NSArray *read = [t lastAnswerArray:@"readPageIndexes"];
        [t check:[images containsObject:@6] name:@"viewed-page-joins-image-pages" detail:[NSString stringWithFormat:@"imagePageIndexes %@", [images componentsJoinedByString:@","] ?: @"nil"]];
        [t check:read != nil && [read count] == 0 && [[t linkRangesAfterLabel:SKSTReadFooterText] count] == 0 name:@"viewed-page-not-in-read-footer" detail:[NSString stringWithFormat:@"readPageIndexes %@", [read componentsJoinedByString:@","] ?: @"nil"]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        SKSTLog(@"TOOLS %@ server: %@", [t scn], [t describeToolLoop]);
        NSDictionary *r = [t toolResultAt:0];
        NSString *size = [[r objectForKey:@"image_sizes"] firstObject];
        NSArray *parts = [size componentsSeparatedByString:@"x"];
        NSInteger longEdge = [parts count] == 2 ? MAX([[parts objectAtIndex:0] integerValue], [[parts objectAtIndex:1] integerValue]) : 0;
        [t checkToolResult:0 name:@"view_page" error:NO check:@"view-page-result"];
        [t check:[[r objectForKey:@"images"] integerValue] == 1 && longEdge >= 1300 && longEdge <= 1500 name:@"view-page-image" detail:[NSString stringWithFormat:@"%@ image(s), size %@ (long edge 1300-1500 expected)", [r objectForKey:@"images"], size ?: @"-"]];
    }]];
    [self addScenario:@"tool-view-page" timeout:40.0 steps:steps];

    // bad input: an is_error result, then a good call, then the answer
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-TOOLBAD How does the escapement of the clock work?" label:@"bad tool input" timeout:20.0]];
    [steps addObject:[SKAskSelfTest action:@"recovered" run:^(SKAskSelfTest *t) {
        [t checkTranscriptTailContains:@"one tooth at a time" name:@"answer-after-bad-input"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        SKSTLog(@"TOOLS %@ server: %@", [t scn], [t describeToolLoop]);
        [t checkToolResult:0 name:@"read_pages" error:YES check:@"bad-input-is-error-result"];
        [t checkToolResult:1 name:@"read_pages" error:NO check:@"good-input-after-error"];
    }]];
    [self addScenario:@"tool-bad-input" timeout:40.0 steps:steps];

    // the round limit: the last allowed round answers
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-TOOLLIMIT Read everything about the tea before you answer." label:@"until the round limit" timeout:30.0]];
    [steps addObject:[SKAskSelfTest action:@"answered at the limit" run:^(SKAskSelfTest *t) {
        [t checkTranscriptTailContains:@"green tea" name:@"answer-at-round-limit"];
        NSInteger rounds = [t sessionToolRoundCount];
        [t check:rounds >= 5 && rounds <= 6 name:@"tool-round-count-at-limit" detail:[NSString stringWithFormat:@"toolRoundCount %ld (limit 6)", (long)rounds]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        SKSTLog(@"TOOLS %@ server: %@", [t scn], [t describeToolLoop]);
        id forced = [[t serverToolLoop] objectForKey:@"forced_round"];
        NSInteger rounds = [[[t serverToolLoop] objectForKey:@"rounds"] integerValue];
        [t check:[forced respondsToSelector:@selector(integerValue)] && [forced integerValue] >= 5 && [forced integerValue] <= 6 && rounds == [forced integerValue] + 1 name:@"last-round-forced-with-tool-choice-none" detail:[t describeToolLoop]];
    }]];
    [self addScenario:@"tool-round-limit" timeout:50.0 steps:steps];

    // a long text before the tool call stays in the answer
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-TOOLLONGNOTE How far do the terns fly, and why do stopovers matter?" label:@"long note" timeout:20.0]];
    [steps addObject:[SKAskSelfTest action:@"note kept before the answer" run:^(SKAskSelfTest *t) {
        NSString *segment = [t currentExchangeText];
        NSRange note = [segment rangeOfString:@"longest migration of any bird" options:NSLiteralSearch];
        NSRange answer = [segment rangeOfString:@"seventy thousand kilometres every year" options:NSLiteralSearch];
        [t check:note.location != NSNotFound && answer.location != NSNotFound && note.location < answer.location name:@"long-note-kept-before-answer" detail:[NSString stringWithFormat:@"note at %ld, answer at %ld (tail: %@)", note.location == NSNotFound ? -1L : (long)note.location, answer.location == NSNotFound ? -1L : (long)answer.location, SKSTTail(segment, 160)]];
    }]];
    [self addScenario:@"tool-long-note-kept" timeout:35.0 steps:steps];

    // a short note taken back while the reader scrolled up and selected in it
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask" run:^(SKAskSelfTest *t) { [t askWithButton:@"SKTEST-TOOLNOTE How is the clock's weight wound and what does it drive?"]; }]];
    [steps addObject:[SKAskSelfTest wait:@"the note is shown" timeout:10.0 required:YES until:^BOOL(SKAskSelfTest *t) { return SKSTContains([t currentExchangeText], @"scroll and select in"); }]];
    [steps addObject:[SKAskSelfTest action:@"scroll up and select inside the note" run:^(SKAskSelfTest *t) {
        NSTextView *textView = [t answerTextView];
        NSString *text = [textView string] ?: @"";
        NSRange inNote = [text rangeOfString:@"scroll and select in" options:NSLiteralSearch | NSBackwardsSearch];
        [textView scrollRangeToVisible:NSMakeRange(0, 0)];
        if (inNote.location != NSNotFound)
            [textView setSelectedRange:NSMakeRange(inNote.location, [text length] - inNote.location)];
        SKSTLog(@"NOTE %@ selected %@ of %lu characters, scrolled to %@", [t scn], NSStringFromRange([textView selectedRange]), (unsigned long)[text length], NSStringFromRect([[[textView enclosingScrollView] contentView] bounds]));
    }]];
    [steps addObject:[SKAskSelfTest wait:@"the note is taken back" timeout:10.0 required:YES until:^BOOL(SKAskSelfTest *t) { return SKSTContains([t currentExchangeText], @"scroll and select in") == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.3]];
    [steps addObject:[SKAskSelfTest action:@"selection and scroll after the shrink" run:^(SKAskSelfTest *t) {
        NSTextView *textView = [t answerTextView];
        NSUInteger length = [[textView string] length];
        NSRange selection = [textView selectedRange];
        NSClipView *clip = [[textView enclosingScrollView] contentView];
        NSRect bounds = [clip bounds];
        CGFloat maxY = MAX(0.0, NSHeight([[clip documentView] frame]) - NSHeight(bounds));
        SKSTLog(@"NOTE %@ after the shrink: %lu characters, selection %@, clip bounds %@, document height %.1f", [t scn], (unsigned long)length, NSStringFromRange(selection), NSStringFromRect(bounds), NSHeight([[clip documentView] frame]));
        [t check:NSMaxRange(selection) <= length name:@"selection-inside-text-after-note-taken-back" detail:[NSString stringWithFormat:@"selection %@, text length %lu", NSStringFromRange(selection), (unsigned long)length]];
        [t check:NSMinY(bounds) >= -1.0 && NSMinY(bounds) <= maxY + 1.0 name:@"scroll-position-valid-after-note-taken-back" detail:[NSString stringWithFormat:@"clip origin y %.1f, allowed 0 to %.1f", NSMinY(bounds), maxY]];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"answer finished" timeout:15.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t answerFinished]; }]];
    [steps addObject:[SKAskSelfTest action:@"after the answer" run:^(SKAskSelfTest *t) {
        [t afterAnswer];
        [t checkNoteGone:@"scroll and select in"];
        [t checkTranscriptTailContains:@"great wheel" name:@"answer-after-note-taken-back"];
    }]];
    [self addScenario:@"tool-note-taken-back" timeout:45.0 steps:steps];

    // Esc while a tool round is under way: stops cleanly, nothing more is sent
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"ask" run:^(SKAskSelfTest *t) { [t askWithButton:@"SKTEST-TOOLSLOW How should green tea be brewed?"]; }]];
    // the count must come from a query made for this question: a value left
    // from an earlier question satisfied this wait in the first Mac run
    [steps addObject:[SKAskSelfTest action:@"forget the last request count" run:^(SKAskSelfTest *t) { [t setServerCount:-1]; }]];
    [steps addObject:[SKAskSelfTest wait:@"the server has the follow-up request" timeout:12.0 required:YES until:^BOOL(SKAskSelfTest *t) {
        if ([t countInFlight] == NO && [t serverCount] < 2)
            [t queryServerCount];
        return [t countInFlight] == NO && [t serverCount] >= 2;
    }]];
    [steps addObject:[SKAskSelfTest action:@"what the capture should show" run:^(SKAskSelfTest *t) {
        NSView *status = [t barSubview:SKSTStatusLabelID];
        NSString *text = [status isKindOfClass:[NSTextField class]] ? [(NSTextField *)status stringValue] : nil;
        SKSTLog(@"SCREEN %@ tool-round-reading: %ld requests for the question; status label shown=%d \"%@\"; busy=%d", [t scn], (long)[t serverCount], [t viewIsShown:status], SKSTOneLine(text ?: @"", 120), [t isBusy]);
    }]];
    // the follow-up response waits 8 s: time for a capture of the bar while it reads
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"tool-round-reading"]];
    [steps addObject:[SKAskSelfTest action:@"press Esc in the field" run:^(SKAskSelfTest *t) {
        [t endStreamPhase];
        [t setKeyWasBusy:[t isBusy]];
        [t focus:@"field"];
        [t setKeyPath:[t sendKey:@"\x1b" keyCode:53 modifiers:0]];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"stopped cleanly" run:^(SKAskSelfTest *t) {
        NSString *segment = [t currentExchangeText];
        BOOL busy = [t isBusy];
        SKSTLog(@"KEY %@ Esc during a tool round via %@: was busy %d, now busy %d, bar shown %d; tail %@", [t scn], [t keyPath], [t keyWasBusy], busy, [t barIsInWindow], SKSTTail(segment, 120));
        [t check:[t keyWasBusy] && busy == NO && [t barIsInWindow] name:@"esc-during-tool-round-stops" detail:[NSString stringWithFormat:@"was busy %d, now busy %d, bar shown %d", [t keyWasBusy], busy, [t barIsInWindow]]];
        [t check:SKSTContains(segment, @"Reading the tea page") == NO && SKSTContains(segment, @"brewed below boiling") == NO name:@"esc-during-tool-round-leaves-no-note" detail:SKSTTail(segment, 160)];
        if (busy)
            [t stopAnswerInFlight:@"after the Esc check"];
    }]];
    [steps addObject:[SKAskSelfTest sleep:2.0]];
    [steps addObjectsFromArray:[SKAskSelfTest expectRequests:2 why:@"Esc stops the loop: no further round"]];
    [self addScenario:@"tool-esc-during-round" timeout:40.0 steps:steps];

    // the Reading menu
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"the Reading group" run:^(SKAskSelfTest *t) {
        [t checkReadingMenu];
        NSString *before = [t readingMenuState];
        [t setReadingMode:1];
        NSString *passages = [t readingMenuState];
        [t restoreReadingMode];
        NSString *after = [t readingMenuState];
        [t check:SKSTContains(before, @"More When Needed ON") && SKSTContains(before, @"Passages Only off") && SKSTContains(passages, @"Passages Only ON") && SKSTContains(passages, @"More When Needed off") && SKSTContains(after, @"More When Needed ON") name:@"reading-menu-checkmark-follows-mode" detail:[NSString stringWithFormat:@"mode 0: %@; mode 1: %@; back: %@", before, passages, after]];
        [t chooseReadingItemThenRestore:SKSTReadingTagBase + 1];
    }]];
    [self addScenario:@"reading-menu" timeout:15.0 steps:steps];

    // Passages Only: no map, no tools (the round-5 request)
    steps = [NSMutableArray arrayWithArray:[SKAskSelfTest ensureIdleBarOpen]];
    [steps addObject:[SKAskSelfTest action:@"Passages Only" run:^(SKAskSelfTest *t) {
        if ([t setReadingMode:1] == NO)
            [t skipScenario:@"could not set the reading mode (see the MODE line)"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-SHORT SKEXPECT-NOTOOLS SKEXPECT-BRIEF How was the lighthouse at Corran Point kept burning?" label:@"passages only" timeout:12.0]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        NSDictionary *loop = [t serverToolLoop];
        SKSTLog(@"TOOLS %@ server: %@", [t scn], [t describeToolLoop]);
        [t check:loop != nil && [[loop objectForKey:@"map"] boolValue] == NO && [[loop objectForKey:@"tools"] count] == 0 && [[loop objectForKey:@"rounds"] integerValue] == 1 name:@"passages-only-sends-no-map-or-tools" detail:[t describeToolLoop]];
    }]];
    [steps addObject:[SKAskSelfTest action:@"More When Needed again" run:^(SKAskSelfTest *t) { [t restoreReadingMode]; }]];
    [self addScenario:@"passages-only" timeout:30.0 steps:steps];
}

#pragma mark Many pinned pages (round 6 follow-up)

- (NSView *)pinnedSection {
    return [self windowViewWithIdentifier:SKSTPinnedSectionID];
}

- (NSScrollView *)pinnedScrollView {
    return [[self pagesTableView] enclosingScrollView];
}

// The pane (the left side controller's sideView), window coordinates from the top left.
- (NSRect)paneSideRect {
    NSView *side = nil;
    @try {
        id value = [[[self windowController] valueForKey:@"leftSideController"] valueForKey:@"sideView"];
        side = [value isKindOfClass:[NSView class]] ? value : nil;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ leftSideController.sideView raised %@", [self scn], SKSTOneLine([exception description], 200));
    }
    return [self windowRectOfView:side];
}

// Points inside the pinned section, window coordinates from the top left:
// three across, at a third and two thirds of its height.
- (NSArray<NSValue *> *)pinnedProbePoints {
    NSRect r = [self windowRectOfView:[self pinnedSection]];
    NSMutableArray *points = [NSMutableArray array];
    if (SKSTIsNaN(NSMinX(r)))
        return points;
    for (NSNumber *fy in @[@0.33, @0.67]) {
        for (NSNumber *fx in @[@0.2, @0.5, @0.8])
            [points addObject:[NSValue valueWithPoint:NSMakePoint(NSMinX(r) + [fx doubleValue] * NSWidth(r), NSMinY(r) + [fy doubleValue] * NSHeight(r))]];
    }
    return points;
}

- (NSView *)hitViewAtTopLeftPoint:(NSPoint)p {
    NSWindow *w = [self window];
    NSView *frameView = [[w contentView] superview] ?: [w contentView];
    return [frameView hitTest:NSMakePoint(p.x, NSHeight([w frame]) - p.y)];
}

// Each probe point's hit view lies in the pinned section and not in the thumbnails.
- (BOOL)pinnedHitsOnTop:(NSString **)description {
    NSView *section = [self pinnedSection];
    NSTableView *thumbs = [self thumbnailTable];
    BOOL all = [[self pinnedProbePoints] count] > 0;
    NSMutableArray *notes = [NSMutableArray array];
    for (NSValue *value in [self pinnedProbePoints]) {
        NSView *hit = [self hitViewAtTopLeftPoint:[value pointValue]];
        BOOL inSection = hit && section && [hit isDescendantOf:section];
        BOOL inThumbs = hit && thumbs && [hit isDescendantOf:thumbs];
        if (inSection == NO || inThumbs)
            all = NO;
        [notes addObject:[NSString stringWithFormat:@"%@ -> %@%@", NSStringFromPoint([value pointValue]), [hit className] ?: @"nil", inThumbs ? @" (THUMBNAILS)" : (inSection ? @"" : @" (outside the section)")]];
    }
    if (description)
        *description = [notes componentsJoinedByString:@"; "];
    return all;
}

static NSInteger SKSTLargestColourDifference(NSArray<NSString *> *a, NSArray<NSString *> *b) {
    if ([a count] == 0 || [a count] != [b count])
        return 999;
    NSInteger worst = 0;
    for (NSUInteger i = 0; i < [a count]; i++) {
        NSArray *x = [[a objectAtIndex:i] componentsSeparatedByString:@","], *y = [[b objectAtIndex:i] componentsSeparatedByString:@","];
        if ([x count] != 3 || [y count] != 3)
            return 999;
        for (NSUInteger c = 0; c < 3; c++)
            worst = MAX(worst, labs([[x objectAtIndex:c] integerValue] - [[y objectAtIndex:c] integerValue]));
    }
    return worst;
}

// Scroll-wheel events built from Quartz events (line units, the pointer over
// the section) and handed to the view under that point, which passes them up
// its responder chain to its scroll view, as the window would. They are not
// posted to the window server: that would need permissions and move the
// runner's real pointer. Returns whether the pinned list moved.
- (void)wheelPinnedListBy:(int32_t)lines times:(NSUInteger)times {
    NSScrollView *scroll = [self pinnedScrollView];
    NSArray *points = [self pinnedProbePoints];
    if (scroll == nil || [points count] < 2) {
        SKSTLog(@"WARN %@ no pinned list to scroll", [self scn]);
        return;
    }
    NSPoint p = [[points objectAtIndex:1] pointValue];
    NSView *hit = [self hitViewAtTopLeftPoint:p];
    NSWindow *w = [self window];
    NSRect screenRect = [w convertRectToScreen:NSMakeRect(p.x, NSHeight([w frame]) - p.y, 1.0, 1.0)];
    CGFloat mainHeight = NSHeight([[[NSScreen screens] firstObject] frame]);
    CGPoint global = CGPointMake(NSMinX(screenRect), mainHeight - NSMinY(screenRect));
    CGFloat before = NSMinY([[scroll contentView] bounds]);
    NSEvent *last = nil;
    for (NSUInteger i = 0; i < times; i++) {
        CGEventRef cg = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, lines);
        if (cg == NULL)
            break;
        CGEventSetLocation(cg, global);
        NSEvent *event = [NSEvent eventWithCGEvent:cg];
        CFRelease(cg);
        if (event == nil)
            break;
        last = event;
        [hit scrollWheel:event];
    }
    SKSTLog(@"WHEEL %@ %lu scroll-wheel event(s) of %d line(s) handed to %@ at %@ (deltaY %.1f, precise %d); pinned clip y %.1f before (right after: %.1f)", [self scn], (unsigned long)times, lines, [hit className] ?: @"nil", NSStringFromPoint(p), last ? [last deltaY] : 0.0, last ? [last hasPreciseScrollingDeltas] : -1, before, NSMinY([[scroll contentView] bounds]));
}

- (NSString *)describePinnedScroll {
    NSScrollView *scroll = [self pinnedScrollView];
    NSTableView *table = [self pagesTableView];
    NSRect visible = [table visibleRect];
    return [NSString stringWithFormat:@"pinned %@; clip %@ of document height %.1f; row 0 %@, row %ld %@ (table visible %@)", SKSTFrameString([self windowRectOfView:[self pinnedSection]]),
            NSStringFromRect([[scroll contentView] bounds]), NSHeight([[scroll documentView] frame]),
            NSContainsRect(visible, [table rectOfRow:0]) ? @"visible" : (NSIntersectsRect(visible, [table rectOfRow:0]) ? @"partly visible" : @"hidden"),
            (long)[table numberOfRows] - 1, NSContainsRect(visible, [table rectOfRow:[table numberOfRows] - 1]) ? @"visible" : (NSIntersectsRect(visible, [table rectOfRow:[table numberOfRows] - 1]) ? @"partly visible" : @"hidden"),
            NSStringFromRect(visible)];
}

- (void)scrollThumbnailsToTop {
    NSScrollView *scroll = [[self thumbnailTable] enclosingScrollView];
    NSClipView *clip = [scroll contentView];
    if (clip == nil)
        return;
    NSPoint origin = [clip bounds].origin;
    origin.y = [clip isFlipped] ? -[scroll contentInsets].top : 0.0;
    [clip scrollToPoint:origin];
    [scroll reflectScrolledClipView:clip];
}

// The first document thumbnail row whose middle lies below the section and
// inside the thumbnails' scroll view (clear of the section).
- (NSInteger)thumbnailRowBelowPinned {
    NSTableView *thumbs = [self thumbnailTable];
    NSRect pinned = [self windowRectOfView:[self pinnedSection]];
    NSRect scroll = [self windowRectOfView:[thumbs enclosingScrollView]];
    for (NSInteger row = 0; row < [thumbs numberOfRows]; row++) {
        CGFloat midY = NSMidY([self windowRectOfThumbnailRow:row]);
        if (midY > NSMaxY(pinned) + 10.0 && midY < NSMaxY(scroll) - 10.0)
            return row;
    }
    return -1;
}

// A thumbnail row in window coordinates from the top left.
- (NSRect)windowRectOfThumbnailRow:(NSInteger)row {
    NSTableView *thumbs = [self thumbnailTable];
    NSWindow *w = [self window];
    if (thumbs == nil || row < 0 || row >= [thumbs numberOfRows])
        return NSMakeRect(NAN, NAN, NAN, NAN);
    NSRect r = [thumbs convertRect:[thumbs rectOfRow:row] toView:nil];
    return NSMakeRect(NSMinX(r), NSHeight([w frame]) - NSMaxY(r), NSWidth(r), NSHeight(r));
}

- (void)buildManyPinnedPagesScenario {
    NSMutableArray *steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    for (NSUInteger i = 1; i <= 3; i++) {
        // round 10: titles of their own (SKTITLE-setN), or the same title replaces the page
        NSString *twoPagesQ = [NSString stringWithFormat:@"SKTEST-PAGETWO SKTITLE-set%lu SKEXPECT-PAGEPROMPT Put the pendulum and the glacier valley on pages for me.", (unsigned long)i];
        [steps addObjectsFromArray:[SKAskSelfTest askAndWait:twoPagesQ label:[NSString stringWithFormat:@"two pages, %lu of 3", (unsigned long)i] timeout:15.0]];
        [steps addObject:[SKAskSelfTest waitForWorkPages:2 * i]];
    }
    [steps addObject:[SKAskSelfTest action:@"left pane open, the third tab" run:^(SKAskSelfTest *t) {
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
    }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane open" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen]; }]];
    [steps addObject:[SKAskSelfTest action:@"select the third tab" run:^(SKAskSelfTest *t) {
        if ([[t leftPaneTabs] selectedSegment] != 2)
            [t selectLeftPaneTab:2];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"six rows, the section by the page count, thumbnails at the top" run:^(SKAskSelfTest *t) {
        NSInteger rows = [t pagesRowCount];
        NSRect pinned = [t windowRectOfView:[t pinnedSection]];
        NSRect pane = [t paneSideRect];
        NSScrollView *pinnedScroll = [t pinnedScrollView];
        CGFloat documentHeight = NSHeight([[pinnedScroll documentView] frame]);
        CGFloat visibleHeight = NSHeight([[pinnedScroll contentView] bounds]);
        // round 10 (the user's rule, no 45% limit): the section is as tall as
        // min(document pages, rows) whole rows plus the hairline, or the whole
        // pane below its top bar if that does not fit (hairline hidden, scrolls)
        NSTableView *table = [t pagesTableView];
        NSUInteger documentPages = [[[t pdfView] document] pageCount];
        NSInteger shownRows = MIN((NSInteger)documentPages, rows);
        // round 10, final rule (-[SKAskPagesListController ...], lead's note b):
        // all rows showing: the table's whole height (padding above the first
        // and below the last) + 1; more rows than the document has pages: the
        // bottom of the last row shown + 1 (padding above only), scrolling;
        // either too tall for the room left under the pane's top bar: that room
        CGFloat rowsHeight = 0.0;
        if (rows > 0 && rows <= (NSInteger)documentPages)
            rowsHeight = NSMaxY([table rectOfRow:rows - 1]) + NSMinY([table rectOfRow:0]);
        else if (shownRows > 0)
            rowsHeight = NSMaxY([table rectOfRow:shownRows - 1]);
        CGFloat available = NSMaxY(pane) - NSMinY(pinned);   // from the section's top (under the pane's top bar) to the pane's bottom
        BOOL full = rowsHeight + 1.0 >= available - 0.5;
        CGFloat expected = full ? available : rowsHeight + 1.0;
        [t setSectionFull:full];
        SKSTLog(@"PINNED %@ %ld rows (document %lu pages); section %@; pane below its top bar %@; %ld rows need %.1f + 1; expected %.1f (%@); pinned document %.1f, visible %.1f; %@", [t scn], (long)rows, (unsigned long)documentPages, SKSTFrameString(pinned), SKSTFrameString(pane), (long)shownRows, rowsHeight, expected, full ? @"the whole pane, scrolling" : @"whole rows and the hairline", documentHeight, visibleHeight, [t describePinnedScroll]);
        [t check:rows == 6 name:@"six-pinned-rows" detail:[NSString stringWithFormat:@"%ld rows; %@", (long)rows, [t describeWorkPages]]];
        [t check:fabs(NSHeight(pinned) - expected) <= 1.5 name:@"pinned-section-height-by-page-count" detail:[NSString stringWithFormat:@"section %.1f high, expected %.1f (%@)", NSHeight(pinned), expected, full ? [NSString stringWithFormat:@"the room under the pane's top bar: pane bottom %.1f - section top %.1f", NSMaxY(pane), NSMinY(pinned)] : [NSString stringWithFormat:@"%ld rows (+ padding) + hairline", (long)shownRows]]];
        if (full)
            [t check:documentHeight > visibleHeight + 1.0 name:@"pinned-list-scrolls-when-it-fills-the-pane" detail:[NSString stringWithFormat:@"rows need %.1f, %.1f visible", documentHeight, visibleHeight]];
        [t scrollThumbnailsToTop];
        [[t pagesTableView] scrollRowToVisible:0];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.4]];
    [steps addObject:[SKAskSelfTest action:@"document thumbnails below the section" run:^(SKAskSelfTest *t) {
        NSRect pinned = [t windowRectOfView:[t pinnedSection]];
        NSRect scroll = [t windowRectOfView:[[t thumbnailTable] enclosingScrollView]];
        NSRect first = [t windowRectOfThumbnailRow:0];
        NSRect second = [t windowRectOfThumbnailRow:1];
        SKSTLog(@"PINNED %@ thumbnails at the top: row 0 %@, row 1 %@; section bottom %.1f; thumbnails' scroll view bottom %.1f", [t scn], SKSTFrameString(first), SKSTFrameString(second), NSMaxY(pinned), NSMaxY(scroll));
        if ([t sectionFull]) {
            // no sliver of thumbnails under a section that fills the pane
            [t check:NSMaxY(pinned) >= NSMaxY(scroll) - 1.0 name:@"full-section-leaves-no-sliver" detail:[NSString stringWithFormat:@"section bottom %.1f, thumbnails' bottom %.1f", NSMaxY(pinned), NSMaxY(scroll)]];
            return;
        }
        [t check:NSMinY(first) >= NSMaxY(pinned) - 0.5 && NSMaxY(first) <= NSMaxY(scroll) + 0.5 name:@"first-thumbnail-fully-visible-under-cap" detail:[NSString stringWithFormat:@"row 0 %.1f-%.1f, section bottom %.1f, pane bottom %.1f", NSMinY(first), NSMaxY(first), NSMaxY(pinned), NSMaxY(scroll)]];
        [t check:NSMinY(second) < NSMaxY(scroll) - 10.0 name:@"another-thumbnail-visible-under-cap" detail:[NSString stringWithFormat:@"row 1 starts at %.1f, pane bottom %.1f", NSMinY(second), NSMaxY(scroll)]];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-many-pinned-top"]];
    [steps addObject:[SKAskSelfTest action:@"scroll the pinned list with the wheel" run:^(SKAskSelfTest *t) {
        [t setSettleRect:[t windowRectOfView:[t pinnedSection]]];
        [t setStreamWindowFrame:[[[[t thumbnailTable] enclosingScrollView] contentView] bounds]];
        [t setPinnedClipBeforeWheel:NSMinY([[[t pinnedScrollView] contentView] bounds])];
        [t wheelPinnedListBy:-5 times:8];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"did the wheel move it?" run:^(SKAskSelfTest *t) {
        CGFloat now = NSMinY([[[t pinnedScrollView] contentView] bounds]);
        if (fabs(now - [t pinnedClipBeforeWheel]) <= 0.5) {
            SKSTLog(@"WHEEL %@ the scroll-wheel events did not move the pinned list (clip y %.1f); scrolling it programmatically instead (FALLBACK)", [t scn], now);
            [[t pagesTableView] scrollRowToVisible:[t pagesRowCount] - 1];
        } else {
            SKSTLog(@"WHEEL %@ the scroll-wheel events moved the pinned list: clip y %.1f -> %.1f (no fallback)", [t scn], [t pinnedClipBeforeWheel], now);
        }
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.4]];
    [steps addObject:[SKAskSelfTest action:@"last row visible, nothing else moved" run:^(SKAskSelfTest *t) {
        NSTableView *table = [t pagesTableView];
        NSRect visible = [table visibleRect];
        NSInteger last = [table numberOfRows] - 1;
        NSRect pinned = [t windowRectOfView:[t pinnedSection]];
        NSRect thumbClip = [[[[t thumbnailTable] enclosingScrollView] contentView] bounds];
        SKSTLog(@"PINNED %@ after the wheel: %@; thumbnails' clip %@ (was %@)", [t scn], [t describePinnedScroll], NSStringFromRect(thumbClip), NSStringFromRect([t streamWindowFrame]));
        // round 10 (lead's correction): all rows fit -> the clip stays at 0;
        // otherwise it scrolls like any list, 0 to (document height - clip height)
        NSRect clipBounds = [[[t pinnedScrollView] contentView] bounds];
        CGFloat clipY = NSMinY(clipBounds);
        CGFloat documentHeight = NSHeight([[[t pinnedScrollView] documentView] frame]);
        CGFloat maxY = MAX(documentHeight - NSHeight(clipBounds), 0.0);
        BOOL allFit = last < 0 || NSMaxY([table rectOfRow:last]) <= NSHeight(clipBounds) + 0.5;
        SKSTLog(@"PINNED %@ clip y %.1f of 0-%.1f (document %.1f, clip %.1f); all rows fit %d; row tops %@", [t scn], clipY, maxY, documentHeight, NSHeight(clipBounds), allFit, [t rowTopsOf:table]);
        if (allFit)
            [t check:fabs(clipY) <= 0.5 name:@"pinned-list-fixed-when-all-rows-fit" detail:[NSString stringWithFormat:@"clip y %.1f (0 expected; nothing may move it)", clipY]];
        else {
            [t check:clipY >= -0.5 && clipY <= maxY + 0.5 name:@"pinned-clip-within-its-range" detail:[NSString stringWithFormat:@"clip y %.1f, range 0-%.1f", clipY, maxY]];
            [t check:last >= 0 && NSContainsRect(NSInsetRect(visible, 0.0, -0.5), [table rectOfRow:last]) && NSIntersectsRect(visible, [table rectOfRow:0]) == NO name:@"pinned-list-scrolls-to-last-row" detail:[t describePinnedScroll]];
        }
        [t check:NSEqualRects(pinned, [t settleRect]) name:@"pinned-section-frame-unchanged-by-its-scroll" detail:[NSString stringWithFormat:@"%@, was %@", SKSTFrameString(pinned), SKSTFrameString([t settleRect])]];
        [t check:fabs(NSMinY(thumbClip) - NSMinY([t streamWindowFrame])) <= 0.5 name:@"thumbnails-unmoved-by-pinned-scroll" detail:[NSString stringWithFormat:@"thumbnails' clip y %.1f, was %.1f", NSMinY(thumbClip), NSMinY([t streamWindowFrame])]];
        // "stays on top" baseline: what the section shows with nothing under it
        [t setPaintPoints:[t pinnedProbePoints]];
        [t setPaintBefore:[t paintSamplesAt:[t paintPoints]]];
        [t setHeightBeforeDrag:NSMinY([[[t pinnedScrollView] contentView] bounds])];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-many-pinned-end"]];
    [steps addObject:[SKAskSelfTest action:@"scroll the document thumbnails under the section" run:^(SKAskSelfTest *t) { [t scrollThumbnailsBy:400.0]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"the section stays on top, unmoved" run:^(SKAskSelfTest *t) {
        NSRect pinned = [t windowRectOfView:[t pinnedSection]];
        CGFloat pinnedY = NSMinY([[[t pinnedScrollView] contentView] bounds]);
        NSRect first = [t windowRectOfThumbnailRow:0];
        SKSTLog(@"PINNED %@ thumbnails scrolled by 400: row 0 now %@ (under the section: %d)", [t scn], SKSTFrameString(first), NSMaxY(first) > NSMinY(pinned));
        [t check:NSEqualRects(pinned, [t settleRect]) && fabs(pinnedY - [t heightBeforeDrag]) <= 0.5 name:@"thumbnail-scroll-leaves-section-alone" detail:[NSString stringWithFormat:@"section %@ (was %@), pinned clip y %.1f (was %.1f)", SKSTFrameString(pinned), SKSTFrameString([t settleRect]), pinnedY, [t heightBeforeDrag]]];
        NSString *hits = nil;
        BOOL onTop = [t pinnedHitsOnTop:&hits];
        SKSTLog(@"PINNED %@ hit tests: %@", [t scn], hits);
        [t check:onTop name:@"pinned-section-gets-the-clicks" detail:hits ?: @"no points"];
        NSArray *now = [t paintSamplesAt:[t paintPoints]];
        NSInteger difference = SKSTLargestColourDifference([t paintBefore], now);
        SKSTLog(@"PINNED %@ colours inside the section before: %@; after: %@ (largest difference %ld)", [t scn], [[t paintBefore] componentsJoinedByString:@" "], [now componentsJoinedByString:@" "], (long)difference);
        [t check:difference <= 16 name:@"pinned-section-paints-over-thumbnails" detail:[NSString stringWithFormat:@"largest colour difference %ld (16 allowed) at %lu points", (long)difference, (unsigned long)[now count]]];
        [t setPageUnderTest:[[t sessionWorkPages] count] >= 6 ? [[t sessionWorkPages] objectAtIndex:5] : nil];
        [t clickPagesRow:[t pagesRowCount] - 1];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"the sixth page in the overlay; click a document thumbnail" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t pageUnderTest] && [t displayedWorkPage] == [t pageUnderTest] name:@"last-pinned-row-opens-sixth-page" detail:[NSString stringWithFormat:@"shown=%d displayed %@ (%@)", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil", [[t sessionWorkPages] indexOfObject:[t displayedWorkPage]] == NSNotFound ? @"not a session page" : [NSString stringWithFormat:@"page %lu", (unsigned long)[[t sessionWorkPages] indexOfObject:[t displayedWorkPage]] + 1]]];
        NSInteger row = [t thumbnailRowBelowPinned];
        SKSTLog(@"PINNED %@ clicking document thumbnail row %ld (clear of the section)", [t scn], (long)row);
        if (row >= 0)
            [t clickTable:[t thumbnailTable] row:row];
        [t setHeightAfterDrag:row];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"if the click could not reach the thumbnail, select it" run:^(SKAskSelfTest *t) {
        NSInteger row = (NSInteger)[t heightAfterDrag];
        NSTableView *thumbs = [t thumbnailTable];
        NSRect rect = [t windowRectOfThumbnailRow:row];
        NSView *hit = row >= 0 ? [t hitViewAtTopLeftPoint:NSMakePoint(NSMidX(rect), NSMidY(rect))] : nil;
        NSEvent *probe = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:NSZeroPoint modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime] windowNumber:[[t window] windowNumber] context:nil eventNumber:0 clickCount:1 pressure:1.0f];
        if ([t overlayIsShown] && hit && probe && [thumbs selectedRow] != row) {
            [t noteUnselectingClickOn:hit row:row];
            [thumbs selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
        }
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"overlay closed; clean up" run:^(SKAskSelfTest *t) {
        if ((NSInteger)[t heightAfterDrag] < 0)
            SKSTLog(@"INFO %@ no document thumbnail is clear of the section (it fills the pane, %@): document-thumbnail-closes-sixth-page is left out here; S55 and S73 click a thumbnail with the section short", [t scn], SKSTFrameString([t windowRectOfView:[t pinnedSection]]));
        else
            [t check:[t overlayIsShown] == NO name:@"document-thumbnail-closes-sixth-page" detail:[NSString stringWithFormat:@"overlay shown=%d", [t overlayIsShown]]];
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t scrollThumbnailsToTop];
        [t newConversationSkippingIfMissing:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [self addScenario:@"pages-many-pinned" timeout:90.0 steps:steps];
}

#pragma mark Round 7: Find opens the contents pane too

- (BOOL)findBarIsShown {
    NSViewController *controller = [self findController];
    NSView *view = [controller isKindOfClass:[NSViewController class]] && [controller isViewLoaded] ? [controller view] : nil;
    return view && [view window] == [self window] && [view isHiddenOrHasHiddenAncestor] == NO;
}

- (void)removeFindBar {
    id controller = [self findController];
    SKSTLog(@"STEP %@ remove the Find bar (shown=%d, pane open=%d)", [self scn], [self findBarIsShown], [self leftPaneOpen]);
    if ([controller respondsToSelector:@selector(remove:)])
        [controller remove:nil];
}

// The left pane's split view item: its `collapsed` is observed during a swap.
- (id)leftPaneSplitViewItem {
    @try {
        id split = [[self windowController] valueForKey:@"splitViewController"];
        id items = [split respondsToSelector:@selector(splitViewItems)] ? [split splitViewItems] : nil;
        return [items isKindOfClass:[NSArray class]] ? [(NSArray *)items firstObject] : nil;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ splitViewController raised %@", [self scn], SKSTOneLine([exception description], 200));
        return nil;
    }
}

// Watches the pane across a swap two ways: every change of the split view
// item's `collapsed` (KVO, so a close and reopen within one pass is still
// seen), and -leftSidePaneIsOpen sampled every 10 ms in all run-loop modes.
- (void)startPaneWatch {
    [[self paneCollapseRecorder] stop];
    [self setPaneCollapseRecorder:[[SKSTValueRecorder alloc] initWithObject:[self leftPaneSplitViewItem] keyPath:@"collapsed"]];
    [self setPaneWatchSamples:0];
    [self setPaneWatchClosedSamples:0];
    [[self paneWatchTimer] invalidate];
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.01 target:self selector:@selector(paneWatchTick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [self setPaneWatchTimer:timer];
}

- (void)paneWatchTick:(NSTimer *)timer {
    [self setPaneWatchSamples:[self paneWatchSamples] + 1];
    if ([self leftPaneOpen] == NO)
        [self setPaneWatchClosedSamples:[self paneWatchClosedSamples] + 1];
}

- (void)stopPaneWatchAndCheck:(NSString *)name {
    [[self paneWatchTimer] invalidate];
    [self setPaneWatchTimer:nil];
    NSArray *values = [[[self paneCollapseRecorder] values] copy] ?: @[];
    [[self paneCollapseRecorder] stop];
    [self setPaneCollapseRecorder:nil];
    BOOL collapsedSeen = [values containsObject:@"1"];
    NSString *detail = [NSString stringWithFormat:@"split view item collapsed values [%@]; %lu of %lu samples closed; open now %d", [values componentsJoinedByString:@","], (unsigned long)[self paneWatchClosedSamples], (unsigned long)[self paneWatchSamples], [self leftPaneOpen]];
    SKSTLog(@"PANE %@ %@: %@", [self scn], name, detail);
    [self check:collapsedSeen == NO && [self paneWatchClosedSamples] == 0 && [self leftPaneOpen] name:name detail:detail];
}

+ (NSArray<SKSTStep> *)closeAllBars {
    return @[
        [self action:@"no bar" run:^(SKAskSelfTest *t) {
            [t setExpectBar:NO];
            if ([t barIsInWindow])
                [[t askController] remove:nil];
            if ([t findBarIsShown])
                [t removeFindBar];
        }],
        [self wait:@"no bar shown" timeout:4.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO && [t findBarIsShown] == NO; }],
        [self sleep:0.5]];
}

+ (NSArray<SKSTStep> *)paneClosed {
    return @[
        [self action:@"pane closed" run:^(SKAskSelfTest *t) { if ([t leftPaneOpen]) [t toggleLeftPane]; }],
        [self wait:@"left pane closed" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen] == NO; }],
        [self sleep:0.3]];
}

+ (NSArray<SKSTStep> *)showFind:(NSString *)label {
    return @[
        [self action:[@"show the Find bar " stringByAppendingString:label] run:^(SKAskSelfTest *t) { [t setExpectBar:NO]; [[t windowController] showFindBar]; }],
        [self wait:@"Find bar shown" timeout:4.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t findBarIsShown] && [t barIsInWindow] == NO; }],
        [self sleep:0.6]];
}

+ (NSArray<SKSTStep> *)removeFind:(NSString *)label {
    return @[
        [self action:[@"remove the Find bar " stringByAppendingString:label] run:^(SKAskSelfTest *t) { [t removeFindBar]; }],
        [self wait:@"Find bar gone" timeout:4.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t findBarIsShown] == NO; }],
        [self sleep:1.3]];
}

+ (NSArray<SKSTStep> *)removeAsk:(NSString *)label {
    return @[
        [self action:[@"remove the Ask bar " stringByAppendingString:label] run:^(SKAskSelfTest *t) { [t setExpectBar:NO]; [[t askController] remove:nil]; }],
        [self wait:@"Ask bar gone" timeout:4.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] == NO; }],
        [self sleep:1.3]];
}

// -leftSidePaneOpenedByTopBar on the window controller: 1/0, or -1 when it is not there.
- (NSInteger)paneOpenedByTopBar {
    id controller = [self windowController];
    SEL selector = NSSelectorFromString(@"leftSidePaneOpenedByTopBar");
    if ([controller respondsToSelector:selector] == NO)
        return -1;
    BOOL (*opened)(id, SEL) = (BOOL (*)(id, SEL))[controller methodForSelector:selector];
    return opened ? (opened(controller, selector) ? 1 : 0) : -1;
}

// The pane open or closed, and the "a bar opened it" mark as expected.
+ (SKSTStep)checkPane:(BOOL)open mark:(BOOL)mark name:(NSString *)name {
    return [self action:[@"check " stringByAppendingString:name] run:^(SKAskSelfTest *t) {
        NSInteger opened = [t paneOpenedByTopBar];
        NSString *detail = [NSString stringWithFormat:@"pane %@, expected %@; opened by a bar %ld, expected %d; Find bar %d, Ask bar %d; %@", [t leftPaneOpen] ? @"open" : @"closed", open ? @"open" : @"closed", (long)opened, mark, [t findBarIsShown], [t barIsInWindow], [t leftPaneStateDescription]];
        [t check:[t leftPaneOpen] == open name:name detail:detail];
        [t check:opened == (mark ? 1 : 0) name:[name stringByAppendingString:@"-mark"] detail:detail];
    }];
}

- (void)buildFindOpensPaneScenario {
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObject:[SKAskSelfTest action:@"remember the pane" run:^(SKAskSelfTest *t) { [t setPaneWasOpen:[t leftPaneOpen]]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest closeAllBars]];
    // Find alone: opens the pane, closes it again
    [steps addObjectsFromArray:[SKAskSelfTest paneClosed]];
    [steps addObjectsFromArray:[SKAskSelfTest showFind:@"(pane closed)"]];
    [steps addObject:[SKAskSelfTest checkPane:YES mark:YES name:@"find-opens-pane"]];
    [steps addObjectsFromArray:[SKAskSelfTest removeFind:@"(it opened the pane)"]];
    [steps addObject:[SKAskSelfTest checkPane:NO mark:NO name:@"find-closes-pane-it-opened"]];
    // a pane the reader opened is left alone
    [steps addObject:[SKAskSelfTest action:@"the reader opens the pane" run:^(SKAskSelfTest *t) { if ([t leftPaneOpen] == NO) [t toggleLeftPane]; }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane open" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen]; }]];
    [steps addObjectsFromArray:[SKAskSelfTest showFind:@"(pane already open)"]];
    [steps addObject:[SKAskSelfTest checkPane:YES mark:NO name:@"find-leaves-open-pane-open"]];
    [steps addObjectsFromArray:[SKAskSelfTest removeFind:@"(the reader opened the pane)"]];
    [steps addObject:[SKAskSelfTest checkPane:YES mark:NO name:@"find-leaves-readers-pane-open"]];
    // the reader closes the pane while Find shows it: it stays closed
    [steps addObjectsFromArray:[SKAskSelfTest paneClosed]];
    [steps addObjectsFromArray:[SKAskSelfTest showFind:@"(then the reader closes the pane)"]];
    [steps addObject:[SKAskSelfTest action:@"the reader closes the pane" run:^(SKAskSelfTest *t) { if ([t leftPaneOpen]) [t toggleLeftPane]; }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane closed" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen] == NO; }]];
    [steps addObject:[SKAskSelfTest checkPane:NO mark:NO name:@"reader-closing-pane-clears-mark"]];
    [steps addObjectsFromArray:[SKAskSelfTest removeFind:@"(the reader closed the pane)"]];
    [steps addObject:[SKAskSelfTest checkPane:NO mark:NO name:@"pane-closed-by-reader-stays-closed"]];
    // Find -> Ask -> close: no flicker, closed at the end
    [steps addObjectsFromArray:[SKAskSelfTest showFind:@"(before the swap to Ask)"]];
    [steps addObject:[SKAskSelfTest checkPane:YES mark:YES name:@"find-opens-pane-before-swap"]];
    [steps addObject:[SKAskSelfTest action:@"watch the pane; swap to Ask" run:^(SKAskSelfTest *t) { [t startPaneWatch]; [t showAskBar]; }]];
    [steps addObject:[SKAskSelfTest wait:@"Ask bar in" timeout:4.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t barIsInWindow] && [t findBarIsShown] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"pane during Find -> Ask" run:^(SKAskSelfTest *t) { [t stopPaneWatchAndCheck:@"pane-stays-open-find-to-ask"]; }]];
    [steps addObject:[SKAskSelfTest checkPane:YES mark:YES name:@"mark-carries-find-to-ask"]];
    [steps addObjectsFromArray:[SKAskSelfTest removeAsk:@"(the pane was opened by Find)"]];
    [steps addObject:[SKAskSelfTest checkPane:NO mark:NO name:@"pane-opened-by-find-closes-after-ask"]];
    // Ask -> Find -> close likewise
    [steps addObjectsFromArray:[SKAskSelfTest openBar:@"(before the swap to Find)"]];
    [steps addObject:[SKAskSelfTest checkPane:YES mark:YES name:@"ask-opens-pane-before-swap"]];
    [steps addObject:[SKAskSelfTest action:@"watch the pane; swap to Find" run:^(SKAskSelfTest *t) { [t startPaneWatch]; [t setExpectBar:NO]; [[t windowController] showFindBar]; }]];
    [steps addObject:[SKAskSelfTest wait:@"Find bar in" timeout:4.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t findBarIsShown] && [t barIsInWindow] == NO; }]];
    [steps addObject:[SKAskSelfTest sleep:0.8]];
    [steps addObject:[SKAskSelfTest action:@"pane during Ask -> Find" run:^(SKAskSelfTest *t) { [t stopPaneWatchAndCheck:@"pane-stays-open-ask-to-find"]; }]];
    [steps addObject:[SKAskSelfTest checkPane:YES mark:YES name:@"mark-carries-ask-to-find"]];
    [steps addObjectsFromArray:[SKAskSelfTest removeFind:@"(the pane was opened by Ask)"]];
    [steps addObject:[SKAskSelfTest checkPane:NO mark:NO name:@"pane-opened-by-ask-closes-after-find"]];
    // back to how the pane was
    [steps addObject:[SKAskSelfTest action:@"pane as before" run:^(SKAskSelfTest *t) {
        if ([t leftPaneOpen] != [t paneWasOpen])
            [t toggleLeftPane];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [self addScenario:@"find-opens-pane" timeout:60.0 steps:steps];
}

#pragma mark Round 7: the answer panel's whole drag range

// A height the bar reports (minimumAnswerHeight, maximumAnswerHeight), or NAN.
- (CGFloat)barReportedHeight:(NSString *)key {
    @try {
        id value = [[self askController] valueForKey:key];
        return [value respondsToSelector:@selector(doubleValue)] ? [value doubleValue] : NAN;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ the bar has no %@ (%@)", [self scn], key, SKSTOneLine([exception description], 120));
        return NAN;
    }
}

// The panel's floor as the bar reports it; the handle's 6 pt if it cannot be read.
- (CGFloat)answerFloorHeight:(BOOL *)fromCode {
    CGFloat reported = [self barReportedHeight:@"minimumAnswerHeight"];
    if (fromCode)
        *fromCode = SKSTIsNaN(reported) == NO;
    return SKSTIsNaN(reported) ? SKST_ANSWER_FLOOR_FALLBACK : reported;
}

- (NSScrollView *)answerScrollView {
    return [[self answerTextView] enclosingScrollView];
}

// The transcript is scrolled to its end (the last line in view).
- (BOOL)transcriptAtEnd {
    NSTextView *textView = [self answerTextView];
    NSRect visible = [textView visibleRect];
    return NSHeight([textView bounds]) <= 0.0 || NSMaxY(visible) >= NSHeight([textView bounds]) - 2.0;
}

// The handle is inside the window and the hit test at its centre finds it.
- (BOOL)handleGrabbable:(NSString **)description {
    NSWindow *w = [self window];
    NSView *handle = [self barSubview:SKSTResizeHandleID];
    NSRect r = [self windowRectOfView:handle];
    NSView *hit = handle ? [self hitViewAtTopLeftPoint:NSMakePoint(NSMidX(r), NSMidY(r))] : nil;
    BOOL inside = handle && NSMinY(r) >= -0.5 && NSMaxY(r) <= NSHeight([w frame]) + 0.5 && NSMinX(r) >= -0.5 && NSMaxX(r) <= NSWidth([w frame]) + 0.5;
    BOOL hits = hit && (hit == handle || [hit isDescendantOf:handle]);
    if (description)
        *description = [NSString stringWithFormat:@"handle %@ (inside the window %d), hit at its centre %@", handle ? SKSTRectString(r) : @"MISSING", inside, [hit className] ?: @"nil"];
    return inside && hits;
}

// Visible height of the transcript and one line of its font.
- (CGFloat)visibleTextHeight:(CGFloat *)lineHeight {
    NSTextView *textView = [self answerTextView];
    NSFont *font = [textView font] ?: [NSFont systemFontOfSize:[NSFont systemFontSize]];
    NSLayoutManager *layout = [textView layoutManager];
    if (lineHeight)
        *lineHeight = layout ? [layout defaultLineHeightForFont:font] : ceil([font ascender] - [font descender] + [font leading]);
    NSRect visible = [textView visibleRect];
    return NSHeight(visible);
}

- (void)checkDragEnd:(NSString *)which {
    CGFloat contentHeight = 0.0;
    BOOL minimum = [which isEqualToString:@"minimum"];
    CGFloat expected = [self expectedAnswerHeightForFraction:minimum ? 0.0 : 1000.0 contentHeight:&contentHeight];
    CGFloat height = [self answerAreaHeight];
    CGFloat textHeight = NSHeight([[self answerTextView] frame]);
    NSString *handle = nil;
    BOOL grabbable = [self handleGrabbable:&handle];
    CGFloat line = 0.0;
    CGFloat visible = [self visibleTextHeight:&line];
    NSRect area = [self windowRectOfView:[self barSubview:SKSTAreaID]];
    NSRect under = [self windowRectOfView:[[self barView] superview]];
    NSRect pdf = [self windowRectOfView:[self pdfView]];
    SKSTLog(@"HEIGHT %@ dragged to the %@: panel %.1f (%@), expected %.1f by the rule; text %.1f; visible text %.1f, one line %.1f; area under the strip ends at %.1f, PDF view ends at %.1f; %@", [self scn], which, height, SKSTRectString(area), expected, textHeight, visible, line, NSMaxY(under), NSMaxY(pdf), handle);
    [self check:grabbable name:[NSString stringWithFormat:@"handle-grabbable-at-%@", which] detail:handle];
    [self check:NSEqualRects([[self window] frame], [self streamWindowFrame]) name:[NSString stringWithFormat:@"window-frame-unchanged-at-%@", which] detail:[NSString stringWithFormat:@"%@ -> %@", NSStringFromRect([self streamWindowFrame]), NSStringFromRect([[self window] frame])]];
    if (minimum) {
        BOOL fromCode = NO;
        CGFloat floorHeight = [self answerFloorHeight:&fromCode];
        NSView *handleView = [self barSubview:SKSTResizeHandleID];
        CGFloat handleHeight = handleView ? NSHeight([handleView frame]) : NAN;
        id raw = nil;
        @try {
            raw = [[self barSubview:SKSTAreaID] valueForKey:@"minimumHeight"];
        }
        @catch (id exception) {
        }
        NSScrollView *scroll = [self answerScrollView];
        NSRect areaRect = [self windowRectOfView:[self barSubview:SKSTAreaID]];
        NSView *centreHit = [self hitViewAtTopLeftPoint:NSMakePoint(NSMidX(areaRect), NSMidY(areaRect))];
        SKSTLog(@"HEIGHT %@ floor %.1f (%@; the answer area's raw minimumHeight %@), handle frame height %.1f, panel %.1f; text scroll view hidden=%d; hit at the panel's centre %@; first responder %@", [self scn], floorHeight, fromCode ? @"minimumAnswerHeight from the bar" : @"FALLBACK 6: the bar reports no minimumAnswerHeight", raw ?: @"?", handleHeight, height, [scroll isHiddenOrHasHiddenAncestor], [centreHit className] ?: @"nil", [[[self window] firstResponder] className] ?: @"nil");
        [self check:fabs(height - expected) <= 1.0 name:@"drag-far-up-ends-at-minimum" detail:[NSString stringWithFormat:@"panel %.1f, floor %.1f (the bar's %.1f, or the ceiling if lower)", height, expected, floorHeight]];
        [self check:floorHeight >= SKST_ANSWER_FLOOR_BAND_LOW && floorHeight <= SKST_ANSWER_FLOOR_BAND_HIGH && fabs(floorHeight - handleHeight) <= 1.0 name:@"answer-floor-is-the-handle" detail:[NSString stringWithFormat:@"floor %.1f (expected %.0f to %.0f), handle frame height %.1f", floorHeight, SKST_ANSWER_FLOOR_BAND_LOW, SKST_ANSWER_FLOOR_BAND_HIGH, handleHeight]];
        if (height < SKST_ANSWER_SCROLL_HIDDEN_BELOW)
            [self check:scroll && [scroll isHiddenOrHasHiddenAncestor] name:@"text-hidden-at-minimum" detail:[NSString stringWithFormat:@"panel %.1f (< %.0f), scroll view %@ hidden=%d", height, SKST_ANSWER_SCROLL_HIDDEN_BELOW, scroll ? [scroll className] : @"MISSING", [scroll isHiddenOrHasHiddenAncestor]]];
        [self check:centreHit && handleView && (centreHit == handleView || [centreHit isDescendantOf:handleView]) name:@"panel-centre-is-handle-at-minimum" detail:[NSString stringWithFormat:@"hit at the panel's centre %@", [centreHit className] ?: @"nil"]];
    } else if (SKSTIsNaN([self barReportedHeight:@"maximumAnswerHeight"]) == NO && fabs([self barReportedHeight:@"maximumAnswerHeight"] - expected) > 1.0) {
        [self fail:@"ceiling-agrees-with-bar" detail:[NSString stringWithFormat:@"own ceiling %.1f, the bar's maximumAnswerHeight %.1f", expected, [self barReportedHeight:@"maximumAnswerHeight"]]];
    } else if (textHeight < expected - 1.0) {
        // "dragging past the end of the text stops at the text"
        [self check:fabs(height - textHeight) <= 1.5 name:@"drag-far-down-stops-at-text" detail:[NSString stringWithFormat:@"panel %.1f, text %.1f (shorter than the room %.1f)", height, textHeight, expected]];
    } else {
        CGFloat reportedMax = [self barReportedHeight:@"maximumAnswerHeight"];
        if (SKSTIsNaN(reportedMax) == NO) {
            [self pass:@"ceiling-agrees-with-bar" detail:[NSString stringWithFormat:@"own ceiling %.1f, the bar's %.1f", expected, reportedMax]];
            [self check:fabs(height - reportedMax) <= 1.0 name:@"drag-far-down-ends-at-maximum" detail:[NSString stringWithFormat:@"panel %.1f, maximumAnswerHeight %.1f", height, reportedMax]];
        } else {
            SKSTLog(@"WARN %@ the bar reports no maximumAnswerHeight: only the self-test's own ceiling is checked", [self scn]);
        }
        CGFloat gap = NSMaxY(under) - NSMaxY(area);
        [self check:fabs(gap - SKST_ANSWER_BOTTOM_RESERVE) <= SKST_ANSWER_BOTTOM_TOLERANCE name:@"drag-far-down-reaches-bottom" detail:[NSString stringWithFormat:@"panel ends %.1f pt above the bottom of the area under the strip (%.0f expected, the shadow; within %.0f)", gap, SKST_ANSWER_BOTTOM_RESERVE, SKST_ANSWER_BOTTOM_TOLERANCE]];
    }
}

// Far up (to the minimum), far down (to the maximum), back up from there:
// real mouse events on the handle each time, a capture at each end.
+ (NSArray<SKSTStep> *)dragToTheEnds {
    NSMutableArray *steps = [NSMutableArray array];
    [steps addObject:[self action:@"drag far up" run:^(SKAskSelfTest *t) {
        [t setStreamWindowFrame:[[t window] frame]];
        [t setKeyWasBusy:[t transcriptAtEnd]];   // was the transcript at its end?
        // hiding the scroll view while its text view is first responder: logged, not checked
        BOOL focused = [[t window] makeFirstResponder:[t answerTextView]];
        SKSTLog(@"STEP %@ answer text made first responder: %d (%@)", [t scn], focused, [[[t window] firstResponder] className] ?: @"nil");
        [t sendMouseToResizeHandleDragBy:-3000.0 clickCount:1];
    }]];
    [steps addObject:[self sleep:0.6]];
    [steps addObject:[self action:@"at the minimum" run:^(SKAskSelfTest *t) {
        [t checkDragEnd:@"minimum"];
        [t setHeightBeforeDrag:[t answerAreaHeight]];
    }]];
    [steps addObjectsFromArray:[self screenCapture:@"answer-height-minimum"]];
    // at the floor the panel is all handle: prove it can be grabbed and dragged open
    [steps addObject:[self action:@"drag down by 200 from the minimum" run:^(SKAskSelfTest *t) { [t sendMouseToResizeHandleDragBy:200.0 clickCount:1]; }]];
    [steps addObject:[self sleep:0.6]];
    [steps addObject:[self action:@"opened again from the minimum" run:^(SKAskSelfTest *t) {
        CGFloat height = [t answerAreaHeight];
        CGFloat textHeight = NSHeight([[t answerTextView] frame]);
        CGFloat expected = MIN([t heightBeforeDrag] + 200.0, textHeight);
        CGFloat line = 0.0;
        CGFloat visible = [t visibleTextHeight:&line];
        BOOL atEnd = [t transcriptAtEnd];
        SKSTLog(@"HEIGHT %@ drag down by 200 from the minimum: %.1f -> %.1f (text %.1f); visible text %.1f, one line %.1f; at the end %d (was %d before the drags)", [t scn], [t heightBeforeDrag], height, textHeight, visible, line, atEnd, [t keyWasBusy]);
        [t check:fabs(height - expected) <= 2.0 name:@"drag-open-from-minimum" detail:[NSString stringWithFormat:@"%.1f -> %.1f, expected %.1f", [t heightBeforeDrag], height, expected]];
        NSScrollView *scroll = [t answerScrollView];
        SKSTLog(@"STEP %@ after the drag open: scroll view hidden=%d, first responder %@", [t scn], [scroll isHiddenOrHasHiddenAncestor], [[[t window] firstResponder] className] ?: @"nil");
        [t check:visible >= line - 0.5 && line > 0.0 && scroll && [scroll isHiddenOrHasHiddenAncestor] == NO name:@"transcript-showing-after-reopen-from-minimum" detail:[NSString stringWithFormat:@"visible text %.1f, one line %.1f, scroll view hidden=%d", visible, line, [scroll isHiddenOrHasHiddenAncestor]]];
        if ([t keyWasBusy])
            [t check:atEnd name:@"transcript-at-end-after-reopen-from-minimum" detail:@"the transcript was at its end before the drags"];
        [t check:NSEqualRects([[t window] frame], [t streamWindowFrame]) name:@"window-frame-unchanged-reopening-from-minimum" detail:[NSString stringWithFormat:@"%@ -> %@", NSStringFromRect([t streamWindowFrame]), NSStringFromRect([[t window] frame])]];
    }]];
    [steps addObject:[self action:@"drag far down" run:^(SKAskSelfTest *t) { [t sendMouseToResizeHandleDragBy:3000.0 clickCount:1]; }]];
    [steps addObject:[self sleep:0.6]];
    [steps addObject:[self action:@"at the maximum; drag back up" run:^(SKAskSelfTest *t) {
        [t checkDragEnd:@"maximum"];
        [t setHeightBeforeDrag:[t answerAreaHeight]];
    }]];
    [steps addObjectsFromArray:[self screenCapture:@"answer-height-maximum"]];
    [steps addObject:[self action:@"drag back up by 150" run:^(SKAskSelfTest *t) { [t sendMouseToResizeHandleDragBy:-150.0 clickCount:1]; }]];
    [steps addObject:[self sleep:0.6]];
    [steps addObject:[self action:@"the handle was not lost" run:^(SKAskSelfTest *t) {
        CGFloat height = [t answerAreaHeight];
        SKSTLog(@"HEIGHT %@ drag back up by 150 from the maximum: %.1f -> %.1f", [t scn], [t heightBeforeDrag], height);
        [t check:fabs(height - ([t heightBeforeDrag] - 150.0)) <= 2.0 name:@"drag-back-from-maximum" detail:[NSString stringWithFormat:@"%.1f -> %.1f, expected %.1f", [t heightBeforeDrag], height, [t heightBeforeDrag] - 150.0]];
        [t check:NSEqualRects([[t window] frame], [t streamWindowFrame]) name:@"window-frame-unchanged-by-far-drags" detail:[NSString stringWithFormat:@"%@ -> %@", NSStringFromRect([t streamWindowFrame]), NSStringFromRect([[t window] frame])]];
    }]];
    return steps;
}

#pragma mark Round 8: figures on Claude's pages

// A band of a (tall) PDF page, `topPoints` from its top and `bandPoints`
// high, rendered `pixelWidth` wide on white.
static NSBitmapImageRep *SKSTRenderPDFBand(PDFPage *page, CGFloat pixelWidth, CGFloat topPoints, CGFloat bandPoints) {
    NSRect box = [page boundsForBox:kPDFDisplayBoxMediaBox];
    if (page == nil || NSWidth(box) < 1.0 || bandPoints < 1.0)
        return nil;
    CGFloat scale = pixelWidth / NSWidth(box);
    NSInteger width = (NSInteger)round(pixelWidth);
    NSInteger height = (NSInteger)round(bandPoints * scale);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext *context = rep ? [NSGraphicsContext graphicsContextWithBitmapImageRep:rep] : nil;
    CGContextRef cg = [context CGContext];
    if (cg == NULL)
        return nil;
    CGContextSaveGState(cg);
    CGContextSetRGBFillColor(cg, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(cg, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height));
    // the band's top edge (page y = maxY - topPoints) at the top of the bitmap
    CGContextTranslateCTM(cg, 0.0, (CGFloat)height - (NSMaxY(box) - topPoints - NSMinY(box)) * scale);
    CGContextScaleCTM(cg, scale, scale);
    CGContextTranslateCTM(cg, -NSMinX(box), -NSMinY(box));
    [page drawWithBox:kPDFDisplayBoxMediaBox toContext:cg];
    CGContextRestoreGState(cg);
    return rep;
}

// Evidence images: written whatever the snapshot limit says.
- (BOOL)writeEvidenceRep:(NSBitmapImageRep *)rep name:(NSString *)name {
    if (rep == nil)
        return NO;
    NSData *data = [rep representationUsingType:NSBitmapImageFileTypeJPEG properties:@{NSImageCompressionFactor: @0.55}];
    [self setSnapshotCount:[self snapshotCount] + 1];
    NSString *file = [NSString stringWithFormat:@"%02lu-%@.jpg", (unsigned long)[self snapshotCount], name];
    BOOL written = [data writeToFile:[[self outputDirectory] stringByAppendingPathComponent:file] atomically:YES];
    SKSTLog(@"SNAPSHOT %@ file=%@ written=%d bytes=%lu size=%ldx%ld source=work page PDF", name, file, written, (unsigned long)[data length], (long)[rep pixelsWide], (long)[rep pixelsHigh]);
    return written;
}

- (NSArray *)figureReportOf:(SKAskWorkPage *)page {
    @try {
        id report = [page valueForKey:@"figureReport"];
        return [report isKindOfClass:[NSArray class]] ? report : nil;
    }
    @catch (id exception) {
        SKSTLog(@"WARN %@ the work page has no figureReport (%@)", [self scn], SKSTOneLine([exception description], 120));
        return nil;
    }
}

- (NSString *)stateName:(SKAskWorkPage *)page {
    return page == nil ? @"none" : ([page state] == SKAskWorkPageStateReady ? @"Ready" : ([page state] == SKAskWorkPageStateFailed ? @"Failed" : @"Pending"));
}

// One FIGURE line per entry (the evidence from WKWebView), then the checks.
- (void)checkFigureReport:(SKAskWorkPage *)page expected:(NSArray *)expected file:(NSString *)file tag:(NSString *)tag {
    NSArray *report = [self figureReportOf:page];
    expected = expected ?: @[];
    NSMutableArray *kinds = [NSMutableArray array];
    for (NSUInteger i = 0; i < [report count]; i++) {
        NSDictionary *entry = [[report objectAtIndex:i] isKindOfClass:[NSDictionary class]] ? [report objectAtIndex:i] : @{};
        NSString *kind = [[entry objectForKey:@"kind"] description] ?: @"?";
        [kinds addObject:kind];
        SKSTLog(@"FIGURE %@ %@ #%lu kind=%@ ok=%@ ms=%@ note=\"%@\"", [self scn], tag, (unsigned long)i + 1, kind, [entry objectForKey:@"ok"] ?: @"?", [entry objectForKey:@"ms"] ?: @"?", SKSTOneLine([[entry objectForKey:@"note"] description] ?: @"", 300));
    }
    SKSTLog(@"FIGURE %@ %@ \"%@\" %@: report of %lu entries [%@]; expected from %@: [%@]", [self scn], tag, [page title] ?: @"-", [self stateName:page], (unsigned long)[report count], [kinds componentsJoinedByString:@", "], file ?: @"?", [expected componentsJoinedByString:@", "]);
    [self check:[expected count] > 0 && [kinds isEqualToArray:expected] name:[NSString stringWithFormat:@"figure-report-kinds-in-order-%@", tag] detail:[NSString stringWithFormat:@"[%@], expected [%@]", [kinds componentsJoinedByString:@", "], [expected componentsJoinedByString:@", "]]];
    // one check per expected figure, so one kind failing hides no other
    NSMutableDictionary *seen = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < [expected count]; i++) {
        NSString *kind = [expected objectAtIndex:i];
        NSUInteger occurrence = [[seen objectForKey:kind] unsignedIntegerValue] + 1;
        [seen setObject:@(occurrence) forKey:kind];
        NSString *name = occurrence == 1 ? [NSString stringWithFormat:@"figure-%@-%@-rendered", tag, kind] : [NSString stringWithFormat:@"figure-%@-%@-%lu-rendered", tag, kind, (unsigned long)occurrence];
        NSDictionary *entry = i < [report count] && [[report objectAtIndex:i] isKindOfClass:[NSDictionary class]] ? [report objectAtIndex:i] : nil;
        NSString *note = [[entry objectForKey:@"note"] description] ?: @"";
        BOOL ok = entry && [[entry objectForKey:@"kind"] isEqual:kind] && [[entry objectForKey:@"ok"] boolValue];
        // a figure that rendered may still carry a note (Graphviz laid out on
        // the main thread when the worker could not start): logged, not failed
        if (ok && [note length] > 0) {
            [self setFigureNotesOnRenderedFigures:[self figureNotesOnRenderedFigures] + 1];
            SKSTLog(@"WARN %@ FIGURE-NOTE %@ #%lu kind=%@ note=\"%@\"", [self scn], tag, (unsigned long)i + 1, kind, SKSTOneLine(note, 300));
        }
        [self check:ok name:name detail:entry ? [NSString stringWithFormat:@"kind %@ ok %@ ms %@ note \"%@\"", [entry objectForKey:@"kind"], [entry objectForKey:@"ok"], [entry objectForKey:@"ms"], SKSTOneLine([[entry objectForKey:@"note"] description] ?: @"", 200)] : [NSString stringWithFormat:@"no report entry %lu (page %@)", (unsigned long)i + 1, [self stateName:page]]];
    }
    // highlight / mhchem appear only when that library failed to load
    for (NSString *kind in kinds) {
        if ([expected containsObject:kind] == NO)
            [self fail:[NSString stringWithFormat:@"figure-%@-%@-library-loaded", tag, kind] detail:@"the report lists it, which it does only when the library failed to load"];
    }
}

// The typeset PDF: its height, and the whole page as bitmaps of about 800 pt
// (printed first by run-selftest.sh).
- (void)checkAndPrintFiguresPDF:(SKAskWorkPage *)page tag:(NSString *)tag minimumHeight:(CGFloat)minimumHeight {
    NSData *data = [page PDFData];
    PDFDocument *document = [data length] > 0 ? [[PDFDocument alloc] initWithData:data] : nil;
    PDFPage *pdfPage = [document pageCount] > 0 ? [document pageAtIndex:0] : nil;
    NSRect box = [pdfPage boundsForBox:kPDFDisplayBoxMediaBox];
    SKSTLog(@"WORKPAGE %@ figures page \"%@\" %@: %lu bytes of PDF, %lu page(s), %.1f x %.1f pt", [self scn], [page title] ?: @"-", [self stateName:page], (unsigned long)[data length], (unsigned long)[document pageCount], NSWidth(box), NSHeight(box));
    [self check:pdfPage && NSHeight(box) > minimumHeight && NSHeight(box) <= 14401.0 name:[NSString stringWithFormat:@"figures-page-pdf-height-%@", tag] detail:[NSString stringWithFormat:@"%.1f pt (more than %.0f for this content, at most 14,400)", NSHeight(box), minimumHeight]];
    if (pdfPage == nil)
        return;
    NSUInteger parts = (NSUInteger)ceil(NSHeight(box) / 800.0);
    for (NSUInteger i = 0; i < parts && i < 18; i++) {
        CGFloat top = 800.0 * (CGFloat)i;
        [self writeEvidenceRep:SKSTRenderPDFBand(pdfPage, 700.0, top, MIN(800.0, NSHeight(box) - top)) name:[NSString stringWithFormat:@"work-page-figures-%@-part-%02lu", tag, (unsigned long)i + 1]];
    }
}

- (void)buildFiguresPageScenario {
    NSMutableArray *steps = [NSMutableArray arrayWithObject:[SKAskSelfTest requireTypesetter]];
    [steps addObjectsFromArray:[SKAskSelfTest ensureIdleBarOpenAndClean]];
    [steps addObjectsFromArray:[SKAskSelfTest askAndWait:@"SKTEST-PAGEFIGURES SKEXPECT-PAGEPROMPT Make me a page with one figure of every kind, and a study page on Dijkstra's algorithm." label:@"two pages of figures" timeout:25.0]];
    [steps addObject:[SKAskSelfTest action:@"the pages are being typeset" run:^(SKAskSelfTest *t) {
        [t setFiguresWaitStart:CFAbsoluteTimeGetCurrent()];
        [t setFiguresFirstDone:0.0];
        SKSTLog(@"FIGURE %@ answer done; work pages: %@", [t scn], [t describeWorkPages]);
    }]];
    // SKAskPageTimeout is 60 s; the runner may be slow
    // pages are typeset one at a time: 75 s for each
    [steps addObject:[SKAskSelfTest wait:@"both pages Ready or Failed (up to 150 s)" timeout:150.0 required:NO until:^BOOL(SKAskSelfTest *t) {
        NSArray *pages = [t sessionWorkPages];
        if ([pages count] >= 1 && [[pages objectAtIndex:0] state] != SKAskWorkPageStatePending && [t figuresFirstDone] <= 0.0)
            [t setFiguresFirstDone:CFAbsoluteTimeGetCurrent()];
        return [t workPagesSettled:2];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest serverCheck:^(SKAskSelfTest *t) {
        NSArray *pages = [t sessionWorkPages];
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        SKSTLog(@"FIGURE %@ %lu page(s) %.1f s after the answer ended (the first settled after %.1f s): %@", [t scn], (unsigned long)[pages count], now - [t figuresWaitStart], [t figuresFirstDone] > 0.0 ? [t figuresFirstDone] - [t figuresWaitStart] : -1.0, [t describeWorkPages]);
        // p1: the coverage page, p2: the showcase; matched by title, else by position
        NSArray *expectedPages = [t serverFigurePages] ?: @[];
        [t setFigureNotesOnRenderedFigures:0];
        SKAskWorkPage *showcase = nil;
        NSMutableArray *checked = [NSMutableArray array];
        for (NSUInteger i = 0; i < 2; i++) {
            NSDictionary *info = i < [expectedPages count] && [[expectedPages objectAtIndex:i] isKindOfClass:[NSDictionary class]] ? [expectedPages objectAtIndex:i] : @{};
            NSString *title = [info objectForKey:@"title"];
            SKAskWorkPage *page = nil;
            for (SKAskWorkPage *candidate in pages) {
                if (title && [[candidate title] isEqualToString:title])
                    page = candidate;
            }
            if (page == nil && i < [pages count])
                page = [pages objectAtIndex:i];
            NSString *tag = i == 0 ? @"p1" : @"p2";
            [t check:page && [page state] == SKAskWorkPageStateReady name:[NSString stringWithFormat:@"figures-page-ready-%@", tag] detail:[NSString stringWithFormat:@"\"%@\" %@; %@", [page title] ?: title ?: @"-", [t stateName:page], [t describeWorkPages]]];
            [t checkFigureReport:page expected:[info objectForKey:@"kinds"] file:[info objectForKey:@"file"] tag:tag];
            if (i == 1)
                showcase = page;
            if (page)
                [checked addObject:page];
        }
        SKSTLog(@"FIGURE %@ summary: %lu rendered figure(s) carried a note (FIGURE-NOTE lines; logged, not failed)", [t scn], (unsigned long)[t figureNotesOnRenderedFigures]);
        // the showcase's bands first (it is the page shown to the user), then the coverage page's
        if (showcase)
            [t checkAndPrintFiguresPDF:showcase tag:@"p2" minimumHeight:1200.0];
        if ([checked count] > 0 && [checked firstObject] != showcase)
            [t checkAndPrintFiguresPDF:[checked firstObject] tag:@"p1" minimumHeight:400.0];
        [t setPageUnderTest:showcase];
        [t check:[t serverBeacons] == 0 name:@"figures-page-nothing-left-the-app" detail:[NSString stringWithFormat:@"%ld request(s) to /beacon", (long)[t serverBeacons]]];
    }]];
    // the page opens in the overlay from its row
    [steps addObject:[SKAskSelfTest action:@"left pane open, the third tab" run:^(SKAskSelfTest *t) {
        if ([t leftPaneOpen] == NO)
            [t toggleLeftPane];
    }]];
    [steps addObject:[SKAskSelfTest wait:@"left pane open" timeout:3.0 required:YES until:^BOOL(SKAskSelfTest *t) { return [t leftPaneOpen]; }]];
    [steps addObject:[SKAskSelfTest action:@"select the third tab" run:^(SKAskSelfTest *t) { if ([[t leftPaneTabs] selectedSegment] != 2) [t selectLeftPaneTab:2]; }]];
    [steps addObject:[SKAskSelfTest sleep:0.6]];
    [steps addObject:[SKAskSelfTest action:@"click the showcase page's row" run:^(SKAskSelfTest *t) {
        NSUInteger index = [t pageUnderTest] ? [[t sessionWorkPages] indexOfObject:[t pageUnderTest]] : NSNotFound;
        if (index == NSNotFound || [t clickPagesRow:(NSInteger)index] == NO)
            [t fail:@"figures-page-row-present" detail:[NSString stringWithFormat:@"%ld rows, showcase page at %ld", (long)[t pagesRowCount], index == NSNotFound ? -1L : (long)index]];
    }]];
    [steps addObject:[SKAskSelfTest sleep:1.2]];
    [steps addObject:[SKAskSelfTest action:@"the page in the overlay" run:^(SKAskSelfTest *t) {
        [t check:[t overlayIsShown] && [t displayedWorkPage] == [t pageUnderTest] name:@"figures-page-opens-in-overlay" detail:[NSString stringWithFormat:@"shown=%d displayed %@", [t overlayIsShown], [[t displayedWorkPage] title] ?: @"nil"]];
        if ([t overlayIsShown])
            [t checkOverlayShownForPage:[t pageUnderTest] how:@"row click (figures page)"];
    }]];
    [steps addObjectsFromArray:[SKAskSelfTest screenCapture:@"pages-figures-overlay"]];
    [steps addObject:[SKAskSelfTest action:@"close the overlay; clean up" run:^(SKAskSelfTest *t) {
        if ([t overlayIsShown])
            SKSTCallVoid([t windowController], @"hideAskWorkPage", nil);
        [t newConversationSkippingIfMissing:NO];
    }]];
    [steps addObject:[SKAskSelfTest sleep:0.5]];
    [self addScenario:@"pages-figures" timeout:240.0 steps:steps];
}

@end
