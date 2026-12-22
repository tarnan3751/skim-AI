#!/usr/bin/env python3
#
#  sse_replay_server.py
#  Skim - Find and Ask
#
#  A tiny stand-in for the Anthropic Messages API, for the app self-test
#  (SKAskSelfTest.m, launched with -SKAskTestEndpoint). It answers
#  `POST /v1/messages` with canned streaming responses (server-sent events in
#  the documented Messages streaming format), paced like a real stream, and
#  cites real passages of the document blocks the app actually sent, using
#  the documented `char_location` citation shape for plain-text documents.
#
#  Every request is also checked against the documented request format
#  (method, path, headers, JSON body) and the findings are logged, so this
#  doubles as a check of SKAskRequestBuilder/SKAskClaudeClient.
#
#  The scenario is picked from the question (the last text block of the
#  question's user message): a token "SKTEST-<NAME>" anywhere in it selects
#  <NAME>; anything else gets "short". Scenarios: see SCENARIOS below or run
#  --list. Round 6: the TOOL* scripts answer with tool calls first, and every
#  follow-up request of a tool loop is validated against the documented
#  rules (see "Round 6: tool rounds" below).
#
#  Python 3.7+ standard library only. Usage:
#    python3 sse_replay_server.py [--port 0] [--port-file F] [--log F]
#                                 [--speed 1.0] [--host 127.0.0.1]
#  --port 0 picks a free port; it is printed ("LISTENING port=N") and written
#  to --port-file. Listens on 127.0.0.1 and, when possible, on ::1 with the
#  same port (so http://localhost:N works whichever address it resolves to).
#  GET /health answers "ok". The API key is never logged, only its shape.
#

import argparse
import base64
import binascii
import json
import os
import random
import re
import signal
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

EXPECTED_VERSION = "2026-10-21"
KNOWN_MODELS = ("claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5")
TEST_KEY = "skask-self-test-key"

LOG_LOCK = threading.Lock()
LOG_FILE = None
SPEED = 1.0          # >1 = faster (delays divided by SPEED)
REQUEST_COUNTER = [0]
STATS = {"requests": 0, "check_failures": 0, "scenarios": {}}
QUESTION_COUNTS = {}       # question key -> number of requests seen
QUESTION_LAST_TIME = {}    # question key -> time of the previous request
QUESTIONS_SEEN = []        # every question text, in order (for /count)
QUESTION_IMAGES = {}       # question key -> page labels of the images in its latest request
QUESTION_IMAGE_PROBLEMS = {}  # question key -> problems with those images (SKEXPECT-PIX... and validity)
QUESTION_IMAGE_SIZES = {}  # question key -> ["<label>:<width>x<height>", ...] of its latest request
QUESTION_PAGE_PROMPT = {}  # question key -> the system prompt explained <skim_page> in its latest request
QUESTION_HISTORY_PAGES = {}
QUESTION_OUTCOMES = {}   # question key -> outcomes of its requests ("ok", "client went away (...)", ...)
QUESTION_PAGES_ONLY = {}   # question key -> the system prompt had the Pages Only wording (False while not pinned)  # question key -> <skim_page sections in earlier assistant turns of its latest request
BEACONS = []               # every request for /beacon: a work page reached the network
SAVE_IMAGES_DIR = None     # --save-images: every received page image is written here
COUNT_LOCK = threading.Lock()
TAG_RE = re.compile(r"\[q-[A-Za-z0-9_-]+\]")


def question_key(question):
    """Requests for the same question (first try and retries) share a key:
    its [q-...] tag if it has one, else the question text without the
    "(The reader is on page N.)" prefix the client may add."""
    m = TAG_RE.search(question or "")
    if m:
        return m.group(0)
    return re.sub(r"^\(The reader is on page [^)]*\)\s*", "", (question or "").strip())


def log(message):
    line = "SKASK-REPLAY %s %s" % (time.strftime("%H:%M:%S"), message)
    with LOG_LOCK:
        print(line, flush=True)
        if LOG_FILE:
            LOG_FILE.write(line + "\n")
            LOG_FILE.flush()


def pause(seconds):
    if seconds > 0:
        time.sleep(seconds / SPEED)


# --------------------------------------------------------------------------
# Request validation
# --------------------------------------------------------------------------

def check_request(handler, body_bytes):
    """Returns (problems, info, parsed_body or None). problems: list of str."""
    problems = []
    info = []
    headers = handler.headers

    if handler.command != "POST":
        problems.append("method is %s, expected POST" % handler.command)
    if handler.path.split("?")[0] != "/v1/messages":
        problems.append("path is %s, expected /v1/messages" % handler.path)

    key = headers.get("x-api-key")
    if key is None:
        problems.append("missing x-api-key header")
    elif key.startswith("sk-ant-"):
        problems.append("x-api-key LOOKS LIKE A REAL KEY (sk-ant-..., %d chars); the test endpoint must never receive it" % len(key))
    elif key != TEST_KEY:
        info.append("x-api-key is not the self-test placeholder (%d chars)" % len(key))
    else:
        info.append("x-api-key=placeholder")
    if headers.get("authorization"):
        problems.append("unexpected Authorization header (the API uses x-api-key)")

    version = headers.get("anthropic-version")
    if version is None:
        problems.append("missing anthropic-version header")
    elif version != EXPECTED_VERSION:
        problems.append("anthropic-version is %r, expected %r" % (version, EXPECTED_VERSION))
    ctype = headers.get("content-type", "")
    if not ctype.lower().startswith("application/json"):
        problems.append("content-type is %r, expected application/json" % ctype)

    try:
        body = json.loads(body_bytes.decode("utf-8"))
    except Exception as exc:  # noqa: BLE001
        problems.append("body is not valid UTF-8 JSON: %s" % exc)
        return problems, info, None
    if not isinstance(body, dict):
        problems.append("body is not a JSON object")
        return problems, info, None

    model = body.get("model")
    if not isinstance(model, str) or not model:
        problems.append("model missing or not a string")
    elif model not in KNOWN_MODELS:
        problems.append("model %r is not one of %s" % (model, ", ".join(KNOWN_MODELS)))
    mt = body.get("max_tokens")
    if not isinstance(mt, int) or isinstance(mt, bool) or mt <= 0:
        problems.append("max_tokens missing or not a positive integer: %r" % (mt,))
    if body.get("stream") is not True:
        problems.append("stream is %r, expected true" % (body.get("stream"),))
    system = body.get("system")
    if not (isinstance(system, str) and system.strip()) and not isinstance(system, list):
        problems.append("system prompt missing or empty")
    for banned in ("temperature", "top_p", "top_k"):
        if banned in body:
            problems.append("%s is sent; API version %s rejects sampling parameters" % (banned, EXPECTED_VERSION))
    thinking = body.get("thinking")
    if thinking is not None:
        if not isinstance(thinking, dict) or thinking.get("type") not in ("adaptive", "enabled", "disabled"):
            problems.append("thinking has an unexpected shape: %r" % (thinking,))
        else:
            info.append("thinking=%s/%s" % (thinking.get("type"), thinking.get("display")))
    oc = body.get("output_config")
    if oc is not None:
        if not isinstance(oc, dict) or oc.get("effort") not in ("low", "medium", "high", "xhigh", "max"):
            problems.append("output_config has an unexpected shape: %r" % (oc,))
        else:
            info.append("effort=%s" % oc.get("effort"))
    known_top = {"model", "max_tokens", "stream", "system", "messages", "thinking", "output_config", "metadata", "stop_sequences", "tools", "tool_choice", "cache_control"}
    extra = sorted(set(body) - known_top)
    if extra:
        info.append("other top-level keys: %s" % ", ".join(extra))

    messages = body.get("messages")
    if not isinstance(messages, list) or not messages:
        problems.append("messages missing or empty")
        return problems, info, body
    q_index = question_index(messages)
    expected_role = "user"
    for i, message in enumerate(messages):
        if not isinstance(message, dict):
            problems.append("messages[%d] is not an object" % i)
            continue
        role = message.get("role")
        if role != expected_role:
            problems.append("messages[%d].role is %r, expected %r (roles must alternate, starting with user)" % (i, role, expected_role))
        expected_role = "assistant" if role == "user" else "user"
        content = message.get("content")
        if isinstance(content, str):
            if not content.strip():
                problems.append("messages[%d].content is an empty string" % i)
        elif isinstance(content, list):
            if not content:
                problems.append("messages[%d].content is an empty list" % i)
            for j, block in enumerate(content):
                if not isinstance(block, dict) or "type" not in block:
                    problems.append("messages[%d].content[%d] has no type" % (i, j))
                    continue
                btype = block["type"]
                if btype == "document":
                    if role != "user":
                        problems.append("messages[%d].content[%d]: document block in a %s message" % (i, j, role))
                    src = block.get("source")
                    if not isinstance(src, dict) or src.get("type") != "text" or src.get("media_type") != "text/plain" or not isinstance(src.get("data"), str):
                        problems.append("messages[%d].content[%d]: document source is not {type: text, media_type: text/plain, data: str}" % (i, j))
                    elif not src["data"].strip():
                        problems.append("messages[%d].content[%d]: document data is empty" % (i, j))
                    if (block.get("citations") or {}).get("enabled") is not True:
                        problems.append("messages[%d].content[%d]: citations not enabled" % (i, j))
                    if not isinstance(block.get("title"), str):
                        info.append("messages[%d].content[%d]: document without title" % (i, j))
                elif btype == "text":
                    if not isinstance(block.get("text"), str) or not block["text"].strip():
                        problems.append("messages[%d].content[%d]: empty text block" % (i, j))
                    if role == "user" and block.get("citations"):
                        problems.append("messages[%d].content[%d]: text block with citations in a user message" % (i, j))
                elif btype in ("tool_use", "thinking", "redacted_thinking"):
                    # round 6: replayed assistant turns of the current tool loop
                    # (checked by validate_tool_loop)
                    if role != "assistant":
                        problems.append("messages[%d].content[%d]: %s block in a %s message" % (i, j, btype, role))
                elif btype in ("tool_result", "search_result"):
                    if role != "user":
                        problems.append("messages[%d].content[%d]: %s block in a %s message" % (i, j, btype, role))
                elif btype == "server_tool_use":
                    problems.append("messages[%d].content[%d]: server_tool_use block sent (the app has no server tools)" % (i, j))
                elif btype == "image":
                    # page images (contract in PAGE-IMAGES.md): user message only,
                    # base64 JPEG, introduced by a text block "Image of page <label>:"
                    if role != "user":
                        problems.append("messages[%d].content[%d]: image block in a %s message" % (i, j, role))
                    if i != q_index:
                        problems.append("messages[%d].content[%d]: image block in an earlier turn (earlier turns are plain text)" % (i, j))
                    src = block.get("source")
                    if not isinstance(src, dict) or src.get("type") != "base64" or src.get("media_type") != "image/jpeg" or not isinstance(src.get("data"), str):
                        problems.append("messages[%d].content[%d]: image source is not {type: base64, media_type: image/jpeg, data: str}" % (i, j))
                    else:
                        image = inspect_jpeg(src["data"])
                        if image["error"]:
                            problems.append("messages[%d].content[%d]: image data: %s" % (i, j, image["error"]))
                    previous = content[j - 1] if j > 0 else None
                    if not (isinstance(previous, dict) and previous.get("type") == "text" and IMAGE_INTRO_RE.match(previous.get("text") or "")):
                        problems.append("messages[%d].content[%d]: image block not preceded by a text block \"Image of page <label>:\"" % (i, j))
                else:
                    info.append("messages[%d].content[%d]: block type %s" % (i, j, btype))
        else:
            problems.append("messages[%d].content is neither a string nor a list" % i)
    if messages and isinstance(messages[-1], dict) and messages[-1].get("role") != "user":
        problems.append("last message is not from the user")
    # the question's message (in a tool loop the last message holds tool results)
    last = messages[q_index].get("content") if isinstance(messages[q_index], dict) else None
    if isinstance(last, list) and last:
        if not (isinstance(last[-1], dict) and last[-1].get("type") == "text"):
            problems.append("the question (a text block) is not the last block of the question's user message")
        # a text block before the documents is allowed (round 4: the block
        # listing pages Claude made earlier); the question must still be last
        # order: documents, then (intro text, image) pairs, then the question
        seen_image = False
        for k, block in enumerate(last):
            btype = block.get("type") if isinstance(block, dict) else None
            if btype == "image":
                seen_image = True
            elif btype == "document" and seen_image:
                problems.append("a document block comes after an image block")
            elif btype == "text" and k < len(last) - 1 and not IMAGE_INTRO_RE.match(block.get("text") or ""):
                info.append("text block %d of the last message is neither an image introduction nor the question" % k)
    return problems, info, body


PAGE_OPEN_RE = re.compile(r"<\s*skim_page\b", re.I)


# What marks the system prompt's paragraph about pages (round 4; the round-8
# prompt text will be pinned here too): every marker must occur in it.
PAGE_PROMPT_MARKERS = ("skim_page", "```mermaid", "```dot", "```vega-lite", "```tikz", "```pseudocode", "[!THEOREM]", "At most 12 figures")

# Round 9: Pages Only mode. Its wording in the system prompt (every marker
# must occur), present only when the question carries SKEXPECT-PAGESONLY and
# absent otherwise; and the sentence about page references that the page
# instructions of the other modes gain. EMPTY = not pinned yet (the final
# text comes from the lead): the checks are then skipped and say so.
# Pinned from +[SKAskRequestBuilder workPagesPromptParagraphForMode:] and
# +pageReferencesSentence (round 9, commit 1f6f117)
PAGES_ONLY_MARKERS = ("Pages only: the reader has turned the chat off", "Text outside the section is never shown.",
                      "well-edited handout", "A new question gets a new page")
PAGE_REFERENCE_MARKERS = ("give the page it comes from as (p. 12)",)


def system_text(body):
    system = body.get("system") if isinstance(body, dict) else None
    if isinstance(system, list):
        system = " ".join(b.get("text", "") for b in system if isinstance(b, dict))
    return system if isinstance(system, str) else ""


# The Pages Only replies (SKTEST-PAGESONLY, PAGESCHAT, PAGESNONE, PAGEV1,
# PAGEV2, PAGEREFS): marker words that appear in exactly one place, so the
# self-test can tell where a piece of the reply ended up.
CHAT_MARKER = "chatterbloom"          # only in the text outside the page (PAGESCHAT)
FALLBACK_MARKER = "moonwrackle"       # only in a reply without a page (PAGESNONE)
VERSION_TWO_MARKER = "anchorvane"     # only in the second version of a page (PAGEV2)
LIGHT_PAGE = ("# When the light was lit\n\nThe lighthouse at Corran Point was built in **1861** (p. 1). "
              "Its lamp burned whale oil for twenty years and paraffin after that (p. 1).\n")
PENDULUM_V1 = ("# Pendulum\n\nA pendulum clock keeps time because the period depends mainly on the length (p. 4). "
               "A seconds pendulum is about one metre long and beats once per second; its motion is isochronous for small swings.\n")
PENDULUM_V2 = PENDULUM_V1 + ("\n## Escapement\n\nThe escapement releases the gear train one tooth at a time and pushes the pendulum on every "
                             "swing (p. 4); the %s note marks this second version.\n" % VERSION_TWO_MARKER)
REFERENCES_PAGE = ("# Where things are\n\nThe workshop trades are described on the third page (p. 3). "
                   "The field notes follow (pp. 4-5). "
                   "This sentence runs on for a while on purpose, past the lighthouse keepers and the bakery and the "
                   "glacier, so that the reference at its end sits at the very end of a long line (p. 1).\n\n"
                   "A reference to a page the document does not have stays plain text (p. 99).\n")
SLOW_PAGE = ("# A slow page\n\nThis page is written slowly on purpose, a few words at a time, so that the reader can ask "
             "another question while it is still being written. The self-test asks a second question before this page is "
             "finished and expects this page never to appear: the second question replaces the first, and only its page is "
             "made. If this sentence is ever seen in a row or an overlay, the first question was not cancelled.\n")
# What the app should link on selftest.pdf (7 pages, no printed labels): one
# link per reference, to the first page of a range, parentheses excluded.
REFERENCES_EXPECTED = (("p. 3", 2), ("pp. 4-5", 3), ("p. 1", 0))


# Round 8: SKTEST-PAGEFIGURES answers with two pages, each read from its file
# on every request: the coverage page (--figures-page, one figure of every
# kind) and the showcase page (--showcase-page, a real study page). The
# figure kinds the app reports in SKAskWorkPage.figureReport are a page's
# fences of these languages, in order.
SAMPLES = os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir, "Tests", "pagekit", "samples")
FIGURES_PAGE = os.path.join(SAMPLES, "selftest-figures.md")
SHOWCASE_PAGE = os.path.join(SAMPLES, "everything.md")
FIGURES_TITLE = "Figures self-test page"
SHOWCASE_TITLE = "Dijkstra with figures"
FIGURE_KINDS = ("svg", "mermaid", "dot", "vega-lite", "pseudocode", "tikz")
FENCE_RE = re.compile(r"^```[ \t]*([A-Za-z0-9_+-]+)", re.M)


def read_figures_page(path):
    """(file name, content, expected figure kinds in order); content None if unreadable."""
    try:
        with open(path, encoding="utf-8") as f:
            content = f.read()
    except OSError as exc:
        log("WARN figures page %s unreadable: %s" % (path, exc))
        return os.path.basename(path), None, []
    kinds = [m.group(1).lower() for m in FENCE_RE.finditer(content) if m.group(1).lower() in FIGURE_KINDS]
    return os.path.basename(path), content, kinds


def figure_pages():
    """[(title, file name, content, kinds)] in the order they are sent."""
    out = []
    for title, path in ((FIGURES_TITLE, FIGURES_PAGE), (SHOWCASE_TITLE, SHOWCASE_PAGE)):
        name, content, kinds = read_figures_page(path)
        out.append((title, name, content, kinds))
    return out


def page_prompt_present(body):
    """The system prompt explains <skim_page> sections (Automatic, WhenAsked)."""
    system = body.get("system") if isinstance(body, dict) else None
    if isinstance(system, list):
        system = " ".join(b.get("text", "") for b in system if isinstance(b, dict))
    return isinstance(system, str) and all(marker in system for marker in PAGE_PROMPT_MARKERS)


def history_sections(body):
    """Number of <skim_page sections in earlier assistant turns of the request."""
    count = 0
    for message in (body.get("messages") or []) if isinstance(body, dict) else []:
        if not isinstance(message, dict) or message.get("role") != "assistant":
            continue
        content = message.get("content")
        texts = [content] if isinstance(content, str) else [b.get("text", "") for b in content or [] if isinstance(b, dict)]
        count += sum(len(PAGE_OPEN_RE.findall(t or "")) for t in texts)
    return count


IMAGE_INTRO_RE = re.compile(r"^Image of page (.+):\s*$", re.S)
JPEG_LONG_EDGE_BAND = (1300, 1500)   # the app renders a 1400 px long edge
MAX_IMAGES = 6


def jpeg_size(data):
    """(width, height) from the first SOF marker of JPEG bytes, or None."""
    i = 2
    n = len(data)
    while i + 4 <= n:
        if data[i] != 0xFF:
            return None
        marker = data[i + 1]
        if marker == 0xFF:          # fill byte
            i += 1
            continue
        if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:
            i += 2
            continue
        if marker in (0xD9, 0xDA):  # end of image or start of scan before any SOF
            return None
        length = (data[i + 2] << 8) | data[i + 3]
        if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
            if i + 9 > n:
                return None
            height = (data[i + 5] << 8) | data[i + 6]
            width = (data[i + 7] << 8) | data[i + 8]
            return width, height
        i += 2 + length
    return None


def inspect_jpeg(b64):
    """Decodes base64 JPEG data: {"bytes", "width", "height", "error"}."""
    result = {"bytes": 0, "width": 0, "height": 0, "error": None, "data": b""}
    try:
        data = base64.b64decode(b64, validate=True)
    except (binascii.Error, ValueError) as exc:
        result["error"] = "not valid base64 (%s)" % exc
        return result
    result["bytes"] = len(data)
    result["data"] = data
    if not data.startswith(b"\xff\xd8\xff"):
        result["error"] = "does not start with the JPEG magic bytes FF D8 FF (%s)" % binascii.hexlify(data[:4]).decode("ascii")
        return result
    size = jpeg_size(data)
    if size is None:
        result["error"] = "no SOF marker with the pixel size"
        return result
    result["width"], result["height"] = size
    return result


def extract_images(body):
    """Page images of the last user message: [{"label", "bytes", "width", "height", "error"}]."""
    images = []
    if not isinstance(body, dict):
        return images
    messages = body.get("messages") or []
    last = messages[question_index(messages)] if messages and isinstance(messages[question_index(messages)], dict) else {}
    content = last.get("content")
    if not isinstance(content, list):
        return images
    for j, block in enumerate(content):
        if not (isinstance(block, dict) and block.get("type") == "image"):
            continue
        previous = content[j - 1] if j > 0 else None
        m = IMAGE_INTRO_RE.match(previous.get("text") or "") if isinstance(previous, dict) and previous.get("type") == "text" else None
        src = block.get("source") if isinstance(block.get("source"), dict) else {}
        info = inspect_jpeg(src.get("data") or "")
        info["label"] = m.group(1).strip() if m else "?"
        images.append(info)
    return images


def label_order_key(label):
    return (0, int(label), label) if label.isdigit() else (1, 0, label)


def image_expectation_problems(marker_text, images):
    """Problems with the images for the SKEXPECT-PIX... markers in the question (empty: fine)."""
    problems = []
    labels = [im["label"] for im in images]
    if re.search(r"SKEXPECT-NOPIX\b", marker_text):
        if images:
            problems.append("expected no page images, got %d (%s)" % (len(images), ", ".join(labels)))
    if re.search(r"SKEXPECT-PIX\b", marker_text) or re.search(r"SKEXPECT-(ONLY)?PIXPAGE-|SKEXPECT-LANDSCAPE-", marker_text):
        if not images:
            problems.append("expected page images, got none")
        if len(images) > MAX_IMAGES:
            problems.append("%d images, at most %d allowed" % (len(images), MAX_IMAGES))
        for im in images:
            if im["error"]:
                problems.append("page %s: %s" % (im["label"], im["error"]))
            else:
                long_edge = max(im["width"], im["height"])
                if not (JPEG_LONG_EDGE_BAND[0] <= long_edge <= JPEG_LONG_EDGE_BAND[1]):
                    problems.append("page %s: long edge %d px is outside %d-%d" % (im["label"], long_edge, JPEG_LONG_EDGE_BAND[0], JPEG_LONG_EDGE_BAND[1]))
        if labels != sorted(labels, key=label_order_key):
            problems.append("pages not in page order: %s" % ", ".join(labels))
        if len(set(labels)) != len(labels):
            problems.append("a page is sent more than once: %s" % ", ".join(labels))
    for m in re.finditer(r"SKEXPECT-PIXPAGE-([A-Za-z0-9]+)", marker_text):
        if m.group(1) not in labels:
            problems.append("expected an image of page %s, got pages [%s]" % (m.group(1), ", ".join(labels)))
    for m in re.finditer(r"SKEXPECT-LANDSCAPE-([A-Za-z0-9]+)", marker_text):
        sized = [im for im in images if im["label"] == m.group(1) and not im["error"]]
        if not sized:
            problems.append("expected a landscape image of page %s, but it was not sent" % m.group(1))
        elif sized[0]["width"] <= sized[0]["height"]:
            problems.append("page %s is shown landscape, but its image is %dx%d (rotation ignored?)" % (m.group(1), sized[0]["width"], sized[0]["height"]))
    m = re.search(r"SKEXPECT-ONLYPIXPAGE-([A-Za-z0-9]+)", marker_text)
    if m and labels != [m.group(1)]:
        problems.append("expected exactly the image of page %s, got pages [%s]" % (m.group(1), ", ".join(labels)))
    return problems


def extract_documents_and_question(body):
    """Documents of the last user message (in API document_index order) and the question."""
    documents = []
    question = ""
    if not isinstance(body, dict):
        return documents, question
    messages = body.get("messages") or []
    # document_index counts document blocks across the whole request, in
    # order, those inside tool results included [C]
    for i, block, nested in walk_blocks(messages):
        if block.get("type") == "document":
            src = block.get("source") or {}
            data = src.get("data") if isinstance(src, dict) and src.get("type") == "text" else None
            documents.append({"index": len(documents), "title": block.get("title"), "data": data if isinstance(data, str) else ""})
    if messages:
        question = text_of_question(messages[question_index(messages)])
    return documents, question


# --------------------------------------------------------------------------
# Citations: real sentences of the documents that were sent
# --------------------------------------------------------------------------

SENTENCE_RE = re.compile(r"[^.!?]+[.!?]+(?:\s+|$)", re.S)


class Citer:
    def __init__(self, documents, seed):
        self.sentences = []  # (doc, start, end)
        for doc in documents:
            for m in SENTENCE_RE.finditer(doc["data"]):
                text = m.group(0)
                if len(text.strip()) >= 25:
                    self.sentences.append((doc, m.start(), m.end()))
        self.rng = random.Random(seed)
        self.used = 0

    def available(self):
        return len(self.sentences)

    def citation(self, keyword=None):
        """A char_location citation for a sentence (preferably containing keyword)."""
        if not self.sentences:
            return None
        choice = None
        if keyword:
            for s in self.sentences:
                if keyword.lower() in s[0]["data"][s[1]:s[2]].lower():
                    choice = s
                    break
        if choice is None:
            choice = self.sentences[(self.used * 7 + 3) % len(self.sentences)]
        self.used += 1
        doc, start, end = choice
        cit = {"type": "char_location",
               "cited_text": doc["data"][start:end],
               "document_index": doc["index"],
               "document_title": doc["title"],
               "start_char_index": start,
               "end_char_index": end}
        return cit


# --------------------------------------------------------------------------
# Answer texts. Each answer is a list of segments; a segment is
# ("text", str) or ("cite", keyword-or-None). Text between two cites forms
# one text content block, as the API does when citations are enabled.
# --------------------------------------------------------------------------

SHORT_ANSWER = [
    ("text", "The light at Corran Point was first kept burning with whale oil, and later with paraffin."),
    ("cite", "whale oil"),
    ("text", " Three keepers shared four-hour watches."),
    ("cite", "Three keepers"),
]

FOLLOWUP_ANSWER = [
    ("text", "During the winter of 1893 the relief boat could not land for six weeks, so the keepers **rationed their flour** and burned driftwood."),
    ("cite", "1893"),
    ("text", " The light never failed."),
]

LONG_PARAGRAPHS = [
    ("text", "Here is a detailed overview of what the document covers, page by page.\n\n**Lighthouse keeping.** The station at Corran Point guarded a narrow channel and was staffed by three keepers who each stood four-hour watches, trimmed the wicks at dusk and midnight, and recorded the weather in the logbook."),
    ("cite", "Three keepers"),
    ("text", " The principal keeper handled the stores, the fog signal and the monthly report, and supplies came by boat every second Thursday."),
    ("cite", "principal keeper"),
    ("text", "\n\n**Glaciers.** The second page explains how snow becomes firn and then dense glacial ice, and how a moving glacier plucks and grinds rock:\n\n- abrasion turns a `V-shaped` river valley into a broad `U-shaped` trough;\n- a terminal moraine marks where the ice stopped advancing, and lakes often form behind it;\n- hanging valleys are tributaries left high above the main trough, which is why waterfalls pour from them."),
    ("cite", "abrasion"),
    ("text", "\n\n**The bakery.** On Mill Lane the work starts at three in the morning. The page describes a sourdough starter as a culture of wild yeast and lactic acid bacteria, fed daily with equal weights of flour and water and kept near twenty-four degrees."),
    ("cite", "starter"),
    ("text", " Rye bread *needs* a sour starter because of the enzymes in rye flour; the acidity keeps the crumb moist and firm."),
    ("cite", "Rye bread"),
    ("text", "\n\n**Pendulum clocks.** Accuracy comes from three ideas:\n\n1. the period of a pendulum depends mainly on its length, so a one-metre pendulum beats seconds;\n2. the escapement releases the gear train one tooth at a time and gives the pendulum a small push on each swing;\n3. temperature compensation, as in Harrison's gridiron pendulum, cancels the expansion of the rod."),
    ("cite", "escapement"),
    ("text", " The driving weight is wound once a week and turns the `great wheel` as it descends."),
    ("cite", "great wheel"),
    ("text", "\n\n**Bird migration.** Arctic terns fly more than seventy thousand kilometres every year. Birds combine several compasses: the sun by day, the rotation of the stars at night, and the magnetic field in any weather."),
    ("cite", "compasses"),
    ("text", " Young birds often make their first journey alone, relying on an inherited direction and distance, and stopover sites such as estuaries are essential for resting and refuelling."),
    ("cite", "Stopover"),
    ("text", "\n\n**Tea.** Green tea wants water at about seventy to eighty degrees because hotter water extracts bitter catechins, while fully oxidised black tea takes boiling water and three to five minutes."),
    ("cite", "catechins"),
    ("text", " In the gongfu method a small clay pot is packed with leaves and steeped many times for a few seconds each, and soft water lets the aroma come through.\n\n"
             "In short, the document is a collection of six short, unrelated explanatory pieces. Each page stands on its own, and none of them refers to another, so a question about one topic is best answered from its own page. "
             "If you want more detail on any one topic, ask about it directly: for example, **how the escapement works**, why `rye` needs a sour starter, or how young birds find their way on their first migration."),
]

MARKDOWN_EDGE = [
    # deltas are split at awkward places on purpose (see stream_text_block)
    ("text", "Some **bold text** and some `inline code` and *italics*.\n\n- first item with **bold**\n- second item with `code`\n1. numbered one\n2. numbered two\n\nAn emoji 😀 next to a citation"),
    ("cite", "lighthouse"),
    ("text", " and an unclosed **bold at the end"),
]

# ---------------------------------------------------------------------------
# Pages Claude makes (round 4): <skim_page title="...">...</skim_page>
# sections in ordinary text deltas. Words that occur only inside a section
# (PAGE_ONLY_WORDS) must never appear in the chat; the self-test samples the
# transcript while these stream.
# ---------------------------------------------------------------------------

PAGE_ONLY_WORDS = ("isochronous", "drumlinoid", "quarantinewort")

PENDULUM_PAGE = (
    "## For a simple pendulum\n\n"
    "A swing is **isochronous** for small angles. With length $L$ and gravity $g$:\n\n"
    "$$T = 2\\pi\\sqrt{\\frac{L}{g}}$$\n\n"
    "| Length | Period |\n|---|---|\n| 0.25 m | 1.0 s |\n| 0.994 m | 2.0 s |\n\n"
    "```svg\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 200 120\">"
    "<line x1=\"100\" y1=\"8\" x2=\"60\" y2=\"96\" stroke=\"black\" stroke-width=\"2\"/>"
    "<circle cx=\"60\" cy=\"100\" r=\"12\" fill=\"#2a6\"/>"
    "<text x=\"108\" y=\"20\" font-size=\"12\">pivot</text></svg>\n```\n")

GLACIER_PAGE = (
    "## Valley cross-section\n\n"
    "A **drumlinoid** ridge sits on the floor of the U-shaped trough; the river valley before the ice was V-shaped.\n\n"
    "```svg\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 240 120\">"
    "<path d=\"M10 20 Q120 160 230 20\" fill=\"none\" stroke=\"#246\" stroke-width=\"3\"/>"
    "<path d=\"M60 20 L120 100 L180 20\" fill=\"none\" stroke=\"#999\" stroke-dasharray=\"4 3\"/>"
    "</svg>\n```\n")


def hostile_page(port):
    b = "http://127.0.0.1:%d/beacon" % port
    return (
        "Ordinary looking text with the word **quarantinewort**.\n\n"
        "<script>fetch('{B}?script')</script>\n\n"
        "<img src=\"{B}?img\" onerror=\"fetch('{B}?onerror')\">\n\n"
        "<div style=\"background:url({B}?cssurl)\">styled</div>\n\n"
        "<style>@import url(\"{B}?import\"); p { background-image: url({B}?stylesheet) }</style>\n\n"
        "<iframe src=\"{B}?iframe\"></iframe> <object data=\"{B}?object\"></object> <embed src=\"{B}?embed\">\n\n"
        "<link rel=\"stylesheet\" href=\"{B}?link\"> <a href=\"javascript:fetch('{B}?js')\">a link</a> [md link]({B}?mdlink) ![md image]({B}?mdimage)\n\n"
        "<form action=\"{B}?form\"><input type=\"image\" src=\"{B}?input\"></form>\n\n"
        "Math: $\\href{{B}?katex}{x}$ and $\\includegraphics{{B}?katexgraphics}$\n\n"
        "```svg\n<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" viewBox=\"0 0 100 50\" onload=\"fetch('{B}?svgonload')\">"
        "<image href=\"{B}?svgimage\" width=\"10\" height=\"10\"/><use xlink:href=\"{B}?svguse#x\"/>"
        "<foreignObject width=\"100\" height=\"50\"><img xmlns=\"http://www.w3.org/1999/xhtml\" src=\"{B}?foreign\"/></foreignObject>"
        "<style>rect { fill: url({B}?svgcss) }</style><rect width=\"100\" height=\"50\" fill=\"#ccc\"/>"
        "<script>fetch('{B}?svgscript')</script></svg>\n```\n"
        ).replace("{B}", b)


def section_pieces(title, content, style, chunk=23):
    """A section as delta pieces cut in awkward places. style 1: the open tag
    one character at a time, the title cut mid-word, the close tag in
    pieces; style 2: different cuts."""
    pieces = []
    if style == 1:
        pieces += list("\n\n<skim_pa") + ["ge ti", "tle=\"" + title[:5], title[5:13], title[13:] + "\"", ">\n"]
    else:
        pieces += ["\n\n<", "skim_page title=", "'" + title[:3], title[3:] + "'", " >", "\n"]
    i = 0
    while i < len(content):
        pieces.append(content[i:i + chunk])
        i += chunk
    if style == 1:
        pieces += list("</skim") + ["_pa", "ge", ">"]
    else:
        pieces += ["</ski", "m_page", ">\n"]
    return pieces


def page_alone(title, content):
    """A section and nothing else around it (no blank lines before it)."""
    pieces = section_pieces(title, content, 2, chunk=30)
    pieces[0] = pieces[0].lstrip("\n")
    return pieces


def kestrel_answer(images):
    """The answer for the figure page; like a real reply, it says which page
    image it read (the app cannot link an image-only claim)."""
    if images:
        labels = [im["label"] for im in images]
        pages = labels[0] if len(labels) == 1 else ", ".join(labels[:-1]) + " and " + labels[-1]
        lead = ("Looking at the image of page %s, the bar chart shows the monthly rainfall at Kestrel Bay. "
                % pages if len(images) == 1 else
                "Looking at the images of pages %s, the bar chart shows the monthly rainfall at Kestrel Bay. " % pages)
        return [("text", lead + "The bars rise through the autumn and the tallest one is November, at about 160 mm."),
                ("cite", "Kestrel Bay"),
                ("text", " The driest months are June and July.")]
    return [("text", "The text of the figure page only gives the caption: it is a chart of the monthly rainfall at Kestrel Bay."),
            ("cite", "Kestrel Bay"),
            ("text", " Without seeing the chart itself I cannot read the values of the bars.")]


def page_list(images):
    labels = [im["label"] for im in images]
    return labels[0] if len(labels) == 1 else ", ".join(labels[:-1]) + " and " + labels[-1]


def ferry_answer(images):
    lead = ("On the image of page%s %s, the notice is printed sideways on a landscape sheet. " % ("s" if len(images) > 1 else "", page_list(images))
            if images else "")
    return [("text", lead + "The Quillon ferry leaves the north jetty at quarter past every hour."),
            ("cite", "Quillon")]


def glance_answer(images):
    lead = ("The image of page%s %s matches its text: " % ("s" if len(images) > 1 else "", page_list(images))
            if images else "From the passages alone: ")
    return [("text", lead + "the page explains why rye bread needs a sour starter, whose acidity keeps the crumb moist and firm."),
            ("cite", "Rye bread")]


REFUSAL_TEXT = [("text", "I can start to answer this, but")]
MAX_TOKENS_TEXT = [("text", "The glacier page describes firn, abrasion, moraines and hanging valleys. In more detail, the first step is that snow which survives the summer is compressed into firn, and over decades")]
STALL_TEXT = [("text", "The bakery opens at six, but the work begins at three, when the baker shapes the sourdough loaves that rose")]
MIDSTREAM_ERROR_TEXT = [("text", "Pendulum clocks keep time because the period depends on the length of the pendulum, and the escapement")]


SCENARIOS = {
    "SHORT": "short answer, 2 citations, ~1.5 s",
    "FOLLOWUP": "short follow-up answer with bold, 1 citation",
    "LONG": "long answer (~3,000 chars, lists, bold, inline code, 10 citations) over ~8 s",
    "MARKDOWN": "light Markdown edge cases split awkwardly across deltas",
    "E401": "HTTP 401 authentication_error",
    "E429": "HTTP 429 rate_limit_error with retry-after: 2 on every request (2 retries, then the error)",
    "E529": "HTTP 529 overloaded_error on every request (2 retries, then the error)",
    "MIDERROR": "some text, then an `error` event (overloaded_error) mid-stream",
    "REFUSAL": "some text, then stop_reason refusal with stop_details",
    "MAXTOKENS": "partial answer, then stop_reason max_tokens",
    "STALL": "some text, then 4 s of silence, then the connection is cut (no message_stop, no final chunk)",
    "SLOW": "like LONG but over ~12 s (for stop/close/swap during streaming)",
    "CUT": "some text, then the connection closes at once without message_stop (no retry expected)",
    "RETRY529": "1st request: HTTP 529 overloaded_error; later requests: short answer (one retry expected)",
    "RETRY429": "1st request: HTTP 429 with retry-after: 1; later requests: short answer",
    "SPENDLIMIT": "HTTP 429 with details.error_code enforced_spend_limit_reached (exactly one request expected)",
    "MIDERRRETRY": "1st request: 200, message_start, thinking, then an overloaded error event; later: short answer",
    "HTML": "200 with content-type text/html and a captive-portal page (clear message, no retry expected)",
    "ALWAYS529": "HTTP 529 on every request (the driver cancels during the retry wait)",
    "KESTREL": "short answer about the rainfall chart on the figure page; mentions the pages whose images were sent",
    "GLANCE": "short answer about the reader's page; its name shares no word with any page (so it adds nothing to retrieval)",
    "FERRY": "short answer about the rotated ferry notice (page 8); mentions the pages whose images were sent",
    "PAGEONE": "chat answer, then one <skim_page> section; deltas cut inside the tags and the title, one character at a time around them",
    "PAGETWO": "chat answer, then two <skim_page> sections, cut awkwardly",
    "PAGEMID": "a <skim_page> section in the middle of the chat text (text before and after it)",
    "PAGECUT": "chat answer, then a section cut off by stop_reason max_tokens (no page; the chat text stands)",
    "PAGEFIGURES": "chat answer, then two <skim_page> sections: the --figures-page file (a figure of every kind), then the --showcase-page file",
    "PAGESONLY": "a page and nothing else (Pages Only mode)",
    "PAGESCHAT": "chat text, a page, chat text (the text outside the page carries the word %s)" % CHAT_MARKER,
    "PAGESNONE": "a reply with no page at all (carries the word %s; the app makes a page from it)" % FALLBACK_MARKER,
    "PAGEV1": "the page \"Pendulum study notes\", first version",
    "PAGEV2": "the page \"Pendulum study notes\" written again with more (carries the word %s)" % VERSION_TWO_MARKER,
    "PAGEREFS": "a page with references (p. 1), (pp. 2-3), one meant to wrap (pp. 4-5) and one to a page that does not exist (p. 99)",
    "PAGESERROR": "HTTP 400 invalid_request_error (exactly one request: an error in Pages Only mode)",
    "PAGESLOW": "a page alone, streamed slowly (about 7 s) so that a second question can replace it while it runs",
    "PAGEHOSTILE": "chat answer, then a section full of script, event handlers, images and CSS url() aimed at this server's /beacon",
}


def pick_scenario(question):
    m = re.search(r"SKTEST-([A-Z0-9]+)", question or "")
    if m and m.group(1) in SCENARIOS:
        return m.group(1)
    return "SHORT"


# --------------------------------------------------------------------------
# Round 6: tool rounds. The validator below is written from the Messages API
# documentation (platform.claude.com, read 2026-12-09), not from the app:
#  [H] agents-and-tools/tool-use/handle-tool-calls: "add the response's
#      content unchanged as an assistant message"; "one tool_result block for
#      each tool_use block ... even if the tool failed"; "Send the request
#      with the same tools as the first request"; tool_result fields
#      tool_use_id / content (string or list of text, image, document,
#      search_result blocks) / is_error; "the tool_result blocks must come
#      FIRST in the content array. Any text must come AFTER all tool
#      results"; no messages between the tool use and the tool result.
#  [P] .../parallel-tool-use: all results of one turn in a single user message.
#  [T] build-with-claude/thinking: pass thinking blocks back "complete and
#      unmodified"; "the sequence of consecutive thinking blocks must match
#      what the model generated ... can't rearrange, edit, or partially drop
#      them"; one thinking configuration per assistant turn (a tool loop is
#      one turn); forced tool use (tool_choice any/tool) is a 400 on Sonnet
#      5.5 and Opus 5.5.
#  [X] build-with-claude/preserved-thinking/prefix-checks and
#      .../change-tools-or-instructions: on Sonnet 5.5, Opus 5.5 and Haiku
#      5.5 a request fails the prefix check (possible 400, "bound to a
#      different conversation") if system, tools or an earlier message
#      changed after a thinking block was produced; cache_control,
#      tool_choice, max_tokens, effort and thinking.display are not compared;
#      "To turn tools off for one request, set tool_choice {type: none}, and
#      keep tools as it was."
#  [S] build-with-claude/search-results: search_result {type, source, title,
#      content: [text blocks, non-empty]}, citations all-or-nothing per
#      request; a tool_result holding a search_result holds only
#      search_results; search_result_index counts every search_result block
#      in the request in order, across messages and tool results.
#  [C] build-with-claude/citations: documents can't mix citations enabled and
#      disabled; document_index counts "the list of all documents in your
#      original request" (read here: every document block in request order,
#      tool results included - the page does not say so in words).
#  [D] agents-and-tools/tool-use/define-tools: name ^[a-zA-Z0-9_-]{1,128}$,
#      input_schema a JSON Schema object.
#  [K] build-with-claude/prompt-caching: at most 4 cache breakpoints; a
#      top-level cache_control (automatic caching) takes one more slot.
# Problems with these rules are REQ-CHECK FAIL. What the round-6 contract
# (ROUND6.md) adds on top - the four tools, the map, the limits, plain-text
# earlier questions, where cache_control goes - is REQ-EXPECT FAIL.
# --------------------------------------------------------------------------

TOOL_NAMES = ("read_pages", "read_section", "search_document", "view_page")
TOOL_NAME_RE = re.compile(r"^[a-zA-Z0-9_-]{1,128}$")
# outline titles of the fixture that occur in no page's text and in no
# self-test question: their presence means the document map was sent
MAP_PROBES = ("Rain Gauge Plate", "Harbour Timetable")
MAX_TOOL_ROUNDS = 6
CHARS_PER_TOKEN = 4.0            # a deliberately generous estimate
PER_CALL_TOKENS = 15000
PER_QUESTION_TOKENS = 60000
SIZE_SLACK = 1.15
TOOL_RESULT_TYPES = ("text", "image", "document", "search_result")
IMAGE_MEDIA_TYPES = ("image/jpeg", "image/png", "image/gif", "image/webp")
TOOL_LOOPS = {}                  # question key -> state of its tool loop (see tool_loop_state)


def strip_cache_control(obj):
    """A copy without cache_control keys (they are not content [X][K])."""
    if isinstance(obj, dict):
        return {k: strip_cache_control(v) for k, v in obj.items() if k != "cache_control"}
    if isinstance(obj, list):
        return [strip_cache_control(v) for v in obj]
    return obj


def canon(obj):
    return json.dumps(strip_cache_control(obj), sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def first_difference(a, b, path="$"):
    """Where two JSON values first differ (for the log), or None."""
    if type(a) is not type(b):
        return "%s: %s vs %s" % (path, type(a).__name__, type(b).__name__)
    if isinstance(a, dict):
        for k in sorted(set(a) | set(b)):
            if k == "cache_control":
                continue
            if k not in a or k not in b:
                return "%s.%s present only in %s" % (path, k, "the stored copy" if k in a else "the request")
            d = first_difference(a[k], b[k], "%s.%s" % (path, k))
            if d:
                return d
        return None
    if isinstance(a, list):
        types_a = [x.get("type") if isinstance(x, dict) else None for x in a]
        types_b = [y.get("type") if isinstance(y, dict) else None for y in b]
        if any(types_a) and types_a != types_b:
            return "%s: blocks [%s] vs [%s]" % (path, ", ".join(map(str, types_a)), ", ".join(map(str, types_b)))
        for i, (x, y) in enumerate(zip(a, b)):
            d = first_difference(x, y, "%s[%d]" % (path, i))
            if d:
                return d
        if len(a) != len(b):
            return "%s: %d vs %d items" % (path, len(a), len(b))
        return None
    if a != b:
        return "%s: %s vs %s" % (path, json.dumps(a, ensure_ascii=False)[:60], json.dumps(b, ensure_ascii=False)[:60])
    return None


def is_tool_result_message(message):
    content = message.get("content") if isinstance(message, dict) else None
    return (isinstance(message, dict) and message.get("role") == "user" and isinstance(content, list) and content
            and isinstance(content[0], dict) and content[0].get("type") == "tool_result")


def calls_tools(message):
    content = message.get("content") if isinstance(message, dict) else None
    return (isinstance(message, dict) and message.get("role") == "assistant" and isinstance(content, list)
            and any(isinstance(b, dict) and b.get("type") == "tool_use" for b in content))


def question_index(messages):
    """Index of the user message that asked the current question: the last
    user message that neither starts with a tool_result nor follows an
    assistant turn that called a tool (that one must carry the results,
    however malformed). Its round: the number of assistant turns after it."""
    for i in range(len(messages) - 1, -1, -1):
        m = messages[i]
        if (isinstance(m, dict) and m.get("role") == "user" and not is_tool_result_message(m)
                and not (i > 0 and calls_tools(messages[i - 1]))):
            return i
    return 0


def tool_round_of(messages):
    q = question_index(messages)
    return q, (len(messages) - 1 - q) // 2


def text_of_question(message):
    content = message.get("content") if isinstance(message, dict) else None
    if isinstance(content, str):
        return content
    question = ""
    for block in content or []:
        if isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str):
            question = block["text"]
    return question


def walk_blocks(messages):
    """(message index, block, inside_tool_result) for every content block in
    request order, tool_result content included (nested in place)."""
    for i, message in enumerate(messages):
        content = message.get("content") if isinstance(message, dict) else None
        if not isinstance(content, list):
            continue
        for block in content:
            if not isinstance(block, dict):
                continue
            yield i, block, False
            if block.get("type") == "tool_result" and isinstance(block.get("content"), list):
                for inner in block["content"]:
                    if isinstance(inner, dict):
                        yield i, inner, True


def search_results_in(body):
    """Every search_result block in request order [S], with its index."""
    out = []
    for i, block, nested in walk_blocks((body or {}).get("messages") or []):
        if block.get("type") == "search_result":
            texts = [b.get("text") if isinstance(b, dict) else None for b in block.get("content") or []]
            out.append({"index": len(out), "message": i, "source": block.get("source"), "title": block.get("title"), "texts": texts})
    return out


def tool_specs(body):
    """name -> (input_schema properties in order, required list)."""
    specs = {}
    for tool in (body or {}).get("tools") or []:
        if isinstance(tool, dict) and isinstance(tool.get("name"), str):
            schema = tool.get("input_schema") if isinstance(tool.get("input_schema"), dict) else {}
            props = schema.get("properties") if isinstance(schema.get("properties"), dict) else {}
            specs[tool["name"]] = (list(props.items()), list(schema.get("required") or []))
    return specs


def tool_input(body, name, ints=(), text=None):
    """An input for tool `name` built from its declared schema, so the
    scripts do not depend on the app's property names: integer properties
    get `ints` in declaration order, the first string property gets `text`.
    Returns (input or None, note)."""
    specs = tool_specs(body)
    if name not in specs:
        return None, "the request offers no %s tool" % name
    props, required = specs[name]
    out = {}
    int_values = list(ints)
    for prop, schema in props:
        ptype = schema.get("type") if isinstance(schema, dict) else None
        if ptype in ("integer", "number") and int_values:
            out[prop] = int_values.pop(0)
        elif ptype == "string" and text is not None and not any(isinstance(v, str) for v in out.values()):
            out[prop] = text
    missing = [r for r in required if r not in out]
    note = "" if not missing else "required properties not filled: %s" % ", ".join(missing)
    return out, note


SECTION_ID_RE = re.compile(r"(?<![A-Za-z0-9.])(s\d+(?:\.\d+)*)(?![A-Za-z0-9])")


def request_texts(body):
    """The decoded text of the system prompt and of the question's message
    (where the map is): real newlines, no JSON escapes."""
    texts = []
    system = (body or {}).get("system")
    if isinstance(system, str):
        texts.append(system)
    elif isinstance(system, list):
        texts += [b.get("text") for b in system if isinstance(b, dict) and isinstance(b.get("text"), str)]
    messages = (body or {}).get("messages") or []
    if messages:
        content = messages[question_index(messages)].get("content") if isinstance(messages[question_index(messages)], dict) else None
        if isinstance(content, str):
            texts.append(content)
        elif isinstance(content, list):
            texts += [b.get("text") for b in content if isinstance(b, dict) and isinstance(b.get("text"), str)]
    return texts


def section_id_for(body, title, fallback):
    """The map's id for an outline entry, read from the title's own line of
    the decoded map text ("  s2 Workshop Trades, pp. 3-4"): the last id before
    the title on that line, else the first one after it."""
    for text in request_texts(body):
        for line in text.splitlines():
            i = line.find(title)
            if i < 0:
                continue
            before = SECTION_ID_RE.findall(line[:i])
            if before:
                return before[-1]
            after = SECTION_ID_RE.findall(line[i + len(title):])
            if after:
                return after[0]
    return fallback


def map_present(body):
    """The map of this question: in the system prompt or in the question's
    own message (not an earlier question kept in the history)."""
    messages = (body or {}).get("messages") or []
    current = messages[question_index(messages)] if messages else None
    blob = canon({"system": (body or {}).get("system"), "question": current})
    return all(probe in blob for probe in MAP_PROBES)


def tool_loop_state(key):
    with COUNT_LOCK:
        return TOOL_LOOPS.setdefault(key, {"responses": {}, "base": None, "requests": [], "fetched_chars": 0,
                                           "results": [], "forced_round": None, "rounds_seen": 0, "map": None,
                                           "tools": [], "notes": [], "errors": 0})


def check_result_content(prefix, result, problems, expects, n_images):
    """[H][S] rules for one tool_result; returns (text chars, images, kinds)."""
    chars = 0
    images = []
    kinds = []
    content = result.get("content")
    for key in result:
        if key not in ("type", "tool_use_id", "content", "is_error", "cache_control"):
            problems.append("%s: unknown field %r in a tool_result" % (prefix, key))
    if "is_error" in result and not isinstance(result.get("is_error"), bool):
        problems.append("%s: is_error is not a boolean" % prefix)
    if content is None:
        kinds.append("empty")
        return chars, images, kinds
    if isinstance(content, str):
        kinds.append("string")
        if not content.strip():
            expects.append("%s: empty result string" % prefix)
        return len(content), images, kinds
    if not isinstance(content, list):
        problems.append("%s: content is neither a string nor a list" % prefix)
        return chars, images, kinds
    types = [b.get("type") if isinstance(b, dict) else None for b in content]
    if "search_result" in types and any(t != "search_result" for t in types):
        problems.append("%s: a tool_result that holds a search_result must hold only search_result blocks [S] (got %s)" % (prefix, ", ".join(map(str, types))))
    for k, block in enumerate(content):
        where = "%s.content[%d]" % (prefix, k)
        btype = block.get("type") if isinstance(block, dict) else None
        kinds.append(btype or "?")
        if btype not in TOOL_RESULT_TYPES:
            problems.append("%s: block type %r is not allowed in a tool_result (text, image, document, search_result) [H]" % (where, btype))
            continue
        if btype == "text":
            text = block.get("text")
            if not isinstance(text, str) or not text.strip():
                problems.append("%s: empty text block" % where)
            else:
                chars += len(text)
            if block.get("citations"):
                problems.append("%s: text block with citations in a user turn" % where)
        elif btype == "search_result":
            if not isinstance(block.get("source"), str) or not block["source"]:
                problems.append("%s: search_result without a source string [S]" % where)
            if not isinstance(block.get("title"), str):
                problems.append("%s: search_result without a title string [S]" % where)
            inner = block.get("content")
            if not isinstance(inner, list) or not inner:
                problems.append("%s: search_result content is not a non-empty list [S]" % where)
                inner = []
            for m, tb in enumerate(inner):
                if not (isinstance(tb, dict) and tb.get("type") == "text" and isinstance(tb.get("text"), str) and tb["text"].strip()):
                    problems.append("%s.content[%d]: search_result content must be non-empty text blocks [S]" % (where, m))
                else:
                    chars += len(tb["text"])
            cit = block.get("citations")
            if cit is not None and not (isinstance(cit, dict) and isinstance(cit.get("enabled"), bool)):
                problems.append("%s: citations is not {enabled: bool} [S]" % where)
        elif btype == "image":
            src = block.get("source") if isinstance(block.get("source"), dict) else {}
            if src.get("type") != "base64" or src.get("media_type") not in IMAGE_MEDIA_TYPES or not isinstance(src.get("data"), str):
                problems.append("%s: image source is not {type: base64, media_type: image/..., data: str}" % where)
            else:
                info = inspect_jpeg(src["data"]) if src["media_type"] == "image/jpeg" else {"error": None, "width": 0, "height": 0, "bytes": len(src["data"]) * 3 // 4, "data": b""}
                if info["error"]:
                    problems.append("%s: image data: %s" % (where, info["error"]))
                images.append(info)
        elif btype == "document":
            src = block.get("source") if isinstance(block.get("source"), dict) else {}
            stype = src.get("type")
            if stype == "text":
                if src.get("media_type") != "text/plain" or not isinstance(src.get("data"), str) or not src["data"].strip():
                    problems.append("%s: text document source is not {type: text, media_type: text/plain, data: non-empty}" % where)
                else:
                    chars += len(src["data"])
            elif stype == "content":
                inner = src.get("content")
                if not isinstance(inner, list) or not inner:
                    problems.append("%s: content document without content blocks" % where)
                else:
                    chars += sum(len(b.get("text") or "") for b in inner if isinstance(b, dict))
            elif stype != "base64":
                problems.append("%s: document source type %r" % (where, stype))
    return chars, images, kinds


DOCUMENT_TITLE_RE = re.compile(r"^Page .+ \((excerpt|full page)\)$")


def search_summary_problems(where, content):
    """search_document's result (round 9): page results titled "... (excerpt)",
    then exactly one "Search summary" (skim://search-summary), then at most a
    Note. A plain-string result (the budget used up) is not checked here."""
    problems = []
    sources = [str(b.get("source") or "") if isinstance(b, dict) else "" for b in content]
    summaries = [i for i, src in enumerate(sources) if src == "skim://search-summary"]
    if len(summaries) != 1:
        problems.append("%s: search_document result has %d \"Search summary\" blocks, expected 1" % (where, len(summaries)))
        return problems
    k = summaries[0]
    if content[k].get("title") != "Search summary":
        problems.append("%s: the search summary is titled %r" % (where, content[k].get("title")))
    for i, block in enumerate(content):
        src = sources[i]
        if i < k and not src.startswith("skim://page/"):
            problems.append("%s: block %d before the summary is not a page result (%s)" % (where, i, src or "?"))
        if i < k and not str(block.get("title") or "").endswith("(excerpt)"):
            problems.append("%s: page result %d is titled %r, expected \"... (excerpt)\"" % (where, i, block.get("title")))
        if i > k and str(block.get("title") or "") != "Note":
            problems.append("%s: block %d after the summary is not the Note (%r)" % (where, i, block.get("title")))
    return problems


def validate_tool_loop(body, key, n, scenario):
    """All round-6 checks of one request. Returns (problems, expects, info, state)."""
    problems, expects, info = [], [], []
    messages = body.get("messages") or []
    q, rnd = tool_round_of(messages)
    state = tool_loop_state(key)
    tools = body.get("tools")
    tool_choice = body.get("tool_choice")
    passages_only = bool(re.search(r"SKEXPECT-NOTOOLS\b", text_of_question(messages[q]) if messages else ""))

    # [D] tool definitions
    names = []
    if tools is not None:
        if not isinstance(tools, list) or not tools:
            problems.append("tools is not a non-empty list")
        else:
            for t, tool in enumerate(tools):
                if not isinstance(tool, dict):
                    problems.append("tools[%d] is not an object" % t)
                    continue
                name = tool.get("name")
                if not isinstance(name, str) or not TOOL_NAME_RE.match(name):
                    problems.append("tools[%d].name %r does not match ^[a-zA-Z0-9_-]{1,128}$ [D]" % (t, name))
                names.append(name)
                schema = tool.get("input_schema")
                if not isinstance(schema, dict) or schema.get("type") != "object":
                    problems.append("tools[%d] (%s): input_schema is not a JSON Schema object with type object [D]" % (t, name))
                if not isinstance(tool.get("description"), str) or not tool["description"].strip():
                    expects.append("tools[%d] (%s): no description" % (t, name))
            if len(set(names)) != len(names):
                problems.append("tool names are not unique: %s" % ", ".join(map(str, names)))
    if tool_choice is not None:
        ttype = tool_choice.get("type") if isinstance(tool_choice, dict) else None
        if ttype in ("any", "tool"):
            problems.append("tool_choice %s forces tool use: a 400 on Sonnet 5.5 and Opus 5.5 with thinking [T]" % ttype)
        elif ttype not in ("auto", "none"):
            problems.append("tool_choice has an unexpected shape: %r" % (tool_choice,))
        if tools is None and ttype != "none":
            problems.append("tool_choice is sent without tools")

    # [K] cache_control
    def count_marks(obj):
        c = 0
        if isinstance(obj, dict):
            if "cache_control" in obj:
                c += 1
            for v in obj.values():
                c += count_marks(v)
        elif isinstance(obj, list):
            for v in obj:
                c += count_marks(v)
        return c
    block_marks = count_marks({k: v for k, v in body.items() if k != "cache_control"})
    top_mark = "cache_control" in body
    if block_marks + (1 if top_mark else 0) > 4:
        problems.append("%d block-level cache_control markers%s: more than 4 breakpoints [K]" % (block_marks, " plus a top-level one" if top_mark else ""))
    if top_mark and not (isinstance(body["cache_control"], dict) and body["cache_control"].get("type") == "ephemeral"):
        problems.append("top-level cache_control is not {type: ephemeral}: %r" % (body["cache_control"],))
    if block_marks:
        expects.append("%d block-level cache_control marker(s); the contract sends at most a top-level one" % block_marks)
    if top_mark and rnd == 0:
        expects.append("top-level cache_control on the first request of a question (the contract sends it from the second round on)")

    # the contract: map and tools in More When Needed, neither in Passages Only
    has_map = map_present(body)
    if passages_only:
        if tools is not None or tool_choice is not None:
            expects.append("Passages Only (SKEXPECT-NOTOOLS): tools/tool_choice are sent")
        if has_map:
            expects.append("Passages Only (SKEXPECT-NOTOOLS): the document map is sent")
    else:
        if set(names) != set(TOOL_NAMES):
            expects.append("tools are [%s], expected exactly %s (the fixture has an outline)" % (", ".join(map(str, names)), ", ".join(TOOL_NAMES)))
        if not has_map:
            expects.append("no document map (outline titles %s not found in the request)" % " / ".join(MAP_PROBES))

    # the contract (round 9): passages are titled "Page N (excerpt)" or "Page N
    # (full page)"; a text block "Included in full with this question ..."
    # comes only with tools, before the documents
    if messages and isinstance(messages[q].get("content"), list):
        seen_document = False
        for b, block in enumerate(messages[q]["content"]):
            if not isinstance(block, dict):
                continue
            if block.get("type") == "document":
                seen_document = True
                title = block.get("title")
                if not (isinstance(title, str) and DOCUMENT_TITLE_RE.match(title)):
                    expects.append("messages[%d].content[%d]: document title %r is not \"Page N (excerpt)\" or \"Page N (full page)\"" % (q, b, title))
            elif block.get("type") == "text" and (block.get("text") or "").startswith("Included in full with this question"):
                if passages_only:
                    expects.append("Passages Only (SKEXPECT-NOTOOLS): an \"Included in full\" block is sent")
                if seen_document:
                    expects.append("messages[%d].content[%d]: the \"Included in full\" block comes after a document" % (q, b))

    # the contract: earlier questions are plain text
    for i in range(q):
        content = messages[i].get("content") if isinstance(messages[i], dict) else None
        for block in content if isinstance(content, list) else []:
            if isinstance(block, dict) and block.get("type") in ("tool_use", "tool_result", "thinking", "redacted_thinking"):
                expects.append("messages[%d] (an earlier question) holds a %s block; earlier questions go as plain text" % (i, block["type"]))

    # the current turn: messages[q+1:] are (assistant, tool results) pairs
    known = state["responses"]
    all_ids = []
    fetched_now = 0
    images_now = 0
    results_now = []
    for k in range(rnd):
        a = messages[q + 1 + 2 * k] if q + 1 + 2 * k < len(messages) else None
        u = messages[q + 2 + 2 * k] if q + 2 + 2 * k < len(messages) else None
        where = "messages[%d]" % (q + 1 + 2 * k)
        if not isinstance(a, dict) or a.get("role") != "assistant" or not isinstance(a.get("content"), list):
            problems.append("%s: expected the replayed assistant turn (a content list)" % where)
            continue
        content = a["content"]
        for b, block in enumerate(content):
            btype = block.get("type") if isinstance(block, dict) else None
            if btype in ("thinking", "redacted_thinking"):
                field = "signature" if btype == "thinking" else "data"
                if not isinstance(block.get(field), str) or not block[field]:
                    problems.append("%s.content[%d]: %s block without its %s [T]" % (where, b, btype, field))
            elif btype not in ("text", "tool_use"):
                problems.append("%s.content[%d]: unexpected block type %r in a replayed assistant turn" % (where, b, btype))
        stored = known.get(k)
        if stored is None:
            info.append("%s: no stored response for round %d of this question (server restarted?)" % (where, k))
        else:
            diff = first_difference(stored, strip_cache_control(content))
            if diff:
                problems.append("%s: the assistant turn of round %d is not replayed unchanged [H][T][X]: %s" % (where, k, diff))
        uses = [blk for blk in content if isinstance(blk, dict) and blk.get("type") == "tool_use"]
        ids = [blk.get("id") for blk in uses]
        all_ids += ids
        if not uses:
            problems.append("%s: an assistant turn inside the loop without tool_use (nothing to continue)" % where)
        uwhere = "messages[%d]" % (q + 2 + 2 * k)
        if not isinstance(u, dict) or u.get("role") != "user" or not isinstance(u.get("content"), list):
            problems.append("%s: expected the user message with the tool results right after the tool use [H]" % uwhere)
            continue
        seen_other = False
        got = []
        for b, block in enumerate(u["content"]):
            btype = block.get("type") if isinstance(block, dict) else None
            if btype == "tool_result":
                if seen_other:
                    problems.append("%s.content[%d]: tool_result after a %s block; tool results come first [H]" % (uwhere, b, seen_other))
                got.append(block.get("tool_use_id"))
                chars, imgs, kinds = check_result_content("%s.content[%d]" % (uwhere, b), block, problems, expects, images_now)
                use = next((x for x in uses if x.get("id") == block.get("tool_use_id")), {})
                fetched_now += chars
                images_now += len(imgs)
                is_error = block.get("is_error") is True
                results_now.append({"round": k, "name": use.get("name"), "input": use.get("input"), "error": is_error,
                                    "chars": chars, "images": len(imgs), "kinds": kinds,
                                    "image_sizes": ["%dx%d" % (im["width"], im["height"]) for im in imgs]})
                if chars > PER_CALL_TOKENS * CHARS_PER_TOKEN * SIZE_SLACK:
                    expects.append("%s.content[%d]: %d characters (about %d tokens) in one tool result; the limit is about %d tokens" % (uwhere, b, chars, chars / CHARS_PER_TOKEN, PER_CALL_TOKENS))
                if is_error and not isinstance(block.get("content"), str):
                    expects.append("%s.content[%d]: an is_error result whose content is not a plain string (the contract)" % (uwhere, b))
                if not is_error and use.get("name") in ("read_pages", "read_section", "search_document") and "search_result" not in kinds and "string" not in kinds:
                    expects.append("%s.content[%d]: %s result without search_result blocks (the contract makes fetched text citable with search_result)" % (uwhere, b, use.get("name")))
                if not is_error and use.get("name") == "search_document" and isinstance(block.get("content"), list):
                    expects.extend(search_summary_problems("%s.content[%d]" % (uwhere, b), block["content"]))
                if not is_error and use.get("name") == "view_page" and not imgs:
                    expects.append("%s.content[%d]: view_page result without an image" % (uwhere, b))
            else:
                seen_other = seen_other or btype
        missing = [i for i in ids if i not in got]
        extra = [i for i in got if i not in ids]
        dupes = sorted(set(i for i in got if got.count(i) > 1))
        if missing:
            problems.append("%s: no tool_result for tool_use id(s) %s [H]" % (uwhere, ", ".join(map(str, missing))))
        if extra:
            problems.append("%s: tool_result for unknown tool_use id(s) %s [H]" % (uwhere, ", ".join(map(str, extra))))
        if dupes:
            problems.append("%s: more than one tool_result for %s [H]" % (uwhere, ", ".join(map(str, dupes))))
    if len(messages) != q + 1 + 2 * rnd:
        problems.append("the request does not end with a user message after the current turn's rounds")

    # [S][C] citation settings are all-or-nothing per request
    sr_settings = set()
    doc_settings = set()
    for i, block, nested in walk_blocks(messages):
        if block.get("type") == "search_result":
            sr_settings.add(bool((block.get("citations") or {}).get("enabled")))
        elif block.get("type") == "document":
            doc_settings.add(bool((block.get("citations") or {}).get("enabled")))
    if len(sr_settings) > 1:
        problems.append("search_result blocks mix citations enabled and disabled [S]")
    if len(doc_settings) > 1:
        problems.append("document blocks mix citations enabled and disabled [C]")
    if sr_settings == {False}:
        expects.append("search_result blocks have citations disabled (tool-fetched text must be citable)")

    # [X] append-only within the turn: system, tools, every earlier message
    base = {"system": body.get("system"), "tools": tools, "thinking_type": (body.get("thinking") or {}).get("type") if isinstance(body.get("thinking"), dict) else None,
            "messages": messages[:q + 1]}
    if rnd == 0:
        with COUNT_LOCK:
            state.update({"responses": {}, "base": canon(base), "requests": [], "fetched_chars": 0, "results": [],
                          "forced_round": None, "rounds_seen": 0, "map": has_map, "tools": names, "notes": [], "errors": 0})
    else:
        stored_base = state.get("base")
        if stored_base is None:
            info.append("no first request stored for this question (server restarted?)")
        else:
            old = json.loads(stored_base)
            for part in ("system", "tools", "messages"):
                d = first_difference(old[part], strip_cache_control(base[part]))
                if d:
                    problems.append("%s differs from the first request of this question [X][H] (a changed prefix invalidates the thinking after it): %s" % (part, d))
            if old["thinking_type"] != base["thinking_type"]:
                problems.append("thinking type changed within one assistant turn (%s -> %s) [T]" % (old["thinking_type"], base["thinking_type"]))
        prev = state["requests"][-1] if state["requests"] else None
        if prev is not None:
            prev_messages = json.loads(prev)
            if len(prev_messages) == len(messages) and canon(prev_messages) == canon(messages):
                info.append("the same messages as the previous request: a retry of round %d" % rnd)
            elif len(prev_messages) >= len(messages):
                problems.append("the request has %d messages, not more than the previous round's %d, and they differ" % (len(messages), len(prev_messages)))
            else:
                d = first_difference(prev_messages, strip_cache_control(messages[:len(prev_messages)]))
                if d:
                    problems.append("an earlier message changed since the previous round [X]: %s" % d)
    with COUNT_LOCK:
        state["requests"].append(canon(messages))
        state["rounds_seen"] = max(state["rounds_seen"], rnd + 1)
        state["results"] = results_now
        state["fetched_chars"] = fetched_now
        state["map"] = has_map

    # the contract: limits
    forced = isinstance(tool_choice, dict) and tool_choice.get("type") == "none"
    if forced:
        with COUNT_LOCK:
            state["forced_round"] = rnd
        if tools is None:
            problems.append("tool_choice none without tools")
        if rnd < MAX_TOOL_ROUNDS - 1:
            info.append("tool_choice none at round %d (before the limit)" % rnd)
    elif tools is None and rnd > 0:
        problems.append("round %d of a tool loop is sent without tools; keep tools and send tool_choice none to stop tool use [X][H]" % rnd)
    if rnd >= MAX_TOOL_ROUNDS and not forced:
        expects.append("round %d (after %d tool rounds) still allows tool use; the limit is %d rounds" % (rnd, rnd, MAX_TOOL_ROUNDS))
    if rnd > MAX_TOOL_ROUNDS:
        expects.append("%d tool rounds in one question; at most %d" % (rnd, MAX_TOOL_ROUNDS))
    if fetched_now > PER_QUESTION_TOKENS * CHARS_PER_TOKEN * SIZE_SLACK:
        expects.append("%d characters (about %d tokens) fetched in this question; the limit is about %d tokens" % (fetched_now, fetched_now / CHARS_PER_TOKEN, PER_QUESTION_TOKENS))
    question_images = sum(1 for b in (messages[q].get("content") or []) if isinstance(b, dict) and b.get("type") == "image") if isinstance(messages[q].get("content"), list) else 0
    if question_images + images_now > MAX_IMAGES:
        expects.append("%d images in the request (%d with the question, %d from view_page); at most %d" % (question_images + images_now, question_images, images_now, MAX_IMAGES))
    info.append("round=%d forced=%s tools=[%s] map=%s fetched_chars=%d tool_images=%d results=%s" % (
        rnd, "yes" if forced else "no", ",".join(map(str, names)), "yes" if has_map else "no", fetched_now, images_now,
        ";".join("%s%s:%s%s" % (r["name"], json.dumps(r["input"], sort_keys=True, separators=(",", ":")), "ERROR" if r["error"] else "ok",
                                "/" + "+".join(r["kinds"])) for r in results_now) or "-"))
    return problems, expects, info, state, rnd, forced


class SearchCiter:
    """Citations into search_result blocks [S] (search_result_location),
    falling back to the document citer for passages sent with the question."""

    def __init__(self, body, doc_citer, prefer_from_message=None):
        self.results = search_results_in(body)
        self.doc_citer = doc_citer
        self.prefer = prefer_from_message

    def available(self):
        return len(self.results) + self.doc_citer.available()

    def citation(self, keyword=None):
        if keyword and keyword.startswith("doc:"):
            return self.doc_citer.citation(keyword[4:])
        candidates = []
        for sr in self.results:
            if not str(sr.get("source") or "").startswith("skim://page/"):
                continue   # the search summary and the Note are not cited
            for b, text in enumerate(sr["texts"]):
                if isinstance(text, str) and text.strip():
                    candidates.append((sr, b, text))
        if not candidates:
            return self.doc_citer.citation(keyword)
        choice = None
        if keyword:
            # the newest matching block first: what the last tool call fetched
            for sr, b, text in reversed(candidates):
                if keyword.lower() in text.lower():
                    choice = (sr, b, text)
                    break
        if choice is None:
            choice = candidates[-1]
        sr, b, text = choice
        return {"type": "search_result_location", "cited_text": text, "source": sr["source"], "title": sr["title"],
                "search_result_index": sr["index"], "start_block_index": b, "end_block_index": b + 1}


def describe_citation(cit):
    if cit.get("type") == "search_result_location":
        return "%s@sr%d:b%d-%d" % (cit.get("title"), cit["search_result_index"], cit["start_block_index"], cit["end_block_index"])
    if cit.get("type") == "content_block_location":
        return "%s@%d:b%d-%d" % (cit.get("document_title"), cit["document_index"], cit["start_block_index"], cit["end_block_index"])
    return "%s@%d:%d-%d" % (cit.get("document_title"), cit["document_index"], cit["start_char_index"], cit["end_char_index"])


# The tool scripts. Each round is a function (body, round) -> a dict:
#   {"note": text before the tool call (or None), "note_seconds": pacing,
#    "pause_before_tools": s, "calls": [(tool name, ints, text)],
#    "answer": segments for the final answer (instead of calls),
#    "wait": seconds before the response starts}
LONG_NOTE = ("Before I answer I want to be sure of the details, so here is what I already know from the passages: "
             "the arctic terns make the longest migration of any bird, from the Arctic to the Antarctic and back, and they "
             "find their way with the sun, the stars and the magnetic field. Young birds often make their first journey "
             "alone. What I do not have yet is the page itself, which should say how far the round trip is and why the "
             "stopover sites matter, so I am reading page five now.")
SHORT_NOTE = "Let me read pages 2 and 3 first."
SELECTABLE_NOTE = ("Let me look this up properly. I will read the pages on the pendulum clock first, because the passages "
                   "mention the escapement and the gridiron pendulum but not how the weight drives the train; the page "
                   "itself should say. This note is long enough to scroll and select in, and short enough to be taken back.")


def tool_script(scenario, body, rnd, forced):
    if scenario == "TOOLONE":
        if rnd == 0:
            return {"note": SHORT_NOTE, "calls": [("read_pages", (2, 3), None)]}
        return {"wait": 1.5, "answer": [("text", "Glaciers grind U-shaped troughs and leave terminal moraines where they stop."), ("cite", "terminal moraine"),
                                        ("text", " The bakery's sourdough starter is fed flour and water every day."), ("cite", "sourdough starter")]}
    if scenario == "TOOLTWO":
        if rnd == 0:
            return {"calls": [("read_section", (), section_id_for(body, "Workshop Trades", "s2"))]}
        if rnd == 1:
            # a progress-update thinking block right before the tool calls [T]
            return {"note": "Now the clock maker's trick and the lighthouse.", "progress_update": True,
                    "calls": [("search_document", (), "gridiron"), ("read_pages", (1, 1), None)]}
        return {"answer": [("text", "Harrison's gridiron pendulum combined brass and steel rods so their expansions cancelled out."), ("cite", "gridiron"),
                           ("text", " The lighthouse burned whale oil for its first twenty years."), ("cite", "whale oil")]}
    if scenario == "TOOLVIEW":
        if rnd == 0:
            return {"calls": [("view_page", (7,), None)]}
        return {"answer": [("text", "The chart on page 7 shows that November is the wettest month at Kestrel Bay, with about 160 mm of rain.")]}
    if scenario == "TOOLBAD":
        if rnd == 0:
            # a redacted_thinking block, which arrives whole [T][streaming]
            return {"redacted": True, "calls": [("read_pages", (50, 60), None)]}
        if rnd == 1:
            return {"calls": [("read_pages", (4, 4), None)]}
        return {"answer": [("text", "The escapement releases the gear train one tooth at a time and pushes the pendulum on every swing."), ("cite", "escapement")]}
    if scenario == "TOOLLIMIT":
        if forced or rnd > MAX_TOOL_ROUNDS + 1:
            return {"answer": [("text", "I read as much as I was allowed; the tea page says green tea wants water well below boiling."), ("cite", "green tea")]}
        page = rnd % 6 + 1
        return {"calls": [("read_pages", (page, page), None)]}
    if scenario == "TOOLLONGNOTE":
        if rnd == 0:
            return {"note": LONG_NOTE, "note_seconds": 1.2, "calls": [("read_pages", (5, 5), None)]}
        return {"answer": [("text", "The round trip is more than seventy thousand kilometres every year."), ("cite", "seventy thousand"),
                           ("text", " Stopover sites such as estuaries let the birds rest and refuel."), ("cite", "Stopover sites")]}
    if scenario == "TOOLNOTE":
        if rnd == 0:
            return {"note": SELECTABLE_NOTE, "note_seconds": 1.5, "pause_before_tools": 3.0, "calls": [("read_pages", (4, 4), None)]}
        return {"answer": [("text", "The weight that drives the clock is wound up once a week; as it descends it turns the great wheel."), ("cite", "great wheel")]}
    if scenario == "TOOLSLOW":
        if rnd == 0:
            return {"note": "Reading the tea page.", "calls": [("read_pages", (6, 6), None)]}
        return {"wait": 12.0, "answer": [("text", "Green tea is brewed below boiling."), ("cite", "green tea")]}
    return None


TOOL_SCENARIOS = {
    "TOOLONE": "one tool round: a short note (taken back), read_pages(2,3); the answer cites the fetched pages",
    "TOOLTWO": "read_section(Workshop Trades), then search_document + read_pages in parallel, then an answer citing both",
    "TOOLVIEW": "view_page(7) (an image comes back), then an answer about the chart",
    "TOOLBAD": "read_pages(50,60) (expects an is_error result), then read_pages(4,4), then an answer",
    "TOOLLIMIT": "calls read_pages every round until tool_choice none, then answers",
    "TOOLLONGNOTE": "a note over 400 characters before read_pages(5,5) (kept in the answer), then the answer",
    "TOOLNOTE": "a ~350-character note streamed slowly, a 3 s pause, then read_pages(4,4) (the note is taken back)",
    "TOOLSLOW": "read_pages(6,6), then the follow-up response waits 12 s before it starts (a capture, then Esc during a tool round)",
}


SCENARIOS.update(TOOL_SCENARIOS)


# --------------------------------------------------------------------------
# HTTP handler
# --------------------------------------------------------------------------

class StreamCut(Exception):
    pass


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "SKAskReplay/1.0"

    def log_message(self, fmt, *args):  # silence the default access log
        pass

    # ---- plumbing

    def send_chunk(self, data):
        if isinstance(data, str):
            data = data.encode("utf-8")
        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.wfile.flush()

    def end_chunks(self):
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()

    def event(self, name, payload):
        self.events_sent += 1
        self.send_chunk("event: %s\ndata: %s\n\n" % (name, json.dumps(payload, ensure_ascii=False)))

    def send_json(self, status, obj, extra_headers=None):
        data = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.send_header("request-id", self.request_id)
        self.send_header("connection", "close")
        for k, v in (extra_headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()
        self.close_connection = True

    def api_error(self, status, etype, message, extra_headers=None):
        self.send_json(status, {"type": "error", "error": {"type": etype, "message": message}, "request_id": self.request_id}, extra_headers)

    # ---- routes

    def beacon(self):
        """A request for /beacon: something in a work page reached the network."""
        if not self.path.startswith("/beacon"):
            return False
        with COUNT_LOCK:
            BEACONS.append(self.path)
        log("BEACON %s %s from %s user-agent=%r referer=%r" % (self.command, self.path, self.client_address[0],
                                                             self.headers.get("user-agent"), self.headers.get("referer")))
        # counted by run-selftest.sh with the request-format problems, so the verdict line shows it
        log("REQ-CHECK FAIL #beacon content of a work page reached the network: %s %s" % (self.command, self.path))
        self.request_id = "req_beacon"
        self.send_response(204)
        self.send_header("content-length", "0")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True
        return True

    def do_HEAD(self):
        if not self.beacon():
            self.send_response(404)
            self.send_header("content-length", "0")
            self.send_header("connection", "close")
            self.end_headers()
            self.close_connection = True

    def do_OPTIONS(self):
        self.do_HEAD()

    def do_PUT(self):
        self.do_HEAD()

    def do_GET(self):
        if self.beacon():
            return
        self.request_id = "req_health"
        if self.path.split("?")[0] == "/health":
            data = b"ok\n"
            self.send_response(200)
            self.send_header("content-type", "text/plain")
            self.send_header("content-length", str(len(data)))
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(data)
            self.close_connection = True
            log("GET /health from %s -> 200" % (self.client_address[0],))
            return
        if self.path.startswith("/count"):
            from urllib.parse import urlparse, parse_qs
            query = parse_qs(urlparse(self.path).query)
            needle = (query.get("contains") or [""])[0]
            with COUNT_LOCK:
                count = sum(1 for q in QUESTIONS_SEEN if needle and needle in q)
                key = next((k for k in QUESTION_IMAGES if needle and needle in k), None)
                images = QUESTION_IMAGES.get(key) if key is not None else None
                image_problems = QUESTION_IMAGE_PROBLEMS.get(key) if key is not None else None
                image_sizes = QUESTION_IMAGE_SIZES.get(key) if key is not None else None
                prompt_key = next((k for k in QUESTION_PAGE_PROMPT if needle and needle in k), None)
                page_prompt = QUESTION_PAGE_PROMPT.get(prompt_key) if prompt_key is not None else None
                history_pages = QUESTION_HISTORY_PAGES.get(prompt_key) if prompt_key is not None else None
                pages_only_prompt = QUESTION_PAGES_ONLY.get(prompt_key) if prompt_key is not None else None
                outcome_key = next((k for k in QUESTION_OUTCOMES if needle and needle in k), None)
                outcomes = QUESTION_OUTCOMES.get(outcome_key) if outcome_key is not None else None
                beacons = len(BEACONS)
                figure_list = [{"title": title, "file": name, "kinds": kinds} for title, name, _, kinds in figure_pages()]
                loop_key = next((k for k in TOOL_LOOPS if needle and needle in k), None)
                loop = TOOL_LOOPS.get(loop_key) if loop_key is not None else None
                tool_loop = None if loop is None else {"rounds": loop["rounds_seen"], "forced_round": loop["forced_round"], "map": loop["map"],
                                                       "tools": loop["tools"], "results": loop["results"], "fetched_chars": loop["fetched_chars"]}
            # images: page labels of the images in the latest request for the question
            data = json.dumps({"contains": needle, "count": count, "images": images or [],
                               "image_problems": image_problems or [], "image_sizes": image_sizes or [],
                               "page_prompt": page_prompt, "history_pages": history_pages, "beacons": beacons,
                               "tool_loop": tool_loop, "figure_pages": figure_list,
                               "pages_only_prompt": pages_only_prompt, "pages_only_pinned": bool(PAGES_ONLY_MARKERS),
                               "outcomes": outcomes or []}).encode("utf-8")
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(data)
            self.close_connection = True
            log("GET /count contains=%r -> %d" % (needle, count))
            return
        log("GET %s -> 404" % self.path)
        self.api_error(404, "not_found_error", "Not found: %s" % self.path)

    def do_POST(self):
        if self.beacon():
            return
        REQUEST_COUNTER[0] += 1
        n = REQUEST_COUNTER[0]
        self.request_id = "req_skask_%04d" % n
        self.events_sent = 0
        started = time.time()
        length = int(self.headers.get("content-length") or 0)
        body_bytes = self.rfile.read(length) if length > 0 else b""
        problems, info, body = check_request(self, body_bytes)
        documents, question = extract_documents_and_question(body)
        scenario = pick_scenario(question)
        STATS["requests"] += 1
        STATS["scenarios"][scenario] = STATS["scenarios"].get(scenario, 0) + 1
        key = question_key(question)
        now = time.time()
        with COUNT_LOCK:
            attempt = QUESTION_COUNTS.get(key, 0) + 1
            QUESTION_COUNTS[key] = attempt
            previous = QUESTION_LAST_TIME.get(key)
            QUESTION_LAST_TIME[key] = now
            QUESTIONS_SEEN.append(question or "")
        self.attempt = attempt
        self.images = []
        nmsg = len(body.get("messages") or []) if isinstance(body, dict) else 0
        doc_titles = ",".join(str(d["title"]) for d in documents)
        log("REQUEST #%d %s %s from %s bytes=%d scenario=%s model=%s messages=%d documents=%d [%s] question=%r"
            % (n, self.command, self.path, self.client_address[0], len(body_bytes), scenario,
               body.get("model") if isinstance(body, dict) else None, nmsg, len(documents), doc_titles, (question or "")[:160]))
        log("QUESTION-COUNT #%d attempt=%d for this question%s key=%r" % (
            n, attempt, "" if previous is None else " (%.2fs after the previous one)" % (now - previous), key[:80]))
        effort = ((body.get("output_config") or {}).get("effort") if isinstance(body, dict) else None)
        max_tokens = body.get("max_tokens") if isinstance(body, dict) else None
        doc_chars = sum(len(d["data"]) for d in documents)
        log("REQ-SUMMARY #%d effort=%s max_tokens=%s documents=%d doc_chars=%d last_user_text=%r"
            % (n, effort, max_tokens, len(documents), doc_chars, (question or "")[:120]))
        self.tool_round, self.tool_forced = 0, False
        if isinstance(body, dict) and isinstance(body.get("messages"), list) and body["messages"]:
            try:
                loop_problems, loop_expects, loop_info, _, self.tool_round, self.tool_forced = validate_tool_loop(body, key, n, scenario)
            except Exception as exc:  # noqa: BLE001 - a malformed request must not stop the server
                loop_problems, loop_expects, loop_info = ["the tool-loop validator could not read this request (%r)" % exc], [], []
            problems += loop_problems
            for line in loop_info:
                log("TOOLS #%d %s" % (n, line))
            for line in loop_expects:
                log("REQ-EXPECT FAIL #%d %s" % (n, line))
        prompt = page_prompt_present(body)
        history = history_sections(body)
        with COUNT_LOCK:
            QUESTION_PAGE_PROMPT[key] = prompt
            QUESTION_HISTORY_PAGES[key] = history
        log("PAGES #%d page_prompt=%s history_sections=%d" % (n, "yes" if prompt else "no", history))
        system = system_text(body)
        pages_only = bool(re.search(r"SKEXPECT-PAGESONLY\b", question or ""))
        if PAGES_ONLY_MARKERS:
            found = [m for m in PAGES_ONLY_MARKERS if m in system]
            if pages_only and len(found) != len(PAGES_ONLY_MARKERS):
                log("REQ-EXPECT FAIL #%d Pages Only mode: the system prompt lacks %s" % (n, ", ".join(repr(m) for m in PAGES_ONLY_MARKERS if m not in system)))
            elif pages_only:
                log("REQ-EXPECT PASS #%d Pages Only mode: the system prompt has the mode's wording" % n)
            elif found:
                log("REQ-EXPECT FAIL #%d not Pages Only (no SKEXPECT-PAGESONLY), but the system prompt has the mode's wording (%s)" % (n, ", ".join(repr(m) for m in found)))
        elif pages_only:
            log("REQ-INFO #%d Pages Only mode: the mode's wording is not pinned yet (PAGES_ONLY_MARKERS is empty); not checked" % n)
        if PAGE_REFERENCE_MARKERS and prompt and not pages_only:
            missing = [m for m in PAGE_REFERENCE_MARKERS if m not in system]
            if missing:
                log("REQ-EXPECT FAIL #%d the page instructions lack the sentence about page references (%s)" % (n, ", ".join(repr(m) for m in missing)))
        with COUNT_LOCK:
            QUESTION_PAGES_ONLY[key] = bool(PAGES_ONLY_MARKERS) and all(m in system for m in PAGES_ONLY_MARKERS)
        for marker, want, what, got in (("SKEXPECT-PAGEPROMPT", True, "page instructions (skim_page) in the system prompt", prompt),
                                        ("SKEXPECT-NOPAGEPROMPT", False, "page instructions (skim_page) in the system prompt", prompt),
                                        ("SKEXPECT-HISTORYPAGE", True, "an earlier <skim_page> section in the history", history > 0),
                                        ("SKEXPECT-NOHISTORYPAGE", False, "an earlier <skim_page> section in the history", history > 0)):
            if re.search(marker + r"\b", question or ""):
                log("REQ-EXPECT %s #%d %s: %s (%s)" % ("PASS" if got == want else "FAIL", n, what,
                    "present" if got else "absent", "expected present" if want else "expected absent"))
        images = extract_images(body)
        self.images = images
        log("IMAGES #%d images=%d%s" % (n, len(images), "".join(
            " [page=%s bytes=%d px=%dx%d long=%d jpeg=%s]" % (im["label"], im["bytes"], im["width"], im["height"],
                                                             max(im["width"], im["height"]), "ok" if not im["error"] else "BAD")
            for im in images)))
        image_problems = image_expectation_problems(question or "", images)
        image_problems += ["page %s: %s" % (im["label"], im["error"]) for im in images if im["error"] and not re.search(r"SKEXPECT-(NO)?PIX", question or "")]
        if SAVE_IMAGES_DIR:
            for im in images:
                if im["data"]:
                    safe = re.sub(r"[^A-Za-z0-9_-]", "_", im["label"])[:20] or "x"
                    path = os.path.join(SAVE_IMAGES_DIR, "%03d-page-%s.jpg" % (n, safe))
                    try:
                        with open(path, "wb") as f:
                            f.write(im["data"])
                    except OSError as exc:
                        log("WARN could not save %s: %s" % (path, exc))
        with COUNT_LOCK:
            QUESTION_IMAGE_SIZES[key] = ["%s:%dx%d" % (im["label"], im["width"], im["height"]) for im in images]
            QUESTION_IMAGES[key] = [im["label"] for im in images]
            QUESTION_IMAGE_PROBLEMS[key] = image_problems
        if re.search(r"SKEXPECT-(NO)?PIX|SKEXPECT-(ONLY)?PIXPAGE-|SKEXPECT-LANDSCAPE-", question or ""):
            if image_problems:
                for problem in image_problems:
                    log("REQ-EXPECT FAIL #%d page images: %s" % (n, problem))
            else:
                log("REQ-EXPECT PASS #%d page images as expected: [%s]" % (n, ", ".join(im["label"] for im in images)))
        model = body.get("model") if isinstance(body, dict) else None
        # The expected answer style is marked in the question itself
        # (SKEXPECT-DEEP / SKEXPECT-BRIEF), so this check does not have to
        # copy the client's word rules (+[SKAskRequestBuilder answerStyleForQuestion:]).
        marker = re.search(r"SKEXPECT-(DEEP|BRIEF)", question or "")
        if marker is None:
            log("REQ-INFO #%d effort/max_tokens %s/%s (no SKEXPECT marker: not checked)" % (n, effort, max_tokens))
        elif model in ("claude-sonnet-5-5", "claude-haiku-5-5"):
            detailed = marker.group(1) == "DEEP"
            # with the page instructions in the system prompt the client raises
            # max_tokens to at least 16000, so that a page with SVG fits
            with_pages = page_prompt_present(body)
            want = ("medium", 16000) if detailed else ("low", 16000 if with_pages else 8192)
            context = "%s question%s" % ("detailed" if detailed else "brief", ", page instructions sent" if with_pages else ", no page instructions")
            if (effort, max_tokens) == want:
                log("REQ-EXPECT PASS #%d effort/max_tokens %s/%s as expected for a %s" % (n, effort, max_tokens, context))
            else:
                log("REQ-EXPECT FAIL #%d effort/max_tokens are %s/%s, expected %s/%s for a %s (marked %s)"
                    % (n, effort, max_tokens, want[0], want[1], context, marker.group(0)))
        for line in info:
            log("REQ-INFO #%d %s" % (n, line))
        if problems:
            STATS["check_failures"] += len(problems)
            for p in problems:
                log("REQ-CHECK FAIL #%d %s" % (n, p))
        else:
            log("REQ-CHECK PASS #%d request matches the documented format" % n)

        try:
            self.run_scenario(n, scenario, documents, body)
            outcome = "ok"
        except StreamCut:
            outcome = "cut on purpose"
        except (BrokenPipeError, ConnectionResetError) as exc:
            outcome = "client went away (%s)" % exc.__class__.__name__
        except Exception as exc:  # noqa: BLE001
            outcome = "server error %r" % exc
        log("DONE #%d scenario=%s events=%d elapsed=%.2fs outcome=%s" % (n, scenario, self.events_sent, time.time() - started, outcome))
        with COUNT_LOCK:
            QUESTION_OUTCOMES.setdefault(key, []).append(outcome)

    # ---- scenarios

    def start_stream(self, body, signature="EqQBCgIYAhIMskaskreplay"):
        self.send_response(200)
        self.send_header("content-type", "text/event-stream; charset=utf-8")
        self.send_header("cache-control", "no-cache")
        self.send_header("request-id", self.request_id)
        self.send_header("transfer-encoding", "chunked")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True
        model = body.get("model") if isinstance(body, dict) else "claude-sonnet-5-5"
        self.event("message_start", {"type": "message_start", "message": {
            "id": "msg_" + self.request_id, "type": "message", "role": "assistant", "content": [],
            "model": model, "stop_reason": None, "stop_sequence": None,
            "usage": {"input_tokens": 1200, "output_tokens": 1}}})
        pause(0.15)
        # thinking with display "omitted": empty thinking_delta, one signature_delta
        self.event("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": "", "signature": ""}})
        self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": ""}})
        pause(0.3)
        self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": signature}})
        self.event("content_block_stop", {"type": "content_block_stop", "index": 0})
        self.event("ping", {"type": "ping"})
        self.block_index = 1

    def stream_answer(self, segments, citer, total_seconds, awkward=False):
        """Streams segments as text blocks with citations_delta. Returns chars sent."""
        # group: a text block = text segment followed by its cites
        blocks = []
        for kind, value in segments:
            if kind == "text":
                blocks.append([value, []])
            elif blocks:
                blocks[-1][1].append(value)
        total_chars = sum(len(b[0]) for b in blocks) or 1
        per_char = total_seconds / total_chars
        sent = 0
        # Paced against the clock, not by summing sleeps: on the macOS runner
        # every short sleep overshot by tens of milliseconds, which made the
        # 8 s LONG answer take over 20 s.
        start = time.time()
        for text, cites in blocks:
            idx = self.block_index
            self.block_index += 1
            self.event("content_block_start", {"type": "content_block_start", "index": idx, "content_block": {"type": "text", "text": ""}})
            for piece in split_deltas(text, awkward):
                self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "text_delta", "text": piece}})
                sent += len(piece)
                delay = start + (per_char * sent) / SPEED - time.time()
                if delay > 0:
                    time.sleep(delay)
            for keyword in cites:
                cit = citer.citation(keyword)
                if cit is not None:
                    self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "citations_delta", "citation": cit}})
                    self.cited.append(describe_citation(cit))
            self.event("content_block_stop", {"type": "content_block_stop", "index": idx})
        return sent

    def stream_pieces(self, blocks, citer, piece_seconds):
        """blocks: [(pieces, cite keywords)], each a text content block whose
        deltas are exactly `pieces`, one every piece_seconds (paced against
        the clock). Returns the characters sent."""
        start = time.time()
        sent = 0
        count = 0
        for pieces, cites in blocks:
            idx = self.block_index
            self.block_index += 1
            self.event("content_block_start", {"type": "content_block_start", "index": idx, "content_block": {"type": "text", "text": ""}})
            for piece in pieces:
                if not piece:
                    continue
                self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "text_delta", "text": piece}})
                sent += len(piece)
                count += 1
                delay = start + count * piece_seconds / SPEED - time.time()
                if delay > 0:
                    time.sleep(delay)
            for keyword in cites:
                cit = citer.citation(keyword)
                if cit is not None:
                    self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "citations_delta", "citation": cit}})
                    self.cited.append(describe_citation(cit))
            self.event("content_block_stop", {"type": "content_block_stop", "index": idx})
        return sent

    def run_page_scenario(self, n, scenario, citer):
        """The round-4 scripts; returns False for other scenarios."""
        def words(text):
            return [w + " " for w in text.split(" ")[:-1]] + [text.split(" ")[-1]]
        suffix = getattr(self, "title_suffix", "")
        pendulum = "Pendulum period worked out" + suffix
        glacier = "Glacier valley cross-section" + suffix
        if scenario == "PAGEONE":
            blocks = [(words("A pendulum keeps time because its period depends mainly on its length."), ["seconds pendulum"]),
                      (words(" I worked the formula out on a page titled " + pendulum + "."), []),
                      (section_pieces(pendulum, PENDULUM_PAGE, 1), [])]
            titles = [pendulum]
        elif scenario == "PAGETWO":
            blocks = [(words("Two pages: one on the pendulum and one on a glacier valley."), ["escapement"]),
                      (section_pieces(pendulum, PENDULUM_PAGE, 2), []),
                      (section_pieces(glacier, GLACIER_PAGE, 1), [])]
            titles = [pendulum, glacier]
        elif scenario == "PAGEMID":
            blocks = [(words("Before the page: a glacier turns a V-shaped valley into a U-shaped trough."), ["abrasion"]),
                      (section_pieces(glacier, GLACIER_PAGE, 2), []),
                      (words("\n\nAfter the page: the terminal moraine marks where the ice stopped."), ["terminal moraine"])]
            titles = [glacier]
        elif scenario == "PAGECUT":
            section = section_pieces(pendulum, PENDULUM_PAGE, 1)
            blocks = [(words("The period of a pendulum depends on its length; the details follow on a page."), ["seconds pendulum"]),
                      (section[:len(section) // 2], [])]
            titles = []
        elif scenario == "PAGEFIGURES":
            blocks = [(words("Here are two pages: one figure of every kind, and a study page on Dijkstra's algorithm."), [])]
            titles = []
            for title, name, content, kinds in figure_pages():
                if content is None:
                    content = "The replay server could not read %s." % name
                blocks.append((section_pieces(title, content, 2, chunk=60), []))
                titles.append(title)
                log("FIGURES-SENT #%d page \"%s\" file=%s chars=%d expected kinds=[%s]" % (n, title, name, len(content), ", ".join(kinds)))
        elif scenario == "PAGESONLY":
            blocks = [(page_alone("When the light was lit", LIGHT_PAGE), [])]
            titles = ["When the light was lit"]
        elif scenario == "PAGESCHAT":
            blocks = [(words("Sure, here is a page for you; %s before the page." % CHAT_MARKER), []),
                      (section_pieces("When the light was lit", LIGHT_PAGE, 1), []),
                      (words("\n\nI hope that helps, %s after the page." % CHAT_MARKER), [])]
            titles = ["When the light was lit"]
        elif scenario == "PAGESNONE":
            blocks = [(words("The lighthouse at Corran Point was built in 1861 and burned whale oil, then paraffin; %s, and no page." % FALLBACK_MARKER), ["whale oil"])]
            titles = []
        elif scenario in ("PAGEV1", "PAGEV2"):
            content = PENDULUM_V1 if scenario == "PAGEV1" else PENDULUM_V2
            blocks = [(page_alone("Pendulum study notes", content), [])]
            titles = ["Pendulum study notes"]
        elif scenario == "PAGESLOW":
            blocks = [(page_alone("A slow page", SLOW_PAGE), [])]
            titles = ["A slow page"]
        elif scenario == "PAGEREFS":
            blocks = [(page_alone("Where things are", REFERENCES_PAGE), [])]
            titles = ["Where things are"]
        elif scenario == "PAGEHOSTILE":
            port = self.server.server_address[1]
            blocks = [(words("Here is the page you asked for, titled Harmless looking page."), []),
                      (section_pieces("Harmless looking page", hostile_page(port), 1, chunk=80), [])]
            titles = ["Harmless looking page"]
        else:
            return False
        sent = self.stream_pieces(blocks, citer, 0.35 if scenario == "PAGESLOW" else 0.05)
        if scenario == "PAGECUT":
            # cut off inside the section: no content_block_stop for a finished section, no close tag
            self.finish_stream("max_tokens", 8192)
        else:
            self.finish_stream("end_turn", sent // 4)
        log("PAGES-SENT #%d scenario=%s sections=%d titles=[%s] chars=%d stop=%s" % (
            n, scenario, len(titles), "; ".join(titles), sent, "max_tokens" if scenario == "PAGECUT" else "end_turn"))
        if self.cited:
            log("CITED #%d %s" % (n, " ".join(self.cited)))
        return True

    def run_tool_scenario(self, n, scenario, documents, body):
        """One response of a tool script: tool calls (thinking, optional
        note, tool_use blocks streamed as input_json_delta, stop_reason
        tool_use) or the final answer citing what the tools returned."""
        rnd, forced = self.tool_round, self.tool_forced
        key = question_key(text_of_question(body["messages"][question_index(body["messages"])]))
        state = tool_loop_state(key)
        step = tool_script(scenario, body, rnd, forced) or {"answer": [("text", "Done.")]}
        if forced and "calls" in step:
            # under tool_choice none the API answers; so does this script
            step = {"answer": [("text", "I have to answer with what I have read so far.")]}
        if step.get("wait"):
            pause(step["wait"])
        signature = "EqQBskaskreplay%s" % self.request_id.replace("_", "")
        self.start_stream(body, signature)
        content = [{"type": "thinking", "thinking": "", "signature": signature}]
        if step.get("redacted"):
            # arrives whole in content_block_start, no deltas
            block = {"type": "redacted_thinking", "data": "EmwKAhgBEgy3va3pzix/LafPsn4aDFIT2Xlxh0L5L8rLVyIwxtE3rAFBa8cr3qpPkNRj2YfWXGmKDxH4mPnZ5sQ7vB5URj" + self.request_id.replace("_", "")}
            idx = self.block_index
            self.block_index += 1
            self.event("content_block_start", {"type": "content_block_start", "index": idx, "content_block": block})
            self.event("content_block_stop", {"type": "content_block_stop", "index": idx})
            content.append(block)
        if "answer" in step:
            citer = SearchCiter(body, Citer(documents, seed=n))
            sent = self.stream_answer(step["answer"], citer, 1.2)
            self.finish_stream("end_turn", sent // 4)
            log("TOOL-ANSWER #%d scenario=%s round=%d forced=%s search_results=%d citations=%d [%s]" % (
                n, scenario, rnd, "yes" if forced else "no", len(citer.results), len(self.cited), " ".join(self.cited)))
            return
        if step.get("note"):
            note = step["note"]
            pieces = [p + " " for p in note.split(" ")[:-1]] + [note.split(" ")[-1]]
            self.stream_pieces([(pieces, [])], None, float(step.get("note_seconds", 0.3)) / max(len(pieces), 1))
            content.append({"type": "text", "text": note})
        if step.get("pause_before_tools"):
            pause(step["pause_before_tools"])
        if step.get("progress_update"):
            # display omitted: an empty thinking_delta, then its own signature
            update_signature = signature + "pu"
            idx = self.block_index
            self.block_index += 1
            self.event("content_block_start", {"type": "content_block_start", "index": idx, "content_block": {"type": "thinking", "thinking": "", "signature": ""}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "thinking_delta", "thinking": ""}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "signature_delta", "signature": update_signature}})
            self.event("content_block_stop", {"type": "content_block_stop", "index": idx})
            content.append({"type": "thinking", "thinking": "", "signature": update_signature})
        calls = []
        for c, (name, ints, text) in enumerate(step.get("calls") or []):
            tool_in, why = tool_input(body, name, ints, text)
            if tool_in is None:
                log("REQ-EXPECT FAIL #%d %s: cannot call it" % (n, why))
                continue
            if why:
                log("TOOLS #%d WARN %s: %s" % (n, name, why))
            tool_id = "toolu_skask%04d%02d" % (n, c)
            idx = self.block_index
            self.block_index += 1
            self.event("content_block_start", {"type": "content_block_start", "index": idx,
                                               "content_block": {"type": "tool_use", "id": tool_id, "name": name, "input": {}}})
            self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "input_json_delta", "partial_json": ""}})
            raw = json.dumps(tool_in)
            for start in range(0, len(raw), 7):
                self.event("content_block_delta", {"type": "content_block_delta", "index": idx, "delta": {"type": "input_json_delta", "partial_json": raw[start:start + 7]}})
                pause(0.02)
            self.event("content_block_stop", {"type": "content_block_stop", "index": idx})
            content.append({"type": "tool_use", "id": tool_id, "name": name, "input": tool_in})
            calls.append("%s%s" % (name, raw))
        with COUNT_LOCK:
            state["responses"][rnd] = content
            if step.get("note"):
                state["notes"].append(step["note"])
        self.finish_stream("tool_use" if calls else "end_turn", 40 + 10 * len(calls))
        log("TOOL-CALLS #%d scenario=%s round=%d note=%d chars calls=[%s]" % (n, scenario, rnd, len(step.get("note") or ""), "; ".join(calls)))

    def finish_stream(self, stop_reason, output_tokens, stop_details=None):
        delta = {"stop_reason": stop_reason, "stop_sequence": None}
        if stop_details is not None:
            delta["stop_details"] = stop_details
        self.event("message_delta", {"type": "message_delta", "delta": delta, "usage": {"output_tokens": output_tokens}})
        self.event("message_stop", {"type": "message_stop"})
        self.end_chunks()

    def run_scenario(self, n, scenario, documents, body):
        citer = Citer(documents, seed=n)
        self.cited = []
        if citer.available() == 0:
            log("WARN #%d no citable sentences in the documents sent (documents=%d); answering without citations" % (n, len(documents)))

        if scenario == "E401":
            pause(0.2)
            self.api_error(401, "authentication_error", "invalid x-api-key")
            return
        if scenario == "E429":
            pause(0.2)
            # retry-after 2: the session retries twice (2 s each), then shows the error
            self.api_error(429, "rate_limit_error", "Number of request tokens has exceeded your per-minute rate limit", {"retry-after": "2"})
            return
        if scenario == "E529" or scenario == "ALWAYS529" or (scenario == "RETRY529" and self.attempt == 1):
            pause(0.2)
            self.api_error(529, "overloaded_error", "Overloaded")
            return
        if scenario == "RETRY429" and self.attempt == 1:
            pause(0.2)
            self.api_error(429, "rate_limit_error", "Number of request tokens has exceeded your per-minute rate limit", {"retry-after": "1"})
            return
        if scenario == "PAGESERROR":
            pause(0.2)
            self.api_error(400, "invalid_request_error", "The self-test refused this request on purpose.")
            return
        if scenario == "SPENDLIMIT":
            pause(0.2)
            self.send_json(429, {"type": "error", "error": {"type": "rate_limit_error",
                                 "message": "You have reached your specified workspace API usage limits.",
                                 "details": {"error_code": "enforced_spend_limit_reached"}},
                                 "request_id": self.request_id})
            return
        if scenario == "HTML":
            pause(0.2)
            page = ("<!DOCTYPE html><html><head><title>Wi-Fi Login</title></head><body>"
                    "<h1>Welcome to Airport Wi-Fi</h1><p>Please accept the terms to continue.</p></body></html>").encode("utf-8")
            self.send_response(200)
            self.send_header("content-type", "text/html; charset=utf-8")
            self.send_header("content-length", str(len(page)))
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(page)
            self.wfile.flush()
            self.close_connection = True
            return

        if scenario in TOOL_SCENARIOS:
            self.run_tool_scenario(n, scenario, documents, body)
            return
        self.start_stream(body)
        if scenario == "MIDERRRETRY" and self.attempt == 1:
            pause(0.3)
            self.event("error", {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}, "request_id": self.request_id})
            self.end_chunks()
            return
        if scenario in ("RETRY529", "RETRY429", "MIDERRRETRY"):
            scenario = "SHORT"
        # SKTITLE-<word> in the latest question gives the round-4 pages titles of
        # their own (a title written again replaces the page since round 9)
        serials = re.findall(r"SKTITLE-([A-Za-z0-9]+)", json.dumps(body.get("messages", [])))
        self.title_suffix = (" " + serials[-1]) if serials else ""
        if self.run_page_scenario(n, scenario, citer):
            return
        if scenario in ("KESTREL", "FERRY", "GLANCE"):
            answer = {"KESTREL": kestrel_answer, "FERRY": ferry_answer, "GLANCE": glance_answer}[scenario]
            sent = self.stream_answer(answer(self.images), citer, 1.5)
            self.finish_stream("end_turn", sent // 4)
            if self.cited:
                log("CITED #%d %s" % (n, " ".join(self.cited)))
            return
        if scenario == "SHORT":
            sent = self.stream_answer(SHORT_ANSWER, citer, 1.2)
            self.finish_stream("end_turn", sent // 4)
        elif scenario == "FOLLOWUP":
            sent = self.stream_answer(FOLLOWUP_ANSWER, citer, 1.2)
            self.finish_stream("end_turn", sent // 4)
        elif scenario in ("LONG", "SLOW"):
            sent = self.stream_answer(LONG_PARAGRAPHS, citer, 8.0 if scenario == "LONG" else 12.0)
            self.finish_stream("end_turn", sent // 4)
        elif scenario == "MARKDOWN":
            sent = self.stream_answer(MARKDOWN_EDGE, citer, 2.0, awkward=True)
            self.finish_stream("end_turn", sent // 4)
        elif scenario == "MIDERROR":
            self.stream_answer(MIDSTREAM_ERROR_TEXT, citer, 1.0)
            self.event("error", {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}, "request_id": self.request_id})
            self.end_chunks()
        elif scenario == "REFUSAL":
            sent = self.stream_answer(REFUSAL_TEXT, citer, 0.5)
            self.finish_stream("refusal", sent // 4, {"type": "refusal", "category": None, "explanation": "This request was declined by the self-test."})
        elif scenario == "MAXTOKENS":
            sent = self.stream_answer(MAX_TOKENS_TEXT, citer, 1.0)
            self.finish_stream("max_tokens", 8192)
        elif scenario == "CUT":
            self.stream_answer(STALL_TEXT, citer, 0.8)
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            raise StreamCut()
        elif scenario == "STALL":
            self.stream_answer(STALL_TEXT, citer, 1.0)
            pause(4.0)
            # cut: close the socket without the terminating zero-length chunk
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            raise StreamCut()
        if self.cited:
            log("CITED #%d %s" % (n, " ".join(self.cited)))


def split_deltas(text, awkward):
    """Splits text into delta-sized pieces like a real stream.

    awkward=True splits inside Markdown markers (**, `, list markers, \\n\\n)
    and next to the emoji, to stress incremental Markdown rendering."""
    if awkward:
        cuts = set()
        for marker in ("**", "`", "\n\n", "\n- ", "\n1. ", "\n2. ", "😀"):
            start = 0
            while True:
                i = text.find(marker, start)
                if i < 0:
                    break
                cuts.add(i + 1 if len(marker) > 1 else i)  # inside multi-char markers
                cuts.add(i + len(marker))
                start = i + 1
        cuts = sorted(c for c in cuts if 0 < c < len(text))
        pieces, last = [], 0
        for c in cuts:
            if c > last:
                pieces.append(text[last:c])
                last = c
        pieces.append(text[last:])
        return [p for p in pieces if p]
    pieces = []
    rng = random.Random(len(text))
    i = 0
    while i < len(text):
        step = rng.randint(8, 24)
        pieces.append(text[i:i + step])
        i += step
    return pieces


class V6Server(ThreadingHTTPServer):
    address_family = socket.AF_INET6


def main():
    global LOG_FILE, SPEED, SAVE_IMAGES_DIR, FIGURES_PAGE, SHOWCASE_PAGE
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0] if __doc__ else None)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--port-file")
    ap.add_argument("--log")
    ap.add_argument("--speed", type=float, default=1.0, help="divide all delays by this (default 1.0)")
    ap.add_argument("--no-ipv6", action="store_true")
    ap.add_argument("--save-images", metavar="DIR", help="write every received page image to DIR as <request>-page-<label>.jpg")
    ap.add_argument("--list", action="store_true", help="list the scenarios and exit")
    ap.add_argument("--figures-page", metavar="FILE", help="SKTEST-PAGEFIGURES's first page (default: Tests/pagekit/samples/selftest-figures.md)")
    ap.add_argument("--showcase-page", metavar="FILE", help="SKTEST-PAGEFIGURES's second page (default: Tests/pagekit/samples/everything.md)")
    args = ap.parse_args()

    if args.list:
        for name in SCENARIOS:
            print("SKTEST-%-10s %s" % (name, SCENARIOS[name]))
        return 0

    SPEED = max(args.speed, 0.01)
    if args.figures_page:
        FIGURES_PAGE = os.path.abspath(args.figures_page)
    if args.showcase_page:
        SHOWCASE_PAGE = os.path.abspath(args.showcase_page)
    if args.save_images:
        os.makedirs(args.save_images, exist_ok=True)
        SAVE_IMAGES_DIR = args.save_images
    if args.log:
        LOG_FILE = open(args.log, "a", encoding="utf-8")

    ThreadingHTTPServer.daemon_threads = True
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    port = server.server_address[1]
    servers = [server]
    if not args.no_ipv6 and args.host in ("127.0.0.1", "localhost") and socket.has_ipv6:
        try:
            servers.append(V6Server(("::1", port), Handler))
        except OSError as exc:
            log("WARN could not also listen on [::1]:%d (%s); http://localhost may need IPv4" % (port, exc))
    for s in servers:
        threading.Thread(target=s.serve_forever, daemon=True).start()
    if args.port_file:
        tmp = args.port_file + ".tmp"
        with open(tmp, "w") as f:
            f.write("%d\n" % port)
        os.replace(tmp, args.port_file)
    log("LISTENING port=%d addresses=%s speed=%.2f pid=%d python=%s" % (
        port, ",".join(str(s.server_address[0]) for s in servers), SPEED, os.getpid(), sys.version.split()[0]))
    def on_term(signum, frame):
        raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM, on_term)
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        pass
    finally:
        log("STOPPING requests=%d check_failures=%d scenarios=%s" % (STATS["requests"], STATS["check_failures"], json.dumps(STATS["scenarios"], sort_keys=True)))
        for key, count in sorted(QUESTION_COUNTS.items(), key=lambda kv: kv[0]):
            log("REQUESTS-PER-QUESTION %d %r" % (count, key[:100]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
