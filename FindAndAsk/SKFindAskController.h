//
//  SKFindAskController.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  The Find and Ask bar: the Find bar's own strip (FindBar.xib, with "Ask"
//  where it says "Find" and one ask/stop segment where it has previous/next)
//  with an answer panel hanging below it that overlays the PDF.
//  Built in code (view tree in SKFindAskController.m). Main thread only.
//
//  Views carry NSUserInterfaceItemIdentifiers for the self-test: SKAskBar
//  (the view), SKAskStrip, SKAskStatusLabel, SKAskSpinner, SKAskQuestionField,
//  SKAskAskButton (the one-segment ask/stop control), SKAskDoneButton,
//  SKAskResizeHandle (the answer
//  panel's bottom edge), SKAskAnswerArea (hidden with height
//  0 when empty) and SKAskAnswerTextView.
//
//  An answer keeps streaming while the bar is hidden. Only Stop, Esc while
//  answering, a new question, New Conversation, another document and
//  -invalidate stop it.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class PDFDocument, SKAskCitation, SKAskSession, SKAskWorkPage;
@protocol SKFindAskControllerDelegate;

@interface SKFindAskController : NSViewController

- (instancetype)initWithPDFDocument:(nullable PDFDocument *)document NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSNibName)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, nullable, weak) id <SKFindAskControllerDelegate> delegate;

/// The conversation's session, for the pages pane (its workPages and
/// SKAskSessionWorkPagesDidChangeNotification). Never nil; the same object
/// for the controller's life.
@property (nonatomic, readonly) SKAskSession *session;

/// The document questions are about. Setting a different document cancels
/// work in flight and clears the conversation.
@property (nonatomic, nullable, strong) PDFDocument *PDFDocument;

/// The same file was read again (reloaded from disk, reverted): stops an
/// answer in flight, keeps the transcript and reads the new text. With no
/// document before, the same as setting PDFDocument.
- (void)setReloadedPDFDocument:(nullable PDFDocument *)document;

/// The document was unlocked: reads its text again.
- (void)documentDidUnlock;

/// Like -[SKFindController topConstraint]: the strip's top relative to the
/// controller's view, animated from -height to 0 to slide the bar in. The
/// answer panel hangs from the strip and moves with it.
@property (nonatomic, readonly) NSLayoutConstraint *topConstraint;

/// Height of the strip, the part that takes space from the PDF like the find
/// bar does (36). The answer area below it overlays the PDF.
@property (nonatomic, readonly) CGFloat height;

/// The strip. When the PDF is laid out below the bar instead of under it,
/// pin it to the strip's bottom, not to the view's.
@property (nonatomic, readonly) NSView *stripView;

/// The answer panel while it shows something, otherwise nil. It overlays the
/// PDF, so a passage revealed from a citation should be scrolled clear of it.
@property (nonatomic, nullable, readonly) NSView *answerView;

/// The question field, to focus and select.
@property (nonatomic, readonly) NSSearchField *questionField;

/// Call after adding the view to the window, like -[SKFindController didAddFindBar].
- (void)didAddFindAskBar;

/// Call right before the view is removed. With `animate` YES, call it inside
/// the NSAnimationContext group that slides the bar out: the answer panel
/// keeps its height, slides with the strip and fades out. The transcript is
/// kept for the next time the bar is shown; an answer in flight keeps
/// streaming into it.
- (void)willRemoveFindAskBarAnimating:(BOOL)animate;

/// Done button: asks the delegate to remove the bar. An answer in flight
/// keeps streaming.
- (IBAction)remove:(nullable id)sender;

/// Esc: stops an answer in flight, otherwise closes the bar.
- (void)cancelOperation:(nullable id)sender;

/// Cancels all work. Call when the window closes.
- (void)invalidate;

@end


@protocol SKFindAskControllerDelegate <NSObject>
/// Remove the bar from the window. Return NO if that is not possible now.
- (BOOL)removeFindAskController;
/// Go to the citation's page and select the cited passage.
- (void)findAskController:(SKFindAskController *)controller revealCitation:(SKAskCitation *)citation;
@optional
/// The zero-based index of the page the reader is on, or NSNotFound. Asked
/// right before each question is sent.
- (NSUInteger)currentPageIndexForFindAskController:(SKFindAskController *)controller;
/// Show a page Claude made over the PDF (a "Claude made:" link was clicked).
/// Never called for a page that is still being typeset; a Failed page is
/// passed too, so its text can be shown.
- (void)findAskController:(SKFindAskController *)controller showWorkPage:(SKAskWorkPage *)page;
@end

NS_ASSUME_NONNULL_END
