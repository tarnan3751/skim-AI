//
//  SKAskSession.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskSession.h"
#import <Quartz/Quartz.h>
#import "SKAskAnswer.h"
#import "SKAskChunk.h"
#import "SKAskDocumentIndex.h"
#import "SKAskDocumentIndex_Private.h"
#import "SKAskDocumentIndexer.h"
#import "SKAskSettings.h"
#import "SKAskErrors.h"
#import "SKAskRequestBuilder.h"
#import "SKAskStreamAccumulator.h"
#import "SKAskClaudeClient.h"

// SKAskErrorDomain is defined in SKAskErrors.m (a pure Foundation file) so
// that the command-line tests can link it.

// Behaviour details the header leaves open:
//
// - Indexing started by -prepare runs in the background without changing
//   `state` (it stays Idle; progress is still reported through
//   askSession:didUpdateIndexingProgress:). The state is Indexing only while
//   a question is waiting for the index. Cancelling that question returns
//   to Idle but lets the indexing finish, since the work is not wasted.
// - Every question gets a generation number. Any callback (indexer,
//   retrieval, network) belonging to an older generation is dropped, so a
//   superseded or cancelled question never reaches the delegate.
// - Missing API key: askSession:didFailWithError: (SKAskErrorMissingAPIKey)
//   is delivered on the next turn of the main run loop, never from inside
//   -ask:, so the delegate may safely call -ask: again from its handler.

@interface SKAskSession ()
@property (nonatomic, readwrite) SKAskSessionState state;
@end

@implementation SKAskSession {
    PDFDocument *_document;
    SKAskDocumentIndex *_index;
    NSProgress *_indexProgress;      // non-nil while the index is being built
    NSUInteger _documentGeneration;  // bumped when the document changes

    NSUInteger _generation;          // bumped for every question and every cancel
    NSString *_pendingQuestion;      // waiting for the index
    NSString *_currentQuestion;
    SKAskClaudeClient *_client;
    SKAskStreamAccumulator *_accumulator;

    NSMutableArray<SKAskAnswer *> *_answers;
    SKAskSessionState _state;
}

@synthesize delegate = _delegate, state = _state;

- (instancetype)initWithPDFDocument:(PDFDocument *)document {
    self = [super init];
    if (self) {
        _document = document;
        _answers = [[NSMutableArray alloc] init];
        _state = SKAskSessionStateIdle;
    }
    return self;
}

- (void)dealloc {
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
    [_indexProgress cancel];
    _indexProgress = nil;
    _index = nil;
    _documentGeneration++;
    [_answers removeAllObjects];
    _document = document;
    [self setState:SKAskSessionStateIdle];
}

- (NSArray<SKAskAnswer *> *)answers {
    return [_answers copy];
}

- (void)setState:(SKAskSessionState)state {
    if (_state == state)
        return;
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

- (void)ask:(NSString *)question {
    NSAssert([NSThread isMainThread], @"SKAskSession is main thread only");
    NSString *trimmed = [question stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([trimmed length] == 0)
        return;

    [self cancelQuestion];
    NSUInteger generation = _generation;
    _currentQuestion = [trimmed copy];

    if ([SKAskSettings hasAPIKey] == NO) {
        [self setState:SKAskSessionStateIdle];
        [self failLaterWithError:[SKAskErrors missingAPIKeyError] generation:generation];
        // Read the document while the user looks for a key.
        [self startIndexingIfNeeded];
        return;
    }
    if (_document == nil) {
        [self setState:SKAskSessionStateIdle];
        [self failLaterWithError:[SKAskErrors noTextError] generation:generation];
        return;
    }

    if (_index) {
        [self retrieveForGeneration:generation];
    } else {
        _pendingQuestion = _currentQuestion;
        [self setState:SKAskSessionStateIndexing];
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
    [self cancel];
    [_answers removeAllObjects];
}

#pragma mark Question lifecycle

// Stops the question in flight without telling the delegate anything and
// without touching the state; callers set the state.
- (void)cancelQuestion {
    _generation++;
    _pendingQuestion = nil;
    _currentQuestion = nil;
    [_client cancel];
    _client = nil;
    _accumulator = nil;
}

- (void)failWithError:(NSError *)error generation:(NSUInteger)generation {
    if (generation != _generation)
        return;
    [self cancelQuestion];
    [self setState:SKAskSessionStateIdle];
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

- (void)startIndexingIfNeeded {
    if (_document == nil || _index != nil || _indexProgress != nil)
        return;

    __weak SKAskSession *weakSelf = self;
    NSUInteger documentGeneration = _documentGeneration;
    // The indexer promises main-thread callbacks, but should it ever call
    // `completion` before returning, the returned progress must not be kept
    // as "indexing in flight".
    __block BOOL completed = NO;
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
    _index = index;

    NSString *pending = _pendingQuestion;
    _pendingQuestion = nil;
    if (pending == nil)
        return; // background indexing from -prepare, or the question was cancelled

    NSUInteger generation = _generation;
    if (index == nil) {
        if ([[error domain] isEqualToString:NSCocoaErrorDomain] && [error code] == NSUserCancelledError) {
            // Cancelled under us without a document change; nothing to report.
            [self failWithError:[SKAskErrors cancelledError] generation:generation];
        } else {
            NSError *failure = [SKAskErrors errorWithCode:SKAskErrorNoText
                                              description:NSLocalizedString(@"Find and Ask could not read the text of this document.", @"Find and Ask error description")
                                               suggestion:nil
                                          underlyingError:error];
            [self failWithError:failure generation:generation];
        }
        return;
    }
    [self retrieveForGeneration:generation];
}

#pragma mark Retrieval

- (void)retrieveForGeneration:(NSUInteger)generation {
    if (generation != _generation)
        return;
    SKAskDocumentIndex *index = _index;
    if ([index hasText] == NO) {
        [self failWithError:[SKAskErrors noTextError] generation:generation];
        return;
    }

    [self setState:SKAskSessionStateRetrieving];

    NSString *question = _currentQuestion;
    NSString *previousQuestion = [[_answers lastObject] question];
    NSString *query = [SKAskRequestBuilder retrievalQueryForQuestion:question previousQuestion:previousQuestion];
    NSUInteger budget = [SKAskSettings contextTokenBudget];

    __weak SKAskSession *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<SKAskRetrievedChunk *> *retrieved = [index retrieveChunksForQuery:query tokenBudget:budget];
        NSMutableArray<SKAskChunk *> *chunks = [NSMutableArray arrayWithCapacity:[retrieved count]];
        for (SKAskRetrievedChunk *item in retrieved)
            [chunks addObject:[item chunk]];
        // Nothing matched ("what is this about?", a question of stopwords):
        // send the opening of the document (title, abstract, contents)
        // rather than no passages at all.
        if ([chunks count] == 0)
            [chunks addObjectsFromArray:[index leadingChunksWithinTokenBudget:budget]];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf sendQuestion:question chunks:chunks generation:generation];
        });
    });
}

#pragma mark Asking

- (void)sendQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks generation:(NSUInteger)generation {
    if (generation != _generation)
        return;

    NSString *APIKey = [SKAskSettings APIKey];
    if ([APIKey length] == 0) {
        [self failWithError:[SKAskErrors missingAPIKeyError] generation:generation];
        return;
    }

    // Retrieval returns document order; keep it, the order of the documents
    // is the order of document_index in citations.
    NSArray<SKAskChunk *> *documentChunks = [SKAskRequestBuilder documentChunksForChunks:chunks];
    NSError *error = nil;
    NSData *body = [SKAskRequestBuilder requestDataForQuestion:question chunks:documentChunks previousAnswers:_answers model:[SKAskSettings model] error:&error];
    if (body == nil) {
        [self failWithError:[SKAskErrors errorWithCode:SKAskErrorAPI
                                           description:NSLocalizedString(@"The question could not be sent.", @"Find and Ask error description")
                                            suggestion:nil
                                       underlyingError:error]
                 generation:generation];
        return;
    }

    _accumulator = [[SKAskStreamAccumulator alloc] initWithDocumentChunks:documentChunks];
    _client = [[SKAskClaudeClient alloc] init];
    [self setState:SKAskSessionStateWaiting];

    __weak SKAskSession *weakSelf = self;
    [_client startWithBody:body APIKey:APIKey eventHandler:^(NSString *eventName, NSString *data) {
        [weakSelf handleEventNamed:eventName data:data generation:generation];
    } completion:^(NSError *completionError) {
        [weakSelf requestFinishedWithError:completionError generation:generation];
    }];
}

- (void)handleEventNamed:(NSString *)eventName data:(NSString *)data generation:(NSUInteger)generation {
    if (generation != _generation || _accumulator == nil)
        return;
    BOOL changed = [_accumulator handleEventNamed:eventName data:data];

    NSError *streamError = [_accumulator streamError];
    if (streamError) {
        // The API ends the stream after an error event; do not wait for it.
        [self failWithError:streamError generation:generation];
        return;
    }
    if (changed == NO)
        return;

    SKAskAnswer *answer = [_accumulator answerForQuestion:_currentQuestion complete:NO];
    if ([[answer text] length] > 0)
        [self setState:SKAskSessionStateStreaming];
    if (generation != _generation)
        return; // the state change made the delegate ask or cancel
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didUpdateAnswer:)])
        [delegate askSession:self didUpdateAnswer:answer];
}

- (void)requestFinishedWithError:(NSError *)error generation:(NSUInteger)generation {
    if (generation != _generation)
        return;
    // A connection dropped after message_stop has still delivered the whole
    // answer; only a transport error before that is a failure.
    if (error && [_accumulator isFinished] && [_accumulator streamError] == nil &&
        ([[error domain] isEqualToString:SKAskErrorDomain] == NO || [error code] != SKAskErrorCancelled))
        error = nil;
    if (error == nil)
        error = [_accumulator completionError];
    if (error) {
        [self failWithError:error generation:generation];
        return;
    }

    SKAskAnswer *answer = [_accumulator finalAnswerForQuestion:_currentQuestion];
    [_answers addObject:answer];
    [self cancelQuestion]; // clears the client and accumulator, bumps the generation
    [self setState:SKAskSessionStateIdle];
    id <SKAskSessionDelegate> delegate = [self delegate];
    if ([delegate respondsToSelector:@selector(askSession:didFinishAnswer:)])
        [delegate askSession:self didFinishAnswer:answer];
}

@end
