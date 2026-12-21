//
//  SKAskWorkPage.h
//  Skim Find and Ask
//
//  A page Claude made for the reader with the show_page tool: a diagram, a
//  worked derivation, a table. Kept in memory only, for as long as the
//  conversation lives.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SKAskWorkPageState) {
    SKAskWorkPageStatePending,   // the content has arrived and is being typeset
    SKAskWorkPageStateReady,     // PDFData holds the typeset page
    SKAskWorkPageStateFailed     // it could not be typeset; `content` can still be shown as text
};

/// Changes state on the main thread only; the session posts
/// SKAskSessionWorkPagesDidChangeNotification after every change.
@interface SKAskWorkPage : NSObject

- (instancetype)initWithNumber:(NSUInteger)number
                         title:(NSString *)title
                       content:(NSString *)content
                      question:(NSString *)question NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// 1-based, in the order the pages were made; unique within a conversation.
@property (nonatomic, readonly) NSUInteger number;
/// Never empty ("Page <number>" when Claude gave none).
@property (nonatomic, readonly, copy) NSString *title;
/// What Claude wrote: Markdown with LaTeX math and svg fences. Untrusted.
@property (nonatomic, readonly, copy) NSString *content;
/// The question the page was made for.
@property (nonatomic, readonly, copy) NSString *question;

@property (nonatomic, readonly) SKAskWorkPageState state;
/// The typeset page (PDF, 612 pt wide, one continuous page); nil unless Ready.
@property (nonatomic, readonly, copy, nullable) NSData *PDFData;
/// Why typesetting failed; nil unless Failed.
@property (nonatomic, readonly, strong, nullable) NSError *error;

/// For the session only. A page leaves Pending once; later calls are ignored.
- (void)markReadyWithPDFData:(NSData *)PDFData;
- (void)markFailedWithError:(nullable NSError *)error;

@end

NS_ASSUME_NONNULL_END
