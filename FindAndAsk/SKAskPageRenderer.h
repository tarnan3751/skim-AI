//
//  SKAskPageRenderer.h
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class PDFDocument;

/// Long edge of a rendered page image, in pixels (aspect preserved). At
/// 28x28-pixel patches about 1,500 to 2,000 visual tokens per page.
extern const NSUInteger SKAskPageImageLongEdgePixels;  // 1400
/// JPEG compression factor (NSImageCompressionFactor).
extern const double SKAskPageImageJPEGQuality;          // 0.7

/// Renders PDF pages for Find and Ask's page images. Main thread only
/// (PDFKit drawing of the document the user is viewing).
@interface SKAskPageRenderer : NSObject

/// Page `pageIndex` of `document` as JPEG data: the crop box, the page's
/// rotation applied, on white, with the annotations the page displays,
/// SKAskPageImageLongEdgePixels on the long edge whatever the screen's
/// backing scale. nil when the page does not exist or cannot be rendered.
+ (nullable NSData *)JPEGDataForPageAtIndex:(NSUInteger)pageIndex ofDocument:(PDFDocument *)document;

/// The pixel size used for a page whose crop box, after rotation, is
/// `pageSize` points. Exposed for logging and tests.
+ (NSSize)pixelSizeForPageSize:(NSSize)pageSize;

@end

NS_ASSUME_NONNULL_END
