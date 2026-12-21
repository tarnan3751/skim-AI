# Find and Ask for Skim: design

Find and Ask adds an AI question bar to Skim, the open source macOS PDF reader.

- **Cmd+F** opens Skim's normal find bar (unchanged).
- **Cmd+Shift+F** opens the **Find and Ask** bar in the same slot. The user
  types a question; the answer streams in below the bar, with page references
  that jump to and select the supporting passage in the PDF.
- Answers come from the Anthropic Messages API using the **user's own API key**.
- Only the relevant parts of the document are sent, chosen by a **RAG pipeline**
  that runs on the Mac.

This repository is Skim (svn r16316, from the GitHub mirror `Nyoho/skim-app`)
plus the `find-and-ask` branch. Skim is BSD licensed; the additions are
distributed under the same license.

See `BUILDING.md` for building, the CI build, and setting the API key.

## Ground rules for the code

- Skim builds with ARC, deployment target macOS 10.13, Objective-C only, prefix
  header `Skim_Prefix.pch`. Anything newer than 10.13 is guarded with
  `@available`.
- No third-party dependencies; system frameworks only.
- All new source lives in `FindAndAsk/`. Class prefix `SKAsk`, except the bar's
  controller, `SKFindAskController`.
- User-visible strings go through `NSLocalizedString`.
- The API key is never logged, never put in an error message, and stored only
  in the Keychain.

## Architecture

```
SKFindAskController (bar UI, one per main window)
        |  owns
        v
SKAskSession  ---------------------------  main thread, delegate callbacks
   |  1. index (once per document)
   |        SKAskDocumentIndexer  (PDFKit: page strings, background build)
   |            -> SKAskDocumentIndex (chunks + BM25 + on-device embeddings)
   |  2. retrieve
   |        -[SKAskDocumentIndex retrieveChunksForQuery:tokenBudget:]
   |  3. ask
   |        SKAskRequestBuilder -> SKAskClaudeClient (NSURLSession, SSE)
   |  4. answer
   |        SKAskSSEParser -> SKAskStreamAccumulator -> SKAskCitationMapper
   |            -> SKAskAnswer snapshots with SKAskCitation
   v
delegate (the bar) renders text, citation links, state, errors
```

### Retrieval

- **Text** comes from `-[PDFPage string]`, read on the main thread in short
  time slices (`SKAskDocumentIndexer`), then indexed on a background queue.
- **Chunks** (`SKAskTextChunker`) are about 200 words (130 to 270), cut at
  paragraph and sentence boundaries, with about 35 words of overlap, and never
  span pages. `chunk.text` is the exact substring of the page string at
  `pageRange`; that invariant is what lets a citation be turned back into a
  `PDFSelection`.
- **Keyword search** (`SKAskBM25Index`): BM25 (k1 1.2, b 0.75) over tokens with
  case and diacritic folding, an English stopword list, a light stemmer,
  line-end hyphenation joined, and character bigrams for Chinese and Japanese.
- **Semantic search** (`SKAskEmbedder`): Apple's on-device `NLEmbedding`
  sentence embeddings (macOS 11+), language picked with `NLLanguageRecognizer`.
  Each chunk is embedded as the length-weighted average of a few sentence-sized
  segments. Anthropic has no embeddings endpoint, so this keeps the feature to
  one API key. When embeddings are unavailable the index uses BM25 alone.
- **Long documents** (more than 400 chunks) are searchable by keyword as soon
  as chunking finishes; their embeddings are computed afterwards on a
  low-priority queue and switched on when complete.
- **Fusion and packing** (`SKAskDocumentIndex`): the BM25 and cosine rankings
  are combined with reciprocal rank fusion; the neighbours of the strongest
  hits are pulled in so passages read coherently; near-duplicate chunks are
  skipped; chunks are added until the token budget is full (default 12,000,
  `SKAskContextTokenBudget` in user defaults, clamped to 2,000-100,000) and
  returned in document order. If the whole document fits the budget, all of it
  is sent. If nothing matches (for example "what is this about?"), the opening
  of the document is sent instead.
- **Token estimate**: about 2.5 characters per token,
  `+[SKAskDocumentIndex estimatedTokenCountForString:]`.

### Asking Claude

- `POST https://api.anthropic.com/v1/messages`, streaming, headers `x-api-key`
  and `anthropic-version: 2026-10-21`.
- Models offered: `claude-sonnet-5-5` (default), `claude-haiku-5-5`,
  `claude-opus-5-5` (`SKAskModel` in user defaults).
- `thinking: {"type": "adaptive", "display": "omitted"}`, `output_config.effort`
  "low" for Sonnet and Haiku and "medium" for Opus, `max_tokens` 8192. No
  sampling parameters (that API version rejects them).
- Each retrieved passage is sent as a plain-text **document block with
  citations enabled**, titled "Page N", before the question. Overlapping chunks
  of one page are merged into one block first. The API returns the exact text
  it relied on for each part of the answer; `SKAskCitationMapper` finds that
  text in the chunk (exact, then normalisation- and whitespace-insensitive)
  and maps it to a page range.
- The system prompt makes Claude a study assistant that answers only from the
  supplied passages, says so when they do not contain the answer, and writes
  plain prose with light Markdown.
- Follow-ups: up to six earlier turns are sent as plain text; retrieval runs
  fresh for each question, using the previous question as extra context for
  short follow-ups.
- Errors map to `SKAskErrorCode` (`SKAskSession.h`) with a localized
  description and recovery suggestion (`SKAskErrors`).

### The bar

- `SKFindAskController` builds its UI in code on an `SKTopBarView`, with the
  same height (36), fonts and control styles as `Base.lproj/FindBar.xib`.
- `SKMainWindowController` treats the find bar and the ask bar as one slot:
  `showTopBarController:` / `removeTopBarController:animate:restoreLayout:`
  share the slide animation, `findBarTopConstraint` and the PDF's top inset.
  Opening one bar while the other is showing swaps them.
- Only the strip takes space from the PDF. The answer area hangs below it and
  overlays the PDF, so the PDF does not re-layout while text streams. It grows
  with the answer up to 45% of the content height, then scrolls.
- `SKAskMarkdown` renders light Markdown and places the citation marks.
- Return asks. Esc stops a streaming answer, or closes the bar when idle.
- The field's menu offers the model choice, "Set API Key...", and
  "New Conversation".
- The key lives in the login Keychain: generic password, service
  "Skim Find and Ask", account "Anthropic API Key" (`SKAskSettings`).

## Tests

Logic that needs only Foundation is kept in its own files (chunking, BM25,
fusion and packing, SSE parsing, request building, stream accumulation,
citation mapping, error mapping, Markdown) and tested from the command line
with the small harness in `Tests/` (`SKASK_TEST(name) { ... }`):

```sh
make -C FindAndAsk/Tests test
```

This runs on macOS and, with the GNUstep toolchain from
`tools/build-linux-toolchain.sh`, on Linux. Code that uses PDFKit, AppKit,
NaturalLanguage, Security or NSURLSession is not covered by these tests.

## Manifests

`FindAndAsk/manifests/*.txt` list every Find and Ask file, one per line, as a
path relative to the repository root followed by tags:

```
FindAndAsk/SKAskTextChunker.h     header
FindAndAsk/SKAskTextChunker.m     source pure
FindAndAsk/SKAskEmbedder.m        source
FindAndAsk/Tests/SKAskChunkerTests.m  test
framework NaturalLanguage weak
```

- `header`: in the Xcode project, no target.
- `source`: compiled into the Skim app target.
- `pure`: also compiled into the command-line test binary.
- `test`: command-line test binary only.
- `framework X [weak]`: a system framework the app target must link.

`tools/add_to_xcodeproj.py` adds the listed files to `Skim.xcodeproj`, and the
test Makefile builds from the same lists.

## Known limits

- Scanned PDFs without a text layer cannot be answered from.
- Equations, tables and multi-column layouts come through only as well as
  PDFKit's text extraction handles them.
- The model is not told which page the reader is on.
- The new strings are English only.
