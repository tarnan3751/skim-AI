//
//  SKAskEmbedder.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>
#import "SKAskEmbedding.h"

NS_ASSUME_NONNULL_BEGIN

/// On-device sentence embeddings from Apple's NaturalLanguage framework
/// (NLEmbedding sentence embeddings, macOS 11 and later). The language is
/// picked from sample text with NLLanguageRecognizer. On older systems, or for
/// languages without a sentence embedding, +embeddingForSampleText: returns
/// nil and Find and Ask uses keyword search alone.
///
/// Thread safe: calls into the (not thread safe) NLEmbedding are serialised.
@interface SKAskEmbedder : NSObject <SKAskEmbedding, SKAskEmbeddingProvider>

- (instancetype)init NS_UNAVAILABLE;

/// The NLLanguage code of the embedding ("en", "de", ...).
@property (nonatomic, readonly, copy) NSString *language;

@end

NS_ASSUME_NONNULL_END
