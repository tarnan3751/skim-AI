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
#  The scenario is picked from the question (the last text block of the last
#  user message): a token "SKTEST-<NAME>" anywhere in it selects <NAME>;
#  anything else gets "short". Scenarios: see SCENARIOS below or run --list.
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
QUESTION_HISTORY_PAGES = {}  # question key -> <skim_page sections in earlier assistant turns of its latest request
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
    known_top = {"model", "max_tokens", "stream", "system", "messages", "thinking", "output_config", "metadata", "stop_sequences", "tools", "tool_choice"}
    extra = sorted(set(body) - known_top)
    if extra:
        info.append("other top-level keys: %s" % ", ".join(extra))

    messages = body.get("messages")
    if not isinstance(messages, list) or not messages:
        problems.append("messages missing or empty")
        return problems, info, body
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
                elif btype in ("tool_use", "tool_result", "server_tool_use"):
                    # the app never continues a turn: no tool blocks in any message
                    problems.append("messages[%d].content[%d]: %s block sent (the app must never send tool_use/tool_result)" % (i, j, btype))
                elif btype == "image":
                    # page images (contract in PAGE-IMAGES.md): user message only,
                    # base64 JPEG, introduced by a text block "Image of page <label>:"
                    if role != "user":
                        problems.append("messages[%d].content[%d]: image block in a %s message" % (i, j, role))
                    if i != len(messages) - 1:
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
    last = messages[-1].get("content") if isinstance(messages[-1], dict) else None
    if isinstance(last, list) and last:
        if not (isinstance(last[-1], dict) and last[-1].get("type") == "text"):
            problems.append("the question (a text block) is not the last block of the last user message")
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


def page_prompt_present(body):
    """The system prompt explains <skim_page> sections (Automatic, WhenAsked)."""
    system = body.get("system") if isinstance(body, dict) else None
    if isinstance(system, list):
        system = " ".join(b.get("text", "") for b in system if isinstance(b, dict))
    return isinstance(system, str) and "skim_page" in system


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
    last = messages[-1] if messages and isinstance(messages[-1], dict) else {}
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
    # document_index counts document blocks across the whole request, in order
    for message in messages:
        if not isinstance(message, dict):
            continue
        content = message.get("content")
        if isinstance(content, list):
            for block in content:
                if isinstance(block, dict) and block.get("type") == "document":
                    src = block.get("source") or {}
                    data = src.get("data") if isinstance(src, dict) else None
                    documents.append({"index": len(documents), "title": block.get("title"), "data": data if isinstance(data, str) else ""})
    last = messages[-1] if messages and isinstance(messages[-1], dict) else {}
    content = last.get("content")
    if isinstance(content, str):
        question = content
    elif isinstance(content, list):
        for block in content:
            if isinstance(block, dict) and block.get("type") == "text" and isinstance(block.get("text"), str):
                question = block["text"]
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
    "PAGEHOSTILE": "chat answer, then a section full of script, event handlers, images and CSS url() aimed at this server's /beacon",
}


def pick_scenario(question):
    m = re.search(r"SKTEST-([A-Z0-9]+)", question or "")
    if m and m.group(1) in SCENARIOS:
        return m.group(1)
    return "SHORT"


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
                beacons = len(BEACONS)
            # images: page labels of the images in the latest request for the question
            data = json.dumps({"contains": needle, "count": count, "images": images or [],
                               "image_problems": image_problems or [], "image_sizes": image_sizes or [],
                               "page_prompt": page_prompt, "history_pages": history_pages, "beacons": beacons}).encode("utf-8")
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
        if isinstance(body, dict) and "tools" in body:
            problems.append("tools is sent (%d); pages travel as <skim_page> sections in the text, never as a tool" % len(body.get("tools") or []))
        if isinstance(body, dict) and "tool_choice" in body:
            problems.append("tool_choice is sent")
        prompt = page_prompt_present(body)
        history = history_sections(body)
        with COUNT_LOCK:
            QUESTION_PAGE_PROMPT[key] = prompt
            QUESTION_HISTORY_PAGES[key] = history
        log("PAGES #%d page_prompt=%s history_sections=%d" % (n, "yes" if prompt else "no", history))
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

    # ---- scenarios

    def start_stream(self, body):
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
        self.event("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "signature_delta", "signature": "EqQBCgIYAhIMskaskreplay"}})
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
                    self.cited.append("%s@%d:%d-%d" % (cit["document_title"], cit["document_index"], cit["start_char_index"], cit["end_char_index"]))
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
                    self.cited.append("%s@%d:%d-%d" % (cit["document_title"], cit["document_index"], cit["start_char_index"], cit["end_char_index"]))
            self.event("content_block_stop", {"type": "content_block_stop", "index": idx})
        return sent

    def run_page_scenario(self, n, scenario, citer):
        """The round-4 scripts; returns False for other scenarios."""
        def words(text):
            return [w + " " for w in text.split(" ")[:-1]] + [text.split(" ")[-1]]
        pendulum = "Pendulum period worked out"
        glacier = "Glacier valley cross-section"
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
        elif scenario == "PAGEHOSTILE":
            port = self.server.server_address[1]
            blocks = [(words("Here is the page you asked for, titled Harmless looking page."), []),
                      (section_pieces("Harmless looking page", hostile_page(port), 1, chunk=80), [])]
            titles = ["Harmless looking page"]
        else:
            return False
        sent = self.stream_pieces(blocks, citer, 0.05)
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

        self.start_stream(body)
        if scenario == "MIDERRRETRY" and self.attempt == 1:
            pause(0.3)
            self.event("error", {"type": "error", "error": {"type": "overloaded_error", "message": "Overloaded"}, "request_id": self.request_id})
            self.end_chunks()
            return
        if scenario in ("RETRY529", "RETRY429", "MIDERRRETRY"):
            scenario = "SHORT"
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
    global LOG_FILE, SPEED, SAVE_IMAGES_DIR
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0] if __doc__ else None)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--port-file")
    ap.add_argument("--log")
    ap.add_argument("--speed", type=float, default=1.0, help="divide all delays by this (default 1.0)")
    ap.add_argument("--no-ipv6", action="store_true")
    ap.add_argument("--save-images", metavar="DIR", help="write every received page image to DIR as <request>-page-<label>.jpg")
    ap.add_argument("--list", action="store_true", help="list the scenarios and exit")
    args = ap.parse_args()

    if args.list:
        for name in SCENARIOS:
            print("SKTEST-%-10s %s" % (name, SCENARIOS[name]))
        return 0

    SPEED = max(args.speed, 0.01)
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
