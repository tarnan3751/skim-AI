//
//  SKAskEmbedding.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A text embedding model, as used by SKAskDocumentIndex. Pure Foundation so
/// the index (and its tests, with a fake) do not depend on NaturalLanguage.
@protocol SKAskEmbedding <NSObject>

/// Number of float components in every vector.
@property (nonatomic, readonly) NSUInteger dimension;

/// `dimension` native-endian 32-bit floats, or nil when the string cannot be
/// embedded. Need not be normalised. Must be safe to call from any thread.
- (nullable NSData *)vectorForString:(NSString *)string;

@end

/// Implemented by the class of the default embedder (SKAskEmbedder), which
/// SKAskDocumentIndex looks up by name so it need not link NaturalLanguage.
@protocol SKAskEmbeddingProvider <NSObject>

/// An embedding suitable for text like `sampleText`, or nil when the system
/// has none (older macOS, unsupported language).
+ (nullable id<SKAskEmbedding>)embeddingForSampleText:(NSString *)sampleText;

@end

NS_ASSUME_NONNULL_END
