//
//  SKAskTextChunker.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class SKAskChunk;

// Chunk sizes are measured in "size units": one unit per non-whitespace UTF-16
// code unit plus one per run of whitespace. This is language independent
// (scripts without spaces still get sensible chunks) and tracks the token
// estimate closely. English prose averages about 6 units per word, so:
extern const NSUInteger SKAskChunkTargetUnits;   // 1200 units, about 200 words
extern const NSUInteger SKAskChunkMinimumUnits;  //  800 units, about 130 words
extern const NSUInteger SKAskChunkMaximumUnits;  // 1600 units, about 270 words
extern const NSUInteger SKAskChunkOverlapUnits;  //  220 units, about 35 words (1-2 sentences)

/// Pure Foundation. Splits page strings into chunks at paragraph and sentence
/// boundaries. Every chunk range lies inside one page and its text is exactly
/// the page substring at that range; ranges start and end on non-whitespace
/// and never cut a composed character sequence.
@interface SKAskTextChunker : NSObject

/// All chunks of a document, numbered in document order. Returns nil only when
/// `shouldCancel` returned YES. Labels default to page index + 1.
+ (nullable NSArray<SKAskChunk *> *)chunksForPageStrings:(NSArray<NSString *> *)pageStrings
                                              pageLabels:(nullable NSArray<NSString *> *)pageLabels
                                            shouldCancel:(nullable BOOL (^)(void))shouldCancel;

/// Chunk ranges (NSValue ranges) of one page with the default sizes.
+ (NSArray<NSValue *> *)chunkRangesForPageString:(NSString *)pageString;

/// Chunk ranges with explicit sizes (in size units), mainly for tests.
+ (NSArray<NSValue *> *)chunkRangesForPageString:(NSString *)pageString
                                     targetUnits:(NSUInteger)targetUnits
                                    minimumUnits:(NSUInteger)minimumUnits
                                    maximumUnits:(NSUInteger)maximumUnits
                                    overlapUnits:(NSUInteger)overlapUnits;

/// Heuristic sentence ranges (NSValue ranges, trimmed of whitespace, in
/// order). A paragraph break always ends a sentence. Never uses linguistic
/// frameworks.
+ (NSArray<NSValue *> *)sentenceRangesInString:(NSString *)string;

/// Size of a string in size units (see above).
+ (NSUInteger)sizeUnitsOfString:(NSString *)string;

@end

NS_ASSUME_NONNULL_END
