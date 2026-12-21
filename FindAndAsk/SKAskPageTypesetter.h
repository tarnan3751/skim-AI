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

/// The same, and the figure report PageKit returned with the page: one
/// dictionary per figure, in page order, with "kind" (NSString), "ok"
/// (NSNumber BOOL), "ms" (NSNumber) and "note" (NSString, empty or why the
/// figure fell back to its source). Never nil; empty when the page has no
/// figures or did not get as far as rendering.
+ (void)typesetTitle:(NSString *)title
             content:(NSString *)content
 figureReportHandler:(void (^)(NSData * _Nullable PDFData, NSArray<NSDictionary<NSString *, id> *> *figureReport, NSError * _Nullable error))handler;

@end

NS_ASSUME_NONNULL_END
