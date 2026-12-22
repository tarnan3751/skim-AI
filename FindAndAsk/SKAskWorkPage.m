//
//  SKAskWorkPage.m
//  Skim Find and Ask
//

#import "SKAskWorkPage.h"
#include <math.h>

@implementation SKAskWorkPage

@synthesize number = _number, title = _title, content = _content, question = _question, state = _state, PDFData = _PDFData, error = _error, figureReport = _figureReport, madeFromReplyText = _madeFromReplyText, beingReplaced = _beingReplaced, pageLinks = _pageLinks;

static NSString *SKAskOneLineTitle(NSString *string) {
    NSMutableArray *words = [NSMutableArray array];
    for (NSString *part in [string ?: @"" componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        if ([part length] > 0)
            [words addObject:part];
    }
    return [words componentsJoinedByString:@" "];
}

+ (NSString *)comparisonKeyForTitle:(NSString *)title {
    return [SKAskOneLineTitle(title) lowercaseString];
}

+ (NSString *)titleForQuestion:(NSString *)question {
    static const NSUInteger maximumLength = 60;
    NSString *line = SKAskOneLineTitle(question);
    if ([line length] > maximumLength) {
        NSUInteger cut = [line rangeOfComposedCharacterSequenceAtIndex:maximumLength].location;
        NSRange space = [line rangeOfString:@" " options:NSBackwardsSearch range:NSMakeRange(0, cut)];
        // at a word boundary unless that throws most of it away
        if (space.location != NSNotFound && space.location >= maximumLength / 2)
            cut = space.location;
        NSString *head = [[line substringToIndex:cut] stringByTrimmingCharactersInSet:[NSCharacterSet punctuationCharacterSet]];
        line = [[head stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] stringByAppendingString:@"…"];
    }
    if ([line length] == 0 || [line isEqualToString:@"…"])
        line = NSLocalizedString(@"Answer", @"Find and Ask: title of a page made from a reply when the question gives none");
    return line;
}

- (instancetype)initWithNumber:(NSUInteger)number title:(NSString *)title content:(NSString *)content question:(NSString *)question {
    return [self initWithNumber:number title:title content:content question:question madeFromReplyText:NO];
}

- (instancetype)initWithNumber:(NSUInteger)number title:(NSString *)title content:(NSString *)content question:(NSString *)question madeFromReplyText:(BOOL)madeFromReplyText {
    self = [super init];
    if (self) {
        _number = number;
        NSString *trimmed = [title ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        _title = [trimmed length] > 0 ? [trimmed copy] : [NSString stringWithFormat:@"Page %lu", (unsigned long)number];
        _content = [content copy] ?: @"";
        _question = [question copy] ?: @"";
        _state = SKAskWorkPageStatePending;
        _figureReport = @[];
        _pageLinks = @[];
        _madeFromReplyText = madeFromReplyText;
    }
    return self;
}

- (NSString *)titleComparisonKey {
    return [[self class] comparisonKeyForTitle:_title];
}

- (void)setBeingReplaced:(BOOL)beingReplaced {
    if (_beingReplaced == beingReplaced)
        return;
    // automatic KVO notifications come from this setter
    _beingReplaced = beingReplaced;
}

static BOOL SKAskFiniteNumber(id value) {
    if ([value isKindOfClass:[NSNumber class]] == NO)
        return NO;
    double d = [value doubleValue];
    return isfinite(d) != 0;
}

- (void)setPageLinks:(NSArray<NSDictionary<NSString *, NSNumber *> *> *)pageLinks {
    NSMutableArray *links = [NSMutableArray arrayWithCapacity:[pageLinks count]];
    for (id link in pageLinks ?: @[]) {
        if ([link isKindOfClass:[NSDictionary class]] == NO)
            continue;
        NSNumber *page = [link objectForKey:@"page"], *x = [link objectForKey:@"x"], *y = [link objectForKey:@"y"], *w = [link objectForKey:@"w"], *h = [link objectForKey:@"h"];
        if (SKAskFiniteNumber(page) == NO || SKAskFiniteNumber(x) == NO || SKAskFiniteNumber(y) == NO || SKAskFiniteNumber(w) == NO || SKAskFiniteNumber(h) == NO)
            continue;
        if ([page doubleValue] < 0.0 || [w doubleValue] <= 0.0 || [h doubleValue] <= 0.0)
            continue;
        [links addObject:@{@"page": [NSNumber numberWithUnsignedInteger:(NSUInteger)[page doubleValue]], @"x": x, @"y": y, @"w": w, @"h": h}];
    }
    _pageLinks = [links copy];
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
    return [NSString stringWithFormat:@"<%@ %p: #%lu state=%ld title=%lu chars content=%lu chars pdf=%lu bytes links=%lu%@%@>", [self class], (void *)self, (unsigned long)_number, (long)_state, (unsigned long)[_title length], (unsigned long)[_content length], (unsigned long)[_PDFData length], (unsigned long)[_pageLinks count], _madeFromReplyText ? @" from-reply" : @"", _beingReplaced ? @" being-replaced" : @""];
}

@end

#pragma mark -

@implementation SKAskWorkPageList {
    NSMutableArray<SKAskWorkPage *> *_pages;
    NSMapTable<SKAskWorkPage *, SKAskWorkPage *> *_newerVersions;  // old -> what replaced or superseded it
    NSMapTable<SKAskWorkPage *, SKAskWorkPage *> *_pending;        // new version being typeset -> the listed page it will replace
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _pages = [[NSMutableArray alloc] init];
        _newerVersions = [NSMapTable strongToStrongObjectsMapTable];
        _pending = [NSMapTable strongToStrongObjectsMapTable];
    }
    return self;
}

- (NSArray<SKAskWorkPage *> *)pages {
    return [_pages copy];
}

- (BOOL)containsPage:(SKAskWorkPage *)page {
    return page != nil && [_pages indexOfObjectIdenticalTo:page] != NSNotFound;
}

- (SKAskWorkPage *)pageReplacedBy:(SKAskWorkPage *)page {
    return page ? [_pending objectForKey:page] : nil;
}

- (SKAskWorkPage *)currentVersionOfPage:(SKAskWorkPage *)page {
    SKAskWorkPage *current = page, *next;
    NSUInteger steps = 0;
    while (current && (next = [_newerVersions objectForKey:current]) && steps++ < 100000)
        current = next;
    return current ?: page;
}

- (SKAskWorkPage *)pageForTitleKey:(NSString *)key {
    for (SKAskWorkPage *pending in [[_pending keyEnumerator] allObjects]) {
        if ([[pending titleComparisonKey] isEqualToString:key])
            return pending;
    }
    for (SKAskWorkPage *page in _pages) {
        if ([[page titleComparisonKey] isEqualToString:key])
            return page;
    }
    return nil;
}

- (SKAskWorkPageListAddition)addPage:(SKAskWorkPage *)page mayReplace:(BOOL)mayReplace pagesOfSameReply:(NSArray<SKAskWorkPage *> *)sameReply earlier:(SKAskWorkPage **)outEarlier {
    SKAskWorkPage *earlier = mayReplace ? [self pageForTitleKey:[page titleComparisonKey]] : nil;
    if (outEarlier)
        *outEarlier = earlier;
    if (earlier == nil || earlier == page) {
        [_pages addObject:page];
        return SKAskWorkPageListAdded;
    }
    SKAskWorkPage *listed = [_pending objectForKey:earlier];
    if (listed) {
        // `earlier` is a new version still being typeset: this one supersedes it
        [_pending removeObjectForKey:earlier];
        [_newerVersions setObject:page forKey:earlier];
        [_pending setObject:listed forKey:page];
        return SKAskWorkPageListSuperseded;
    }
    NSUInteger index = [_pages indexOfObjectIdenticalTo:earlier];
    if (index != NSNotFound && [earlier state] == SKAskWorkPageStatePending && [sameReply indexOfObjectIdenticalTo:earlier] != NSNotFound) {
        // the same reply wrote the page twice: the later wins, the earlier never shows
        [_pages replaceObjectAtIndex:index withObject:page];
        [_newerVersions setObject:page forKey:earlier];
        return SKAskWorkPageListReplacedAtOnce;
    }
    [_pending setObject:earlier forKey:page];
    [earlier setBeingReplaced:YES];
    return SKAskWorkPageListWaitingToReplace;
}

- (SKAskWorkPageListCompletion)pageDidFinishTypesetting:(SKAskWorkPage *)page other:(SKAskWorkPage **)outOther {
    if (outOther)
        *outOther = nil;
    SKAskWorkPage *oldPage = page ? [_pending objectForKey:page] : nil;
    if (oldPage) {
        [_pending removeObjectForKey:page];
        if (outOther)
            *outOther = oldPage;
        NSUInteger index = [_pages indexOfObjectIdenticalTo:oldPage];
        [oldPage setBeingReplaced:NO];
        if ([page state] == SKAskWorkPageStateReady && index != NSNotFound) {
            [_pages replaceObjectAtIndex:index withObject:page];
            [_newerVersions setObject:page forKey:oldPage];
            return SKAskWorkPageListReplaced;
        }
        return SKAskWorkPageListReplacementFailed;
    }
    return [self containsPage:page] ? SKAskWorkPageListChanged : SKAskWorkPageListIgnored;
}

- (NSArray<SKAskWorkPage *> *)abandonReplacementsByPages:(NSArray<SKAskWorkPage *> *)pages {
    NSMutableArray *restored = [NSMutableArray array];
    for (SKAskWorkPage *page in pages) {
        SKAskWorkPage *oldPage = [_pending objectForKey:page];
        if (oldPage == nil)
            continue;
        [_pending removeObjectForKey:page];
        [oldPage setBeingReplaced:NO];
        [restored addObject:oldPage];
    }
    return restored;
}

- (void)removeAllPages {
    for (SKAskWorkPage *page in [[_pending keyEnumerator] allObjects])
        [[_pending objectForKey:page] setBeingReplaced:NO];
    [_pending removeAllObjects];
    [_newerVersions removeAllObjects];
    [_pages removeAllObjects];
}

@end
