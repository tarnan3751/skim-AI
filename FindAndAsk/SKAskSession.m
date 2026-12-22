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
#import "SKAskDocumentMap.h"
#import "SKAskDocumentTools.h"

NSNotificationName const SKAskSessionWorkPagesDidChangeNotification = @"SKAskSessionWorkPagesDidChangeNotification";
NSString * const SKAskSessionWorkPageKey = @"SKAskSessionWorkPage";
NSNotificationName const SKAskSessionDidReplaceWorkPageNotification = @"SKAskSessionDidReplaceWorkPageNotification";
NSString * const SKAskSessionOldWorkPageKey = @"SKAskSessionOldWorkPage";
NSString * const SKAskSessionNewWorkPageKey = @"SKAskSessionNewWorkPage";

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
static BOOL SKAskSessionLogEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        enabled = [SKAskSettings isUsingTestEndpoint] || [[NSUserDefaults standardUserDefaults] boolForKey:@"SKAskDebugLog"];
    });
    return enabled;
}

static void SKAskSessionLog(NSString *format, ...) {
    if (SKAskSessionLogEnabled() == NO)
        return;
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    // these lines get pasted into bug reports: scrub anything key-shaped, whatever the caller passed
    NSLog(@"SKAskSession: %@", [SKAskErrors stringByRemovingSecretsFromString:message ?: @""]);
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

    // Reading loop (round 6), for the question in flight. The first round's
    // request body is built once; each later round appends to the previous
    // body, so system, tools and every earlier message stay byte for byte
    // the same (preserved-thinking prefix checks).
    BOOL _reading;                          // map + tools (More When Needed)
    NSDictionary *_roundBody;               // this round's request, as a dictionary
    SKAskToolDispatcher *_dispatcher;
    NSUInteger _toolRoundCount;
    BOOL _forcedRound;                      // this round was sent with tool_choice none
    NSMutableArray *_searchResultSources;   // every search_result of the request, in order
    NSMutableString *_keptText;             // long text of earlier rounds, kept in the answer
    NSMutableArray<SKAskCitation *> *_keptCitations;
    NSMutableString *_keptRawText;
    NSMutableArray<NSString *> *_notes;     // short notes of earlier rounds, taken back
    NSUInteger _roundWorkPageBase;          // _answerWorkPages before this round
    NSUInteger _roundSectionCount;          // sections of this round's reply already made into pages
    BOOL _roundHadToolUse;
    NSString *_activityDescription;
    SKAskDocumentMap *_pendingMap;          // round 1 inputs, between retrieval and sending
    SKAskDocumentIndex *_pendingIndex;
    NSUInteger _pendingReaderPage;
    NSArray<SKAskOutlineEntry *> *_pendingSections; // sections sent whole with round 1
    NSIndexSet *_pendingWholePages;         // pages whose whole text round 1 sends
    NSArray<NSNumber *> *_prefetchedPageIndexes; // the same, for the answer

    SKAskWorkPageList *_pageList;                      // the whole conversation's pages and their versions
    NSUInteger _workPageCount;                         // numbers pages, 1-based
    // Pages Only and replacement (round 9)
    BOOL _pagesOnly;                                   // the KVO property: the mode in effect now
    SKAskWorkPagesMode _questionWorkPagesMode;         // read when the question was asked
    BOOL _questionPagesOnly;                           // this question's request is Pages Only
    NSHashTable<SKAskWorkPage *> *_pagesOnlyWorkPages;                   // pages of Pages Only answers (their failure is an error)
    NSMutableArray<SKAskWorkPage *> *_failedPagesToReport;              // failures waiting for their answer to finish
    SKAskClaudeClient *_client;
    SKAskStreamAccumulator *_accumulator;

    NSMutableArray<SKAskAnswer *> *_answers;
    SKAskSessionState _state;
    NSUInteger _currentPageIndex;
}

@synthesize delegate = _delegate, state = _state, currentPageIndex = _currentPageIndex, makingWorkPage = _makingWorkPage, activityDescription = _activityDescription, toolRoundCount = _toolRoundCount, pagesOnly = _pagesOnly;

- (instancetype)initWithPDFDocument:(PDFDocument *)document {
    self = [super init];
    if (self) {
        _document = document;
        _answers = [[NSMutableArray alloc] init];
        _pageList = [[SKAskWorkPageList alloc] init];
        _answerWorkPages = [[NSMutableArray alloc] init];
        _pagesOnlyWorkPages = [NSHashTable weakObjectsHashTable];
        _failedPagesToReport = [[NSMutableArray alloc] init];
        _state = SKAskSessionStateIdle;
        _currentPageIndex = NSNotFound;
        _questionPageIndex = NSNotFound;
        _questionWorkPagesMode = SKAskWorkPagesModeAutomatic;
        _pagesOnly = [[self class] pagesOnlyInEffect];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(userDefaultsDidChange:) name:NSUserDefaultsDidChangeNotification object:nil];
    }
    return self;
}

- (void)dealloc {
    // No callbacks after this: every block holds the session weakly.
    [[NSNotificationCenter defaultCenter] removeObserver:self name:NSUserDefaultsDidChangeNotification object:nil];
    [_client cancel];
    [_indexProgress cancel];
}

#pragma mark Pages Only

+ (BOOL)pagesOnlyInEffect {
    return [SKAskSettings workPagesMode] == SKAskWorkPagesModePagesOnly && [SKAskPageTypesetter isAvailable];
}

- (void)updatePagesOnly {
    BOOL flag = [[self class] pagesOnlyInEffect];
    if (flag == _pagesOnly)
        return;
    [self willChangeValueForKey:@"pagesOnly"];
    _pagesOnly = flag;
    [self didChangeValueForKey:@"pagesOnly"];
    SKAskSessionLog(@"pages only %@", flag ? @"on" : @"off");
}

+ (BOOL)automaticallyNotifiesObserversOfPagesOnly {
    return NO;
}

- (void)userDefaultsDidChange:(NSNotification *)notification {
    if ([NSThread isMainThread]) {
        [self updatePagesOnly];
        return;
    }
    __weak SKAskSession *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf updatePagesOnly];
    });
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
    return [_pageList pages];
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

    [self abandonReplacementsOfQuestionInFlight];
    [self cancelQuestion];
    NSUInteger generation = _generation;
    _toolRoundCount = 0;
    // the page mode is fixed for the question when it is asked
    [self updatePagesOnly];
    _questionWorkPagesMode = [SKAskSettings workPagesMode];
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
    // a stopped question replaces nothing: earlier versions stay as they were
    [self abandonReplacementsOfQuestionInFlight];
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
    _questionPagesOnly = NO;
    [_answerWorkPages removeAllObjects];
    // callers set the state and so tell the delegate
    _makingWorkPage = NO;
    _activityDescription = nil;
    _reading = NO;
    _roundBody = nil;
    _dispatcher = nil;
    _forcedRound = NO;
    _searchResultSources = nil;
    _keptText = nil;
    _keptCitations = nil;
    _keptRawText = nil;
    _notes = nil;
    _roundWorkPageBase = 0;
    _roundSectionCount = 0;
    _roundHadToolUse = NO;
    _pendingMap = nil;
    _pendingIndex = nil;
    _pendingReaderPage = NSNotFound;
    _pendingSections = nil;
    _pendingWholePages = nil;
    _prefetchedPageIndexes = nil;
    // _toolRoundCount stays: it describes the answer just finished until the next -ask:
    [_client cancel];
    _client = nil;
    _accumulator = nil;
}

- (void)failWithError:(NSError *)error generation:(NSUInteger)generation {
    if (generation != _generation)
        return;
    if ([[error userInfo] objectForKey:SKAskErrorToolRoundKey] == nil) {
        NSMutableDictionary *userInfo = [[error userInfo] mutableCopy] ?: [NSMutableDictionary dictionary];
        [userInfo setObject:[NSNumber numberWithUnsignedInteger:_toolRoundCount] forKey:SKAskErrorToolRoundKey];
        error = [NSError errorWithDomain:[error domain] code:[error code] userInfo:userInfo];
    }
    SKAskSessionLog(@"fail (request %lu of the question, after %lu tool rounds%@): %@ message=%@", (unsigned long)(_toolRoundCount + 1), (unsigned long)_toolRoundCount, _forcedRound ? @", tools off" : @"", SKAskErrorSummary(error), [error localizedDescription]);
    [self abandonReplacementsOfQuestionInFlight];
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
    // fixed for the whole question, like everything that goes into round 1
    _reading = [SKAskSettings readingMode] == SKAskReadingModeMoreWhenNeeded;
    SKAskDocumentMap *map = _reading ? [self documentMapForIndex:index] : nil;

    __weak SKAskSession *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<SKAskRetrievedChunk *> *retrieved = [index retrieveChunksForQuery:query tokenBudget:budget currentPageIndex:page focus:focus];
        NSMutableArray<SKAskChunk *> *chunks = [NSMutableArray arrayWithCapacity:[retrieved count]];
        for (SKAskRetrievedChunk *item in retrieved)
            [chunks addObject:[item chunk]];
        // pages the question names outright, and sections it names by title,
        // go in up front, whole, on top of the passages
        SKAskPrefetch *prefetch = map ? [SKAskToolDispatcher prefetchForQuestion:question map:map index:index] : nil;
        NSUInteger prefetched = 0;
        if ([[prefetch chunks] count] > 0) {
            NSMutableIndexSet *have = [NSMutableIndexSet indexSet];
            for (SKAskChunk *chunk in chunks)
                [have addIndex:[chunk chunkIndex]];
            for (SKAskChunk *chunk in [prefetch chunks]) {
                if ([have containsIndex:[chunk chunkIndex]] == NO) {
                    [have addIndex:[chunk chunkIndex]];
                    [chunks addObject:chunk];
                    prefetched++;
                }
            }
            [chunks sortUsingComparator:^NSComparisonResult(SKAskChunk *a, SKAskChunk *b) {
                if ([a chunkIndex] < [b chunkIndex]) return NSOrderedAscending;
                if ([a chunkIndex] > [b chunkIndex]) return NSOrderedDescending;
                return NSOrderedSame;
            }];
        }
        if ([[prefetch chunks] count] > 0 || [[prefetch skippedSections] count] > 0)
            SKAskSessionLog(@"pages named in the question: %lu; sections named: %@; left to read_section (too long): %@; %lu chunks added up front",
                            (unsigned long)[[prefetch namedPageIndexes] count],
                            [[prefetch sections] count] > 0 ? [[[prefetch sections] valueForKey:@"identifier"] componentsJoinedByString:@","] : @"-",
                            [[prefetch skippedSections] count] > 0 ? [[[prefetch skippedSections] valueForKey:@"identifier"] componentsJoinedByString:@","] : @"-",
                            (unsigned long)prefetched);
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
            [weakSelf sendQuestion:question chunks:chunks rankedPages:rankedPages keywordPages:keywordPages topHitPage:topHitPage index:index readerPage:page readerPageLabel:pageLabel focus:focus map:map prefetch:prefetch generation:generation];
        });
    });
}

#pragma mark Asking

- (SKAskDocumentMap *)documentMapForIndex:(SKAskDocumentIndex *)index {
    SKAskDocumentMap *map = [index documentMap];
    if (map == nil) {
        // no outline was read (an index built before the indexer set one): pages and labels only
        NSMutableArray *labels = [NSMutableArray arrayWithCapacity:[index pageCount]];
        NSUInteger i;
        for (i = 0; i < [index pageCount]; i++)
            [labels addObject:[index labelForPageIndex:i] ?: @""];
        map = [[SKAskDocumentMap alloc] initWithPageCount:[index pageCount] pageLabels:labels outline:nil];
    }
    return map;
}

- (void)sendQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks rankedPages:(NSArray<NSNumber *> *)rankedPages keywordPages:(NSArray<NSNumber *> *)keywordPages topHitPage:(NSUInteger)topHitPage index:(SKAskDocumentIndex *)index readerPage:(NSUInteger)readerPage readerPageLabel:(NSString *)pageLabel focus:(SKAskRetrievalFocus)focus map:(SKAskDocumentMap *)map prefetch:(SKAskPrefetch *)prefetch generation:(NSUInteger)generation {
    if (generation != _generation)
        return;

    // Retrieval returns document order; keep it, the order of the documents
    // is the order of document_index in citations.
    NSArray<SKAskChunk *> *documentChunks = [SKAskRequestBuilder documentChunksForChunks:chunks];
    // pages whose whole text goes out (titled "full page"): pre-fetched or
    // sent whole by retrieval
    NSIndexSet *wholePages = [SKAskToolDispatcher wholePageIndexesForDocumentChunks:documentChunks index:index];
    SKAskPrefetch *described = prefetch ?: [[SKAskPrefetch alloc] init];
    SKAskSessionLog(@"retrieved %lu passages (focus %ld, reader page %@, style %ld); sent whole: %@",
                    (unsigned long)[documentChunks count], (long)focus, pageLabel ?: @"-",
                    (long)[SKAskRequestBuilder answerStyleForQuestion:question],
                    [described logDescriptionForWholePageIndexes:wholePages]);

    _pendingMap = map;
    _pendingIndex = index;
    _pendingReaderPage = readerPage;
    _pendingSections = [prefetch sections];
    _pendingWholePages = wholePages;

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
    SKAskWorkPagesMode workPagesMode = _questionWorkPagesMode;
    BOOL typesetterAvailable = workPagesMode != SKAskWorkPagesModeOff && [SKAskPageTypesetter isAvailable];
    NSArray *tools = nil;
    NSString *mapText = nil;
    if (_reading && _pendingMap && _pendingIndex) {
        tools = [SKAskToolDispatcher toolDefinitionsIncludingSections:[_pendingMap hasOutline]];
        mapText = [_pendingMap textWithReaderPageIndex:_pendingReaderPage];
        _dispatcher = [[SKAskToolDispatcher alloc] initWithIndex:_pendingIndex map:_pendingMap imagesAlreadyUsed:[images count]];
        _searchResultSources = [[NSMutableArray alloc] init];
        _keptText = [[NSMutableString alloc] init];
        _keptCitations = [[NSMutableArray alloc] init];
        _keptRawText = [[NSMutableString alloc] init];
        _notes = [[NSMutableArray alloc] init];
    } else {
        _reading = NO;
    }
    NSIndexSet *wholePages = _pendingWholePages ?: [NSIndexSet indexSet];
    NSDictionary *roundBody = [SKAskRequestBuilder requestBodyForQuestion:question chunks:documentChunks previousAnswers:_answers model:model readerPageLabel:pageLabel pageImages:images workPagesMode:workPagesMode typesetterAvailable:typesetterAvailable documentMapText:mapText tools:tools wholePageIndexes:wholePages includedSections:_reading ? _pendingSections : nil];
    NSData *body = [NSJSONSerialization dataWithJSONObject:roundBody options:0 error:&error];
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
    _questionPagesOnly = _workPagesEnabled && workPagesMode == SKAskWorkPagesModePagesOnly;
    SKAskSessionLog(@"work pages %@", _workPagesEnabled ? (_questionPagesOnly ? @"pages only" : (workPagesMode == SKAskWorkPagesModeWhenAsked ? @"when asked" : @"automatic")) : @"off");
    SKAskSessionLog(@"reading %@%@", _reading ? @"more when needed" : @"passages only", _reading ? [NSString stringWithFormat:@" (%lu tools, map %lu characters, outline %@)", (unsigned long)[tools count], (unsigned long)[mapText length], [_pendingMap hasOutline] ? @"yes" : @"no"] : @"");
    _pendingMap = nil;
    _pendingIndex = nil;
    _pendingSections = nil;
    _pendingWholePages = nil;
    NSMutableArray *prefetchedIndexes = [NSMutableArray arrayWithCapacity:[wholePages count]];
    [wholePages enumerateIndexesUsingBlock:^(NSUInteger wholePage, BOOL *stop) {
        [prefetchedIndexes addObject:[NSNumber numberWithUnsignedInteger:wholePage]];
    }];
    _prefetchedPageIndexes = [prefetchedIndexes copy];
    _roundBody = roundBody;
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
    [_accumulator setWorkPages:[self roundWorkPages]];
    [_accumulator setSearchResultSources:_searchResultSources];
    _client = [[SKAskClaudeClient alloc] init];
    SKAskClaudeClient *client = _client;
    [self setState:SKAskSessionStateWaiting];
    if (generation != _generation || client != _client)
        return;

    SKAskSessionLog(@"request sent (round %lu%@, attempt %lu, %lu bytes)", (unsigned long)(_toolRoundCount + 1), _forcedRound ? @", tools off" : @"", (unsigned long)(_retryCount + 1), (unsigned long)[_requestBody length]);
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
    BOOL hadToolUse = _roundHadToolUse;
    _roundHadToolUse = [_accumulator hasToolUse];
    if (_roundHadToolUse && hadToolUse == NO) {
        // the note before a tool call is taken back; say we are reading instead
        [self setActivityDescription:NSLocalizedString(@"Reading the document\u2026", @"Find and Ask status while Claude decides what to read")];
        if (generation != _generation)
            return;
    }
    if (changed == NO && _roundHadToolUse == hadToolUse)
        return;

    SKAskAnswer *answer = [self combinedAnswerWithRoundAnswer:[_accumulator answerForQuestion:_currentQuestion complete:NO] final:NO];
    // Pages Only shows no text: the reply is arriving when anything outside a tool round has
    BOOL writing = [[answer text] length] > 0 || (_questionPagesOnly && _roundHadToolUse == NO && [[[_accumulator rawText] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0);
    if (writing) {
        if (_state != SKAskSessionStateStreaming)
            SKAskSessionLog(@"first text (round %lu)", (unsigned long)(_toolRoundCount + 1));
        [self setState:SKAskSessionStateStreaming];
        if (generation != _generation)
            return; // the state change made the delegate ask or cancel
    }
    if (_roundHadToolUse == NO && ([[[_accumulator text] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0 || (_questionPagesOnly && writing))) {
        // the answer is being written: nothing is being read any more
        [self setActivityDescription:nil];
        if (generation != _generation)
            return;
    }
    _deliveredUpdate = YES;
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didUpdateAnswer:)])
        [delegate askSession:self didUpdateAnswer:answer];
}

- (void)requestFinishedWithError:(NSError *)error attempt:(const void *)attempt generation:(NSUInteger)generation {
    if ([self isCurrentAttempt:attempt generation:generation] == NO)
        return;
    if (SKAskSessionLogEnabled()) {
        NSDictionary *usage = [_accumulator usage];
        SKAskSessionLog(@"response (request %lu, tool round %lu%@, attempt %lu): stop %@, %@; usage input %@, output %@, cache read %@, cache creation %@", (unsigned long)(_toolRoundCount + 1), (unsigned long)_toolRoundCount, _forcedRound ? @", tools off" : @"", (unsigned long)(_retryCount + 1), [_accumulator stopReason] ?: @"none", error ? SKAskErrorSummary(error) : @"no transport error", [usage objectForKey:@"input_tokens"] ?: @"-", [usage objectForKey:@"output_tokens"] ?: @"-", [usage objectForKey:@"cache_read_input_tokens"] ?: @"-", [usage objectForKey:@"cache_creation_input_tokens"] ?: @"-");
    }
    // A connection dropped after message_stop has still delivered the whole
    // answer; only a transport error before that is a failure.
    if (error && [_accumulator isFinished] && [_accumulator streamError] == nil &&
        ([[error domain] isEqualToString:SKAskErrorDomain] == NO || [error code] != SKAskErrorCancelled))
        error = nil;
    if (error == nil)
        error = [_accumulator completionError];
    if (error && _reading && [self finalRoundIsOnlyEmpty] && ([_keptText length] > 0 || ([_notes count] > 0 && _questionPagesOnly == NO) || (_questionPagesOnly && [_answerWorkPages count] > 0)))
        error = nil; // an empty last round after reading: the notes (Pages Only: the pages or kept text) stand in for the answer
    if (error) {
        [self handleFailure:error generation:generation];
        return;
    }

    if (_reading && _dispatcher && _forcedRound == NO && [_accumulator endedWithToolUse]) {
        if (_workPagesEnabled) {
            [self updateWorkPagesForGeneration:generation];
            if (generation != _generation)
                return;
        }
        [self continueToolLoopForGeneration:generation];
        return;
    }

    if (_workPagesEnabled) {
        [self updateWorkPagesForGeneration:generation];
        if (generation != _generation)
            return;
    }
    SKAskAnswer *roundFinal = [_accumulator finalAnswerForQuestion:_currentQuestion];
    NSString *visibleText = nil;
    SKAskAnswer *answer = [self combinedAnswerWithRoundAnswer:roundFinal final:YES visibleText:&visibleText];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    // A round that still ends in a tool call when the loop cannot go on (tools
    // were off for it) carries no answer: report that, not an empty success.
    if ([_accumulator endedWithToolUse] && [[visibleText stringByTrimmingCharactersInSet:whitespace] length] == 0 && [_answerWorkPages count] == 0) {
        [self failWithError:[SKAskErrors emptyAnswerError] generation:generation];
        return;
    }
    if (_questionPagesOnly) {
        // everything Claude says is on a page
        NSUInteger chatLength = [_keptText length] + [[_accumulator text] length];
        if ([_answerWorkPages count] > 0) {
            if (chatLength > 0)
                SKAskSessionLog(@"pages only: %lu characters of text beside the page not shown", (unsigned long)chatLength);
        } else {
            NSString *content = [visibleText stringByTrimmingCharactersInSet:whitespace];
            if ([content length] == 0) {
                [self failWithError:[SKAskErrors emptyAnswerError] generation:generation];
                return;
            }
            SKAskSessionLog(@"pages only: no page in the reply; a page is made from its %lu characters of text", (unsigned long)[content length]);
            [self addWorkPage:[[SKAskWorkPage alloc] initWithNumber:++_workPageCount title:[SKAskWorkPage titleForQuestion:_currentQuestion ?: @""] content:content question:_currentQuestion ?: @"" madeFromReplyText:YES] mayReplace:NO];
            if (generation != _generation)
                return;
            answer = [self combinedAnswerWithRoundAnswer:roundFinal final:YES visibleText:NULL];
        }
    }
    SKAskSessionLog(@"finished: %lu characters, %lu citations, stop %@, %lu tool rounds, %lu pages read, %lu notes taken back", (unsigned long)[[answer text] length], (unsigned long)[[answer citations] count], [_accumulator stopReason], (unsigned long)_toolRoundCount, (unsigned long)[[answer readPageIndexes] count], (unsigned long)[_notes count]);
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
    if (after == _generation)
        [self reportFailedWorkPages]; // a page that failed while the answer streamed
}

// A failed attempt: retried when SKAskRetryPolicy allows (nothing shown
// yet, a transient error, retries left), else reported.
- (void)handleFailure:(NSError *)error generation:(NSUInteger)generation {
    if (generation != _generation)
        return;
    // raw text too: in Pages Only the reply shows no text, and a page may already be made
    BOOL receivedText = _deliveredUpdate || [[_accumulator text] length] > 0 || [[_accumulator rawText] length] > 0;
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

#pragma mark Reading loop

- (void)setActivityDescription:(NSString *)description {
    if (description == _activityDescription || [description isEqualToString:_activityDescription])
        return;
    _activityDescription = [description copy];
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSessionDidChangeState:)])
        [delegate askSessionDidChangeState:self];
}

- (NSArray<SKAskWorkPage *> *)roundWorkPages {
    NSUInteger base = MIN(_roundWorkPageBase, [_answerWorkPages count]);
    return [_answerWorkPages subarrayWithRange:NSMakeRange(base, [_answerWorkPages count] - base)];
}

// The finished round produced no visible text and no page, and is not an
// error otherwise.
- (BOOL)finalRoundIsOnlyEmpty {
    if ([_accumulator isFinished] == NO || [_accumulator streamError] || [[_accumulator stopReason] isEqualToString:@"refusal"])
        return NO;
    return [[[_accumulator text] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0 && [[_accumulator pageSections] count] == 0;
}

static NSArray<SKAskCitation *> *SKAskShiftedCitations(NSArray<SKAskCitation *> *citations, NSUInteger offset) {
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:[citations count]];
    for (SKAskCitation *citation in citations) {
        NSRange range = [citation answerRange];
        [result addObject:[[SKAskCitation alloc] initWithAnswerRange:NSMakeRange(range.location + offset, range.length) pageIndex:[citation pageIndex] pageRange:[citation pageRange] pageLabel:[citation pageLabel] citedText:[citation citedText]]];
    }
    return result;
}

// The answer the reader sees: the long text of earlier rounds, then this
// round's text, unless this round is calling tools and its text is a short
// note (taken back). A final answer that would be empty falls back to the
// notes. Without the reading loop this is the round's answer, with the
// question's image pages and work pages.
- (SKAskAnswer *)combinedAnswerWithRoundAnswer:(SKAskAnswer *)roundAnswer final:(BOOL)final {
    return [self combinedAnswerWithRoundAnswer:roundAnswer final:final visibleText:NULL];
}

// `visibleText` (if not NULL): the text the chat would show (Pages Only
// leaves out the notes); the answer's own text is empty in Pages Only mode,
// where everything is on the pages, while its rawText stays the reply as
// written, for the history.
- (SKAskAnswer *)combinedAnswerWithRoundAnswer:(SKAskAnswer *)roundAnswer final:(BOOL)final visibleText:(NSString **)visibleText {
    NSString *roundText = [roundAnswer text];
    NSArray *roundCitations = [roundAnswer citations];
    if (final == NO && [_accumulator hasToolUse] && [roundText length] <= SKAskProgressNoteMaximumLength) {
        roundText = @"";
        roundCitations = @[];
    }
    NSMutableString *text = [NSMutableString stringWithString:_keptText ?: @""];
    NSMutableArray *citations = [NSMutableArray arrayWithArray:_keptCitations ?: @[]];
    NSMutableString *raw = [NSMutableString stringWithString:_keptRawText ?: @""];
    if ([roundText length] > 0) {
        if ([text length] > 0)
            [text appendString:@"\n\n"];
        [citations addObjectsFromArray:SKAskShiftedCitations(roundCitations, [text length])];
        [text appendString:roundText];
        if ([raw length] > 0)
            [raw appendString:@"\n\n"];
        [raw appendString:[roundAnswer rawText]];
    }
    // progress notes stand in for an empty answer, but never become a page
    if (final && _questionPagesOnly == NO && [[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] == 0 && [_notes count] > 0) {
        [text setString:[_notes componentsJoinedByString:@"\n\n"]];
        [raw setString:text];
        [citations removeAllObjects];
    }
    if (visibleText)
        *visibleText = [text copy];
    if (_questionPagesOnly) {
        [text setString:@""];
        [citations removeAllObjects];
    }
    NSArray *readIndexes = nil, *readLabels = nil;
    if (_dispatcher) {
        NSMutableArray *indexes = [NSMutableArray array], *labels = [NSMutableArray array];
        [[_dispatcher pageIndexesRead] enumerateIndexesUsingBlock:^(NSUInteger page, BOOL *stop) {
            [indexes addObject:[NSNumber numberWithUnsignedInteger:page]];
            [labels addObject:[NSString stringWithFormat:@"%lu", (unsigned long)(page + 1)]];
        }];
        // printed labels, as the reader sees them
        NSUInteger i;
        for (i = 0; i < [indexes count]; i++) {
            NSString *label = [_index labelForPageIndex:[[indexes objectAtIndex:i] unsignedIntegerValue]];
            if ([label length] > 0)
                [labels replaceObjectAtIndex:i withObject:label];
        }
        readIndexes = indexes;
        readLabels = labels;
    }
    return [[SKAskAnswer alloc] initWithQuestion:[roundAnswer question] text:text citations:citations complete:[roundAnswer isComplete]
                                imagePageIndexes:_imagePageIndexes imagePageLabels:_imagePageLabels workPages:[_answerWorkPages copy]
                                         rawText:raw readPageIndexes:readIndexes readPageLabels:readLabels
                           prefetchedPageIndexes:_prefetchedPageIndexes];
}

// A round ended with tool calls: keep or take back its text, run the calls,
// and send the next round, appended to this round's request.
- (void)continueToolLoopForGeneration:(NSUInteger)generation {
    SKAskAnswer *roundAnswer = [_accumulator finalAnswerForQuestion:_currentQuestion];
    NSString *roundText = [roundAnswer text];
    if ([roundText length] > SKAskProgressNoteMaximumLength) {
        if ([_keptText length] > 0)
            [_keptText appendString:@"\n\n"];
        [_keptCitations addObjectsFromArray:SKAskShiftedCitations([roundAnswer citations], [_keptText length])];
        [_keptText appendString:roundText];
        if ([_keptRawText length] > 0)
            [_keptRawText appendString:@"\n\n"];
        [_keptRawText appendString:[roundAnswer rawText]];
    } else if ([[roundText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0) {
        [_notes addObject:roundText];
    }

    _toolRoundCount++;
    BOOL lastToolRound = _toolRoundCount >= SKAskMaximumToolRounds;
    [_dispatcher setLastToolRound:lastToolRound];
    NSArray<NSDictionary *> *toolUses = [_accumulator completedToolUseBlocks];
    NSMutableArray *results = [NSMutableArray arrayWithCapacity:[toolUses count]];
    NSMutableArray *imageIndexes = [NSMutableArray arrayWithArray:_imagePageIndexes ?: @[]], *imageLabels = [NSMutableArray arrayWithArray:_imagePageLabels ?: @[]];
    NSString *activity = nil;
    for (NSDictionary *toolUse in toolUses) {
        SKAskToolOutcome *outcome = [_dispatcher outcomeForToolUseBlock:toolUse];
        NSDictionary *result = [outcome toolResult];
        if ([outcome viewPageIndex] != NSNotFound) {
            NSUInteger page = [outcome viewPageIndex];
            NSData *data = _document && [_document pageCount] == [_index pageCount] ? [SKAskPageRenderer JPEGDataForPageAtIndex:page ofDocument:_document] : nil;
            result = [_dispatcher toolResultForViewPageOutcome:outcome JPEGData:data];
            if ([data length] > 0) {
                [imageIndexes addObject:[NSNumber numberWithUnsignedInteger:page]];
                [imageLabels addObject:[_index labelForPageIndex:page] ?: @""];
            }
        } else {
            [_searchResultSources addObjectsFromArray:[outcome searchResultSources]];
        }
        if (SKAskSessionLogEnabled()) {
            NSData *resultData = [NSJSONSerialization dataWithJSONObject:result options:0 error:NULL];
            SKAskSessionLog(@"tool round %lu: %@; result %lu bytes%@%@", (unsigned long)_toolRoundCount, [outcome logSummary] ?: @"", (unsigned long)[resultData length], [[result objectForKey:@"is_error"] boolValue] ? @", is_error" : @"", lastToolRound ? @", last round" : @"");
        }
        if ([outcome activityDescription])
            activity = [outcome activityDescription];
        [results addObject:result];
    }
    _imagePageIndexes = [imageIndexes copy];
    _imagePageLabels = [imageLabels copy];

    BOOL forced = lastToolRound || [_dispatcher isBudgetExhausted];
    NSDictionary *nextBody = [SKAskRequestBuilder requestBodyByAppendingRoundToBody:_roundBody assistantContent:[_accumulator replayContent] toolResults:results lastRound:forced];
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:nextBody options:0 error:&error];
    if (data == nil) {
        [self failWithError:[SKAskErrors errorWithCode:SKAskErrorAPI
                                           description:NSLocalizedString(@"The question could not be sent.", @"Find and Ask error description")
                                            suggestion:nil
                                       underlyingError:error]
                 generation:generation];
        return;
    }
    SKAskSessionLog(@"round %lu done: %lu calls, %lu notes taken back, %lu characters kept, ~%lu tokens read so far%@", (unsigned long)_toolRoundCount, (unsigned long)[toolUses count], (unsigned long)[_notes count], (unsigned long)[_keptText length], (unsigned long)[_dispatcher fetchedTokens], forced ? @"; next round must answer" : @"");
    _roundBody = nextBody;
    _requestBody = data;
    _forcedRound = forced;
    _retryCount = 0;
    _deliveredUpdate = NO;
    _roundHadToolUse = NO;
    _roundWorkPageBase = [_answerWorkPages count];
    _roundSectionCount = 0;
    [_client cancel];
    _client = nil;
    _accumulator = nil;
    [self setActivityDescription:activity ?: NSLocalizedString(@"Reading the document\u2026", @"Find and Ask status while Claude decides what to read")];
    if (generation != _generation)
        return;
    [self startAttemptForGeneration:generation];
}

#pragma mark Work pages

- (void)postWorkPagesDidChange:(SKAskWorkPage *)page {
    NSDictionary *userInfo = page ? [NSDictionary dictionaryWithObject:page forKey:SKAskSessionWorkPageKey] : nil;
    [[NSNotificationCenter defaultCenter] postNotificationName:SKAskSessionWorkPagesDidChangeNotification object:self userInfo:userInfo];
}

- (void)postDidReplaceWorkPage:(SKAskWorkPage *)oldPage withWorkPage:(SKAskWorkPage *)newPage {
    [[NSNotificationCenter defaultCenter] postNotificationName:SKAskSessionDidReplaceWorkPageNotification object:self
                                                      userInfo:@{SKAskSessionOldWorkPageKey: oldPage, SKAskSessionNewWorkPageKey: newPage}];
}

- (void)removeAllWorkPages {
    _workPageCount = 0;
    [_pagesOnlyWorkPages removeAllObjects];
    [_failedPagesToReport removeAllObjects];
    BOOL hadPages = [[_pageList pages] count] > 0;
    // a replacement still being typeset replaces nothing now
    [_pageList removeAllPages];
    if (hadPages == NO)
        return;
    SKAskSessionLog(@"work pages cleared");
    [self postWorkPagesDidChange:nil];
}

- (SKAskWorkPage *)currentVersionOfWorkPage:(SKAskWorkPage *)page {
    return [_pageList currentVersionOfPage:page];
}

// The question in flight is stopped, replaced by another or failed: new
// versions it is still typesetting replace nothing.
- (void)abandonReplacementsOfQuestionInFlight {
    if ([_answerWorkPages count] == 0)
        return;
    for (SKAskWorkPage *oldPage in [_pageList abandonReplacementsByPages:_answerWorkPages]) {
        SKAskSessionLog(@"page %lu stays: the question that wrote a new version of it ended early", (unsigned long)[oldPage number]);
        if ([_pageList containsPage:oldPage])
            [self postWorkPagesDidChange:oldPage];
    }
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
    // _roundSectionCount: sections of this round already made into pages
    // (a page dropped as superseded within the reply still counts)
    while (_roundSectionCount < [sections count] && _roundSectionCount < SKAskMaximumWorkPagesPerAnswer) {
        SKAskPageSection *section = [sections objectAtIndex:_roundSectionCount++];
        SKAskWorkPage *page = [[SKAskWorkPage alloc] initWithNumber:++_workPageCount title:[section title] ?: @"" content:[section content] question:_currentQuestion ?: @""];
        [self addWorkPage:page mayReplace:YES];
        [_accumulator setWorkPages:[self roundWorkPages]];
        if (generation != _generation)
            return;
    }
    [self setMakingWorkPage:[_accumulator isInPageSection]];
}

// Adds a page of the answer in flight: a new page, or a new version of the
// page with its title (SKAskWorkPageList). The earlier version stays listed
// (beingReplaced) until the new one is Ready; one from the same reply that
// was never Ready is replaced at once and never shows.
- (void)addWorkPage:(SKAskWorkPage *)page mayReplace:(BOOL)mayReplace {
    [_answerWorkPages addObject:page];
    if (_questionPagesOnly)
        [_pagesOnlyWorkPages addObject:page];
    SKAskWorkPage *earlier = nil;
    SKAskWorkPageListAddition addition = [_pageList addPage:page mayReplace:mayReplace pagesOfSameReply:_answerWorkPages earlier:&earlier];
    SKAskSessionLog(@"work page %lu made: title %lu characters, content %lu characters%@%@", (unsigned long)[page number], (unsigned long)[[page title] length], (unsigned long)[[page content] length],
                    [page madeFromReplyText] ? @", from the reply's text" : @"", earlier ? [NSString stringWithFormat:@", new version of page %lu (%@)", (unsigned long)[earlier number], addition == SKAskWorkPageListReplacedAtOnce ? @"at once" : (addition == SKAskWorkPageListSuperseded ? @"superseding it" : @"when ready")] : @"");
    // an earlier version from this same reply is no longer part of the answer
    if (earlier && (addition == SKAskWorkPageListReplacedAtOnce || addition == SKAskWorkPageListSuperseded))
        [_answerWorkPages removeObjectIdenticalTo:earlier];
    [self typesetWorkPage:page];
    switch (addition) {
        case SKAskWorkPageListAdded:
            [self postWorkPagesDidChange:page];
            break;
        case SKAskWorkPageListReplacedAtOnce:
            [self postDidReplaceWorkPage:earlier withWorkPage:page];
            [self postWorkPagesDidChange:page];
            break;
        case SKAskWorkPageListWaitingToReplace:
            [self postWorkPagesDidChange:earlier]; // now beingReplaced
            break;
        case SKAskWorkPageListSuperseded:
            break;
    }
}

// The document's printed page labels in page order, for references (p. 12)
// on a page; nil without an index.
- (NSArray<NSString *> *)pageLabelsForTypesetting {
    SKAskDocumentIndex *index = _index;
    NSUInteger count = [index pageCount], i;
    if (index == nil || count == 0)
        return nil;
    NSMutableArray *labels = [NSMutableArray arrayWithCapacity:count];
    for (i = 0; i < count; i++) {
        NSString *label = [index labelForPageIndex:i];
        [labels addObject:[label length] > 0 ? label : [NSString stringWithFormat:@"%lu", (unsigned long)(i + 1)]];
    }
    return labels;
}

- (void)typesetWorkPage:(SKAskWorkPage *)page {
    __weak SKAskSession *weakSelf = self;
    NSDate *start = [NSDate date];
    [SKAskPageTypesetter typesetTitle:[page title] content:[page content] pageLabels:[self pageLabelsForTypesetting] resultHandler:^(NSData *PDFData, NSArray<NSDictionary<NSString *, id> *> *figureReport, NSArray<NSDictionary<NSString *, NSNumber *> *> *pageLinks, NSError *error) {
        [page setFigureReport:figureReport];
        [page setPageLinks:pageLinks];
        if ([PDFData length] > 0)
            [page markReadyWithPDFData:PDFData];
        else
            [page markFailedWithError:error];
        SKAskSessionLog(@"work page %lu %@ in %.2f s (%lu bytes, %lu page links)%@", (unsigned long)[page number],
                        [page state] == SKAskWorkPageStateReady ? @"ready" : @"failed", -[start timeIntervalSinceNow],
                        (unsigned long)[[page PDFData] length], (unsigned long)[[page pageLinks] count], error ? [@" error " stringByAppendingString:SKAskErrorSummary(error)] : @"");
        // one line per figure: on the Mac this is the only record of which step of a figure failed
        [figureReport enumerateObjectsUsingBlock:^(NSDictionary<NSString *, id> *entry, NSUInteger idx, BOOL *stop) {
            NSString *note = [entry objectForKey:@"note"];
            SKAskSessionLog(@"work page %lu figure %lu %@ %@ in %ld ms%@", (unsigned long)[page number], (unsigned long)idx + 1,
                            [entry objectForKey:@"kind"], [[entry objectForKey:@"ok"] boolValue] ? @"ok" : @"fell back",
                            (long)[[entry objectForKey:@"ms"] doubleValue], [note length] > 0 ? [@": " stringByAppendingString:note] : @"");
        }];
        [weakSelf workPageDidFinishTypesetting:page];
    }];
}

- (void)workPageDidFinishTypesetting:(SKAskWorkPage *)page {
    SKAskWorkPage *other = nil;
    switch ([_pageList pageDidFinishTypesetting:page other:&other]) {
        case SKAskWorkPageListIgnored:
            // a page of a conversation that was reset since, or one superseded
            // before it showed, is nobody's business
            return;
        case SKAskWorkPageListChanged:
            [self postWorkPagesDidChange:page];
            if ([page state] == SKAskWorkPageStateFailed && [_pagesOnlyWorkPages containsObject:page]) {
                [_failedPagesToReport addObject:page];
                [self reportFailedWorkPages];
            }
            return;
        case SKAskWorkPageListReplaced:
            SKAskSessionLog(@"work page %lu replaced page %lu", (unsigned long)[page number], (unsigned long)[other number]);
            [self postDidReplaceWorkPage:other withWorkPage:page];
            [self postWorkPagesDidChange:page];
            return;
        case SKAskWorkPageListReplacementFailed:
            // the earlier version stays; the failed one is reachable from its answer
            SKAskSessionLog(@"work page %lu did not replace page %lu", (unsigned long)[page number], (unsigned long)[other number]);
            if ([_pageList containsPage:other])
                [self postWorkPagesDidChange:other];
            if ([page state] == SKAskWorkPageStateFailed) {
                [_failedPagesToReport addObject:page];
                [self reportFailedWorkPages];
            }
            return;
    }
}

// Pages that could not be made (a Pages Only page, or a new version of a
// page): said once their answer has finished and no question is in flight
// (the row shows the failure meanwhile). One notice, for the newest; pages
// of a question that was stopped or failed are never reported.
- (void)reportFailedWorkPages {
    if ([_failedPagesToReport count] == 0 || _state != SKAskSessionStateIdle || _currentQuestion != nil)
        return;
    SKAskWorkPage *reported = nil;
    for (SKAskWorkPage *page in [_failedPagesToReport copy]) {
        BOOL finished = NO;
        for (SKAskAnswer *answer in _answers) {
            if ([[answer workPages] indexOfObjectIdenticalTo:page] != NSNotFound) {
                finished = YES;
                break;
            }
        }
        if (finished) {
            [_failedPagesToReport removeObjectIdenticalTo:page];
            reported = page;
        }
    }
    if (reported == nil)
        return;
    SKAskSessionLog(@"work page %lu could not be made: reported", (unsigned long)[reported number]);
    NSError *error = [SKAskErrors errorWithCode:SKAskErrorPageFailed
                                    description:[NSString stringWithFormat:NSLocalizedString(@"The page “%@” could not be made.", @"Find and Ask error description; argument is the page title"), [reported title]]
                                     suggestion:NSLocalizedString(@"Ask again, perhaps for a simpler page.", @"Find and Ask error recovery suggestion when a page could not be typeset")
                                underlyingError:[reported error]];
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didFailWithError:)])
        [delegate askSession:self didFailWithError:error];
}

@end
