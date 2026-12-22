//
//  SKAskPageTypesetter.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  How a page is made: a fresh, hidden WKWebView per page loads PageKit's
//  page.html from the app bundle through a private URL scheme, the title and
//  content go in as arguments of -callAsyncJavaScript:... (data, never
//  source text), page.js typesets them and resolves with the content height,
//  and -createPDFWithConfiguration:... captures the top 612 x height points.
//
//  Defences against hostile content (the model read an arbitrary PDF), in
//  addition to page.js's sanitizer:
//  - Everything is served by SKAskPageKitSchemeHandler from the PageKit
//    folder (fixed file types, no path escapes) with a Content-Security-Policy
//    that allows scripts, styles, fonts, workers and fetches from the bundle
//    and nothing else: no images, no frames, no forms, no eval (only
//    WebAssembly compilation, for Graphviz and TikZ). Styles may be inline
//    because Mermaid measures text with its own <style>; with every fetch
//    closed a style can only change how the page looks. The same header
//    goes on every response, so a worker gets the policy too.
//  - The navigation delegate allows exactly one navigation, the initial load
//    of page.html, and cancels everything else.
//  - A non-persistent website data store, no UI delegate (so no new windows
//    or panels), no script message handlers: the only bridge is the one call
//    in and its return value.
//  - A new web view for every page, so nothing one page did is visible to the
//    next.
//
//  Hosting, and the APIs it rests on (checked against Apple's WebKit
//  reference and the WebKit headers):
//  - The web view is never put in a window. It is created 612 x 14,400 pt,
//    the largest page allowed, and never resized, so the layout viewport is
//    always taller than the content and no resize has to reach the web
//    content process before the capture. page.css lays out without viewport
//    units, so that height has no effect on the layout.
//  - Nothing waits on painting or animation frames (a view outside a window
//    may not get them): page.js measures with getBoundingClientRect, which
//    lays out synchronously, and waits only for document.fonts.ready.
//  - -createPDFWithConfiguration:completionHandler: (macOS 11) with a
//    WKPDFConfiguration rect of (0, 0, 612, height): the rect is the part of
//    the page to capture, at 72 dpi, so 1 CSS px becomes 1 point and the
//    result is one page of exactly that size.
//  - -callAsyncJavaScript:arguments:inFrame:inContentWorld:completionHandler:
//    (macOS 11) waits for page.js's promise; the arguments arrive in the
//    page as plain JavaScript strings.
//  - WKURLSchemeHandler and -setURLSchemeHandler:forURLScheme: (10.13).
//  Every macOS 11 call is behind @available or inside a class marked
//  API_AVAILABLE(macos(11.0)); +isAvailable is NO before macOS 11, so the
//  session never asks for a page there.
//

#import "SKAskPageTypesetter.h"
#import <WebKit/WebKit.h>
#import <Quartz/Quartz.h>
#include <math.h>

NSErrorDomain const SKAskPageTypesetterErrorDomain = @"SKAskPageTypesetterErrorDomain";

static NSString * const SKAskPageKitFolderName = @"PageKit";
static NSString * const SKAskPageKitScheme = @"skim-pagekit";
static NSString * const SKAskPageKitHost = @"pagekit";
static NSString * const SKAskPageKitEntryPath = @"/page.html";

// Must stay identical to the <meta> policy in PageKit/page.html;
// Tests/pagekit checks that it is. The scheme source next to 'self' is
// there in case WebKit does not treat a custom scheme's origin as 'self'.
static NSString * const SKAskPageKitContentSecurityPolicy = @"default-src 'none'; script-src 'self' skim-pagekit: 'wasm-unsafe-eval'; style-src 'self' skim-pagekit: 'unsafe-inline'; font-src 'self' skim-pagekit:; img-src 'none'; connect-src 'self' skim-pagekit:; media-src 'none'; object-src 'none'; frame-src 'none'; child-src 'none'; worker-src 'self' skim-pagekit:; manifest-src 'none'; form-action 'none'; base-uri 'none'";

static const CGFloat SKAskPageWidth = 612.0;
static const CGFloat SKAskPageMinimumHeight = 200.0;
static const CGFloat SKAskPageMaximumHeight = 14400.0;
// PageKit gives each figure its own budget and all figures together 40 s,
// then falls back; this is the backstop for a web view that never answers.
static const NSTimeInterval SKAskPageTimeout = 60.0;
// At most this many entries of the figure report are kept, notes cut to this.
static const NSUInteger SKAskPageMaximumFigureReports = 64;
static const NSUInteger SKAskPageMaximumFigureNoteLength = 300;
// At most this many page-reference rectangles are kept, and this many labels sent.
static const NSUInteger SKAskPageMaximumPageLinks = 2000;
static const NSUInteger SKAskPageMaximumPageLabels = 100000;

#pragma mark - Scheme handler

// Serves the PageKit folder, and only the kinds of file it is made of.
@interface SKAskPageKitSchemeHandler : NSObject <WKURLSchemeHandler>
- (instancetype)initWithRootURL:(NSURL *)rootURL NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
@end

@implementation SKAskPageKitSchemeHandler {
    NSString *_rootPath;
}

- (instancetype)initWithRootURL:(NSURL *)rootURL {
    self = [super init];
    if (self) {
        _rootPath = [[rootURL path] copy];
    }
    return self;
}

+ (NSDictionary<NSString *, NSString *> *)contentTypes {
    static NSDictionary *contentTypes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        contentTypes = @{@"html": @"text/html; charset=utf-8",
                         @"css": @"text/css; charset=utf-8",
                         @"js": @"text/javascript; charset=utf-8",
                         @"woff2": @"font/woff2",
                         // TikZ's TeX core and files, fetched as bytes and gunzipped in its worker:
                         // never sent with Content-Encoding, so WebKit leaves them compressed.
                         @"gz": @"application/gzip"};
    });
    return contentTypes;
}

// The file for a request, or nil. Only skim-pagekit://pagekit/<path> whose
// components are plain names ([A-Za-z0-9_-] with inner dots, so never "."
// or "..") and whose extension is one of ours. With nothing to resolve, the
// path is joined, not standardized: standardizing consults the file system
// (the /private prefix rule) and could make the folder check disagree.
- (NSString *)filePathForURL:(NSURL *)url contentType:(NSString **)contentType {
    static NSCharacterSet *invalidCharacters = nil;
    static dispatch_once_t onceToken;
    NSString *path = [url path];
    NSString *relativePath, *extension, *type;
    dispatch_once(&onceToken, ^{
        invalidCharacters = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-."] invertedSet];
    });
    // a nil scheme or host would compare as "same" (a message to nil returns 0)
    if (_rootPath == nil || [url scheme] == nil || [url host] == nil || [[url scheme] caseInsensitiveCompare:SKAskPageKitScheme] != NSOrderedSame || [[url host] caseInsensitiveCompare:SKAskPageKitHost] != NSOrderedSame)
        return nil;
    if ([path length] < 2 || [path hasPrefix:@"/"] == NO)
        return nil;
    relativePath = [path substringFromIndex:1];
    for (NSString *component in [relativePath componentsSeparatedByString:@"/"]) {
        if ([component length] == 0 || [component hasPrefix:@"."] || [component hasSuffix:@"."] || [component rangeOfCharacterFromSet:invalidCharacters].location != NSNotFound)
            return nil;
    }
    extension = [[relativePath pathExtension] lowercaseString];
    type = [[[self class] contentTypes] objectForKey:extension];
    if (type == nil)
        return nil;
    if (contentType)
        *contentType = type;
    return [_rootPath stringByAppendingPathComponent:relativePath];
}

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    NSURL *url = [[urlSchemeTask request] URL];
    NSString *contentType = nil;
    NSString *filePath = url ? [self filePathForURL:url contentType:&contentType] : nil;
    NSData *data = filePath ? [NSData dataWithContentsOfFile:filePath options:0 error:NULL] : nil;
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    NSHTTPURLResponse *response;

    [headers setObject:SKAskPageKitContentSecurityPolicy forKey:@"Content-Security-Policy"];
    [headers setObject:@"nosniff" forKey:@"X-Content-Type-Options"];
    [headers setObject:@"no-store" forKey:@"Cache-Control"];
    // Harmless (every file here is public) and keeps the font loads working
    // should WebKit give the custom scheme an opaque origin.
    [headers setObject:@"*" forKey:@"Access-Control-Allow-Origin"];
    if (data) {
        [headers setObject:contentType forKey:@"Content-Type"];
        [headers setObject:[NSString stringWithFormat:@"%lu", (unsigned long)[data length]] forKey:@"Content-Length"];
    } else {
        [headers setObject:@"text/plain; charset=utf-8" forKey:@"Content-Type"];
        [headers setObject:@"0" forKey:@"Content-Length"];
    }
    response = [[NSHTTPURLResponse alloc] initWithURL:url ?: [NSURL URLWithString:@"skim-pagekit://pagekit/"] statusCode:data ? 200 : 404 HTTPVersion:@"HTTP/1.1" headerFields:headers];
    if (response == nil) {
        [urlSchemeTask didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorResourceUnavailable userInfo:nil]];
        return;
    }
    [urlSchemeTask didReceiveResponse:response];
    if ([data length] > 0)
        [urlSchemeTask didReceiveData:data];
    [urlSchemeTask didFinish];
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    // Every task is answered in full inside -startURLSchemeTask:, so there is
    // never one in flight to stop.
}

@end

#pragma mark - One page

typedef void (^SKAskPageTypesetterHandler)(NSData *PDFData, NSArray<NSDictionary<NSString *, id> *> *figureReport, NSArray<NSDictionary<NSString *, NSNumber *> *> *pageLinks, NSError *error);

typedef NS_ENUM(NSInteger, SKAskPageJobPhase) {
    SKAskPageJobPhaseIdle,
    SKAskPageJobPhaseLoading,
    SKAskPageJobPhaseRendering,
    SKAskPageJobPhaseCapturing,
    SKAskPageJobPhaseDone
};

API_AVAILABLE(macos(11.0))
@interface SKAskPageTypesetterJob : NSObject <WKNavigationDelegate>
- (instancetype)initWithTitle:(NSString *)title content:(NSString *)content pageLabels:(NSArray<NSString *> *)pageLabels handler:(SKAskPageTypesetterHandler)handler NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
// Calls `finished` once, on the main thread, after the handler has been given its result.
- (void)startWithRootURL:(NSURL *)rootURL finished:(void (^)(void))finished;
@end

@implementation SKAskPageTypesetterJob {
    NSString *_title;
    NSString *_content;
    SKAskPageTypesetterHandler _handler;
    void (^_finished)(void);
    WKWebView *_webView;
    SKAskPageJobPhase _phase;
    BOOL _allowedEntryNavigation;
    NSTimeInterval _startTime;
    NSArray<NSDictionary<NSString *, id> *> *_figureReport;
    NSArray<NSString *> *_pageLabels;
    // page links as PageKit gave them (CSS px from the page's top left), then in PDF points
    NSArray<NSDictionary<NSString *, NSNumber *> *> *_pageLinksCSS;
    NSArray<NSDictionary<NSString *, NSNumber *> *> *_pageLinks;
    double _captureHeight;
}

- (instancetype)initWithTitle:(NSString *)title content:(NSString *)content pageLabels:(NSArray<NSString *> *)pageLabels handler:(SKAskPageTypesetterHandler)handler {
    self = [super init];
    if (self) {
        NSMutableArray<NSString *> *labels = [NSMutableArray array];
        _title = [title copy] ?: @"";
        _content = [content copy] ?: @"";
        _handler = [handler copy];
        _phase = SKAskPageJobPhaseIdle;
        _figureReport = @[];
        _pageLinks = @[];
        _pageLinksCSS = @[];
        // strings only, so the page gets nothing but strings
        for (id label in pageLabels) {
            if ([labels count] >= SKAskPageMaximumPageLabels)
                break;
            [labels addObject:[label isKindOfClass:[NSString class]] ? label : @""];
        }
        _pageLabels = [labels copy];
    }
    return self;
}

+ (NSURL *)entryURL {
    NSURLComponents *components = [[NSURLComponents alloc] init];
    [components setScheme:SKAskPageKitScheme];
    [components setHost:SKAskPageKitHost];
    [components setPath:SKAskPageKitEntryPath];
    return [components URL];
}

+ (NSError *)errorWithCode:(SKAskPageTypesetterErrorCode)code reason:(NSString *)reason underlyingError:(NSError *)underlyingError {
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    NSString *description;
    if (code == SKAskPageTypesetterErrorTimedOut)
        description = NSLocalizedString(@"The page took too long to typeset.", @"Find and Ask error description");
    else if (code == SKAskPageTypesetterErrorUnavailable)
        description = NSLocalizedString(@"Pages cannot be typeset on this Mac.", @"Find and Ask error description");
    else
        description = NSLocalizedString(@"The page could not be typeset.", @"Find and Ask error description");
    [userInfo setObject:description forKey:NSLocalizedDescriptionKey];
    if ([reason length] > 0)
        [userInfo setObject:reason forKey:NSLocalizedFailureReasonErrorKey];
    if (underlyingError)
        [userInfo setObject:underlyingError forKey:NSUnderlyingErrorKey];
    return [NSError errorWithDomain:SKAskPageTypesetterErrorDomain code:code userInfo:userInfo];
}

- (void)startWithRootURL:(NSURL *)rootURL finished:(void (^)(void))finished {
    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    WKPreferences *preferences = [[WKPreferences alloc] init];
    __weak SKAskPageTypesetterJob *weakSelf = self;

    _finished = [finished copy];
    _startTime = [NSDate timeIntervalSinceReferenceDate];

    [preferences setJavaScriptCanOpenWindowsAutomatically:NO];
    [configuration setPreferences:preferences];
    [configuration setWebsiteDataStore:[WKWebsiteDataStore nonPersistentDataStore]];
    [configuration setMediaTypesRequiringUserActionForPlayback:WKAudiovisualMediaTypeAll];
    [configuration setURLSchemeHandler:[[SKAskPageKitSchemeHandler alloc] initWithRootURL:rootURL] forURLScheme:SKAskPageKitScheme];

    _webView = [[WKWebView alloc] initWithFrame:NSMakeRect(0.0, 0.0, SKAskPageWidth, SKAskPageMaximumHeight) configuration:configuration];
    [_webView setNavigationDelegate:self];
    [_webView setAllowsLinkPreview:NO];
    [_webView setAllowsBackForwardNavigationGestures:NO];
    [_webView setAllowsMagnification:NO];
    // A document, like the PDF beside it: never dark.
    [_webView setAppearance:[NSAppearance appearanceNamed:NSAppearanceNameAqua]];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(SKAskPageTimeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf finishWithPDFData:nil error:[SKAskPageTypesetterJob errorWithCode:SKAskPageTypesetterErrorTimedOut reason:nil underlyingError:nil]];
    });

    _phase = SKAskPageJobPhaseLoading;
    if ([_webView loadRequest:[NSURLRequest requestWithURL:[[self class] entryURL]]] == nil)
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"The page could not be loaded." underlyingError:nil]];
}

- (void)finishWithPDFData:(NSData *)PDFData error:(NSError *)error {
    SKAskPageTypesetterHandler handler = _handler;
    NSArray<NSDictionary<NSString *, id> *> *figureReport = _figureReport ?: @[];
    NSArray<NSDictionary<NSString *, NSNumber *> *> *pageLinks = PDFData ? (_pageLinks ?: @[]) : @[];
    void (^finished)(void) = _finished;
    WKWebView *webView = _webView;
    if (_phase == SKAskPageJobPhaseDone)
        return;
    _phase = SKAskPageJobPhaseDone;
    _handler = nil;
    _finished = nil;
    _webView = nil;
    [webView setNavigationDelegate:nil];
    [webView stopLoading];

    if (PDFData)
        NSLog(@"SKAskPageTypesetter: typeset \"%@\": %lu bytes in %.2f s, %lu figure(s), %lu fell back", _title, (unsigned long)[PDFData length], [NSDate timeIntervalSinceReferenceDate] - _startTime,
              (unsigned long)[figureReport count], (unsigned long)[[figureReport indexesOfObjectsPassingTest:^BOOL(NSDictionary<NSString *, id> *entry, NSUInteger idx, BOOL *stop) { return [[entry objectForKey:@"ok"] boolValue] == NO; }] count]);
    else
        NSLog(@"SKAskPageTypesetter: could not typeset \"%@\" (%ld): %@", _title, (long)[error code], [error localizedFailureReason] ?: [error localizedDescription]);

    // The caller may queue the next page from its handler; let this call
    // unwind first.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (handler)
            handler(PDFData, figureReport, pageLinks, PDFData ? nil : error);
        if (finished)
            finished();
    });
}

#pragma mark Steps

// The blocks hold the web view weakly: WebKit keeps a pending completion
// block for as long as the web view lives, so a strong reference would keep
// a timed-out web view (and its web content process) alive for good.
- (void)render {
    __weak SKAskPageTypesetterJob *weakSelf = self;
    __weak WKWebView *weakWebView = _webView;
    _phase = SKAskPageJobPhaseRendering;
    [_webView callAsyncJavaScript:@"return await window.SKPageKit.render(title, content, options);"
                        arguments:@{@"title": _title, @"content": _content, @"options": @{@"pageLabels": _pageLabels ?: @[]}}
                          inFrame:nil
                   inContentWorld:[WKContentWorld pageWorld]
                completionHandler:^(id result, NSError *renderError) {
        [weakSelf didRenderWithResult:result error:renderError webView:weakWebView];
    }];
}

// PageKit's {links: [{page, x, y, w, h}]}: rectangles in CSS px from the
// top left of the page, one per line box of a page reference. Checked and
// bounded like the figure report: an integral page index into the labels,
// finite numbers, a rectangle of a sane size inside the 612 pt wide page.
+ (NSArray<NSDictionary<NSString *, NSNumber *> *> *)pageLinksFromResult:(id)result pageCount:(NSUInteger)pageCount {
    id links = [result isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)result objectForKey:@"links"] : nil;
    NSMutableArray<NSDictionary<NSString *, NSNumber *> *> *checked = [NSMutableArray array];
    if ([links isKindOfClass:[NSArray class]] == NO || pageCount == 0)
        return checked;
    for (id entry in (NSArray *)links) {
        NSNumber *values[5];
        NSArray<NSString *> *keys = @[@"page", @"x", @"y", @"w", @"h"];
        double page, x, y, w, h;
        BOOL valid = YES;
        if ([checked count] >= SKAskPageMaximumPageLinks)
            break;
        if ([entry isKindOfClass:[NSDictionary class]] == NO)
            continue;
        for (NSUInteger i = 0; i < 5; i++) {
            id value = [(NSDictionary *)entry objectForKey:[keys objectAtIndex:i]];
            if ([value isKindOfClass:[NSNumber class]] == NO || isfinite([(NSNumber *)value doubleValue]) == 0) {
                valid = NO;
                break;
            }
            values[i] = value;
        }
        if (valid == NO)
            continue;
        page = [values[0] doubleValue];
        x = [values[1] doubleValue];
        y = [values[2] doubleValue];
        w = [values[3] doubleValue];
        h = [values[4] doubleValue];
        if (page < 0.0 || page >= (double)pageCount || fabs(page - floor(page)) > 1e-9)
            continue;
        if (w < 0.5 || h < 0.5 || w > SKAskPageWidth || h > 200.0 || x < -1.0 || x + w > SKAskPageWidth + 1.0 || y < 0.0 || y > SKAskPageMaximumHeight)
            continue;
        [checked addObject:@{@"page": @((NSInteger)floor(page)), @"x": @(x), @"y": @(y), @"w": @(w), @"h": @(h)}];
    }
    return checked;
}

// PageKit's {figures: [{kind, ok, ms, note}]}, checked and bounded: it comes
// from the page, which ran hostile content.
+ (NSArray<NSDictionary<NSString *, id> *> *)figureReportFromResult:(id)result {
    id figures = [result isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)result objectForKey:@"figures"] : nil;
    NSMutableArray<NSDictionary<NSString *, id> *> *report = [NSMutableArray array];
    if ([figures isKindOfClass:[NSArray class]] == NO)
        return report;
    for (id entry in (NSArray *)figures) {
        id kind, ok, ms, note;
        double milliseconds;
        if ([report count] >= SKAskPageMaximumFigureReports)
            break;
        if ([entry isKindOfClass:[NSDictionary class]] == NO)
            continue;
        kind = [(NSDictionary *)entry objectForKey:@"kind"];
        ok = [(NSDictionary *)entry objectForKey:@"ok"];
        ms = [(NSDictionary *)entry objectForKey:@"ms"];
        note = [(NSDictionary *)entry objectForKey:@"note"];
        if ([kind isKindOfClass:[NSString class]] == NO || [(NSString *)kind length] == 0 || [(NSString *)kind length] > 20)
            continue;
        milliseconds = [ms isKindOfClass:[NSNumber class]] ? [(NSNumber *)ms doubleValue] : 0.0;
        if (isfinite(milliseconds) == 0 || milliseconds < 0.0)
            milliseconds = 0.0;
        if ([note isKindOfClass:[NSString class]] == NO)
            note = @"";
        if ([(NSString *)note length] > SKAskPageMaximumFigureNoteLength)
            note = [(NSString *)note substringToIndex:SKAskPageMaximumFigureNoteLength];
        [report addObject:@{@"kind": kind,
                            @"ok": @([ok isKindOfClass:[NSNumber class]] && [(NSNumber *)ok boolValue]),
                            @"ms": @(round(milliseconds)),
                            @"note": note}];
    }
    return report;
}

- (void)didRenderWithResult:(id)result error:(NSError *)renderError webView:(WKWebView *)webView {
    id heightValue = [result isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)result objectForKey:@"height"] : nil;
    double height;
    WKPDFConfiguration *configuration;
    __weak SKAskPageTypesetterJob *weakSelf = self;
    __weak WKWebView *weakWebView = webView;

    if (_phase != SKAskPageJobPhaseRendering || webView == nil || webView != _webView)
        return;
    _figureReport = [[self class] figureReportFromResult:result];
    _pageLinksCSS = [[self class] pageLinksFromResult:result pageCount:[_pageLabels count]];
    if (renderError || [heightValue isKindOfClass:[NSNumber class]] == NO) {
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"PageKit did not render the page." underlyingError:renderError]];
        return;
    }
    height = [(NSNumber *)heightValue doubleValue];
    if (isfinite(height) == 0)
        height = SKAskPageMinimumHeight;
    height = MIN((double)SKAskPageMaximumHeight, MAX((double)SKAskPageMinimumHeight, ceil(height)));
    _captureHeight = height;

    _phase = SKAskPageJobPhaseCapturing;
    configuration = [[WKPDFConfiguration alloc] init];
    [configuration setRect:CGRectMake(0.0, 0.0, SKAskPageWidth, (CGFloat)height)];
    [webView createPDFWithConfiguration:configuration completionHandler:^(NSData *pdfDocumentData, NSError *captureError) {
        [weakSelf didCapturePDFData:pdfDocumentData error:captureError webView:weakWebView];
    }];
}

// CSS px (origin at the page's top left, y down) to the PDF page's points
// (origin at the media box's bottom left, y up). The capture rect is
// (0, 0, 612, captureHeight) in CSS px and WebKit makes it one page of
// 612 x captureHeight points, 1 px = 1 pt, its top edge the top of the
// rect; the scale is taken from the media box anyway, so a PDF of another
// size still maps correctly. Rectangles below the captured height (a page
// clamped to 14,400 pt) are dropped, others clipped to the page.
+ (NSArray<NSDictionary<NSString *, NSNumber *> *> *)pageLinks:(NSArray<NSDictionary<NSString *, NSNumber *> *> *)cssLinks inMediaBox:(NSRect)bounds captureHeight:(double)captureHeight {
    NSMutableArray<NSDictionary<NSString *, NSNumber *> *> *links = [NSMutableArray array];
    double sx, sy;
    if (captureHeight < 1.0 || NSWidth(bounds) < 1.0 || NSHeight(bounds) < 1.0)
        return links;
    sx = NSWidth(bounds) / SKAskPageWidth;
    sy = NSHeight(bounds) / captureHeight;
    for (NSDictionary<NSString *, NSNumber *> *link in cssLinks) {
        double x = [[link objectForKey:@"x"] doubleValue], y = [[link objectForKey:@"y"] doubleValue];
        double w = [[link objectForKey:@"w"] doubleValue], h = [[link objectForKey:@"h"] doubleValue];
        double top = MAX(0.0, y), bottom = MIN(captureHeight, y + h);
        double left = MAX(0.0, x), right = MIN((double)SKAskPageWidth, x + w);
        if (bottom - top < 0.5 || right - left < 0.5)
            continue;
        [links addObject:@{@"page": [link objectForKey:@"page"],
                           @"x": @(NSMinX(bounds) + left * sx),
                           @"y": @(NSMaxY(bounds) - bottom * sy),
                           @"w": @((right - left) * sx),
                           @"h": @((bottom - top) * sy)}];
    }
    return links;
}

- (void)didCapturePDFData:(NSData *)PDFData error:(NSError *)captureError webView:(WKWebView *)webView {
    PDFDocument *document;
    PDFPage *page;
    NSRect bounds;
    if (_phase != SKAskPageJobPhaseCapturing || webView == nil || webView != _webView)
        return;
    if (captureError || [PDFData length] == 0) {
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"WebKit did not make a PDF." underlyingError:captureError]];
        return;
    }
    document = [[PDFDocument alloc] initWithData:PDFData];
    page = [document pageCount] > 0 ? [document pageAtIndex:0] : nil;
    if (page == nil) {
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"WebKit made a PDF that cannot be read." underlyingError:nil]];
        return;
    }
    // The title is never empty, so a page without any text is a blank capture
    // (the failure an off-screen web view would show), not a real page.
    if ([[[page string] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0 &&
        [[_title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0) {
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"WebKit made a blank PDF." underlyingError:nil]];
        return;
    }
    bounds = [page boundsForBox:kPDFDisplayBoxMediaBox];
    if (fabs(NSWidth(bounds) - SKAskPageWidth) > 1.0 || [document pageCount] != 1)
        NSLog(@"SKAskPageTypesetter: unexpected PDF shape: %lu page(s), first %.1f x %.1f pt", (unsigned long)[document pageCount], NSWidth(bounds), NSHeight(bounds));
    _pageLinks = [[self class] pageLinks:_pageLinksCSS inMediaBox:bounds captureHeight:_captureHeight];
    [self finishWithPDFData:PDFData error:nil];
}

#pragma mark WKNavigationDelegate

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = [[navigationAction request] URL];
    BOOL isEntry = [url scheme] != nil && [url host] != nil &&
                   [[url scheme] caseInsensitiveCompare:SKAskPageKitScheme] == NSOrderedSame &&
                   [[url host] caseInsensitiveCompare:SKAskPageKitHost] == NSOrderedSame &&
                   [[url path] isEqualToString:SKAskPageKitEntryPath] && [url query] == nil && [url fragment] == nil;
    // Exactly one navigation is ever allowed: our own load of page.html.
    if (webView == _webView && _phase == SKAskPageJobPhaseLoading && _allowedEntryNavigation == NO && isEntry && [[navigationAction targetFrame] isMainFrame]) {
        _allowedEntryNavigation = YES;
        decisionHandler(WKNavigationActionPolicyAllow);
    } else {
        decisionHandler(WKNavigationActionPolicyCancel);
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    if (webView == _webView && _phase == SKAskPageJobPhaseLoading)
        [self render];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)navigationError {
    if (webView == _webView && _phase == SKAskPageJobPhaseLoading)
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"PageKit did not load." underlyingError:navigationError]];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)navigationError {
    if (webView == _webView && _phase == SKAskPageJobPhaseLoading)
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"PageKit did not load." underlyingError:navigationError]];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (webView == _webView)
        [self finishWithPDFData:nil error:[[self class] errorWithCode:SKAskPageTypesetterErrorFailed reason:@"The web content process stopped." underlyingError:nil]];
}

@end

#pragma mark - Queue

// Main thread only. One web view at a time: pages are few, and a queue keeps
// a burst of four pages from starting four web content processes at once.
static NSMutableArray *SKAskPageTypesetterQueue = nil;
static id SKAskPageTypesetterCurrentJob = nil;

@implementation SKAskPageTypesetter

+ (NSURL *)pageKitURL {
    static NSURL *pageKitURL = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURL *url = [[[NSBundle mainBundle] resourceURL] URLByAppendingPathComponent:SKAskPageKitFolderName isDirectory:YES];
        NSFileManager *fileManager = [NSFileManager defaultManager];
        BOOL complete = url != nil;
        // what every page loads; figure libraries load only when a page needs them, and fall back if missing
        for (NSString *file in @[@"page.html", @"page.css", @"page.js", @"polyfills.js", @"figures/registry.js", @"vendor/katex/katex.min.js", @"vendor/katex/katex.min.css", @"vendor/marked/marked.umd.js", @"vendor/dompurify/purify.min.js"]) {
            if (complete && [fileManager isReadableFileAtPath:[[url path] stringByAppendingPathComponent:file]] == NO)
                complete = NO;
        }
        if (complete)
            pageKitURL = url;
        else
            NSLog(@"SKAskPageTypesetter: the PageKit folder is missing from the app's resources");
    });
    return pageKitURL;
}

+ (BOOL)isAvailable {
    if (@available(macOS 11.0, *)) {
        // -setURLSchemeHandler:forURLScheme: throws for a scheme WebKit handles itself.
        if ([WKWebView handlesURLScheme:SKAskPageKitScheme])
            return NO;
        return [self pageKitURL] != nil;
    }
    return NO;
}

+ (void)startNextJob {
    if (SKAskPageTypesetterCurrentJob != nil || [SKAskPageTypesetterQueue count] == 0)
        return;
    if (@available(macOS 11.0, *)) {
        SKAskPageTypesetterJob *job = [SKAskPageTypesetterQueue firstObject];
        [SKAskPageTypesetterQueue removeObjectAtIndex:0];
        SKAskPageTypesetterCurrentJob = job;
        [job startWithRootURL:[self pageKitURL] finished:^{
            if (SKAskPageTypesetterCurrentJob == job)
                SKAskPageTypesetterCurrentJob = nil;
            [SKAskPageTypesetter startNextJob];
        }];
    }
}

+ (void)typesetTitle:(NSString *)title content:(NSString *)content completionHandler:(void (^)(NSData *PDFData, NSError *error))handler {
    if (handler == nil)
        return;
    [self typesetTitle:title content:content figureReportHandler:^(NSData *PDFData, NSArray<NSDictionary<NSString *, id> *> *figureReport, NSError *error) {
        handler(PDFData, error);
    }];
}

+ (void)typesetTitle:(NSString *)title content:(NSString *)content figureReportHandler:(void (^)(NSData *PDFData, NSArray<NSDictionary<NSString *, id> *> *figureReport, NSError *error))handler {
    if (handler == nil)
        return;
    [self typesetTitle:title content:content pageLabels:nil resultHandler:^(NSData *PDFData, NSArray<NSDictionary<NSString *, id> *> *figureReport, NSArray<NSDictionary<NSString *, NSNumber *> *> *pageLinks, NSError *error) {
        handler(PDFData, figureReport, error);
    }];
}

+ (void)typesetTitle:(NSString *)title content:(NSString *)content pageLabels:(NSArray<NSString *> *)pageLabels resultHandler:(SKAskPageTypesetterResultHandler)handler {
    if ([NSThread isMainThread] == NO) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [SKAskPageTypesetter typesetTitle:title content:content pageLabels:pageLabels resultHandler:handler];
        });
        return;
    }
    if (handler == nil)
        return;
    if ([self isAvailable] == NO) {
        NSError *unavailableError = [NSError errorWithDomain:SKAskPageTypesetterErrorDomain code:SKAskPageTypesetterErrorUnavailable userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"Pages cannot be typeset on this Mac.", @"Find and Ask error description")}];
        dispatch_async(dispatch_get_main_queue(), ^{
            handler(nil, @[], @[], unavailableError);
        });
        return;
    }
    if (@available(macOS 11.0, *)) {
        if (SKAskPageTypesetterQueue == nil)
            SKAskPageTypesetterQueue = [[NSMutableArray alloc] init];
        [SKAskPageTypesetterQueue addObject:[[SKAskPageTypesetterJob alloc] initWithTitle:title content:content pageLabels:pageLabels ?: @[] handler:handler]];
        [self startNextJob];
    }
}

@end
