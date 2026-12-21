//
//  SKAskDocumentTools.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Result shapes (Tests/tool-loop-shapes.md):
//  - Document text goes back as `search_result` blocks, one per page, each
//    page split into passages of a few sentences, one text block each: the
//    search-results documentation allows them in tool results, makes them
//    citable ("search_result_location", whole blocks), and numbers them
//    across the request, so a citation's search_result_index and block range
//    locate the passage exactly (no text search, unlike char_location).
//  - A tool_result holding a search_result may hold nothing else, so notes
//    (limits, pages left out, pages without text) go in a last search_result
//    titled "Note"; its citations are dropped.
//  - Bad input is an `is_error` result with a plain message saying what
//    would work.
//  - search_document answers "where does X occur" exactly: a "Search
//    summary" search_result, after the page results and before any Note,
//    lists every page on which the query occurs as written, computed over
//    the whole text. It goes after the page results so that it shifts no
//    page result's search_result_index within the tool result (the saved API
//    notes do not say how those indexes count; tool-loop-shapes.md reads
//    them as counted over every search_result in the request, which the
//    session's searchResultSources already follow, with NSNull for it as
//    for the Note). Its citations are dropped like the Note's.
//

#import "SKAskDocumentTools.h"
#import "SKAskDocumentIndex_Private.h"
#import "SKAskDocumentMap.h"
#import "SKAskChunk.h"
#import "SKAskTextChunker.h"
#import "SKAskRequestBuilder.h"
#import "SKAskBM25Index.h"

const NSUInteger SKAskMaximumToolRounds = 6;
const NSUInteger SKAskMaximumTokensPerToolCall = 15000;
const NSUInteger SKAskMaximumFetchedTokensPerQuestion = 60000;
const NSUInteger SKAskMaximumImagesPerQuestion = 6;
const NSUInteger SKAskSearchDocumentTokens = 4000;
const NSUInteger SKAskProgressNoteMaximumLength = 400;
const NSUInteger SKAskMaximumPrefetchTokens = 15000;
const NSUInteger SKAskMaximumPrefetchSections = 4;
const NSUInteger SKAskMaximumSearchSummaryEntries = 60;

// Passages in one search_document result: enough for one or two from each
// of many matching pages within SKAskSearchDocumentTokens.
static const NSUInteger SKAskMaximumSearchPassages = 20;

// Passages in a search_result: a few sentences each, so a citation selects a
// passage of the page rather than the whole page.
static const NSUInteger SKAskPassageTargetLength = 600;

static NSString * const SKAskNoteSource = @"skim://note";
static NSString * const SKAskSearchSummarySource = @"skim://search-summary";

@interface SKAskToolOutcome ()
@property (nonatomic, copy) NSString *toolUseID;
@property (nonatomic, copy) NSString *toolName;
@property (nonatomic, copy) NSDictionary *toolResult;
@property (nonatomic, getter=isError) BOOL error;
@property (nonatomic, copy) NSString *activityDescription;
@property (nonatomic, copy) NSIndexSet *pageIndexesRead;
@property (nonatomic, copy) NSArray *searchResultSources;
@property (nonatomic) NSUInteger viewPageIndex;
@property (nonatomic) NSUInteger fetchedTokens;
@property (nonatomic, copy) NSString *logSummary;
@end

@implementation SKAskToolOutcome
@synthesize toolUseID = _toolUseID, toolName = _toolName, toolResult = _toolResult, error = _error, activityDescription = _activityDescription, pageIndexesRead = _pageIndexesRead, searchResultSources = _searchResultSources, viewPageIndex = _viewPageIndex, fetchedTokens = _fetchedTokens, logSummary = _logSummary;
- (instancetype)init {
    self = [super init];
    if (self) {
        _toolUseID = @"";
        _toolName = @"";
        _toolResult = @{};
        _pageIndexesRead = [NSIndexSet indexSet];
        _searchResultSources = @[];
        _viewPageIndex = NSNotFound;
        _logSummary = @"";
    }
    return self;
}
@end

// An integer argument: an NSNumber with no fraction, or a string of digits.
static BOOL SKAskIntegerArgument(id value, NSInteger *outValue) {
    if ([value isKindOfClass:[NSNumber class]]) {
        double d = [value doubleValue];
        // floor(d) < d rather than != : the project warns on comparing floats for equality
        if (floor(d) < d || d < -1e9 || d > 1e9)
            return NO;
        *outValue = (NSInteger)d;
        return YES;
    }
    if ([value isKindOfClass:[NSString class]]) {
        NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([trimmed length] == 0 || [trimmed length] > 9 || [trimmed rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location != NSNotFound)
            return NO;
        *outValue = [trimmed integerValue];
        return YES;
    }
    return NO;
}

static NSString *SKAskShortened(NSString *string, NSUInteger length) {
    if ([string length] <= length)
        return string;
    return [[string substringToIndex:[string rangeOfComposedCharacterSequenceAtIndex:length - 1].location] stringByAppendingString:@"…"];
}

#pragma mark Words as written

// Characters the keyword index ignores inside words (SKAskBM25Index): soft
// hyphen, combining marks left by decomposition, zero-width characters,
// variation selectors.
static BOOL SKAskIgnorableCharacter(unichar ch) {
    return ch == 0x00AD || (ch >= 0x0300 && ch <= 0x036F) || (ch >= 0x200B && ch <= 0x200D) || ch == 0x2060 || ch == 0xFEFF || (ch >= 0xFE00 && ch <= 0xFE0F);
}

// Han and kana, written without spaces: each character is a word of its own,
// so a phrase of them still matches as a sequence.
static BOOL SKAskIdeographCharacter(unichar ch) {
    return (ch >= 0x3040 && ch <= 0x30FF && ch != 0x30FB) || (ch >= 0x31F0 && ch <= 0x31FF) || (ch >= 0x3400 && ch <= 0x4DBF) || (ch >= 0x4E00 && ch <= 0x9FFF) || (ch >= 0xF900 && ch <= 0xFAFF);
}

// `string` as its words, as written (no stemming, stopwords kept), with the
// index's normalisation: words hyphenated across a line joined, case and
// diacritics folded, compatibility forms decomposed, punctuation dropped.
// The result is " w1 w2 ... wn " (a single space when there are none), so a
// phrase is found on word boundaries by a literal search for " p1 p2 ".
static NSString *SKAskPlainWordString(NSString *string) {
    NSString *folded = [[[SKAskBM25Index stringByJoiningHyphenatedLineBreaksInString:string ?: @""] decomposedStringWithCompatibilityMapping] lowercaseString];
    NSUInteger n = [folded length], i, k = 0;
    static NSCharacterSet *alphanumerics = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        alphanumerics = [NSCharacterSet alphanumericCharacterSet];
    });
    unichar *c = malloc((n + 1) * sizeof(unichar));
    unichar *o = malloc((2 * n + 2) * sizeof(unichar));
    if (c == NULL || o == NULL) {
        free(c);
        free(o);
        return @" ";
    }
    [folded getCharacters:c range:NSMakeRange(0, n)];
    o[k++] = ' ';
    for (i = 0; i < n; i++) {
        unichar ch = c[i];
        if (SKAskIgnorableCharacter(ch))
            continue;
        if (SKAskIdeographCharacter(ch)) {
            if (o[k - 1] != ' ')
                o[k++] = ' ';
            o[k++] = ch;
            o[k++] = ' ';
        } else if ((ch >= 0xD800 && ch <= 0xDFFF) || [alphanumerics characterIsMember:ch]) {
            o[k++] = ch;
        } else if (o[k - 1] != ' ') {
            o[k++] = ' ';
        }
    }
    if (o[k - 1] != ' ')
        o[k++] = ' ';
    NSString *result = [[NSString alloc] initWithCharacters:o length:k];
    free(c);
    free(o);
    return result;
}

static NSArray<NSString *> *SKAskPlainWords(NSString *string) {
    NSString *plain = [SKAskPlainWordString(string) stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" "]];
    return [plain length] > 0 ? [plain componentsSeparatedByString:@" "] : @[];
}

// Occurrences of `needle` (" p1 p2 ") in `haystack` (" w1 ... "), counting
// repeats that share a space ("a a" holds " a " twice).
static NSUInteger SKAskOccurrenceCount(NSString *haystack, NSString *needle) {
    NSUInteger count = 0, from = 0, length = [haystack length];
    if ([needle length] < 3)
        return 0;
    while (from < length) {
        NSRange found = [haystack rangeOfString:needle options:NSLiteralSearch range:NSMakeRange(from, length - from)];
        if (found.location == NSNotFound)
            break;
        count++;
        from = NSMaxRange(found) - 1;
    }
    return count;
}

// "2, 9, 14-20" for zero-based pages (shown 1-based), runs of three or more
// as ranges, at most `maximumEntries` entries, then " and N more pages".
static NSString *SKAskCappedPageList(NSIndexSet *pages, NSUInteger maximumEntries) {
    NSMutableArray<NSString *> *entries = [NSMutableArray array];
    __block NSUInteger listedPages = 0;
    [pages enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) {
        NSUInteger page = range.location;
        while (page < NSMaxRange(range)) {
            if ([entries count] >= maximumEntries) {
                *stop = YES;
                return;
            }
            NSUInteger runEnd = NSMaxRange(range);
            if (runEnd - page >= 3) {
                [entries addObject:[NSString stringWithFormat:@"%lu-%lu", (unsigned long)(page + 1), (unsigned long)runEnd]];
                listedPages += runEnd - page;
                page = runEnd;
            } else {
                [entries addObject:[NSString stringWithFormat:@"%lu", (unsigned long)(page + 1)]];
                listedPages++;
                page++;
            }
        }
    }];
    NSString *list = [entries componentsJoinedByString:@", "];
    if (listedPages < [pages count]) {
        NSUInteger more = [pages count] - listedPages;
        list = [NSString stringWithFormat:@"%@ and %lu more page%@", list, (unsigned long)more, more == 1 ? @"" : @"s"];
    }
    return list;
}

static NSString *SKAskCount(NSUInteger count, NSString *singular, NSString *plural) {
    return [NSString stringWithFormat:@"%lu %@", (unsigned long)count, count == 1 ? singular : plural];
}

static NSComparisonResult SKAskCompareChunksByIndex(SKAskChunk *a, SKAskChunk *b) {
    if ([a chunkIndex] < [b chunkIndex]) return NSOrderedAscending;
    if ([a chunkIndex] > [b chunkIndex]) return NSOrderedDescending;
    return NSOrderedSame;
}

#pragma mark Pre-fetch

@interface SKAskPrefetch ()
@property (nonatomic, copy) NSArray<SKAskChunk *> *chunks;
@property (nonatomic, copy) NSIndexSet *namedPageIndexes;
@property (nonatomic, copy) NSArray<SKAskOutlineEntry *> *sections;
@property (nonatomic, copy) NSArray<SKAskOutlineEntry *> *skippedSections;
@end

@implementation SKAskPrefetch

@synthesize chunks = _chunks, namedPageIndexes = _namedPageIndexes, sections = _sections, skippedSections = _skippedSections;

- (instancetype)init {
    self = [super init];
    if (self) {
        _chunks = @[];
        _namedPageIndexes = [NSIndexSet indexSet];
        _sections = @[];
        _skippedSections = @[];
    }
    return self;
}

static NSString *SKAskRunsString(NSIndexSet *pages) {
    NSMutableArray *parts = [NSMutableArray array];
    [pages enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) {
        if (range.length == 1)
            [parts addObject:[NSString stringWithFormat:@"%lu", (unsigned long)(range.location + 1)]];
        else
            [parts addObject:[NSString stringWithFormat:@"%lu-%lu", (unsigned long)(range.location + 1), (unsigned long)NSMaxRange(range)]];
    }];
    return [parts componentsJoinedByString:@", "];
}

- (NSString *)logDescriptionForWholePageIndexes:(NSIndexSet *)wholePageIndexes {
    NSMutableIndexSet *rest = [wholePageIndexes mutableCopy] ?: [NSMutableIndexSet indexSet];
    NSMutableArray *parts = [NSMutableArray array];
    for (SKAskOutlineEntry *section in _sections) {
        NSRange range = NSMakeRange([section firstPageIndex], [section lastPageIndex] - [section firstPageIndex] + 1);
        NSIndexSet *pages = [NSIndexSet indexSetWithIndexesInRange:range];
        [parts addObject:[NSString stringWithFormat:@"%@ (section %@)", SKAskRunsString(pages), [section identifier]]];
        [rest removeIndexesInRange:range];
    }
    NSIndexSet *named = _namedPageIndexes ?: [NSIndexSet indexSet];
    NSMutableIndexSet *namedSent = [NSMutableIndexSet indexSet];
    [named enumerateIndexesUsingBlock:^(NSUInteger page, BOOL *stop) {
        if ([rest containsIndex:page])
            [namedSent addIndex:page];
    }];
    if ([namedSent count] > 0) {
        [parts addObject:[NSString stringWithFormat:@"%@ (named)", SKAskRunsString(namedSent)]];
        [rest removeIndexes:namedSent];
    }
    if ([rest count] > 0)
        [parts addObject:SKAskRunsString(rest)];
    if ([parts count] == 0)
        return @"none";
    return [@"pages " stringByAppendingString:[parts componentsJoinedByString:@", "]];
}

@end

@implementation SKAskToolDispatcher {
    SKAskDocumentIndex *_index;
    SKAskDocumentMap *_map;
    NSUInteger _imagesUsed;
    NSUInteger _fetchedTokens;
    BOOL _budgetExhausted;
    NSMutableIndexSet *_pagesRead;
    NSMutableArray<NSNumber *> *_viewedPages;
    BOOL _lastToolRound;
    // search_document's view of the whole text, built at its first call
    NSArray<NSString *> *_pageTexts;        // a page's merged chunk texts, "" without text
    NSArray<NSString *> *_plainPages;       // SKAskPlainWordString of each page text
    NSArray *_pageTokenSets;                // NSSet of index tokens per page, on demand
    NSMutableIndexSet *_pagesWithoutText;
    NSMutableDictionary<NSNumber *, NSArray<SKAskChunk *> *> *_passagesByPage;
}

@synthesize fetchedTokens = _fetchedTokens, budgetExhausted = _budgetExhausted, lastToolRound = _lastToolRound;

- (instancetype)initWithIndex:(SKAskDocumentIndex *)index map:(SKAskDocumentMap *)map imagesAlreadyUsed:(NSUInteger)imagesAlreadyUsed {
    self = [super init];
    if (self) {
        _index = index;
        _map = map;
        _imagesUsed = imagesAlreadyUsed;
        _pagesRead = [[NSMutableIndexSet alloc] init];
        _viewedPages = [[NSMutableArray alloc] init];
    }
    return self;
}

- (NSIndexSet *)pageIndexesRead {
    return [_pagesRead copy];
}

- (NSArray<NSNumber *> *)viewedPageIndexes {
    return [_viewedPages copy];
}

#pragma mark Definitions

+ (NSArray<NSDictionary *> *)toolDefinitionsIncludingSections:(BOOL)includeSections {
    NSMutableArray *tools = [NSMutableArray array];
    [tools addObject:@{@"name": @"read_pages",
                       @"description": @"Read the full text of a range of pages of the PDF the reader has open. The passages sent with the question are excerpts: a page usually has more text than its passage shows. So read the pages before saying what a page or page range contains or lacks, before listing or counting everything on them, and for the table of contents or the text around a passage. Pages are 1-based positions in the file, as in the document map, not the printed page numbers. One call returns at most about 15,000 tokens of text; a larger range returns its first pages and says which pages were left out. The text comes back as citable search results, one per page; pages without a text layer (scans) are listed so you can look at them with view_page.",
                       @"input_schema": @{@"type": @"object",
                                          @"properties": @{@"first": @{@"type": @"integer", @"description": @"First page to read, 1-based position in the file."},
                                                           @"last": @{@"type": @"integer", @"description": @"Last page to read, inclusive. Use the same number as first for one page."}},
                                          @"required": @[@"first", @"last"]}}];
    if (includeSections)
        [tools addObject:@{@"name": @"read_section",
                           @"description": @"Read the full text of one section of the PDF, by its id in the document map's outline (for example s2 for a chapter or s2.3 for a subsection). Use it for any question about a named section or chapter: what is in it, listing or counting what it contains, summarising it, comparing it with another; call it even when passages from that section were sent, since they are only excerpts. It reads the section's pages with the same size limit as read_pages and says which pages were left out if the section is longer.",
                           @"input_schema": @{@"type": @"object",
                                              @"properties": @{@"section": @{@"type": @"string", @"description": @"A section id from the document map, such as s2 or s2.3."}},
                                              @"required": @[@"section"]}}];
    [tools addObject:@{@"name": @"search_document",
                       @"description": @"Find where a word, name or phrase occurs in the PDF. The result has citable passages from the matching pages (about 4,000 tokens, in page order, one per page before a second from any page) and then a search summary computed over the full text of every page: every page on which the query occurs exactly as written (ignoring case and punctuation), with the number of occurrences; for several words with no exact match of the phrase, the pages that contain all of them. That page list is complete, so you do not need to read the document to confirm where something occurs or that it occurs nowhere else. Use words as they appear in the text; a short query works best.",
                       @"input_schema": @{@"type": @"object",
                                          @"properties": @{@"query": @{@"type": @"string", @"description": @"The words to search for."}},
                                          @"required": @[@"query"]}}];
    [tools addObject:@{@"name": @"view_page",
                       @"description": @"Look at one page of the PDF as an image: for figures, diagrams, charts, tables, equations set as images, layout, or scanned pages without a text layer. Text you read this way cannot be cited, so prefer read_pages for ordinary text. At most 6 page images per question, counting any sent with the question.",
                       @"input_schema": @{@"type": @"object",
                                          @"properties": @{@"page": @{@"type": @"integer", @"description": @"The page to look at, 1-based position in the file."}},
                                          @"required": @[@"page"]}}];
    return tools;
}

#pragma mark Results

static NSDictionary *SKAskErrorResult(NSString *toolUseID, NSString *message) {
    return @{@"type": @"tool_result", @"tool_use_id": toolUseID, @"is_error": @YES, @"content": message};
}

static NSDictionary *SKAskTextResult(NSString *toolUseID, NSString *message) {
    return @{@"type": @"tool_result", @"tool_use_id": toolUseID, @"content": message};
}

- (NSString *)lastRoundSentence {
    return @"That was the last reading round: write your answer now, with what you have.";
}

- (NSString *)sentenceWithLastRound:(NSString *)message {
    return _lastToolRound ? [NSString stringWithFormat:@"%@ %@", message, [self lastRoundSentence]] : message;
}

- (NSString *)budgetMessage {
    return [NSString stringWithFormat:@"The reading limit for this question (about %lu tokens of document text) has been reached. Answer now with what you have, and say what you could not read.", (unsigned long)SKAskMaximumFetchedTokensPerQuestion];
}

- (NSString *)pageListString:(NSIndexSet *)pages {
    NSMutableArray *parts = [NSMutableArray array];
    [pages enumerateRangesUsingBlock:^(NSRange range, BOOL *stop) {
        if (range.length == 1)
            [parts addObject:[NSString stringWithFormat:@"%lu", (unsigned long)(range.location + 1)]];
        else
            [parts addObject:[NSString stringWithFormat:@"%lu-%lu", (unsigned long)(range.location + 1), (unsigned long)NSMaxRange(range)]];
    }];
    return [parts componentsJoinedByString:@", "];
}

// The passages of one page: its chunks merged (they overlap), then cut at
// sentence boundaries into blocks of about SKAskPassageTargetLength
// characters. Each passage's text is exactly the page substring at its range.
- (NSArray<SKAskChunk *> *)passagesOfPage:(NSUInteger)pageIndex {
    NSNumber *key = [NSNumber numberWithUnsignedInteger:pageIndex];
    NSArray<SKAskChunk *> *cached = [_passagesByPage objectForKey:key];
    if (cached)
        return cached;
    NSMutableArray<SKAskChunk *> *passages = [NSMutableArray array];
    for (SKAskChunk *chunk in [SKAskRequestBuilder documentChunksForChunks:[_index chunksOnPageIndex:pageIndex]])
        [passages addObjectsFromArray:[[self class] passagesOfChunk:chunk]];
    if (_passagesByPage == nil)
        _passagesByPage = [[NSMutableDictionary alloc] init];
    [_passagesByPage setObject:passages forKey:key];
    return passages;
}

+ (NSArray<SKAskChunk *> *)passagesOfChunk:(SKAskChunk *)chunk {
    NSString *text = [chunk text];
    NSArray<NSValue *> *sentences = [SKAskTextChunker sentenceRangesInString:text];
    NSMutableArray *passages = [NSMutableArray array];
    NSUInteger start = NSNotFound, end = 0;
    NSUInteger i, count = [sentences count];
    for (i = 0; i <= count; i++) {
        NSRange range = i < count ? [[sentences objectAtIndex:i] rangeValue] : NSMakeRange(NSNotFound, 0);
        if (start != NSNotFound && (range.location == NSNotFound || NSMaxRange(range) - start > SKAskPassageTargetLength)) {
            NSRange passage = NSMakeRange(start, end - start);
            [passages addObject:[[SKAskChunk alloc] initWithChunkIndex:[chunk chunkIndex] pageIndex:[chunk pageIndex] pageRange:NSMakeRange([chunk pageRange].location + passage.location, passage.length) text:[text substringWithRange:passage] pageLabel:[chunk pageLabel]]];
            start = NSNotFound;
        }
        if (range.location == NSNotFound)
            break;
        if (start == NSNotFound)
            start = range.location;
        end = NSMaxRange(range);
    }
    if ([passages count] == 0 && [[text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] length] > 0)
        [passages addObject:chunk];
    return passages;
}

// `excerpts`: the passages are a selection from the page (search_document),
// not its whole text, and the title says so.
- (NSDictionary *)searchResultForPage:(NSUInteger)pageIndex passages:(NSArray<SKAskChunk *> *)passages {
    return [self searchResultForPage:pageIndex passages:passages excerpts:NO];
}

- (NSDictionary *)searchResultForPage:(NSUInteger)pageIndex passages:(NSArray<SKAskChunk *> *)passages excerpts:(BOOL)excerpts {
    NSMutableArray *content = [NSMutableArray arrayWithCapacity:[passages count]];
    for (SKAskChunk *passage in passages)
        [content addObject:@{@"type": @"text", @"text": [passage text]}];
    NSString *title = [NSString stringWithFormat:excerpts ? @"Page %@ (excerpt)" : @"Page %@", [_map describePageIndex:pageIndex]];
    return @{@"type": @"search_result",
             @"source": [NSString stringWithFormat:@"skim://page/%lu", (unsigned long)(pageIndex + 1)],
             @"title": title,
             @"content": content,
             @"citations": @{@"enabled": @YES}};
}

- (NSDictionary *)noteSearchResult:(NSArray<NSString *> *)notes {
    return @{@"type": @"search_result",
             @"source": SKAskNoteSource,
             @"title": @"Note",
             @"content": @[@{@"type": @"text", @"text": [notes componentsJoinedByString:@" "]}],
             @"citations": @{@"enabled": @YES}};
}

static NSUInteger SKAskPassageTokens(NSArray<SKAskChunk *> *passages) {
    NSUInteger tokens = 0;
    for (SKAskChunk *passage in passages)
        tokens += [SKAskDocumentIndex estimatedTokenCountForString:[passage text]];
    return tokens;
}

// The text of pages [first, last] as a tool result, within the per-call and
// per-question limits. `prefixNote`: said first in the note when there is one.
- (SKAskToolOutcome *)pagesOutcomeFrom:(NSUInteger)first to:(NSUInteger)last toolUseID:(NSString *)toolUseID prefixNote:(NSString *)prefixNote clampedNote:(NSString *)clampedNote {
    SKAskToolOutcome *outcome = [[SKAskToolOutcome alloc] init];
    NSUInteger questionRemaining = SKAskMaximumFetchedTokensPerQuestion > _fetchedTokens ? SKAskMaximumFetchedTokensPerQuestion - _fetchedTokens : 0;
    if (questionRemaining == 0) {
        _budgetExhausted = YES;
        [outcome setToolResult:SKAskTextResult(toolUseID, [self budgetMessage])];
        [outcome setLogSummary:@"budget used up"];
        return outcome;
    }
    NSUInteger allowance = MIN(SKAskMaximumTokensPerToolCall, questionRemaining), used = 0, page;
    NSMutableArray *content = [NSMutableArray array], *sources = [NSMutableArray array];
    NSMutableIndexSet *included = [NSMutableIndexSet indexSet], *withoutText = [NSMutableIndexSet indexSet];
    NSUInteger leftOutFrom = NSNotFound, cutPage = NSNotFound;
    for (page = first; page <= last; page++) {
        NSArray<SKAskChunk *> *passages = [self passagesOfPage:page];
        if ([passages count] == 0) {
            [withoutText addIndex:page];
            continue;
        }
        NSUInteger cost = SKAskPassageTokens(passages);
        if (used + cost > allowance) {
            if (used == 0) {
                // a single page larger than the allowance: its first passages
                NSMutableArray *partial = [NSMutableArray array];
                for (SKAskChunk *passage in passages) {
                    NSUInteger passageCost = [SKAskDocumentIndex estimatedTokenCountForString:[passage text]];
                    if (used + passageCost > allowance)
                        break;
                    [partial addObject:passage];
                    used += passageCost;
                }
                if ([partial count] > 0) {
                    [content addObject:[self searchResultForPage:page passages:partial]];
                    [sources addObject:partial];
                    [included addIndex:page];
                    cutPage = page;
                }
                leftOutFrom = page + 1;
            } else {
                leftOutFrom = page;
            }
            break;
        }
        [content addObject:[self searchResultForPage:page passages:passages]];
        [sources addObject:passages];
        [included addIndex:page];
        used += cost;
    }
    if (leftOutFrom != NSNotFound && leftOutFrom > last)
        leftOutFrom = NSNotFound;

    NSMutableArray<NSString *> *notes = [NSMutableArray array];
    if ([prefixNote length] > 0)
        [notes addObject:prefixNote];
    if ([clampedNote length] > 0)
        [notes addObject:clampedNote];
    if (cutPage != NSNotFound)
        [notes addObject:[NSString stringWithFormat:@"Page %lu is longer than one call can return; only its beginning is included.", (unsigned long)(cutPage + 1)]];
    if (leftOutFrom != NSNotFound) {
        BOOL budget = allowance < SKAskMaximumTokensPerToolCall;
        if (budget)
            [notes addObject:[NSString stringWithFormat:@"Pages %lu-%lu were left out because the reading limit for this question is nearly used up.", (unsigned long)(leftOutFrom + 1), (unsigned long)(last + 1)]];
        else
            [notes addObject:[NSString stringWithFormat:@"Pages %lu-%lu were left out because one call returns at most about %lu tokens; call read_pages again starting at page %lu if you need them.", (unsigned long)(leftOutFrom + 1), (unsigned long)(last + 1), (unsigned long)SKAskMaximumTokensPerToolCall, (unsigned long)(leftOutFrom + 1)]];
    }
    if ([withoutText count] > 0)
        [notes addObject:[NSString stringWithFormat:@"Pages %@ have no text layer (scanned or only drawings); use view_page to look at them.", [self pageListString:withoutText]]];
    if (_lastToolRound)
        [notes addObject:[self lastRoundSentence]];

    _fetchedTokens += used;
    // the next page did not fit in what is left of the question's budget:
    // the budget is as good as used up, so the session ends the reading
    if (_fetchedTokens >= SKAskMaximumFetchedTokensPerQuestion || (leftOutFrom != NSNotFound && allowance < SKAskMaximumTokensPerToolCall))
        _budgetExhausted = YES;
    [_pagesRead addIndexes:included];

    if ([content count] == 0) {
        // nothing to cite: a plain text result
        NSString *message = [notes count] > 0 ? [notes componentsJoinedByString:@" "] : @"These pages have no text.";
        if (_budgetExhausted)
            message = [[self budgetMessage] stringByAppendingString:_lastToolRound ? [@" " stringByAppendingString:[self lastRoundSentence]] : @""];
        [outcome setToolResult:SKAskTextResult(toolUseID, message)];
    } else {
        if ([notes count] > 0) {
            [content addObject:[self noteSearchResult:notes]];
            [sources addObject:[NSNull null]];
        }
        [outcome setToolResult:@{@"type": @"tool_result", @"tool_use_id": toolUseID, @"content": content}];
    }
    [outcome setSearchResultSources:sources];
    [outcome setPageIndexesRead:included];
    [outcome setFetchedTokens:used];
    [outcome setLogSummary:[NSString stringWithFormat:@"pages %lu-%lu: %lu with text (%@), %lu without, ~%lu tokens%@", (unsigned long)(first + 1), (unsigned long)(last + 1), (unsigned long)[included count], [self pageListString:included], (unsigned long)[withoutText count], (unsigned long)used, leftOutFrom != NSNotFound ? [NSString stringWithFormat:@", left out from %lu", (unsigned long)(leftOutFrom + 1)] : @""]];
    return outcome;
}

- (NSString *)activityForFirst:(NSUInteger)first last:(NSUInteger)last {
    if (first == last)
        return [NSString stringWithFormat:NSLocalizedString(@"Reading p. %@…", @"Find and Ask status while Claude reads one page; argument is the printed page label"), [_map labelForPageIndex:first]];
    return [NSString stringWithFormat:NSLocalizedString(@"Reading pp. %@–%@…", @"Find and Ask status while Claude reads pages; arguments are printed page labels"), [_map labelForPageIndex:first], [_map labelForPageIndex:last]];
}

- (SKAskToolOutcome *)outcomeForToolUseBlock:(NSDictionary *)block {
    NSString *toolUseID = [[block objectForKey:@"id"] isKindOfClass:[NSString class]] ? [block objectForKey:@"id"] : @"";
    NSString *name = [[block objectForKey:@"name"] isKindOfClass:[NSString class]] ? [block objectForKey:@"name"] : @"";
    NSDictionary *input = [[block objectForKey:@"input"] isKindOfClass:[NSDictionary class]] ? [block objectForKey:@"input"] : @{};
    NSUInteger pageCount = [_map pageCount];
    SKAskToolOutcome *outcome = nil;
    NSString *errorMessage = nil;

    if ([name isEqualToString:@"read_pages"]) {
        NSInteger first = 0, last = 0;
        BOOL hasFirst = SKAskIntegerArgument([input objectForKey:@"first"], &first);
        BOOL hasLast = SKAskIntegerArgument([input objectForKey:@"last"], &last);
        if (hasFirst == NO)
            errorMessage = @"read_pages needs \"first\", a whole page number.";
        else if (hasLast == NO)
            last = first;
        if (errorMessage == nil && (first < 1 || (NSUInteger)first > pageCount))
            errorMessage = [NSString stringWithFormat:@"There is no page %ld: the document has pages 1 to %lu (positions in the file, as in the document map).", (long)first, (unsigned long)pageCount];
        else if (errorMessage == nil && last < first)
            errorMessage = [NSString stringWithFormat:@"\"last\" (%ld) is before \"first\" (%ld); use first <= last.", (long)last, (long)first];
        if (errorMessage == nil) {
            NSString *clamped = nil;
            if ((NSUInteger)last > pageCount) {
                clamped = [NSString stringWithFormat:@"The document ends at page %lu; pages after it do not exist.", (unsigned long)pageCount];
                last = (NSInteger)pageCount;
            }
            outcome = [self pagesOutcomeFrom:(NSUInteger)first - 1 to:(NSUInteger)last - 1 toolUseID:toolUseID prefixNote:nil clampedNote:clamped];
            [outcome setActivityDescription:[self activityForFirst:(NSUInteger)first - 1 last:(NSUInteger)last - 1]];
            [outcome setLogSummary:[@"read_pages " stringByAppendingString:[outcome logSummary]]];
        }
    } else if ([name isEqualToString:@"read_section"]) {
        id section = [input objectForKey:@"section"];
        SKAskOutlineEntry *entry = [section isKindOfClass:[NSString class]] ? [_map entryWithIdentifier:section] : nil;
        if ([_map hasOutline] == NO)
            errorMessage = @"This document has no outline, so there are no sections; use read_pages with page numbers instead.";
        else if (entry == nil)
            errorMessage = [NSString stringWithFormat:@"There is no section \"%@\". Use an id from the document map's outline, such as s1 or s2.3.", [section isKindOfClass:[NSString class]] ? SKAskShortened(section, 40) : @""];
        else {
            NSString *prefix = [NSString stringWithFormat:@"Section %@ \"%@\" covers pages %lu-%lu.", [entry identifier], [entry title], (unsigned long)([entry firstPageIndex] + 1), (unsigned long)([entry lastPageIndex] + 1)];
            outcome = [self pagesOutcomeFrom:[entry firstPageIndex] to:MIN([entry lastPageIndex], pageCount - 1) toolUseID:toolUseID prefixNote:prefix clampedNote:nil];
            [outcome setActivityDescription:[NSString stringWithFormat:NSLocalizedString(@"Reading “%@”…", @"Find and Ask status while Claude reads a section; argument is the section title"), SKAskShortened([entry title], 40)]];
            [outcome setLogSummary:[NSString stringWithFormat:@"read_section %@ %@", [entry identifier], [outcome logSummary]]];
        }
    } else if ([name isEqualToString:@"search_document"]) {
        id query = [input objectForKey:@"query"];
        NSString *trimmed = [query isKindOfClass:[NSString class]] ? [query stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        if ([trimmed length] == 0)
            errorMessage = @"search_document needs \"query\": the words to search for.";
        else
            outcome = [self searchOutcomeForQuery:trimmed toolUseID:toolUseID];
    } else if ([name isEqualToString:@"view_page"]) {
        NSInteger page = 0;
        if (SKAskIntegerArgument([input objectForKey:@"page"], &page) == NO)
            errorMessage = @"view_page needs \"page\", a whole page number.";
        else if (page < 1 || (NSUInteger)page > pageCount)
            errorMessage = [NSString stringWithFormat:@"There is no page %ld: the document has pages 1 to %lu (positions in the file, as in the document map).", (long)page, (unsigned long)pageCount];
        else if (_imagesUsed >= SKAskMaximumImagesPerQuestion) {
            outcome = [[SKAskToolOutcome alloc] init];
            [outcome setToolResult:SKAskTextResult(toolUseID, [self sentenceWithLastRound:[NSString stringWithFormat:@"No more page images can be sent for this question (at most %lu). Use read_pages for the text of page %ld, or answer with what you have.", (unsigned long)SKAskMaximumImagesPerQuestion, (long)page]])];
            [outcome setLogSummary:[NSString stringWithFormat:@"view_page %ld refused: image limit", (long)page]];
        } else {
            outcome = [[SKAskToolOutcome alloc] init];
            [outcome setViewPageIndex:(NSUInteger)page - 1];
            _imagesUsed++;
            [outcome setActivityDescription:[NSString stringWithFormat:NSLocalizedString(@"Looking at p. %@…", @"Find and Ask status while Claude looks at a page image; argument is the printed page label"), [_map labelForPageIndex:(NSUInteger)page - 1]]];
            [outcome setToolResult:SKAskErrorResult(toolUseID, @"The page could not be rendered.")]; // replaced once rendered
            [outcome setLogSummary:[NSString stringWithFormat:@"view_page %ld", (long)page]];
        }
    } else {
        errorMessage = [NSString stringWithFormat:@"There is no tool \"%@\". The tools are read_pages, %@search_document and view_page.", SKAskShortened(name, 40), [_map hasOutline] ? @"read_section, " : @""];
    }

    if (outcome == nil) {
        outcome = [[SKAskToolOutcome alloc] init];
        [outcome setError:YES];
        [outcome setToolResult:SKAskErrorResult(toolUseID, [self sentenceWithLastRound:errorMessage ?: @"The call could not be carried out."])];
        [outcome setLogSummary:[NSString stringWithFormat:@"%@ rejected (bad input)", SKAskShortened(name, 40)]];
    }
    [outcome setToolUseID:toolUseID];
    [outcome setToolName:name];
    return outcome;
}

// The whole text as search_document sees it, built once per dispatcher.
- (void)prepareSearchText {
    if (_plainPages)
        return;
    NSUInteger pageCount = [_map pageCount], page;
    NSMutableArray *texts = [NSMutableArray arrayWithCapacity:pageCount], *plain = [NSMutableArray arrayWithCapacity:pageCount];
    _pagesWithoutText = [[NSMutableIndexSet alloc] init];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (page = 0; page < pageCount; page++) {
        NSMutableArray *parts = [NSMutableArray array];
        for (SKAskChunk *chunk in [SKAskRequestBuilder documentChunksForChunks:[_index chunksOnPageIndex:page]])
            [parts addObject:[chunk text]];
        // merged chunks of a page are disjoint, so nothing is counted twice
        NSString *text = [parts componentsJoinedByString:@"\n"];
        if ([[text stringByTrimmingCharactersInSet:whitespace] length] == 0) {
            [_pagesWithoutText addIndex:page];
            text = @"";
        }
        [texts addObject:text];
        [plain addObject:SKAskPlainWordString(text)];
    }
    _pageTexts = texts;
    _plainPages = plain;
}

- (NSSet<NSString *> *)tokenSetOfPage:(NSUInteger)page {
    if (_pageTokenSets == nil) {
        NSMutableArray *sets = [NSMutableArray arrayWithCapacity:[_pageTexts count]];
        for (NSString *text in _pageTexts)
            [sets addObject:[NSSet setWithArray:[SKAskBM25Index tokensForString:text]]];
        _pageTokenSets = sets;
    }
    return page < [_pageTokenSets count] ? [_pageTokenSets objectAtIndex:page] : [NSSet set];
}

static NSUInteger SKAskSharedTermCount(NSString *text, NSSet<NSString *> *terms) {
    if ([terms count] == 0)
        return 0;
    NSMutableSet *shared = [[SKAskDocumentIndex significantTermsForString:text] mutableCopy];
    [shared intersectSet:terms];
    return [shared count];
}

// `passages` sorted by score, best first; equal scores keep page order.
static NSArray<SKAskChunk *> *SKAskPassagesByScore(NSArray<SKAskChunk *> *passages, NSArray<NSNumber *> *scores) {
    NSMutableArray *order = [NSMutableArray array];
    NSUInteger i;
    for (i = 0; i < [passages count]; i++) {
        if ([[scores objectAtIndex:i] unsignedIntegerValue] > 0)
            [order addObject:[NSNumber numberWithUnsignedInteger:i]];
    }
    [order sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        NSUInteger sa = [[scores objectAtIndex:[a unsignedIntegerValue]] unsignedIntegerValue], sb = [[scores objectAtIndex:[b unsignedIntegerValue]] unsignedIntegerValue];
        if (sa > sb) return NSOrderedAscending;
        if (sa < sb) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:[order count]];
    for (NSNumber *position in order)
        [result addObject:[passages objectAtIndex:[position unsignedIntegerValue]]];
    return result;
}

- (SKAskToolOutcome *)searchOutcomeForQuery:(NSString *)query toolUseID:(NSString *)toolUseID {
    SKAskToolOutcome *outcome = [[SKAskToolOutcome alloc] init];
    [outcome setActivityDescription:[NSString stringWithFormat:NSLocalizedString(@"Searching for “%@”…", @"Find and Ask status while Claude searches the document; argument is the search query"), SKAskShortened(query, 40)]];
    NSUInteger questionRemaining = SKAskMaximumFetchedTokensPerQuestion > _fetchedTokens ? SKAskMaximumFetchedTokensPerQuestion - _fetchedTokens : 0;
    if (questionRemaining == 0) {
        _budgetExhausted = YES;
        [outcome setToolResult:SKAskTextResult(toolUseID, [self budgetMessage])];
        [outcome setLogSummary:@"search_document: budget used up"];
        return outcome;
    }
    NSUInteger budget = MIN(SKAskSearchDocumentTokens, questionRemaining);
    [self prepareSearchText];

    // 1. The complete answer to "where does it occur", over the whole text.
    NSArray<NSString *> *queryWords = SKAskPlainWords(query);
    NSString *needle = SKAskPlainWordString(query);
    NSString *shownQuery = SKAskShortened([queryWords componentsJoinedByString:@" "], 80);
    NSMutableArray<NSString *> *summary = [NSMutableArray array];
    NSMutableIndexSet *listedPages = nil; // the pages the summary lists, when it lists any
    NSMutableArray<NSNumber *> *pageOrder = [NSMutableArray array];
    NSMutableDictionary<NSNumber *, NSArray<SKAskChunk *> *> *candidates = [NSMutableDictionary dictionary];
    NSString *mode = @"ranked";
    NSUInteger page, pageCount = [_plainPages count];
    if ([queryWords count] > 0) {
        NSMutableIndexSet *exactPages = [NSMutableIndexSet indexSet];
        NSUInteger occurrences = 0;
        for (page = 0; page < pageCount; page++) {
            NSUInteger count = SKAskOccurrenceCount([_plainPages objectAtIndex:page], needle);
            if (count > 0) {
                [exactPages addIndex:page];
                occurrences += count;
            }
        }
        if ([exactPages count] > 0) {
            mode = @"exact";
            listedPages = exactPages;
            [summary addObject:[NSString stringWithFormat:@"Exact matches for \"%@\": %@ (%@), %@.", shownQuery, SKAskCount([exactPages count], @"page", @"pages"), SKAskCappedPageList(exactPages, SKAskMaximumSearchSummaryEntries), SKAskCount(occurrences, @"occurrence", @"occurrences")]];
            NSSet *terms = [SKAskDocumentIndex significantTermsForString:query];
            [exactPages enumerateIndexesUsingBlock:^(NSUInteger matchPage, BOOL *stop) {
                NSArray<SKAskChunk *> *passages = [self passagesOfPage:matchPage];
                NSMutableArray *scores = [NSMutableArray arrayWithCapacity:[passages count]];
                for (SKAskChunk *passage in passages)
                    [scores addObject:[NSNumber numberWithUnsignedInteger:SKAskOccurrenceCount(SKAskPlainWordString([passage text]), needle)]];
                NSArray *best = SKAskPassagesByScore(passages, scores);
                if ([best count] == 0) {
                    // the phrase runs across two passages: those with its words
                    [scores removeAllObjects];
                    for (SKAskChunk *passage in passages)
                        [scores addObject:[NSNumber numberWithUnsignedInteger:SKAskSharedTermCount([passage text], terms)]];
                    best = SKAskPassagesByScore(passages, scores);
                }
                if ([best count] == 0 && [passages count] > 0)
                    best = @[[passages firstObject]];
                NSNumber *key = [NSNumber numberWithUnsignedInteger:matchPage];
                [pageOrder addObject:key];
                [candidates setObject:best forKey:key];
            }];
        } else {
            [summary addObject:[NSString stringWithFormat:@"No exact matches for \"%@\" on any page.", shownQuery]];
            NSSet<NSString *> *terms = [SKAskDocumentIndex significantTermsForString:query];
            if ([queryWords count] >= 2 && [terms count] > 0) {
                NSMutableArray *shownWords = [NSMutableArray array];
                for (NSString *word in queryWords) {
                    if ([[SKAskDocumentIndex significantTermsForString:word] count] > 0 && [shownWords containsObject:word] == NO)
                        [shownWords addObject:word];
                }
                NSString *wordList = [shownWords componentsJoinedByString:@", "];
                NSMutableIndexSet *allPages = [NSMutableIndexSet indexSet];
                for (page = 0; page < pageCount; page++) {
                    if ([_pagesWithoutText containsIndex:page] == NO && [terms isSubsetOfSet:[self tokenSetOfPage:page]])
                        [allPages addIndex:page];
                }
                if ([allPages count] > 0) {
                    mode = @"all words";
                    listedPages = allPages;
                    [summary addObject:[NSString stringWithFormat:@"Pages containing all of the words %@ (anywhere on the page): %@ (%@).", wordList, SKAskCount([allPages count], @"page", @"pages"), SKAskCappedPageList(allPages, SKAskMaximumSearchSummaryEntries)]];
                    [allPages enumerateIndexesUsingBlock:^(NSUInteger matchPage, BOOL *stop) {
                        NSArray<SKAskChunk *> *passages = [self passagesOfPage:matchPage];
                        NSMutableArray *scores = [NSMutableArray arrayWithCapacity:[passages count]];
                        for (SKAskChunk *passage in passages)
                            [scores addObject:[NSNumber numberWithUnsignedInteger:SKAskSharedTermCount([passage text], terms)]];
                        NSArray *best = SKAskPassagesByScore(passages, scores);
                        if ([best count] == 0 && [passages count] > 0)
                            best = @[[passages firstObject]];
                        NSNumber *key = [NSNumber numberWithUnsignedInteger:matchPage];
                        [pageOrder addObject:key];
                        [candidates setObject:best forKey:key];
                    }];
                } else {
                    [summary addObject:[NSString stringWithFormat:@"No page contains all of the words %@.", wordList]];
                }
            }
        }
    }

    // 2. Without such pages: the best passages of a ranked search, as before.
    if ([pageOrder count] == 0) {
        NSArray<SKAskRetrievedChunk *> *retrieved = [_index retrieveChunksForQuery:query tokenBudget:MAX(budget * 4, (NSUInteger)16000)];
        NSMutableArray<SKAskRetrievedChunk *> *hits = [NSMutableArray array];
        for (SKAskRetrievedChunk *item in retrieved) {
            if ([item keywordMatch])
                [hits addObject:item];
        }
        if ([hits count] == 0) {
            for (SKAskRetrievedChunk *item in retrieved) {
                if ([item score] > 0.0)
                    [hits addObject:item];
            }
        }
        [hits sortUsingComparator:^NSComparisonResult(SKAskRetrievedChunk *a, SKAskRetrievedChunk *b) {
            if ([a rank] < [b rank]) return NSOrderedAscending;
            if ([a rank] > [b rank]) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        NSSet *terms = [SKAskDocumentIndex significantTermsForString:query];
        NSMutableDictionary<NSNumber *, NSMutableArray<SKAskChunk *> *> *ranked = [NSMutableDictionary dictionary];
        for (SKAskRetrievedChunk *item in hits) {
            SKAskChunk *chunk = [item chunk];
            NSNumber *key = [NSNumber numberWithUnsignedInteger:[chunk pageIndex]];
            NSMutableArray *list = [ranked objectForKey:key];
            if (list == nil) {
                list = [NSMutableArray array];
                [ranked setObject:list forKey:key];
                [pageOrder addObject:key];
            }
            // the page's passages that this hit covers, those sharing most query words first
            NSMutableArray *covered = [NSMutableArray array], *scores = [NSMutableArray array];
            for (SKAskChunk *passage in [self passagesOfPage:[chunk pageIndex]]) {
                if (NSIntersectionRange([passage pageRange], [chunk pageRange]).length > 0 && [list containsObject:passage] == NO) {
                    [covered addObject:passage];
                    // +1: a semantic hit sharing no word still counts
                    [scores addObject:[NSNumber numberWithUnsignedInteger:SKAskSharedTermCount([passage text], terms) + 1]];
                }
            }
            [list addObjectsFromArray:SKAskPassagesByScore(covered, scores)];
        }
        [candidates addEntriesFromDictionary:ranked];
        if ([summary count] > 0)
            [summary addObject:@"The passages above are the closest matches from a ranked search, not a complete list."];
    }

    // 3. Passages: one from each page, in order, before a second from any page.
    NSMutableDictionary<NSNumber *, NSMutableArray<SKAskChunk *> *> *chosenByPage = [NSMutableDictionary dictionary];
    NSUInteger used = 0, chosenCount = 0, round = 0, rounds = 0;
    for (NSNumber *key in pageOrder)
        rounds = MAX(rounds, [[candidates objectForKey:key] count]);
    for (round = 0; round < rounds && chosenCount < SKAskMaximumSearchPassages; round++) {
        for (NSNumber *key in pageOrder) {
            NSArray<SKAskChunk *> *list = [candidates objectForKey:key];
            if (round >= [list count])
                continue;
            SKAskChunk *passage = [list objectAtIndex:round];
            NSUInteger cost = [SKAskDocumentIndex estimatedTokenCountForString:[passage text]];
            if (used + cost > budget)
                continue;
            NSMutableArray *pagePassages = [chosenByPage objectForKey:key];
            if (pagePassages == nil) {
                pagePassages = [NSMutableArray array];
                [chosenByPage setObject:pagePassages forKey:key];
            }
            [pagePassages addObject:passage];
            used += cost;
            if (++chosenCount >= SKAskMaximumSearchPassages)
                break;
        }
    }
    NSMutableIndexSet *pages = [NSMutableIndexSet indexSet];
    for (NSNumber *key in chosenByPage)
        [pages addIndex:[key unsignedIntegerValue]];

    if (listedPages) {
        NSMutableIndexSet *shown = [NSMutableIndexSet indexSet];
        [listedPages enumerateIndexesUsingBlock:^(NSUInteger listed, BOOL *stop) {
            if ([pages containsIndex:listed])
                [shown addIndex:listed];
        }];
        NSString *coverage;
        if ([shown count] == [listedPages count])
            coverage = [listedPages count] == 1 ? @"The result above has a passage from that page." : @"The results above have passages from all of these pages.";
        else
            coverage = [NSString stringWithFormat:@"The results above have passages from %lu of these pages; read_pages shows the others.", (unsigned long)[shown count]];
        [summary addObject:[NSString stringWithFormat:@"This list is complete: it was computed over the full text of every page. %@", coverage]];
    }
    if ([summary count] > 0 && [_pagesWithoutText count] > 0)
        [summary addObject:[_pagesWithoutText count] == 1 ? [NSString stringWithFormat:@"Page %@ has no text layer and could not be searched; view_page shows it.", SKAskCappedPageList(_pagesWithoutText, 20)] : [NSString stringWithFormat:@"Pages %@ have no text layer and could not be searched; view_page shows them.", SKAskCappedPageList(_pagesWithoutText, 20)]];

    if ([pages count] == 0) {
        NSMutableArray *message = [NSMutableArray array];
        if (listedPages) {
            [message addObject:[summary firstObject]];
            [message addObject:@"No passages could be included because the reading limit for this question is nearly used up."];
        } else {
            if ([summary count] > 0)
                [message addObject:[summary firstObject]];
            [message addObject:[NSString stringWithFormat:@"No passages match \"%@\". Try other words, or read pages from the document map.", SKAskShortened(query, 80)]];
        }
        [outcome setToolResult:SKAskTextResult(toolUseID, [self sentenceWithLastRound:[message componentsJoinedByString:@" "]])];
        [outcome setLogSummary:[NSString stringWithFormat:@"search_document (%lu characters): %@, %lu pages listed, no passages", (unsigned long)[query length], mode, (unsigned long)[listedPages count]]];
        return outcome;
    }

    // one search_result per page in page order, its passages in page order
    NSMutableArray *content = [NSMutableArray array], *sources = [NSMutableArray array];
    [pages enumerateIndexesUsingBlock:^(NSUInteger resultPage, BOOL *stop) {
        NSArray *passages = [[chosenByPage objectForKey:[NSNumber numberWithUnsignedInteger:resultPage]] sortedArrayUsingComparator:^NSComparisonResult(SKAskChunk *a, SKAskChunk *b) {
            if ([a pageRange].location < [b pageRange].location) return NSOrderedAscending;
            if ([a pageRange].location > [b pageRange].location) return NSOrderedDescending;
            return NSOrderedSame;
        }];
        [content addObject:[self searchResultForPage:resultPage passages:passages excerpts:YES]];
        [sources addObject:passages];
    }];
    if ([summary count] > 0) {
        [content addObject:@{@"type": @"search_result",
                             @"source": SKAskSearchSummarySource,
                             @"title": @"Search summary",
                             @"content": @[@{@"type": @"text", @"text": [summary componentsJoinedByString:@" "]}],
                             @"citations": @{@"enabled": @YES}}];
        [sources addObject:[NSNull null]];
    }
    if (_lastToolRound) {
        [content addObject:[self noteSearchResult:@[[self lastRoundSentence]]]];
        [sources addObject:[NSNull null]];
    }
    _fetchedTokens += used;
    if (_fetchedTokens >= SKAskMaximumFetchedTokensPerQuestion)
        _budgetExhausted = YES;
    [_pagesRead addIndexes:pages];
    [outcome setToolResult:@{@"type": @"tool_result", @"tool_use_id": toolUseID, @"content": content}];
    [outcome setSearchResultSources:sources];
    [outcome setPageIndexesRead:pages];
    [outcome setFetchedTokens:used];
    [outcome setLogSummary:[NSString stringWithFormat:@"search_document (%lu characters): %@, %lu pages listed; %lu passages on pages %@, ~%lu tokens", (unsigned long)[query length], mode, (unsigned long)[listedPages count], (unsigned long)chosenCount, [self pageListString:pages], (unsigned long)used]];
    return outcome;
}

- (NSDictionary *)toolResultForViewPageOutcome:(SKAskToolOutcome *)outcome JPEGData:(NSData *)JPEGData {
    NSUInteger page = [outcome viewPageIndex];
    if (page == NSNotFound)
        return [outcome toolResult];
    if ([JPEGData length] == 0)
        return SKAskErrorResult([outcome toolUseID], [self sentenceWithLastRound:[NSString stringWithFormat:@"Page %lu could not be rendered as an image. Try read_pages for its text.", (unsigned long)(page + 1)]]);
    [_viewedPages addObject:[NSNumber numberWithUnsignedInteger:page]];
    NSString *label = [NSString stringWithFormat:@"Page %@ as an image:", [_map describePageIndex:page]];
    if (_lastToolRound)
        label = [NSString stringWithFormat:@"%@ (%@)", label, [self lastRoundSentence]];
    return @{@"type": @"tool_result", @"tool_use_id": [outcome toolUseID],
             @"content": @[@{@"type": @"text", @"text": label},
                           @{@"type": @"image", @"source": @{@"type": @"base64", @"media_type": @"image/jpeg", @"data": [JPEGData base64EncodedStringWithOptions:0]}}]};
}

#pragma mark Pages named in the question

// The page a reference names: a printed label first (case-insensitive), then
// a position.
static NSUInteger SKAskPageForReference(NSString *reference, SKAskDocumentMap *map) {
    NSUInteger i, count = [map pageCount];
    for (i = 0; i < count; i++) {
        if ([[map labelForPageIndex:i] caseInsensitiveCompare:reference] == NSOrderedSame)
            return i;
    }
    if ([reference rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound && [reference length] <= 6) {
        NSInteger position = [reference integerValue];
        if (position >= 1 && (NSUInteger)position <= count)
            return (NSUInteger)position - 1;
    }
    return NSNotFound;
}

+ (NSIndexSet *)pageIndexesNamedInQuestion:(NSString *)question map:(SKAskDocumentMap *)map {
    NSMutableIndexSet *pages = [NSMutableIndexSet indexSet];
    if ([question length] == 0 || [map pageCount] == 0)
        return pages;
    static NSRegularExpression *expression = nil;
    @synchronized (self) {
        if (expression == nil) {
            // "page 12", "pages 40-55", "pp. 3–5", "p. iv", "pages 3 to 7"
            expression = [[NSRegularExpression alloc] initWithPattern:@"(?:\\bpages?|\\bpp?\\.)\\s*([0-9]{1,5}|[ivxlcdm]{1,8})\\b(?:\\s*(?:-|–|—|to|through|thru)\\s*([0-9]{1,5}|[ivxlcdm]{1,8})\\b)?" options:NSRegularExpressionCaseInsensitive error:NULL];
        }
    }
    for (NSTextCheckingResult *match in [expression matchesInString:question options:0 range:NSMakeRange(0, [question length])]) {
        NSString *firstReference = [question substringWithRange:[match rangeAtIndex:1]];
        NSUInteger first = SKAskPageForReference(firstReference, map);
        if (first == NSNotFound)
            continue;
        NSUInteger last = first;
        if ([match rangeAtIndex:2].location != NSNotFound) {
            last = SKAskPageForReference([question substringWithRange:[match rangeAtIndex:2]], map);
            if (last == NSNotFound || last < first || last - first >= 200)
                continue;
        }
        [pages addIndexesInRange:NSMakeRange(first, last - first + 1)];
    }
    return pages;
}

+ (NSArray<SKAskChunk *> *)prefetchChunksForPageIndexes:(NSIndexSet *)pageIndexes index:(SKAskDocumentIndex *)index {
    NSMutableArray *result = [NSMutableArray array];
    __block NSUInteger used = 0;
    [pageIndexes enumerateIndexesUsingBlock:^(NSUInteger page, BOOL *stop) {
        NSArray<SKAskChunk *> *chunks = [index chunksOnPageIndex:page];
        NSUInteger cost = 0;
        for (SKAskChunk *chunk in chunks)
            cost += [SKAskDocumentIndex estimatedTokenCountForString:[chunk text]];
        if (used + cost > SKAskMaximumTokensPerToolCall) {
            *stop = YES;
            return;
        }
        used += cost;
        [result addObjectsFromArray:chunks];
    }];
    return result;
}

#pragma mark Sections named in the question

static BOOL SKAskIsDigits(NSString *word) {
    return [word length] > 0 && [word rangeOfCharacterFromSet:[[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
}

static BOOL SKAskIsRomanNumeral(NSString *word) {
    return [word length] > 0 && [word length] <= 7 && [word rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"ivxlcdm"] invertedSet]].location == NSNotFound;
}

// The words of an outline title without its leading number: "2. Coastline
// Survey", "2.3 Coastline Survey", "Chapter 2: Coastline Survey", "Part II
// Coastline Survey", "IV. Coastline Survey" all give "coastline survey".
static NSArray<NSString *> *SKAskTitleCoreWords(NSString *title) {
    NSArray<NSString *> *words = SKAskPlainWords(title);
    NSUInteger i = 0, count = [words count];
    static NSSet *divisions = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        divisions = [[NSSet alloc] initWithObjects:@"chapter", @"section", @"part", @"appendix", @"unit", @"lesson", @"lecture", @"module", @"book", @"volume", @"article", nil];
    });
    if (i + 1 < count && [divisions containsObject:[words objectAtIndex:i]]) {
        NSString *next = [words objectAtIndex:i + 1];
        if (SKAskIsDigits(next) || SKAskIsRomanNumeral(next) || [next length] == 1)
            i += 2;
    }
    while (i < count && SKAskIsDigits([words objectAtIndex:i]))
        i++;
    // a roman numeral only when the title writes it as a number: "IV. ", "II) "
    if (i == 0 && count > 1 && SKAskIsRomanNumeral([words objectAtIndex:0])) {
        NSString *trimmed = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSUInteger length = [[words objectAtIndex:0] length];
        if ([trimmed length] > length && [@".):" rangeOfString:[trimmed substringWithRange:NSMakeRange(length, 1)]].location != NSNotFound)
            i = 1;
    }
    return [words subarrayWithRange:NSMakeRange(i, count - i)];
}

// The phrases the question puts in quotation marks, as plain word strings.
static NSSet<NSString *> *SKAskQuotedPhrases(NSString *question) {
    static NSRegularExpression *expression = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // "…", “…”, ‘…’, and '…' only when the quote marks are not apostrophes
        expression = [[NSRegularExpression alloc] initWithPattern:@"\"([^\"]{1,200})\"|“([^”]{1,200})”|‘([^’]{1,200})’|(?:^|(?<=[\\s(\\[]))'([^']{1,200})'(?=$|[\\s).,;:?!\\]])" options:0 error:NULL];
    });
    NSMutableSet *phrases = [NSMutableSet set];
    for (NSTextCheckingResult *match in [expression matchesInString:question options:0 range:NSMakeRange(0, [question length])]) {
        NSUInteger group;
        for (group = 1; group < [match numberOfRanges]; group++) {
            NSRange range = [match rangeAtIndex:group];
            if (range.location != NSNotFound)
                [phrases addObject:SKAskPlainWordString([question substringWithRange:range])];
        }
    }
    return phrases;
}

+ (NSArray<SKAskOutlineEntry *> *)sectionsNamedInQuestion:(NSString *)question map:(SKAskDocumentMap *)map {
    NSArray<SKAskOutlineEntry *> *entries = [map outlineEntries];
    if ([question length] == 0 || [entries count] == 0)
        return @[];
    NSArray<NSString *> *questionWords = SKAskPlainWords(question);
    NSSet<NSString *> *quoted = SKAskQuotedPhrases(question);
    static NSSet *sectionNouns = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sectionNouns = [[NSSet alloc] initWithObjects:@"section", @"sections", @"chapter", @"chapters", @"part", @"appendix", nil];
    });

    // titles shared by several entries are ambiguous
    NSMutableDictionary<NSString *, NSNumber *> *titleCounts = [NSMutableDictionary dictionary];
    NSMutableArray *cores = [NSMutableArray arrayWithCapacity:[entries count]];
    for (SKAskOutlineEntry *entry in entries) {
        NSArray *core = SKAskTitleCoreWords([entry title]);
        [cores addObject:core];
        if ([core count] > 0) {
            NSString *key = [core componentsJoinedByString:@" "];
            [titleCounts setObject:[NSNumber numberWithUnsignedInteger:[[titleCounts objectForKey:key] unsignedIntegerValue] + 1] forKey:key];
        }
    }

    // every match: [entry index, first word, word count]
    NSMutableArray<NSArray<NSNumber *> *> *matches = [NSMutableArray array];
    NSUInteger e, n = [questionWords count];
    for (e = 0; e < [entries count]; e++) {
        NSArray<NSString *> *core = [cores objectAtIndex:e];
        NSUInteger length = [core count], start;
        if (length == 0 || length > n)
            continue;
        NSString *key = [core componentsJoinedByString:@" "];
        if ([[titleCounts objectForKey:key] unsignedIntegerValue] > 1)
            continue;
        NSUInteger significant = [[SKAskDocumentIndex significantTermsForString:key] count];
        if (significant == 0)
            continue;
        BOOL isQuoted = [quoted containsObject:[NSString stringWithFormat:@" %@ ", key]];
        for (start = 0; start + length <= n; start++) {
            if ([[questionWords subarrayWithRange:NSMakeRange(start, length)] isEqualToArray:core] == NO)
                continue;
            BOOL accepted = significant >= 2 || isQuoted;
            if (accepted == NO) {
                // one significant word: only next to "section", "chapter"...
                BOOL before = start > 0 && [sectionNouns containsObject:[questionWords objectAtIndex:start - 1]];
                BOOL after = start + length < n && [sectionNouns containsObject:[questionWords objectAtIndex:start + length]];
                accepted = before || after;
            }
            if (accepted) {
                [matches addObject:@[[NSNumber numberWithUnsignedInteger:e], [NSNumber numberWithUnsignedInteger:start], [NSNumber numberWithUnsignedInteger:length]]];
                break;
            }
        }
    }

    // of overlapping matches the longest wins ("Coastline Survey Methods" over "Coastline Survey")
    NSMutableArray *kept = [NSMutableArray array];
    for (NSArray<NSNumber *> *match in matches) {
        NSUInteger start = [[match objectAtIndex:1] unsignedIntegerValue], end = start + [[match objectAtIndex:2] unsignedIntegerValue];
        BOOL inside = NO;
        for (NSArray<NSNumber *> *other in matches) {
            if (other == match)
                continue;
            NSUInteger otherStart = [[other objectAtIndex:1] unsignedIntegerValue], otherEnd = otherStart + [[other objectAtIndex:2] unsignedIntegerValue];
            if (otherStart <= start && end <= otherEnd && otherEnd - otherStart > end - start) {
                inside = YES;
                break;
            }
        }
        if (inside == NO)
            [kept addObject:match];
    }
    [kept sortUsingComparator:^NSComparisonResult(NSArray<NSNumber *> *a, NSArray<NSNumber *> *b) {
        return [[a objectAtIndex:1] compare:[b objectAtIndex:1]];
    }];

    // an entry inside another named entry is covered by it
    NSMutableArray<SKAskOutlineEntry *> *result = [NSMutableArray array];
    for (NSArray<NSNumber *> *match in kept) {
        SKAskOutlineEntry *entry = [entries objectAtIndex:[[match objectAtIndex:0] unsignedIntegerValue]];
        BOOL covered = NO;
        for (NSArray<NSNumber *> *other in kept) {
            SKAskOutlineEntry *otherEntry = [entries objectAtIndex:[[other objectAtIndex:0] unsignedIntegerValue]];
            if (otherEntry != entry && [[entry identifier] hasPrefix:[[otherEntry identifier] stringByAppendingString:@"."]]) {
                covered = YES;
                break;
            }
        }
        if (covered == NO && [result containsObject:entry] == NO)
            [result addObject:entry];
        if ([result count] >= SKAskMaximumPrefetchSections)
            break;
    }
    return result;
}

+ (SKAskPrefetch *)prefetchForQuestion:(NSString *)question map:(SKAskDocumentMap *)map index:(SKAskDocumentIndex *)index {
    SKAskPrefetch *prefetch = [[SKAskPrefetch alloc] init];
    NSMutableArray<SKAskChunk *> *chunks = [NSMutableArray array];
    NSMutableIndexSet *included = [NSMutableIndexSet indexSet];
    NSUInteger used = 0;

    // pages named outright, as before (whole pages, within the cap)
    NSIndexSet *named = [self pageIndexesNamedInQuestion:question map:map];
    for (SKAskChunk *chunk in [self prefetchChunksForPageIndexes:named index:index]) {
        [chunks addObject:chunk];
        [included addIndex:[chunk pageIndex]];
        used += [SKAskDocumentIndex estimatedTokenCountForString:[chunk text]];
    }
    [prefetch setNamedPageIndexes:included];

    // then sections named by title, each whole or not at all
    NSMutableArray *sections = [NSMutableArray array], *skipped = [NSMutableArray array];
    NSUInteger pageCount = [map pageCount];
    for (SKAskOutlineEntry *entry in [self sectionsNamedInQuestion:question map:map]) {
        if (pageCount == 0 || [entry firstPageIndex] >= pageCount)
            continue;
        NSUInteger last = MIN([entry lastPageIndex], pageCount - 1), page, cost = 0;
        NSMutableArray *sectionChunks = [NSMutableArray array];
        for (page = [entry firstPageIndex]; page <= last; page++) {
            if ([included containsIndex:page])
                continue;
            NSArray *pageChunks = [index chunksOnPageIndex:page];
            for (SKAskChunk *merged in [SKAskRequestBuilder documentChunksForChunks:pageChunks])
                cost += [SKAskDocumentIndex estimatedTokenCountForString:[merged text]];
            [sectionChunks addObjectsFromArray:pageChunks];
        }
        if (used + cost > SKAskMaximumPrefetchTokens) {
            [skipped addObject:entry];
            continue;
        }
        used += cost;
        [chunks addObjectsFromArray:sectionChunks];
        [included addIndexesInRange:NSMakeRange([entry firstPageIndex], last - [entry firstPageIndex] + 1)];
        [sections addObject:entry];
    }
    [chunks sortUsingComparator:^NSComparisonResult(SKAskChunk *a, SKAskChunk *b) {
        return SKAskCompareChunksByIndex(a, b);
    }];
    [prefetch setChunks:chunks];
    [prefetch setSections:sections];
    [prefetch setSkippedSections:skipped];
    return prefetch;
}

+ (NSIndexSet *)wholePageIndexesForDocumentChunks:(NSArray<SKAskChunk *> *)documentChunks index:(SKAskDocumentIndex *)index {
    NSMutableIndexSet *whole = [NSMutableIndexSet indexSet];
    NSMutableDictionary<NSNumber *, NSValue *> *extents = [NSMutableDictionary dictionary];
    for (SKAskChunk *chunk in documentChunks) {
        NSNumber *key = [NSNumber numberWithUnsignedInteger:[chunk pageIndex]];
        NSValue *extent = [extents objectForKey:key];
        if (extent == nil) {
            // the span of all the page's text in the index
            NSUInteger low = NSNotFound, high = 0;
            for (SKAskChunk *pageChunk in [index chunksOnPageIndex:[chunk pageIndex]]) {
                low = MIN(low, [pageChunk pageRange].location);
                high = MAX(high, NSMaxRange([pageChunk pageRange]));
            }
            extent = [NSValue valueWithRange:low == NSNotFound ? NSMakeRange(NSNotFound, 0) : NSMakeRange(low, high - low)];
            [extents setObject:extent forKey:key];
        }
        NSRange span = [extent rangeValue], range = [chunk pageRange];
        if (span.location != NSNotFound && range.location <= span.location && NSMaxRange(range) >= NSMaxRange(span))
            [whole addIndex:[chunk pageIndex]];
    }
    return whole;
}

@end
