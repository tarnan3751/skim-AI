//
//  SKAskDocumentMap.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Most outline entries listed in the map; the rest are summarised.
extern const NSUInteger SKAskMaximumMapOutlineEntries;   // 300
/// Deepest outline level listed in the map.
extern const NSUInteger SKAskMaximumMapOutlineDepth;     // 4
/// Longest map text, in characters (about 3,000 tokens).
extern const NSUInteger SKAskMaximumMapLength;           // 7500

/// One outline entry (a section) with the pages it covers.
@interface SKAskOutlineEntry : NSObject
- (instancetype)initWithIdentifier:(NSString *)identifier title:(NSString *)title depth:(NSUInteger)depth
                    firstPageIndex:(NSUInteger)firstPageIndex lastPageIndex:(NSUInteger)lastPageIndex NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
/// "s1", "s2.3": the position in the outline tree, 1-based.
@property (nonatomic, readonly, copy) NSString *identifier;
@property (nonatomic, readonly, copy) NSString *title;
/// 1 for top-level entries.
@property (nonatomic, readonly) NSUInteger depth;
/// Zero-based, inclusive.
@property (nonatomic, readonly) NSUInteger firstPageIndex;
@property (nonatomic, readonly) NSUInteger lastPageIndex;
@end

/// What Claude is told about the document as a whole: its pages, their
/// printed labels where they differ from the position, and the outline with
/// section ids and page ranges. Pure Foundation, immutable.
///
/// Page numbers in the map and the tools are 1-based positions in the file.
@interface SKAskDocumentMap : NSObject

/// `pageLabels[i]` is the label of page i (nil or shorter: position).
/// `outline`: top-level nodes, each a dictionary with @"title" (NSString),
/// @"page" (NSNumber, zero-based page index; absent when the entry has no
/// destination) and @"children" (NSArray of nodes). Entries without a page
/// take their first descendant's; entries with none at all are left out.
- (instancetype)initWithPageCount:(NSUInteger)pageCount
                       pageLabels:(nullable NSArray<NSString *> *)pageLabels
                          outline:(nullable NSArray<NSDictionary *> *)outline NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) NSUInteger pageCount;
/// Every usable outline entry in outline order (depth-first), uncapped.
@property (nonatomic, readonly, copy) NSArray<SKAskOutlineEntry *> *outlineEntries;
@property (nonatomic, readonly) BOOL hasOutline;

- (nullable SKAskOutlineEntry *)entryWithIdentifier:(NSString *)identifier;
/// The label shown to the reader for a page (the position when none).
- (NSString *)labelForPageIndex:(NSUInteger)pageIndex;
/// "12", or "12 (printed iv)" when the label differs.
- (NSString *)describePageIndex:(NSUInteger)pageIndex;

/// The map as sent to Claude, inside <document_map> tags, within
/// SKAskMaximumMapLength (saying so when cut). `readerPageIndex`: the
/// reader's page, or NSNotFound.
- (NSString *)textWithReaderPageIndex:(NSUInteger)readerPageIndex;

@end

NS_ASSUME_NONNULL_END
