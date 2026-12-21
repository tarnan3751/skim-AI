//
//  SKAskPageRenderer.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  How a page is drawn, and where each call is checked:
//
//  - NSBitmapImageRep -initWithBitmapDataPlanes:pixelsWide:pixelsHigh:
//    bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:
//    bytesPerRow:bitsPerPixel: with explicit pixel dimensions (Apple's
//    NSBitmapImageRep reference; the same call, same arguments, is in
//    SKAskSelfTest.m, which builds and runs on the CI Mac). A rep made this
//    way has size == pixel size, so its context draws 1 unit = 1 pixel on
//    Retina and non-Retina machines alike: no backing-scale doubling.
//  - +[NSGraphicsContext graphicsContextWithBitmapImageRep:] and its
//    -CGContext (used the same way in Skim's SKPresentationView.m and
//    PDFPage_SKExtensions.m).
//  - Rotation and crop box origin: drawn exactly as Skim draws a page into
//    a bitmap for the same job. Skim sizes the bitmap from the crop box with
//    width and height swapped when the rotation is 90 or 270, puts the page
//    at the origin with only a scale (plus a translation to where the page
//    should land in the bitmap, (0, 0) here), and calls
//    -[PDFPage drawWithBox:toContext:], which applies the rotation and maps
//    the box's origin to (0, 0) itself. No -transformContext:forBox: before
//    it: Skim uses that only to draw *in page space* on top of a PDFView
//    (SKPDFView.m, SKReadingBar.m), a different job. The Skim code:
//      PDFPage_SKExtensions.m -bitmapImageRepWithSize:scale:forBox:hasShadow:highlights:
//        (page thumbnails: "if ([self rotation] % 180 == 90) pageSize = ...
//        swapped", a scale transform, then drawWithBox:box toContext:);
//      SKPresentationView.m -imageGeneratorForPage:handler: (full-screen
//        pages: swapped pageRect for rotation % 180 != 0, translate to the
//        pageRect origin, scale, drawWithBox:kPDFDisplayBoxCropBox toContext:);
//      SKImageToolTipContext.m (page previews: rotated pageRect, translate
//        and scale, drawWithBox:kPDFDisplayBoxCropBox toContext:).
//    -[PDFPage drawWithBox:toContext:] itself: PDFKit reference, macOS
//    10.12+, so no @available for the 10.13 target. Like -drawWithBox: it
//    draws clipped to the box, the annotations included when the page
//    displays them, and does not clear the background, so the bitmap is
//    filled white first, as SKPresentationView does.
//  - -[NSBitmapImageRep representationUsingType:properties:] with
//    NSBitmapImageFileTypeJPEG and NSImageCompressionFactor (AppKit
//    reference; same call in SKAskSelfTest.m). JPEG has no alpha; the rep
//    is opaque white where the page draws nothing.
//
//  Not -[PDFPage thumbnailOfSize:forBox:]: it returns an NSImage sized in
//  points, and drawing that into a bitmap is exactly where pixel sizes get
//  silently doubled or halved; drawing the page directly avoids it.
//

#import "SKAskPageRenderer.h"
#import <Quartz/Quartz.h>
#include <math.h>

const NSUInteger SKAskPageImageLongEdgePixels = 1400;
const double SKAskPageImageJPEGQuality = 0.7;

// A page smaller than this (an empty or broken crop box) is not rendered.
// The bitmap is never larger than the long edge squared.
static const CGFloat SKAskMinimumPageEdgePoints = 1.0;

@implementation SKAskPageRenderer

+ (NSSize)pixelSizeForPageSize:(NSSize)pageSize {
    CGFloat longEdge = MAX(pageSize.width, pageSize.height);
    if (longEdge < SKAskMinimumPageEdgePoints || isfinite(longEdge) == 0 || MIN(pageSize.width, pageSize.height) <= 0.0)
        return NSZeroSize;
    CGFloat scale = (CGFloat)SKAskPageImageLongEdgePixels / longEdge;
    CGFloat width = MAX(1.0, round(pageSize.width * scale));
    CGFloat height = MAX(1.0, round(pageSize.height * scale));
    return NSMakeSize(MIN(width, (CGFloat)SKAskPageImageLongEdgePixels), MIN(height, (CGFloat)SKAskPageImageLongEdgePixels));
}

+ (NSData *)JPEGDataForPageAtIndex:(NSUInteger)pageIndex ofDocument:(PDFDocument *)document {
    NSAssert([NSThread isMainThread], @"SKAskPageRenderer is main thread only");
    if (document == nil || pageIndex >= [document pageCount])
        return nil;
    PDFPage *page = [document pageAtIndex:pageIndex];
    if (page == nil)
        return nil;

    NSRect bounds = [page boundsForBox:kPDFDisplayBoxCropBox];
    NSSize pageSize = bounds.size;
    if (([page rotation] % 180) != 0)
        pageSize = NSMakeSize(NSHeight(bounds), NSWidth(bounds));
    NSSize pixelSize = [self pixelSizeForPageSize:pageSize];
    if (pixelSize.width < 1.0 || pixelSize.height < 1.0)
        return nil;
    NSInteger width = (NSInteger)pixelSize.width, height = (NSInteger)pixelSize.height;
    CGFloat scale = pixelSize.width / pageSize.width;

    NSData *data = nil;
    @autoreleasepool {
        NSBitmapImageRep *imageRep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:width pixelsHigh:height bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        NSGraphicsContext *graphicsContext = imageRep ? [NSGraphicsContext graphicsContextWithBitmapImageRep:imageRep] : nil;
        CGContextRef context = [graphicsContext CGContext];
        if (context == NULL)
            return nil;
        @try {
            CGContextSaveGState(context);
            CGContextSetFillColorWithColor(context, CGColorGetConstantColor(kCGColorWhite));
            CGContextFillRect(context, CGRectMake(0.0, 0.0, (CGFloat)width, (CGFloat)height));
            CGContextSetInterpolationQuality(context, kCGInterpolationDefault);
            CGContextScaleCTM(context, scale, scale);
            [page drawWithBox:kPDFDisplayBoxCropBox toContext:context];
            CGContextRestoreGState(context);
        }
        @catch (id exception) {
            // a damaged page: skipped by the caller
            return nil;
        }
        data = [imageRep representationUsingType:NSBitmapImageFileTypeJPEG properties:@{NSImageCompressionFactor: [NSNumber numberWithDouble:SKAskPageImageJPEGQuality]}];
    }
    return [data length] > 0 ? data : nil;
}

@end
