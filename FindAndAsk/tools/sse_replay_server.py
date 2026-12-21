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
        docs_after_text = False
        seen_text = False
        for block in last:
            if isinstance(block, dict) and block.get("type") == "text":
                seen_text = True
            elif isinstance(block, dict) and block.get("type") == "document" and seen_text:
                docs_after_text = True
        if docs_after_text:
            problems.append("document blocks come after the question text")
    return problems, info, body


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

    def do_GET(self):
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
            data = json.dumps({"contains": needle, "count": count}).encode("utf-8")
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
        model = body.get("model") if isinstance(body, dict) else None
        # The expected answer style is marked in the question itself
        # (SKEXPECT-DEEP / SKEXPECT-BRIEF), so this check does not have to
        # copy the client's word rules (+[SKAskRequestBuilder answerStyleForQuestion:]).
        marker = re.search(r"SKEXPECT-(DEEP|BRIEF)", question or "")
        if marker is None:
            log("REQ-INFO #%d effort/max_tokens %s/%s (no SKEXPECT marker: not checked)" % (n, effort, max_tokens))
        elif model in ("claude-sonnet-5-5", "claude-haiku-5-5"):
            detailed = marker.group(1) == "DEEP"
            want = ("medium", 16000) if detailed else ("low", 8192)
            if (effort, max_tokens) == want:
                log("REQ-EXPECT PASS #%d effort/max_tokens %s/%s as expected for a %s question" % (n, effort, max_tokens, "detailed" if detailed else "brief"))
            else:
                log("REQ-EXPECT FAIL #%d effort/max_tokens are %s/%s, expected %s/%s for a question marked %s"
                    % (n, effort, max_tokens, want[0], want[1], marker.group(0)))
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
    global LOG_FILE, SPEED
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0] if __doc__ else None)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--port-file")
    ap.add_argument("--log")
    ap.add_argument("--speed", type=float, default=1.0, help="divide all delays by this (default 1.0)")
    ap.add_argument("--no-ipv6", action="store_true")
    ap.add_argument("--list", action="store_true", help="list the scenarios and exit")
    args = ap.parse_args()

    if args.list:
        for name in SCENARIOS:
            print("SKTEST-%-10s %s" % (name, SCENARIOS[name]))
        return 0

    SPEED = max(args.speed, 0.01)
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
