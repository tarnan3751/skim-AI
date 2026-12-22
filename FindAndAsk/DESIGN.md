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
- `thinking: {"type": "adaptive", "display": "omitted"}`. Questions are sorted
  into brief and detailed ("in detail", "step by step", "summarise…"): brief
  ones use `output_config.effort` "low" and `max_tokens` 8192, detailed ones
  "medium" and 16000. No sampling parameters (that API version rejects them).
- When the bar knows the reader's page, the question is prefixed with
  "(The reader is on page N.)", and retrieval favours that page for questions
  such as "explain this page"; questions about the whole document reserve
  part of the budget for its opening pages.
- Each retrieved passage is sent as a plain-text **document block with
  citations enabled**, titled "Page N (excerpt)", or "Page N (full page)"
  when the block holds all of the page's text, before the question.
  Overlapping chunks of one page are merged into one block first. The titles
  and the prompt say plainly that an excerpt is part of a page: tested
  against the real API, Claude read a passage titled "Page 5" as the whole
  of page 5 and reported that the page lacked something it had not been
  shown. The API returns the exact text
  it relied on for each part of the answer; `SKAskCitationMapper` finds that
  text in the chunk (exact, then normalisation- and whitespace-insensitive)
  and maps it to a page range.
- The system prompt makes Claude a study assistant that answers only from the
  supplied passages and says so when they do not contain the answer. Answers
  are meant for a small panel: the direct answer first, in a sentence or two,
  longer only when the user asks. Light Markdown only.
- Follow-ups: up to six earlier turns are sent as plain text; retrieval runs
  fresh for each question, using the previous question as extra context for
  short follow-ups.
- A 429, 529, 5xx or dropped connection before any answer text is retried up
  to twice with backoff (`SKAskRetryPolicy`), honouring `retry-after`. Nothing
  is retried once text has arrived.
- Each answer snapshot's text is normally a prefix of the next, so the bar
  renders incrementally; it can get shorter once, when a progress note is
  taken back (see Reading more of the document).
- Errors map to `SKAskErrorCode` (`SKAskSession.h`) with a localized
  description and recovery suggestion (`SKAskErrors`).

### Reading more of the document

Retrieval answers "what does it say about X". It cannot answer "read this
section", "compare chapters 1 and 2" or "what is in the table of contents",
because Claude cannot ask for what it was not shown. In the default reading
mode (`SKAskReadingMode`, More When Needed) Claude can.

- **A map in every request**: page count, printed page labels where they
  differ, the reader's page, and the PDF's outline as ids (`s1`, `s2.3`)
  with titles and page ranges (`SKAskDocumentMap`, built by the indexer).
- **Four client tools** the app runs itself (`SKAskDocumentTools`):
  `read_pages`, `read_section` (only when there is an outline),
  `search_document`, `view_page` (a page as an image). Not MCP: the API's
  MCP connector only reaches servers on the public internet, and the PDF is
  already in the app's memory.
- **What goes with the question without being asked for.** Pages the
  reader names by number, and sections the reader names by their outline
  title (whole-word match of the title; a one-word title only when quoted or
  next to "section", "chapter" and the like; at most four), are sent in
  full with the first request, up to 15,000 tokens, with a line after the
  map that says so. A section too long for that is left to `read_section`.
  `SKAskAnswer.prefetchedPageIndexes` lists the pages sent whole.
- **`search_document` answers "where does X appear" completely.** Besides
  the best passages (one per matching page before a second from any page)
  its result ends with a "Search summary": every page on which the query
  occurs as written, computed over the whole text, with the number of
  occurrences; for several words, the pages that contain all of them when
  the phrase itself occurs nowhere. Before this, a word on nine pages came
  back as five passages and Claude either answered incompletely or read
  the whole document to be sure.
- **The loop** (`SKAskSession`): a response that ends with tool calls is
  answered with their results and asked again, until Claude answers.
  Limits: 6 tool rounds, about 15,000 tokens per call and 60,000 per
  question, 6 page images per question. When a limit is reached the result
  says so and the next request sends the same tools with
  `tool_choice: none`.
- **Nothing before the newest message changes within a question.** Sonnet
  5.5, Opus 5.5 and Haiku 5.5 check, on every request that sends thinking
  blocks back, that `system`, `tools` and all earlier messages are what they
  were; a mismatch can be a 400. So the first request's body is built once,
  later rounds only append, each assistant turn goes back exactly as
  received (thinking with its signature, redacted thinking, text, tool
  calls), a retry resends its round unchanged, and limits are stated in tool
  results, never by changing the system prompt or dropping `tools`. Forced
  tool choice is a 400 with adaptive thinking; only `auto` and `none` are
  used. From the second round on a top-level `cache_control` asks the API to
  cache what was already sent.
- **Citations survive.** Tool text goes back as `search_result` blocks, one
  per page, each passage a text block; citations into them come back as
  `search_result_location` and `SKAskCitationMapper` maps the cited blocks
  to a page and character range. The passages of the first request stay
  `document` blocks. Notes from the app (pages cut, pages without text,
  limits) travel in a last result titled "Note".
- **Notes are not the answer.** Text before a tool call is a progress note:
  up to 400 characters it is taken back out of the answer when the call
  starts (the bar shows `activityDescription`, "Reading pp. 12–30…",
  instead); longer text stays. If the final round has no text the notes
  stand in. Across questions nothing fetched is carried over: earlier turns
  are plain text as before.
- **Pages named outright** in the question ("pages 40-55", "p. ii"; digits
  and printed labels only) are added to the first request, which saves a
  round.
- The answer records what was fetched (`readPageIndexes`), shown as "Claude
  also read: pp. 12–30". **Passages Only** sends no map and no tools: byte
  for byte the earlier request.
- `FindAndAsk/Tests/tool-loop-shapes.md` has the exact request and stream
  shapes with the documentation rule behind each. The replay server's
  validator was written from the documentation independently, and the two
  readings were compared; where they differ the design is the stricter one.
- No test here can call the live API. `SKAskLiveCheck` (launch with
  `-SKAskLiveCheck YES`) asks six real questions through `SKAskSession`
  with the stored key against a PDF it builds in memory and prints one line
  per step; see BUILDING.md.

### Page images

Text extraction cannot convey figures, diagrams, tables, equations set as
images, or layout. So for some questions the request also carries JPEG
renderings of whole pages (`SKAskPageRenderer`: crop box, rotation applied,
white background, long edge 1400 px, about 1,500 to 2,000 visual tokens per
page). They are sent after the document blocks, each introduced by a text
block "Image of page N:", and never in earlier turns. Citations still come
only from the text passages; the model names the page in words when
something comes only from an image.

`SKAskPageImagePolicy` (pure, tested) decides which pages, at most six, sent
in page order. In the default **Automatic** mode images are attached only when:

1. the question is about something visual (figure, diagram, graph, table,
   equation, …): the reader's page and the best-ranked pages, up to four;
2. the question is about the reader's position ("this page", "this slide"):
   the reader's page;
3. a relevant page has very little text (under 500 non-whitespace
   characters: slides, title pages, full-page figures). "Relevant" means a
   page with a strong keyword match, or the page of the top-ranked passage
   when keyword search found no strong match anywhere else (the semantic
   case: "precipitation" for a "rainfall" caption). A strong keyword match
   has a BM25 score of at least half the query's best *and* at least two
   distinct significant query terms in the passage (one if the query has
   only one); single characters and one- or two-digit numbers are not
   significant, so "Figure 1" does not match a "1" in the question. Presence
   in the ranking is not enough: with semantic search every chunk of a small
   document ranks. (The first Mac run attached the chart page to an ordinary
   question over exactly such a stray "1"; the self-test's first question
   now carries SKEXPECT-NOPIX.)

Otherwise the request is exactly the text-only request. **Always** attaches
the reader's page and the best-ranked pages for every question; **Never**
attaches nothing (`SKAskPageImagesMode` in user defaults; the options menu
has the switch). The answer records which pages were shown, and the bar lists
them under the answer as links.

### The bar

```
SKAskContainerView "SKAskBar"         Auto Layout; pinned at the top by SKMainWindowController
├─ SKTopBarView "SKAskStrip"          the Find bar's own strip, loaded from FindBar.xib
│     status label (+ small spinner), field "Ask", one-segment ask/stop, Done
├─ SKAskAnswerAreaView "SKAskAnswerArea"   sibling below the strip; hidden when empty
│     scroll view with the transcript text view, bottom separator
└─ shadow view                        4 points, ignores clicks
```

- `SKMainWindowController` treats the find bar and the ask bar as one slot:
  `showTopBarController:` / `removeTopBarController:animate:restoreLayout:`
  share the slide animation, `findBarTopConstraint` and the PDF's top inset.
  Opening one bar while the other is showing swaps them; a shortcut pressed
  during a slide is remembered and applied afterwards.
- Only the strip takes space from the PDF. The answer area overlays the PDF,
  so the PDF does not re-layout while text streams. It grows downward with
  the answer up to a cap, then scrolls. The cap is a fraction of the content
  height (`+[SKAskSettings answerHeightFraction]`, default 0.18), clamped in
  points where the panel is laid out: never less than the handle's own 6 pt
  (`-[SKAskAnswerAreaView minimumHeight]`), never more than the whole area
  under the strip less the 4 pt shadow, so the handle stays inside the
  window. No text has to be readable at the minimum and no room is reserved
  for the PDF at the maximum: both ends are the reader's choice. Under 16 pt
  (the text's two insets) the scroll view is hidden, so no sliver of a line
  or scroller shows under the handle. The strip on the panel's bottom edge
  (`SKAskResizeHandle`) drags the cap; mouse-up saves it, double-click goes
  back to the default. Dragging past the end of the text stops at the text.
  Zero is not the minimum because the handle is the panel's bottom edge: a
  panel of no height could not be dragged back.
- Claude's page overlay keeps at least its 28 pt header (priority 485, above
  the 480 that holds it below the bars), so a panel dragged to the bottom
  covers the overlay instead of squeezing its content to a negative height.
- **Nothing in the bar may be able to resize the window.** A window only
  holds its size at layout priority 500, so every constraint that involves
  the answer height is either satisfiable at height 0 or has a priority below
  490. The answer height is one constraint (priority 490), written directly
  from the measured text height and never animated; `-updateAnswerArea` is
  its only writer, and the resize handle only changes the fraction that
  method reads. (The first version set
  that height at priority 750 next to a required "at most 45% of the content
  height": Auto Layout satisfied both by growing the window on every streamed
  line.)
- The transcript is rendered at most 30 times a second and only from the
  first changed character, so selections survive streaming.
  `SKAskMarkdown` renders light Markdown and places the citation marks.
- Return asks. Esc stops a streaming answer, or closes the bar when idle,
  from wherever focus is inside the bar; Done has no key equivalent, so Esc
  in the PDF never touches the bar. Page Up/Down in the field scroll the
  answer; Up/Down recall earlier questions.
- Hiding or swapping the bar does not stop an answer; it keeps streaming and
  is there when the bar comes back. A stopped answer keeps its text and
  offers "Ask Again".
- The strip is a twin of the Find bar, not a look-alike: the controller
  loads `FindBar.xib` with a private owner, takes its `SKTopBarView` and
  re-points the controls, so classes, sizes, fonts, margins and the
  localized "Done" are Find's own and stay so. The field says "Ask"; Find's
  previous/next control is cut to one segment that asks (up arrow) or stops
  (square) and is kept exactly as wide as Find's, so the field and Done sit
  where Find's do; Find's "Not found" label is the short status
  ("Reading…", "Searching…", "Thinking…", "Answering…", "Making a page…"),
  shown and hidden as Find does it. Flipping between Cmd-F and Shift-Cmd-F
  should change only the contents of the bar.
- The field's magnifier menu (its `searchMenuTemplate`, where Find keeps
  "Ignore Case") offers Copy Answer, New Conversation, the model choice,
  Page Images, Claude's Pages and "Set API Key…". There is no separate
  options button.
- A reload of the same file keeps the transcript; a different document
  clears it.
- The key lives in the login Keychain: generic password, service
  "Skim Find and Ask", account "Anthropic API Key" (`SKAskSettings`).
- The views carry `NSUserInterfaceItemIdentifier`s (`SKAskBar`, `SKAskStrip`,
  `SKAskQuestionField`, `SKAskStatusLabel`, `SKAskSpinner`,
  `SKAskAskButton` (the ask/stop control), `SKAskDoneButton`,
  `SKAskAnswerArea`, `SKAskAnswerTextView`, `SKAskResizeHandle`) that the
  self-test relies on.

### Claude's Pages

Claude can show the reader a page of its own: a diagram, a worked
derivation, a table. In code it is a *work page* (`SKAskWorkPage`); do not
confuse it with page images, which are document pages sent *to* Claude.

- **No tool.** A page is a `<skim_page title="…">…</skim_page>` section in
  the ordinary text of the reply; the system prompt explains the format
  (Markdown, LaTeX math in `$…$`/`$$…$$`, drawings in ```` ```svg ````
  fences). A client tool was the first design and was dropped: on Sonnet 5.5
  and Opus 5.5 prose written before a tool call can come back as a
  progress-update `thinking` block, which is empty under
  `display: "omitted"`, so the chat answer and its citations would vanish.
  The request therefore uses no API feature that page images did not.
- `SKAskPageSectionSplitter` (pure, incremental) splits the streamed text.
  Everything the bar sees (`SKAskAnswer.text`, citation ranges, Copy Answer)
  is the visible text; `SKAskAnswer.rawText` keeps the reply as written and
  is used only for the history, where the newest three sections stay so
  Claude can revise a page. A partial tag is never shown. A section left
  open at a normal end is a page; one cut off by `max_tokens` is not.
- The session makes the work page the moment its section closes (so it is
  typeset while the rest of the answer streams), keeps every page of the
  conversation in `workPages`, and posts
  `SKAskSessionWorkPagesDidChangeNotification` when one is added, becomes
  Ready or Failed, or the list is cleared.
- `SKAskPageTypesetter` turns the content into PDF data with a hidden
  WKWebView and the bundled `PageKit` (KaTeX, marked, DOMPurify; folder
  reference copied to `Resources/PageKit`). **The content is hostile by
  default**: it is model output, and the model has read an arbitrary PDF.
  It goes in as data, is sanitized, and runs under a strict
  Content-Security-Policy on a private URL scheme with every other load
  refused; `Tests/pagekit/run_pagekit_tests.py` (headless Chrome) and the
  self-test's `/beacon` check hold that line. Needs macOS 11; without it no
  page instructions are sent at all.
- **Figures.** Besides Markdown, KaTeX math (with `\ce{}` chemistry),
  footnotes and callout boxes, a page can hold fenced figures that a bundled
  library lays out, so Claude describes a figure instead of placing
  coordinates: ```` ```mermaid ````, ```` ```dot ```` (Graphviz, compiled to
  WebAssembly), ```` ```vega-lite ```` (charts; run with Vega's AST
  interpreter, never `eval`), ```` ```pseudocode ````, ```` ```tikz ````
  (TeX itself in WebAssembly, in a worker; TikZ, tikz-cd, pgfplots), and
  syntax colouring for any other fence language. ```` ```svg ```` stays for
  what none of them can draw. The rules (`PageKit/figures/registry.js`,
  `page.js`):
  - A library is trusted code, its input is hostile, its output is
    untrusted: every figure goes through the same sanitizer as an svg fence
    (local references only, ids prefixed per figure, CSS checked and baked
    into attributes) before it enters the page.
  - Each library's own loaders are closed (no data or image URLs, no links,
    no icon packs), and the policy is the backstop: scripts, styles, fonts,
    workers and fetches from the bundle only, no images, no `eval`
    (`'wasm-unsafe-eval'` alone), inline styles allowed because Mermaid
    measures text against its own `<style>` (with every fetch closed a style
    can only change how the page looks).
  - A figure can fail; a page cannot. A figure with an error, one whose
    library did not load, or one that runs past its budget (8 s; TikZ 15 s;
    40 s for a page) becomes a one-line note and its source. TeX is a
    programming language, so it runs in a worker that is terminated.
  - A page that uses none of this loads none of it: libraries are fetched
    lazily, per kind.
  - One look: every library is configured from the palette and type sizes in
    `page.css`; TikZ keeps Computer Modern at the size of the page's math.
  - `SKPageKit.render` reports each figure (`kind`, `ok`, `ms`, `note`);
    the report is kept on the work page (`figureReport`) and logged with
    `-SKAskDebugLog YES`. It is the only way to see, on a Mac, which step of
    a figure failed.
  - Licences: the libraries are MIT or BSD except Graphviz (EPL-1.0, inside
    viz.js) and TikZJax (GPL-3.0-or-later), which is why TikZ lives wholly
    in `PageKit/vendor/tikzjax/` with its notices: remove the folder and
    TikZ figures fall back while everything else works. Its `run-tex.js` is
    a modified copy (font tables only; `Tests/pagekit/tikz/patch_run_tex.py`).
    `PageKit/vendor/VERSIONS` lists every version and source. This matters
    if the app is ever given to anyone else.
- **Pages Only** (the fourth choice in the "Claude's Pages" menu group). The
  answer panel never opens: Claude is told to put the whole of every reply
  on one page, written as a concise, professional handout with figures only
  where they are needed; a reply without a page becomes a page made from its
  text. The page does not open by itself (the reader's choice): it is added
  to the list, and the reader goes to its row and opens it; only a page
  that is open and is written again is followed in place. Nor does the
  pane open, change its tab or select the new row in this mode, in either
  placement (outside Pages Only, a new page at the Top still brings the
  pages tab forward with its row selected). An
  error shows nothing in the bar in this mode (the reader's choice): the
  failed exchange is in the transcript, which appears when the mode is
  changed back. The transcript is written as always but not attached to the
  text view, so a streaming reply costs no layout. Nothing in the bar shows
  that a question is running either (the reader's choice: "only" means
  only): no status text, no spinner, and the Ask control never becomes
  Stop. Asking again while a question runs cancels it and sends the new
  one, which is the way to stop; a page whose section had already closed
  stays. Esc still stops a running question.
- **A page written again under the same title replaces the earlier one in
  place**, in every mode: the earlier version stays listed (`beingReplaced`)
  until the new one is typeset, then the session swaps it at the same index
  (`SKAskSessionDidReplaceWorkPageNotification`,
  `-currentVersionOfWorkPage:`). The history sent to the API keeps every
  version exactly as received.
- **Page references.** Claude writes (p. 12), (pp. 12-14); the typesetter
  resolves them against the document's printed page labels, draws them as
  quiet links and returns their rectangles (`pageLinks`, in the typeset
  page's coordinates). The overlay hit-tests those rectangles itself: no
  link annotation and no URL ever exists, so nothing can be opened outside
  the app. A click puts the page away and shows the document at that page.
  The click is tracked in the overlay PDF view's own `-mouseDown:`, the way
  `SKPDFView` tracks its clicks (the release is taken from the event queue;
  a drag past 3 pt hands the press to PDFView, which selects text), so it
  does not depend on how PDFView tracks the mouse.
- **Claude's pages are treated as pages of the document**, because every
  attempt to style them as a feature came back as "not seamless". Rows in
  the list are built from the thumbnail table's own cell and row views (same
  thumbnail, same rounded highlight, the reader's thumbnail size), with
  page-shaped thumbnails (the sheet's media box set to the document's page
  proportions from its top: a long sheet shows its top, a short one has
  white paper below, so every row has the same height). A row has no
  title: it has a number in the page column, as a document row has (1, 2,
  3, ... in the pinned list; on from the document's last page After the
  Last Page), and the title is its tool tip. Both placements make their
  cells with one method. The pinned table's columns are copies of the
  thumbnail table's, so thumbnails and numbers of the two lists line up;
  if its own clip view is narrower than that needs (its legacy scroller
  showing while the document's list has none), the thumbnail column gives
  up the difference, so the table is never wider than its clip. In that
  one case (legacy scrollers, the pinned list scrolling, the document's
  list not) the thumbnail table's scroll view keeps its scroller showing
  too (`autohidesScrollers` NO, put back to the nib's value as soon as the
  case ends), so both lists are the same width and stay in line. (Forcing
  overlay scrollers on the pinned scroll view does not hold: AppKit sets
  the style back.) The section keeps
  the padding the table's style puts above its first row and below its
  last, so with all rows showing nothing in it scrolls. The open page has
  no title bar: it is a sheet on the document view's background, with its
  page shadow, at the document's zoom; "Save as PDF…" is in the row's
  context menu. Switching is immediate and one thing is selected at a time
  across both lists. The section shows at most as many rows at once as the
  document has pages and may fill the pane (the reader's rule).
- **Where Claude's pages are listed** is the reader's choice
  (`SKAskPagesPlacement`, in the Ask options menu): At the Top (the pinned
  section of the third tab, the default) or After the Last Page. After the
  Last Page they are extra rows of the normal thumbnail table, after the
  document's last thumbnail, numbered on from its label (k+1, k+2, ... when
  that is a plain integer, else from the page count), with no title (it is
  the tool tip) and no third tab. This is the contents pane only: the
  document view, the page field and count, the Overview, printing and
  saving see the document's pages and nothing else, and no page of
  Claude's is ever part of the PDF. The thumbnail table's rows come from a
  binding (`thumbnailArrayController.contentArray` to
  `selection.thumbnails`), so in this option the binding's last key is
  changed to `askThumbnailTableContents` (the thumbnails, then one row
  object per page; KVO-dependent on `thumbnails`, so everything that
  rebuilds thumbnails brings the rows back renumbered) and changed back at
  the Top. `-isAskPageThumbnailRow:` is the one place that knows the
  mapping, and every Skim method that takes a thumbnail row has an early
  branch on it (never a page index past the document's pages). Selecting a
  row of Claude's opens its page, selecting a document row puts it away;
  adding or typesetting a page never scrolls the list, opens the pane or
  changes its tab. No rows of Claude's in presentation.
- **The left pane does not follow the document** (a change to Skim's own
  behaviour, at the reader's request): a page change selects the row but
  never scrolls the pane; `-revealCurrentPageInLeftSidePane` runs only when
  the reader opens the pane or switches tabs, and reveals the row below the
  scroll view's top inset (the pinned section), which `-scrollRowToVisible:`
  does not leave clear.
- Nothing is written to disk: a page is `NSData` that lives as long as the
  conversation. The overlay's "Save as PDF…" panel is the one exception.
- Modes (`SKAskWorkPagesMode`): Automatic, Only When Asked, Off, Pages
  Only. Off with no
  pages in the conversation gives byte-for-byte the earlier request.
- The left side pane gets a third tab (`SKSidePaneStateAskPages`, built in
  code in `SKLeftSideViewController`; the find tables moved to
  `SKLeftSideFindTableIndex`). It shows the document's real thumbnail table
  with Claude's pages pinned above it (`SKAskPagesListController`'s section,
  `SKAskPagesPinnedSection`, laid over the top of the thumbnail scroll view,
  whose top inset grows by the section's height; as many rows at a time as
  the document has pages, or the whole pane, then the section scrolls on
  its own). So the reader scrolls the document
  and clicks back and forth: a thumbnail closes an open page and goes to
  that page, a Claude row opens its page. The segment exists only while
  pages exist: it appears with the first page and goes with New
  Conversation, and the pane state can never point at a segment that is not
  there. Leaving the tab for the thumbnails or the outline removes the
  pinned rows and closes an open page. A new page selects the tab and its
  row; it does not open by itself.
- On macOS 26 the left pane is a plain split view item, not a sidebar item:
  the system draws a sidebar item as a floating rounded panel set in from
  the window, which put the pane's top bar 9 pt lower than the Find/Ask
  strip beside it. Flush, the pane's top bar and the strip are one unbroken
  band under the toolbar (same edges, same height, same style). Earlier
  systems keep the sidebar item.
- A page opens in `SKAskPageOverlayView`, on top of the PDF and under the
  bars, inside the window (`SKMainWindowController_AskPages`). It follows
  Skim's Overview: Esc or the close button dismisses it, and so does going
  somewhere in the document (a citation, a thumbnail, an outline item, a
  search result), Overview, full screen, presentation and closing the chat.
- Showing either bar (Find or Ask) opens the left pane if it is closed;
  removing the last bar closes it again only if a bar opened it and the
  reader has not toggled it since (`topBarOpenedLeftSidePane`). The two bars
  share one rule: a swap between them touches neither the pane nor that
  memory, so a pane Find opened and Ask inherited closes when Ask goes. Not
  in presentation.
- Three things the first Mac runs taught, each now guarded by the self-test:
  - `drawRect:` must fill its bounds, never the dirty rect. Since macOS 14
    views are not clipped to their bounds and the dirty rect can be larger;
    the overlay painted a grey band over the title bar.
  - A PDF view cannot be positioned before it has its size and scale. The
    overlay holds a newly shown page at its top after layout and while its
    own height changes, until the reader scrolls, presses a key or clicks.
  - The pages list decides itself what a click is (`SKAskPagesTableView`:
    mouse down and up in the same row), takes every click in the table,
    and accepts the first click on an inactive window; nothing depends on
    the table's action being sent.
- Not exercised by the self-test: the overlay's "Save as PDF…" panel, and a
  page that fails to typeset (the overlay then shows its source as text).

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

### Self-test of the running app

`SKAskSelfTest` is compiled into the app and inert unless the app is launched
with `-SKAskSelfTest YES`. It then drives the real bar through scripted
scenarios (streaming a long answer, swapping bars, resizing, errors, keys)
against `tools/sse_replay_server.py`, a local replay of the Messages API
reached through the launch argument `-SKAskTestEndpoint` (plain http to this
machine only; the real key is never read or sent in that mode). It logs view
frames in every sample, checks invariants such as "the window frame does not
change while an answer streams", and writes a few snapshots.
`tools/run-selftest.sh` runs it; CI runs it on every build and prints the
results to the job log. See `BUILDING.md`.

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
- `resource` (a directory, no other tag): copied whole into the app's
  Resources as a folder reference.

`tools/add_to_xcodeproj.py` adds the listed files to `Skim.xcodeproj`, and the
test Makefile builds from the same lists.

## Known limits

- Scanned PDFs without a text layer cannot be answered from.
- Figures, equations and tables reach the model only when page images are
  attached (see Page images); retrieval itself is still text-based, so a page
  that is only a picture is found when the reader is on it, when it is the
  top match, or when its caption matches the question.
- There is no way yet to ask about the selected text.
- What Claude fetched for one question is not carried into the next; it
  fetches again if it needs to.
- `search_document` matches words as written (no stemming: "quillworts" is
  not "quillwort"), and its first call on a very long PDF normalises every
  page once, which may be a noticeable pause.
- Claude's pages are drawn and typeset, not computed: a chart plots the
  numbers or the formula Claude wrote, nothing is calculated from the
  document. They are not kept after the window closes.
- The figure libraries were tested in Chrome; in the app only the self-test's
  `pages-figures` scenario exercises them. The published TikZ build has no
  Lua, no file output and only the packages listed in the page prompt.
- A typeset page is one continuous PDF page (612 pt wide, as tall as its
  content), which suits the screen better than a printer.
- The new strings are English only.
