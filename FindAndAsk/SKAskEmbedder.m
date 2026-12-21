//
//  SKAskEmbedder.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskEmbedder.h"
#import "SKAskTextChunker.h"
#import "SKAskBM25Index.h"
#import <NaturalLanguage/NaturalLanguage.h>
#include <stdlib.h>
#include <math.h>

// How a chunk is embedded: NLEmbedding's sentence model is built for
// sentence-length input, and one vector for a 1,500 character chunk blurs
// everything in it (and long input may be truncated by the model). So the
// chunk is cut at sentence boundaries into a few segments of a couple of
// sentences each, every segment is embedded, and the unit vectors are
// averaged, weighted by segment length. Segments rather than single sentences
// keep the cost at about three model calls per chunk, which matters for a
// thousand-page document; sentences that are too short on their own (headings,
// "See Figure 2.") are embedded together with their neighbours.
static const NSUInteger SKAskEmbeddingSegmentLength = 400;          // characters
static const NSUInteger SKAskEmbeddingMaximumSegmentLength = 1000;  // characters
static const NSUInteger SKAskEmbeddingMaximumSegments = 8;

@interface SKAskEmbedder ()
- (instancetype)initWithEmbedding:(id)embedding dimension:(NSUInteger)dimension language:(NSString *)language NS_DESIGNATED_INITIALIZER;
@end

@implementation SKAskEmbedder {
    id _embedding;  // an NLEmbedding; typed id because the class needs macOS 10.15
    NSUInteger _dimension;
    NSString *_language;
    NSLock *_lock;
}

@synthesize dimension = _dimension, language = _language;

+ (id<SKAskEmbedding>)embeddingForSampleText:(NSString *)sampleText {
    if (@available(macOS 11.0, *)) {
        NSString *language = nil;
        NLEmbedding *embedding = nil;
        if ([sampleText length] > 0)
            language = [NLLanguageRecognizer dominantLanguageForString:sampleText];
        if (language == nil || [language isEqualToString:NLLanguageUndetermined])
            language = NLLanguageEnglish;
        embedding = [NLEmbedding sentenceEmbeddingForLanguage:language];
        if (embedding == nil || [embedding dimension] == 0)
            return nil;
        return [[self alloc] initWithEmbedding:embedding dimension:[embedding dimension] language:language];
    }
    return nil;
}

- (instancetype)initWithEmbedding:(id)embedding dimension:(NSUInteger)dimension language:(NSString *)language {
    self = [super init];
    if (self) {
        _embedding = embedding;
        _dimension = dimension;
        _language = [language copy];
        _lock = [[NSLock alloc] init];
    }
    return self;
}

// Whitespace collapsed to single spaces and line-end hyphenation removed:
// PDF text has hard line breaks inside sentences.
static NSString *SKAskNormalizedText(NSString *string) {
    NSMutableArray *words = [NSMutableArray array];
    string = [SKAskBM25Index stringByJoiningHyphenatedLineBreaksInString:string];
    for (NSString *word in [string componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        if ([word length] > 0)
            [words addObject:word];
    }
    return [words componentsJoinedByString:@" "];
}

- (NSArray<NSString *> *)segmentsOfString:(NSString *)string {
    NSMutableArray *segments = [NSMutableArray array];
    NSString *text = SKAskNormalizedText(string);
    NSUInteger length = [text length], targetLength, segmentStart = NSNotFound, segmentEnd = 0;
    NSArray *sentences;
    if (length == 0)
        return segments;
    targetLength = MAX(SKAskEmbeddingSegmentLength, (length + 3) / 4);
    sentences = [SKAskTextChunker sentenceRangesInString:text];
    for (NSUInteger i = 0; i <= [sentences count]; i++) {
        NSRange range = i < [sentences count] ? [[sentences objectAtIndex:i] rangeValue] : NSMakeRange(NSNotFound, 0);
        if (segmentStart != NSNotFound && (range.location == NSNotFound || NSMaxRange(range) - segmentStart > targetLength)) {
            NSRange segment = NSMakeRange(segmentStart, segmentEnd - segmentStart);
            if (segment.length > SKAskEmbeddingMaximumSegmentLength) {
                segment.length = SKAskEmbeddingMaximumSegmentLength;
                segment = [text rangeOfComposedCharacterSequencesForRange:segment];
            }
            [segments addObject:[text substringWithRange:segment]];
            segmentStart = NSNotFound;
            if ([segments count] >= SKAskEmbeddingMaximumSegments)
                break;
        }
        if (range.location == NSNotFound)
            break;
        if (segmentStart == NSNotFound)
            segmentStart = range.location;
        segmentEnd = NSMaxRange(range);
    }
    return segments;
}

- (NSData *)vectorForString:(NSString *)string {
    NSArray<NSString *> *segments = [self segmentsOfString:string];
    NSUInteger dimension = _dimension, i, used = 0;
    float *sum, *vector;
    NSData *data = nil;
    if ([segments count] == 0 || dimension == 0)
        return nil;
    sum = calloc(dimension, sizeof(float));
    vector = malloc(dimension * sizeof(float));
    if (sum && vector) {
        for (NSString *segment in segments) {
            BOOL found = NO;
            double norm = 0.0, weight;
            if (@available(macOS 11.0, *)) {
                NLEmbedding *embedding = _embedding;
                [_lock lock];
                @try {
                    found = [embedding getVector:vector forString:segment];
                }
                @catch (id exception) {
                    found = NO;
                }
                @finally {
                    [_lock unlock];
                }
            }
            if (found == NO)
                continue;
            for (i = 0; i < dimension; i++)
                norm += (double)vector[i] * vector[i];
            if (norm <= 0.0 || isfinite(norm) == 0)
                continue;
            norm = sqrt(norm);
            weight = (double)[segment length];
            for (i = 0; i < dimension; i++)
                sum[i] += (float)(weight * vector[i] / norm);
            used++;
        }
        if (used > 0)
            data = [NSData dataWithBytes:sum length:dimension * sizeof(float)];
    }
    free(sum);
    free(vector);
    return data;
}

@end
