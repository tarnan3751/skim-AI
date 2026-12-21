//
//  SKAskAnswer.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskAnswer.h"

@implementation SKAskCitation

@synthesize answerRange = _answerRange, pageIndex = _pageIndex, pageRange = _pageRange, pageLabel = _pageLabel, citedText = _citedText;

- (instancetype)initWithAnswerRange:(NSRange)answerRange
                          pageIndex:(NSUInteger)pageIndex
                          pageRange:(NSRange)pageRange
                          pageLabel:(NSString *)pageLabel
                          citedText:(NSString *)citedText {
    self = [super init];
    if (self) {
        _answerRange = answerRange;
        _pageIndex = pageIndex;
        _pageRange = pageRange;
        if ([pageLabel length] > 0)
            _pageLabel = [pageLabel copy];
        else
            _pageLabel = [[NSString alloc] initWithFormat:@"%lu", (unsigned long)(pageIndex + 1)];
        _citedText = [(citedText ?: @"") copy];
    }
    return self;
}

- (BOOL)isEqual:(id)other {
    if (other == self)
        return YES;
    if ([other isKindOfClass:[SKAskCitation class]] == NO)
        return NO;
    SKAskCitation *citation = (SKAskCitation *)other;
    return NSEqualRanges(_answerRange, [citation answerRange]) &&
           _pageIndex == [citation pageIndex] &&
           NSEqualRanges(_pageRange, [citation pageRange]) &&
           [_pageLabel isEqualToString:[citation pageLabel]] &&
           [_citedText isEqualToString:[citation citedText]];
}

- (NSUInteger)hash {
    return _answerRange.location ^ (_answerRange.length << 8) ^ (_pageIndex << 16) ^ _pageRange.location ^ [_citedText hash];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p: answer {%lu, %lu} -> page %@ {%lu, %lu}>", [self class], (void *)self, (unsigned long)_answerRange.location, (unsigned long)_answerRange.length, _pageLabel, (unsigned long)_pageRange.location, (unsigned long)_pageRange.length];
}

@end

#pragma mark -

@implementation SKAskAnswer

@synthesize question = _question, text = _text, citations = _citations, complete = _complete, imagePageIndexes = _imagePageIndexes, imagePageLabels = _imagePageLabels, workPages = _workPages, rawText = _rawText, readPageIndexes = _readPageIndexes, readPageLabels = _readPageLabels, prefetchedPageIndexes = _prefetchedPageIndexes;

- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete {
    return [self initWithQuestion:question text:text citations:citations complete:complete imagePageIndexes:nil imagePageLabels:nil workPages:nil rawText:nil];
}

- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(NSArray<NSString *> *)imagePageLabels {
    return [self initWithQuestion:question text:text citations:citations complete:complete imagePageIndexes:imagePageIndexes imagePageLabels:imagePageLabels workPages:nil rawText:nil];
}

- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(NSArray<NSString *> *)imagePageLabels
                       workPages:(NSArray<SKAskWorkPage *> *)workPages {
    return [self initWithQuestion:question text:text citations:citations complete:complete imagePageIndexes:imagePageIndexes imagePageLabels:imagePageLabels workPages:workPages rawText:nil];
}

- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(NSArray<NSString *> *)imagePageLabels
                       workPages:(NSArray<SKAskWorkPage *> *)workPages
                         rawText:(NSString *)rawText {
    return [self initWithQuestion:question text:text citations:citations complete:complete imagePageIndexes:imagePageIndexes imagePageLabels:imagePageLabels workPages:workPages rawText:rawText readPageIndexes:nil readPageLabels:nil];
}

// Indexes with labels aligned to them: a missing label is the page number.
static void SKAskAlignedPages(NSArray *pageIndexes, NSArray *pageLabels, NSArray **outIndexes, NSArray **outLabels) {
    NSMutableArray *indexes = [NSMutableArray array], *labels = [NSMutableArray array];
    for (NSNumber *pageIndex in pageIndexes ?: @[]) {
        NSUInteger i = [indexes count];
        id label = i < [pageLabels count] ? [pageLabels objectAtIndex:i] : nil;
        if ([label isKindOfClass:[NSString class]] == NO || [(NSString *)label length] == 0)
            label = [NSString stringWithFormat:@"%lu", (unsigned long)([pageIndex unsignedIntegerValue] + 1)];
        [indexes addObject:pageIndex];
        [labels addObject:label];
    }
    *outIndexes = [indexes copy];
    *outLabels = [labels copy];
}

- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(NSArray<NSString *> *)imagePageLabels
                       workPages:(NSArray<SKAskWorkPage *> *)workPages
                         rawText:(NSString *)rawText
                 readPageIndexes:(NSArray<NSNumber *> *)readPageIndexes
                  readPageLabels:(NSArray<NSString *> *)readPageLabels {
    return [self initWithQuestion:question text:text citations:citations complete:complete imagePageIndexes:imagePageIndexes imagePageLabels:imagePageLabels workPages:workPages rawText:rawText readPageIndexes:readPageIndexes readPageLabels:readPageLabels prefetchedPageIndexes:nil];
}

- (instancetype)initWithQuestion:(NSString *)question
                            text:(NSString *)text
                       citations:(NSArray<SKAskCitation *> *)citations
                        complete:(BOOL)complete
                imagePageIndexes:(NSArray<NSNumber *> *)imagePageIndexes
                 imagePageLabels:(NSArray<NSString *> *)imagePageLabels
                       workPages:(NSArray<SKAskWorkPage *> *)workPages
                         rawText:(NSString *)rawText
                 readPageIndexes:(NSArray<NSNumber *> *)readPageIndexes
                  readPageLabels:(NSArray<NSString *> *)readPageLabels
           prefetchedPageIndexes:(NSArray<NSNumber *> *)prefetchedPageIndexes {
    self = [super init];
    if (self) {
        _question = [(question ?: @"") copy];
        _text = [(text ?: @"") copy];
        // Keep the documented order (by answerRange.location) whatever the
        // caller passed. The sort is stable, so citations of the same range
        // keep their order.
        NSArray *sorted = [(citations ?: @[]) sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(SKAskCitation *a, SKAskCitation *b) {
            NSUInteger la = [a answerRange].location, lb = [b answerRange].location;
            if (la < lb) return NSOrderedAscending;
            if (la > lb) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        _citations = [sorted copy];
        _complete = complete;
        NSMutableArray *indexes = [NSMutableArray array], *labels = [NSMutableArray array];
        for (NSNumber *pageIndex in imagePageIndexes ?: @[]) {
            NSUInteger i = [indexes count];
            id label = i < [imagePageLabels count] ? [imagePageLabels objectAtIndex:i] : nil;
            if ([label isKindOfClass:[NSString class]] == NO || [(NSString *)label length] == 0)
                label = [NSString stringWithFormat:@"%lu", (unsigned long)([pageIndex unsignedIntegerValue] + 1)];
            [indexes addObject:pageIndex];
            [labels addObject:label];
        }
        _imagePageIndexes = [indexes copy];
        _imagePageLabels = [labels copy];
        _workPages = [(workPages ?: @[]) copy];
        _rawText = [(rawText ?: _text) copy];
        NSArray *readIndexes = nil, *readLabels = nil;
        SKAskAlignedPages(readPageIndexes, readPageLabels, &readIndexes, &readLabels);
        _readPageIndexes = readIndexes;
        _readPageLabels = readLabels;
        NSMutableIndexSet *prefetched = [NSMutableIndexSet indexSet];
        for (id pageIndex in prefetchedPageIndexes ?: @[]) {
            if ([pageIndex isKindOfClass:[NSNumber class]])
                [prefetched addIndex:[pageIndex unsignedIntegerValue]];
        }
        NSMutableArray *prefetchedIndexes = [NSMutableArray arrayWithCapacity:[prefetched count]];
        [prefetched enumerateIndexesUsingBlock:^(NSUInteger page, BOOL *stop) {
            [prefetchedIndexes addObject:[NSNumber numberWithUnsignedInteger:page]];
        }];
        _prefetchedPageIndexes = [prefetchedIndexes copy];
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p: %lu chars, %lu citations%@>", [self class], (void *)self, (unsigned long)[_text length], (unsigned long)[_citations count], _complete ? @", complete" : @""];
}

@end
