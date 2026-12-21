//
//  SKAskSession.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskSession.h"
#import <Quartz/Quartz.h>
#include <stdlib.h>
#import "SKAskAnswer.h"
#import "SKAskChunk.h"
#import "SKAskDocumentIndex.h"
#import "SKAskDocumentIndex_Private.h"
#import "SKAskDocumentIndexer.h"
#import "SKAskSettings.h"
#import "SKAskErrors.h"
#import "SKAskRequestBuilder.h"
#import "SKAskRetryPolicy.h"
#import "SKAskStreamAccumulator.h"
#import "SKAskClaudeClient.h"
#import "SKAskPageImagePolicy.h"
#import "SKAskPageRenderer.h"
#import "SKAskPageSectionSplitter.h"
#import "SKAskPageTypesetter.h"
#import "SKAskWorkPage.h"

NSNotificationName const SKAskSessionWorkPagesDidChangeNotification = @"SKAskSessionWorkPagesDidChangeNotification";
NSString * const SKAskSessionWorkPageKey = @"SKAskSessionWorkPage";

// Page images of one request, raw JPEG bytes (about 1.33 times that in the
// base64 body). Six 1400-pixel pages are normally 1 to 3 MB; this only stops
// pathological pages from pushing the request towards the API's size limit.
static const NSUInteger SKAskMaximumPageImageBytes = 12 * 1024 * 1024;

// SKAskErrorDomain is defined in SKAskErrors.m (a pure Foundation file) so
// that the command-line tests can link it.
//
// How the state machine stays consistent:
//
// - Every question gets a generation number (_generation). -ask:, -cancel,
//   -resetConversation, -setPDFDocument:, a failure and a finish all bump it
//   through -cancelQuestion. Every asynchronous step (retrieval, network
//   events, completion, a scheduled retry, a deferred error) carries the
//   generation it belongs to and does nothing when it is no longer current,
//   so a superseded or cancelled question never reaches the delegate.
// - Indexing has its own generation (_documentGeneration), bumped when the
//   document changes or the index is invalidated; an older indexing run's
//   callbacks are dropped. Indexing is not tied to a question: cancelling a
//   question lets it finish, since the work is kept.
// - Every delegate call can re-enter the session (the delegate may ask,
//   cancel or change the document from any callback). After each one the
//   code re-checks the generation before doing anything more.
// - An index without text is reported and then forgotten, so a document
//   that was locked or still loading is read again next time.

static void SKAskSessionLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

// Logged only in the self-test (launch argument -SKAskTestEndpoint) or with
// the user default SKAskDebugLog set. Never logs the key or document text.
static void SKAskSessionLog(NSString *format, ...) {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enabled = [SKAskSettings isUsingTestEndpoint] || [[NSUserDefaults standardUserDefaults] boolForKey:@"SKAskDebugLog"];
    });
    if (enabled == NO)
        return;
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    NSLog(@"SKAskSession: %@", message);
}

static NSString *SKAskStateName(SKAskSessionState state) {
    switch (state) {
        case SKAskSessionStateIdle: return @"Idle";
        case SKAskSessionStateIndexing: return @"Indexing";
        case SKAskSessionStateRetrieving: return @"Retrieving";
        case SKAskSessionStateWaiting: return @"Waiting";
        case SKAskSessionStateStreaming: return @"Streaming";
    }
    return @"?";
}

static NSString *SKAskErrorSummary(NSError *error) {
    NSDictionary *info = [error userInfo];
    NSError *underlying = [info objectForKey:NSUnderlyingErrorKey];
    return [NSString stringWithFormat:@"%@ %ld type=%@ status=%@ code=%@ retry-after=%@ request=%@ underlying=%@ %ld",
            [error domain], (long)[error code],
            [info objectForKey:SKAskAPIErrorTypeErrorKey], [info objectForKey:SKAskHTTPStatusErrorKey],
            [info objectForKey:SKAskAPIErrorCodeErrorKey], [info objectForKey:SKAskRetryAfterErrorKey],
            [info objectForKey:SKAskRequestIDErrorKey],
            [underlying domain], (long)[underlying code]];
}

@interface SKAskSession ()
@property (nonatomic, readwrite) SKAskSessionState state;
@end

@implementation SKAskSession {
    PDFDocument *_document;
    SKAskDocumentIndex *_index;      // only ever an index with text
    NSProgress *_indexProgress;      // non-nil while the index is being built
    NSUInteger _documentGeneration;  // bumped when the document changes or the index is invalidated

    NSUInteger _generation;          // bumped for every question, cancel, failure and finish
    BOOL _waitingForIndex;           // the current question waits for indexing
    NSString *_currentQuestion;
    NSUInteger _questionPageIndex;   // currentPageIndex when the question was asked
    NSData *_requestBody;            // kept for retries
    NSArray<SKAskChunk *> *_documentChunks;
    NSUInteger _retryCount;
    BOOL _deliveredUpdate;           // the delegate has seen part of this answer
    NSArray<NSNumber *> *_imagePageIndexes; // page images sent with this question (kept for retries)
    NSArray<NSString *> *_imagePageLabels;
    BOOL _workPagesEnabled;          // this question's request lets Claude make pages
    NSMutableArray<SKAskWorkPage *> *_answerWorkPages; // pages of the question in flight
    BOOL _makingWorkPage;

    NSMutableArray<SKAskWorkPage *> *_workPages;      // the whole conversation's
    NSUInteger _workPageCount;                         // numbers pages, 1-based
    SKAskClaudeClient *_client;
    SKAskStreamAccumulator *_accumulator;

    NSMutableArray<SKAskAnswer *> *_answers;
    SKAskSessionState _state;
    NSUInteger _currentPageIndex;
}

@synthesize delegate = _delegate, state = _state, currentPageIndex = _currentPageIndex, makingWorkPage = _makingWorkPage;

- (instancetype)initWithPDFDocument:(PDFDocument *)document {
    self = [super init];
    if (self) {
        _document = document;
        _answers = [[NSMutableArray alloc] init];
        _workPages = [[NSMutableArray alloc] init];
        _answerWorkPages = [[NSMutableArray alloc] init];
        _state = SKAskSessionStateIdle;
        _currentPageIndex = NSNotFound;
        _questionPageIndex = NSNotFound;
    }
    return self;
}

- (void)dealloc {
    // No callbacks after this: every block holds the session weakly.
    [_client cancel];
    [_indexProgress cancel];
}

#pragma mark Accessors

- (PDFDocument *)PDFDocument {
    return _document;
}

- (void)setPDFDocument:(PDFDocument *)document {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    if (document == _document)
        return;
    [self cancelQuestion];
    [self dropIndex];
    [_answers removeAllObjects];
    _document = document;
    _currentPageIndex = NSNotFound;
    [self removeAllWorkPages];
    [self setState:SKAskSessionStateIdle];
}

- (void)replacePDFDocumentKeepingConversation:(PDFDocument *)document {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    if (document == _document)
        return;
    [self cancelQuestion];
    [self dropIndex]; // bumps the document generation: the old object's indexing callbacks are dropped
    _document = document;
    _currentPageIndex = NSNotFound;
    SKAskSessionLog(@"document replaced, keeping %lu answers", (unsigned long)[_answers count]);
    [self setState:SKAskSessionStateIdle];
}

- (NSArray<SKAskAnswer *> *)answers {
    return [_answers copy];
}

- (NSArray<SKAskWorkPage *> *)workPages {
    return [_workPages copy];
}

- (BOOL)isIndexing {
    return _indexProgress != nil;
}

- (void)setState:(SKAskSessionState)state {
    if (_state == state)
        return;
    SKAskSessionLog(@"state %@ -> %@", SKAskStateName(_state), SKAskStateName(state));
    _state = state;
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSessionDidChangeState:)])
        [delegate askSessionDidChangeState:self];
}

#pragma mark Public

- (void)prepare {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    [self startIndexingIfNeeded];
}

- (void)invalidateIndex {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    [self dropIndex];
    if (_waitingForIndex) {
        // the question in flight waits for the new index
        if ([_document isLocked])
            [self failLaterWithError:[SKAskErrors lockedDocumentError] generation:_generation];
        else
            [self startIndexingIfNeeded];
    }
}

- (void)ask:(NSString *)question {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    NSString *trimmed = [question stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed length] == 0)
        return;

    [self cancelQuestion];
    NSUInteger generation = _generation;
    _currentQuestion = [trimmed copy];
    _questionPageIndex = _currentPageIndex;
    SKAskSessionLog(@"ask (generation %lu, %lu characters, page %ld)", (unsigned long)generation, (unsigned long)[trimmed length], _questionPageIndex == NSNotFound ? -1L : (long)_questionPageIndex);

    NSError *error = nil;
    if ([SKAskSettings hasAPIKey] == NO)
        error = [SKAskErrors missingAPIKeyError];
    else if (_document == nil)
        error = [SKAskErrors noTextError];
    else if ([_document isLocked])
        error = [SKAskErrors lockedDocumentError];
    if (error) {
        [self setState:SKAskSessionStateIdle];
        if (generation != _generation)
            return;
        [self failLaterWithError:error generation:generation];
        // Read the document while the user looks for a key.
        [self startIndexingIfNeeded];
        return;
    }

    if (_index) {
        [self retrieveForGeneration:generation];
    } else {
        _waitingForIndex = YES;
        [self setState:SKAskSessionStateIndexing];
        if (generation != _generation)
            return;
        [self startIndexingIfNeeded];
    }
}

- (void)cancel {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    [self cancelQuestion];
    [self setState:SKAskSessionStateIdle];
}

- (void)resetConversation {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    [self cancelQuestion];
    [_answers removeAllObjects];
    [self removeAllWorkPages];
    [self setState:SKAskSessionStateIdle];
}

#pragma mark Question lifecycle

// Stops the question in flight without telling the delegate anything and
// without touching the state; callers set the state. A scheduled retry or a
// deferred error dies with the generation.
- (void)cancelQuestion {
    _generation++;
    _waitingForIndex = NO;
    _currentQuestion = nil;
    _questionPageIndex = NSNotFound;
    _requestBody = nil;
    _documentChunks = nil;
    _retryCount = 0;
    _deliveredUpdate = NO;
    _imagePageIndexes = nil;
    _imagePageLabels = nil;
    _workPagesEnabled = NO;
    [_answerWorkPages removeAllObjects];
    // callers set the state and so tell the delegate
    _makingWorkPage = NO;
    [_client cancel];
    _client = nil;
    _accumulator = nil;
}

- (void)failWithError:(NSError *)error generation:(NSUInteger)generation {
    if (generation != _generation)
        return;
    SKAskSessionLog(@"fail: %@", SKAskErrorSummary(error));
    [self cancelQuestion];
    NSUInteger after = _generation;
    [self setState:SKAskSessionStateIdle];
    if (after != _generation)
        return; // the delegate asked again from the state change
    if ([error code] == SKAskErrorCancelled && [[error domain] isEqualToString:SKAskErrorDomain])
        return;
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didFailWithError:)])
        [delegate askSession:self didFailWithError:error];
}

- (void)failLaterWithError:(NSError *)error generation:(NSUInteger)generation {
    __weak SKAskSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf failWithError:error generation:generation];
    });
}

#pragma mark Indexing

- (void)dropIndex {
    [_indexProgress cancel];
    _indexProgress = nil;
    _index = nil;
    _documentGeneration++;
}

- (void)startIndexingIfNeeded {
    if (_document == nil || _index != nil || _indexProgress != nil || [_document isLocked])
        return;

    __weak SKAskSession *weakSelf = self;
    NSUInteger documentGeneration = _documentGeneration;
    // The indexer promises main-thread callbacks on a later run loop turn,
    // but should it ever call `completion` before returning, the returned
    // progress must not be kept as "indexing in flight".
    __block BOOL completed = NO;
    SKAskSessionLog(@"indexing starts (%lu pages)", (unsigned long)[_document pageCount]);
    NSProgress *progress = [SKAskDocumentIndexer buildIndexForPDFDocument:_document progress:^(double fraction) {
        [weakSelf indexingProgress:fraction documentGeneration:documentGeneration];
    } completion:^(SKAskDocumentIndex *index, NSError *error) {
        completed = YES;
        [weakSelf indexingFinishedWithIndex:index error:error documentGeneration:documentGeneration];
    }];
    if (completed == NO && documentGeneration == _documentGeneration)
        _indexProgress = progress;
}

- (void)indexingProgress:(double)fraction documentGeneration:(NSUInteger)documentGeneration {
    if (documentGeneration != _documentGeneration)
        return;
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didUpdateIndexingProgress:)])
        [delegate askSession:self didUpdateIndexingProgress:fraction];
}

- (void)indexingFinishedWithIndex:(SKAskDocumentIndex *)index error:(NSError *)error documentGeneration:(NSUInteger)documentGeneration {
    if (documentGeneration != _documentGeneration)
        return;
    _indexProgress = nil;

    NSError *indexError = nil;
    if (index == nil)
        indexError = [SKAskErrors unreadableDocumentErrorWithUnderlyingError:error];
    else if ([index hasText] == NO)
        indexError = [_document isLocked] ? [SKAskErrors lockedDocumentError] : [SKAskErrors noTextError];
    // An index without text is not kept: the document may have been locked
    // or still loading, so it is read again next time.
    _index = indexError ? nil : index;
    SKAskSessionLog(@"indexing finished: %@%@", index, indexError ? [@" error " stringByAppendingString:SKAskErrorSummary(indexError)] : @"");

    NSUInteger generation = _generation;
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didFinishIndexingWithError:)])
        [delegate askSession:self didFinishIndexingWithError:indexError];
    if (documentGeneration != _documentGeneration || generation != _generation || _waitingForIndex == NO)
        return; // nothing waits, or the delegate changed things

    _waitingForIndex = NO;
    if (indexError)
        [self failWithError:indexError generation:generation];
    else
        [self retrieveForGeneration:generation];
}

#pragma mark Retrieval

- (void)retrieveForGeneration:(NSUInteger)generation {
    if (generation != _generation)
        return;
    SKAskDocumentIndex *index = _index;
    if (index == nil) {
        [self failWithError:[SKAskErrors noTextError] generation:generation];
        return;
    }

    [self setState:SKAskSessionStateRetrieving];
    if (generation != _generation)
        return;

    NSString *question = _currentQuestion;
    NSString *previousQuestion = [[_answers lastObject] question];
    NSString *query = [SKAskRequestBuilder retrievalQueryForQuestion:question previousQuestion:previousQuestion];
    NSUInteger budget = [SKAskSettings contextTokenBudget];
    NSUInteger page = _questionPageIndex < [index pageCount] ? _questionPageIndex : NSNotFound;
    SKAskRetrievalFocus focus;
    switch ([SKAskRequestBuilder scopeForQuestion:question]) {
        case SKAskQuestionScopeCurrentPage: focus = SKAskRetrievalFocusCurrentPage; break;
        case SKAskQuestionScopeWholeDocument: focus = SKAskRetrievalFocusWholeDocument; break;
        default: focus = SKAskRetrievalFocusGeneral; break;
    }
    NSString *pageLabel = page != NSNotFound ? [index labelForPageIndex:page] : nil;

    __weak SKAskSession *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<SKAskRetrievedChunk *> *retrieved = [index retrieveChunksForQuery:query tokenBudget:budget currentPageIndex:page focus:focus];
        NSMutableArray<SKAskChunk *> *chunks = [NSMutableArray arrayWithCapacity:[retrieved count]];
        for (SKAskRetrievedChunk *item in retrieved)
            [chunks addObject:[item chunk]];
        // Nothing matched ("what is this about?", a question of stopwords):
        // send the opening of the document (title, abstract, contents)
        // rather than no passages at all.
        NSArray<NSNumber *> *rankedPages = [SKAskPageImagePolicy rankedPageIndexesForRetrievedChunks:retrieved];
        NSArray<NSNumber *> *keywordPages = [SKAskPageImagePolicy keywordPageIndexesForRetrievedChunks:retrieved];
        NSUInteger topHitPage = [SKAskPageImagePolicy topHitPageIndexForRetrievedChunks:retrieved];
        if ([chunks count] == 0) {
            [chunks addObjectsFromArray:[index leadingChunksWithinTokenBudget:budget]];
            NSMutableArray *leadingPages = [NSMutableArray array];
            for (SKAskChunk *chunk in chunks) {
                NSNumber *chunkPage = [NSNumber numberWithUnsignedInteger:[chunk pageIndex]];
                if ([leadingPages containsObject:chunkPage] == NO)
                    [leadingPages addObject:chunkPage];
            }
            rankedPages = leadingPages;
            keywordPages = @[];
            topHitPage = NSNotFound;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf sendQuestion:question chunks:chunks rankedPages:rankedPages keywordPages:keywordPages topHitPage:topHitPage index:index readerPage:page readerPageLabel:pageLabel focus:focus generation:generation];
        });
    });
}

#pragma mark Asking

- (void)sendQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks rankedPages:(NSArray<NSNumber *> *)rankedPages keywordPages:(NSArray<NSNumber *> *)keywordPages topHitPage:(NSUInteger)topHitPage index:(SKAskDocumentIndex *)index readerPage:(NSUInteger)readerPage readerPageLabel:(NSString *)pageLabel focus:(SKAskRetrievalFocus)focus generation:(NSUInteger)generation {
    if (generation != _generation)
        return;

    // Retrieval returns document order; keep it, the order of the documents
    // is the order of document_index in citations.
    NSArray<SKAskChunk *> *documentChunks = [SKAskRequestBuilder documentChunksForChunks:chunks];
    SKAskSessionLog(@"retrieved %lu passages (focus %ld, reader page %@, style %ld)",
                    (unsigned long)[documentChunks count], (long)focus, pageLabel ?: @"-",
                    (long)[SKAskRequestBuilder answerStyleForQuestion:question]);

    // Page images: decided now, rendered on the main thread one page per
    // run loop turn (still in the Retrieving state), then sent. Images come
    // on top of the text budget; the passages are not reduced for them.
    SKAskPageImageSelection *selection = [SKAskPageImagePolicy selectionForQuestion:question
                                                                  rankedPageIndexes:rankedPages
                                                                 keywordPageIndexes:keywordPages
                                                                    topHitPageIndex:topHitPage
                                                                   currentPageIndex:readerPage
                                                                          pageCount:[index pageCount]
                                                                   textLengthOfPage:^NSUInteger(NSUInteger pageIndex) { return [index textLengthOfPageAtIndex:pageIndex]; }
                                                                               mode:[SKAskSettings pageImagesMode]];
    // zero-based page indexes only, so a log shows which part of the rule chose a page
    SKAskSessionLog(@"page image candidates: top hit %@, strong keyword pages [%@], best ranked [%@]",
                    topHitPage == NSNotFound ? @"-" : [NSString stringWithFormat:@"%lu", (unsigned long)topHitPage],
                    [keywordPages componentsJoinedByString:@","] ?: @"",
                    [[rankedPages subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)4, [rankedPages count]))] componentsJoinedByString:@","] ?: @"");
    NSMutableArray<SKAskPageImage *> *images = [NSMutableArray array];
    if ([[selection pageIndexes] count] == 0) {
        [self sendQuestion:question documentChunks:documentChunks readerPageLabel:pageLabel pageImages:images selection:selection generation:generation];
        return;
    }
    [self renderPageImageAtPosition:0 selection:selection index:index images:images bytes:0 question:question documentChunks:documentChunks readerPageLabel:pageLabel generation:generation];
}

- (void)renderPageImageAtPosition:(NSUInteger)position selection:(SKAskPageImageSelection *)selection index:(SKAskDocumentIndex *)index images:(NSMutableArray<SKAskPageImage *> *)images bytes:(NSUInteger)bytes question:(NSString *)question documentChunks:(NSArray<SKAskChunk *> *)documentChunks readerPageLabel:(NSString *)pageLabel generation:(NSUInteger)generation {
    __weak SKAskSession *weakSelf = self;
    // One page per turn of the main queue, so events are handled in between;
    // a cancel, a new question or a document change bumps the generation
    // and the next turn stops.
    dispatch_async(dispatch_get_main_queue(), ^{
        SKAskSession *strongSelf = weakSelf;
        if (strongSelf == nil || generation != strongSelf->_generation)
            return;
        NSArray<NSNumber *> *pages = [selection pageIndexes];
        if (position >= [pages count]) {
            [strongSelf sendQuestion:question documentChunks:documentChunks readerPageLabel:pageLabel pageImages:images selection:selection generation:generation];
            return;
        }
        NSUInteger pageIndex = [[pages objectAtIndex:position] unsignedIntegerValue];
        NSUInteger total = bytes;
        PDFDocument *document = strongSelf->_document;
        // the index was built from this document; a page count mismatch means it changed under us
        NSData *data = document && [document pageCount] == [index pageCount] ? [SKAskPageRenderer JPEGDataForPageAtIndex:pageIndex ofDocument:document] : nil;
        if ([data length] > 0 && total + [data length] <= SKAskMaximumPageImageBytes) {
            [images addObject:[[SKAskPageImage alloc] initWithPageIndex:pageIndex pageLabel:[index labelForPageIndex:pageIndex] ?: @"" JPEGData:data]];
            total += [data length];
        } else {
            // a page that fails to render (or would make the request too big) is skipped
            SKAskSessionLog(@"page image %lu skipped (%lu bytes)", (unsigned long)pageIndex, (unsigned long)[data length]);
        }
        [strongSelf renderPageImageAtPosition:position + 1 selection:selection index:index images:images bytes:total question:question documentChunks:documentChunks readerPageLabel:pageLabel generation:generation];
    });
}

- (void)sendQuestion:(NSString *)question documentChunks:(NSArray<SKAskChunk *> *)documentChunks readerPageLabel:(NSString *)pageLabel pageImages:(NSArray<SKAskPageImage *> *)images selection:(SKAskPageImageSelection *)selection generation:(NSUInteger)generation {
    if (generation != _generation)
        return;
    NSString *model = [SKAskSettings model];
    NSError *error = nil;
    SKAskWorkPagesMode workPagesMode = [SKAskSettings workPagesMode];
    BOOL typesetterAvailable = workPagesMode != SKAskWorkPagesModeOff && [SKAskPageTypesetter isAvailable];
    NSData *body = [SKAskRequestBuilder requestDataForQuestion:question chunks:documentChunks previousAnswers:_answers model:model readerPageLabel:pageLabel pageImages:images workPagesMode:workPagesMode typesetterAvailable:typesetterAvailable error:&error];
    if (body == nil) {
        [self failWithError:[SKAskErrors errorWithCode:SKAskErrorAPI
                                           description:NSLocalizedString(@"The question could not be sent.", @"Find and Ask error description")
                                            suggestion:nil
                                       underlyingError:error]
                 generation:generation];
        return;
    }
    NSMutableArray *indexes = [NSMutableArray array], *labels = [NSMutableArray array];
    NSUInteger imageBytes = 0;
    for (SKAskPageImage *image in images) {
        [indexes addObject:[NSNumber numberWithUnsignedInteger:[image pageIndex]]];
        [labels addObject:[image pageLabel]];
        imageBytes += [[image JPEGData] length];
    }
    // pages: zero-based indexes; labels: as shown to the user; never the image data
    SKAskSessionLog(@"page images rule=%@ pages=%@ labels=%@ bytes=%lu", [selection ruleDescription],
                    [indexes count] > 0 ? [indexes componentsJoinedByString:@","] : @"-",
                    [labels count] > 0 ? [labels componentsJoinedByString:@","] : @"-", (unsigned long)imageBytes);
    SKAskSessionLog(@"request body: model %@, %lu bytes", model, (unsigned long)[body length]);
    _imagePageIndexes = [indexes copy];
    _imagePageLabels = [labels copy];
    _workPagesEnabled = typesetterAvailable && workPagesMode != SKAskWorkPagesModeOff;
    SKAskSessionLog(@"work pages %@", _workPagesEnabled ? (workPagesMode == SKAskWorkPagesModeWhenAsked ? @"when asked" : @"automatic") : @"off");
    _requestBody = body;
    _documentChunks = documentChunks;
    [self startAttemptForGeneration:generation];
}

- (void)startAttemptForGeneration:(NSUInteger)generation {
    if (generation != _generation || _requestBody == nil)
        return;

    NSString *APIKey = [SKAskSettings APIKey];
    if ([APIKey length] == 0) {
        [self failWithError:[SKAskErrors missingAPIKeyError] generation:generation];
        return;
    }

    _accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:_documentChunks];
    [_accumulator setImagePageIndexes:_imagePageIndexes];
    [_accumulator setImagePageLabels:_imagePageLabels];
    [_accumulator setSplitsWorkPages:_workPagesEnabled];
    [_accumulator setWorkPages:_answerWorkPages];
    _client = [[SKAskClaudeClient alloc] init];
    SKAskClaudeClient *client = _client;
    [self setState:SKAskSessionStateWaiting];
    if (generation != _generation || client != _client)
        return;

    SKAskSessionLog(@"request sent (attempt %lu)", (unsigned long)(_retryCount + 1));
    __weak SKAskSession *weakSelf = self;
    // The client keeps these blocks, so they must not retain it; an
    // unretained identity is enough to tell this attempt from a retry.
    const void *attempt = (__bridge const void *)client;
    [client startWithBody:_requestBody APIKey:APIKey eventHandler:^(NSString *eventName, NSString *data) {
        [weakSelf handleEventNamed:eventName data:data attempt:attempt generation:generation];
    } completion:^(NSError *completionError) {
        [weakSelf requestFinishedWithError:completionError attempt:attempt generation:generation];
    }];
}

- (BOOL)isCurrentAttempt:(const void *)attempt generation:(NSUInteger)generation {
    return generation == _generation && _client != nil && (__bridge const void *)_client == attempt;
}

- (void)handleEventNamed:(NSString *)eventName data:(NSString *)data attempt:(const void *)attempt generation:(NSUInteger)generation {
    if ([self isCurrentAttempt:attempt generation:generation] == NO || _accumulator == nil)
        return;
    BOOL changed = [_accumulator handleEventNamed:eventName data:data];

    NSError *streamError = [_accumulator streamError];
    if (streamError) {
        // The API ends the stream after an error event; do not wait for it.
        [self handleFailure:streamError generation:generation];
        return;
    }
    if (_workPagesEnabled) {
        [self updateWorkPagesForGeneration:generation];
        if (generation != _generation)
            return; // an observer or the delegate asked, cancelled or reset
    }
    if (changed == NO)
        return;

    SKAskAnswer *answer = [_accumulator answerForQuestion:_currentQuestion complete:NO];
    if ([[answer text] length] > 0) {
        if (_state != SKAskSessionStateStreaming)
            SKAskSessionLog(@"first text");
        [self setState:SKAskSessionStateStreaming];
        if (generation != _generation)
            return; // the state change made the delegate ask or cancel
    }
    _deliveredUpdate = YES;
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didUpdateAnswer:)])
        [delegate askSession:self didUpdateAnswer:answer];
}

- (void)requestFinishedWithError:(NSError *)error attempt:(const void *)attempt generation:(NSUInteger)generation {
    if ([self isCurrentAttempt:attempt generation:generation] == NO)
        return;
    // A connection dropped after message_stop has still delivered the whole
    // answer; only a transport error before that is a failure.
    if (error && [_accumulator isFinished] && [_accumulator streamError] == nil &&
        ([[error domain] isEqualToString:SKAskErrorDomain] == NO || [error code] != SKAskErrorCancelled))
        error = nil;
    if (error == nil)
        error = [_accumulator completionError];
    if (error) {
        [self handleFailure:error generation:generation];
        return;
    }

    if (_workPagesEnabled) {
        [self updateWorkPagesForGeneration:generation];
        if (generation != _generation)
            return;
    }
    SKAskAnswer *answer = [_accumulator finalAnswerForQuestion:_currentQuestion];
    SKAskSessionLog(@"finished: %lu characters, %lu citations, stop %@", (unsigned long)[[answer text] length], (unsigned long)[[answer citations] count], [_accumulator stopReason]);
    if (_workPagesEnabled)
        SKAskSessionLog(@"work pages in reply: %lu, visible %lu characters, hidden %lu characters", (unsigned long)[[answer workPages] count], (unsigned long)[[answer text] length], (unsigned long)[_accumulator hiddenTextLength]);
    [_answers addObject:answer];
    [self cancelQuestion]; // clears the client and accumulator, bumps the generation
    NSUInteger after = _generation;
    [self setState:SKAskSessionStateIdle];
    if (after != _generation)
        return; // the delegate asked again from the state change; the answer is in `answers`
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didFinishAnswer:)])
        [delegate askSession:self didFinishAnswer:answer];
}

// A failed attempt: retried when SKAskRetryPolicy allows (nothing shown
// yet, a transient error, retries left), else reported.
- (void)handleFailure:(NSError *)error generation:(NSUInteger)generation {
    if (generation != _generation)
        return;
    BOOL receivedText = _deliveredUpdate || [[_accumulator text] length] > 0;
    double jitter = (double)arc4random_uniform(1000) / 1000.0;
    NSTimeInterval delay = [SKAskRetryPolicy delayBeforeRetry:_retryCount + 1 afterError:error receivedText:receivedText jitter:jitter];
    if (delay < 0.0) {
        [self failWithError:error generation:generation];
        return;
    }

    _retryCount++;
    SKAskSessionLog(@"retry %lu in %.2f s after %@", (unsigned long)_retryCount, delay, SKAskErrorSummary(error));
    [_client cancel];
    _client = nil;
    _accumulator = nil;

    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:willRetryAfterError:delay:)]) {
        [delegate askSession:self willRetryAfterError:error delay:delay];
        if (generation != _generation)
            return;
    }
    __weak SKAskSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SKAskSession *strongSelf = weakSelf;
        // a cancel, a new question or a finished question bumped the generation
        if (strongSelf && generation == strongSelf->_generation && strongSelf->_client == nil)
            [strongSelf startAttemptForGeneration:generation];
    });
}

#pragma mark Work pages

- (void)postWorkPagesDidChange:(SKAskWorkPage *)page {
    NSDictionary *userInfo = page ? [NSDictionary dictionaryWithObject:page forKey:SKAskSessionWorkPageKey] : nil;
    [[NSNotificationCenter defaultCenter] postNotificationName:SKAskSessionWorkPagesDidChangeNotification object:self userInfo:userInfo];
}

- (void)removeAllWorkPages {
    _workPageCount = 0;
    if ([_workPages count] == 0)
        return;
    [_workPages removeAllObjects];
    SKAskSessionLog(@"work pages cleared");
    [self postWorkPagesDidChange:nil];
}

- (void)setMakingWorkPage:(BOOL)flag {
    if (_makingWorkPage == flag)
        return;
    _makingWorkPage = flag;
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSessionDidChangeState:)])
        [delegate askSessionDidChangeState:self];
}

// Pages for the sections closed since the last call; then the open-section
// state. Each page is announced and typeset at once, while the rest of the
// reply still streams. Every notification and delegate call can re-enter
// the session, so the generation is checked after each.
- (void)updateWorkPagesForGeneration:(NSUInteger)generation {
    NSArray<SKAskPageSection *> *sections = [_accumulator pageSections];
    while ([_answerWorkPages count] < [sections count]) {
        SKAskPageSection *section = [sections objectAtIndex:[_answerWorkPages count]];
        SKAskWorkPage *page = [[SKAskWorkPage alloc] initWithNumber:++_workPageCount title:[section title] ?: @"" content:[section content] question:_currentQuestion ?: @""];
        [_answerWorkPages addObject:page];
        [_workPages addObject:page];
        [_accumulator setWorkPages:_answerWorkPages];
        SKAskSessionLog(@"work page %lu made: title %lu characters, content %lu characters", (unsigned long)[page number], (unsigned long)[[page title] length], (unsigned long)[[page content] length]);
        [self typesetWorkPage:page];
        [self postWorkPagesDidChange:page];
        if (generation != _generation)
            return;
    }
    [self setMakingWorkPage:[_accumulator isInPageSection]];
}

- (void)typesetWorkPage:(SKAskWorkPage *)page {
    __weak SKAskSession *weakSelf = self;
    NSDate *start = [NSDate date];
    [SKAskPageTypesetter typesetTitle:[page title] content:[page content] completionHandler:^(NSData *PDFData, NSError *error) {
        if ([PDFData length] > 0)
            [page markReadyWithPDFData:PDFData];
        else
            [page markFailedWithError:error];
        SKAskSessionLog(@"work page %lu %@ in %.2f s (%lu bytes)%@", (unsigned long)[page number],
                        [page state] == SKAskWorkPageStateReady ? @"ready" : @"failed", -[start timeIntervalSinceNow],
                        (unsigned long)[[page PDFData] length], error ? [@" error " stringByAppendingString:SKAskErrorSummary(error)] : @"");
        SKAskSession *strongSelf = weakSelf;
        // a page of a conversation that was reset since is nobody's business
        if (strongSelf && [strongSelf->_workPages containsObject:page])
            [strongSelf postWorkPagesDidChange:page];
    }];
}

@end
