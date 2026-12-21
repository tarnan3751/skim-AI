# Tool loop shapes (round 6, Pipeline's reading)

What `SKAskSession` sends and expects for a question that uses the reading
tools, with the documentation rule behind each part. Doc pages are on
platform.claude.com/docs/en/…; all were reached through web searches.
Written before the code, for comparison with the Self-test agent's
independent validator. Where this file and the code disagree, the code is
wrong.

## 1. Which requests have tools

- Reading mode **More When Needed** (default): every request of a question
  carries the same `tools` array (below) and a document map text block.
- **Passages Only**: no map, no `tools`, no `tool_choice`: byte for byte the
  round-5 request.
- `read_section` is in `tools` only when the PDF has an outline. That choice
  is made once per question, with everything else in round 1.

## 2. Round 1 (the first request of a question)

Same as round 5, plus:
- `tools`: the array below. No `tool_choice` (default `auto`; forced
  `any`/`tool` is a 400 with adaptive thinking on Sonnet 5.5 and Opus 5.5:
  agents-and-tools/tool-use/implement-tool-use, "Forcing tool use").
- The last user message starts with one text block holding the document map
  (`<document_map>…</document_map>`), then the document blocks (retrieved
  passages plus pre-fetched pages, document order), then page images (round
  3), then the question text block, as before.
- The system prompt gains one paragraph about the map and the tools. It is
  fixed for the whole question.

### Tool definitions (exact)

```json
[
  {"name": "read_pages",
   "description": "Read the text of a range of pages. ...",
   "input_schema": {"type": "object",
     "properties": {"first": {"type": "integer", "description": "..."},
                    "last":  {"type": "integer", "description": "..."}},
     "required": ["first", "last"]}},
  {"name": "read_section",
   "description": "...",
   "input_schema": {"type": "object",
     "properties": {"section": {"type": "string", "description": "..."}},
     "required": ["section"]}},
  {"name": "search_document",
   "description": "...",
   "input_schema": {"type": "object",
     "properties": {"query": {"type": "string", "description": "..."}},
     "required": ["query"]}},
  {"name": "view_page",
   "description": "...",
   "input_schema": {"type": "object",
     "properties": {"page": {"type": "integer", "description": "..."}},
     "required": ["page"]}}
]
```
Descriptions are in `SKAskDocumentTools.m`. No `strict`, no `cache_control`
on tools.

## 3. A tool round in the stream

The response streams as documented (build-with-claude/streaming; thinking
page "Streaming thinking" for `display: "omitted"`):

```
event: message_start
event: content_block_start   {"index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}
event: content_block_delta   {"index":0,"delta":{"type":"thinking_delta","thinking":""}}
event: content_block_delta   {"index":0,"delta":{"type":"signature_delta","signature":"EosnCkYI..."}}
event: content_block_stop    {"index":0}
event: content_block_start   {"index":1,"content_block":{"type":"text","text":""}}          (optional note)
event: content_block_delta   {"index":1,"delta":{"type":"text_delta","text":"Let me read the table of contents."}}
event: content_block_stop    {"index":1}
event: content_block_start   {"index":2,"content_block":{"type":"tool_use","id":"toolu_01A","name":"read_pages","input":{}}}
event: content_block_delta   {"index":2,"delta":{"type":"input_json_delta","partial_json":""}}
event: content_block_delta   {"index":2,"delta":{"type":"input_json_delta","partial_json":"{\"first\": 1,"}}
event: content_block_delta   {"index":2,"delta":{"type":"input_json_delta","partial_json":" \"last\": 3}"}}
event: content_block_stop    {"index":2}
event: message_delta         {"delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{...}}
event: message_stop
```

- Several `tool_use` blocks may come in one response
  (agents-and-tools/tool-use/parallel-tool-use: "By default, Claude may call
  multiple tools in a single response"). All are answered, in order.
- A progress-update `thinking` block may sit right before a `tool_use`
  (thinking page, "Progress updates between tool calls"); under
  `display: "omitted"` its text is empty. It is replayed like any thinking
  block.
- `redacted_thinking` blocks arrive whole in `content_block_start` (streaming
  page, "Event types") and are replayed unchanged.
- The final `input` of a `tool_use` is the concatenated `partial_json` parsed
  as an object; with no deltas it is the `input` of `content_block_start`
  (`{}`) (streaming page, "Input JSON delta").
- `stop_reason: "tool_use"` means: answer the calls and send the next round.
  Any other `stop_reason` ends the question (a `tool_use` block in a reply
  that stopped for `max_tokens` is ignored).

## 4. The follow-up request (round k ≥ 2)

Built by appending to round 1's body, never by rebuilding it
(build-with-claude/preserved-thinking/prefix-checks: "Build `system` and
`tools` once for each conversation, and send that copy every time"; "Put
every update in a new message at the end").

- `model`, `system`, `tools`, `thinking`, `output_config`, `max_tokens`,
  `stream`, and every message of round 1 (history turns, the user message with
  map, documents, images and question) are byte-for-byte as in round 1.
- Appended for each finished round, in order:
  1. `{"role": "assistant", "content": [...]}`: the response's content blocks
     exactly as received, in order, including thinking blocks with empty
     `thinking` and their `signature`, `redacted_thinking` blocks, text blocks
     (with their `citations` array when the response had one), and the
     `tool_use` blocks with `id`, `name`, `input` (prefix-checks: "Send each
     assistant turn back exactly as the API returned it, including thinking
     blocks whose text is empty"; thinking-tool-workflows: "Echo the
     assistant message exactly as received").
  2. `{"role": "user", "content": [tool_result, ...]}`: one `tool_result` per
     `tool_use` of that assistant turn, in the same order, and nothing else
     in the message (handle-tool-calls: "Tool result blocks must immediately
     follow their corresponding tool use blocks", "the `tool_result` blocks
     must come FIRST in the content array").
- Round 2 on: top-level `"cache_control": {"type": "ephemeral"}`
  (prompt-caching, automatic caching: "Add a single `cache_control` field at
  the top level of your request"; prefix-checks: `cache_control` markers
  "aren't content that Claude reads" and are not compared). Never
  block-level `cache_control`.
- The last allowed round (round 7, after 6 tool rounds, or after the reading
  budget is used up): the same `tools` plus `"tool_choice": {"type": "none"}`
  (preserved-thinking/change-tools-or-instructions: "To turn tools off for
  one request, set `tool_choice: {"type": "none"}`, and keep `tools` as it
  was"; `tool_choice` is not compared by the prefix check). The tool results
  of the round before it say that this is the last round.
- A retry of a round resends that round's request unchanged.

### tool_result contents

Text from the document (`read_pages`, `read_section`, `search_document`):
only `search_result` blocks (search-results page: "if any block in a
`tool_result` content array is a `search_result`, all of its blocks must be
`search_result`"), citations enabled on every one ("Citations are
all-or-nothing"), each content item a non-empty text block:

```json
{"type": "tool_result", "tool_use_id": "toolu_01A",
 "content": [
   {"type": "search_result", "source": "skim://page/1", "title": "Page 1",
    "content": [{"type": "text", "text": "Contents\n1 Introduction ..."},
                {"type": "text", "text": "..."}],
    "citations": {"enabled": true}},
   {"type": "search_result", "source": "skim://note", "title": "Note",
    "content": [{"type": "text", "text": "Pages 2–3 have no text layer (scanned). Use view_page to see them."}],
    "citations": {"enabled": true}}
 ]}
```
One `search_result` per page that has text, in page order; the page's text
is split into passages of a few sentences, one text block each (Claude cites
whole blocks: search-results page, "The text block is the minimal citable
unit"). A `Note` search_result, last, carries limits, left-out pages and
pages without text; the title says "Page N" for position N, with the printed
label in parentheses when it differs ("Page 5 (v)").

A call the app cannot carry out (bad page number, unknown section id, empty
query): `is_error` with a plain string (handle-tool-calls, "Handling errors
with is_error"):
```json
{"type": "tool_result", "tool_use_id": "toolu_01B", "is_error": true,
 "content": "There is no page 400: the document has pages 1 to 240."}
```

When the reading budget of the question is used up: a plain string, not an
error: `"The reading limit for this question has been reached ... Answer now with what you have."`

`view_page`: a text block naming the page, then the JPEG (handle-tool-calls:
`tool_result` content may hold `text` and `image` blocks):
```json
{"type": "tool_result", "tool_use_id": "toolu_01C",
 "content": [{"type": "text", "text": "Page 7 (vii) as an image:"},
             {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "/9j/..."}}]}
```
Page images (round 3's up-front ones plus `view_page`) are at most 6 per
question; past that, `view_page` returns a plain string saying so.

### Citations that come back

- Text from the first request's `document` blocks: `char_location` with
  `document_index` (unchanged since round 1; indices are over all `document`
  blocks of the request, and the follow-up rounds add none).
- Text from tool results: `search_result_location` with
  `search_result_index` (0-based over all `search_result` blocks in the
  request, in order of appearance across messages and tool results:
  search-results page, "Citation fields"), `start_block_index`,
  `end_block_index` (exclusive), `source`, `title`, `cited_text`. Indices
  stay valid across rounds because earlier tool results are never changed.
  A citation of the `Note` result is dropped.

## 5. One complete example (two rounds)

Round 1 request (abridged values, exact structure):
```json
{"model": "claude-sonnet-5-5", "max_tokens": 8192, "stream": true,
 "system": "<study assistant prompt>\n\n<reading paragraph>",
 "thinking": {"type": "adaptive", "display": "omitted"},
 "output_config": {"effort": "low"},
 "tools": [<the four definitions>],
 "messages": [
   {"role": "user", "content": [
     {"type": "text", "text": "<document_map>\nPages: 40 ...\n</document_map>"},
     {"type": "document", "source": {"type": "text", "media_type": "text/plain", "data": "..."},
      "title": "Page 12", "citations": {"enabled": true}},
     {"type": "text", "text": "(The reader is on page 12.)\n\nWhat is in the table of contents?"}]}]}
```
Round 1 response: thinking (signature `S1`), tool_use `toolu_01A`
`read_pages {"first": 1, "last": 3}`, `stop_reason: "tool_use"`.

Round 2 request: everything above unchanged, plus
```json
 "cache_control": {"type": "ephemeral"},
 "messages": [ <round 1 user message unchanged>,
   {"role": "assistant", "content": [
     {"type": "thinking", "thinking": "", "signature": "S1"},
     {"type": "tool_use", "id": "toolu_01A", "name": "read_pages", "input": {"first": 1, "last": 3}}]},
   {"role": "user", "content": [
     {"type": "tool_result", "tool_use_id": "toolu_01A", "content": [
       {"type": "search_result", "source": "skim://page/1", "title": "Page 1",
        "content": [{"type": "text", "text": "Contents ..."}], "citations": {"enabled": true}},
       {"type": "search_result", "source": "skim://page/2", "title": "Page 2",
        "content": [{"type": "text", "text": "..."}], "citations": {"enabled": true}}]}]}]
```
Round 2 response: text with a `search_result_location` citation
(`search_result_index` 0, blocks 0–1), `stop_reason: "end_turn"`: the
answer.
