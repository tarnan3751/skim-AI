//
//  SKAskPageImagePolicy.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//

#import "SKAskPageImagePolicy.h"
#import "SKAskRequestBuilder.h"
#import "SKAskDocumentIndex_Private.h"
#import "SKAskChunk.h"

const NSUInteger SKAskMaximumPageImages = 6;
// A visual question is usually about one figure: the reader's page and the
// two or three best matches cover it, at about 2,000 tokens per image.
const NSUInteger SKAskVisualRulePageLimit = 4;
// In a slide deck every page is sparse; do not send six slides for every
// question, only the best-ranked few.
const NSUInteger SKAskSparseRulePageLimit = 4;
// "Very little text", counted in non-whitespace characters (PDFKit's page
// string; about 5.5 per English word with punctuation):
//  - lecture slide: a title and a few bullets, 10 to 80 words, 60 to 450;
//  - title page: title, authors, affiliation, date, 100 to 400;
//  - full-page figure: a caption and axis labels, 100 to 450;
//  - ordinary textbook page with a small figure: 300 to 450 words of
//    running text, 1,600 to 2,500; even a half-page figure leaves about
//    1,000. Those must not trigger the rule: their text already carries the
//    content, and the figure is reached through rule 1 when asked about.
// 500 sits above the sparse kinds and well below the text pages. A dense
// slide (90+ words) does not trigger; it is mostly text anyway. Scripts
// without spaces (Chinese, Japanese) pack more per character, so 500 is a
// third of a page there and the rule fires a little less: acceptable.
const NSUInteger SKAskSparsePageCharacterLimit = 500;
// BM25 scores keep their magnitude (unlike the rank-based fused score), so a
// relative cut is meaningful: a passage matching most of the question's
// terms scores far above one sharing a single common word with it. Half the
// best keeps several slides that all match the question's key term.
const double SKAskStrongKeywordMatchFraction = 0.5;
const NSUInteger SKAskStrongKeywordMatchMinimumTerms = 2;

@implementation SKAskPageImageSelection

@synthesize pageIndexes = _pageIndexes, rules = _rules;

- (instancetype)initWithPageIndexes:(NSArray<NSNumber *> *)pageIndexes rules:(SKAskPageImageRules)rules {
    self = [super init];
    if (self) {
        _pageIndexes = [pageIndexes copy] ?: @[];
        _rules = [_pageIndexes count] > 0 ? rules : SKAskPageImageRuleNone;
    }
    return self;
}

- (NSString *)ruleDescription {
    NSMutableArray *names = [NSMutableArray array];
    if (_rules & SKAskPageImageRuleAlways)
        [names addObject:@"always"];
    if (_rules & SKAskPageImageRuleVisualQuestion)
        [names addObject:@"visual"];
    if (_rules & SKAskPageImageRuleReaderPosition)
        [names addObject:@"position"];
    if (_rules & SKAskPageImageRuleSparseText)
        [names addObject:@"sparse"];
    return [names count] > 0 ? [names componentsJoinedByString:@"+"] : @"none";
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p: rule=%@ pages=%@>", [self class], (void *)self, [self ruleDescription], [_pageIndexes componentsJoinedByString:@","]];
}

@end

@implementation SKAskPageImagePolicy

+ (NSSet<NSString *> *)visualWords {
    static NSSet *words = nil;
    @synchronized (self) {
        if (words == nil) {
            words = [[NSSet alloc] initWithObjects:
                     @"figure", @"figures", @"fig", @"figs",
                     @"diagram", @"diagrams", @"graph", @"graphs", @"chart", @"charts", @"flowchart", @"flowcharts",
                     @"plot", @"plots", @"histogram", @"histograms",
                     @"table", @"tables", @"image", @"images", @"picture", @"pictures", @"photo", @"photos",
                     @"photograph", @"photographs", @"illustration", @"illustrations", @"drawing", @"drawings",
                     @"sketch", @"sketches", @"map", @"maps", @"schematic", @"schematics", @"screenshot", @"screenshots",
                     @"equation", @"equations", @"formula", @"formulas", @"formulae", nil];
        }
    }
    return words;
}

+ (BOOL)questionIsAboutSomethingVisual:(NSString *)question {
    NSString *lower = [[question ?: @"" lowercaseString] stringByReplacingOccurrencesOfString:@"table of contents" withString:@" "];
    NSSet *visual = [self visualWords];
    for (NSString *word in [lower componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]]) {
        if ([word length] > 0 && [visual containsObject:word])
            return YES;
    }
    return NO;
}

static NSArray<SKAskRetrievedChunk *> *SKAskByRank(NSArray<SKAskRetrievedChunk *> *retrieved) {
    return [(retrieved ?: @[]) sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(SKAskRetrievedChunk *a, SKAskRetrievedChunk *b) {
        if ([a rank] < [b rank]) return NSOrderedAscending;
        if ([a rank] > [b rank]) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

// A strong keyword match: BM25 at least half the query's best, and at least
// two distinct significant query terms in the passage (one when the query
// has only one). One incidental token, such as the "1" of "Figure 1" or a
// shared common word, does not make a tiny caption relevant, however much
// BM25's length normalisation inflates its score.
static BOOL SKAskIsStrongKeywordMatch(SKAskRetrievedChunk *item, double best) {
    if ([item keywordMatch] == NO || [item keywordScore] < SKAskStrongKeywordMatchFraction * best)
        return NO;
    NSUInteger needed = MIN([item queryTermCount], SKAskStrongKeywordMatchMinimumTerms);
    return needed > 0 && [item matchedQueryTermCount] >= needed;
}

static NSArray<NSNumber *> *SKAskPagesOf(NSArray<SKAskRetrievedChunk *> *sorted, BOOL strongKeywordOnly) {
    NSMutableArray *pages = [NSMutableArray array];
    double best = 0.0;
    for (SKAskRetrievedChunk *item in sorted)
        best = MAX(best, [item keywordScore]);
    for (SKAskRetrievedChunk *item in sorted) {
        if (strongKeywordOnly && SKAskIsStrongKeywordMatch(item, best) == NO)
            continue;
        NSNumber *page = [NSNumber numberWithUnsignedInteger:[[item chunk] pageIndex]];
        if ([pages containsObject:page] == NO)
            [pages addObject:page];
    }
    return pages;
}

+ (NSArray<NSNumber *> *)rankedPageIndexesForRetrievedChunks:(NSArray<SKAskRetrievedChunk *> *)retrieved {
    return SKAskPagesOf(SKAskByRank(retrieved), NO);
}

+ (NSArray<NSNumber *> *)keywordPageIndexesForRetrievedChunks:(NSArray<SKAskRetrievedChunk *> *)retrieved {
    return SKAskPagesOf(SKAskByRank(retrieved), YES);
}

+ (NSUInteger)topHitPageIndexForRetrievedChunks:(NSArray<SKAskRetrievedChunk *> *)retrieved {
    SKAskRetrievedChunk *top = [SKAskByRank(retrieved) firstObject];
    return top && [top score] > 0.0 ? [[top chunk] pageIndex] : NSNotFound;
}

static NSArray<NSNumber *> *SKAskValidPages(NSArray<NSNumber *> *pages, NSUInteger pageCount) {
    NSMutableArray<NSNumber *> *result = [NSMutableArray array];
    for (NSNumber *page in pages) {
        if ([page respondsToSelector:@selector(unsignedIntegerValue)] && [page unsignedIntegerValue] < pageCount) {
            NSNumber *value = [NSNumber numberWithUnsignedInteger:[page unsignedIntegerValue]];
            if ([result containsObject:value] == NO)
                [result addObject:value];
        }
    }
    return result;
}

+ (SKAskPageImageSelection *)selectionForQuestion:(NSString *)question rankedPageIndexes:(NSArray<NSNumber *> *)rankedPageIndexes keywordPageIndexes:(NSArray<NSNumber *> *)keywordPageIndexes topHitPageIndex:(NSUInteger)topHitPageIndex currentPageIndex:(NSUInteger)currentPageIndex pageCount:(NSUInteger)pageCount textLengthOfPage:(NSUInteger (^)(NSUInteger))textLength mode:(SKAskPageImagesMode)mode {
    if (mode == SKAskPageImagesModeNever || pageCount == 0)
        return [[SKAskPageImageSelection alloc] initWithPageIndexes:@[] rules:SKAskPageImageRuleNone];

    NSUInteger current = currentPageIndex < pageCount ? currentPageIndex : NSNotFound;
    NSArray<NSNumber *> *ranked = SKAskValidPages(rankedPageIndexes, pageCount);

    // Candidates in priority order; the first SKAskMaximumPageImages distinct ones win.
    NSMutableArray<NSNumber *> *chosen = [NSMutableArray array];
    SKAskPageImageRules rules = SKAskPageImageRuleNone;
    BOOL (^take)(NSNumber *) = ^BOOL(NSNumber *page) {
        if ([chosen count] >= SKAskMaximumPageImages || [chosen containsObject:page])
            return NO;
        [chosen addObject:page];
        return YES;
    };
    NSNumber *currentPage = current != NSNotFound ? [NSNumber numberWithUnsignedInteger:current] : nil;

    if (mode == SKAskPageImagesModeAlways) {
        if (currentPage)
            take(currentPage);
        for (NSNumber *page in ranked)
            take(page);
        rules |= SKAskPageImageRuleAlways;
    } else {
        BOOL visual = [self questionIsAboutSomethingVisual:question];
        BOOL position = currentPage != nil && [SKAskRequestBuilder scopeForQuestion:question ?: @""] == SKAskQuestionScopeCurrentPage;
        // rule 2, and the reader's page first for rule 1
        if (currentPage && (position || visual)) {
            take(currentPage);
            if (position)
                rules |= SKAskPageImageRuleReaderPosition;
            if (visual)
                rules |= SKAskPageImageRuleVisualQuestion;
        }
        // rule 1: the pages that rank best, in rank order
        if (visual) {
            for (NSNumber *page in ranked) {
                if ([chosen count] >= SKAskVisualRulePageLimit)
                    break;
                if (take(page))
                    rules |= SKAskPageImageRuleVisualQuestion;
            }
        }
        // rule 3: sparse pages that are genuinely relevant
        if (textLength) {
            NSMutableArray<NSNumber *> *relevant = [NSMutableArray array];
            NSArray<NSNumber *> *strongKeywordPages = SKAskValidPages(keywordPageIndexes, pageCount);
            // The top-ranked passage counts on its own only when keyword
            // search found nothing strong: then it is the best semantic
            // match ("precipitation" for a "rainfall" caption). When keyword
            // search did find strong matches, a top rank won by semantics
            // alone is not evidence (the fused rank of a tiny caption can
            // edge out the page that matched the question's words).
            if (topHitPageIndex < pageCount && ([strongKeywordPages count] == 0 || [strongKeywordPages containsObject:[NSNumber numberWithUnsignedInteger:topHitPageIndex]]))
                [relevant addObject:[NSNumber numberWithUnsignedInteger:topHitPageIndex]];
            for (NSNumber *page in strongKeywordPages) {
                if ([relevant containsObject:page] == NO)
                    [relevant addObject:page];
            }
            NSUInteger sparse = 0;
            for (NSNumber *page in relevant) {
                if (sparse >= SKAskSparseRulePageLimit)
                    break;
                if (textLength([page unsignedIntegerValue]) >= SKAskSparsePageCharacterLimit)
                    continue;
                sparse++;
                if (take(page))
                    rules |= SKAskPageImageRuleSparseText;
            }
        }
    }

    NSArray *ordered = [chosen sortedArrayUsingSelector:@selector(compare:)];
    return [[SKAskPageImageSelection alloc] initWithPageIndexes:ordered rules:rules];
}

@end
