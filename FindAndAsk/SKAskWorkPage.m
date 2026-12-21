//
//  SKAskWorkPage.m
//  Skim Find and Ask
//

#import "SKAskWorkPage.h"

@implementation SKAskWorkPage

@synthesize number = _number, title = _title, content = _content, question = _question, state = _state, PDFData = _PDFData, error = _error, figureReport = _figureReport;

- (instancetype)initWithNumber:(NSUInteger)number title:(NSString *)title content:(NSString *)content question:(NSString *)question {
    self = [super init];
    if (self) {
        _number = number;
        NSString *trimmed = [title ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        _title = [trimmed length] > 0 ? [trimmed copy] : [NSString stringWithFormat:@"Page %lu", (unsigned long)number];
        _content = [content copy] ?: @"";
        _question = [question copy] ?: @"";
        _state = SKAskWorkPageStatePending;
        _figureReport = @[];
    }
    return self;
}

- (void)markReadyWithPDFData:(NSData *)PDFData {
    if (_state != SKAskWorkPageStatePending)
        return;
    if ([PDFData length] == 0) {
        [self markFailedWithError:nil];
        return;
    }
    _PDFData = [PDFData copy];
    _state = SKAskWorkPageStateReady;
}

- (void)markFailedWithError:(NSError *)error {
    if (_state != SKAskWorkPageStatePending)
        return;
    _error = error;
    _state = SKAskWorkPageStateFailed;
}

- (void)setFigureReport:(NSArray<NSDictionary<NSString *, id> *> *)figureReport {
    _figureReport = [figureReport copy] ?: @[];
}

- (NSString *)description {
    // never the content: descriptions end up in logs
    return [NSString stringWithFormat:@"<%@ %p: #%lu state=%ld title=%lu chars content=%lu chars pdf=%lu bytes>", [self class], (void *)self, (unsigned long)_number, (long)_state, (unsigned long)[_title length], (unsigned long)[_content length], (unsigned long)[_PDFData length]];
}

@end
