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
}

- (NSString *)nibName {
    return @"LeftSideView";
}

- (void)viewDidLoad {
    [super viewDidLoad];
    
    [sideView setAccessibilityLabel:NSLocalizedString(@"contents pane", @"Accessibility description")];
    
    [button setHelp:NSLocalizedString(@"View Thumbnails", @"Tool tip message") forSegment:SKSidePaneStateThumbnail];
    [button setHelp:NSLocalizedString(@"View Table of Contents", @"Tool tip message") forSegment:SKSidePaneStateOutline];
    [self addAskPagesSegment];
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
    
    // Built in code rather than in LeftSideView.xib: a hand-edited nib cannot
    // be checked without Interface Builder, and this table is styled from the
    // thumbnail table at run time anyway.
    askPagesListController = [[SKAskPagesListController alloc] initWithTemplateTableView:thumbnailTableView];
    [askPagesListController setDelegate:mainController];
}

// Claude's Pages: a third segment drawn like the two from the nib. Its tag is
// its SKLeftSidePaneState, which the nib's selectedTag binding relies on.
- (void)addAskPagesSegment {
    NSInteger segment = [button segmentCount];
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

- (void)setTopInset:(CGFloat)topInset {
    [super setTopInset:topInset];
    [askPagesListController setTopInset:topInset + NSHeight([topBar frame])];
}

- (NSArray *)tableViews {
    // the index of each pane state's table is that state; SKLeftSideFindTableIndex after them
    return [NSArray arrayWithObjects:thumbnailTableView, tocOutlineView, [askPagesListController tableView], findTableView, groupedFindTableView, nil];
}

- (BOOL)requiresAlternateButtonForView:(NSView *)aView {
    return [findTableView isDescendantOf:aView] || [groupedFindTableView isDescendantOf:aView];
}

@end
