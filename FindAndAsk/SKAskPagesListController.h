//
//  SKAskPagesListController.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Claude's pages in the contents pane's third tab: a section pinned above
//  the document's thumbnails, one row per work page, oldest at the top, each
//  a thumbnail of the top of the page (cut to the shape of a Letter page)
//  with its title under it, and a hairline under the last row. Built in code
//  and styled from Skim's own thumbnail table, so it reads as part of it.
//  Main thread only.
//
//  Identifiers for the self-test: SKAskPagesPinnedSection (the section) and
//  SKAskPagesTable (its table).
//

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskPagesListController, SKAskWorkPage, SKTableView;

/// The hairline under the section's rows.
extern const CGFloat SKAskPagesSectionHairlineHeight;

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

/// The pinned section: the list's scroll view over the hairline. Its owner
/// places it and sets its height (at most the content height plus the
/// hairline); the list scrolls inside it when it is shorter.
@property (nonatomic, readonly) NSView *sectionView;
@property (nonatomic, readonly) NSScrollView *scrollView;
@property (nonatomic, readonly) SKTableView *tableView;

/// Height of all rows (the section adds the hairline), and a handler called
/// whenever it may have changed: pages, row heights, column width. It may
/// be called during layout.
@property (nonatomic, readonly) CGFloat contentHeight;
@property (nonatomic, nullable, copy) void (^contentHeightDidChangeHandler)(void);

/// Gives the newest version of a page (the session's
/// -currentVersionOfWorkPage:), so the selection follows a page to the
/// version that replaces it. Without it, a page is its own newest version.
@property (nonatomic, nullable, copy) SKAskWorkPage * (^currentVersionOfPageHandler)(SKAskWorkPage *page);

@property (nonatomic, nullable, weak) id <SKAskPagesListControllerDelegate> delegate;

/// Reloads the list; the selected page stays selected if it is still there.
@property (nonatomic, copy) NSArray<SKAskWorkPage *> *pages;

/// The page changed state (Ready or Failed): new thumbnail and status.
- (void)pageDidChange:(SKAskWorkPage *)page;

/// Selects the page's row and scrolls it into view, without activating it.
/// nil deselects.
- (void)selectPage:(nullable SKAskWorkPage *)page;
@property (nonatomic, nullable, readonly) SKAskWorkPage *selectedPage;

@end

NS_ASSUME_NONNULL_END
