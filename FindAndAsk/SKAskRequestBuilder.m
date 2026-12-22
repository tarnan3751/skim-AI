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
//    The title ("Page 12 (excerpt)", or "Page 12 (full page)" when the
//    document is the page's whole text) is passed to the model but is not
//    citable, and nothing in the app reads it back.
//  - `thinking: {"type": "adaptive", "display": "omitted"}`:
//    build-with-claude/thinking. Adaptive thinking is the default on all
//    three models and "adaptive" is accepted by all three (Opus 5.5 rejects
//    "disabled" and "between_tools"; Sonnet 5.5 rejects "disabled"), so this
//    one value is valid everywhere. "omitted" is already the default display
//    on these models; it is sent explicitly because the answer never shows
//    thinking and "the primary benefit is faster time-to-first-text-token
//    when streaming".
//  - Answer length is set by the system prompt, not by parameters: the
//    effort page says "Effort barely changes how long the model's replies
//    are, so use your prompt to change reply length and tone", and
//    max_tokens is a hard cut (a cut-off answer is worse than a long one).
//    The prompt follows prompt-engineering/claude-prompting-best-practices:
//    say what to do rather than what not to do, quantify length, and the
//    "Eliminating preambles" instruction ("Respond directly without
//    preamble..."). The user's complaint was a long-form answer in a small
//    bar, so the default is one or two sentences, a few bullets at most.
//  - `output_config.effort` per answer style (+answerStyleForQuestion:):
//    Brief -> "low" on all three models. Sonnet 5.5 (effort page): "For chat
//    and other latency-sensitive work, start with medium or low" and
//    (prompting-claude-sonnet-5-5) "higher effort means a longer wait before
//    the reply starts". Haiku 5.5: "Use low, the cheapest and fastest level,
//    for chat". Opus 5.5 (prompting-claude-opus-5-5, "Prompts written for
//    thinking disabled"): "Start at low effort and measure ... move to
//    medium if quality drops" when time to first token matters.
//    Detailed -> "medium" (the user explicitly asked for depth; the effort
//    page's best practice 4, "Consider dynamic effort"). We send no prompt
//    caching, so changing effort per request costs nothing in cache.
//    At low effort "Claude still thinks on sufficiently difficult problems".
//    Thinking cannot be turned off on Opus 5.5; Sonnet 5.5's `between_tools`
//    would answer without thinking, which the Sonnet guide advises against
//    for reasoning tasks without tools, and Haiku's "disabled" makes
//    reasoning-like text in replies more likely (Haiku guide). So adaptive
//    thinking at low effort is the documented low-latency setting for all.
//  - `max_tokens`: 8192 (Brief) / 16000 (Detailed). Thinking counts toward
//    max_tokens (thinking page), so these are generous ceilings that only
//    stop runaway output; they are not what keeps answers short.
//  - The system prompt has no "think carefully" line and tells the model to
//    treat earlier answers as settled; prompting-claude-opus-5-5, "Thinking
//    instructions in chat system prompts", reports both make replies start
//    sooner.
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
#import "SKAskPageSectionSplitter.h"
#import "SKAskDocumentMap.h"

NSString * const SKAskMessagesEndpointURLString = @"https://api.anthropic.com/v1/messages";
NSString * const SKAskAnthropicVersion = @"2026-10-21";

static NSInteger const SKAskBriefMaxTokens = 8192;
static NSInteger const SKAskDetailedMaxTokens = 16000;

@implementation SKAskPageImage

@synthesize pageIndex = _pageIndex, pageLabel = _pageLabel, JPEGData = _JPEGData;

- (instancetype)initWithPageIndex:(NSUInteger)pageIndex pageLabel:(NSString *)pageLabel JPEGData:(NSData *)JPEGData {
    self = [super init];
    if (self) {
        _pageIndex = pageIndex;
        _pageLabel = [pageLabel length] > 0 ? [pageLabel copy] : [NSString stringWithFormat:@"%lu", (unsigned long)(pageIndex + 1)];
        _JPEGData = [(JPEGData ?: [NSData data]) copy];
    }
    return self;
}

@end

@implementation SKAskRequestBuilder

+ (NSUInteger)maximumHistoryTurns {
    return 6;
}

// The parts of the system prompt. The chat prompt is all of them; Pages Only
// leaves out what is about the chat panel (its length, shape and formatting,
// and that the app links sources in it).
static NSString * const SKAskPromptOpening =
    @"You answer questions about a PDF that the user is reading in Skim, a PDF reader on the Mac.";

static NSString * const SKAskPromptChatShape =
    @" Your answer appears in a small panel under a search field, so it must be quick to read.\n"
    @"\n"
    @"Length and shape:\n"
    @"- Start with the direct answer in one or two sentences. Often that is the whole answer.\n"
    @"- Add a few short \"- \" bullets only when the answer really is a list (steps, parts, several "
    @"distinct reasons). Keep a normal answer under about 80 words.\n"
    @"- Begin with the answer itself. Skip any preamble (\"Based on the passages...\", \"Great "
    @"question\"), do not restate the question, and end when the answer is complete, without a "
    @"closing summary or an offer of more help.\n"
    @"- Write a longer answer only when the user explicitly asks for one, for example \"explain in "
    @"detail\", \"step by step\", \"walk me through\" or \"summarise this chapter\". Then use short "
    @"paragraphs or bullets and stay under about 350 words.\n";

static NSString * const SKAskPromptSources =
    @"Sources:\n"
    @"- With each question you receive passages from the document, each a separate document titled "
    @"with its page, in reading order. \"Page 12 (excerpt)\" is part of page 12, chosen by a search on "
    @"the question's words: the page usually has more text than the excerpt shows, and most pages are "
    @"not sent at all. \"Page 12 (full page)\" is all of page 12.\n"
    @"- Answer only from these passages. General knowledge may only explain or connect what they "
    @"say. If they do not contain the answer, say so in one sentence and, if it helps, name what "
    @"they do cover. Never conclude from excerpts that something is absent from a page, a section or "
    @"the document; say only that the excerpts you were given do not show it. Never invent quotations "
    @"or page numbers.\n";

static NSString * const SKAskPromptChatSources =
    @"- Do not write page references or citation marks yourself; the app links your sources.\n";

static NSString * const SKAskPromptReaderPage =
    @"- When the message says which page the reader is on, \"this page\", \"this section\", "
    @"\"here\" and \"this\" refer to that page.\n";

static NSString * const SKAskPromptChatFormatting =
    @"Formatting: plain sentences. Use **bold** sparingly for a key term, `code` for code, \"- \" "
    @"for bullets and \"1.\" for steps. No headings, tables, code blocks or LaTeX; write simple "
    @"mathematics with Unicode symbols (×, ≤, √, x², π). ";

static NSString * const SKAskPromptLanguage = @"Answer in the language of the question.\n";

static NSString * const SKAskPromptEarlierTurns =
    @"Earlier questions and answers are context for follow-up questions. Treat earlier answers as "
    @"settled: answer what the user asks now, from the passages sent with the latest question.";

+ (NSString *)systemPrompt {
    return [NSString stringWithFormat:@"%@%@\n%@%@%@\n%@%@\n%@", SKAskPromptOpening, SKAskPromptChatShape, SKAskPromptSources,
            SKAskPromptChatSources, SKAskPromptReaderPage, SKAskPromptChatFormatting, SKAskPromptLanguage, SKAskPromptEarlierTurns];
}

+ (NSString *)pagesOnlySystemPrompt {
    return [NSString stringWithFormat:@"%@\n\n%@%@\n%@\n%@", SKAskPromptOpening, SKAskPromptSources, SKAskPromptReaderPage,
            SKAskPromptLanguage, SKAskPromptEarlierTurns];
}

+ (NSString *)pageImagesPromptParagraph {
    return
    @"Some pages may also be attached as images, each after a line \"Image of page N:\". Use them for "
    @"figures, diagrams, tables, equations and layout that the text passages cannot show. The text "
    @"passages remain the source for quotations. When something in your answer comes only from an "
    @"image, say in words which page it is on (for example \"the chart on page 4\"); that is the one "
    @"page reference you write yourself, since the app cannot link it.";
}

+ (NSString *)pagesOnlyPageImagesPromptParagraph {
    return
    @"Some pages may also be attached as images, each after a line \"Image of page N:\". Use them for "
    @"figures, diagrams, tables, equations and layout that the text passages cannot show. The text passages "
    @"remain the source for quotations.";
}

+ (NSString *)readingPromptParagraph {
    return
    @"Reading more of the document: the excerpts are often not enough for questions about a whole section or "
    @"chapter, the table of contents, comparisons, or pages the reader names. The message starts with a document "
    @"map (the pages, the outline with section ids, where the reader is). When the passages are not enough, use "
    @"the tools: read_section and read_pages for text, search_document to find every page where a word or phrase "
    @"occurs, view_page to look at a figure, a chart or a scanned page. Page numbers in the tools are positions in "
    @"the file, as in the map, not printed page numbers.\n"
    @"\n"
    @"When the question is about a whole section, chapter or page range, or asks for every item of something, a "
    @"count or a complete list, read that section or those pages first, even when excerpts from them are already "
    @"here. Documents titled \"(full page)\" and sections the message says are included in full are complete: "
    @"answer from them without reading them again.\n"
    @"\n"
    @"Do all your reading first and write the answer afterwards, in your last reply. Anything you write before a "
    @"tool call is shown only as a short status note and then removed, so keep it to a few words or write "
    @"nothing. Read only what the question needs: you have a few reading rounds and a limited amount of text per "
    @"question, and when a tool result says the limit is reached, answer with what you have. Cite text from the "
    @"tools as you cite the passages.";
}

+ (NSUInteger)maximumHistoryWorkPages {
    return 3;
}

+ (NSString *)pageReferencesSentence {
    return @"Where a page states something from the document, give the page it comes from as (p. 12), (pp. 12-14) "
           @"or (pp. 4, 7 and 9), with the page numbers shown in the document titles; the reader can click them.";
}

// How to write a page: shared by every mode that has pages.
+ (NSString *)pageWritingInstructions {
    return [NSString stringWithFormat:
            @"The title is shown above the page, so do not repeat it as a heading. Write Markdown: headings, lists and tables; "
            @"footnotes as [^1] with a line \"[^1]: text\"; and callout boxes as a quotation whose first line is "
            @"[!NOTE], [!TIP], [!IMPORTANT], [!WARNING], [!CAUTION], [!DEFINITION], [!THEOREM] or [!EXAMPLE], "
            @"optionally followed by a title (every line of the box starts with >). Write mathematics as LaTeX in "
            @"$...$ and $$...$$, using only what KaTeX supports (keep inline math on one line, and write a literal "
            @"dollar sign as \\$); chemistry as \\ce{...} inside math. %@\n"
            @"\n"
            @"Figures are fenced blocks. Pick the kind that lays the figure out for you instead of placing "
            @"coordinates by hand:\n"
            @"- ```mermaid for flowcharts (top-down, \"flowchart TD\", unless there are only a few boxes), sequence, "
            @"state, class and entity-relationship diagrams, timelines and small mind maps. Labels are plain text: "
            @"no HTML, math, links, icons or click lines.\n"
            @"- ```dot (Graphviz) for graphs, trees, automata and networks.\n"
            @"- ```vega-lite for charts and function plots: one Vega-Lite JSON object with its data inline "
            @"(\"values\", or a \"sequence\" with calculated fields), never a \"url\". When you set a scale's domain, "
            @"also set \"clip\": true on the mark.\n"
            @"- ```tikz for geometry, commutative diagrams and other mathematical figures: one tikzpicture, one "
            @"tikzcd, or a pgfplots axis inside a tikzpicture. Available are TikZ's own libraries "
            @"(\\usetikzlibrary), tikz-cd, pgfplots with \\usepgfplotslibrary (groupplots, fillbetween, polar, "
            @"statistics), pgfplotstable, tikz-3dplot, amsmath, amssymb, mathtools and mathrsfs; no other packages "
            @"and no files or images.\n"
            @"- ```pseudocode for an algorithm in LaTeX algorithmic commands (\\begin{algorithm}, \\caption{...}, "
            @"\\begin{algorithmic}, \\STATE, \\IF, \\ELSE, \\FOR, \\WHILE, \\RETURN, \\COMMENT, with math in $...$).\n"
            @"- ```svg only for a drawing the others cannot make: one complete <svg> element with a viewBox, styled "
            @"with plain attributes such as fill and stroke, and no LaTeX inside SVG text (write plain text or "
            @"Unicode there).\n"
            @"- A fenced block with any other language name (```python) is shown as syntax-coloured code.\n"
            @"A figure with a mistake in it is shown to the reader as its source instead of a picture, so keep each "
            @"figure simple and standard, and prefer two small figures to one complicated one. A figure wider than "
            @"the page is shrunk to fit, and its text with it: keep figures narrow, with no more than about five "
            @"boxes or participants side by side and short labels on chart axes. At most 12 figures on a page. Use no scripts, no raster images and no links to anything outside the page other than those page references.",
            [self pageReferencesSentence]];
}

+ (NSString *)workPagesPromptParagraphForMode:(SKAskWorkPagesMode)mode {
    if (mode == SKAskWorkPagesModePagesOnly)
        return [NSString stringWithFormat:
                @"Pages only: the reader has turned the chat off and sees nothing but pages, typeset sheets that open over "
                @"the PDF. Put the whole of every reply in exactly one section:\n"
                @"<skim_page title=\"Specific title\">\n"
                @"...the page...\n"
                @"</skim_page>\n"
                @"with nothing before or after it: no greeting, no lead-in, no closing remark. This holds for every reply, "
                @"also a one-line answer, a question back to the reader, \"the document does not say\" and a refusal. Text "
                @"outside the section is never shown.\n"
                @"\n"
                @"Write the page as a well-edited handout, not a chat message: a specific title, the answer first, headings "
                @"and tables only where they organise real content, concise and professional wording, no filler, no remarks "
                @"about yourself or these instructions. Keep it as short as the question allows; a simple question gets a "
                @"few lines. Add a figure only where it shows something the text cannot; most answers need none.\n"
                @"\n"
                @"A new question gets a new page, with a title no earlier page in this conversation has. To add to or change "
                @"an earlier page, write the whole page again under exactly its title: the new version replaces the earlier "
                @"one. Earlier pages appear in the conversation as these sections.\n"
                @"\n"
                @"%@", [self pageWritingInstructions]];
    NSString *when;
    if (mode == SKAskWorkPagesModeAutomatic)
        when = @"Make a page when the reader asks for one, or when the answer clearly needs a figure, a worked "
               @"derivation, a table or a summary sheet that would not read well in a few chat sentences. Do not "
               @"make a page for an ordinary answer.";
    else if (mode == SKAskWorkPagesModeWhenAsked)
        when = @"Make a page only when the reader asks for one (a page, a sheet, a diagram, a drawing, a table, a "
               @"worked solution written out); otherwise answer in the chat alone.";
    else
        return nil;
    return [NSString stringWithFormat:
            @"Pages: besides the chat answer you can show the reader a page, a typeset sheet that opens in the side "
            @"pane next to the PDF. %@\n"
            @"\n"
            @"To make one, write this section anywhere in your reply:\n"
            @"<skim_page title=\"Short title\">\n"
            @"...the page...\n"
            @"</skim_page>\n"
            @"The reader sees the section as a page, not in the chat, so the rest of your reply must stand on its own: "
            @"answer there as usual, keep it to a sentence or two when the page carries the detail, and mention the "
            @"page by its title. Claims that need a citation belong in the chat part; citations inside a page are not "
            @"shown. At most a few pages per reply.\n"
            @"\n"
            @"Inside a page the chat's formatting rules do not apply. %@\n"
            @"Earlier pages you made appear in the conversation as these sections; to revise "
            @"one, write it again in full with the same title: the new version replaces the earlier one.", when, [self pageWritingInstructions]];
}

+ (NSString *)systemPromptWithPageImages:(BOOL)withPageImages {
    return [self systemPromptWithPageImages:withPageImages pagesOnly:NO];
}

+ (NSString *)systemPromptWithPageImages:(BOOL)withPageImages pagesOnly:(BOOL)pagesOnly {
    NSString *base = pagesOnly ? [self pagesOnlySystemPrompt] : [self systemPrompt];
    if (withPageImages == NO)
        return base;
    // Pages Only: pages are referred to as the page paragraph says, (p. 4)
    NSString *images = pagesOnly ? [self pagesOnlyPageImagesPromptParagraph] : [self pageImagesPromptParagraph];
    return [NSString stringWithFormat:@"%@\n\n%@", base, images];
}

#pragma mark Question analysis

static NSArray<NSString *> *SKAskQuestionWords(NSString *question) {
    NSString *lower = [[question lowercaseString] stringByReplacingOccurrencesOfString:@"’" withString:@"'"];
    NSMutableCharacterSet *separators = [[NSCharacterSet alphanumericCharacterSet] mutableCopy];
    [separators addCharactersInString:@"'-;"];
    [separators invert];
    NSMutableArray *words = [NSMutableArray array];
    for (NSString *part in [lower componentsSeparatedByCharactersInSet:separators]) {
        NSString *word = [part stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"'-;"]];
        if ([word length] > 0)
            [words addObject:word];
    }
    return words;
}

// " w1 w2 ... " for phrase lookups on word boundaries.
static NSString *SKAskJoinedWords(NSArray<NSString *> *words) {
    return [NSString stringWithFormat:@" %@ ", [words componentsJoinedByString:@" "]];
}

static BOOL SKAskContainsPhrase(NSString *joined, NSString *phrase) {
    return [joined rangeOfString:[NSString stringWithFormat:@" %@ ", phrase] options:NSLiteralSearch].location != NSNotFound;
}

+ (SKAskAnswerStyle)answerStyleForQuestion:(NSString *)question {
    NSArray *words = SKAskQuestionWords(question ?: @"");
    NSString *joined = SKAskJoinedWords(words);
    static NSArray *phrases = nil, *prefixes = nil;
    @synchronized (self) {
        if (phrases == nil) {
            phrases = @[@"in detail", @"in depth", @"in-depth", @"step by step", @"step-by-step", @"walk me through",
                        @"walk through", @"at length", @"long answer", @"full explanation", @"explain fully",
                        @"fully explain", @"everything about", @"list all", @"all the steps", @"break down",
                        @"break it down", @"go through", @"tell me more", @"more detail", @"more details", @"tl;dr"];
            // word prefixes: summary, summarise, summarize, elaborate, detailed, thorough(ly), comprehensive
            prefixes = @[@"summar", @"elaborat", @"detail", @"thorough", @"comprehensiv", @"outline"];
        }
    }
    for (NSString *phrase in phrases) {
        if (SKAskContainsPhrase(joined, phrase))
            return [phrase isEqualToString:@"tl;dr"] ? SKAskAnswerStyleBrief : SKAskAnswerStyleDetailed;
    }
    for (NSString *word in words) {
        for (NSString *prefix in prefixes) {
            if ([word hasPrefix:prefix])
                return SKAskAnswerStyleDetailed;
        }
    }
    return SKAskAnswerStyleBrief;
}

+ (SKAskQuestionScope)scopeForQuestion:(NSString *)question {
    NSArray<NSString *> *words = SKAskQuestionWords(question ?: @"");
    NSUInteger count = [words count], i;
    NSString *joined = SKAskJoinedWords(words);
    static NSSet *pageNouns = nil, *documentNouns = nil, *documentTopics = nil;
    @synchronized (self) {
        if (pageNouns == nil) {
            pageNouns = [[NSSet alloc] initWithObjects:@"page", @"pages", @"section", @"subsection", @"paragraph", @"paragraphs", @"passage", @"part", @"figure", @"fig", @"table", @"equation", @"equations", @"formula", @"proof", @"theorem", @"lemma", @"corollary", @"example", @"slide", @"slides", @"chapter", @"diagram", @"chart", @"graph", @"plot", @"algorithm", @"definition", @"exercise", @"problem", @"sentence", @"line", @"code", @"listing", @"footnote", @"excerpt", @"bit", @"box", @"step", @"derivation", nil];
            documentNouns = [[NSSet alloc] initWithObjects:@"document", @"paper", @"pdf", @"book", @"article", @"report", @"thesis", @"dissertation", @"file", @"study", @"manuscript", @"essay", @"publication", @"textbook", @"text", @"work", @"guide", @"manual", @"lecture", @"deck", @"presentation", nil];
            documentTopics = [[NSSet alloc] initWithObjects:@"idea", @"ideas", @"point", @"points", @"argument", @"arguments", @"contribution", @"contributions", @"finding", @"findings", @"claim", @"claims", @"theme", @"themes", @"topic", @"topics", @"message", @"takeaway", @"takeaways", @"conclusion", @"conclusions", @"goal", @"purpose", @"aim", @"result", @"results", @"thesis", nil];
        }
    }

    BOOL thisWithoutNoun = NO, documentReference = NO;
    for (i = 0; i < count; i++) {
        NSString *word = [words objectAtIndex:i];
        NSString *next = i + 1 < count ? [words objectAtIndex:i + 1] : nil;
        BOOL deictic = [word isEqualToString:@"this"] || [word isEqualToString:@"these"] || [word isEqualToString:@"current"];
        if (deictic && next && [pageNouns containsObject:next])
            return SKAskQuestionScopeCurrentPage;
        // "the page", "the slide" at the very end ("summarise the chapter")
        if ([word isEqualToString:@"the"] && next && i + 2 == count && [pageNouns containsObject:next] && [next isEqualToString:@"part"] == NO)
            return SKAskQuestionScopeCurrentPage;
        // "this paper", "the whole book"; "the paper" only in a short question
        // ("what is the paper about"), not "the method described in the paper by Smith"
        if ((deictic || [word isEqualToString:@"whole"] || [word isEqualToString:@"entire"] || ([word isEqualToString:@"the"] && count <= 8)) && next && [documentNouns containsObject:next])
            documentReference = YES;
        if ([word isEqualToString:@"this"] && (next == nil || ([pageNouns containsObject:next] == NO && [documentNouns containsObject:next] == NO)))
            thisWithoutNoun = YES;
        if (([word isEqualToString:@"main"] || [word isEqualToString:@"key"] || [word isEqualToString:@"central"] || [word isEqualToString:@"overall"]) && next && [documentTopics containsObject:next])
            documentReference = YES;
    }
    if (documentReference ||
        SKAskContainsPhrase(joined, @"what is it about") || SKAskContainsPhrase(joined, @"what's it about") ||
        SKAskContainsPhrase(joined, @"what is this about") || SKAskContainsPhrase(joined, @"what's this about") ||
        SKAskContainsPhrase(joined, @"tl;dr") || SKAskContainsPhrase(joined, @"tldr") || SKAskContainsPhrase(joined, @"in a nutshell") ||
        SKAskContainsPhrase(joined, @"who wrote"))
        return SKAskQuestionScopeWholeDocument;
    // "explain this", "what does this mean", "what does the author mean here"
    if (SKAskContainsPhrase(joined, @"here") || (thisWithoutNoun && count <= 7))
        return SKAskQuestionScopeCurrentPage;
    if (SKAskContainsPhrase(joined, @"author") ||
        SKAskContainsPhrase(joined, @"authors") || SKAskContainsPhrase(joined, @"overview") ||
        SKAskContainsPhrase(joined, @"abstract") || SKAskContainsPhrase(joined, @"table of contents") ||
        SKAskContainsPhrase(joined, @"title"))
        return SKAskQuestionScopeWholeDocument;
    return SKAskQuestionScopeGeneral;
}

+ (NSInteger)maxTokensForStyle:(SKAskAnswerStyle)style {
    return style == SKAskAnswerStyleDetailed ? SKAskDetailedMaxTokens : SKAskBriefMaxTokens;
}

+ (NSString *)titleForChunk:(SKAskChunk *)chunk {
    return [self titleForChunk:chunk wholePage:NO];
}

+ (NSString *)titleForChunk:(SKAskChunk *)chunk wholePage:(BOOL)wholePage {
    return [NSString stringWithFormat:wholePage ? @"Page %@ (full page)" : @"Page %@ (excerpt)", [chunk pageLabel]];
}

+ (NSString *)includedSectionsTextForSections:(NSArray<SKAskOutlineEntry *> *)sections wholePageIndexes:(NSIndexSet *)wholePageIndexes {
    NSMutableArray *parts = [NSMutableArray array];
    for (SKAskOutlineEntry *section in sections) {
        NSUInteger first = [section firstPageIndex], last = [section lastPageIndex], page;
        NSString *pages = first == last ? [NSString stringWithFormat:@"page %lu", (unsigned long)(first + 1)] : [NSString stringWithFormat:@"pages %lu-%lu", (unsigned long)(first + 1), (unsigned long)(last + 1)];
        NSMutableArray *withoutText = [NSMutableArray array];
        for (page = first; page <= last; page++) {
            if ([wholePageIndexes containsIndex:page] == NO)
                [withoutText addObject:[NSString stringWithFormat:@"%lu", (unsigned long)(page + 1)]];
        }
        NSString *missing = [withoutText count] > 0 ? [NSString stringWithFormat:@"; no text on page%@ %@, see view_page", [withoutText count] == 1 ? @"" : @"s", [withoutText componentsJoinedByString:@", "]] : @"";
        [parts addObject:[NSString stringWithFormat:@"section %@ \"%@\" (%@%@)", [section identifier], [section title], pages, missing]];
    }
    return [NSString stringWithFormat:@"Included in full with this question, one document per page titled \"Page N (full page)\": %@. These are the complete sections, not excerpts.", [parts componentsJoinedByString:@"; "]];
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
+ (NSString *)effortForModel:(NSString *)model style:(SKAskAnswerStyle)style {
    if ([self usesAdaptiveThinkingForModel:model] == NO)
        return nil;
    return style == SKAskAnswerStyleDetailed ? @"medium" : @"low";
}

+ (BOOL)usesAdaptiveThinkingForModel:(NSString *)model {
    return [model isEqualToString:@"claude-sonnet-5-5"] || [model isEqualToString:@"claude-haiku-5-5"] || [model isEqualToString:@"claude-opus-5-5"];
}

+ (NSDictionary *)documentBlockForChunk:(SKAskChunk *)chunk wholePage:(BOOL)wholePage {
    return @{@"type": @"document",
             @"source": @{@"type": @"text",
                          @"media_type": @"text/plain",
                          @"data": [chunk text]},
             @"title": [self titleForChunk:chunk wholePage:wholePage],
             @"citations": @{@"enabled": @YES}};
}

+ (NSDictionary *)requestBodyForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model {
    return [self requestBodyForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:nil];
}

+ (NSDictionary *)requestBodyForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel {
    return [self requestBodyForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:readerPageLabel pageImages:nil];
}

// One image per page, in page order, skipping empty data.
+ (NSArray<SKAskPageImage *> *)orderedPageImages:(NSArray<SKAskPageImage *> *)pageImages {
    NSMutableArray *result = [NSMutableArray array];
    NSMutableIndexSet *seen = [NSMutableIndexSet indexSet];
    NSArray *sorted = [(pageImages ?: @[]) sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(SKAskPageImage *a, SKAskPageImage *b) {
        if ([a pageIndex] < [b pageIndex]) return NSOrderedAscending;
        if ([a pageIndex] > [b pageIndex]) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    for (SKAskPageImage *image in sorted) {
        if ([image isKindOfClass:[SKAskPageImage class]] == NO || [[image JPEGData] length] == 0 || [seen containsIndex:[image pageIndex]])
            continue;
        [seen addIndex:[image pageIndex]];
        [result addObject:image];
    }
    return result;
}

// An earlier answer as sent in the history. `pagesToKeep` counts down the
// sections still allowed, newest first.
+ (NSString *)historyTextForAnswer:(SKAskAnswer *)answer pagesToKeep:(NSUInteger *)pagesToKeep {
    NSString *raw = [answer rawText];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSUInteger sections = [raw length] > 0 ? [SKAskPageSectionSplitter numberOfSectionsInString:raw] : 0;
    if (sections == 0) {
        // as before work pages existed; a Pages Only answer shows no text, so
        // its reply goes back as written (the page was made from it)
        if ([[[answer text] stringByTrimmingCharactersInSet:whitespace] length] > 0)
            return [answer text];
        return raw ?: @"";
    }
    NSUInteger keep = MIN(sections, *pagesToKeep);
    *pagesToKeep -= keep;
    NSString *edited = [SKAskPageSectionSplitter stringByRemovingSectionsFromString:raw keepingLast:keep];
    // a reply that was only pages: the "Made a page" line keeps the turn non-empty
    if ([[edited stringByTrimmingCharactersInSet:whitespace] length] == 0) {
        if ([[[answer text] stringByTrimmingCharactersInSet:whitespace] length] > 0)
            return [answer text];
        // Pages Only: the answer has no text; name the pages that were left out
        NSMutableArray *lines = [NSMutableArray array];
        for (SKAskPageSection *section in [[SKAskPageSectionSplitter splitterForString:raw] allSections]) {
            if ([[section title] length] > 0)
                [lines addObject:[NSString stringWithFormat:@"Made a page: %@", [section title]]];
        }
        return [lines count] > 0 ? [lines componentsJoinedByString:@"\n"] : @"Made a page.";
    }
    return edited;
}

+ (NSDictionary *)requestBodyForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel pageImages:(NSArray<SKAskPageImage *> *)pageImages {
    return [self requestBodyForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:readerPageLabel pageImages:pageImages workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:NO];
}

+ (NSDictionary *)requestBodyForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel pageImages:(NSArray<SKAskPageImage *> *)pageImages workPagesMode:(SKAskWorkPagesMode)workPagesMode typesetterAvailable:(BOOL)typesetterAvailable {
    return [self requestBodyForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:readerPageLabel pageImages:pageImages workPagesMode:workPagesMode typesetterAvailable:typesetterAvailable documentMapText:nil tools:nil];
}

+ (NSDictionary *)requestBodyForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel pageImages:(NSArray<SKAskPageImage *> *)pageImages workPagesMode:(SKAskWorkPagesMode)workPagesMode typesetterAvailable:(BOOL)typesetterAvailable documentMapText:(NSString *)documentMapText tools:(NSArray<NSDictionary *> *)tools {
    return [self requestBodyForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:readerPageLabel pageImages:pageImages workPagesMode:workPagesMode typesetterAvailable:typesetterAvailable documentMapText:documentMapText tools:tools wholePageIndexes:nil includedSections:nil];
}

+ (NSDictionary *)requestBodyForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel pageImages:(NSArray<SKAskPageImage *> *)pageImages workPagesMode:(SKAskWorkPagesMode)workPagesMode typesetterAvailable:(BOOL)typesetterAvailable documentMapText:(NSString *)documentMapText tools:(NSArray<NSDictionary *> *)tools wholePageIndexes:(NSIndexSet *)wholePageIndexes includedSections:(NSArray<SKAskOutlineEntry *> *)includedSections {
    BOOL reading = [tools count] > 0;
    BOOL workPagesEnabled = typesetterAvailable && (workPagesMode == SKAskWorkPagesModeAutomatic || workPagesMode == SKAskWorkPagesModeWhenAsked || workPagesMode == SKAskWorkPagesModePagesOnly);
    // Pages Only needs the typesetter; without it the request is Automatic's (no pages either)
    BOOL pagesOnly = workPagesEnabled && workPagesMode == SKAskWorkPagesModePagesOnly;
    NSArray<SKAskPageImage *> *images = [self orderedPageImages:pageImages];
    NSMutableArray *messages = [NSMutableArray array];

    // Earlier turns, plain text, most recent last.
    NSMutableArray *turns = [NSMutableArray array];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    // Newest pages first: the newest maximumHistoryWorkPages sections stay
    // (so Claude can revise its own page), older ones are removed.
    NSUInteger pagesToKeep = workPagesEnabled ? [self maximumHistoryWorkPages] : 0;
    for (SKAskAnswer *answer in [previousAnswers reverseObjectEnumerator]) {
        if ([turns count] >= [self maximumHistoryTurns])
            break;
        NSString *q = [[answer question] stringByTrimmingCharactersInSet:whitespace];
        NSString *a = [self historyTextForAnswer:answer pagesToKeep:&pagesToKeep];
        a = [a stringByTrimmingCharactersInSet:whitespace];
        if ([q length] > 0 && [a length] > 0)
            [turns insertObject:@[q, a] atIndex:0];
    }
    for (NSArray *turn in turns) {
        [messages addObject:@{@"role": @"user", @"content": [turn objectAtIndex:0]}];
        [messages addObject:@{@"role": @"assistant", @"content": [turn objectAtIndex:1]}];
    }

    // The question, with its passages first (and the map before them).
    NSMutableArray *content = [NSMutableArray array];
    if (reading && [documentMapText length] > 0)
        [content addObject:@{@"type": @"text", @"text": documentMapText}];
    // sections sent whole: said once, before the documents (text blocks do
    // not count in document_index)
    if (reading && [includedSections count] > 0)
        [content addObject:@{@"type": @"text", @"text": [self includedSectionsTextForSections:includedSections wholePageIndexes:wholePageIndexes ?: [NSIndexSet indexSet]]}];
    NSArray *documentChunks = [self documentChunksForChunks:chunks];
    for (SKAskChunk *chunk in documentChunks)
        [content addObject:[self documentBlockForChunk:chunk wholePage:[wholePageIndexes containsIndex:[chunk pageIndex]]]];
    for (SKAskPageImage *image in images) {
        [content addObject:@{@"type": @"text", @"text": [NSString stringWithFormat:@"Image of page %@:", [image pageLabel]]}];
        [content addObject:@{@"type": @"image",
                             @"source": @{@"type": @"base64",
                                          @"media_type": @"image/jpeg",
                                          @"data": [[image JPEGData] base64EncodedStringWithOptions:0]}}];
    }

    NSString *questionText = [question stringByTrimmingCharactersInSet:whitespace];
    if ([questionText length] == 0)
        questionText = question ?: @"";
    if ([documentChunks count] == 0)
        questionText = [NSString stringWithFormat:@"(No passages of the document matched this question.)\n\n%@", questionText];
    if ([questionText length] == 0)
        questionText = @"?"; // the API requires non-empty text blocks
    NSString *label = [readerPageLabel stringByTrimmingCharactersInSet:whitespace];
    if ([label length] > 0)
        questionText = [NSString stringWithFormat:@"(The reader is on page %@.)\n\n%@", label, questionText];
    [content addObject:@{@"type": @"text", @"text": questionText}];
    [messages addObject:@{@"role": @"user", @"content": content}];

    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    [body setObject:model forKey:@"model"];
    SKAskAnswerStyle style = [self answerStyleForQuestion:question];
    NSInteger maxTokens = [self maxTokensForStyle:style];
    // a page (a derivation, an SVG drawing) can run to several thousand
    // tokens on top of a brief chat answer and the thinking: give it the
    // detailed ceiling, so it is not cut off (an unclosed page is dropped)
    if (workPagesEnabled)
        maxTokens = MAX(maxTokens, [self maxTokensForStyle:SKAskAnswerStyleDetailed]);
    [body setObject:[NSNumber numberWithInteger:maxTokens] forKey:@"max_tokens"];
    [body setObject:@YES forKey:@"stream"];
    NSString *system = [self systemPromptWithPageImages:[images count] > 0 pagesOnly:pagesOnly];
    if (workPagesEnabled)
        system = [NSString stringWithFormat:@"%@\n\n%@", system, [self workPagesPromptParagraphForMode:workPagesMode]];
    if (reading)
        system = [NSString stringWithFormat:@"%@\n\n%@", system, [self readingPromptParagraph]];
    [body setObject:system forKey:@"system"];
    if (reading)
        [body setObject:tools forKey:@"tools"];
    [body setObject:messages forKey:@"messages"];
    if ([self usesAdaptiveThinkingForModel:model])
        [body setObject:@{@"type": @"adaptive", @"display": @"omitted"} forKey:@"thinking"];
    NSString *effort = [self effortForModel:model style:style];
    if (effort)
        [body setObject:@{@"effort": effort} forKey:@"output_config"];
    return body;
}

+ (NSDictionary *)requestBodyByAppendingRoundToBody:(NSDictionary *)body assistantContent:(NSArray<NSDictionary *> *)assistantContent toolResults:(NSArray<NSDictionary *> *)toolResults lastRound:(BOOL)lastRound {
    NSMutableDictionary *next = [body mutableCopy];
    NSMutableArray *messages = [[body objectForKey:@"messages"] mutableCopy] ?: [NSMutableArray array];
    [messages addObject:@{@"role": @"assistant", @"content": [assistantContent copy] ?: @[]}];
    [messages addObject:@{@"role": @"user", @"content": [toolResults copy] ?: @[]}];
    [next setObject:messages forKey:@"messages"];
    // automatic prompt caching from the second round on: the conversation is
    // re-sent each round; markers are not compared by the prefix check
    [next setObject:@{@"type": @"ephemeral"} forKey:@"cache_control"];
    // tools stay exactly as they were; the last round may not call them
    if (lastRound)
        [next setObject:@{@"type": @"none"} forKey:@"tool_choice"];
    return next;
}

+ (NSData *)requestDataForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model error:(NSError **)error {
    return [self requestDataForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:nil error:error];
}

+ (NSData *)requestDataForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel error:(NSError **)error {
    return [self requestDataForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:readerPageLabel pageImages:nil error:error];
}

+ (NSData *)requestDataForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel pageImages:(NSArray<SKAskPageImage *> *)pageImages error:(NSError **)error {
    return [self requestDataForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:readerPageLabel pageImages:pageImages workPagesMode:SKAskWorkPagesModeOff typesetterAvailable:NO error:error];
}

+ (NSData *)requestDataForQuestion:(NSString *)question chunks:(NSArray<SKAskChunk *> *)chunks previousAnswers:(NSArray<SKAskAnswer *> *)previousAnswers model:(NSString *)model readerPageLabel:(NSString *)readerPageLabel pageImages:(NSArray<SKAskPageImage *> *)pageImages workPagesMode:(SKAskWorkPagesMode)workPagesMode typesetterAvailable:(BOOL)typesetterAvailable error:(NSError **)error {
    NSDictionary *body = [self requestBodyForQuestion:question chunks:chunks previousAnswers:previousAnswers model:model readerPageLabel:readerPageLabel pageImages:pageImages workPagesMode:workPagesMode typesetterAvailable:typesetterAvailable];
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
