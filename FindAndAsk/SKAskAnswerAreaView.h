//
//  SKAskAnswerAreaView.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  The views of the Find and Ask bar's answer panel, the part that hangs below
//  the strip and overlays the PDF. Main thread only.
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

/// The transcript's text view. Leaves the Find menu actions to the window
/// controller (like SKFieldEditor) and passes Esc up the responder chain.
@interface SKAskAnswerTextView : NSTextView
@end

/// A soft shadow along the bottom edge of the answer panel. Ignores clicks.
@interface SKAskShadowView : NSView
@end

@class SKAskResizeHandle;

/// Reports drags of the resize handle. The handle never changes any size
/// itself: the delegate turns the drag into the panel's height.
@protocol SKAskResizeHandleDelegate <NSObject>
- (void)resizeHandleDidBeginDragging:(SKAskResizeHandle *)handle;
/// `distance` is how far the mouse moved since the drag began, in points;
/// positive downward (a taller panel).
- (void)resizeHandle:(SKAskResizeHandle *)handle didDragByDistance:(CGFloat)distance;
- (void)resizeHandleDidEndDragging:(SKAskResizeHandle *)handle;
- (void)resizeHandleWasDoubleClicked:(SKAskResizeHandle *)handle;
@end

/// A thin strip along the bottom edge of the answer panel with an up-down
/// resize cursor and a small grip ("SKAskResizeHandle").
@interface SKAskResizeHandle : NSView
@property (nonatomic, nullable, weak) id <SKAskResizeHandleDelegate> delegate;
@property (nonatomic, readonly, getter=isDragging) BOOL dragging;
@end

/// The answer panel: an opaque text background, a bottom separator, and a
/// scroll view holding the transcript in a column at most 620 points wide.
///
/// Every view it creates uses Auto Layout, except the text view, which is the
/// scroll view's frame-managed document view. It lays out correctly at any
/// height, including 0. Its height is set from outside (one constraint).
@interface SKAskAnswerAreaView : NSView

@property (nonatomic, readonly) NSScrollView *scrollView;
@property (nonatomic, readonly) SKAskAnswerTextView *textView;
/// The transcript. It is what the text view shows, unless another storage is
/// shown with -showTextStorage: (Pages Only mode shows just an error notice);
/// it keeps being written to either way, without being laid out.
@property (nonatomic, readonly) NSTextStorage *textStorage;
/// What the text view shows now: textStorage or the one passed to -showTextStorage:.
@property (nonatomic, readonly) NSTextStorage *displayedTextStorage;
/// Shows `storage` in the text view in place of what it shows now (nil: the
/// transcript again). The layout manager moves to it, so the storage that is
/// not shown has none and costs no layout.
- (void)showTextStorage:(nullable NSTextStorage *)storage;
@property (nonatomic, readonly) SKAskResizeHandle *resizeHandle;

/// Sets the text column's width from the scroll view's width. Returns YES if
/// it changed (the text then needs measuring again).
- (BOOL)updateTextContainerWidth;

/// Lays out all of the text at the text view's current width, sizes the text
/// view to fit it, and returns the height the panel needs to show all of it
/// without scrolling. 0 when there is no text.
- (CGFloat)layOutTextAndReturnFittingHeight;

/// The least height the panel can be dragged to: just the resize handle
/// (6 points), so it can always be dragged open again. No text has to show.
@property (nonatomic, readonly) CGFloat minimumHeight;

/// Call after the panel's height changes: below the text's top and bottom
/// insets no text can show, so the scroll view is hidden there (no sliver of
/// a line, no scroller under the handle). It keeps its scroll position.
- (void)updateForHeight:(CGFloat)height;

/// YES when the end of the text is visible (within a couple of points).
@property (nonatomic, readonly, getter=isScrolledToBottom) BOOL scrolledToBottom;

/// Scrolls so the end of the text is visible, without animation.
- (void)scrollToBottom;

/// Scrolls up or down by a page (Page Up / Page Down from the question field).
- (void)scrollAnswerPageUp:(BOOL)up;

@end

NS_ASSUME_NONNULL_END
