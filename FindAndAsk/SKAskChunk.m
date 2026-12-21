//
//  SKAskChunk.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskChunk.h"

@implementation SKAskChunk

@synthesize chunkIndex = _chunkIndex, pageIndex = _pageIndex, pageRange = _pageRange, text = _text, pageLabel = _pageLabel;

- (instancetype)initWithChunkIndex:(NSUInteger)chunkIndex
                         pageIndex:(NSUInteger)pageIndex
                         pageRange:(NSRange)pageRange
                              text:(NSString *)text
                         pageLabel:(NSString *)pageLabel {
    self = [super init];
    if (self) {
        _chunkIndex = chunkIndex;
        _pageIndex = pageIndex;
        _pageRange = pageRange;
        _text = [text copy];
        if ([pageLabel length] > 0)
            _pageLabel = [pageLabel copy];
        else
            _pageLabel = [[NSString alloc] initWithFormat:@"%lu", (unsigned long)(pageIndex + 1)];
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p: #%lu page %@ range {%lu, %lu}>", [self class], (void *)self, (unsigned long)_chunkIndex, _pageLabel, (unsigned long)_pageRange.location, (unsigned long)_pageRange.length];
}

@end
