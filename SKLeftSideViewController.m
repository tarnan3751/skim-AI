//
//  SKLeftSideViewController.m
//  Skim
//
//  Created by Christiaan Hofman on 3/28/10.
/*
 This software is Copyright (c) 2010
 Christiaan Hofman. All rights reserved.

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions
 are met:

 - Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

 - Redistributions in binary form must reproduce the above copyright
    notice, this list of conditions and the following disclaimer in
    the documentation and/or other materials provided with the
    distribution.

 - Neither the name of Christiaan Hofman nor the names of any
    contributors may be used to endorse or promote products derived
    from this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
 "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
 LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
 A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
 OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
 SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
 LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
 DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
 THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#import "SKLeftSideViewController.h"
#import "SKMainWindowController.h"
#import "SKMainWindowController_Actions.h"
#import "SKMainWindowController_UI.h"
#import "NSMenu_SKExtensions.h"
#import "NSSegmentedControl_SKExtensions.h"
#import "SKTypeSelectHelper.h"
#import "SKOutlineView.h"
#import "SKTableView.h"
#import "SKGroupedSearchResult.h"
#import "PDFSelection_SKExtensions.h"
#import "PDFPage_SKExtensions.h"
#import "SKImageToolTipContext.h"
#import "SKTopBarView.h"
#import "NSImage_SKExtensions.h"
#import "SKAskPagesListController.h"
#import "SKMainWindowController_AskPages.h"

#define PAGE_COLUMNID      @"page"
#define LABEL_COLUMNID     @"label"
#define RELEVANCE_COLUMNID @"relevance"
#define RESULTS_COLUMNID   @"results"

#define SKDisableTableToolTipsKey @"SKDisableTableToolTips"

#define SKRecentsAutosaveName @"SKRecentPDFSearches"

#define SKThumbnailTableIdentifier @"SKThumbnailTable"

// the main controller's keys the thumbnail table's content is bound to
#define SKThumbnailsKey @"thumbnails"

// The pinned section of Claude's pages: its height is wished for below 490
// (the bar's) and 500 (the window holding its size).
#define ASK_PAGES_SECTION_HEIGHT_PRIORITY 480.0

@implementation SKLeftSideViewController

@synthesize tocOutlineView, thumbnailArrayController, thumbnailTableView, findArrayController, findTableView, groupedFindArrayController, groupedFindTableView, askPagesListController;
@dynamic askPagesTableView;

- (void)dealloc {
    [thumbnailTableView setDelegate:nil];
    [thumbnailTableView setDataSource:nil];
    [findTableView setDelegate:nil];
    [groupedFindTableView setDelegate:nil];
    [groupedFindTableView setDataSource:nil];
    [tocOutlineView setDelegate:nil];
    [tocOutlineView setDataSource:nil];
    [askPagesListController setDelegate:nil];
    [askPagesListController setContentHeightDidChangeHandler:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [NSObject cancelPreviousPerformRequestsWithTarget:self];
}

- (NSString *)nibName {
    return @"LeftSideView";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    
    [sideView setAccessibilityLabel:NSLocalizedString(@"contents pane", @"Accessibility description")];
    
    [button setHelp:NSLocalizedString(@"View Thumbnails", @"Tool tip message") forSegment:SKSidePaneStateThumbnail];
    [button setHelp:NSLocalizedString(@"View Table of Contents", @"Tool tip message") forSegment:SKSidePaneStateOutline];
    [alternateButton setHelp:NSLocalizedString(@"Separate search results", @"Tool tip message") forSegment:SKFindPaneStateSingular];
    [alternateButton setHelp:NSLocalizedString(@"Group search results by page", @"Tool tip message") forSegment:SKFindPaneStateGrouped];
    
    NSMenu *menu = [NSMenu menu];
    NSMenuItem *item;
    [menu addItemWithTitle:NSLocalizedString(@"Whole Words Only", @"Menu item title") action:@selector(toggleWholeWordSearch:) target:mainController];
    [menu addItemWithTitle:NSLocalizedString(@"Ignore Case", @"Menu item title") action:@selector(toggleCaseInsensitiveSearch:) target:mainController];
    item = [NSMenuItem separatorItem];
    [item setTag:NSSearchFieldRecentsTitleMenuItemTag];
    [menu addItem:item];
    [menu addItemWithTitle:NSLocalizedString(@"Recent Searches", @"Menu item title") action:NULL target:nil tag:NSSearchFieldRecentsTitleMenuItemTag];
    [menu addItemWithTitle:@"" action:NULL target:nil tag:NSSearchFieldRecentsMenuItemTag];
    item = [NSMenuItem separatorItem];
    [item setTag:NSSearchFieldRecentsTitleMenuItemTag];
    [menu addItem:item];
    [menu addItemWithTitle:NSLocalizedString(@"Clear Recent Searches", @"Menu item title") action:NULL target:nil tag:NSSearchFieldClearRecentsMenuItemTag];
    [searchField setRecentsAutosaveName:SKRecentsAutosaveName];
    [searchField setSearchMenuTemplate:menu];
    [searchField setPlaceholderString:NSLocalizedString(@"Search", @"placeholder")];
    
    [searchField setAction:@selector(search:)];
    [searchField setTarget:mainController];
    
    [tocOutlineView setStronglyReferencesItems:YES];
    
    [tocOutlineView setAutoresizesOutlineColumn: NO];
    
    [tocOutlineView setDelegate:mainController];
    [tocOutlineView setDataSource:mainController];
    [thumbnailTableView setDelegate:mainController];
    [thumbnailTableView setDataSource:mainController];
    [findTableView setDelegate:mainController];
    [findTableView setDataSource:mainController];
    [groupedFindTableView setDelegate:mainController];
    [groupedFindTableView setDataSource:mainController];
    [[thumbnailTableView menu] setDelegate:mainController];
    [[findTableView menu] setDelegate:mainController];
    [[groupedFindTableView menu] setDelegate:mainController];
    
    [tocOutlineView setDoubleAction:@selector(goToSelectedOutlineItem:)];
    [tocOutlineView setTarget:mainController];
    [findTableView setDoubleAction:@selector(goToSelectedFindResults:)];
    [findTableView setTarget:mainController];
    [groupedFindTableView setDoubleAction:@selector(goToSelectedFindResults:)];
    [groupedFindTableView setTarget:mainController];
    
    [thumbnailTableView setTypeSelectHelper:[SKTypeSelectHelper typeSelectHelperWithMatchOption:SKFullStringMatch]];
    [tocOutlineView setTypeSelectHelper:[SKTypeSelectHelper typeSelectHelperWithMatchOption:SKSubstringMatch]];
    
    NSSortDescriptor *countDescriptor = [[NSSortDescriptor alloc] initWithKey:SKGroupedSearchResultCountKey ascending:NO];
    [groupedFindArrayController setSortDescriptors:@[countDescriptor]];
    
    [thumbnailTableView setDraggingSourceOperationMask:NSDragOperationEvery forLocal:NO];
    
    if (NO == [[NSUserDefaults standardUserDefaults] boolForKey:SKDisableTableToolTipsKey]) {
        [tocOutlineView setHasImageToolTips:YES];
        [findTableView setImageToolTipLayout:SKTableImageToolTipByRow];
        [groupedFindTableView setImageToolTipLayout:SKTableImageToolTipByRow];
    }
    
    // so the self-test can tell it from the pinned list above it
    [thumbnailTableView setIdentifier:SKThumbnailTableIdentifier];
    // a click on the selected thumbnail still leaves an open Claude page for the document
    [thumbnailTableView setTarget:mainController];
    [thumbnailTableView setAction:@selector(askPagesThumbnailTableClicked:)];
    
    // Built in code rather than in LeftSideView.xib: a hand-edited nib cannot
    // be checked without Interface Builder, and this table is styled from the
    // thumbnail table at run time anyway.
    askPagesListController = [[SKAskPagesListController alloc] initWithTemplateTableView:thumbnailTableView];
    [askPagesListController setDelegate:mainController];
    __weak SKLeftSideViewController *weakSelf = self;
    [askPagesListController setContentHeightDidChangeHandler:^{
        [weakSelf scheduleAskPagesSectionUpdate];
    }];
    NSView *sectionView = [askPagesListController sectionView];
    [sectionView setPostsFrameChangedNotifications:YES];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(askPagesSectionFrameDidChange:) name:NSViewFrameDidChangeNotification object:sectionView];
    // Required but satisfiable at height 0, so the section can never ask the
    // pane, and so the window, for room; its content height is only wished for.
    askPagesSectionHeightConstraint = [[sectionView heightAnchor] constraintEqualToConstant:0.0];
    [askPagesSectionHeightConstraint setPriority:ASK_PAGES_SECTION_HEIGHT_PRIORITY];
    [askPagesSectionHeightConstraint setActive:YES];
    // the share of the pane the section may take follows the pane's height
    [sideView setPostsFrameChangedNotifications:YES];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(sideViewFrameDidChange:) name:NSViewFrameDidChangeNotification object:sideView];
    // The document's list keeps its scroller while the pinned list shows one
    // (legacy scrollers only): see -updateThumbnailScrollerMatch.
    thumbnailAutohidesScrollers = [[thumbnailTableView enclosingScrollView] autohidesScrollers];
    thumbnailScrollerMatchesAskPages = NO;
    NSClipView *askPagesClipView = [[askPagesListController scrollView] contentView];
    [askPagesClipView setPostsFrameChangedNotifications:YES];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(askPagesClipViewFrameDidChange:) name:NSViewFrameDidChangeNotification object:askPagesClipView];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(preferredScrollerStyleDidChange:) name:NSPreferredScrollerStyleDidChangeNotification object:nil];
}

- (BOOL)showsAskPagesSegment {
    return [button segmentCount] > SKSidePaneStateAskPages;
}

// A third segment drawn like the two from the nib. Its tag is its
// SKLeftSidePaneState, which the nib's selectedTag binding relies on.
- (void)setShowsAskPagesSegment:(BOOL)flag {
    if (flag == [self showsAskPagesSegment])
        return;
    if (flag == NO) {
        [button setSegmentCount:SKSidePaneStateAskPages];
        return;
    }
    NSInteger segment = SKSidePaneStateAskPages;
    [button setSegmentCount:segment + 1];
    [button setImage:[NSImage imageNamed:SKImageNameAskPagesViewAdorn] forSegment:segment];
    [button setImageScaling:NSImageScaleNone forSegment:segment];
    [button setWidth:[button widthForSegment:SKSidePaneStateThumbnail] forSegment:segment];
    [(NSSegmentedCell *)[button cell] setTag:SKSidePaneStateAskPages forSegment:segment];
    // like -setHelp:forSegment:, without assuming the accessibility children already know the new segment
    NSString *help = NSLocalizedString(@"View Claude's Pages", @"Tool tip message");
    [button setToolTip:help forSegment:segment];
    NSArray *accessibilitySegments = [NSAccessibilityUnignoredDescendant(button) accessibilityChildren];
    if ((NSInteger)[accessibilitySegments count] > segment)
        [[accessibilitySegments objectAtIndex:segment] setAccessibilityLabel:help];
}

- (SKTableView *)askPagesTableView {
    return [askPagesListController tableView];
}

// The nib binds the thumbnail array controller's content to the owner
// controller's selection.thumbnails; this changes only the last key, and
// keeps the object and the options of that binding.
- (void)setThumbnailTableShowsAskPages:(BOOL)flag {
    NSDictionary *info = [thumbnailArrayController infoForBinding:NSContentArrayBinding];
    id observedObject = [info objectForKey:NSObservedObjectKey];
    NSString *keyPath = [info objectForKey:NSObservedKeyPathKey];
    if (observedObject == nil || [keyPath length] == 0)
        return;
    NSString *key = flag ? SKAskThumbnailTableContentsKey : SKThumbnailsKey;
    NSRange lastDot = [keyPath rangeOfString:@"." options:NSBackwardsSearch];
    NSString *newKeyPath = lastDot.location == NSNotFound ? key : [[keyPath substringToIndex:NSMaxRange(lastDot)] stringByAppendingString:key];
    if ([newKeyPath isEqualToString:keyPath])
        return;
    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    [[info objectForKey:NSOptionsKey] enumerateKeysAndObjectsUsingBlock:^(id optionKey, id value, BOOL *stop){
        if (value != [NSNull null])
            [options setObject:value forKey:optionKey];
    }];
    [thumbnailArrayController unbind:NSContentArrayBinding];
    [thumbnailArrayController bind:NSContentArrayBinding toObject:observedObject withKeyPath:newKeyPath options:[options count] ? options : nil];
}

- (NSArray *)tableViews {
    // The thumbnails twice: the third tab shows the real thumbnail table, so
    // everything about it works as in the first. The pinned list is not here:
    // the top inset Skim gives these tables is not for it.
    return [NSArray arrayWithObjects:thumbnailTableView, tocOutlineView, thumbnailTableView, findTableView, groupedFindTableView, nil];
}

#pragma mark Claude's pages section

- (void)displayTableAtIndex:(NSUInteger)idx animate:(BOOL)animate {
    [super displayTableAtIndex:idx animate:animate];
    [self setShowsAskPagesSection:idx == SKSidePaneStateAskPages];
}

- (void)setTopInset:(CGFloat)topInset {
    [super setTopInset:topInset];
    // what the superclass gave every table (title bar and top bar); the section adds to the thumbnails' share
    thumbnailBaseTopInset = topInset + NSHeight([topBar frame]);
    [self updateThumbnailInsetForAskPagesSection];
}

- (void)setShowsAskPagesSection:(BOOL)show {
    NSView *sectionView = [askPagesListController sectionView];
    NSScrollView *thumbnailScrollView = [thumbnailTableView enclosingScrollView];
    NSView *containerView = [thumbnailScrollView superview];
    if (sectionView == nil)
        return;
    if (show && containerView && [sectionView superview] != containerView) {
        [sectionView removeFromSuperview];
        [containerView addSubview:sectionView positioned:NSWindowAbove relativeTo:thumbnailScrollView];
        // right under the pane's top bar, across the thumbnails, which scroll under it
        askPagesSectionConstraints = @[
            [[sectionView leadingAnchor] constraintEqualToAnchor:[thumbnailScrollView leadingAnchor]],
            [[thumbnailScrollView trailingAnchor] constraintEqualToAnchor:[sectionView trailingAnchor]],
            [[sectionView topAnchor] constraintEqualToAnchor:[topBar bottomAnchor]],
            // never past the bottom of the pane, which it may fill
            [[sideView bottomAnchor] constraintGreaterThanOrEqualToAnchor:[sectionView bottomAnchor]]];
        [NSLayoutConstraint activateConstraints:askPagesSectionConstraints];
        [askPagesListController updateColumnsFromTemplate];
        [self updateAskPagesSectionHeight];
        // its real height, before the thumbnails' inset is taken from it
        [containerView layoutSubtreeIfNeeded];
        // back in the pane: the rows are made again where the table now is
        // (after leaving the tab and coming back the section showed none)
        [askPagesListController reloadRows];
        [askPagesListController settleScrollPosition];
    } else if (show == NO && [sectionView superview]) {
        [NSLayoutConstraint deactivateConstraints:askPagesSectionConstraints];
        askPagesSectionConstraints = nil;
        [sectionView removeFromSuperview];
    }
    [self updateThumbnailInsetForAskPagesSection];
    [self scheduleThumbnailScrollerMatch];
}

// The reader's rule: no more of Claude's rows at a time than the document
// has pages, whole, with the hairline and the thumbnails under them. More
// than the pane can show: the whole pane under the top bar, scrolling, with
// no hairline and no sliver of thumbnails (they are one tab away). The
// required constraint keeps it inside the pane if the pane shrinks first.
- (void)updateAskPagesSectionHeight {
    NSRect topBarRect = [sideView convertRect:[topBar bounds] fromView:topBar];
    CGFloat available = [sideView isFlipped] ? NSHeight([sideView bounds]) - NSMaxY(topBarRect) : NSMinY(topBarRect) - NSMinY([sideView bounds]);
    available = fmax(0.0, floor(available));
    CGFloat rowsHeight = [askPagesListController preferredHeightWithMaximumHeight:fmax(0.0, available - SKAskPagesSectionHairlineHeight)];
    BOOL fillsPane = rowsHeight > 0.0 && rowsHeight + SKAskPagesSectionHairlineHeight >= available - 0.5;
    [askPagesListController setShowsHairline:fillsPane == NO];
    CGFloat height = rowsHeight <= 0.0 ? 0.0 : fillsPane ? available : rowsHeight + SKAskPagesSectionHairlineHeight;
    [askPagesSectionHeightConstraint setConstant:height];
}

- (void)sideViewFrameDidChange:(NSNotification *)notification {
    if ([[askPagesListController sectionView] superview])
        [self scheduleAskPagesSectionUpdate];
}

// The list reports changes from inside layout passes; constraints and insets
// change after them.
- (void)scheduleAskPagesSectionUpdate {
    if (askPagesSectionUpdateScheduled)
        return;
    askPagesSectionUpdateScheduled = YES;
    [self performSelector:@selector(scheduledAskPagesSectionUpdate) withObject:nil afterDelay:0.0 inModes:@[NSRunLoopCommonModes]];
}

- (void)scheduledAskPagesSectionUpdate {
    askPagesSectionUpdateScheduled = NO;
    [self updateAskPagesSectionHeight];
    // the rows' scroll position once the height is real, not before
    NSView *sectionView = [askPagesListController sectionView];
    if ([sectionView superview]) {
        [[sectionView superview] layoutSubtreeIfNeeded];
        [askPagesListController settleScrollPosition];
    }
    [self scheduleThumbnailScrollerMatch];
}

- (void)askPagesSectionFrameDidChange:(NSNotification *)notification {
    if (askPagesSectionUpdateScheduled == NO) {
        // also deferred: the frame changes inside a layout pass
        [self performSelector:@selector(updateThumbnailInsetForAskPagesSection) withObject:nil afterDelay:0.0 inModes:@[NSRunLoopCommonModes]];
    }
}

// Like the top bar, the section lies over the thumbnails: their top inset
// grows by its height, so the first thumbnail is fully visible at the top.
- (void)updateThumbnailInsetForAskPagesSection {
    NSScrollView *scrollView = [thumbnailTableView enclosingScrollView];
    NSView *sectionView = [askPagesListController sectionView];
    if (scrollView == nil)
        return;
    CGFloat extra = [sectionView superview] ? NSHeight([sectionView frame]) : 0.0;
    NSEdgeInsets insets = [scrollView contentInsets];
    CGFloat newTop = thumbnailBaseTopInset + extra;
    if (fabs(insets.top - newTop) < 0.5)
        return;
    NSClipView *clipView = [scrollView contentView];
    CGFloat oldTop = insets.top;
    insets.top = newTop;
    [scrollView setAutomaticallyAdjustsContentInsets:NO];
    [scrollView setContentInsets:insets];
    // what showed just below the old inset shows just below the new one: at
    // the top the first row stays whole, elsewhere a revealed row stays clear
    // of the section (the pane does not move by itself, it only makes room)
    if ([clipView isFlipped]) {
        NSRect bounds = [clipView bounds];
        bounds.origin.y -= newTop - oldTop;
        [clipView scrollToPoint:[clipView constrainBoundsRect:bounds].origin];
        [scrollView reflectScrolledClipView:clipView];
    }
}

#pragma mark The two lists as wide as each other

// With legacy scrollers a list that scrolls is narrower by its scroller.
// When the pinned list scrolls and the document's list below it does not
// (a short document), the document's thumbnails are wider and sit further
// right than Claude's. So, while the section shows, the scrollers are
// legacy and the pinned list shows its scroller, the document's scroll view
// shows its scroller too, inactive: both clips are then as wide, the
// thumbnail table's columns follow its clip, and the pinned list copies
// them. In every other state the thumbnail scroll view is as the nib made
// it. With the same geometry a second evaluation changes nothing: forcing
// the document's scroller changes no height in the pinned list.

- (void)scheduleThumbnailScrollerMatch {
    if (thumbnailScrollerMatchScheduled)
        return;
    thumbnailScrollerMatchScheduled = YES;
    [self performSelector:@selector(updateThumbnailScrollerMatch) withObject:nil afterDelay:0.0 inModes:@[NSRunLoopCommonModes]];
}

- (void)updateThumbnailScrollerMatch {
    thumbnailScrollerMatchScheduled = NO;
    NSScrollView *thumbnailScrollView = [thumbnailTableView enclosingScrollView];
    NSScrollView *askPagesScrollView = [askPagesListController scrollView];
    NSView *sectionView = [askPagesListController sectionView];
    BOOL match = NO;
    if (thumbnailScrollView && askPagesScrollView && [sectionView superview] && [sectionView window] &&
        [sectionView isHiddenOrHasHiddenAncestor] == NO && [mainController leftSidePaneIsOpen] &&
        [askPagesScrollView scrollerStyle] == NSScrollerStyleLegacy && [thumbnailScrollView scrollerStyle] == NSScrollerStyleLegacy &&
        [askPagesScrollView hasVerticalScroller]) {
        // from the geometry after layout, not from the scroller's hidden flag
        NSView *documentView = [askPagesScrollView documentView];
        NSClipView *clipView = [askPagesScrollView contentView];
        match = documentView && NSHeight([documentView frame]) > NSHeight([clipView bounds]) + 0.5;
    }
    if (match == thumbnailScrollerMatchesAskPages)
        return;
    thumbnailScrollerMatchesAskPages = match;
    [thumbnailScrollView setAutohidesScrollers:match ? NO : thumbnailAutohidesScrollers];
    // The scroller only shows or goes when the scroll view next works out
    // its scrollers, and nothing else is sure to ask for that (on one Mac
    // run the setting was made and the scroller stayed hidden): ask now.
    [thumbnailScrollView reflectScrolledClipView:[thumbnailScrollView contentView]];
    [thumbnailScrollView tile];
    [thumbnailScrollView setNeedsLayout:YES];
}

- (void)askPagesClipViewFrameDidChange:(NSNotification *)notification {
    [self scheduleThumbnailScrollerMatch];
}

- (void)preferredScrollerStyleDidChange:(NSNotification *)notification {
    [self scheduleThumbnailScrollerMatch];
}

- (BOOL)requiresAlternateButtonForView:(NSView *)aView {
    return [findTableView isDescendantOf:aView] || [groupedFindTableView isDescendantOf:aView];
}

@end
