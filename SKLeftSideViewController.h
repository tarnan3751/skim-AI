//
//  SKLeftSideViewController.h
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

#import <Cocoa/Cocoa.h>
#import "SKSideViewController.h"

NS_ASSUME_NONNULL_BEGIN

@class SKOutlineView, SKTableView, SKAskPagesListController;

// -tableViews holds the table shown for each SKLeftSidePaneState at the
// state's index (Claude's Pages shows the thumbnails, under the pinned
// section of Claude's pages), then the two find tables from here on.
#define SKLeftSideFindTableIndex 3

@interface SKLeftSideViewController : SKSideViewController {
    SKOutlineView *tocOutlineView;
    
    NSArrayController *thumbnailArrayController;
    SKTableView *thumbnailTableView;
    
    NSArrayController *findArrayController;
    SKTableView *findTableView;
    
    NSArrayController *groupedFindArrayController;
    SKTableView *groupedFindTableView;
    
    SKAskPagesListController *askPagesListController;
    NSLayoutConstraint *askPagesSectionHeightConstraint;
    NSArray<NSLayoutConstraint *> *askPagesSectionConstraints;
    CGFloat thumbnailBaseTopInset;
    BOOL askPagesSectionUpdateScheduled;
    // the thumbnail scroll view's autohidesScrollers as the nib made it, and
    // whether it is kept showing its scroller to match the pinned list's
    BOOL thumbnailAutohidesScrollers;
    BOOL thumbnailScrollerMatchesAskPages;
    BOOL thumbnailScrollerMatchScheduled;
}

@property (nonatomic, nullable, strong) IBOutlet NSArrayController *findArrayController;
@property (nonatomic, nullable, strong) IBOutlet NSArrayController *groupedFindArrayController;
@property (nonatomic, nullable, strong) IBOutlet NSArrayController *thumbnailArrayController;
@property (nonatomic, nullable, strong) IBOutlet SKOutlineView *tocOutlineView;
@property (nonatomic, nullable, strong) IBOutlet SKTableView *thumbnailTableView;
@property (nonatomic, nullable, strong) IBOutlet SKTableView *findTableView;
@property (nonatomic, nullable, strong) IBOutlet SKTableView *groupedFindTableView;

/// Claude's pages, pinned above the thumbnails in the third tab; built in
/// code when the view loads.
@property (nonatomic, nullable, readonly) SKAskPagesListController *askPagesListController;
@property (nonatomic, nullable, readonly) SKTableView *askPagesTableView;

/// The third segment exists only while Claude has made pages. Switch the pane
/// away from SKSidePaneStateAskPages before removing it.
@property (nonatomic) BOOL showsAskPagesSegment;

/// Claude's pages After the Last Page: the thumbnail table's rows come from
/// the main controller's askThumbnailTableContents (the document's thumbnails,
/// then Claude's pages) instead of its thumbnails. NO binds it back to the
/// thumbnails, as in the nib. Does nothing when it already is so.
- (void)setThumbnailTableShowsAskPages:(BOOL)flag;

/// With legacy scrollers, while the pinned section shows and its list shows
/// its vertical scroller, the thumbnail scroll view shows its own too
/// (autohidesScrollers NO), so both lists are as wide and their thumbnails
/// and numbers line up; otherwise it is as the nib made it. Re-evaluated on
/// the next turn of the run loop. Call when the pane opens or closes.
- (void)scheduleThumbnailScrollerMatch;

@end

NS_ASSUME_NONNULL_END
