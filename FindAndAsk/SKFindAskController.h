//
//  SKFindAskController.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  The Find and Ask bar: a strip like the find bar (question field, Ask/Stop,
//  Done) with an answer area hanging below it that overlays the PDF.
//  Built in code. Main thread only.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class PDFDocument, SKAskCitation;
@protocol SKFindAskControllerDelegate;

@interface SKFindAskController : NSViewController

- (instancetype)initWithPDFDocument:(nullable PDFDocument *)document NS_DESIGNATED_INITIALIZER;
- (instancetype)initWithNibName:(nullable NSNibName)nibNameOrNil bundle:(nullable NSBundle *)nibBundleOrNil NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, nullable, weak) id <SKFindAskControllerDelegate> delegate;

/// The document questions are about. Setting a different document cancels
/// work in flight and clears the conversation.
@property (nonatomic, nullable, strong) PDFDocument *PDFDocument;

/// Like -[SKFindController topConstraint]: the bar's top relative to the
/// controller's view, animated from -height to 0 to slide the bar in.
@property (nonatomic, readonly) NSLayoutConstraint *topConstraint;

/// Height of the strip, the part that takes space from the PDF like the find
/// bar does (36). The answer area below it overlays the PDF.
@property (nonatomic, readonly) CGFloat height;

/// The strip. When the PDF is laid out below the bar instead of under it,
/// pin it to the strip's bottom, not to the view's.
@property (nonatomic, readonly) NSView *stripView;

/// The question field, to focus and select.
@property (nonatomic, readonly) NSSearchField *questionField;

/// Call after adding the view to the window, like -[SKFindController didAddFindBar].
- (void)didAddFindAskBar;

/// Call right before the view is removed. With `animate` YES, call it inside
/// the NSAnimationContext group that slides the bar out, so the answer area
/// collapses along with it. Stops an answer in flight.
- (void)willRemoveFindAskBarAnimating:(BOOL)animate;

/// Done button. Asks the delegate to remove the bar.
- (IBAction)remove:(nullable id)sender;

/// Cancels all work. Call when the window closes.
- (void)invalidate;

@end


@protocol SKFindAskControllerDelegate <NSObject>
/// Remove the bar from the window. Return NO if that is not possible now.
- (BOOL)removeFindAskController;
/// Go to the citation's page and select the cited passage.
- (void)findAskController:(SKFindAskController *)controller revealCitation:(SKAskCitation *)citation;
@end

NS_ASSUME_NONNULL_END
