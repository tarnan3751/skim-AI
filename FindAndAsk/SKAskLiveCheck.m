//
//  SKAskLiveCheck.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  How it works (see SKAskLiveCheck.h for the launch arguments):
//
//  - Activation copies SKAskSelfTest: +load only looks at the process
//    arguments; with `-SKAskLiveCheck YES` it observes
//    NSApplicationDidFinishLaunchingNotification and starts from there, after
//    checking the argument again in NSArgumentDomain. No other file knows
//    about this class.
//  - Output goes straight to stderr with fprintf, as in SKAskSelfTest, not
//    NSLog: NSLog puts a date and process prefix in front of every line, so a
//    `grep SKASK-LIVECHECK` would still work but the lines would no longer
//    start with the marker, and it also goes to the unified log. Every line
//    passes through +[SKAskErrors stringByRemovingSecretsFromString:] and a
//    literal check against the stored key before it is written.
//  - Settings changed for the run (reading mode, page images mode, Claude's
//    pages mode, passage budget) are put into the in-memory launch-argument
//    domain, as SKAskSelfTest does for its modes. That domain outranks the
//    stored defaults and is never written to disk, so the user's preferences
//    file is not touched even on a crash, and the original domain is put
//    back before quitting. +[SKAskSettings setReadingMode:] is not used for
//    that reason: it would write the user's defaults.
//  - The run uses only the public API of SKAskSession, SKAskAnswer,
//    SKAskSettings and the userInfo keys of SKAskErrors.h.
//  - Everything runs on the main thread from dispatch_after; a background
//    watchdog ends the process with a VERDICT line if the whole run overruns
//    or the main thread stops (a hard exit leaves nothing behind because
//    nothing was stored).
//
//  The test PDF, and where each call is checked:
//
//  - CGDataConsumerCreateWithCFData + CGPDFContextCreate +
//    CGPDFContextBeginPage(context, NULL) / CGPDFContextEndPage: the same
//    sequence Skim uses in SKDocumentController.m (image to PDF data) and in
//    NSImage_SKExtensions.m. CGPDFContextClose (macOS 10.5+, Quartz 2D
//    reference: "all pending data is written ... and the PDF file is
//    completed") before the data is read.
//  - Text is drawn with AppKit string drawing (-[NSAttributedString
//    drawInRect:]) into +[NSGraphicsContext graphicsContextWithCGContext:
//    flipped:] (macOS 10.10+) wrapped around the PDF context, i.e. how Cocoa
//    prints to PDF: real glyphs with embedded fonts and Unicode mappings, so
//    -[PDFPage string] gives the text back. Core Text would do the same but
//    needs CoreText linked; AppKit is linked already.
//  - The outline is made in memory after the document is loaded: a
//    PDFOutline root set with -[PDFDocument setOutlineRoot:] first, then
//    children inserted into [document outlineRoot] with
//    -insertChild:atIndex:, each with a PDFDestination -initWithPage:
//    atPoint: (as Skim's own code makes destinations). PDFKit reference:
//    PDFOutline macOS 10.4+.
//  - None of this is trusted: before any question, the document is checked
//    (page count, every text page gives back its check words through
//    -[PDFPage string], the drawing page has only its caption, every outline
//    entry points at its page) and the app's own indexer must read it.
//

#import "SKAskLiveCheck.h"
#import <AppKit/AppKit.h>
#import <Quartz/Quartz.h>
#import <stdatomic.h>
#import "SKAskSession.h"
#import "SKAskAnswer.h"
#import "SKAskSettings.h"
#import "SKAskErrors.h"
#import "SKAskWorkPage.h"

#define SKLC_DEFAULT_STEP_TIMEOUT  180.0
#define SKLC_MIN_STEP_TIMEOUT      30.0
#define SKLC_MAX_STEP_TIMEOUT      900.0
#define SKLC_INDEX_TIMEOUT         120.0
#define SKLC_GAP                   1.5
#define SKLC_EXCERPT_LENGTH        80
#define SKLC_MESSAGE_LENGTH        320
// The smallest budget the app allows (SKAskSettings clamps to 2,000). With
// it the test document (about 5,000 tokens) does not fit in the passages,
// so reading more of it takes the tools; at the default 12,000 the whole
// document would be sent and no tool would ever be needed.
#define SKLC_PASSAGE_BUDGET        2000
#define SKLC_MAIN_THREAD_STALL     120.0
// Round 8: Claude's pages. Each page gets this long to typeset after the
// answer; a figure that fell back has its fence printed up to this length.
#define SKLC_PAGE_TIMEOUT          90.0
#define SKLC_SOURCE_LIMIT          1500
#define SKLC_BAND_POINTS           800.0
#define SKLC_BAND_PIXELS           700.0

static NSString * const SKLCEnableKey = @"SKAskLiveCheck";
static NSString * const SKLCPDFKey = @"SKAskLiveCheckPDF";
static NSString * const SKLCTimeoutKey = @"SKAskLiveCheckTimeout";
static NSString * const SKLCSelfTestKey = @"SKAskSelfTest";
// unattended runs (CI): the key from the environment variable
// ANTHROPIC_API_KEY, the evidence images, a subset of the steps, a limit on
// the whole run
static NSString * const SKLCKeyFromEnvironmentKey = @"SKAskLiveCheckKeyFromEnvironment";
static NSString * const SKLCOutputKey = @"SKAskLiveCheckOutput";
static NSString * const SKLCStepsKey = @"SKAskLiveCheckSteps";
static NSString * const SKLCRunLimitKey = @"SKAskLiveCheckRunLimit";
static const char * const SKLCKeyVariable = "ANTHROPIC_API_KEY";
// Optional Info.plist key the CI could stamp with the commit (not set today).
static NSString * const SKLCCommitInfoKey = @"SKAskGitCommit";

enum {
    SKLCExitPass = 0,
    SKLCExitWarn = 1,
    SKLCExitFail = 2,
    SKLCExitNotRun = 3,
    SKLCExitAborted = 4,
    SKLCExitNoKeyInEnvironment = 5
};

static NSString *SKLCKeyGuard = nil;
static CFAbsoluteTime SKLCStartTime = 0.0;
static _Atomic double SKLCDeadline = 0.0;
static _Atomic double SKLCHeartbeat = 0.0;
static _Atomic int SKLCFinished = 0;
static dispatch_source_t SKLCWatchdogSource = NULL;

#pragma mark Output

static NSString *SKLCScrub(NSString *line) {
    NSString *safe = [SKAskErrors stringByRemovingSecretsFromString:line ?: @""];
    // The pattern scrubber covers the key formats Anthropic uses today; the
    // literal check covers anything else the user may have stored.
    NSString *key = SKLCKeyGuard;
    if ([key length] >= 8 && [safe rangeOfString:key].location != NSNotFound)
        safe = [safe stringByReplacingOccurrencesOfString:key withString:@"[key]"];
    return safe;
}

static void SKLCWrite(NSString *line) {
    fprintf(stderr, "SKASK-LIVECHECK %s\n", [SKLCScrub(line) UTF8String] ?: "(unprintable)");
    fflush(stderr);
}

static void SKLCLog(NSString *format, ...) NS_FORMAT_FUNCTION(1,2);
static void SKLCLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    SKLCWrite(line);
}

// One line, bounded, with double quotes turned into single ones so that a
// quoted field can always be told apart from the next.
static NSString *SKLCOneLine(NSString *string, NSUInteger max) {
    if ([string length] == 0)
        return @"";
    NSMutableCharacterSet *breaks = [[NSCharacterSet controlCharacterSet] mutableCopy];
    [breaks formUnionWithCharacterSet:[NSCharacterSet newlineCharacterSet]];
    NSString *s = [[string componentsSeparatedByCharactersInSet:breaks] componentsJoinedByString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"'"];
    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (max > 0 && [s length] > max) {
        // never cut a composed character (emoji, accented letter) in half
        NSRange last = [s rangeOfComposedCharacterSequenceAtIndex:max - 1];
        NSUInteger end = NSMaxRange(last) <= max ? NSMaxRange(last) : last.location;
        s = [[s substringToIndex:end] stringByAppendingString:@"…"];
    }
    return s;
}

static id SKLCArgument(NSString *key) {
    NSDictionary *arguments = [[NSUserDefaults standardUserDefaults] volatileDomainForName:NSArgumentDomain];
    return [arguments objectForKey:key];
}

// 1-based compact ranges: "p2-4,7"; "-" for none.
static NSString *SKLCPageList(NSArray *indexes) {
    NSMutableIndexSet *set = [NSMutableIndexSet indexSet];
    for (id value in indexes) {
        if ([value isKindOfClass:[NSNumber class]])
            [set addIndex:[(NSNumber *)value unsignedIntegerValue]];
    }
    if ([set count] == 0)
        return @"-";
    NSMutableArray *parts = [NSMutableArray array];
    [set enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) {
        if (range.length == 1)
            [parts addObject:[NSString stringWithFormat:@"%lu", (unsigned long)(range.location + 1)]];
        else
            [parts addObject:[NSString stringWithFormat:@"%lu-%lu", (unsigned long)(range.location + 1), (unsigned long)NSMaxRange(range)]];
    }];
    return [@"p" stringByAppendingString:[parts componentsJoinedByString:@","]];
}

static NSIndexSet *SKLCIndexSet(NSArray *indexes) {
    NSMutableIndexSet *set = [NSMutableIndexSet indexSet];
    for (id value in indexes) {
        if ([value isKindOfClass:[NSNumber class]])
            [set addIndex:[(NSNumber *)value unsignedIntegerValue]];
    }
    return set;
}

// An activity such as "Searching for “entropy”…" carries words Claude chose,
// possibly from the document: keep the kind of activity, drop the quote.
static NSString *SKLCCleanActivity(NSString *activity) {
    static NSRegularExpression *quoted = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        quoted = [NSRegularExpression regularExpressionWithPattern:@"“[^”]*”|‘[^’]*’|\"[^\"]*\"|«[^»]*»" options:0 error:NULL];
    });
    NSString *s = activity ?: @"";
    if (quoted)
        s = [quoted stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, [s length]) withTemplate:@"‘…’"];
    return SKLCOneLine(s, 60);
}

static NSString *SKLCErrorCodeName(NSError *error) {
    if ([[error domain] isEqualToString:SKAskErrorDomain] == NO)
        return [NSString stringWithFormat:@"%@(%ld)", [error domain], (long)[error code]];
    NSString *name;
    switch ((SKAskErrorCode)[error code]) {
        case SKAskErrorMissingAPIKey: name = @"MissingAPIKey"; break;
        case SKAskErrorInvalidAPIKey: name = @"InvalidAPIKey"; break;
        case SKAskErrorNoText: name = @"NoText"; break;
        case SKAskErrorNetwork: name = @"Network"; break;
        case SKAskErrorRateLimited: name = @"RateLimited"; break;
        case SKAskErrorOverloaded: name = @"Overloaded"; break;
        case SKAskErrorAPI: name = @"API"; break;
        case SKAskErrorCancelled: name = @"Cancelled"; break;
        default: name = @"?"; break;
    }
    return [NSString stringWithFormat:@"SKAskError%@(%ld)", name, (long)[error code]];
}

// Everything the session's error carries, in a fixed order, as key=value.
static NSString *SKLCErrorFields(NSError *error) {
    NSDictionary *info = [error userInfo];
    NSMutableArray *parts = [NSMutableArray array];
    id status = [info objectForKey:SKAskHTTPStatusErrorKey];
    [parts addObject:[NSString stringWithFormat:@"http=%@", status ?: @"-"]];
    id type = [info objectForKey:SKAskAPIErrorTypeErrorKey];
    [parts addObject:[NSString stringWithFormat:@"type=%@", type ? SKLCOneLine([type description], 60) : @"-"]];
    id code = [info objectForKey:SKAskAPIErrorCodeErrorKey];
    if (code)
        [parts addObject:[NSString stringWithFormat:@"error_code=%@", SKLCOneLine([code description], 60)]];
    id responseStatus = [info objectForKey:SKAskResponseStatusErrorKey];
    if (responseStatus)
        [parts addObject:[NSString stringWithFormat:@"response-status=%@", responseStatus]];
    [parts addObject:[NSString stringWithFormat:@"error=%@", SKLCErrorCodeName(error)]];
    [parts addObject:[NSString stringWithFormat:@"description=\"%@\"", SKLCOneLine([error localizedDescription], SKLC_MESSAGE_LENGTH)]];
    // the API's own message, when the description is a friendlier rewording
    id reason = [info objectForKey:NSLocalizedFailureReasonErrorKey];
    if ([reason isKindOfClass:[NSString class]] && [(NSString *)reason length] > 0)
        [parts addObject:[NSString stringWithFormat:@"api-message=\"%@\"", SKLCOneLine(reason, SKLC_MESSAGE_LENGTH)]];
    id requestID = [info objectForKey:SKAskRequestIDErrorKey];
    if (requestID)
        [parts addObject:[NSString stringWithFormat:@"request_id=%@", SKLCOneLine([requestID description], 80)]];
    NSError *underlying = [info objectForKey:NSUnderlyingErrorKey];
    if ([underlying isKindOfClass:[NSError class]])
        [parts addObject:[NSString stringWithFormat:@"underlying=%@(%ld) \"%@\"", [underlying domain], (long)[underlying code], SKLCOneLine([underlying localizedDescription], 160)]];
    return [parts componentsJoinedByString:@" "];
}

static NSString *SKLCShortErrorSummary(NSError *error) {
    NSDictionary *info = [error userInfo];
    id status = [info objectForKey:SKAskHTTPStatusErrorKey];
    id type = [info objectForKey:SKAskAPIErrorTypeErrorKey];
    if (status || type)
        return [NSString stringWithFormat:@"http=%@ %@", status ?: @"-", type ?: @"(no API error type)"];
    return SKLCErrorCodeName(error);
}

static NSString *SKLCReadingModeName(SKAskReadingMode mode) {
    switch (mode) {
        case SKAskReadingModeMoreWhenNeeded: return @"More When Needed";
        case SKAskReadingModePassagesOnly: return @"Passages Only";
    }
    return [NSString stringWithFormat:@"%ld", (long)mode];
}

static NSString *SKLCPageImagesModeName(SKAskPageImagesMode mode) {
    switch (mode) {
        case SKAskPageImagesModeAutomatic: return @"Automatic";
        case SKAskPageImagesModeAlways: return @"Always";
        case SKAskPageImagesModeNever: return @"Never";
    }
    return [NSString stringWithFormat:@"%ld", (long)mode];
}

static NSString *SKLCWorkPagesModeName(SKAskWorkPagesMode mode) {
    switch (mode) {
        case SKAskWorkPagesModeAutomatic: return @"Automatic";
        case SKAskWorkPagesModeWhenAsked: return @"Only When Asked";
        case SKAskWorkPagesModeOff: return @"Off";
        case SKAskWorkPagesModePagesOnly: return @"Pages Only";
    }
    return [NSString stringWithFormat:@"%ld", (long)mode];
}

static NSString *SKLCStateName(SKAskSessionState state) {
    switch (state) {
        case SKAskSessionStateIdle: return @"Idle";
        case SKAskSessionStateIndexing: return @"Indexing";
        case SKAskSessionStateRetrieving: return @"Retrieving";
        case SKAskSessionStateWaiting: return @"Waiting";
        case SKAskSessionStateStreaming: return @"Streaming";
    }
    return [NSString stringWithFormat:@"%ld", (long)state];
}

#pragma mark The test document

// Invented places and figures, so that a right answer can only come from
// the document. Each page has a fact for a question, a closing word, and a
// check word that must come back out of -[PDFPage string].
static NSArray<NSDictionary *> *SKLCPageContents(void) {
    return @[
        @{@"title": @"1. Volcanoes of the Ashen Coast",
          @"p1": @"The Ashen Coast is a chain of seven low volcanoes that runs along the northern shore of the island of Corvath. The largest of them, Mount Sorrel, last erupted in the spring of 1911, when a curtain of lava closed the old coast road for two summers. Geologists describe the chain as a row of shield volcanoes with gentle slopes, broad summit craters and long tongues of basalt that reach the sea.",
          @"p2": @"The ash that falls on the fishing village of Ostrel is violet-grey, a colour the villagers call heronwing. It settles on roofs and nets after every minor eruption and is swept into the harbour by the autumn rains. Farmers on the lower slopes plough the ash into their fields, where it makes the soil dark, loose and unusually rich in potassium.",
          @"notes": @[@"tremor counts at the Sorrel station were logged and filed", @"the crater lake was sampled for sulphur and temperature", @"the lava tubes below the village were walked and measured", @"steam vents on the eastern slope were photographed"],
          @"closing": @"GRANITE", @"check": @"heronwing"},
        @{@"title": @"2. Honeybees of the Mirelands",
          @"p1": @"The Mirelands are a flat country of reed beds, slow rivers and small islands south of the Ashen Coast. Beekeeping there is older than the written record, and the hives are still made from woven reed rather than wooden boxes. The bees forage on water mint, purple loosestrife and the white clover that grows along the dykes.",
          @"p2": @"The Mireland cooperative keeps 412 hives on the reed islands and moves them by flat-bottomed boat twice a year. Its honey is pale green when fresh and darkens to amber over the winter. Each spring the beekeepers count the colonies that survived the cold months and record the figure in a ledger kept at the cooperative hall.",
          @"notes": @[@"the reed hives on the north islands were inspected for mites", @"swarms were caught along the dykes and rehoused", @"the water mint bloom was mapped by boat", @"honey from the east islands was weighed at the hall"],
          @"closing": @"AMBER", @"check": @"loosestrife"},
        @{@"title": @"3. The Corvath Lighthouse",
          @"p1": @"The Corvath lighthouse stands on a granite spur at the western tip of the island, where three shipping lanes meet. Its tower is fifty-two metres tall and painted in red and white bands so that it can be seen in daylight from far out at sea. A spiral of two hundred and nine steps leads to the lantern room.",
          @"p2": @"The Corvath light was first lit in 1873 and flashes white every 7.5 seconds. The original lamp burned rapeseed oil and was replaced by an electric lamp in 1931. Keepers lived at the foot of the tower with their families until the light was made automatic, and their cottages are now a small museum.",
          @"notes": @[@"the lantern glass was cleaned and the clockwork wound", @"the fog signal was tested in the evening calm", @"passing ships were counted from the gallery", @"the keepers' cottages were aired and the logbooks checked"],
          @"closing": @"COBALT", @"check": @"rapeseed"},
        @{@"title": @"4. Sourdough in the Hill Bakeries",
          @"p1": @"The hill villages above the Mirelands bake almost all of their bread with sourdough starters that are kept alive for decades. A starter is a paste of flour and water in which wild yeasts and lactic bacteria live together. Bakers feed their starters every morning and pass portions of them to neighbours, so that many villages share a single family of cultures.",
          @"p2": @"The oldest starter still in use belongs to the bakery at Hollin and is said to date from 1857. Hill bakers favour a long, cool rise of up to eighteen hours, which gives the loaves a thick crust and a mild sour taste. Rye is mixed with wheat in winter, when the mills grind the rye harvest.",
          @"notes": @[@"the Hollin starter was fed and its rise timed", @"rye and wheat flours were blended for the winter loaves", @"the bread ovens were fired with beech wood", @"loaves were weighed and their crusts compared"],
          @"closing": @"SAFFRON", @"check": @"Hollin"},
        @{@"title": @"5. Glacier Retreat at Vellan Fjord",
          @"p1": @"Vellan Fjord cuts deep into the mountains on the eastern side of the island, and the Vellan glacier flows into its innermost arm. Photographs from the early twentieth century show the ice reaching the water along a front more than a kilometre wide. Today the front stands well back from the shore and ends on bare rock.",
          @"p2": @"Since 1950 the Vellan glacier has retreated 4.2 kilometres up the fjord. Most of the loss happened after 1990, when summers became longer and the winter snow line rose. Meltwater now forms a chain of small turquoise lakes on the ground the ice has left behind.",
          @"notes": @[@"the ice front was located with a hand-held range finder", @"the meltwater lakes were sounded from a small boat", @"stakes on the upper glacier were read for summer melt", @"the snow line was photographed from the ridge"],
          @"closing": @"JUNIPER", @"check": @"turquoise"},
        @{@"title": @"5.1 The Survey Expedition",
          @"p1": @"Every few years a small expedition spends the summer on the Vellan glacier to measure how quickly it is thinning. The team camps on a moraine ridge above the ice and travels by ski and on foot. Its measurements are compared with aerial photographs taken since the middle of the last century.",
          @"p2": @"The survey expedition of 2019 was led by the geologist Hanne Solberg. Her team drilled eleven boreholes through the ice and found that the glacier was more than one hundred and forty metres thick at its centre. The expedition's report recommended that the measurements be repeated every five years.",
          @"notes": @[@"boreholes were drilled near the central flow line", @"the moraine camp was supplied by a pack train", @"ice thickness was recorded with a radar sledge", @"aerial photographs were compared with the ground survey"],
          @"closing": @"MARBLE", @"check": @"Solberg"}
    ];
}

static NSString * const SKLCCaption = @"Plate A. Peaks above Vellan Fjord at midsummer.";
static NSString * const SKLCPlateOutlineLabel = @"Plate A";

static NSAttributedString *SKLCPageText(NSDictionary *page) {
    NSFont *body = [NSFont fontWithName:@"Helvetica" size:10.0] ?: [NSFont systemFontOfSize:10.0];
    NSFont *heading = [NSFont fontWithName:@"Helvetica-Bold" size:15.0] ?: [NSFont boldSystemFontOfSize:15.0];
    NSFont *subheading = [NSFont fontWithName:@"Helvetica-Bold" size:11.0] ?: [NSFont boldSystemFontOfSize:11.0];
    NSMutableParagraphStyle *style = [[NSParagraphStyle defaultParagraphStyle] mutableCopy];
    [style setParagraphSpacing:6.0];
    NSColor *black = [NSColor blackColor];
    NSDictionary *bodyAttributes = @{NSFontAttributeName: body, NSForegroundColorAttributeName: black, NSParagraphStyleAttributeName: style};
    NSDictionary *headingAttributes = @{NSFontAttributeName: heading, NSForegroundColorAttributeName: black, NSParagraphStyleAttributeName: style};
    NSDictionary *subheadingAttributes = @{NSFontAttributeName: subheading, NSForegroundColorAttributeName: black, NSParagraphStyleAttributeName: style};

    NSMutableAttributedString *text = [[NSMutableAttributedString alloc] init];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:[[page objectForKey:@"title"] stringByAppendingString:@"\n"] attributes:headingAttributes]];
    NSString *paragraphs = [NSString stringWithFormat:@"%@\n%@\n", [page objectForKey:@"p1"], [page objectForKey:@"p2"]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:paragraphs attributes:bodyAttributes]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:@"Field notes\n" attributes:subheadingAttributes]];
    // bulk, so that the document is larger than the passages sent per question
    NSArray *notes = [page objectForKey:@"notes"];
    NSMutableString *noteLines = [NSMutableString string];
    for (NSUInteger i = 0; i < 12; i++)
        [noteLines appendFormat:@"Field note %lu (week %lu): %@.\n", (unsigned long)(i + 1), (unsigned long)(2 + 3 * i), [notes objectAtIndex:i % [notes count]]];
    [noteLines appendFormat:@"Closing note: the word for this page is %@.", [page objectForKey:@"closing"]];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:noteLines attributes:bodyAttributes]];
    return text;
}

static void SKLCDrawWithAppKit(CGContextRef context, void (^drawing)(void)) {
    NSGraphicsContext *graphicsContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:graphicsContext];
    drawing();
    [NSGraphicsContext restoreGraphicsState];
}

// Three filled triangles in a row and an outlined circle above them: an
// answer that gets the count and the shape right has seen the page.
static void SKLCDrawFigure(CGContextRef context) {
    CGContextSaveGState(context);
    CGContextSetGrayFillColor(context, 0.3, 1.0);
    for (NSUInteger i = 0; i < 3; i++) {
        CGFloat left = 96.0 + 150.0 * i;
        CGContextMoveToPoint(context, left, 260.0);
        CGContextAddLineToPoint(context, left + 120.0, 260.0);
        CGContextAddLineToPoint(context, left + 60.0, 400.0);
        CGContextClosePath(context);
        CGContextFillPath(context);
    }
    CGContextSetGrayStrokeColor(context, 0.0, 1.0);
    CGContextSetLineWidth(context, 4.0);
    CGContextStrokeEllipseInRect(context, CGRectMake(261.0, 500.0, 90.0, 90.0));
    CGContextRestoreGState(context);
}

static NSUInteger SKLCNonWhitespaceLength(NSString *string) {
    NSUInteger count = 0, length = [string length];
    NSCharacterSet *space = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (NSUInteger i = 0; i < length; i++) {
        if ([space characterIsMember:[string characterAtIndex:i]] == NO)
            count++;
    }
    return count;
}

// (label, zero-based page index, depth) for every entry, depth first.
static void SKLCCollectOutline(PDFDocument *document, PDFOutline *item, NSUInteger depth, NSMutableArray *into) {
    if (item == nil || depth > 8)
        return;
    for (NSUInteger i = 0; i < [item numberOfChildren] && [into count] < 2000; i++) {
        PDFOutline *child = [item childAtIndex:i];
        if (child == nil)
            continue;
        PDFPage *page = [[child destination] page];
        NSUInteger index = page ? [document indexForPage:page] : NSNotFound;
        [into addObject:@[[child label] ?: @"", [NSNumber numberWithUnsignedInteger:index], [NSNumber numberWithUnsignedInteger:depth]]];
        SKLCCollectOutline(document, child, depth + 1, into);
    }
}

static NSUInteger SKLCCountFacts(NSString *text, NSArray<NSArray<NSString *> *> *facts) {
    NSUInteger found = 0;
    for (NSArray<NSString *> *alternatives in facts) {
        for (NSString *alternative in alternatives) {
            if ([text rangeOfString:alternative options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound) {
                found++;
                break;
            }
        }
    }
    return found;
}

#pragma mark Steps

@interface SKLCStep : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *purpose;
@property (nonatomic, copy) NSString *question;
@property (nonatomic) BOOL passagesOnly;
@property (nonatomic) BOOL expectTools;      // a warning when no tool round was used
@property (nonatomic) BOOL expectNoTools;    // a warning when tools were used although the passages sufficed
@property (nonatomic) BOOL forbidTools;      // a failure when tools were used (Passages Only offers none)
@property (nonatomic) BOOL expectCitations;
@property (nonatomic) BOOL followUp;
@property (nonatomic, copy) NSArray<NSNumber *> *expectedReadPages;
@property (nonatomic, copy) NSArray<NSNumber *> *expectedImagePages;
@property (nonatomic, copy) NSArray<NSNumber *> *expectedCitedPages;
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *expectedFacts;
@property (nonatomic, copy) NSString *skipReason;
// round 8: steps that ask for Claude's pages
@property (nonatomic) BOOL makesPages;
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *expectedKindGroups;   // each group: one of these kinds
@property (nonatomic) BOOL forbidFailedLibraries;
// the long document's steps (section reading, search)
@property (nonatomic) BOOL longDocument;
@property (nonatomic) BOOL freshConversation;   // a New Conversation before it
// several questions in one conversation (page-grow, page-notebook)
@property (nonatomic, copy) NSArray<NSString *> *turns;
@property (nonatomic) NSUInteger turnIndex;
@property (nonatomic) BOOL bandsOnLastTurnOnly;
@property (nonatomic, copy) NSString *turnLabel;          // "page-grow-t2": tags and image names
@property (nonatomic, strong) NSMutableArray *turnFailures;
@property (nonatomic, strong) NSMutableArray *turnWarnings;
@property (nonatomic, strong) NSMutableArray<NSString *> *turnSummaries;   // per turn: pages, length, carry-over
@property (nonatomic, strong) NSMutableSet<NSString *> *turnTitles;
@property (nonatomic, weak) SKAskWorkPage *previousNewestPage;
@property (nonatomic) BOOL titleChanged;
// round 9: Pages Only mode for this step (set for it, Automatic again after it)
@property (nonatomic) BOOL pagesOnlyMode;
@property (nonatomic, strong) SKAskAnswer *turnAnswer;
@property (nonatomic, strong) NSMutableArray<NSString *> *pagesOnlyNotes;   // per turn, for the summary
@property (nonatomic, copy) NSString *longKind;                       // section, search, compare
@property (nonatomic, copy) NSArray<NSArray<NSNumber *> *> *longSectionPages;   // [first, last], 1-based
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *longCodes;
// results
@property (nonatomic, copy) NSString *result;   // PASS WARN FAIL TIMEOUT SKIP
@property (nonatomic, copy) NSString *failureSummary;
@property (nonatomic) NSUInteger toolRounds;
@end

@implementation SKLCStep
@end

#pragma mark -

@interface SKAskLiveCheck () <SKAskSessionDelegate>
@property (nonatomic, strong) SKAskSession *session;
@property (nonatomic, strong) PDFDocument *document;
@property (nonatomic, copy) NSArray<SKLCStep *> *steps;
@property (nonatomic) NSUInteger stepIndex;
@property (nonatomic) NSUInteger token;
@property (nonatomic) BOOL stepActive;
@property (nonatomic) BOOL waitingForIndex;
@property (nonatomic) BOOL builtInDocument;
@property (nonatomic) BOOL anyStepSucceeded;
@property (nonatomic) BOOL finished;
@property (nonatomic) NSTimeInterval stepTimeout;
@property (nonatomic) CFAbsoluteTime phaseStart;
@property (nonatomic, copy) NSDictionary *originalArguments;
@property (nonatomic) BOOL argumentsChanged;
@property (nonatomic, strong) NSTimer *heartbeatTimer;
// the step in flight
@property (nonatomic) NSUInteger maxToolRounds;
@property (nonatomic) NSUInteger retries;
@property (nonatomic, strong) NSMutableArray<NSString *> *retryReasons;
@property (nonatomic, strong) NSMutableArray<NSString *> *activities;
@property (nonatomic, copy) NSString *lastActivity;
@property (nonatomic) SKAskSessionState lastBusyState;
@property (nonatomic) NSUInteger notesTakenBack;
@property (nonatomic) NSUInteger lastTextLength;
@property (nonatomic) NSUInteger answersBefore;
@property (nonatomic) NSUInteger totalToolRounds;
// round 8: pages
@property (nonatomic) NSUInteger pagesBefore;
@property (nonatomic, strong) NSMapTable *pageSeen;      // SKAskWorkPage -> NSNumber (time first seen)
@property (nonatomic, strong) NSMapTable *pageSettled;   // SKAskWorkPage -> NSNumber (time it became Ready or Failed)
@property (nonatomic, copy) NSString *outputDirectory;
@property (nonatomic) double runLimit;                   // 0: none
@property (nonatomic) NSUInteger imagesWritten;
// the long document: built once, its own session (indexed on first use)
@property (nonatomic, strong) PDFDocument *longDocument;
@property (nonatomic) NSUInteger longDocumentTokens;
@property (nonatomic, strong) SKAskSession *shortSession;
@property (nonatomic, strong) SKAskSession *longSession;
@property (nonatomic, strong) NSMutableArray<NSString *> *rawActivities;   // long steps: the activities as shown
// round 9: new versions that replaced a page during the question (same row, so not beyond pagesBefore)
@property (nonatomic, strong) NSMutableArray<SKAskWorkPage *> *replacedThisTurn;
@property (nonatomic) NSUInteger replacementsThisTurn;
@end

@implementation SKAskLiveCheck

#pragma mark Activation

+ (void)load {
    @autoreleasepool {
        // Only the process arguments are consulted here (before main); the
        // argument domain is checked again once the app has launched.
        NSArray *args = [[NSProcessInfo processInfo] arguments];
        NSUInteger i = [args indexOfObject:@"-SKAskLiveCheck"];
        if (i == NSNotFound || i + 1 >= [args count])
            return;
        if ([[args objectAtIndex:i + 1] boolValue] == NO)
            return;
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(applicationDidFinishLaunching:) name:NSApplicationDidFinishLaunchingNotification object:nil];
    }
}

+ (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:NSApplicationDidFinishLaunchingNotification object:nil];
    id value = SKLCArgument(SKLCEnableKey);
    if ([value respondsToSelector:@selector(boolValue)] == NO || [value boolValue] == NO)
        return;
    static SKAskLiveCheck *liveCheck = nil;
    if (liveCheck == nil) {
        liveCheck = [[SKAskLiveCheck alloc] init];
        // let Skim finish its own launch work (reopening windows...) first
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [liveCheck start];
        });
    }
}

#pragma mark Run

- (void)start {
    SKLCStartTime = CFAbsoluteTimeGetCurrent();
    [self setRetryReasons:[NSMutableArray array]];
    [self setActivities:[NSMutableArray array]];

    id fromEnvironmentValue = SKLCArgument(SKLCKeyFromEnvironmentKey);
    BOOL keyFromEnvironment = [fromEnvironmentValue respondsToSelector:@selector(boolValue)] && [fromEnvironmentValue boolValue];
    SKLCLog(@"Find and Ask live check: asks Claude a series of questions through the REAL Anthropic API with %@; this costs a few cents. The key and the document's text are never printed; answers are cut to their first %d characters.", keyFromEnvironment ? @"the API key from the environment" : @"the API key stored in your Keychain", SKLC_EXCERPT_LENGTH);

    // Latch the test-endpoint decision before the argument domain is touched.
    BOOL testEndpoint = [SKAskSettings isUsingTestEndpoint] || SKLCArgument(SKAskTestEndpointKey) != nil;
    id selfTest = SKLCArgument(SKLCSelfTestKey);
    if ([selfTest respondsToSelector:@selector(boolValue)] && [selfTest boolValue]) {
        [self notRun:@"-SKAskSelfTest YES is also on the command line; run the live check on its own"];
        return;
    }
    if (testEndpoint) {
        [self notRun:@"-SKAskTestEndpoint is on the command line; the live check only talks to the real API"];
        return;
    }

    [self logEnvironment];

    if (keyFromEnvironment) {
        // Read only with both flags; held in memory for this run, never
        // stored, never printed (not even its length), and taken out of the
        // environment so that nothing started later inherits it.
        const char *raw = getenv(SKLCKeyVariable);
        NSString *key = raw ? [NSString stringWithUTF8String:raw] : nil;
        NSMutableCharacterSet *junk = [[NSCharacterSet whitespaceAndNewlineCharacterSet] mutableCopy];
        [junk formUnionWithCharacterSet:[NSCharacterSet controlCharacterSet]];
        key = [[key componentsSeparatedByCharactersInSet:junk] componentsJoinedByString:@""];
        unsetenv(SKLCKeyVariable);
        if ([key length] == 0) {
            SKLCLog(@"VERDICT: NOT RUN - no key in the environment (-SKAskLiveCheckKeyFromEnvironment YES was given, but ANTHROPIC_API_KEY is empty or not set). exit=%d", SKLCExitNoKeyInEnvironment);
            [self quitWithStatus:SKLCExitNoKeyInEnvironment];
            return;
        }
        SKLCKeyGuard = [key copy];
        if ([SKAskSettings useInMemoryAPIKeyForLiveCheck:key] == NO) {
            [self notRun:@"the app would not hold the key from the environment in memory (the launch arguments do not allow it)"];
            return;
        }
        SKLCLog(@"API key: from the environment");
    } else {
        SKLCLog(@"reading the API key from the Keychain (if macOS asks whether Skim may use it, choose Allow)");
        if ([SKAskSettings hasAPIKey] == NO) {
            [self notRun:@"no API key is stored; set one in Skim (Shift-Cmd-F, the magnifier menu in the Ask field, Set API Key…) and run this again"];
            return;
        }
        SKLCKeyGuard = [[SKAskSettings APIKey] copy];
    }
    NSString *model = [SKAskSettings model];
    SKLCLog(@"model=%@ (%@); to try another, add -SKAskModel <id> (offered: %@)", model, [SKAskSettings displayNameForModel:model], [[SKAskSettings availableModels] componentsJoinedByString:@", "]);

    NSTimeInterval timeout = SKLC_DEFAULT_STEP_TIMEOUT;
    id timeoutValue = SKLCArgument(SKLCTimeoutKey);
    if ([timeoutValue respondsToSelector:@selector(doubleValue)] && [timeoutValue doubleValue] > 0.0)
        timeout = MIN(MAX([timeoutValue doubleValue], SKLC_MIN_STEP_TIMEOUT), SKLC_MAX_STEP_TIMEOUT);
    [self setStepTimeout:timeout];
    id runLimit = SKLCArgument(SKLCRunLimitKey);
    if ([runLimit respondsToSelector:@selector(doubleValue)] && [runLimit doubleValue] > 0.0)
        [self setRunLimit:MAX([runLimit doubleValue], 60.0)];
    id output = SKLCArgument(SKLCOutputKey);
    if ([output isKindOfClass:[NSString class]] && [(NSString *)output length] > 0) {
        NSString *directory = [(NSString *)output stringByExpandingTildeInPath];
        if ([[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL])
            [self setOutputDirectory:directory];
        else
            SKLCLog(@"WARN could not create the output directory for the page images; none will be written");
    }

    [self applyRunSettings];

    NSString *pdfPath = SKLCArgument(SKLCPDFKey);
    if (pdfPath != nil) {
        if ([self loadUserDocument:pdfPath] == NO)
            return;
    } else if ([self buildAndCheckTestDocument] == NO) {
        return;
    }

    if ([self selectSteps] == NO)
        return;
    NSUInteger pageSteps = 0;
    for (SKLCStep *step in [self steps])
        pageSteps += [step makesPages] ? 1 : 0;
    double budget = SKLC_INDEX_TIMEOUT + [[self steps] count] * (timeout + SKLC_GAP + 5.0) + pageSteps * 3.0 * SKLC_PAGE_TIMEOUT + 60.0;
    // with a run limit, the steps that would start too late are skipped and
    // the verdict comes in time; the watchdog is only the last resort
    if ([self runLimit] > 0.0)
        budget = [self runLimit] + 30.0;
    atomic_store(&SKLCDeadline, CFAbsoluteTimeGetCurrent() + budget);
    SKLCLog(@"steps: %@; limits: %.0fs per answer, %.0fs per page%@; page images: %@", [[[self steps] valueForKey:@"name"] componentsJoinedByString:@", "], timeout, SKLC_PAGE_TIMEOUT, [self runLimit] > 0.0 ? [NSString stringWithFormat:@", %.0fs for the run", [self runLimit]] : @"", [self outputDirectory] ? @"written to the output directory" : @"not written (no -SKAskLiveCheckOutput)");
    [self setPageSeen:[NSMapTable weakToStrongObjectsMapTable]];
    [self setPageSettled:[NSMapTable weakToStrongObjectsMapTable]];
    [self startWatchdog];

    // the long document only when a selected step needs it, built once
    BOOL needsLong = NO;
    for (SKLCStep *step in [self steps])
        needsLong = needsLong || [step longDocument];
    if (needsLong && [self buildAndCheckLongDocument] == NO)
        return;
    [self setRawActivities:[NSMutableArray array]];
    // each step's session is made, and its document indexed, when first needed
    [self scheduleNextStep];
}

- (void)logEnvironment {
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    NSString *name = [info objectForKey:@"CFBundleDisplayName"] ?: [info objectForKey:@"CFBundleName"] ?: @"Skim";
    NSString *version = [info objectForKey:@"CFBundleShortVersionString"] ?: @"?";
    NSString *build = [info objectForKey:@"CFBundleVersion"] ?: @"?";
    NSString *commit = [info objectForKey:SKLCCommitInfoKey] ?: @"(not recorded)";
    NSString *builtString = @"?";
    NSString *executable = [[NSBundle mainBundle] executablePath];
    NSDate *built = executable ? [[[NSFileManager defaultManager] attributesOfItemAtPath:executable error:NULL] fileModificationDate] : nil;
    if (built) {
        NSISO8601DateFormatter *formatter = [[NSISO8601DateFormatter alloc] init];
        builtString = [formatter stringFromDate:built];
    }
    SKLCLog(@"app=%@ %@ (%@) commit=%@ executable-date=%@ macOS=%@", SKLCOneLine(name, 60), SKLCOneLine(version, 30), SKLCOneLine(build, 30), SKLCOneLine([commit description], 60), builtString, [[NSProcessInfo processInfo] operatingSystemVersionString]);
}

#pragma mark Settings (in memory only)

- (BOOL)replaceArgumentDomain:(NSDictionary *)arguments {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    @try {
        [defaults removeVolatileDomainForName:NSArgumentDomain];
        [defaults setVolatileDomain:arguments forName:NSArgumentDomain];
    }
    @catch (id exception) {
        SKLCLog(@"WARN changing the in-memory settings raised %@", SKLCOneLine([exception description], 200));
        return NO;
    }
    return YES;
}

- (BOOL)setArgument:(id)value forKey:(NSString *)key {
    NSMutableDictionary *arguments = [[[NSUserDefaults standardUserDefaults] volatileDomainForName:NSArgumentDomain] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (value)
        [arguments setObject:value forKey:key];
    else
        [arguments removeObjectForKey:key];
    [self setArgumentsChanged:YES];
    return [self replaceArgumentDomain:arguments];
}

- (void)applyRunSettings {
    SKAskReadingMode userReading = [SKAskSettings readingMode];
    SKAskPageImagesMode userImages = [SKAskSettings pageImagesMode];
    SKAskWorkPagesMode userWork = [SKAskSettings workPagesMode];
    NSUInteger userBudget = [SKAskSettings contextTokenBudget];
    [self setOriginalArguments:[[[NSUserDefaults standardUserDefaults] volatileDomainForName:NSArgumentDomain] copy] ?: @{}];

    // The defaults the app ships with, so that every user's run asks the same
    // requests, plus the smallest passage budget (see SKLC_PASSAGE_BUDGET).
    [self setArgument:[NSNumber numberWithInteger:SKAskReadingModeMoreWhenNeeded] forKey:SKAskReadingModeKey];
    [self setArgument:[NSNumber numberWithInteger:SKAskPageImagesModeAutomatic] forKey:SKAskPageImagesModeKey];
    [self setArgument:[NSNumber numberWithInteger:SKAskWorkPagesModeAutomatic] forKey:SKAskWorkPagesModeKey];
    [self setArgument:[NSNumber numberWithInteger:SKLC_PASSAGE_BUDGET] forKey:SKAskContextTokenBudgetKey];

    NSMutableArray *notApplied = [NSMutableArray array];
    if ([SKAskSettings readingMode] != SKAskReadingModeMoreWhenNeeded)
        [notApplied addObject:@"reading mode"];
    if ([SKAskSettings pageImagesMode] != SKAskPageImagesModeAutomatic)
        [notApplied addObject:@"page images"];
    if ([SKAskSettings workPagesMode] != SKAskWorkPagesModeAutomatic)
        [notApplied addObject:@"Claude's pages"];
    if ([SKAskSettings contextTokenBudget] != SKLC_PASSAGE_BUDGET)
        [notApplied addObject:@"passage budget"];

    SKLCLog(@"settings for this run: reading=%@ page-images=%@ claudes-pages=%@ passages=%lu tokens (yours: %@, %@, %@, %lu); in memory only, put back at the end; timeout %.0fs per question",
            SKLCReadingModeName([SKAskSettings readingMode]), SKLCPageImagesModeName([SKAskSettings pageImagesMode]), SKLCWorkPagesModeName([SKAskSettings workPagesMode]), (unsigned long)[SKAskSettings contextTokenBudget],
            SKLCReadingModeName(userReading), SKLCPageImagesModeName(userImages), SKLCWorkPagesModeName(userWork), (unsigned long)userBudget, [self stepTimeout]);
    if ([notApplied count] > 0)
        SKLCLog(@"WARN could not apply: %@ (the app did not report the value set for the run); results may differ from other runs", [notApplied componentsJoinedByString:@", "]);
}

// Pages Only for one step, in the argument domain; Automatic (the run's
// setting) again after it. restoreSettings puts the launch values back at the end.
- (BOOL)setPagesOnlyForStep:(BOOL)on {
    SKAskWorkPagesMode mode = on ? SKAskWorkPagesModePagesOnly : SKAskWorkPagesModeAutomatic;
    [self setArgument:[NSNumber numberWithInteger:mode] forKey:SKAskWorkPagesModeKey];
    BOOL applied = [SKAskSettings workPagesMode] == mode && [[self session] pagesOnly] == on;
    SKLCLog(@"settings: Claude's pages %@ for %@ (session pagesOnly %d)", SKLCWorkPagesModeName([SKAskSettings workPagesMode]), on ? @"this step" : @"the rest of the run", [[self session] pagesOnly]);
    return applied;
}

- (BOOL)setReadingModeForRun:(SKAskReadingMode)mode {
    [self setArgument:[NSNumber numberWithInteger:mode] forKey:SKAskReadingModeKey];
    return [SKAskSettings readingMode] == mode;
}

// YES when the argument domain is back to what it was at launch.
- (BOOL)restoreSettings {
    if ([self argumentsChanged] == NO)
        return YES;
    NSDictionary *original = [self originalArguments] ?: @{};
    [self replaceArgumentDomain:original];
    [self setArgumentsChanged:NO];
    NSDictionary *now = [[NSUserDefaults standardUserDefaults] volatileDomainForName:NSArgumentDomain] ?: @{};
    return [now isEqualToDictionary:original];
}

#pragma mark Documents

- (BOOL)buildAndCheckTestDocument {
    [self setBuiltInDocument:YES];
    NSArray<NSDictionary *> *pages = SKLCPageContents();
    NSMutableArray<NSString *> *problems = [NSMutableArray array];

    const CGRect mediaBox = CGRectMake(0.0, 0.0, 612.0, 792.0);
    const NSRect textRect = NSMakeRect(72.0, 72.0, 468.0, 648.0);
    NSMutableData *data = [NSMutableData data];
    CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)data);
    NSDictionary *auxiliaryInfo = @{(__bridge NSString *)kCGPDFContextTitle: @"Find and Ask live check",
                                    (__bridge NSString *)kCGPDFContextCreator: @"Skim (Find and Ask) live check"};
    CGContextRef context = consumer ? CGPDFContextCreate(consumer, &mediaBox, (__bridge CFDictionaryRef)auxiliaryInfo) : NULL;
    if (context == NULL) {
        if (consumer)
            CGDataConsumerRelease(consumer);
        [self setupFailed:@"could not create a PDF context"];
        return NO;
    }
    for (NSUInteger i = 0; i < [pages count]; i++) {
        NSAttributedString *text = SKLCPageText([pages objectAtIndex:i]);
        NSRect needed = [text boundingRectWithSize:NSMakeSize(NSWidth(textRect), CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin];
        if (NSHeight(needed) > NSHeight(textRect))
            [problems addObject:[NSString stringWithFormat:@"page %lu text needs %.0fpt of %.0fpt", (unsigned long)(i + 1), NSHeight(needed), NSHeight(textRect)]];
        CGPDFContextBeginPage(context, NULL);
        SKLCDrawWithAppKit(context, ^{
            [text drawInRect:textRect];
        });
        CGPDFContextEndPage(context);
    }
    NSFont *captionFont = [NSFont fontWithName:@"Helvetica-Oblique" size:10.0] ?: [NSFont systemFontOfSize:10.0];
    NSAttributedString *caption = [[NSAttributedString alloc] initWithString:SKLCCaption attributes:@{NSFontAttributeName: captionFont, NSForegroundColorAttributeName: [NSColor blackColor]}];
    CGPDFContextBeginPage(context, NULL);
    SKLCDrawFigure(context);
    SKLCDrawWithAppKit(context, ^{
        [caption drawInRect:NSMakeRect(72.0, 180.0, 468.0, 40.0)];
    });
    CGPDFContextEndPage(context);
    CGPDFContextClose(context);
    CGContextRelease(context);
    CGDataConsumerRelease(consumer);

    PDFDocument *document = [data length] > 0 ? [[PDFDocument alloc] initWithData:data] : nil;
    NSUInteger expectedPages = [pages count] + 1;
    if (document == nil || [document pageCount] != expectedPages) {
        [self setupFailed:[NSString stringWithFormat:@"PDFKit read %lu pages from %lu bytes of generated PDF, expected %lu", (unsigned long)[document pageCount], (unsigned long)[data length], (unsigned long)expectedPages]];
        return NO;
    }

    // outline: the root must belong to the document before children go in
    [document setOutlineRoot:[[PDFOutline alloc] init]];
    PDFOutline *root = [document outlineRoot];
    NSMutableArray *expectedOutline = [NSMutableArray array];   // (label, page, depth)
    if (root == nil) {
        [problems addObject:@"the document did not keep its outline root"];
    } else {
        PDFOutline *lastTop = nil;
        for (NSUInteger i = 0; i <= [pages count]; i++) {
            BOOL plate = i == [pages count];
            NSString *label = plate ? SKLCPlateOutlineLabel : [[pages objectAtIndex:i] objectForKey:@"title"];
            BOOL nested = plate == NO && [label hasPrefix:@"5.1"];
            PDFPage *page = [document pageAtIndex:i];
            NSRect bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
            PDFOutline *item = [[PDFOutline alloc] init];
            [item setLabel:label];
            [item setDestination:[[PDFDestination alloc] initWithPage:page atPoint:NSMakePoint(NSMinX(bounds), NSMaxY(bounds))]];
            PDFOutline *parent = (nested && lastTop) ? lastTop : root;
            [parent insertChild:item atIndex:[parent numberOfChildren]];
            if (parent == root)
                lastTop = item;
            [expectedOutline addObject:@[label, [NSNumber numberWithUnsignedInteger:i], [NSNumber numberWithUnsignedInteger:parent == root ? 0 : 1]]];
        }
    }

    // text: every text page must give its words back through PDFKit
    NSUInteger minLength = NSUIntegerMax, maxLength = 0, totalLength = 0;
    for (NSUInteger i = 0; i < [pages count]; i++) {
        NSDictionary *content = [pages objectAtIndex:i];
        NSString *string = [[document pageAtIndex:i] string] ?: @"";
        NSUInteger length = SKLCNonWhitespaceLength(string);
        minLength = MIN(minLength, length);
        maxLength = MAX(maxLength, length);
        totalLength += [string length];
        if (length < 500)
            [problems addObject:[NSString stringWithFormat:@"page %lu gave back only %lu characters of text", (unsigned long)(i + 1), (unsigned long)length]];
        for (NSString *word in @[[content objectForKey:@"check"], [content objectForKey:@"closing"]]) {
            if ([string rangeOfString:word].location == NSNotFound)
                [problems addObject:[NSString stringWithFormat:@"page %lu text lacks its check word %lu", (unsigned long)(i + 1), (unsigned long)([word isEqualToString:[content objectForKey:@"check"]] ? 1 : 2)]];
        }
    }
    NSString *plateText = [[[document pageAtIndex:[pages count]] string] ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([plateText rangeOfString:@"Plate"].location == NSNotFound || [plateText length] > 200)
        [problems addObject:[NSString stringWithFormat:@"drawing page gave back %lu characters, expected only its caption", (unsigned long)[plateText length]]];

    NSMutableArray *outline = [NSMutableArray array];
    SKLCCollectOutline(document, [document outlineRoot], 0, outline);
    if ([outline isEqualToArray:expectedOutline] == NO)
        [problems addObject:[NSString stringWithFormat:@"outline has %lu entries, expected %lu, or an entry points at the wrong page", (unsigned long)[outline count], (unsigned long)[expectedOutline count]]];

    NSUInteger topLevel = [[document outlineRoot] numberOfChildren];
    NSString *summary = [NSString stringWithFormat:@"built-in test PDF in memory, %lu pages: text on p1-%lu (%lu-%lu characters each, %lu in all), p%lu a drawing with a %lu-character caption, outline %lu entries (%lu top level, 1 nested)",
                         (unsigned long)[document pageCount], (unsigned long)[pages count], (unsigned long)minLength, (unsigned long)maxLength, (unsigned long)totalLength,
                         (unsigned long)expectedPages, (unsigned long)[plateText length], (unsigned long)[outline count], (unsigned long)topLevel];
    if ([problems count] > 0) {
        SKLCLog(@"document: %@: CHECK FAILED: %@", summary, [problems componentsJoinedByString:@"; "]);
        [self setupFailed:@"the test PDF built in memory did not check out (see the document line)"];
        return NO;
    }
    SKLCLog(@"document: %@; every page's text, the drawing page and every outline entry checked: OK", summary);
    [self setDocument:document];
    [self setSteps:[self testDocumentSteps]];
    return YES;
}

- (BOOL)loadUserDocument:(id)pathValue {
    [self setBuiltInDocument:NO];
    if ([pathValue isKindOfClass:[NSString class]] == NO || [(NSString *)pathValue length] == 0) {
        [self notRun:@"-SKAskLiveCheckPDF needs a path"];
        return NO;
    }
    NSURL *url = [NSURL fileURLWithPath:[(NSString *)pathValue stringByExpandingTildeInPath]];
    PDFDocument *document = [[PDFDocument alloc] initWithURL:url];
    if (document == nil || [document pageCount] == 0) {
        [self notRun:@"the PDF given with -SKAskLiveCheckPDF could not be opened"];
        return NO;
    }
    if ([document isLocked]) {
        [self notRun:@"the PDF given with -SKAskLiveCheckPDF is locked with a password"];
        return NO;
    }
    NSUInteger pageCount = [document pageCount];
    NSUInteger scanned = MIN(pageCount, (NSUInteger)300);
    NSUInteger pagesWithText = 0, sparsest = 0, sparsestLength = NSUIntegerMax;
    for (NSUInteger i = 0; i < scanned; i++) {
        NSUInteger length = SKLCNonWhitespaceLength([[document pageAtIndex:i] string] ?: @"");
        if (length >= 20)
            pagesWithText++;
        if (length < sparsestLength) {
            sparsestLength = length;
            sparsest = i;
        }
    }
    NSMutableArray *outline = [NSMutableArray array];
    SKLCCollectOutline(document, [document outlineRoot], 0, outline);
    SKLCLog(@"document: your PDF (its name and text are not printed), %lu pages, text on %lu of the first %lu, outline %lu entries; the questions are generic, so answers are not checked for content",
            (unsigned long)pageCount, (unsigned long)pagesWithText, (unsigned long)scanned, (unsigned long)[outline count]);
    if (pagesWithText == 0) {
        [self notRun:@"the PDF has no extractable text in its first pages"];
        return NO;
    }
    [self setDocument:document];
    [self setSteps:[self userDocumentStepsWithOutline:outline sparsestPage:sparsest]];
    return YES;
}

#pragma mark The questions

- (NSArray<SKLCStep *> *)testDocumentSteps {
    NSMutableArray *steps = [NSMutableArray array];
    SKLCStep *step;

    step = [[SKLCStep alloc] init];
    [step setName:@"plain"];
    [step setPurpose:@"answer from the passages"];
    [step setQuestion:@"What colour is the ash that falls on the village of Ostrel?"];
    [step setExpectNoTools:YES];
    [step setExpectCitations:YES];
    [step setExpectedCitedPages:@[@0]];
    [step setExpectedFacts:@[@[@"violet"]]];
    [steps addObject:step];

    // Page numbers in words on purpose: digits ("pages 2-4") would be
    // pre-fetched into the passages by the app and read_pages never called.
    step = [[SKLCStep alloc] init];
    [step setName:@"read-pages"];
    [step setPurpose:@"whole pages two to four, read_pages"];
    [step setQuestion:@"Read pages two to four of this document in full. Each of those pages ends with a closing note that gives one word in capital letters. List the three words in page order."];
    [step setExpectTools:YES];
    [step setExpectedReadPages:@[@1, @2, @3]];
    [step setExpectedFacts:@[@[@"AMBER"], @[@"COBALT"], @[@"SAFFRON"]]];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"read-section"];
    [step setPurpose:@"a two-page section by its outline title, read_section"];
    [step setQuestion:@"Using the table of contents, read the whole section “Glacier Retreat at Vellan Fjord”, including its subsection. How far has the glacier retreated since 1950, and who led the survey expedition?"];
    [step setExpectTools:YES];
    [step setExpectCitations:YES];
    [step setExpectedReadPages:@[@4, @5]];
    [step setExpectedFacts:@[@[@"4.2"], @[@"Solberg"]]];
    [steps addObject:step];

    // No word the image policy treats as visual (figure, drawing, picture...),
    // so that the page is not attached up front and view_page is needed.
    step = [[SKLCStep alloc] init];
    [step setName:@"view-page"];
    [step setPurpose:@"the drawing-only page, view_page"];
    [step setQuestion:@"The last page of this document has almost no text. Look at that page itself, not just its text: how many triangles are on it, and what shape is above them?"];
    [step setExpectTools:YES];
    [step setExpectedImagePages:@[@6]];
    [step setExpectedFacts:@[@[@"three", @"3"], @[@"circle", @"circular", @"ring", @"round"]]];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"follow-up"];
    [step setPurpose:@"a follow-up to the answer before"];
    [step setQuestion:@"Judging by its caption, which chapter of the document does that page belong with? Give the chapter's title."];
    [step setFollowUp:YES];
    [step setExpectedFacts:@[@[@"Vellan", @"Glacier"]]];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"passages-only"];
    [step setPurpose:@"reading mode Passages Only, the round-5 request"];
    [step setQuestion:@"In what year was the Corvath lighthouse first lit?"];
    [step setPassagesOnly:YES];
    [step setForbidTools:YES];
    [step setExpectCitations:YES];
    [step setExpectedCitedPages:@[@2]];
    [step setExpectedFacts:@[@[@"1873"]]];
    [steps addObject:step];

    [steps addObjectsFromArray:[self pageSteps:YES]];
    [steps addObjectsFromArray:[self longDocumentSteps]];
    return steps;
}

// Round 8: what Claude itself writes on its pages (figures drawn by the
// bundled libraries). Short questions; the document is the built-in one, so
// printing a figure's source that fell back is harmless.
- (NSArray<SKLCStep *> *)pageSteps:(BOOL)builtInDocument {
    NSMutableArray *steps = [NSMutableArray array];
    SKLCStep *step;
    if (builtInDocument) {
        step = [[SKLCStep alloc] init];
        [step setName:@"F1"];
    [step setFreshConversation:YES];
        [step setPurpose:@"a page with a flowchart and a chart"];
        [step setQuestion:@"Make me a page with a flowchart of how the hill bakers keep a sourdough starter going, and a bar chart comparing the Corvath lighthouse's height with the Vellan glacier's thickness."];
        [step setMakesPages:YES];
        [step setExpectedKindGroups:@[@[@"mermaid", @"dot"], @[@"vega-lite", @"tikz"]]];
        [steps addObject:step];
    }

    step = [[SKLCStep alloc] init];
    [step setName:@"F2"];
    [step setFreshConversation:YES];
    [step setPurpose:@"a mathematical page with TikZ figures"];
    [step setQuestion:@"Make me a page with TikZ figures: a right triangle with labelled sides, a pgfplots plot of y = x squared, and a commutative square."];
    [step setMakesPages:YES];
    [step setExpectedKindGroups:@[@[@"tikz"]]];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"F3"];
    [step setFreshConversation:YES];
    [step setPurpose:@"a study sheet: callouts, footnote, pseudocode, Python, chemistry"];
    [step setQuestion:@"Make me a study sheet on binary search with a definition and a theorem callout, a footnote, pseudocode, a Python version, and the chemical equation for burning methane."];
    [step setMakesPages:YES];
    [step setExpectedKindGroups:@[@[@"pseudocode"]]];
    [step setForbidFailedLibraries:YES];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"F4"];
    [step setFreshConversation:YES];
    [step setPurpose:@"free choice of figures"];
    [step setQuestion:@"Make a one-page study sheet for this document with whatever figures help."];
    [step setMakesPages:YES];
    [steps addObject:step];

    // what Claude draws for a timeline (a table, a flowchart, a Mermaid timeline)
    step = [[SKLCStep alloc] init];
    [step setName:@"F5"];
    [step setFreshConversation:YES];
    [step setPurpose:@"a timeline of the dated events"];
    [step setQuestion:@"Make me a page with a timeline of the dated events in this document."];
    [step setMakesPages:YES];
    [steps addObject:step];

    if (builtInDocument) {
        // does Claude rewrite one page as it grows, or make new ones?
        step = [[SKLCStep alloc] init];
        [step setName:@"page-grow"];
        [step setFreshConversation:YES];
        [step setPurpose:@"one page grown over three explicit requests"];
        [step setTurns:@[@"Make a page titled \"Study notes\" with a short summary of the lighthouse.",
                         @"Add a section about the glacier to that page.",
                         @"Add a small chart of the glacier's retreat to the same page, under the glacier section."]];
        [step setQuestion:[[step turns] firstObject]];
        [step setMakesPages:YES];
        [steps addObject:step];

        step = [[SKLCStep alloc] init];
        [step setName:@"page-notebook"];
        [step setFreshConversation:YES];
        [step setPurpose:@"a standing instruction to keep one page, then ordinary questions"];
        [step setTurns:@[@"From now on, answer on one page titled \"Notes\": put each answer on that page and keep adding to it instead of answering in the chat. First: when was the lighthouse built?",
                         @"What erupted in 1911?",
                         @"Who led the 2019 survey?"]];
        [step setQuestion:[[step turns] firstObject]];
        [step setMakesPages:YES];
        [step setBandsOnLastTurnOnly:YES];
        [steps addObject:step];

        // round 9: Pages Only, three turns; the third should replace the second turn's page
        step = [[SKLCStep alloc] init];
        [step setName:@"pages-only"];
        [step setFreshConversation:YES];
        [step setPagesOnlyMode:YES];
        [step setPurpose:@"Pages Only mode: every reply a page; the third turn adds to the second's page"];
        [step setTurns:@[@"When was the lighthouse first lit, and what did its lamp burn?",
                         @"How far has the glacier retreated, and when?",
                         @"Add the 2019 survey's findings to that page."]];
        [step setQuestion:[[step turns] firstObject]];
        [step setMakesPages:YES];
        [steps addObject:step];
    }
    return steps;
}

// -SKAskLiveCheckSteps name,name: only those steps, in the order given
// (a name given twice runs once).
- (BOOL)selectSteps {
    id value = SKLCArgument(SKLCStepsKey);
    if ([value isKindOfClass:[NSString class]] == NO || [(NSString *)value length] == 0)
        return YES;
    NSMutableArray *wanted = [NSMutableArray array];
    for (NSString *part in [(NSString *)value componentsSeparatedByString:@","]) {
        NSString *name = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([name length] > 0)
            [wanted addObject:name];
    }
    NSArray *names = [[self steps] valueForKey:@"name"];
    for (NSString *name in wanted) {
        if ([names containsObject:name] == NO) {
            [self notRun:[NSString stringWithFormat:@"-SKAskLiveCheckSteps names a step that does not exist: %@ (steps: %@)", SKLCOneLine(name, 40), [names componentsJoinedByString:@", "]]];
            return NO;
        }
    }
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *name in wanted) {
        SKLCStep *step = [[self steps] objectAtIndex:[names indexOfObject:name]];
        if ([kept containsObject:step] == NO)
            [kept addObject:step];
    }
    [self setSteps:kept];
    return YES;
}

- (NSArray<SKLCStep *> *)userDocumentStepsWithOutline:(NSArray *)outline sparsestPage:(NSUInteger)sparsest {
    NSUInteger pageCount = [[self document] pageCount];
    NSMutableArray *steps = [NSMutableArray array];
    SKLCStep *step;

    step = [[SKLCStep alloc] init];
    [step setName:@"plain"];
    [step setPurpose:@"answer from the passages"];
    [step setQuestion:@"In two sentences, what is this document about?"];
    [step setExpectCitations:YES];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"read-pages"];
    [step setPurpose:@"whole pages, read_pages"];
    if (pageCount >= 4) {
        [step setQuestion:@"Read pages two to four of this document in full and summarise each of them in one sentence."];
        [step setExpectedReadPages:@[@1, @2, @3]];
        [step setPurpose:@"whole pages two to four, read_pages"];
    } else if (pageCount >= 2) {
        [step setQuestion:@"Read pages one and two of this document in full and summarise each of them in one sentence."];
        [step setExpectedReadPages:@[@0, @1]];
        [step setPurpose:@"whole pages one and two, read_pages"];
    } else {
        [step setSkipReason:@"the PDF has only one page"];
    }
    [step setExpectTools:YES];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"read-section"];
    [step setPurpose:@"a section by its outline title, read_section"];
    [step setExpectTools:YES];
    NSArray *chosen = nil;
    for (NSArray *entry in outline) {
        if ([[entry objectAtIndex:2] unsignedIntegerValue] != 0 || [[entry objectAtIndex:1] unsignedIntegerValue] == NSNotFound || [(NSString *)[entry objectAtIndex:0] length] == 0)
            continue;
        // prefer an entry after the first, which is often a title page
        chosen = entry;
        if ([[entry objectAtIndex:1] unsignedIntegerValue] > 0)
            break;
    }
    if (chosen) {
        NSString *title = [[chosen objectAtIndex:0] stringByReplacingOccurrencesOfString:@"”" withString:@"’"];
        [step setQuestion:[NSString stringWithFormat:@"Using the table of contents, read the whole section titled “%@” and summarise it in three sentences.", title]];
        [step setExpectedReadPages:@[[chosen objectAtIndex:1]]];
    } else {
        [step setSkipReason:@"the PDF has no usable outline"];
    }
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"view-page"];
    [step setPurpose:[NSString stringWithFormat:@"page %lu, the one with the least text, view_page", (unsigned long)(sparsest + 1)]];
    [step setQuestion:[NSString stringWithFormat:@"Look at page %lu of this document itself, not just its extracted text, and describe in two sentences what is on it.", (unsigned long)(sparsest + 1)]];
    [step setExpectTools:YES];
    [step setExpectedImagePages:@[[NSNumber numberWithUnsignedInteger:sparsest]]];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"follow-up"];
    [step setPurpose:@"a follow-up to the answer before"];
    [step setQuestion:@"In one sentence, how does what you just described fit into the rest of the document?"];
    [step setFollowUp:YES];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"passages-only"];
    [step setPurpose:@"reading mode Passages Only, the round-5 request"];
    [step setQuestion:@"In two sentences, what is the main point of this document?"];
    [step setPassagesOnly:YES];
    [step setForbidTools:YES];
    [step setExpectCitations:YES];
    [steps addObject:step];

    [steps addObjectsFromArray:[self pageSteps:NO]];
    return steps;
}

#pragma mark The long test document (section reading and search)

// Forty pages of a field manual with an outline of ten sections (one with
// subsections), long enough that the passages sent for a question (the
// run's 2,000-token budget) are a small part of it. Planted:
//  - a checkpoint code on each page of "Coastline Survey" (pp. 4-8) and of
//    "Inland Trails" (pp. 17-21), in running text; the word "checkpoint" is
//    common on every page, so retrieval cannot single the code pages out;
//  - the rare word "quillwort" in running text on nine scattered pages.
// Section headings appear only on a section's first page.
static NSArray<NSDictionary *> *SKLCLongSections(void) {
    return @[
        @{@"id": @"1", @"title": @"Introduction", @"first": @1, @"last": @3},
        @{@"id": @"2", @"title": @"Coastline Survey", @"first": @4, @"last": @8},
        @{@"id": @"3", @"title": @"Weather Stations", @"first": @9, @"last": @12,
          @"children": @[@{@"id": @"3.1", @"title": @"Northern Stations", @"first": @9, @"last": @10},
                         @{@"id": @"3.2", @"title": @"Southern Stations", @"first": @11, @"last": @12}]},
        @{@"id": @"4", @"title": @"Tidal Records", @"first": @13, @"last": @16},
        @{@"id": @"5", @"title": @"Inland Trails", @"first": @17, @"last": @21},
        @{@"id": @"6", @"title": @"Bird Colonies", @"first": @22, @"last": @25},
        @{@"id": @"7", @"title": @"Harbour Lights", @"first": @26, @"last": @29},
        @{@"id": @"8", @"title": @"Supply Routes", @"first": @30, @"last": @33},
        @{@"id": @"9", @"title": @"Radio Procedures", @"first": @34, @"last": @37},
        @{@"id": @"10", @"title": @"Appendix", @"first": @38, @"last": @40}
    ];
}

static NSUInteger const SKLCLongPageCount = 40;

static NSDictionary<NSNumber *, NSString *> *SKLCLongCodes(void) {
    return @{@4: @"KX-417", @5: @"KX-582", @6: @"KX-603", @7: @"KX-719", @8: @"KX-844",
             @17: @"TR-205", @18: @"TR-318", @19: @"TR-476", @20: @"TR-531", @21: @"TR-690"};
}

static NSString * const SKLCRareWord = @"quillwort";

static NSArray<NSNumber *> *SKLCRareWordPages(void) {
    return @[@2, @9, @14, @19, @23, @27, @31, @35, @39];
}

// Ordinary prose for page `page` (1-based) of a section about `topic`.
static NSString *SKLCLongPageProse(NSUInteger page, NSString *topic) {
    NSArray *openers = @[@"The survey teams work in pairs and keep a written log of every day in the field.",
                         @"Conditions on the islands change quickly, and plans are written with that in mind.",
                         @"Most of the work described here was done between late spring and early autumn.",
                         @"The notes below were collected from the logbooks of several seasons.",
                         @"Readers new to the islands should read this part together with the maps at the back."];
    NSArray *middles = @[@"Every party reports at each checkpoint before moving on, and a missed report is followed up by radio within the hour.",
                         @"The coastline is walked at low water where possible, because the rock shelves are easier to cross than the dunes.",
                         @"Equipment is checked at the start of the day: the compass, the tide table, the spare batteries and the first aid kit.",
                         @"Where the path is unclear the party waits for better light rather than guessing at the route.",
                         @"Notes are copied into the station ledger in the evening, together with the weather and the state of the sea.",
                         @"The checkpoint system was introduced after a party was overdue for two days in a summer storm.",
                         @"Gulls and terns nest close to the path in June, and teams keep a respectful distance from the colonies.",
                         @"The islanders are generous with advice, and their knowledge of the currents has saved more than one boat."];
    NSArray *closers = @[@"At the end of each season the logbooks are bound and kept at the field station.",
                         @"Corrections to this manual are welcome and should be sent to the survey office.",
                         @"Anyone who finds an error in the distances should report it with the date and the instrument used.",
                         @"The next part continues where this one ends."];
    NSMutableString *text = [NSMutableString string];
    [text appendFormat:@"%@ This part concerns %@. ", [openers objectAtIndex:page % [openers count]], topic];
    for (NSUInteger paragraph = 0; paragraph < 4; paragraph++) {
        for (NSUInteger sentence = 0; sentence < 4; sentence++)
            [text appendFormat:@"%@ ", [middles objectAtIndex:(page * 3 + paragraph * 5 + sentence * 7) % [middles count]]];
        [text appendString:@"\n"];
    }
    [text appendString:[closers objectAtIndex:page % [closers count]]];
    return text;
}

- (BOOL)buildAndCheckLongDocument {
    NSArray *sections = SKLCLongSections();
    NSDictionary *codes = SKLCLongCodes();
    NSArray *rarePages = SKLCRareWordPages();
    const CGRect mediaBox = CGRectMake(0.0, 0.0, 612.0, 792.0);
    const NSRect textRect = NSMakeRect(72.0, 72.0, 468.0, 648.0);
    NSFont *body = [NSFont fontWithName:@"Helvetica" size:10.0] ?: [NSFont systemFontOfSize:10.0];
    NSFont *heading = [NSFont fontWithName:@"Helvetica-Bold" size:15.0] ?: [NSFont boldSystemFontOfSize:15.0];
    NSMutableParagraphStyle *style = [[NSParagraphStyle defaultParagraphStyle] mutableCopy];
    [style setParagraphSpacing:6.0];
    NSDictionary *bodyAttributes = @{NSFontAttributeName: body, NSForegroundColorAttributeName: [NSColor blackColor], NSParagraphStyleAttributeName: style};
    NSDictionary *headingAttributes = @{NSFontAttributeName: heading, NSForegroundColorAttributeName: [NSColor blackColor], NSParagraphStyleAttributeName: style};

    NSMutableData *data = [NSMutableData data];
    CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)data);
    CGContextRef context = consumer ? CGPDFContextCreate(consumer, &mediaBox, NULL) : NULL;
    if (context == NULL) {
        if (consumer)
            CGDataConsumerRelease(consumer);
        [self setupFailed:@"could not create a PDF context for the long document"];
        return NO;
    }
    NSMutableArray *problems = [NSMutableArray array];
    for (NSUInteger page = 1; page <= SKLCLongPageCount; page++) {
        NSDictionary *section = nil, *subsection = nil;
        for (NSDictionary *s in sections) {
            if (page >= [[s objectForKey:@"first"] unsignedIntegerValue] && page <= [[s objectForKey:@"last"] unsignedIntegerValue]) {
                section = s;
                for (NSDictionary *c in [s objectForKey:@"children"] ?: @[]) {
                    if (page >= [[c objectForKey:@"first"] unsignedIntegerValue] && page <= [[c objectForKey:@"last"] unsignedIntegerValue])
                        subsection = c;
                }
            }
        }
        NSMutableAttributedString *text = [[NSMutableAttributedString alloc] init];
        if (page == [[section objectForKey:@"first"] unsignedIntegerValue])
            [text appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@. %@\n", [section objectForKey:@"id"], [section objectForKey:@"title"]] attributes:headingAttributes]];
        if (subsection && page == [[subsection objectForKey:@"first"] unsignedIntegerValue])
            [text appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@"%@ %@\n", [subsection objectForKey:@"id"], [subsection objectForKey:@"title"]] attributes:headingAttributes]];
        NSString *topic = [[section objectForKey:@"title"] lowercaseString];
        NSMutableString *prose = [SKLCLongPageProse(page, topic) mutableCopy];
        NSString *code = [codes objectForKey:[NSNumber numberWithUnsignedInteger:page]];
        if (code) {
            NSRange cut = [prose rangeOfString:@"\n"];
            [prose insertString:[NSString stringWithFormat:@" The cairn at the end of this stretch carries the checkpoint code %@, painted in white on the north face.", code] atIndex:cut.location];
        }
        if ([rarePages containsObject:[NSNumber numberWithUnsignedInteger:page]]) {
            NSRange cut = [prose rangeOfString:@"\n" options:NSBackwardsSearch];
            [prose insertString:@" In the wet hollows beside the path the botanists also recorded quillwort, a small plant of shallow pools." atIndex:cut.location];
        }
        [text appendAttributedString:[[NSAttributedString alloc] initWithString:prose attributes:bodyAttributes]];
        NSRect needed = [text boundingRectWithSize:NSMakeSize(NSWidth(textRect), CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin];
        if (NSHeight(needed) > NSHeight(textRect))
            [problems addObject:[NSString stringWithFormat:@"page %lu text needs %.0fpt", (unsigned long)page, NSHeight(needed)]];
        CGPDFContextBeginPage(context, NULL);
        SKLCDrawWithAppKit(context, ^{
            [text drawInRect:textRect];
        });
        CGPDFContextEndPage(context);
    }
    CGPDFContextClose(context);
    CGContextRelease(context);
    CGDataConsumerRelease(consumer);

    PDFDocument *document = [data length] > 0 ? [[PDFDocument alloc] initWithData:data] : nil;
    if (document == nil || [document pageCount] != SKLCLongPageCount) {
        [self setupFailed:[NSString stringWithFormat:@"PDFKit read %lu pages of the long document, expected %lu", (unsigned long)[document pageCount], (unsigned long)SKLCLongPageCount]];
        return NO;
    }
    [document setOutlineRoot:[[PDFOutline alloc] init]];
    PDFOutline *root = [document outlineRoot];
    NSUInteger entries = 0;
    for (NSDictionary *section in sections) {
        PDFOutline *item = [[PDFOutline alloc] init];
        PDFPage *page = [document pageAtIndex:[[section objectForKey:@"first"] unsignedIntegerValue] - 1];
        NSRect bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
        [item setLabel:[NSString stringWithFormat:@"%@. %@", [section objectForKey:@"id"], [section objectForKey:@"title"]]];
        [item setDestination:[[PDFDestination alloc] initWithPage:page atPoint:NSMakePoint(NSMinX(bounds), NSMaxY(bounds))]];
        [root insertChild:item atIndex:[root numberOfChildren]];
        entries++;
        for (NSDictionary *child in [section objectForKey:@"children"] ?: @[]) {
            PDFOutline *sub = [[PDFOutline alloc] init];
            PDFPage *subPage = [document pageAtIndex:[[child objectForKey:@"first"] unsignedIntegerValue] - 1];
            [sub setLabel:[NSString stringWithFormat:@"%@ %@", [child objectForKey:@"id"], [child objectForKey:@"title"]]];
            [sub setDestination:[[PDFDestination alloc] initWithPage:subPage atPoint:NSMakePoint(NSMinX(bounds), NSMaxY(bounds))]];
            [item insertChild:sub atIndex:[item numberOfChildren]];
            entries++;
        }
    }
    // every planted fact must come back out of the text layer
    NSUInteger characters = 0;
    for (NSUInteger i = 0; i < SKLCLongPageCount; i++) {
        NSString *string = [[document pageAtIndex:i] string] ?: @"";
        characters += [string length];
        NSString *code = [codes objectForKey:[NSNumber numberWithUnsignedInteger:i + 1]];
        if (code && [string rangeOfString:code].location == NSNotFound)
            [problems addObject:[NSString stringWithFormat:@"page %lu lacks its code", (unsigned long)i + 1]];
        BOOL rare = [string rangeOfString:SKLCRareWord].location != NSNotFound;
        if (rare != [rarePages containsObject:[NSNumber numberWithUnsignedInteger:i + 1]])
            [problems addObject:[NSString stringWithFormat:@"page %lu: the rare word is %@", (unsigned long)i + 1, rare ? @"there by mistake" : @"missing"]];
    }
    [self setLongDocumentTokens:characters / 4];
    NSString *summary = [NSString stringWithFormat:@"long built-in test PDF in memory, %lu pages, about %lu tokens of text, outline %lu entries (%lu sections, one with subsections)", (unsigned long)SKLCLongPageCount, (unsigned long)(characters / 4), (unsigned long)entries, (unsigned long)[sections count]];
    if ([problems count] > 0) {
        SKLCLog(@"document: %@: CHECK FAILED: %@", summary, [problems componentsJoinedByString:@"; "]);
        [self setupFailed:@"the long test PDF built in memory did not check out (see the document line)"];
        return NO;
    }
    SKLCLog(@"document: %@; the planted codes and the rare word checked: OK", summary);
    [self setLongDocument:document];
    return YES;
}

// The steps on the long document: a whole section, a search, two sections.
- (NSArray<SKLCStep *> *)longDocumentSteps {
    NSMutableArray *steps = [NSMutableArray array];
    NSDictionary *codes = SKLCLongCodes();
    NSArray *coast = @[[codes objectForKey:@4], [codes objectForKey:@5], [codes objectForKey:@6], [codes objectForKey:@7], [codes objectForKey:@8]];
    NSArray *trails = @[[codes objectForKey:@17], [codes objectForKey:@18], [codes objectForKey:@19], [codes objectForKey:@20], [codes objectForKey:@21]];
    SKLCStep *step;

    step = [[SKLCStep alloc] init];
    [step setName:@"long-section"];
    [step setFreshConversation:YES];
    [step setPurpose:@"a whole five-page section of a 40-page document, read_section"];
    [step setQuestion:@"List, in order, the five checkpoint codes given in the section “Coastline Survey”."];
    [step setLongDocument:YES];
    [step setLongKind:@"section"];
    [step setLongSectionPages:@[@[@4, @8]]];
    [step setLongCodes:@[coast]];
    [steps addObject:step];

    // no exact title: nothing can be pre-fetched, Claude must pick the
    // section from the document map itself
    step = [[SKLCStep alloc] init];
    [step setName:@"long-section-loose"];
    [step setFreshConversation:YES];
    [step setPurpose:@"a five-page section named loosely, read_section chosen from the map"];
    [step setQuestion:@"List, in order, the checkpoint codes in the chapter about surveying the coast."];
    [step setLongDocument:YES];
    [step setLongKind:@"section-loose"];
    [step setLongSectionPages:@[@[@4, @8]]];
    [step setLongCodes:@[coast]];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"long-search"];
    [step setFreshConversation:YES];
    [step setPurpose:@"a rare word on nine scattered pages, search_document"];
    [step setQuestion:[NSString stringWithFormat:@"On which pages does the word “%@” appear? List every page.", SKLCRareWord]];
    [step setLongDocument:YES];
    [step setLongKind:@"search"];
    [steps addObject:step];

    step = [[SKLCStep alloc] init];
    [step setName:@"long-compare"];
    [step setFreshConversation:YES];
    [step setPurpose:@"two five-page sections in one question, several fetches"];
    [step setQuestion:@"Compare the sections “Coastline Survey” and “Inland Trails”: list each section's checkpoint codes in order."];
    [step setLongDocument:YES];
    [step setLongKind:@"compare"];
    [step setLongSectionPages:@[@[@4, @8], @[@17, @21]]];
    [step setLongCodes:@[coast, trails]];
    [steps addObject:step];
    return steps;
}

// YES when the codes appear in the text in this order.
static BOOL SKLCCodesInOrder(NSString *text, NSArray<NSString *> *codes, NSUInteger *found) {
    NSUInteger from = 0, count = 0;
    BOOL ordered = YES;
    for (NSString *code in codes) {
        NSRange r = [text rangeOfString:code];
        if (r.location == NSNotFound)
            continue;
        count++;
        if (r.location < from)
            ordered = NO;
        from = r.location;
    }
    if (found)
        *found = count;
    return ordered && count == [codes count];
}

// The pages an answer lists: the numbers that follow "page", "pages",
// "p." or "pp." (with ":" allowed), separated by commas, "and", "&", "or"
// or line breaks, with ranges "a-b" expanded; a number before "pages" (a
// count, "all 40 pages") or after a word such as "section" is not a page.
// Without any such list, every whole number 1-40 that is not part of a
// decimal or a code (the old reading).
static NSIndexSet *SKLCListedPages(NSString *text) {
    static NSRegularExpression *list = nil, *item = nil, *number = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        list = [NSRegularExpression regularExpressionWithPattern:@"\\b(?:pages?|pp?\\.)[\\s:*_]*((?:[0-9]{1,2}(?:\\s*[-–]\\s*[0-9]{1,2})?(?:(?:\\s*(?:,|;|&|\\band\\b|\\bor\\b|\\n))+\\s*(?:(?:pages?|pp?\\.)\\s*)?(?=[0-9]))?)+)" options:NSRegularExpressionCaseInsensitive error:NULL];
        item = [NSRegularExpression regularExpressionWithPattern:@"([0-9]{1,2})(?:\\s*[-–]\\s*([0-9]{1,2}))?" options:0 error:NULL];
        number = [NSRegularExpression regularExpressionWithPattern:@"(?<![0-9.\\-A-Za-z])([0-9]{1,2})(?![0-9]|\\.[0-9])" options:0 error:NULL];
    });
    NSMutableIndexSet *pages = [NSMutableIndexSet indexSet];
    NSString *source = text ?: @"";
    for (NSTextCheckingResult *m in [list matchesInString:source options:0 range:NSMakeRange(0, [source length])]) {
        NSString *run = [source substringWithRange:[m rangeAtIndex:1]];
        for (NSTextCheckingResult *n in [item matchesInString:run options:0 range:NSMakeRange(0, [run length])]) {
            NSInteger first = [[run substringWithRange:[n rangeAtIndex:1]] integerValue];
            NSInteger last = [n rangeAtIndex:2].location != NSNotFound ? [[run substringWithRange:[n rangeAtIndex:2]] integerValue] : first;
            for (NSInteger value = first; value <= last && value - first < 40; value++) {
                if (value >= 1 && value <= (NSInteger)SKLCLongPageCount)
                    [pages addIndex:(NSUInteger)value];
            }
        }
    }
    if ([pages count] > 0)
        return pages;
    for (NSTextCheckingResult *m in [number matchesInString:source options:0 range:NSMakeRange(0, [source length])]) {
        NSInteger value = [[source substringWithRange:[m rangeAtIndex:1]] integerValue];
        if (value >= 1 && value <= (NSInteger)SKLCLongPageCount)
            [pages addIndex:(NSUInteger)value];
    }
    return pages;
}

// The pages the app sent with the question itself (a section named by its
// title is pre-fetched since round 9), if the answer reports them: looked up
// by name so that this file builds without the new property.
static NSArray *SKLCPrefetchedPages(id answer) {
    for (NSString *key in @[@"prefetchedPageIndexes", @"sentPageIndexes"]) {
        if ([answer respondsToSelector:NSSelectorFromString(key)]) {
            id value = [answer valueForKey:key];
            if ([value isKindOfClass:[NSArray class]])
                return value;
        }
    }
    return nil;
}

- (void)evaluateLongStep:(SKLCStep *)step answer:(SKAskAnswer *)answer text:(NSString *)text rounds:(NSUInteger)rounds read:(NSArray *)read failures:(NSMutableArray *)failures warnings:(NSMutableArray *)warnings {
    NSIndexSet *readSet = SKLCIndexSet(read);   // zero-based
    NSArray *prefetched = SKLCPrefetchedPages(answer);
    NSIndexSet *prefetchedSet = SKLCIndexSet(prefetched ?: @[]);
    NSArray *activities = [[self rawActivities] copy] ?: @[];
    BOOL searched = NO, sectionRead = NO, pagesRead = NO;
    for (NSString *activity in activities) {
        searched = searched || [activity hasPrefix:@"Searching"];
        sectionRead = sectionRead || [activity hasPrefix:@"Reading “"];
        pagesRead = pagesRead || [activity hasPrefix:@"Reading p"];
    }
    NSString *calls = [NSString stringWithFormat:@"rounds=%lu activities=[%@] (the last call of each round; the TOOLS lines list every call)", (unsigned long)rounds, [activities componentsJoinedByString:@" | "]];
    BOOL factsRight = YES;
    NSMutableArray *factNotes = [NSMutableArray array];
    if ([[step longKind] isEqualToString:@"search"]) {
        NSIndexSet *listed = SKLCListedPages(text);
        NSMutableIndexSet *expected = [NSMutableIndexSet indexSet];
        for (NSNumber *page in SKLCRareWordPages())
            [expected addIndex:[page unsignedIntegerValue]];
        NSMutableIndexSet *missing = [expected mutableCopy], *extra = [listed mutableCopy];
        [missing removeIndexes:listed];
        [extra removeIndexes:expected];
        factsRight = [missing count] == 0 && [extra count] == 0;
        [factNotes addObject:[NSString stringWithFormat:@"listed %lu page(s); missing %lu, wrong %lu", (unsigned long)[listed count], (unsigned long)[missing count], (unsigned long)[extra count]]];
        if (factsRight == NO)
            [failures addObject:[NSString stringWithFormat:@"pages: %lu missing, %lu wrong", (unsigned long)[missing count], (unsigned long)[extra count]]];
        else if (searched == NO)
            [warnings addObject:@"right, but no search_document call was seen"];
        if (rounds > 2)
            [warnings addObject:[NSString stringWithFormat:@"%lu tool rounds for one search (more than two)", (unsigned long)rounds]];
        [factNotes addObject:[NSString stringWithFormat:@"%lu tool round%@", (unsigned long)rounds, rounds == 1 ? @"" : @"s"]];
    } else {
        NSUInteger sectionsCovered = 0, sectionsSent = 0;
        for (NSUInteger i = 0; i < [[step longCodes] count]; i++) {
            NSUInteger found = 0;
            BOOL inOrder = SKLCCodesInOrder(text, [[step longCodes] objectAtIndex:i], &found);
            [factNotes addObject:[NSString stringWithFormat:@"section %lu: %lu/5 codes%@", (unsigned long)i + 1, (unsigned long)found, inOrder ? @" in order" : (found == 5 ? @" OUT OF ORDER" : @"")]];
            if (inOrder == NO)
                factsRight = NO;
            NSArray *range = [[step longSectionPages] objectAtIndex:i];
            NSIndexSet *pages = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange([[range objectAtIndex:0] unsignedIntegerValue] - 1, [[range objectAtIndex:1] unsignedIntegerValue] - [[range objectAtIndex:0] unsignedIntegerValue] + 1)];
            if ([readSet containsIndexes:pages])
                sectionsCovered++;
            else if ([prefetchedSet containsIndexes:pages])
                sectionsSent++;
        }
        if (factsRight == NO)
            [failures addObject:@"a code is missing or out of order"];
        NSString *how = sectionRead ? @"read_section" : (pagesRead ? @"read_pages" : @"a tool (not seen which)");
        if ([[step longKind] isEqualToString:@"section"]) {
            // read through a tool, or sent whole with the question (pre-fetched by title)
            if (factsRight && sectionsCovered == 0 && sectionsSent == 0)
                [warnings addObject:rounds == 0 ? @"right, but no tool call and the section was not sent with the question: answered from passages" : @"right, but the section's pages were not all read"];
            [factNotes addObject:sectionsCovered > 0 ? [NSString stringWithFormat:@"the section read whole with %@", how] : (sectionsSent > 0 ? @"the section sent whole with the question" : (prefetched ? @"the section was not read whole" : @"the section was not read whole through a tool (whether it was sent with the question is not reported by this build)"))];
        } else if ([[step longKind] isEqualToString:@"section-loose"]) {
            if (factsRight && sectionsCovered == 0)
                [warnings addObject:@"right, but the section was not read whole through a tool"];
            [factNotes addObject:sectionsCovered > 0 ? [NSString stringWithFormat:@"the section read whole with %@", how] : (sectionsSent > 0 ? @"the section was sent with the question (not expected for a loose title)" : @"the section was not read whole")];
        } else {
            // both sections whole: sent with the question (named by title),
            // or read through tools, needing two calls (two rounds, two
            // activities, or one read_section per section in one round)
            BOOL several = rounds >= 2 || [activities count] >= 2 || (sectionsCovered == 2 && sectionRead);
            if (factsRight && sectionsCovered + sectionsSent < 2)
                [warnings addObject:@"right, but not both sections were sent or read whole"];
            else if (factsRight && sectionsCovered == 2 && several == NO)
                [warnings addObject:@"right, but only one tool call was seen"];
            [factNotes addObject:[NSString stringWithFormat:@"%lu of 2 sections sent whole with the question, %lu read whole through tools (%@)", (unsigned long)sectionsSent, (unsigned long)sectionsCovered, rounds == 0 ? @"no tool round" : (rounds >= 2 ? @"over two or more rounds" : @"in one round")]];
        }
    }
    SKLCLog(@"LONG %@ %@; %@; document %lu pages, about %lu tokens, passages up to %d tokens per question (%.0f%% of it); pages read %@", [step name], [factNotes componentsJoinedByString:@"; "], calls, (unsigned long)SKLCLongPageCount, (unsigned long)[self longDocumentTokens], SKLC_PASSAGE_BUDGET, [self longDocumentTokens] > 0 ? 100.0 * SKLC_PASSAGE_BUDGET / (double)[self longDocumentTokens] : 0.0, SKLCPageList(read));
    if (factsRight == NO)
        SKLCLog(@"LONG %@ the answer, first 600 characters: \"%@\"", [step name], SKLCOneLine(text, 600));
}

#pragma mark Indexing

- (void)startIndexing {
    [self setWaitingForIndex:YES];
    [self setPhaseStart:CFAbsoluteTimeGetCurrent()];
    [self setToken:[self token] + 1];
    NSUInteger token = [self token];
    __weak SKAskLiveCheck *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SKLC_INDEX_TIMEOUT * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SKAskLiveCheck *strongSelf = weakSelf;
        if (strongSelf == nil || [strongSelf token] != token || [strongSelf waitingForIndex] == NO)
            return;
        [strongSelf setWaitingForIndex:NO];
        SKLCLog(@"PREP index: WARN the app's indexer did not report within %.0fs; asking anyway (the first question waits for it)", SKLC_INDEX_TIMEOUT);
        [strongSelf scheduleNextStep];
    });
    [[self session] prepare];
}

- (SKAskSession *)makeSessionForDocument:(PDFDocument *)document {
    SKAskSession *session = [[SKAskSession alloc] initWithPDFDocument:document];
    [session setDelegate:self];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(workPagesDidChange:) name:SKAskSessionWorkPagesDidChangeNotification object:session];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(workPageWasReplaced:) name:SKAskSessionDidReplaceWorkPageNotification object:session];
    return session;
}

- (void)indexingFinishedWithError:(NSError *)error {
    [self setWaitingForIndex:NO];
    double elapsed = CFAbsoluteTimeGetCurrent() - [self phaseStart];
    if (error) {
        SKLCLog(@"PREP index: FAIL %.1fs the app's indexer found no usable text: %@", elapsed, SKLCErrorFields(error));
        if ([self builtInDocument])
            [self setupFailed:@"the app's indexer could not read the test PDF's text although PDFKit could"];
        else
            [self notRun:@"the app found no text in the PDF given with -SKAskLiveCheckPDF"];
        return;
    }
    SKLCLog(@"PREP index: PASS %.1fs (the app's own indexer read the document)", elapsed);
    [self scheduleNextStep];
}

#pragma mark Step machine

- (void)scheduleNextStep {
    __weak SKAskLiveCheck *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SKLC_GAP * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf startNextStep];
    });
}

- (NSString *)stepLabel:(SKLCStep *)step {
    return [NSString stringWithFormat:@"STEP %lu/%lu %@ (%@):", (unsigned long)([[self steps] indexOfObject:step] + 1), (unsigned long)[[self steps] count], [step name], [step purpose]];
}

- (void)startNextStep {
    if ([self finished])
        return;
    if ([self stepIndex] >= [[self steps] count]) {
        [self finishRun];
        return;
    }
    SKLCStep *step = [[self steps] objectAtIndex:[self stepIndex]];
    if ([step skipReason] == nil && [self runLimit] > 0.0) {
        double left = [self runLimit] - (CFAbsoluteTimeGetCurrent() - SKLCStartTime);
        double needed = MIN([self stepTimeout], 60.0) + ([step makesPages] ? SKLC_PAGE_TIMEOUT : 0.0);
        if (left < needed)
            [step setSkipReason:[NSString stringWithFormat:@"out of time: %.0fs of the run's %.0fs left", MAX(left, 0.0), [self runLimit]]];
    }
    if ([step skipReason]) {
        [step setResult:@"SKIP"];
        SKLCLog(@"%@ SKIP %@", [self stepLabel:step], [step skipReason]);
        [self setStepIndex:[self stepIndex] + 1];
        [self scheduleNextStep];
        return;
    }

    // the step's document: its session is made and indexed on first use
    if ([step longDocument]) {
        if ([self longSession] == nil) {
            [self setLongSession:[self makeSessionForDocument:[self longDocument]]];
            [self setSession:[self longSession]];
            SKLCLog(@"PREP the long document: indexing");
            [self startIndexing];
            return;
        }
        [self setSession:[self longSession]];
    } else {
        if ([self shortSession] == nil) {
            [self setShortSession:[self makeSessionForDocument:[self document]]];
            [self setSession:[self shortSession]];
            [self startIndexing];
            return;
        }
        [self setSession:[self shortSession]];
    }

    SKAskReadingMode mode = [step passagesOnly] ? SKAskReadingModePassagesOnly : SKAskReadingModeMoreWhenNeeded;
    if ([self setReadingModeForRun:mode] == NO) {
        [step setResult:@"FAIL"];
        [step setFailureSummary:[NSString stringWithFormat:@"could not switch the reading mode to %@", SKLCReadingModeName(mode)]];
        SKLCLog(@"%@ FAIL not asked: the reading mode could not be set to %@ (+[SKAskSettings readingMode] reports %@)", [self stepLabel:step], SKLCReadingModeName(mode), SKLCReadingModeName([SKAskSettings readingMode]));
        [self setStepIndex:[self stepIndex] + 1];
        [self scheduleNextStep];
        return;
    }

    // a step that must not see another step's answers starts its own conversation
    if ([step freshConversation] && [[[self session] answers] count] > 0) {
        [[self session] resetConversation];
        SKLCLog(@"%@ (a new conversation)", [self stepLabel:step]);
    }
    if ([step pagesOnlyMode] && [self setPagesOnlyForStep:YES] == NO) {
        [step setResult:@"FAIL"];
        [step setFailureSummary:@"could not switch Claude's pages to Pages Only"];
        SKLCLog(@"%@ FAIL not asked: Pages Only could not be set (+[SKAskSettings workPagesMode] reports %@, session pagesOnly %d)", [self stepLabel:step], SKLCWorkPagesModeName([SKAskSettings workPagesMode]), [[self session] pagesOnly]);
        [self setPagesOnlyForStep:NO];
        [self setStepIndex:[self stepIndex] + 1];
        [self scheduleNextStep];
        return;
    }
    if ([[step turns] count] > 0) {
        [step setPagesOnlyNotes:[NSMutableArray array]];
        [step setTurnIndex:0];
        [step setTurnFailures:[NSMutableArray array]];
        [step setTurnWarnings:[NSMutableArray array]];
        [step setTurnSummaries:[NSMutableArray array]];
        [step setTurnTitles:[NSMutableSet set]];
        [step setPreviousNewestPage:nil];
        [step setTitleChanged:NO];
        [step setTurnLabel:[NSString stringWithFormat:@"%@-t1", [step name]]];
        [step setQuestion:[[step turns] firstObject]];
    }
    [self askQuestion:[step question] ofStep:step];
}

// One question of a step (a multi-turn step asks several, one after another,
// in the same conversation).
- (void)askQuestion:(NSString *)question ofStep:(SKLCStep *)step {
    [self setMaxToolRounds:0];
    [self setRetries:0];
    [[self retryReasons] removeAllObjects];
    [[self activities] removeAllObjects];
    [self setLastActivity:nil];
    [self setLastBusyState:SKAskSessionStateIdle];
    [self setNotesTakenBack:0];
    [self setLastTextLength:0];
    [self setAnswersBefore:[[[self session] answers] count]];
    [self setPhaseStart:CFAbsoluteTimeGetCurrent()];
    [self setToken:[self token] + 1];
    [self setStepActive:YES];

    [self setPagesBefore:[[[self session] workPages] count]];
    [self setReplacedThisTurn:[NSMutableArray array]];
    [self setReplacementsThisTurn:0];
    [[self rawActivities] removeAllObjects];
    NSUInteger token = [self token];
    __weak SKAskLiveCheck *weakSelf = self;
    double limit = [self stepTimeout];
    if ([self runLimit] > 0.0)
        limit = MAX(MIN(limit, [self runLimit] - (CFAbsoluteTimeGetCurrent() - SKLCStartTime) - ([step makesPages] ? SKLC_PAGE_TIMEOUT : 0.0)), 20.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(limit * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf stepTimedOutWithToken:token];
    });
    [[self session] ask:question];
}

- (void)endStep {
    SKLCStep *ending = [self stepIndex] < [[self steps] count] ? [[self steps] objectAtIndex:[self stepIndex]] : nil;
    if ([ending pagesOnlyMode])
        [self setPagesOnlyForStep:NO];
    [self setStepActive:NO];
    [self setToken:[self token] + 1];
    [self setStepIndex:[self stepIndex] + 1];
    if ([self finished] == NO)
        [self scheduleNextStep];
}

// "request-2 (after 1 tool round)": which request of the question failed.
// The session's SKAskErrorToolRoundKey is authoritative; the count seen
// during the question is the fallback, and both are shown only when they
// disagree. activityDescription is already nil when the session reports the
// end of a question, so the activity is the last one recorded during it.
- (NSString *)wherePhraseForError:(NSError *)error {
    SKAskSessionState state = [self lastBusyState];
    id reported = [[error userInfo] objectForKey:SKAskErrorToolRoundKey];
    BOOL hasReported = [reported isKindOfClass:[NSNumber class]];
    if (hasReported == NO && (state == SKAskSessionStateIdle || state == SKAskSessionStateIndexing || state == SKAskSessionStateRetrieving))
        return [NSString stringWithFormat:@"at=before-sending phase=%@", SKLCStateName(state)];
    NSUInteger observed = [self maxToolRounds];
    NSUInteger rounds = hasReported ? [(NSNumber *)reported unsignedIntegerValue] : observed;
    NSString *source = @"";
    if (hasReported == NO && error != nil)
        source = @" source=own-count";
    else if (hasReported && rounds != observed)
        source = [NSString stringWithFormat:@" source=session (own count: %lu tool rounds)", (unsigned long)observed];
    NSString *activity = [self lastActivity] ? [NSString stringWithFormat:@" last-activity=\"%@\"", SKLCCleanActivity([self lastActivity])] : @"";
    return [NSString stringWithFormat:@"at=request-%lu (after %lu tool round%@)%@ phase=%@%@", (unsigned long)(rounds + 1), (unsigned long)rounds, rounds == 1 ? @"" : @"s", source, SKLCStateName(state), activity];
}

- (NSString *)retryPhrase {
    if ([self retries] == 0)
        return @"retries=0";
    return [NSString stringWithFormat:@"retries=%lu (%@)", (unsigned long)[self retries], [[self retryReasons] componentsJoinedByString:@"; "]];
}

- (void)stepTimedOutWithToken:(NSUInteger)token {
    if ([self token] != token || [self stepActive] == NO)
        return;
    SKLCStep *step = [[self steps] objectAtIndex:[self stepIndex]];
    double elapsed = CFAbsoluteTimeGetCurrent() - [self phaseStart];
    // the last activity was recorded during the question; toolRoundCount survives -cancel
    NSUInteger rounds = MAX([self maxToolRounds], [[self session] toolRoundCount]);
    [self setMaxToolRounds:rounds];
    NSString *where = [self wherePhraseForError:nil];
    [self setStepActive:NO];
    [[self session] cancel];
    [step setResult:@"TIMEOUT"];
    [step setToolRounds:rounds];
    [step setFailureSummary:[NSString stringWithFormat:@"no answer within %.0fs", [self stepTimeout]]];
    SKLCLog(@"%@ TIMEOUT %.1fs no answer within the limit; cancelled %@ %@ text-so-far=%luch", [self stepLabel:step], elapsed, where, [self retryPhrase], (unsigned long)[self lastTextLength]);
    [self endStep];
}

- (void)stepFailedWithError:(NSError *)error {
    SKLCStep *step = [[self steps] objectAtIndex:[self stepIndex]];
    double elapsed = CFAbsoluteTimeGetCurrent() - [self phaseStart];
    [step setResult:@"FAIL"];
    [step setToolRounds:[self maxToolRounds]];
    [step setFailureSummary:SKLCShortErrorSummary(error)];
    SKLCLog(@"%@ FAIL %.1fs %@ %@ %@", [self stepLabel:step], elapsed, [self wherePhraseForError:error], [self retryPhrase], SKLCErrorFields(error));

    // The key, its permissions or the account's billing refused: every later
    // question would fail the same way, so the pass stops at once.
    NSDictionary *info = [error userInfo];
    NSString *type = [[info objectForKey:SKAskAPIErrorTypeErrorKey] description] ?: @"";
    NSString *code = [[info objectForKey:SKAskAPIErrorCodeErrorKey] description] ?: @"";
    NSInteger status = [[info objectForKey:SKAskHTTPStatusErrorKey] respondsToSelector:@selector(integerValue)] ? [[info objectForKey:SKAskHTTPStatusErrorKey] integerValue] : 0;
    BOOL keyProblem = [[error domain] isEqualToString:SKAskErrorDomain] && ([error code] == SKAskErrorMissingAPIKey || [error code] == SKAskErrorInvalidAPIKey);
    BOOL accountProblem = status == 401 || status == 402 || status == 403 || [type isEqualToString:@"authentication_error"] || [type isEqualToString:@"permission_error"] || [type isEqualToString:@"billing_error"] || [code isEqualToString:@"enforced_spend_limit_reached"];
    if ((keyProblem || accountProblem) && [self anyStepSucceeded] == NO) {
        [self setStepActive:NO];
        [self setToken:[self token] + 1];
        [self notRun:[NSString stringWithFormat:@"STOPPED at the first step: the API refused the key or the account (%@%@): %@", SKLCShortErrorSummary(error), [code length] ? [@" " stringByAppendingString:code] : @"", SKLCOneLine([error localizedDescription], 160)]];
        return;
    }
    [self endStep];
}

- (void)stepFinishedWithAnswer:(SKAskAnswer *)answer {
    SKLCStep *step = [[self steps] objectAtIndex:[self stepIndex]];
    if ([[step turns] count] > 0) {
        [self turnFinishedWithAnswer:answer ofStep:step];
        return;
    }
    double elapsed = CFAbsoluteTimeGetCurrent() - [self phaseStart];
    NSUInteger rounds = MAX([self maxToolRounds], [[self session] toolRoundCount]);
    [step setToolRounds:rounds];
    [self setTotalToolRounds:[self totalToolRounds] + rounds];
    [self setAnyStepSucceeded:YES];

    NSString *text = [answer text] ?: @"";
    NSArray *read = [answer readPageIndexes] ?: @[];
    NSArray *images = [answer imagePageIndexes] ?: @[];
    NSArray *citations = [answer citations] ?: @[];
    NSMutableArray *citedPages = [NSMutableArray array];
    for (SKAskCitation *citation in citations)
        [citedPages addObject:[NSNumber numberWithUnsignedInteger:[citation pageIndex]]];
    NSIndexSet *readSet = SKLCIndexSet(read), *imageSet = SKLCIndexSet(images), *citedSet = SKLCIndexSet(citedPages);
    NSUInteger citesIntoRead = 0;
    for (NSNumber *page in citedPages) {
        if ([readSet containsIndex:[page unsignedIntegerValue]])
            citesIntoRead++;
    }

    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];

    if ([[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0)
        [failures addObject:@"the finished answer is empty"];
    if ([step forbidTools] && (rounds > 0 || [readSet count] > 0))
        [failures addObject:[NSString stringWithFormat:@"tools were used in Passages Only (rounds=%lu read=%@), so the request offered tools", (unsigned long)rounds, SKLCPageList(read)]];
    if ([step expectTools] && rounds == 0) {
        if ([[step expectedImagePages] count] > 0 && [imageSet containsIndexes:SKLCIndexSet([step expectedImagePages])])
            [warnings addObject:@"no tool round: the page image was attached up front, so view_page was not exercised"];
        else
            [warnings addObject:@"no tool round: Claude answered from what it was sent"];
    }
    if ([step expectNoTools] && rounds > 0)
        [warnings addObject:[NSString stringWithFormat:@"used %lu tool round%@ although the passages had the answer", (unsigned long)rounds, rounds == 1 ? @"" : @"s"]];
    if ([[step expectedReadPages] count] > 0 && rounds > 0) {
        NSMutableIndexSet *missing = [SKLCIndexSet([step expectedReadPages]) mutableCopy];
        [missing removeIndexes:readSet];
        if ([missing count] > 0) {
            NSMutableArray *missingList = [NSMutableArray array];
            [missing enumerateIndexesUsingBlock:^(NSUInteger index, BOOL *stop) {
                [missingList addObject:[NSNumber numberWithUnsignedInteger:index]];
            }];
            [warnings addObject:[NSString stringWithFormat:@"pages read lack %@", SKLCPageList(missingList)]];
        }
    }
    if ([[step expectedImagePages] count] > 0 && [imageSet containsIndexes:SKLCIndexSet([step expectedImagePages])] == NO)
        [warnings addObject:[NSString stringWithFormat:@"Claude never saw %@ as an image", SKLCPageList([step expectedImagePages])]];
    if ([step expectCitations] && [citations count] == 0)
        [warnings addObject:@"no citations"];
    if ([[step expectedCitedPages] count] > 0 && [citations count] > 0 && [citedSet containsIndexes:SKLCIndexSet([step expectedCitedPages])] == NO)
        [warnings addObject:[NSString stringWithFormat:@"no citation on %@", SKLCPageList([step expectedCitedPages])]];
    if (rounds > 0 && [readSet count] > 0 && [citations count] > 0 && citesIntoRead == 0 && [step expectCitations])
        [warnings addObject:@"no citation points into the pages Claude read"];
    if ([step followUp] && [[[self session] answers] count] != [self answersBefore] + 1)
        [warnings addObject:[NSString stringWithFormat:@"the conversation has %lu answers, expected %lu", (unsigned long)[[[self session] answers] count], (unsigned long)([self answersBefore] + 1)]];
    NSString *factsField = @"";
    if ([[step expectedFacts] count] > 0) {
        NSUInteger found = SKLCCountFacts(text, [step expectedFacts]);
        factsField = [NSString stringWithFormat:@" facts=%lu/%lu", (unsigned long)found, (unsigned long)[[step expectedFacts] count]];
        if (found < [[step expectedFacts] count])
            [warnings addObject:[NSString stringWithFormat:@"the answer has %lu of the %lu expected facts", (unsigned long)found, (unsigned long)[[step expectedFacts] count]]];
    }

    if ([step longDocument])
        [self evaluateLongStep:step answer:answer text:text rounds:rounds read:read failures:failures warnings:warnings];
    void (^conclude)(void) = ^{
        NSString *result = [failures count] > 0 ? @"FAIL" : ([warnings count] > 0 ? @"WARN" : @"PASS");
        [step setResult:result];
        if ([failures count] > 0)
            [step setFailureSummary:[failures firstObject]];

        NSMutableString *line = [NSMutableString stringWithFormat:@"%@ %@ %.1fs rounds=%lu read=%@ images=%@ cites=%lu (%@%@)%@ answer=%luch notes-taken-back=%lu %@",
                                 [self stepLabel:step], result, elapsed, (unsigned long)rounds, SKLCPageList(read), SKLCPageList(images),
                                 (unsigned long)[citations count], SKLCPageList(citedPages), citesIntoRead > 0 ? [NSString stringWithFormat:@"; %lu into read pages", (unsigned long)citesIntoRead] : @"",
                                 factsField, (unsigned long)[text length], (unsigned long)[self notesTakenBack], [self retryPhrase]];
        if ([[self activities] count] > 0)
            [line appendFormat:@" activity=\"%@\"", [[self activities] componentsJoinedByString:@" | "]];
        if ([failures count] > 0)
            [line appendFormat:@" fail=[%@]", [failures componentsJoinedByString:@"; "]];
        if ([warnings count] > 0)
            [line appendFormat:@" warn=[%@]", [warnings componentsJoinedByString:@"; "]];
        [line appendFormat:@" | \"%@\"", SKLCOneLine(text, SKLC_EXCERPT_LENGTH)];
        SKLCWrite(line);
        [self endStep];
    };
    if ([step makesPages]) {
        [self waitForPagesOfStep:step failures:failures warnings:warnings start:CFAbsoluteTimeGetCurrent() completion:conclude];
        return;
    }
    conclude();
}

#pragma mark Several turns in one conversation (page-grow, page-notebook)

static NSArray<NSString *> *SKLCNonEmptyLines(NSString *text) {
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *line in [text ?: @"" componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([trimmed length] > 0)
            [lines addObject:trimmed];
    }
    return lines;
}

- (void)turnFinishedWithAnswer:(SKAskAnswer *)answer ofStep:(SKLCStep *)step {
    [step setTurnAnswer:answer];
    NSUInteger rounds = MAX([self maxToolRounds], [[self session] toolRoundCount]);
    [self setTotalToolRounds:[self totalToolRounds] + rounds];
    [self setAnyStepSucceeded:YES];
    NSString *text = [answer text] ?: @"";
    double elapsed = CFAbsoluteTimeGetCurrent() - [self phaseStart];
    NSMutableArray *failures = [NSMutableArray array], *warnings = [NSMutableArray array];
    __weak SKAskLiveCheck *weakSelf = self;
    [self waitForPagesOfStep:step failures:failures warnings:warnings start:CFAbsoluteTimeGetCurrent() completion:^{
        [weakSelf turnPagesSettledForStep:step text:text elapsed:elapsed failures:failures warnings:warnings];
    }];
}

- (void)turnPagesSettledForStep:(SKLCStep *)step text:(NSString *)text elapsed:(double)elapsed failures:(NSArray *)failures warnings:(NSArray *)warnings {
    NSUInteger turn = [step turnIndex] + 1, turns = [[step turns] count];
    NSArray *all = [[self session] workPages] ?: @[];
    NSArray *made = [self pagesOfStep];
    SKAskWorkPage *newest = [made lastObject];
    NSMutableArray *titles = [NSMutableArray array];
    for (SKAskWorkPage *page in all)
        [titles addObject:[NSString stringWithFormat:@"'%@'", SKLCOneLine([page title], 40)]];
    NSMutableString *line = [NSMutableString stringWithFormat:@"GROW %@ t%lu/%lu: pages=%lu [%@]; made this turn: %lu", [step name], (unsigned long)turn, (unsigned long)turns, (unsigned long)[all count], [titles componentsJoinedByString:@", "], (unsigned long)[made count]];
    NSString *carry = @"-";
    if (newest) {
        NSMutableArray *headings = [NSMutableArray array];
        for (NSString *l in SKLCNonEmptyLines([newest content])) {
            if ([l hasPrefix:@"#"] && [headings count] < 12)
                [headings addObject:SKLCOneLine(l, 40)];
        }
        NSMutableArray *languages = [NSMutableArray array];
        for (NSArray *f in SKLCFences([newest content]))
            [languages addObject:[f objectAtIndex:0]];
        NSNumber *seen = [[self pageSeen] objectForKey:newest], *done = [[self pageSettled] objectForKey:newest];
        NSString *state = [newest state] == SKAskWorkPageStateReady ? @"Ready" : ([newest state] == SKAskWorkPageStateFailed ? @"Failed" : @"Pending");
        [line appendFormat:@"; newest '%@' %@ typeset=%@ markdown=%luch headings=[%@] fences=[%@]", SKLCOneLine([newest title], 60), state, seen && done ? [NSString stringWithFormat:@"%.1fs", [done doubleValue] - [seen doubleValue]] : @"?", (unsigned long)[[newest content] length], [headings componentsJoinedByString:@" | "], [languages componentsJoinedByString:@", "]];
        SKAskWorkPage *previous = [step previousNewestPage];
        if (previous) {
            NSArray *old = SKLCNonEmptyLines([previous content]);
            NSSet *now = [NSSet setWithArray:SKLCNonEmptyLines([newest content])];
            NSUInteger kept = 0;
            for (NSString *l in old)
                kept += [now containsObject:l] ? 1 : 0;
            BOOL sameTitle = [[newest title] isEqualToString:[previous title]];
            if (sameTitle == NO)
                [step setTitleChanged:YES];
            carry = [NSString stringWithFormat:@"%lu of %lu lines", (unsigned long)kept, (unsigned long)[old count]];
            [line appendFormat:@"; carry-over from the previous page: %@ unchanged, title the same: %@", carry, sameTitle ? @"yes" : @"no"];
        }
        [[step turnTitles] addObject:[newest title] ?: @""];
        [step setPreviousNewestPage:newest];
    } else {
        [line appendFormat:@"; no page this turn: \"%@\"", SKLCOneLine(text, 300)];
    }
    [line appendFormat:@"; chat=%luch; %.1fs", (unsigned long)[text length], elapsed];
    SKLCWrite(line);
    if ([step pagesOnlyMode])
        [self reportPagesOnlyTurn:turn ofStep:step pages:made text:text];
    [[step turnSummaries] addObject:[NSString stringWithFormat:@"t%lu pages=%lu markdown=%@ carry=%@", (unsigned long)turn, (unsigned long)[all count], newest ? [NSString stringWithFormat:@"%lu", (unsigned long)[[newest content] length]] : @"-", carry]];
    [[step turnFailures] addObjectsFromArray:failures];
    for (NSString *warning in warnings)
        [[step turnWarnings] addObject:[NSString stringWithFormat:@"t%lu: %@", (unsigned long)turn, warning]];

    if (turn < turns && [self finished] == NO) {
        [step setTurnIndex:turn];
        [step setTurnLabel:[NSString stringWithFormat:@"%@-t%lu", [step name], (unsigned long)turn + 1]];
        __weak SKAskLiveCheck *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SKLC_GAP * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SKAskLiveCheck *strongSelf = weakSelf;
            if (strongSelf && [strongSelf finished] == NO)
                [strongSelf askQuestion:[[step turns] objectAtIndex:turn] ofStep:step];
        });
        return;
    }
    BOOL sameTitles = [[step turnTitles] count] <= 1 && [step titleChanged] == NO;
    SKLCLog(@"GROW %@ summary: titles the same on every turn: %@ [%@]; %@", [step name], sameTitles ? @"yes" : @"no", [[[step turnTitles] allObjects] componentsJoinedByString:@" | "], [[step turnSummaries] componentsJoinedByString:@"; "]);
    if ([step pagesOnlyMode])
        SKLCLog(@"PAGESONLY %@ summary: %@", [step name], [[step pagesOnlyNotes] componentsJoinedByString:@"; "]);
    NSString *result = [[step turnFailures] count] > 0 ? @"FAIL" : ([[step turnWarnings] count] > 0 ? @"WARN" : @"PASS");
    [step setResult:result];
    if ([[step turnFailures] count] > 0)
        [step setFailureSummary:[[step turnFailures] firstObject]];
    NSMutableString *stepLine = [NSMutableString stringWithFormat:@"%@ %@ turns=%lu pages=%lu", [self stepLabel:step], result, (unsigned long)turns, (unsigned long)[all count]];
    if ([[step turnFailures] count] > 0)
        [stepLine appendFormat:@" fail=[%@]", [[step turnFailures] componentsJoinedByString:@"; "]];
    if ([[step turnWarnings] count] > 0)
        [stepLine appendFormat:@" warn=[%@]", [[step turnWarnings] componentsJoinedByString:@"; "]];
    SKLCWrite(stepLine);
    [self endStep];
}

#pragma mark Pages Only (round 9)

// The reply with its <skim_page> sections taken out (an unclosed one runs to the end).
static NSString *SKLCTextOutsidePages(NSString *raw) {
    static NSRegularExpression *section = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        section = [NSRegularExpression regularExpressionWithPattern:@"<skim_page\\b[^>]*>.*?(</skim_page>|\\z)" options:NSRegularExpressionDotMatchesLineSeparators | NSRegularExpressionCaseInsensitive error:NULL];
    });
    NSString *outside = [section stringByReplacingMatchesInString:raw ?: @"" options:0 range:NSMakeRange(0, [raw length]) withTemplate:@" "];
    return [outside stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

// One PAGESONLY line per turn: the pages, who made them (Claude or the app
// from the reply text), what Claude wrote outside them, whether a page was
// replaced in place, the references and the figures. WARN for a fallback
// page, for text outside the page, and for a third turn that made a new row.
- (void)reportPagesOnlyTurn:(NSUInteger)turn ofStep:(SKLCStep *)step pages:(NSArray<SKAskWorkPage *> *)made text:(NSString *)text {
    SKAskAnswer *answer = [step turnAnswer];
    NSString *raw = [answer rawText] ?: text;
    NSString *outside = SKLCTextOutsidePages(raw);
    NSUInteger rows = [[[self session] workPages] count];
    NSUInteger newRows = rows > [self pagesBefore] ? rows - [self pagesBefore] : 0;
    NSUInteger replaced = [self replacementsThisTurn];
    NSMutableArray *described = [NSMutableArray array];
    BOOL anyReady = NO, anyFallback = NO;
    for (SKAskWorkPage *page in made) {
        NSArray *links = [page pageLinks] ?: @[];
        NSMutableArray *linked = [NSMutableArray array];
        for (NSDictionary *link in links) {
            id target = [link isKindOfClass:[NSDictionary class]] ? [link objectForKey:@"page"] : nil;
            if ([target isKindOfClass:[NSNumber class]])
                [linked addObject:target];
        }
        BOOL ready = [page state] == SKAskWorkPageStateReady;
        anyReady = anyReady || ready;
        anyFallback = anyFallback || [page madeFromReplyText];
        NSUInteger rendered = 0;
        for (NSDictionary *figure in [page figureReport] ?: @[])
            rendered += [[figure objectForKey:@"ok"] boolValue] ? 1 : 0;
        [described addObject:[NSString stringWithFormat:@"'%@' %@ by %@%@ markdown=%luch references=%lu to pages %@ figures=%lu (%lu ok)",
                              SKLCOneLine([page title], 60), ready ? @"Ready" : ([page state] == SKAskWorkPageStateFailed ? @"Failed" : @"Pending"),
                              [page madeFromReplyText] ? @"the app (fallback from the reply text)" : @"Claude",
                              [[self replacedThisTurn] indexOfObjectIdenticalTo:page] != NSNotFound ? @", replacing the earlier version" : @"",
                              (unsigned long)[[page content] length], (unsigned long)[links count], [linked count] ? SKLCPageList(linked) : @"-",
                              (unsigned long)[[page figureReport] count], (unsigned long)rendered]];
    }
    SKLCLog(@"PAGESONLY %@ t%lu/%lu: rows=%lu (new this turn %lu, replaced in place %lu); session pagesOnly=%d; pages this turn: %@; text outside the pages=%luch%@; answer.text=%luch",
            [step name], (unsigned long)turn, (unsigned long)[[step turns] count], (unsigned long)rows, (unsigned long)newRows, (unsigned long)replaced, [[self session] pagesOnly],
            [described count] ? [described componentsJoinedByString:@" | "] : @"none",
            (unsigned long)[outside length], [outside length] ? [NSString stringWithFormat:@" \"%@\"", SKLCOneLine(outside, 200)] : @"", (unsigned long)[[answer text] length]);
    if (anyReady == NO)
        [[step turnFailures] addObject:[NSString stringWithFormat:@"t%lu: no Ready page", (unsigned long)turn]];
    if (anyFallback)
        [[step turnWarnings] addObject:[NSString stringWithFormat:@"t%lu: page made by the app from the reply text", (unsigned long)turn]];
    if ([outside length] > 0)
        [[step turnWarnings] addObject:[NSString stringWithFormat:@"t%lu: %lu characters outside the page", (unsigned long)turn, (unsigned long)[outside length]]];
    if (turn == 3 && (replaced == 0 || newRows > 0))
        [[step turnWarnings] addObject:[NSString stringWithFormat:@"t3: %@", replaced == 0 ? @"made a new page instead of replacing the second turn's" : @"replaced a page but also added a row"]];
    [[step pagesOnlyNotes] addObject:[NSString stringWithFormat:@"t%lu %@ new=%lu replaced=%lu outside=%lu", (unsigned long)turn, anyFallback ? @"fallback" : (anyReady ? @"Claude" : @"no-page"), (unsigned long)newRows, (unsigned long)replaced, (unsigned long)[outside length]]];
}

#pragma mark Claude's pages (round 8)

- (void)workPagesDidChange:(NSNotification *)notification {
    SKAskWorkPage *page = [[notification userInfo] objectForKey:SKAskSessionWorkPageKey];
    if ([page isKindOfClass:[SKAskWorkPage class]] == NO)
        return;
    NSNumber *now = [NSNumber numberWithDouble:CFAbsoluteTimeGetCurrent()];
    if ([[self pageSeen] objectForKey:page] == nil)
        [[self pageSeen] setObject:now forKey:page];
    if ([page state] != SKAskWorkPageStatePending && [[self pageSettled] objectForKey:page] == nil)
        [[self pageSettled] setObject:now forKey:page];
}

- (void)workPageWasReplaced:(NSNotification *)notification {
    SKAskWorkPage *newPage = [[notification userInfo] objectForKey:SKAskSessionNewWorkPageKey];
    SKAskWorkPage *oldPage = [[notification userInfo] objectForKey:SKAskSessionOldWorkPageKey];
    [self setReplacementsThisTurn:[self replacementsThisTurn] + 1];
    if ([newPage isKindOfClass:[SKAskWorkPage class]] && [[self replacedThisTurn] indexOfObjectIdenticalTo:newPage] == NSNotFound)
        [[self replacedThisTurn] addObject:newPage];
    NSNumber *now = [NSNumber numberWithDouble:CFAbsoluteTimeGetCurrent()];
    if (newPage && [[self pageSeen] objectForKey:newPage] == nil)
        [[self pageSeen] setObject:([oldPage isKindOfClass:[SKAskWorkPage class]] ? [[self pageSeen] objectForKey:oldPage] : nil) ?: now forKey:newPage];
    if (newPage && [newPage state] != SKAskWorkPageStatePending && [[self pageSettled] objectForKey:newPage] == nil)
        [[self pageSettled] setObject:now forKey:newPage];
    SKLCLog(@"PAGES '%@' replaced in place by a new version (%lu characters, was %lu)", SKLCOneLine([newPage title], 60), (unsigned long)[[newPage content] length], (unsigned long)[[oldPage content] length]);
}

// The pages this question made: rows beyond the ones it started with, and
// new versions that replaced an earlier page in its row.
- (NSArray<SKAskWorkPage *> *)pagesOfStep {
    NSArray *pages = [[self session] workPages] ?: @[];
    NSMutableArray *made = [NSMutableArray array];
    for (SKAskWorkPage *page in [self replacedThisTurn] ?: @[]) {
        if ([pages indexOfObjectIdenticalTo:page] != NSNotFound && [pages indexOfObjectIdenticalTo:page] < [self pagesBefore])
            [made addObject:page];
    }
    if ([pages count] > [self pagesBefore])
        [made addObjectsFromArray:[pages subarrayWithRange:NSMakeRange([self pagesBefore], [pages count] - [self pagesBefore])]];
    return made;
}

- (BOOL)anyPageBeingReplaced {
    for (SKAskWorkPage *page in [[self session] workPages] ?: @[]) {
        if ([page isBeingReplaced])
            return YES;
    }
    return NO;
}

// Waits until every page of the step is Ready or Failed (90 s per page,
// within what is left of the run), then reports them.
- (void)waitForPagesOfStep:(SKLCStep *)step failures:(NSMutableArray *)failures warnings:(NSMutableArray *)warnings start:(CFAbsoluteTime)start completion:(void (^)(void))completion {
    NSArray *pages = [self pagesOfStep];
    BOOL settled = [[self session] isMakingWorkPage] == NO && [self anyPageBeingReplaced] == NO;
    for (SKAskWorkPage *page in pages) {
        if ([page state] == SKAskWorkPageStatePending)
            settled = NO;
    }
    double waited = CFAbsoluteTimeGetCurrent() - start;
    double allowed = SKLC_PAGE_TIMEOUT * (double)MAX([pages count], (NSUInteger)1);
    if ([self runLimit] > 0.0)
        allowed = MIN(allowed, MAX([self runLimit] - (start - SKLCStartTime) - 5.0, 0.0));
    if (settled == NO && waited < allowed && [self finished] == NO) {
        __weak SKAskLiveCheck *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf waitForPagesOfStep:step failures:failures warnings:warnings start:start completion:completion];
        });
        return;
    }
    if (settled == NO)
        [failures addObject:[NSString stringWithFormat:@"a page did not settle within %.0fs", allowed]];
    [self reportPages:pages ofStep:step failures:failures warnings:warnings];
    completion();
}

static NSArray<NSArray<NSString *> *> *SKLCFences(NSString *markdown) {
    static NSRegularExpression *fence = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fence = [NSRegularExpression regularExpressionWithPattern:@"^```[ \\t]*([A-Za-z0-9_+.-]+)[^\\n]*\\n(.*?)^```[ \\t]*$" options:NSRegularExpressionAnchorsMatchLines | NSRegularExpressionDotMatchesLineSeparators error:NULL];
    });
    NSMutableArray *fences = [NSMutableArray array];
    for (NSTextCheckingResult *match in [fence matchesInString:markdown ?: @"" options:0 range:NSMakeRange(0, [markdown length])])
        [fences addObject:@[[[markdown substringWithRange:[match rangeAtIndex:1]] lowercaseString], [markdown substringWithRange:[match rangeAtIndex:2]]]];
    return fences;
}

static NSArray<NSString *> *SKLCFigureKinds(void) {
    return @[@"svg", @"mermaid", @"dot", @"vega-lite", @"pseudocode", @"tikz"];
}

// A source printed line by line, at most SKLC_SOURCE_LIMIT characters.
- (void)printSource:(NSString *)source prefix:(NSString *)prefix {
    NSString *text = [source length] > SKLC_SOURCE_LIMIT ? [[source substringToIndex:[source rangeOfComposedCharacterSequenceAtIndex:SKLC_SOURCE_LIMIT].location] stringByAppendingString:@"\n[...cut]"] : source;
    for (NSString *line in [text componentsSeparatedByString:@"\n"])
        SKLCLog(@"%@ | %@", prefix, [line stringByReplacingOccurrencesOfString:@"\t" withString:@"    "]);
}

static NSBitmapImageRep *SKLCRenderBand(PDFPage *page, CGFloat pixelWidth, CGFloat topPoints, CGFloat bandPoints) {
    NSRect box = [page boundsForBox:kPDFDisplayBoxMediaBox];
    if (page == nil || NSWidth(box) < 1.0 || bandPoints < 1.0)
        return nil;
    CGFloat scale = pixelWidth / NSWidth(box);
    NSInteger width = (NSInteger)round(pixelWidth), height = (NSInteger)round(bandPoints * scale);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    NSGraphicsContext *context = rep ? [NSGraphicsContext graphicsContextWithBitmapImageRep:rep] : nil;
    CGContextRef cg = [context CGContext];
    if (cg == NULL)
        return nil;
    CGContextSaveGState(cg);
    CGContextSetRGBFillColor(cg, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(cg, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height));
    CGContextTranslateCTM(cg, 0.0, (CGFloat)height - (NSMaxY(box) - topPoints - NSMinY(box)) * scale);
    CGContextScaleCTM(cg, scale, scale);
    CGContextTranslateCTM(cg, -NSMinX(box), -NSMinY(box));
    [page drawWithBox:kPDFDisplayBoxMediaBox toContext:cg];
    CGContextRestoreGState(cg);
    return rep;
}

- (void)reportPages:(NSArray<SKAskWorkPage *> *)pages ofStep:(SKLCStep *)step failures:(NSMutableArray *)failures warnings:(NSMutableArray *)warnings {
    NSUInteger stepNumber = [[self steps] indexOfObject:step] + 1;
    NSMutableSet *fenceKinds = [NSMutableSet set];
    NSUInteger fallbacks = 0;
    if ([pages count] == 0)
        [warnings addObject:@"no page was made"];
    for (NSUInteger p = 0; p < [pages count]; p++) {
        SKAskWorkPage *page = [pages objectAtIndex:p];
        NSString *tag = [NSString stringWithFormat:@"%@ p%lu", [step turnLabel] ?: [step name], (unsigned long)p + 1];
        NSString *state = [page state] == SKAskWorkPageStateReady ? @"Ready" : ([page state] == SKAskWorkPageStateFailed ? @"Failed" : @"Pending");
        NSNumber *seen = [[self pageSeen] objectForKey:page], *done = [[self pageSettled] objectForKey:page];
        NSString *typeset = seen && done ? [NSString stringWithFormat:@"%.1fs", [done doubleValue] - [seen doubleValue]] : @"?";
        PDFDocument *document = [[page PDFData] length] > 0 ? [[PDFDocument alloc] initWithData:[page PDFData]] : nil;
        PDFPage *pdfPage = [document pageCount] > 0 ? [document pageAtIndex:0] : nil;
        NSRect box = [pdfPage boundsForBox:kPDFDisplayBoxMediaBox];
        NSArray *fences = SKLCFences([page content]);
        NSMutableArray *languages = [NSMutableArray array];
        for (NSArray *f in fences) {
            [languages addObject:[f objectAtIndex:0]];
            [fenceKinds addObject:[f objectAtIndex:0]];
        }
        SKLCLog(@"PAGE %@ \"%@\" state=%@ typeset=%@ pdf=%.0fx%.0fpt bytes=%lu source=%lu chars fences=[%@]%@", tag, SKLCOneLine([page title], 80), state, typeset, NSWidth(box), NSHeight(box), (unsigned long)[[page PDFData] length], (unsigned long)[[page content] length], [languages componentsJoinedByString:@", "], [page error] ? [NSString stringWithFormat:@" error=\"%@\"", SKLCOneLine([[page error] localizedDescription], 200)] : @"");
        if ([page state] == SKAskWorkPageStateFailed)
            [failures addObject:[NSString stringWithFormat:@"page %lu Failed", (unsigned long)p + 1]];
        else if ([page state] == SKAskWorkPageStatePending)
            [failures addObject:[NSString stringWithFormat:@"page %lu never settled", (unsigned long)p + 1]];
        // the figure fences in order, to find the source of a report entry
        NSMutableArray *figureFences = [NSMutableArray array];
        for (NSArray *f in fences) {
            if ([SKLCFigureKinds() containsObject:[f objectAtIndex:0]])
                [figureFences addObject:f];
        }
        NSArray *report = [page figureReport] ?: @[];
        NSUInteger figureIndex = 0;
        for (NSUInteger i = 0; i < [report count]; i++) {
            NSDictionary *entry = [[report objectAtIndex:i] isKindOfClass:[NSDictionary class]] ? [report objectAtIndex:i] : @{};
            NSString *kind = [[entry objectForKey:@"kind"] description] ?: @"?";
            BOOL ok = [[entry objectForKey:@"ok"] boolValue];
            NSString *note = [[entry objectForKey:@"note"] description] ?: @"";
            SKLCLog(@"FIGURE %@ #%lu kind=%@ ok=%d ms=%@ note=\"%@\"", tag, (unsigned long)i + 1, kind, ok, [entry objectForKey:@"ms"] ?: @"?", SKLCOneLine(note, 300));
            NSArray *source = nil;
            if ([SKLCFigureKinds() containsObject:kind]) {
                source = figureIndex < [figureFences count] ? [figureFences objectAtIndex:figureIndex] : nil;
                figureIndex++;
            }
            if (ok)
                continue;
            fallbacks++;
            NSString *prefix = [NSString stringWithFormat:@"FIGURE-SOURCE %@ #%lu kind=%@", tag, (unsigned long)i + 1, kind];
            if (source) {
                [self printSource:[source objectAtIndex:1] prefix:prefix];
            } else if ([kind isEqualToString:@"highlight"]) {
                NSMutableArray *code = [NSMutableArray array];
                for (NSArray *f in fences) {
                    if ([SKLCFigureKinds() containsObject:[f objectAtIndex:0]] == NO)
                        [code addObject:[f objectAtIndex:0]];
                }
                SKLCLog(@"%@ | (the code blocks' languages: %@)", prefix, [code componentsJoinedByString:@", "]);
            } else if ([kind isEqualToString:@"mhchem"]) {
                NSRegularExpression *ce = [NSRegularExpression regularExpressionWithPattern:@"\\\\ce\\{[^}]*\\}" options:0 error:NULL];
                NSMutableArray *found = [NSMutableArray array];
                for (NSTextCheckingResult *m in [ce matchesInString:[page content] ?: @"" options:0 range:NSMakeRange(0, [[page content] length])])
                    [found addObject:[[page content] substringWithRange:[m range]]];
                [self printSource:[found componentsJoinedByString:@"\n"] prefix:prefix];
            } else {
                SKLCLog(@"%@ | (no fence found for this entry)", prefix);
            }
        }
        BOOL lastTurn = [[step turns] count] == 0 || [step turnIndex] + 1 >= [[step turns] count];
        if ([step bandsOnLastTurnOnly] == NO || lastTurn)
            [self writeBandsOf:pdfPage step:stepNumber name:[step turnLabel] ?: [step name] page:p + 1];
    }
    if (fallbacks > 0)
        [warnings addObject:[NSString stringWithFormat:@"%lu figure%@ fell back (FIGURE-SOURCE lines)", (unsigned long)fallbacks, fallbacks == 1 ? @"" : @"s"]];
    for (NSArray *group in [step expectedKindGroups] ?: @[]) {
        BOOL present = NO;
        for (NSString *kind in group)
            present = present || [fenceKinds containsObject:kind];
        if (present == NO && [pages count] > 0)
            [warnings addObject:[NSString stringWithFormat:@"no %@ figure (Claude chose differently)", [group componentsJoinedByString:@" or "]]];
    }
}

- (void)writeBandsOf:(PDFPage *)page step:(NSUInteger)step name:(NSString *)name page:(NSUInteger)number {
    NSString *directory = [self outputDirectory];
    if (directory == nil || page == nil)
        return;
    CGFloat height = NSHeight([page boundsForBox:kPDFDisplayBoxMediaBox]);
    NSUInteger parts = (NSUInteger)ceil(height / SKLC_BAND_POINTS);
    for (NSUInteger i = 0; i < parts && i < 20; i++) {
        CGFloat top = SKLC_BAND_POINTS * (CGFloat)i;
        NSBitmapImageRep *rep = SKLCRenderBand(page, SKLC_BAND_PIXELS, top, MIN(SKLC_BAND_POINTS, height - top));
        NSData *data = [rep representationUsingType:NSBitmapImageFileTypeJPEG properties:@{NSImageCompressionFactor: @0.55}];
        NSString *file = [NSString stringWithFormat:@"%02lu-%@-p%lu-part%02lu.jpg", (unsigned long)step, name, (unsigned long)number, (unsigned long)i + 1];
        if ([data writeToFile:[directory stringByAppendingPathComponent:file] atomically:YES])
            [self setImagesWritten:[self imagesWritten] + 1];
        else
            SKLCLog(@"WARN could not write %@", file);
    }
}

#pragma mark SKAskSessionDelegate

- (void)noteProgress {
    NSUInteger rounds = [[self session] toolRoundCount];
    if (rounds > [self maxToolRounds])
        [self setMaxToolRounds:rounds];
    NSString *activity = [[self session] activityDescription];
    if ([activity length] > 0) {
        if ([[[self rawActivities] lastObject] isEqualToString:activity] == NO && [[self rawActivities] count] < 24)
            [[self rawActivities] addObject:SKLCOneLine(activity, 80)];
        [self setLastActivity:activity];
        NSString *clean = SKLCCleanActivity(activity);
        if ([[self activities] containsObject:clean] == NO && [[self activities] count] < 8)
            [[self activities] addObject:clean];
    }
}

- (void)askSessionDidChangeState:(SKAskSession *)session {
    if (session != [self session] || [self stepActive] == NO)
        return;
    SKAskSessionState state = [session state];
    if (state != SKAskSessionStateIdle)
        [self setLastBusyState:state];
    [self noteProgress];
}

- (void)askSession:(SKAskSession *)session didUpdateAnswer:(SKAskAnswer *)answer {
    if (session != [self session] || [self stepActive] == NO)
        return;
    NSUInteger length = [[answer text] length];
    // a snapshot shorter than the one before: a progress note taken back
    if (length < [self lastTextLength])
        [self setNotesTakenBack:[self notesTakenBack] + 1];
    [self setLastTextLength:length];
    [self noteProgress];
}

- (void)askSession:(SKAskSession *)session didFinishAnswer:(SKAskAnswer *)answer {
    if (session != [self session] || [self stepActive] == NO)
        return;
    [self noteProgress];
    [self setStepActive:NO];
    [self stepFinishedWithAnswer:answer];
}

- (void)askSession:(SKAskSession *)session didFailWithError:(NSError *)error {
    // a page that could not be made is reported after didFinishAnswer: (round 9):
    // the step goes on (its page shows as Failed); only the message is logged
    if (session == [self session] && [self stepActive] == NO && [self finished] == NO) {
        SKLCLog(@"PAGE-ERROR after the answer: %@ \"%@\"", SKLCErrorCodeName(error), SKLCOneLine([error localizedDescription], 200));
        return;
    }
    if (session != [self session] || [self stepActive] == NO)
        return;
    [self noteProgress];
    [self setStepActive:NO];
    [self stepFailedWithError:error];
}

- (void)askSession:(SKAskSession *)session willRetryAfterError:(NSError *)error delay:(NSTimeInterval)delay {
    if (session != [self session] || [self stepActive] == NO)
        return;
    [self setRetries:[self retries] + 1];
    if ([[self retryReasons] count] < 4)
    {
        id reported = [[error userInfo] objectForKey:SKAskErrorToolRoundKey];
        NSUInteger rounds = [reported isKindOfClass:[NSNumber class]] ? [(NSNumber *)reported unsignedIntegerValue] : [self maxToolRounds];
        [[self retryReasons] addObject:[NSString stringWithFormat:@"%@ on request-%lu, waited %.0fs", SKLCShortErrorSummary(error), (unsigned long)(rounds + 1), delay]];
    }
}

- (void)askSession:(SKAskSession *)session didFinishIndexingWithError:(NSError *)error {
    if (session != [self session] || [self waitingForIndex] == NO)
        return;
    [self indexingFinishedWithError:error];
}

#pragma mark Ending

- (void)notRun:(NSString *)reason {
    SKLCLog(@"VERDICT: NOT RUN - %@. exit=%d", reason, SKLCExitNotRun);
    [self quitWithStatus:SKLCExitNotRun];
}

- (void)setupFailed:(NSString *)reason {
    SKLCLog(@"VERDICT: FAIL - the live check could not set up: %@; no question was asked. exit=%d", reason, SKLCExitFail);
    [self quitWithStatus:SKLCExitFail];
}

// The session's own log (NSLog, "SKAskSession: " after NSLog's date and
// process stamp) has the request numbers, stop reasons, usage and each tool
// call, never content or the key. A failed or doubtful run asks for it.
- (NSString *)rerunHint {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"SKAskDebugLog"])
        return @"";
    NSString *executable = [[NSBundle mainBundle] executablePath] ?: @"";
    // a path outside /Applications can carry the user's name
    if ([executable hasPrefix:@"/Applications/"] == NO)
        executable = @"<path to the app>/Contents/MacOS/Skim";
    return [NSString stringWithFormat:@" For the details, run it again with the session's log and paste everything: \"%@\" -SKAskLiveCheck YES -SKAskDebugLog YES 2>&1 | grep -E 'SKASK-LIVECHECK|SKAskSession:'", executable];
}

- (void)finishRun {
    if ([self finished])
        return;
    NSUInteger pass = 0, warn = 0, fail = 0, skip = 0;
    SKLCStep *firstFailure = nil;
    NSMutableArray *warned = [NSMutableArray array];
    for (SKLCStep *step in [self steps]) {
        NSString *result = [step result];
        if ([result isEqualToString:@"PASS"]) {
            pass++;
        } else if ([result isEqualToString:@"WARN"]) {
            warn++;
            [warned addObject:[NSString stringWithFormat:@"%lu %@", (unsigned long)([[self steps] indexOfObject:step] + 1), [step name]]];
        } else if ([result isEqualToString:@"SKIP"]) {
            skip++;
        } else {
            fail++;
            if (firstFailure == nil)
                firstFailure = step;
        }
    }
    NSUInteger total = [[self steps] count];
    double seconds = CFAbsoluteTimeGetCurrent() - SKLCStartTime;
    SKLCLog(@"SUMMARY pass=%lu warn=%lu fail=%lu skip=%lu tool-rounds=%lu time=%.0fs model=%@ page-images=%lu", (unsigned long)pass, (unsigned long)warn, (unsigned long)fail, (unsigned long)skip, (unsigned long)[self totalToolRounds], seconds, [SKAskSettings model], (unsigned long)[self imagesWritten]);

    NSString *skipped = skip > 0 ? [NSString stringWithFormat:@", %lu skipped", (unsigned long)skip] : @"";
    if (fail > 0) {
        SKLCLog(@"VERDICT: FAIL - %lu of %lu steps failed (first: step %lu %@: %@); %lu passed, %lu with warnings%@. exit=%d.%@",
                (unsigned long)fail, (unsigned long)total, (unsigned long)([[self steps] indexOfObject:firstFailure] + 1), [firstFailure name], [firstFailure failureSummary] ?: @"see its line",
                (unsigned long)pass, (unsigned long)warn, skipped, SKLCExitFail, [self rerunHint]);
        [self quitWithStatus:SKLCExitFail];
    } else if (warn > 0) {
        SKLCLog(@"VERDICT: PASS WITH WARNINGS - the real API accepted every request (%lu tool rounds in all), but %lu step%@ did not do what was expected (%@)%@. exit=%d.%@",
                (unsigned long)[self totalToolRounds], (unsigned long)warn, warn == 1 ? @"" : @"s", [warned componentsJoinedByString:@", "], skipped, SKLCExitWarn, [self rerunHint]);
        [self quitWithStatus:SKLCExitWarn];
    } else {
        SKLCLog(@"VERDICT: PASS - the real API accepted every request (%lu tool rounds in all) and every step did what was expected%@. exit=%d",
                (unsigned long)[self totalToolRounds], skipped, SKLCExitPass);
        [self quitWithStatus:SKLCExitPass];
    }
}

- (void)quitWithStatus:(int)status {
    [self setFinished:YES];
    atomic_store(&SKLCFinished, 1);
    if ([self session]) {
        [[self session] setDelegate:nil];
        [[self session] cancel];
    }
    BOOL wasChanged = [self argumentsChanged];
    BOOL restored = [self restoreSettings];
    if (wasChanged)
        SKLCLog(@"settings put back: %@", restored ? @"yes" : @"NOT CONFIRMED (they were only in memory and end with this process)");
    fflush(stderr);
    // exit() rather than -[NSApp terminate:], whose status is always 0; the
    // run changed nothing that needs saving.
    exit(status);
}

#pragma mark Watchdog

- (void)heartbeat:(NSTimer *)timer {
    atomic_store(&SKLCHeartbeat, CFAbsoluteTimeGetCurrent());
}

// Started after the key has been read: a Keychain prompt blocks the main
// thread for as long as the user takes to answer it.
- (void)startWatchdog {
    atomic_store(&SKLCHeartbeat, CFAbsoluteTimeGetCurrent());
    NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(heartbeat:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    [self setHeartbeatTimer:timer];

    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    if (source == NULL)
        return;
    dispatch_source_set_timer(source, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(source, ^{
        if (atomic_load(&SKLCFinished))
            return;
        double now = CFAbsoluteTimeGetCurrent();
        NSString *reason = nil;
        if (now - atomic_load(&SKLCHeartbeat) > SKLC_MAIN_THREAD_STALL)
            reason = [NSString stringWithFormat:@"the app's main thread stopped responding for %.0fs", now - atomic_load(&SKLCHeartbeat)];
        else if (now > atomic_load(&SKLCDeadline))
            reason = [NSString stringWithFormat:@"the run did not finish within %.0fs", now - SKLCStartTime];
        if (reason == nil)
            return;
        atomic_store(&SKLCFinished, 1);
        // Settings were only in memory: ending the process puts them back.
        SKLCLog(@"VERDICT: ABORTED - %@; the lines above show how far it got. exit=%d", reason, SKLCExitAborted);
        _exit(SKLCExitAborted);
    });
    dispatch_resume(source);
    SKLCWatchdogSource = source;
}

@end
