//
//  SKAskRequestBuilder.m
//  Skim - Find and Ask
//
//  Part of the Find and Ask addition to Skim. Distributed under the same
//  BSD license as Skim; see the LICENSE file.
//
//  Request choices and the documentation behind them (fetched 2026-12-08):
//
//  - Endpoint, headers, `anthropic-version: 2026-10-21`:
//    https://platform.claude.com/docs/en/api/versioning ("2026-10-21" is the
//    latest version; it also removes temperature/top_p/top_k, which are
//    therefore never sent) and the cURL examples in build-with-claude/streaming.
//  - One plain-text document per retrieved chunk, citations enabled:
//    build-with-claude/citations ("if you want Claude to be able to cite
//    specific sentences from your RAG chunks, you should put each RAG chunk
//    into a plain text document"). This makes `document_index` identify the
//    chunk exactly, and the cited text is a sentence-level passage that we
//    then locate inside the chunk. Custom content documents would only cite
//    whole blocks; one big document would make chunk boundaries ambiguous.
//    Documents come before the question, as in every example on that page.
//    The title ("Page 12") is passed to the model but is not citable.
//  - `thinking: {"type": "adaptive", "display": "omitted"}`:
//    build-with-claude/thinking. Adaptive thinking is the default on all
//    three models and "adaptive" is accepted by all three (Opus 5.5 rejects
//    "disabled" and "between_tools"; Sonnet 5.5 rejects "disabled"), so this
//    one value is valid everywhere. "omitted" is already the default display
//    on these models; it is sent explicitly because the answer never shows
//    thinking and "the primary benefit is faster time-to-first-text-token
//    when streaming".
//  - `output_config.effort`: build-with-claude/effort. Sonnet 5.5: "For chat
//    and other latency-sensitive work, start with medium or low" -> "low".
//    Haiku 5.5: "Use low, the cheapest and fastest level, for chat" -> "low".
//    Opus 5.5: "medium" is its default; someone who picks Opus wants the
//    deeper answer, so it is kept. At low effort the models still think on
//    hard questions ("Claude still thinks on sufficiently difficult
//    problems"), which suits a study tool.
//  - `max_tokens: 8192`: thinking counts toward max_tokens (thinking page,
//    "Thinking tokens count toward max_tokens"), so leave room beyond the
//    short answer the system prompt asks for.
//  - Earlier turns are sent as plain-text user/assistant messages, without
//    their documents or thinking blocks (DESIGN.md). Version 2026-10-21
//    rejects document blocks in assistant messages and text blocks with
//    citations in user messages, so plain strings are also the only safe
//    form for history.
//  - No prompt caching: the documents change with every question (retrieval
//    runs afresh) and come after the history, so there is no stable cached
//    prefix worth marking, and the system prompt alone is far below the
//    minimum cacheable length.
//  - No `fallbacks` (server-side fallback is a beta needing a beta header);
//    a refusal is reported to the user instead.
//

#import "SKAskRequestBuilder.h"
#import "SKAskChunk.h"
#import "SKAskAnswer.h"

NSString * const SKAskMessagesEndpointURLString = @"https://api.anthropic.com/v1/messages";
NSString * const SKAskAnthropicVersion = @"2026-10-21";

static NSInteger const SKAskMaxTokens = 8192;

@implementation SKAskRequestBuilder

+ (NSUInteger)maximumHistoryTurns {
    return 6;
}

+ (NSString *)systemPrompt {
    return
    @"You are the study assistant built into Skim, a PDF reader on the Mac. "
    @"The user is reading a document and asks you questions about it.\n"
    @"\n"
    @"With each question you receive passages from the document, each as a separate "
    @"document whose title is the page it comes from (for example \"Page 12\"). They are "
    @"the parts of the document most relevant to the question, in reading order; they are "
    @"not the whole document.\n"
    @"\n"
    @"Answer only from these passages. Do not add facts, figures or claims that the passages "
    @"do not contain; general knowledge may only be used to explain or connect what the "
    @"passages say. If the passages do not contain the answer, say so plainly in a sentence "
    @"or two, and mention what they do cover if that helps. Never invent quotations or page "
    @"numbers.\n"
    @"\n"
    @"Keep answers concise: usually a few sentences or a short list, unless the user asks for "
    @"more detail. Write plain prose. Light Markdown is fine: **bold**, `code`, \"- \" bullets "
    @"and numbered lists. Do not use headings, tables, code blocks or LaTeX; write simple "
    @"mathematics with Unicode symbols (for example ×, ≤, √, x², π). Answer in the language "
    @"of the question.\n"
    @"\n"
    @"Earlier questions and answers in the conversation are context for follow-up questions. "
    @"Always answer from the passages sent with the latest question.";
}

+ (NSString *)titleForChunk:(SKAskChunk *)chunk {
    return [NSString stringWithFormat:@"Page %@", [chunk pageLabel]];
}

// One chunk covering `first` followed by `second` when both are exact
// substrings of the same page and overlap or touch, else nil. The text of
// the result is still exactly the page substring at its range, so citations
// map back to the page as for any chunk.
+ (SKAskChunk *)chunkByMergingChunk:(SKAskChunk *)first withChunk:(SKAskChunk *)second {
    NSRange a = [first pageRange], b = [second pageRange];
    NSString *textA = [first text], *textB = [second text];
    if ([first pageIndex] != [second pageIndex] || [textA length] != a.length || [textB length] != b.length)
        return nil;
    if (b.location < a.location || b.location > NSMaxRange(a))
        return nil;
    if (NSMaxRange(b) <= NSMaxRange(a))
        return first; // contained
    NSString *tail = [textB substringFromIndex:NSMaxRange(a) - b.location];
    return [[SKAskChunk alloc] initWithChunkIndex:[first chunkIndex]
                                        pageIndex:[first pageIndex]
                                        pageRange:NSMakeRange(a.location, NSMaxRange(b) - a.location)
                                             text:[textA stringByAppendingString:tail]
                                        pageLabel:[first pageLabel]];
}

+ (NSArray<SKAskChunk *> *)documentChunksForChunks:(NSArray<SKAskChunk *> *)chunks {
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:[chunks count]];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (SKAskChunk *chunk in chunks) {
        if ([[[chunk text] stringByTrimmingCharactersInSet:whitespace] length] == 0)
            continue;
        // Neighbouring chunks of one page overlap by a sentence or two; send
        // them as one passage instead of repeating the overlap, which wastes
        // budget and gives the model two copies of the same sentence to cite.
        SKAskChunk *merged = [result count] > 0 ? [self chunkByMergingChunk:[result lastObject] withChunk:chunk] : nil;
        if (merged)
            [result replaceObjectAtIndex:[result count] - 1 withObject:merged];
        else
            [result addObject:chunk];
    }
    return result;
}

// Model-specific settings; nil for models this code does not know, which
// then get the API's defaults.
+ (NSString *)effortForModel:(NSString *)model {
    if ([model isEqualToString:@"claude-sonnet-5-5"])
        return @"low";
    if ([model isEqualToString:@"claude-haiku-5-5"])
        return @"low";
    if ([model isEqualToString:@"claude-opus-5-5"])
        return @"medium";
    return nil;
}

+ (BOOL)usesAdaptiveThinkingForModel:(NSString *)model {
    return [model isEqualToString:@"claude-sonnet-5-5"] || [model isEqualToString:@"claude-haiku-5-5"] || [model isEqualToString:@"claude-opus-5-5"];
}

+ (NSDictionary *)documentBlockForChunk:(SKAskChunk *)chunk {
    return @{@"type": @"document",
             @"source": @{@"type": @"text",
                          @"media_type": @"text/plain",
                          @"data": [chunk text]},
             @"title": [self titleForChunk:chunk],
             @"citations": @{@"enabled": @YES}};
}

+ (NSDictionary *)requestBodyForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model {
    NSMutableArray *messages = [NSMutableArray array];

    // Earlier turns, plain text, most recent last.
    NSMutableArray *turns = [NSMutableArray array];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for (SKAskAnswer *answer in [previousAnswers reverseObjectEnumerator]) {
        if ([turns count] >= [self maximumHistoryTurns])
            break;
        NSString *q = [[answer question] stringByTrimmingCharactersInSet:whitespace];
        NSString *a = [[answer text] stringByTrimmingCharactersInSet:whitespace];
        if ([q length] > 0 && [a length] > 0)
            [turns insertObject:@[q, a] atIndex:0];
    }
    for (NSArray *turn in turns) {
        [messages addObject:@{@"role": @"user", @"content": [turn objectAtIndex:0]}];
        [messages addObject:@{@"role": @"assistant", @"content": [turn objectAtIndex:1]}];
    }

    // The question, with its passages first.
    NSMutableArray *content = [NSMutableArray array];
    NSArray *documentChunks = [self documentChunksForChunks:chunks];
    for (SKAskChunk *chunk in documentChunks)
        [content addObject:[self documentBlockForChunk:chunk]];

    NSString *questionText = [question stringByTrimmingCharactersInSet:whitespace];
    if ([questionText length] == 0)
        questionText = question ?: @"";
    if ([documentChunks count] == 0)
        questionText = [NSString stringWithFormat:@"(No passages of the document matched this question.)\n\n%@", questionText];
    if ([questionText length] == 0)
        questionText = @"?"; // the API requires non-empty text blocks
    [content addObject:@{@"type": @"text", @"text": questionText}];
    [messages addObject:@{@"role": @"user", @"content": content}];

    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    [body setObject:model forKey:@"model"];
    [body setObject:[NSNumber numberWithInteger:SKAskMaxTokens] forKey:@"max_tokens"];
    [body setObject:@YES forKey:@"stream"];
    [body setObject:[self systemPrompt] forKey:@"system"];
    [body setObject:messages forKey:@"messages"];
    if ([self usesAdaptiveThinkingForModel:model])
        [body setObject:@{@"type": @"adaptive", @"display": @"omitted"} forKey:@"thinking"];
    NSString *effort = [self effortForModel:model];
    if (effort)
        [body setObject:@{@"effort": effort} forKey:@"output_config"];
    return body;
}

+ (NSData *)requestDataForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model error:(NSError **)error {
    NSDictionary *body = [self requestBodyForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model];
    return [NSJSONSerialization dataWithJSONObject:body options:0 error:error];
}

#pragma mark Retrieval query

+ (NSArray<NSString *> *)wordsOfString:(NSString *)string {
    NSMutableArray *words = [NSMutableArray array];
    NSCharacterSet *punctuation = [NSCharacterSet punctuationCharacterSet];
    for (NSString *part in [string componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        NSString *word = [[part stringByTrimmingCharactersInSet:punctuation] lowercaseString];
        if ([word length] > 0)
            [words addObject:word];
    }
    return words;
}

+ (NSString *)retrievalQueryForQuestion:(NSString *)question previousQuestion:(NSString *)previousQuestion {
    NSString *trimmed = [question stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *previous = [previousQuestion stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([previous length] == 0)
        return trimmed;

    NSArray *words = [self wordsOfString:trimmed];
    NSUInteger count = [words count];
    BOOL followUp = count <= 4;

    if (followUp == NO && count > 0) {
        static NSSet *openers = nil, *pronouns = nil;
        @synchronized (self) {
            if (openers == nil) {
                openers = [[NSSet alloc] initWithObjects:@"why", @"and", @"but", @"so", @"then", @"also", @"more", @"explain", @"elaborate", @"continue", @"what's", @"whats", nil];
                pronouns = [[NSSet alloc] initWithObjects:@"it", @"its", @"it's", @"this", @"that", @"these", @"those", @"they", @"them", @"their", @"he", @"she", @"him", @"her", @"his", @"hers", @"former", @"latter", @"above", @"previous", @"earlier", nil];
            }
        }
        NSString *first = [words objectAtIndex:0];
        if ([openers containsObject:first]) {
            followUp = YES;
        } else if (count >= 2 && [first isEqualToString:@"what"] && [[words objectAtIndex:1] isEqualToString:@"about"]) {
            followUp = YES;
        } else if (count <= 10) {
            for (NSString *word in words) {
                if ([pronouns containsObject:word]) {
                    followUp = YES;
                    break;
                }
            }
        }
    }

    if (followUp == NO)
        return trimmed;
    return [NSString stringWithFormat:@"%@\n%@", previous, trimmed];
}

@end
