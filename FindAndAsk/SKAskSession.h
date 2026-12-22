//
//  SKAskSession.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class PDFDocument, SKAskAnswer, SKAskSession, SKAskWorkPage;

/// Posted on the main thread when a work page is added, becomes Ready or
/// Failed, or the list is cleared. object: the session.
extern NSNotificationName const SKAskSessionWorkPagesDidChangeNotification;
/// userInfo key: the SKAskWorkPage added or changed (absent when cleared).
extern NSString * const SKAskSessionWorkPageKey;

/// Posted on the main thread when a new version of a page (same title, see
/// +[SKAskWorkPage comparisonKeyForTitle:]) takes the earlier version's
/// place in `workPages`. object: the session. Normally when the new version
/// is Ready. One exception: when the earlier version came from the same
/// reply and was never Ready, the later one takes its place at once (the
/// earlier one never shows) and this is posted then, with the new version
/// still Pending; a WorkPagesDidChange for it follows when it is typeset.
/// SKAskSessionWorkPagesDidChangeNotification for the new version follows
/// this notification.
extern NSNotificationName const SKAskSessionDidReplaceWorkPageNotification;
/// userInfo keys of SKAskSessionDidReplaceWorkPageNotification.
extern NSString * const SKAskSessionOldWorkPageKey;
extern NSString * const SKAskSessionNewWorkPageKey;

/// The life of one question: Idle -> [Indexing] -> Retrieving -> Waiting ->
/// [Streaming] -> Idle. Indexing only when the question has to wait for the
/// document index; Streaming from the first answer text on. Each change is
/// reported once, through askSessionDidChangeState:, on the main thread, in
/// this order. A question asked while another is in flight goes straight to
/// Indexing or Retrieving (no Idle in between). When Claude reads more of the
/// document (round 6), each tool round goes back to Waiting, so Waiting and
/// Streaming can alternate before Idle; `activityDescription` says what is
/// being read meanwhile.
typedef NS_ENUM(NSInteger, SKAskSessionState) {
    SKAskSessionStateIdle,       // nothing in flight (background indexing may still run, see `indexing`)
    SKAskSessionStateIndexing,   // the question waits for the document index
    SKAskSessionStateRetrieving, // picking passages for the question
    SKAskSessionStateWaiting,    // request sent (or about to be retried), no answer text yet
    SKAskSessionStateStreaming   // answer text is arriving
};

extern NSErrorDomain const SKAskErrorDomain;

typedef NS_ERROR_ENUM(SKAskErrorDomain, SKAskErrorCode) {
    SKAskErrorMissingAPIKey = 1, // no key stored yet
    SKAskErrorInvalidAPIKey,     // the API rejected the key (401/403)
    SKAskErrorNoText,            // the document has no extractable text (or is locked)
    SKAskErrorNetwork,           // offline, timeout, TLS...; underlying error attached
    SKAskErrorRateLimited,       // 429
    SKAskErrorOverloaded,        // 529 / overloaded_error
    SKAskErrorAPI,               // any other API error; server message in localizedDescription
    SKAskErrorCancelled,         // never sent to the delegate; internal use
    SKAskErrorPageFailed         // a page could not be made (typeset): a Pages Only page, or a new version of a page in any mode; description "The page “<title>” could not be made.", the typesetter's error (if any) under NSUnderlyingErrorKey. May follow -askSession:didFinishAnswer: for the same question
};
// Every NSError the session reports has a user-presentable
// localizedDescription and, usually, a localizedRecoverySuggestion saying
// what to do. Neither ever contains the API key or document text.

/// All delegate methods are called on the main thread, never from inside a
/// call the delegate made into the session (-ask:, -cancel, ...) except
/// askSessionDidChangeState:, which -ask:, -cancel, -resetConversation and
/// -setPDFDocument: report synchronously. The delegate may call any session
/// method from any callback.
@protocol SKAskSessionDelegate <NSObject>
@optional
- (void)askSessionDidChangeState:(SKAskSession *)session;
/// 0...1 while the index is built, also for background indexing (-prepare)
/// while the state is Idle.
- (void)askSession:(SKAskSession *)session didUpdateIndexingProgress:(double)fraction;
/// Called as answer text and citations arrive. `answer` is the full snapshot
/// so far. Within one reply each snapshot's text is a prefix of the next
/// one's (see SKAskStreamAccumulator.h), but when Claude reads more of the
/// document a short note written before a tool call is taken back, so a
/// snapshot's text can get shorter than the previous one's. The first call may have
/// empty text (citations only) while the state is still Waiting.
- (void)askSession:(SKAskSession *)session didUpdateAnswer:(SKAskAnswer *)answer;
/// The question finished. State is already Idle, and `answer` is already the
/// last element of `answers`. Called once per question, unless the question
/// failed or was cancelled, or the delegate asked another question from the
/// askSessionDidChangeState: call for that Idle change (the answer is then
/// still in `answers`).
- (void)askSession:(SKAskSession *)session didFinishAnswer:(SKAskAnswer *)answer;
/// The question in flight failed (after any automatic retries). State is
/// already Idle. Called at most once per question; never for a question that
/// was cancelled or replaced by another -ask:.
- (void)askSession:(SKAskSession *)session didFailWithError:(NSError *)error;
/// A transient failure (429, 529, a 5xx, a dropped connection) happened
/// before any answer text arrived; the same request is sent again after
/// `delay` seconds. State stays Waiting. Use it for a status such as
/// "Claude is busy, trying again...". -cancel stops the retry.
- (void)askSession:(SKAskSession *)session willRetryAfterError:(NSError *)error delay:(NSTimeInterval)delay;
/// An indexing run for the current document finished, whether started by
/// -prepare or by -ask:. `error` is nil when the document has text, else an
/// SKAskErrorNoText error (scanned or locked document). Not called when
/// indexing was cancelled (document changed, session deallocated). When a
/// question was waiting, this comes first and the question then continues
/// (or fails with its own didFailWithError:).
- (void)askSession:(SKAskSession *)session didFinishIndexingWithError:(nullable NSError *)error;
@end

/// The whole Find and Ask pipeline for one document window:
/// index -> retrieve -> ask Claude -> streamed, cited answer.
/// Main thread only.
@interface SKAskSession : NSObject

- (instancetype)initWithPDFDocument:(nullable PDFDocument *)document NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, weak, nullable) id <SKAskSessionDelegate> delegate;

/// Setting a different document (or nil) cancels the question in flight
/// (no didFail), stops indexing, drops the index, clears the conversation and
/// `currentPageIndex`, and sets the state to Idle. Setting the same document
/// does nothing.
@property (nonatomic, strong, nullable) PDFDocument *PDFDocument;

/// For the same document reloaded from disk (LaTeX auto-reload, Revert),
/// where the conversation should survive. Cancels the question in flight
/// (no didFail), drops the index and any pending indexing for the old
/// object, keeps `answers` (sent as context with the next question), resets
/// `currentPageIndex` to NSNotFound, and reports state Idle if it changed.
/// Does not start indexing; call -prepare afterwards. Passing the same
/// object does nothing.
- (void)replacePDFDocumentKeepingConversation:(nullable PDFDocument *)document;

@property (nonatomic, readonly) SKAskSessionState state;

/// YES while the document index is being built, whatever the state (indexing
/// started by -prepare runs while the state is Idle, and keeps running after
/// -cancel).
@property (nonatomic, readonly, getter=isIndexing) BOOL indexing;

/// Finished answers of this conversation, oldest first. Earlier turns are sent
/// back to the model so follow-up questions work.
@property (nonatomic, readonly, copy) NSArray<SKAskAnswer *> *answers;

/// Every page of the conversation, oldest first. Cleared by -resetConversation
/// and by setting a different PDFDocument; kept by
/// -replacePDFDocumentKeepingConversation:. A page made before its question
/// failed or was cancelled stays (it was already announced).
@property (nonatomic, readonly, copy) NSArray<SKAskWorkPage *> *workPages;
/// YES while a <skim_page> section is open in the stream (the bar says
/// "Making a page…"). -askSessionDidChangeState: is sent when it flips.
@property (nonatomic, readonly, getter=isMakingWorkPage) BOOL makingWorkPage;

/// The newest version of `page`: `page` itself unless a page with the same
/// title has replaced it (or is about to: a version superseded before it was
/// ever shown maps to its successor). Use it for anything that holds a page
/// object ("Claude made:" links, rows). Any page object ever handed out may
/// be passed, also after the conversation was reset (then `page` itself).
- (SKAskWorkPage *)currentVersionOfWorkPage:(SKAskWorkPage *)page;

/// Pages Only mode is in effect: the setting is Pages Only and pages can be
/// typeset (+[SKAskPageTypesetter isAvailable]). KVO-observable, changed on
/// the main thread when the setting changes. The question in flight keeps
/// the mode it was asked in. In this mode every answer's `text` is empty and
/// its citations too: what Claude says is on its pages (`workPages`), and a
/// reply without a page becomes a page made from its text
/// (SKAskWorkPage.madeFromReplyText). A page of such an answer that fails to
/// typeset, and in any mode a new version of a page that fails to typeset,
/// is reported through -askSession:didFailWithError: when no question is in
/// flight, even though -askSession:didFinishAnswer: was already sent for
/// that question (typesetting ends after the answer).
@property (nonatomic, readonly) BOOL pagesOnly;

/// What the session is fetching for Claude right now, short and localized
/// ("Reading pp. 12–30…", "Searching for “entropy”…", "Looking at p. 7…");
/// nil when it is not. -askSessionDidChangeState: is sent when it changes.
/// It is nil once the question has ended: when -askSession:didFinishAnswer:
/// or -askSession:didFailWithError: is sent the reading is over (the state is
/// already Idle). To know what was read, use the answer's readPageIndexes;
/// to know which request failed, the error's SKAskErrorToolRoundKey.
@property (nonatomic, readonly, copy, nullable) NSString *activityDescription;
/// Tool rounds done by the question in flight or just ended (0 when none).
/// It goes up by one as soon as a tool round's calls have been run, before
/// the follow-up request is sent (so while that request is pending it is the
/// number of that request in SKAskErrorToolRoundKey's sense), and does not
/// wait for the follow-up to succeed. It is reset only by the next -ask:,
/// never before -askSession:didFinishAnswer: or -askSession:didFailWithError:
/// is sent, so the delegate can read it there; -cancel leaves it as it is.
@property (nonatomic, readonly) NSUInteger toolRoundCount;

/// The zero-based index of the page the reader is looking at, or NSNotFound
/// (the default) when unknown. A hint, read when -ask: is called: set it
/// right before each -ask: (for example to the index of the PDFView's
/// current page). With it:
///  - questions about "this page", "this section", "here", "explain this",
///    "summarise this" get that page and the pages next to it as passages,
///    and the model is told the page's label;
///  - other questions get passages by relevance as before; a passage on or
///    next to that page is preferred among similar matches;
///  - questions about the whole document ("what is this paper about") always
///    include the document's opening, with or without the hint.
/// Out-of-range values are treated as NSNotFound.
@property (nonatomic) NSUInteger currentPageIndex;

/// Starts building the index if needed, so the first question is fast.
/// Safe to call repeatedly. Does nothing for a locked document (call it
/// again after unlocking). The result is reported through
/// askSession:didFinishIndexingWithError: and progress through
/// askSession:didUpdateIndexingProgress:; the state stays Idle.
- (void)prepare;

/// Forgets the index so the next -prepare or -ask: reads the document again.
/// Call after the document's text may have changed (for example after it was
/// unlocked). An index without text is also forgotten automatically after
/// it has been reported, so a document that was still loading or locked is
/// read again on the next question.
- (void)invalidateIndex;

/// Asks a question. Cancels any question in flight first (without calling
/// didFail for it). An empty or whitespace question is ignored. Problems,
/// including a missing API key or a document without text, are reported
/// through askSession:didFailWithError: on a later turn of the run loop,
/// never from inside -ask:.
- (void)ask:(NSString *)question;

/// Stops the question in flight, if any, including a pending automatic
/// retry. No delegate error is sent; the state returns to Idle. Text already
/// received is not added to `answers`. Background indexing keeps running
/// (the work is kept for the next question); see `indexing`.
- (void)cancel;

/// Cancels and forgets the conversation. Keeps the index.
- (void)resetConversation;

@end

NS_ASSUME_NONNULL_END
