//
//  SKAskPagesListController.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  "Claude's Pages", the third tab of the contents pane: one row per work
//  page, oldest at the top, each a thumbnail of the top of the page (cut to
//  the shape of a Letter page) with its title under it. Built in code and
//  styled from Skim's own thumbnail table, so it looks like the tab beside it.
//  Main thread only.
//
//  Identifiers for the self-test: SKAskPagesTable (the table) and
//  SKAskPagesEmptyLabel (shown while there are no pages).
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskPagesListController, SKAskWorkPage, SKTableView;

@protocol SKAskPagesListControllerDelegate <NSObject>
/// The reader picked a row: a click (also on the row already selected), a
/// selection made with the keyboard, or Return. Never sent for a selection
/// made through -selectPage: or -setPages:.
- (void)askPagesListController:(SKAskPagesListController *)controller activatePage:(SKAskWorkPage *)page;
@end

@interface SKAskPagesListController : NSObject

/// The table copies its look (highlight style, background, spacing) from
/// `templateTableView`, Skim's thumbnail table.
- (instancetype)initWithTemplateTableView:(nullable NSTableView *)templateTableView NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// What the side pane swaps in, like the scroll views of LeftSideView.xib.
@property (nonatomic, readonly) NSScrollView *scrollView;
@property (nonatomic, readonly) SKTableView *tableView;

@property (nonatomic, nullable, weak) id <SKAskPagesListControllerDelegate> delegate;

/// Reloads the list; the selected page stays selected if it is still there.
@property (nonatomic, copy) NSArray<SKAskWorkPage *> *pages;

/// The page changed state (Ready or Failed): new thumbnail and status.
- (void)pageDidChange:(SKAskWorkPage *)page;

/// Selects the page's row and scrolls it into view, without activating it.
/// nil deselects.
- (void)selectPage:(nullable SKAskWorkPage *)page;
@property (nonatomic, nullable, readonly) SKAskWorkPage *selectedPage;

/// The part of the scroll view's top hidden under the title bar and the
/// pane's top bar, so the empty-state label is centred in what is visible.
- (void)setTopInset:(CGFloat)topInset;

@end

NS_ASSUME_NONNULL_END
