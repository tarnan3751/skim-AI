//
//  SKAskChunk.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One retrievable passage of a document. Immutable.
///
/// Invariants every producer must keep:
///  - a chunk never spans pages;
///  - `text` is exactly `[pageString substringWithRange:pageRange]` for the
///    string of page `pageIndex` (no trimming, no normalisation), so a range
///    inside `text` maps back to the page by adding `pageRange.location`.
@interface SKAskChunk : NSObject

- (instancetype)initWithChunkIndex:(NSUInteger)chunkIndex
                         pageIndex:(NSUInteger)pageIndex
                         pageRange:(NSRange)pageRange
                              text:(NSString *)text
                         pageLabel:(nullable NSString *)pageLabel NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Position in the owning index's `chunks` array.
@property (nonatomic, readonly) NSUInteger chunkIndex;
/// Zero-based page index.
@property (nonatomic, readonly) NSUInteger pageIndex;
/// Range of `text` in the page's string, in UTF-16 units.
@property (nonatomic, readonly) NSRange pageRange;
@property (nonatomic, readonly, copy) NSString *text;
/// Label to show to the user ("iv", "12"). Never nil: falls back to pageIndex + 1.
@property (nonatomic, readonly, copy) NSString *pageLabel;

@end

NS_ASSUME_NONNULL_END
