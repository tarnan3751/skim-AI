//
//  SKAskPageOverlayView.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Shows one work page over the PDF, inside the main window, the way the
//  document shows its pages: no chrome of its own, the typeset sheet in a PDF
//  view on the document view's ground, with its page breaks and shadow, at
//  its zoom (-matchDocumentView:), text selectable; for a page still being
//  typeset a quiet spinner, for one that could not be typeset its source as
//  text, both on that ground. Its owner pins its left, right and bottom edges
//  to the PDF area with required constraints and keeps its top below the
//  title bar and the bars over the PDF; nothing in it has an intrinsic size
//  above priority 480 and nothing can go below a height of 0, so it can
//  never resize the window.
//
//  Identifiers for the self-test: SKAskPageOverlay (this view),
//  SKAskPageOverlayPDFView, SKAskPageOverlayTextView.
//
//  Writes nothing anywhere.
//

#import <Cocoa/Cocoa.h>
#import <Quartz/Quartz.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskPageOverlayView, SKAskWorkPage;

@protocol SKAskPageOverlayViewDelegate <NSObject>
/// Esc with the focus in the overlay.
- (void)askPageOverlayViewDidClose:(SKAskPageOverlayView *)overlayView;
/// A click on a page reference such as (p. 12): the zero-based index of a
/// page of the document, always below documentPageCount.
- (void)askPageOverlayView:(SKAskPageOverlayView *)overlayView didClickDocumentPageAtIndex:(NSUInteger)pageIndex;
@end

@interface SKAskPageOverlayView : NSView

@property (nonatomic, nullable, weak) id <SKAskPageOverlayViewDelegate> delegate;

/// The page shown, from its top. Setting the page already shown only
/// refreshes it (for a change of state); nil releases the typeset document.
@property (nonatomic, nullable, strong) SKAskWorkPage *page;

/// Shows a new version of the page shown, at the reader's place in the old
/// one (the same distance below the top of the page, as far as the new
/// version reaches); held there until the reader scrolls.
- (void)replacePage:(SKAskWorkPage *)newPage;

/// Pages of the document the page's references (workPage.pageLinks) may go
/// to; a reference to any other page is plain text: no cursor, no click.
@property (nonatomic) NSUInteger documentPageCount;

/// The document's PDF view's ground, page breaks, interpolation and zoom
/// (auto-scaling, or its scale factor), for the page to look like a page of
/// the document. Call when showing a page and when the document's zoom changes.
- (void)matchDocumentView:(PDFView *)documentView;

/// The PDF view the typeset page is shown in.
@property (nonatomic, readonly) PDFView *pageView;

/// What should have the focus while the overlay shows.
@property (nonatomic, readonly) NSView *preferredFirstResponder;

@end

NS_ASSUME_NONNULL_END
