//
//  SKAskDocumentIndexer.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskDocumentIndexer.h"
#import "SKAskDocumentIndex.h"
#import <Quartz/Quartz.h>
#import "PDFPage_SKExtensions.h"
#import "PDFOutline_SKExtensions.h"
#import "SKAskDocumentIndex_Private.h"
#import "SKAskDocumentMap.h"

// The outline is read whole into the map; a pathological one is cut here.
static const NSUInteger SKAskMaximumOutlineNodes = 3000;
static const NSUInteger SKAskMaximumOutlineDepth = 12;

// Share of the overall progress for reading page text on the main thread;
// the rest is building the index (mostly embeddings) in the background.
static const double SKAskTextExtractionShare = 0.2;
// Longest stretch the main thread spends reading page text before it lets
// the run loop handle events again.
static const NSTimeInterval SKAskTextExtractionTimeSlice = 0.012;
static const int64_t SKAskIndexingProgressUnits = 1000;

@interface SKAskDocumentIndexingJob : NSObject
- (instancetype)initWithDocument:(PDFDocument *)document progress:(void (^)(double))progressHandler completion:(void (^)(SKAskDocumentIndex *, NSError *))completionHandler;
@property (nonatomic, readonly, strong) NSProgress *progress;
- (void)scheduleNextBatch;
@end

@implementation SKAskDocumentIndexingJob {
    PDFDocument *_document;
    NSUInteger _pageCount;
    NSUInteger _nextPage;
    NSMutableArray<NSString *> *_pageStrings;
    NSMutableArray<NSString *> *_pageLabels;
    void (^_progressHandler)(double);
    void (^_completionHandler)(SKAskDocumentIndex *, NSError *);
    NSProgress *_progress;
    double _reportedFraction;
    BOOL _finished;
}

@synthesize progress = _progress;

- (instancetype)initWithDocument:(PDFDocument *)document progress:(void (^)(double))progressHandler completion:(void (^)(SKAskDocumentIndex *, NSError *))completionHandler {
    self = [super init];
    if (self) {
        _document = document;
        _pageCount = [document pageCount];
        _pageStrings = [[NSMutableArray alloc] initWithCapacity:_pageCount];
        _pageLabels = [[NSMutableArray alloc] initWithCapacity:_pageCount];
        _progressHandler = [progressHandler copy];
        _completionHandler = [completionHandler copy];
        _progress = [NSProgress discreteProgressWithTotalUnitCount:SKAskIndexingProgressUnits];
        [_progress setCancellable:YES];
        [_progress setPausable:NO];
    }
    return self;
}

// main thread only
- (void)reportFraction:(double)fraction {
    if (_finished || fraction <= _reportedFraction)
        return;
    if (fraction > 1.0)
        fraction = 1.0;
    _reportedFraction = fraction;
    [_progress setCompletedUnitCount:(int64_t)(fraction * SKAskIndexingProgressUnits)];
    if (_progressHandler)
        _progressHandler(fraction);
}

// main thread only
- (void)finishWithIndex:(SKAskDocumentIndex *)index error:(NSError *)error {
    void (^completionHandler)(SKAskDocumentIndex *, NSError *) = _completionHandler;
    if (_finished)
        return;
    if (index)
        [self reportFraction:1.0];
    _finished = YES;
    _completionHandler = nil;
    _progressHandler = nil;
    _document = nil;
    if (completionHandler)
        completionHandler(index, error);
}

- (NSError *)cancellationError {
    return [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError userInfo:nil];
}

- (void)scheduleNextBatch {
    // a run loop timer rather than the main queue, so events are handled
    // between batches, also while a menu or a drag is tracking
    [self performSelector:@selector(extractNextBatch) withObject:nil afterDelay:0.0 inModes:[NSArray arrayWithObject:NSRunLoopCommonModes]];
}

// Reads page text on the main thread (PDFKit is not reliably thread safe),
// a time slice at a time so a long document does not block the UI.
- (void)extractNextBatch {
    NSDate *start = [NSDate date];
    NSUInteger pageCount;
    if (_finished)
        return;
    if ([_progress isCancelled]) {
        [self finishWithIndex:nil error:[self cancellationError]];
        return;
    }
    // the document may have lost pages since we started
    pageCount = MIN(_pageCount, [_document pageCount]);
    while (_nextPage < pageCount) {
        @autoreleasepool {
            PDFPage *page = [_document pageAtIndex:_nextPage];
            NSString *string = [[page string] copy];
            NSString *label = [page displayLabel];
            [_pageStrings addObject:string ?: @""];
            [_pageLabels addObject:label ?: [NSString stringWithFormat:@"%lu", (unsigned long)(_nextPage + 1)]];
        }
        _nextPage++;
        if (-[start timeIntervalSinceNow] >= SKAskTextExtractionTimeSlice)
            break;
    }
    if (pageCount > 0)
        [self reportFraction:SKAskTextExtractionShare * _nextPage / pageCount];
    if (_nextPage < pageCount)
        [self scheduleNextBatch];
    else
        [self buildIndex];
}

// The document's outline as plain dictionaries (title, zero-based page,
// children) for SKAskDocumentMap: read on the main thread, like the page
// text, using Skim's PDFOutline additions (-page follows a GoTo action too,
// -cleanedLabel is the title without line breaks).
- (NSArray *)outlineNodesOfChildren:(PDFOutline *)parent depth:(NSUInteger)depth count:(NSUInteger *)count {
    NSMutableArray *nodes = [NSMutableArray array];
    NSUInteger i, n = [parent numberOfChildren];
    for (i = 0; i < n && *count < SKAskMaximumOutlineNodes; i++) {
        PDFOutline *child = [parent childAtIndex:i];
        if (child == nil)
            continue;
        (*count)++;
        NSMutableDictionary *node = [NSMutableDictionary dictionary];
        NSString *title = [child cleanedLabel] ?: [child label];
        [node setObject:title ?: @"" forKey:@"title"];
        PDFPage *page = [child page];
        if (page && [page document] == _document) {
            NSUInteger pageIndex = [_document indexForPage:page];
            if (pageIndex != NSNotFound)
                [node setObject:[NSNumber numberWithUnsignedInteger:pageIndex] forKey:@"page"];
        }
        if (depth < SKAskMaximumOutlineDepth && [child numberOfChildren] > 0)
            [node setObject:[self outlineNodesOfChildren:child depth:depth + 1 count:count] forKey:@"children"];
        [nodes addObject:node];
    }
    return nodes;
}

- (void)buildIndex {
    NSUInteger outlineCount = 0;
    PDFOutline *outlineRoot = [_document outlineRoot];
    NSArray *outline = outlineRoot ? [self outlineNodesOfChildren:outlineRoot depth:1 count:&outlineCount] : nil;
    NSArray *pageStrings = [_pageStrings copy];
    NSArray *pageLabels = [_pageLabels copy];
    NSProgress *progress = _progress;
    _pageStrings = nil;
    _pageLabels = nil;
    _document = nil;
    // The blocks retain the job until the index is built; the job does not
    // retain them, so there is no cycle.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block double sentFraction = 0.0;
        SKAskDocumentIndex *index = [[SKAskDocumentIndex alloc] initWithPageStrings:pageStrings pageLabels:pageLabels progress:^(double fraction){
            if (fraction - sentFraction >= 0.01 || (fraction >= 1.0 && sentFraction < 1.0)) {
                double overall = SKAskTextExtractionShare + (1.0 - SKAskTextExtractionShare) * fraction;
                sentFraction = fraction;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self reportFraction:overall];
                });
            }
        } shouldCancel:^BOOL{
            return [progress isCancelled];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (index == nil || [progress isCancelled])
                [self finishWithIndex:nil error:[self cancellationError]];
            else {
                [index setDocumentMap:[[SKAskDocumentMap alloc] initWithPageCount:[pageStrings count] pageLabels:pageLabels outline:outline]];
                [self finishWithIndex:index error:nil];
            }
        });
    });
}

@end

#pragma mark -

@implementation SKAskDocumentIndexer

+ (NSProgress *)buildIndexForPDFDocument:(PDFDocument *)document progress:(void (^)(double))progress completion:(void (^)(SKAskDocumentIndex *, NSError *))completion {
    SKAskDocumentIndexingJob *job = [[SKAskDocumentIndexingJob alloc] initWithDocument:document progress:progress completion:completion];
    // start on the next run loop turn, so the caller has the NSProgress before
    // any callback; the scheduled selector keeps the job alive
    [job scheduleNextBatch];
    return [job progress];
}

@end
