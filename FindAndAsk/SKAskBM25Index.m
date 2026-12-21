//
//  SKAskBM25Index.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskBM25Index.h"
#include <stdlib.h>
#include <stdint.h>
#include <math.h>

const double SKAskBM25K1 = 1.2;
const double SKAskBM25B = 0.75;

// Tokens longer than this (in UTF-16 units) are noise (hashes, base64, broken
// extraction) and are dropped.
#define SKAskMaximumTokenLength 40

static NSCharacterSet *SKAskAlphanumericSet = nil;
static NSCharacterSet *SKAskLetterSet = nil;
static NSCharacterSet *SKAskLowercaseSet = nil;
static NSSet *SKAskStopwords = nil;

#pragma mark Growable buffers

typedef struct {
    uint32_t *values;
    NSUInteger count;
    NSUInteger capacity;
} SKAskUInt32Vector;

static BOOL SKAskUInt32VectorAppend(SKAskUInt32Vector *vector, uint32_t value) {
    if (vector->count == vector->capacity) {
        NSUInteger capacity = vector->capacity ? 2 * vector->capacity : 256;
        uint32_t *values = realloc(vector->values, capacity * sizeof(uint32_t));
        if (values == NULL)
            return NO;
        vector->values = values;
        vector->capacity = capacity;
    }
    vector->values[vector->count++] = value;
    return YES;
}

static int SKAskCompareUInt32(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

typedef struct {
    NSUInteger index;
    double score;
} SKAskScoredIndex;

static int SKAskCompareScoredIndex(const void *a, const void *b) {
    const SKAskScoredIndex *x = a, *y = b;
    if (x->score > y->score)
        return -1;
    if (x->score < y->score)
        return 1;
    return x->index < y->index ? -1 : (x->index > y->index ? 1 : 0);
}

#pragma mark Tokenizer

enum {
    SKAskSeparatorClass = 0,
    SKAskWordClass = 1,
    SKAskIdeographClass = 2,
    SKAskIgnorableClass = 3
};

static inline int SKAskCharacterClass(UTF32Char ch) {
    if (ch < 0x80) {
        if ((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z'))
            return SKAskWordClass;
        return SKAskSeparatorClass;
    }
    // soft hyphen, combining diacritical marks (left over from decomposition),
    // zero width (non-)joiners and spaces, variation selectors
    if (ch == 0x00AD || (ch >= 0x0300 && ch <= 0x036F) || (ch >= 0x200B && ch <= 0x200D) || ch == 0x2060 || ch == 0xFEFF || (ch >= 0xFE00 && ch <= 0xFE0F))
        return SKAskIgnorableClass;
    // Han and kana are written without spaces: index character bigrams
    if ((ch >= 0x3040 && ch <= 0x30FF && ch != 0x30FB) || (ch >= 0x31F0 && ch <= 0x31FF) || (ch >= 0x3400 && ch <= 0x4DBF) || (ch >= 0x4E00 && ch <= 0x9FFF) || (ch >= 0xF900 && ch <= 0xFAFF) || (ch >= 0x20000 && ch <= 0x3FFFF))
        return SKAskIdeographClass;
    return [SKAskAlphanumericSet longCharacterIsMember:ch] ? SKAskWordClass : SKAskSeparatorClass;
}

static NSString *SKAskStemmedToken(const unichar *chars, NSUInteger length) {
    unichar c[SKAskMaximumTokenLength + 1];
    NSUInteger i, len = length;
    if (length <= 3 || length > SKAskMaximumTokenLength)
        return [[NSString alloc] initWithCharacters:chars length:length];
    for (i = 0; i < length; i++) {
        if (chars[i] < 'a' || chars[i] > 'z')
            return [[NSString alloc] initWithCharacters:chars length:length];
        c[i] = chars[i];
    }
    if (len > 4 && c[len - 3] == 'i' && c[len - 2] == 'e' && c[len - 1] == 's' && c[len - 4] != 'e' && c[len - 4] != 'a') {
        // policies -> policy
        len -= 2;
        c[len - 1] = 'y';
    } else if (len > 4 && c[len - 4] == 's' && c[len - 3] == 's' && c[len - 2] == 'e' && c[len - 1] == 's') {
        // classes -> class
        len -= 2;
    } else if (len > 4 && c[len - 2] == 'e' && c[len - 1] == 's' && (c[len - 3] == 'x' || c[len - 3] == 'z' || (c[len - 3] == 'h' && (c[len - 4] == 'c' || c[len - 4] == 's')))) {
        // mutexes -> mutex, branches -> branch
        len -= 2;
    } else if (c[len - 1] == 's' && c[len - 2] != 's' && c[len - 2] != 'u' && c[len - 2] != 'i') {
        // threads -> thread, but not process, status, analysis
        len -= 1;
    }
    // semaphore/semaphores -> semaphor, cache/caches -> cach
    if (len > 4 && c[len - 1] == 'e')
        len -= 1;
    return [[NSString alloc] initWithCharacters:c length:len];
}

// Calls `block` with each analysed token of `string`.
static void SKAskEnumerateTokens(NSString *string, void (^block)(NSString *token)) {
    NSString *folded;
    NSUInteger n, i = 0, wordLength = 0;
    unichar *c;
    unichar word[SKAskMaximumTokenLength + 1];
    unichar previousIdeograph[2];
    NSUInteger previousIdeographLength = 0, ideographRunLength = 0;
    BOOL wordOverflow = NO;

    if ([string length] == 0)
        return;
    folded = [SKAskBM25Index stringByJoiningHyphenatedLineBreaksInString:string];
    folded = [[folded decomposedStringWithCompatibilityMapping] lowercaseString];
    n = [folded length];
    if (n == 0)
        return;
    c = malloc(n * sizeof(unichar));
    if (c == NULL)
        return;
    [folded getCharacters:c range:NSMakeRange(0, n)];

    while (i <= n) {
        UTF32Char ch = 0;
        NSUInteger width = 1;
        int kind = SKAskSeparatorClass;
        if (i < n) {
            ch = c[i];
            if (ch >= 0xD800 && ch <= 0xDBFF && i + 1 < n && c[i + 1] >= 0xDC00 && c[i + 1] <= 0xDFFF) {
                ch = 0x10000 + ((ch - 0xD800) << 10) + (c[i + 1] - 0xDC00);
                width = 2;
            }
            kind = SKAskCharacterClass(ch);
        }
        if (kind == SKAskIgnorableClass) {
            i += width;
            continue;
        }
        if (kind != SKAskWordClass && (wordLength > 0 || wordOverflow)) {
            if (wordOverflow == NO) {
                NSString *token = [[NSString alloc] initWithCharacters:word length:wordLength];
                if ([SKAskStopwords containsObject:token] == NO)
                    block(SKAskStemmedToken(word, wordLength));
            }
            wordLength = 0;
            wordOverflow = NO;
        }
        if (kind != SKAskIdeographClass && ideographRunLength > 0) {
            if (ideographRunLength == 1)
                block([[NSString alloc] initWithCharacters:previousIdeograph length:previousIdeographLength]);
            ideographRunLength = 0;
            previousIdeographLength = 0;
        }
        if (kind == SKAskWordClass) {
            if (wordLength + width > SKAskMaximumTokenLength) {
                wordOverflow = YES;
            } else if (wordOverflow == NO) {
                NSUInteger k;
                for (k = 0; k < width; k++) {
                    unichar u = c[i + k];
                    word[wordLength++] = (u >= 'A' && u <= 'Z') ? (unichar)(u + ('a' - 'A')) : u;
                }
            }
        } else if (kind == SKAskIdeographClass) {
            if (ideographRunLength > 0) {
                unichar bigram[4];
                NSUInteger k;
                for (k = 0; k < previousIdeographLength; k++)
                    bigram[k] = previousIdeograph[k];
                for (k = 0; k < width; k++)
                    bigram[previousIdeographLength + k] = c[i + k];
                block([[NSString alloc] initWithCharacters:bigram length:previousIdeographLength + width]);
            }
            previousIdeograph[0] = c[i];
            if (width == 2)
                previousIdeograph[1] = c[i + 1];
            previousIdeographLength = width;
            ideographRunLength++;
        }
        i += width;
    }
    free(c);
}

#pragma mark -

@implementation SKAskBM25Index {
    NSDictionary<NSString *, NSNumber *> *_vocabulary;
    NSUInteger _documentCount;
    NSUInteger _termCount;
    double _averageDocumentLength;
    uint32_t *_documentLengths;     // [documentCount]
    // forward index: distinct sorted term ids per document
    uint32_t *_documentOffsets;     // [documentCount + 1]
    uint32_t *_documentTerms;       // [postingCount]
    // inverted index
    uint32_t *_termOffsets;         // [termCount + 1]
    uint32_t *_postingDocuments;    // [postingCount]
    uint32_t *_postingFrequencies;  // [postingCount]
}

@synthesize documentCount = _documentCount, termCount = _termCount, averageDocumentLength = _averageDocumentLength;

+ (void)initialize {
    if (self == [SKAskBM25Index class]) {
        SKAskAlphanumericSet = [NSCharacterSet alphanumericCharacterSet];
        SKAskLetterSet = [NSCharacterSet letterCharacterSet];
        SKAskLowercaseSet = [NSCharacterSet lowercaseLetterCharacterSet];
        SKAskStopwords = [[NSSet alloc] initWithArray:[@"a about above after again against all also am an and any are aren as at be because been before being below between both but by can cannot could couldn d did didn do does doesn doing don down during each either etc few for from further had hadn has hasn have haven having he her here hers herself him himself his how i if in into is isn it its itself just ll m me might more most must mustn my myself neither no nor not now of off on once only or other ought our ours ourselves out over own please re s same shall shan she should shouldn so some such t than that the their theirs them themselves then there these they this those through thus to too under until up upon us ve very was wasn we were weren what whatever when where whether which while who whom whose why will with won would wouldn yes yet you your yours yourself yourselves" componentsSeparatedByString:@" "]];
    }
}

+ (NSString *)stringByJoiningHyphenatedLineBreaksInString:(NSString *)string {
    NSUInteger n = [string length], h, last = 0;
    NSMutableString *result = nil;
    unichar *c;
    if (n < 3)
        return string;
    c = malloc(n * sizeof(unichar));
    if (c == NULL)
        return string;
    [string getCharacters:c range:NSMakeRange(0, n)];
    for (h = 1; h + 1 < n; h++) {
        unichar ch = c[h], prev = c[h - 1];
        NSUInteger j;
        if (ch != '-' && ch != 0x2010 && ch != 0x2011 && ch != 0x00AD)
            continue;
        if (prev < 0x80 ? ((prev >= 'a' && prev <= 'z') || (prev >= 'A' && prev <= 'Z')) == NO : [SKAskLetterSet characterIsMember:prev] == NO)
            continue;
        j = h + 1;
        while (j < n && (c[j] == ' ' || c[j] == '\t'))
            j++;
        if (j >= n)
            continue;
        if (c[j] == '\r') {
            j++;
            if (j < n && c[j] == '\n')
                j++;
        } else if (c[j] == '\n' || c[j] == 0x2028 || c[j] == 0x85) {
            j++;
        } else {
            continue;
        }
        while (j < n && (c[j] == ' ' || c[j] == '\t'))
            j++;
        if (j < n && (c[j] < 0x80 ? (c[j] >= 'a' && c[j] <= 'z') : [SKAskLowercaseSet characterIsMember:c[j]])) {
            if (result == nil)
                result = [NSMutableString stringWithCapacity:n];
            [result appendString:[string substringWithRange:NSMakeRange(last, h - last)]];
            last = j;
            h = j - 1;
        }
    }
    free(c);
    if (result == nil)
        return string;
    [result appendString:[string substringFromIndex:last]];
    return result;
}

+ (NSArray<NSString *> *)tokensForString:(NSString *)string {
    NSMutableArray *tokens = [NSMutableArray array];
    SKAskEnumerateTokens(string, ^(NSString *token){
        [tokens addObject:token];
    });
    return tokens;
}

+ (BOOL)isStopword:(NSString *)token {
    return [SKAskStopwords containsObject:token];
}

+ (NSString *)stemForToken:(NSString *)token {
    NSUInteger length = [token length];
    unichar chars[SKAskMaximumTokenLength + 1];
    if (length == 0 || length > SKAskMaximumTokenLength)
        return token;
    [token getCharacters:chars range:NSMakeRange(0, length)];
    return SKAskStemmedToken(chars, length);
}

- (instancetype)initWithDocuments:(NSArray<NSString *> *)documents progress:(void (^)(double))progress shouldCancel:(BOOL (^)(void))shouldCancel {
    self = [super init];
    if (self) {
        NSMutableDictionary *vocabulary = [NSMutableDictionary dictionary];
        NSUInteger d, t, n = [documents count], totalLength = 0;
        SKAskUInt32Vector scratch = {NULL, 0, 0}, terms = {NULL, 0, 0}, frequencies = {NULL, 0, 0};
        SKAskUInt32Vector *scratchPointer = &scratch;
        __block BOOL failed = NO;
        uint32_t *cursor;
        double lastProgress = 0.0;

        if (n > UINT32_MAX - 1)
            n = UINT32_MAX - 1;
        _documentCount = n;
        _documentLengths = calloc(n + 1, sizeof(uint32_t));
        _documentOffsets = calloc(n + 1, sizeof(uint32_t));
        if (_documentLengths == NULL || _documentOffsets == NULL)
            failed = YES;

        for (d = 0; d < n && failed == NO; d++) {
            @autoreleasepool {
                NSString *document = [documents objectAtIndex:d];
                NSUInteger k = 0;
                if ((d % 32) == 0 && shouldCancel && shouldCancel()) {
                    failed = YES;
                    break;
                }
                scratch.count = 0;
                if ([document isKindOfClass:[NSString class]]) {
                    SKAskEnumerateTokens(document, ^(NSString *token){
                        NSNumber *termID = [vocabulary objectForKey:token];
                        if (termID == nil) {
                            termID = [NSNumber numberWithUnsignedInt:(uint32_t)[vocabulary count]];
                            [vocabulary setObject:termID forKey:token];
                        }
                        if (SKAskUInt32VectorAppend(scratchPointer, [termID unsignedIntValue]) == NO)
                            failed = YES;
                    });
                }
                _documentLengths[d] = (uint32_t)scratch.count;
                totalLength += scratch.count;
                if (scratch.count > 1)
                    qsort(scratch.values, scratch.count, sizeof(uint32_t), SKAskCompareUInt32);
                while (k < scratch.count) {
                    uint32_t term = scratch.values[k], frequency = 0;
                    while (k < scratch.count && scratch.values[k] == term) {
                        frequency++;
                        k++;
                    }
                    if (SKAskUInt32VectorAppend(&terms, term) == NO || SKAskUInt32VectorAppend(&frequencies, frequency) == NO)
                        failed = YES;
                }
                _documentOffsets[d + 1] = (uint32_t)terms.count;
                if (progress && n > 0 && (double)(d + 1) / n - lastProgress >= 0.01) {
                    lastProgress = (double)(d + 1) / n;
                    progress(0.9 * lastProgress);
                }
            }
        }
        free(scratch.values);

        if (failed) {
            free(terms.values);
            free(frequencies.values);
            return nil;
        }

        _documentTerms = terms.values;
        _termCount = [vocabulary count];
        _vocabulary = [vocabulary copy];
        _averageDocumentLength = n > 0 ? (double)totalLength / n : 0.0;
        if (_averageDocumentLength <= 0.0)
            _averageDocumentLength = 1.0;

        // invert
        _termOffsets = calloc(_termCount + 1, sizeof(uint32_t));
        _postingDocuments = malloc((terms.count + 1) * sizeof(uint32_t));
        _postingFrequencies = malloc((terms.count + 1) * sizeof(uint32_t));
        cursor = malloc((_termCount + 1) * sizeof(uint32_t));
        if (_termOffsets == NULL || _postingDocuments == NULL || _postingFrequencies == NULL || cursor == NULL) {
            free(frequencies.values);
            free(cursor);
            return nil;
        }
        for (d = 0; d < terms.count; d++)
            _termOffsets[terms.values[d] + 1]++;
        for (t = 0; t < _termCount; t++)
            _termOffsets[t + 1] += _termOffsets[t];
        for (t = 0; t <= _termCount; t++)
            cursor[t] = _termOffsets[t];
        for (d = 0; d < n; d++) {
            uint32_t p;
            for (p = _documentOffsets[d]; p < _documentOffsets[d + 1]; p++) {
                uint32_t term = terms.values[p], slot = cursor[term]++;
                _postingDocuments[slot] = (uint32_t)d;
                _postingFrequencies[slot] = frequencies.values[p];
            }
        }
        free(cursor);
        free(frequencies.values);
        if (progress)
            progress(1.0);
    }
    return self;
}

- (void)dealloc {
    free(_documentLengths);
    free(_documentOffsets);
    free(_documentTerms);
    free(_termOffsets);
    free(_postingDocuments);
    free(_postingFrequencies);
}

- (NSUInteger)getScores:(double *)scores forQuery:(NSString *)query {
    NSMutableOrderedSet *queryTerms = [NSMutableOrderedSet orderedSet];
    NSUInteger i, n = _documentCount;
    double k1 = SKAskBM25K1, b = SKAskBM25B, average = _averageDocumentLength;

    for (i = 0; i < n; i++)
        scores[i] = 0.0;
    SKAskEnumerateTokens(query, ^(NSString *token){
        [queryTerms addObject:token];
    });
    for (NSString *token in queryTerms) {
        NSNumber *termID = [_vocabulary objectForKey:token];
        uint32_t term, p, df;
        double idf;
        if (termID == nil)
            continue;
        term = [termID unsignedIntValue];
        df = _termOffsets[term + 1] - _termOffsets[term];
        // Lucene's non-negative BM25 idf
        idf = log(1.0 + ((double)n - df + 0.5) / (df + 0.5));
        for (p = _termOffsets[term]; p < _termOffsets[term + 1]; p++) {
            uint32_t doc = _postingDocuments[p];
            double tf = _postingFrequencies[p];
            double norm = k1 * (1.0 - b + b * _documentLengths[doc] / average);
            scores[doc] += idf * tf * (k1 + 1.0) / (tf + norm);
        }
    }
    return [queryTerms count];
}

- (NSArray<NSNumber *> *)rankedDocumentsForQuery:(NSString *)query limit:(NSUInteger)limit {
    NSUInteger i, count = 0, n = _documentCount;
    double *scores;
    SKAskScoredIndex *hits;
    NSMutableArray *result = [NSMutableArray array];
    if (n == 0 || limit == 0)
        return result;
    scores = malloc(n * sizeof(double));
    hits = malloc(n * sizeof(SKAskScoredIndex));
    if (scores && hits) {
        [self getScores:scores forQuery:query];
        for (i = 0; i < n; i++) {
            if (scores[i] > 0.0) {
                hits[count].index = i;
                hits[count].score = scores[i];
                count++;
            }
        }
        qsort(hits, count, sizeof(SKAskScoredIndex), SKAskCompareScoredIndex);
        for (i = 0; i < count && i < limit; i++)
            [result addObject:[NSNumber numberWithUnsignedInteger:hits[i].index]];
    }
    free(scores);
    free(hits);
    return result;
}

- (NSUInteger)distinctTermCountOfDocument:(NSUInteger)document {
    if (document >= _documentCount)
        return 0;
    return _documentOffsets[document + 1] - _documentOffsets[document];
}

- (double)containmentOfDocument:(NSUInteger)a inDocument:(NSUInteger)b {
    uint32_t i, j, iEnd, jEnd, shared = 0;
    if (a >= _documentCount || b >= _documentCount)
        return 0.0;
    i = _documentOffsets[a];
    iEnd = _documentOffsets[a + 1];
    j = _documentOffsets[b];
    jEnd = _documentOffsets[b + 1];
    if (iEnd == i)
        return 0.0;
    while (i < iEnd && j < jEnd) {
        if (_documentTerms[i] == _documentTerms[j]) {
            shared++;
            i++;
            j++;
        } else if (_documentTerms[i] < _documentTerms[j]) {
            i++;
        } else {
            j++;
        }
    }
    return (double)shared / (_documentOffsets[a + 1] - _documentOffsets[a]);
}

@end
