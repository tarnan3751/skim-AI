//
//  SKAskDocumentIndexer.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class PDFDocument, SKAskDocumentIndex;

/// The PDFKit side of indexing: pulls page text out of a PDFDocument and
/// builds an SKAskDocumentIndex in the background.
@interface SKAskDocumentIndexer : NSObject

/// Starts indexing. Must be called on the main thread. `progress` and
/// `completion` are called on the main thread. Cancel through the returned
/// NSProgress; after cancelling, `completion` is called with a nil index and
/// an NSCocoaErrorDomain / NSUserCancelledError error.
+ (NSProgress *)buildIndexForPDFDocument:(PDFDocument *)document
                                progress:(nullable void (^)(double fraction))progress
                              completion:(void (^)(SKAskDocumentIndex * _Nullable index, NSError * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
