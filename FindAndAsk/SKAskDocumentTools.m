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
//

#import "SKAskDocumentTools.h"
#import "SKAskDocumentIndex_Private.h"
#import "SKAskDocumentMap.h"
#import "SKAskChunk.h"
#import "SKAskTextChunker.h"
#import "SKAskRequestBuilder.h"

const NSUInteger SKAskMaximumToolRounds = 6;
const NSUInteger SKAskMaximumTokensPerToolCall = 15000;
const NSUInteger SKAskMaximumFetchedTokensPerQuestion = 60000;
const NSUInteger SKAskMaximumImagesPerQuestion = 6;
const NSUInteger SKAskSearchDocumentTokens = 4000;
const NSUInteger SKAskProgressNoteMaximumLength = 400;

// Passages in a search_result: a few sentences each, so a citation selects a
// passage of the page rather than the whole page.
static const NSUInteger SKAskPassageTargetLength = 600;

static NSString * const SKAskNoteSource = @"skim://note";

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

@implementation SKAskToolDispatcher {
    SKAskDocumentIndex *_index;
    SKAskDocumentMap *_map;
    NSUInteger _imagesUsed;
    NSUInteger _fetchedTokens;
    BOOL _budgetExhausted;
    NSMutableIndexSet *_pagesRead;
    NSMutableArray<NSNumber *> *_viewedPages;
    BOOL _lastToolRound;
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
                       @"description": @"Read the full text of a range of pages of the PDF the reader has open. Use it when the passages you were given are not enough: to read a page, a chapter whose pages you know from the document map, the table of contents, or the text around a passage. Pages are 1-based positions in the file, as in the document map, not the printed page numbers. One call returns at most about 15,000 tokens of text; a larger range returns its first pages and says which pages were left out. The text comes back as citable search results, one per page; pages without a text layer (scans) are listed so you can look at them with view_page.",
                       @"input_schema": @{@"type": @"object",
                                          @"properties": @{@"first": @{@"type": @"integer", @"description": @"First page to read, 1-based position in the file."},
                                                           @"last": @{@"type": @"integer", @"description": @"Last page to read, inclusive. Use the same number as first for one page."}},
                                          @"required": @[@"first", @"last"]}}];
    if (includeSections)
        [tools addObject:@{@"name": @"read_section",
                           @"description": @"Read the full text of one section of the PDF, by its id in the document map's outline (for example s2 for a chapter or s2.3 for a subsection). Use it for questions about a chapter or section by name, such as summarising or comparing chapters. It reads the section's pages with the same size limit as read_pages and says which pages were left out if the section is longer.",
                           @"input_schema": @{@"type": @"object",
                                              @"properties": @{@"section": @{@"type": @"string", @"description": @"A section id from the document map, such as s2 or s2.3."}},
                                              @"required": @[@"section"]}}];
    [tools addObject:@{@"name": @"search_document",
                       @"description": @"Search the whole PDF for passages about a term, name or phrase, when you do not know on which pages it is discussed. Returns the best-matching passages (about 4,000 tokens) as citable search results, grouped by page in page order. Use specific words that would appear in the text; a short query works best.",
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
    NSMutableArray<SKAskChunk *> *passages = [NSMutableArray array];
    for (SKAskChunk *chunk in [SKAskRequestBuilder documentChunksForChunks:[_index chunksOnPageIndex:pageIndex]])
        [passages addObjectsFromArray:[[self class] passagesOfChunk:chunk]];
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

- (NSDictionary *)searchResultForPage:(NSUInteger)pageIndex passages:(NSArray<SKAskChunk *> *)passages {
    NSMutableArray *content = [NSMutableArray arrayWithCapacity:[passages count]];
    for (SKAskChunk *passage in passages)
        [content addObject:@{@"type": @"text", @"text": [passage text]}];
    NSString *title = [NSString stringWithFormat:@"Page %@", [_map describePageIndex:pageIndex]];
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
    // the best matches: keyword hits when there are any (a document that fits
    // a large budget is otherwise returned whole), else the best few by rank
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
    NSMutableArray<SKAskChunk *> *chosen = [NSMutableArray array];
    NSUInteger used = 0;
    for (SKAskRetrievedChunk *item in hits) {
        NSUInteger cost = [SKAskDocumentIndex estimatedTokenCountForString:[[item chunk] text]];
        if (used + cost > budget)
            continue;
        [chosen addObject:[item chunk]];
        used += cost;
        if ([chosen count] >= 12)
            break;
    }
    if ([chosen count] == 0) {
        [outcome setToolResult:SKAskTextResult(toolUseID, [self sentenceWithLastRound:[NSString stringWithFormat:@"No passages match \"%@\". Try other words, or read pages from the document map.", SKAskShortened(query, 80)]])];
        [outcome setLogSummary:@"search_document: no match"];
        return outcome;
    }
    [chosen sortUsingComparator:^NSComparisonResult(SKAskChunk *a, SKAskChunk *b) {
        if ([a chunkIndex] < [b chunkIndex]) return NSOrderedAscending;
        if ([a chunkIndex] > [b chunkIndex]) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    // one search_result per page, its matching passages merged and cut into blocks
    NSMutableArray *content = [NSMutableArray array], *sources = [NSMutableArray array];
    NSMutableIndexSet *pages = [NSMutableIndexSet indexSet];
    NSArray<SKAskChunk *> *merged = [SKAskRequestBuilder documentChunksForChunks:chosen];
    NSUInteger i = 0;
    while (i < [merged count]) {
        NSUInteger page = [[merged objectAtIndex:i] pageIndex];
        NSMutableArray<SKAskChunk *> *passages = [NSMutableArray array];
        while (i < [merged count] && [[merged objectAtIndex:i] pageIndex] == page)
            [passages addObjectsFromArray:[[self class] passagesOfChunk:[merged objectAtIndex:i++]]];
        if ([passages count] == 0)
            continue;
        [content addObject:[self searchResultForPage:page passages:passages]];
        [sources addObject:passages];
        [pages addIndex:page];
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
    [outcome setLogSummary:[NSString stringWithFormat:@"search_document (%lu characters): %lu passages on pages %@, ~%lu tokens", (unsigned long)[query length], (unsigned long)[chosen count], [self pageListString:pages], (unsigned long)used]];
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

@end
