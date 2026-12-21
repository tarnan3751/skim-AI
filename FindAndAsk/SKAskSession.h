//
//  SKAskSession.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class PDFDocument, SKAskAnswer, SKAskSession;

typedef NS_ENUM(NSInteger, SKAskSessionState) {
    SKAskSessionStateIdle,       // nothing in flight
    SKAskSessionStateIndexing,   // building the document index
    SKAskSessionStateRetrieving, // picking passages for the question
    SKAskSessionStateWaiting,    // request sent, no answer text yet
    SKAskSessionStateStreaming   // answer text is arriving
};

extern NSErrorDomain const SKAskErrorDomain;

typedef NS_ERROR_ENUM(SKAskErrorDomain, SKAskErrorCode) {
    SKAskErrorMissingAPIKey = 1, // no key stored yet
    SKAskErrorInvalidAPIKey,     // the API rejected the key (401/403)
    SKAskErrorNoText,            // the document has no extractable text
    SKAskErrorNetwork,           // offline, timeout, TLS...; underlying error attached
    SKAskErrorRateLimited,       // 429
    SKAskErrorOverloaded,        // 529 / overloaded_error
    SKAskErrorAPI,               // any other API error; server message in localizedDescription
    SKAskErrorCancelled          // never sent to the delegate; internal use
};
// Every NSError the session reports has a user-presentable localizedDescription.

@protocol SKAskSessionDelegate <NSObject>
@optional
// All delegate methods are called on the main thread.
- (void)askSessionDidChangeState:(SKAskSession *)session;
- (void)askSession:(SKAskSession *)session didUpdateIndexingProgress:(double)fraction;
/// Called as answer text and citations arrive. `answer` is the full snapshot so far.
- (void)askSession:(SKAskSession *)session didUpdateAnswer:(SKAskAnswer *)answer;
- (void)askSession:(SKAskSession *)session didFinishAnswer:(SKAskAnswer *)answer;
/// The question in flight failed. State is Idle again when this is called.
- (void)askSession:(SKAskSession *)session didFailWithError:(NSError *)error;
@end

/// The whole Find and Ask pipeline for one document window:
/// index -> retrieve -> ask Claude -> streamed, cited answer.
/// Main thread only.
@interface SKAskSession : NSObject

- (instancetype)initWithPDFDocument:(nullable PDFDocument *)document NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, weak, nullable) id <SKAskSessionDelegate> delegate;

/// Setting a different document cancels work in flight, drops the index and
/// clears the conversation.
@property (nonatomic, strong, nullable) PDFDocument *PDFDocument;

@property (nonatomic, readonly) SKAskSessionState state;

/// Finished answers of this conversation, oldest first. Earlier turns are sent
/// back to the model so follow-up questions work.
@property (nonatomic, readonly, copy) NSArray<SKAskAnswer *> *answers;

/// Starts building the index if needed, so the first question is fast.
/// Safe to call repeatedly. Reports nothing if the index already exists.
- (void)prepare;

/// Asks a question. Cancels any question in flight first (without calling
/// didFail for it). Problems are reported through the delegate.
- (void)ask:(NSString *)question;

/// Stops the question in flight, if any. No delegate error is sent; the state
/// returns to Idle. Text already received is discarded from `answers`.
- (void)cancel;

/// Cancels and forgets the conversation. Keeps the index.
- (void)resetConversation;

@end

NS_ASSUME_NONNULL_END
