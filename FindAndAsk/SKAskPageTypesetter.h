//
//  SKAskPageTypesetter.h
//  Skim Find and Ask
//
//  Turns the content of a work page (Markdown, LaTeX math, svg and figure
//  fences: mermaid, dot, vega-lite, pseudocode, tikz) into
//  a PDF, in memory, with a hidden web view and the bundled PageKit. The
//  content is untrusted: nothing in it may run, load anything from the
//  network or read a file.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const SKAskPageTypesetterErrorDomain;

typedef NS_ERROR_ENUM(SKAskPageTypesetterErrorDomain, SKAskPageTypesetterErrorCode) {
    SKAskPageTypesetterErrorUnavailable = 1, // needs macOS 11, or the PageKit bundle is missing
    SKAskPageTypesetterErrorTimedOut,
    SKAskPageTypesetterErrorFailed
};

@interface SKAskPageTypesetter : NSObject

/// NO before macOS 11 and when the PageKit resources are not in the bundle.
/// Then no show_page tool is offered to Claude at all.
+ (BOOL)isAvailable;

/// Main thread. One page is typeset at a time; further calls wait their turn.
/// The handler is called on the main thread, exactly once, with either PDF
/// data (612 pt wide, one continuous page as tall as the content, between
/// 200 and 14,400 pt) or an error.
+ (void)typesetTitle:(NSString *)title
             content:(NSString *)content
   completionHandler:(void (^)(NSData * _Nullable PDFData, NSError * _Nullable error))handler;

/// What a page typeset with +typesetTitle:content:pageLabels:resultHandler:
/// comes back with. figureReport as below. pageLinks: one dictionary per line
/// box of each page reference in the page that resolved to a page of the
/// document: @"page" (NSNumber, zero-based page index into pageLabels) and
/// @"x", @"y", @"w", @"h" (NSNumber, points) in the typeset PDF page's own
/// coordinates, origin at the bottom left of its media box. Neither array is
/// ever nil; both are empty when there is nothing to report.
typedef void (^SKAskPageTypesetterResultHandler)(NSData * _Nullable PDFData,
                                                 NSArray<NSDictionary<NSString *, id> *> *figureReport,
                                                 NSArray<NSDictionary<NSString *, NSNumber *> *> *pageLinks,
                                                 NSError * _Nullable error);

/// The same, and the figure report PageKit returned with the page: one
/// dictionary per figure, in page order, with "kind" (NSString), "ok"
/// (NSNumber BOOL), "ms" (NSNumber) and "note" (NSString, empty or why the
/// figure fell back to its source). Never nil; empty when the page has no
/// figures or did not get as far as rendering.
+ (void)typesetTitle:(NSString *)title
             content:(NSString *)content
 figureReportHandler:(void (^)(NSData * _Nullable PDFData, NSArray<NSDictionary<NSString *, id> *> *figureReport, NSError * _Nullable error))handler;

/// The same, and the document's printed page labels (index = page index), so
/// that references such as (p. 12) in the page are resolved and returned as
/// pageLinks. A label that matches wins, else a plain number from 1 to the
/// page count; anything else stays text. nil or empty: no references.
+ (void)typesetTitle:(NSString *)title
             content:(NSString *)content
          pageLabels:(nullable NSArray<NSString *> *)pageLabels
       resultHandler:(SKAskPageTypesetterResultHandler)handler;

@end

NS_ASSUME_NONNULL_END
