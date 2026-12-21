//
//  SKAskPageOverlayView.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Shows one work page over the PDF, inside the main window: a slim header
//  (title, "Save as PDF…", close) above the typeset page in a PDF view
//  (continuous, scaled to the width, text selectable), or, for a page that
//  could not be typeset, its source as text. Its owner pins its left, right
//  and bottom edges to the PDF area with required constraints and keeps its
//  top below the title bar and the bars over the PDF; nothing in it has an
//  intrinsic size above priority 480, so it can never resize the window.
//
//  Identifiers for the self-test: SKAskPageOverlay (this view),
//  SKAskPageOverlayTitle, SKAskPageOverlayPDFView, SKAskPageOverlayTextView,
//  SKAskPageOverlayCloseButton.
//
//  Writes nothing anywhere, except the file the reader picks in the save
//  panel of "Save as PDF…".
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskPageOverlayView, SKAskWorkPage;

@protocol SKAskPageOverlayViewDelegate <NSObject>
/// The close button, or Esc with the focus in the overlay.
- (void)askPageOverlayViewDidClose:(SKAskPageOverlayView *)overlayView;
@end

@interface SKAskPageOverlayView : NSView

@property (nonatomic, nullable, weak) id <SKAskPageOverlayViewDelegate> delegate;

/// The page shown. Setting the page already shown only refreshes it (for a
/// change of state); nil releases the typeset document.
@property (nonatomic, nullable, strong) SKAskWorkPage *page;

/// What should have the focus while the overlay shows.
@property (nonatomic, readonly) NSView *preferredFirstResponder;

@end

NS_ASSUME_NONNULL_END
