"""Shared harness for the TikZ tests: serves FindAndAsk/PageKit from one
origin with the app's rules (path components ^[A-Za-z0-9_.-]+$, a fixed
extension -> content type table, the Content-Security-Policy as a header on
every response) and counts every request the page and its workers attempt.

Until page.js drives the figure registry, pages are opened through the
stand-in (standin/tikz-standin.html, served at the bundle root so relative
bundle paths resolve as they do from page.html) under the contract's target
policy.
"""

import http.server
import os
import re
import threading
from urllib.parse import urlsplit, unquote

HERE = os.path.dirname(os.path.abspath(__file__))
FIND_AND_ASK = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
PAGEKIT = os.path.join(FIND_AND_ASK, "PageKit")
STANDIN = os.path.join(HERE, "standin")
OUT = os.path.join(HERE, "out")

ORIGIN_HOST = "pagekit.test"
ORIGIN = "https://" + ORIGIN_HOST
STANDIN_ENTRY = ORIGIN + "/tikz-standin.html"
PAGE_WIDTH = 612
VIEW_HEIGHT = 2000

# The contract's target policy (ROUND8.md rule 5), with nothing TikZ does not need.
TARGET_CSP = ("default-src 'none'; script-src 'self' skim-pagekit: 'wasm-unsafe-eval'; style-src 'self' skim-pagekit:; "
              "font-src 'self' skim-pagekit:; img-src 'none'; connect-src 'self' skim-pagekit:; media-src 'none'; "
              "object-src 'none'; frame-src 'none'; child-src 'none'; worker-src 'self' skim-pagekit:; "
              "manifest-src 'none'; form-action 'none'; base-uri 'none'")

# Today's table plus the one type TikZ adds: gz (served as bytes, never with
# Content-Encoding; the worker gunzips it itself).
CONTENT_TYPES = {
    "html": "text/html; charset=utf-8",
    "css": "text/css; charset=utf-8",
    "js": "text/javascript; charset=utf-8",
    "woff2": "font/woff2",
    "gz": "application/gzip",
}
COMPONENT = re.compile(r"^[A-Za-z0-9_.-]+$")
STANDIN_FILES = {"tikz-standin.html", "tikz-standin.js"}


def bundle_file_for(path, overlay=True):
    if len(path) < 2 or not path.startswith("/"):
        return None, None
    relative = path[1:]
    for component in relative.split("/"):
        if not component or component.startswith(".") or component.endswith(".") or not COMPONENT.match(component):
            return None, None
    ext = relative.rsplit(".", 1)[-1].lower() if "." in relative else ""
    ctype = CONTENT_TYPES.get(ext)
    if ctype is None:
        return None, None
    if overlay and relative in STANDIN_FILES:
        return os.path.join(STANDIN, relative), ctype
    return os.path.join(PAGEKIT, *relative.split("/")), ctype


class Beacon:
    """A real server on 127.0.0.1: any hit means something left the page."""

    def __init__(self):
        self.hits = []
        beacon = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def _hit(self):
                beacon.hits.append(self.path)
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Access-Control-Allow-Origin", "*")
                self.end_headers()
                self.wfile.write(b"x")

            do_GET = do_POST = do_HEAD = do_OPTIONS = _hit

            def log_message(self, *args):
                pass

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = "http://127.0.0.1:%d" % self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def stop(self):
        self.server.shutdown()


class PageRun:
    """One page in a fresh browser context, every request recorded (page and workers)."""

    def __init__(self, browser, entry=STANDIN_ENTRY, csp=TARGET_CSP, scale=1):
        self.entry = entry
        self.csp = csp
        self.requests = []
        self.internal = []        # (path, status)
        self.console = []
        self.workers = []
        self.entry_loaded = False
        self.refused_navigations = []
        self.context = browser.new_context(viewport={"width": PAGE_WIDTH, "height": VIEW_HEIGHT},
                                           device_scale_factor=scale, service_workers="block")
        self.context.route("**/*", self._route)
        self.page = self.context.new_page()
        self.page.on("request", lambda r: self.requests.append(r.url))
        self.page.on("console", lambda m: self.console.append(m.text))
        self.page.on("pageerror", lambda e: self.console.append("pageerror: %s" % e))
        self.page.on("worker", self._worker)

    def _worker(self, worker):
        self.workers.append(worker)
        worker.on("console", lambda m: self.console.append("worker: " + m.text))

    def _route(self, route, request):
        parts = urlsplit(request.url)
        if request.is_navigation_request():
            if request.url == self.entry and not self.entry_loaded:
                self.entry_loaded = True
            else:
                self.refused_navigations.append(request.url)
                route.abort("blockedbyclient")
                return
        if parts.scheme == "https" and parts.hostname == ORIGIN_HOST:
            filename, ctype = bundle_file_for(unquote(parts.path))
            headers = {"Content-Security-Policy": self.csp, "X-Content-Type-Options": "nosniff",
                       "Cache-Control": "no-store", "Access-Control-Allow-Origin": "*"}
            if filename and os.path.isfile(filename):
                headers["Content-Type"] = ctype
                self.internal.append((parts.path, 200))
                route.fulfill(status=200, headers=headers, body=open(filename, "rb").read())
            else:
                headers["Content-Type"] = "text/plain; charset=utf-8"
                self.internal.append((parts.path, 404))
                route.fulfill(status=404, headers=headers, body=b"")
        else:
            route.continue_()

    def external_requests(self):
        return [u for u in self.requests if urlsplit(u).hostname != ORIGIN_HOST]

    def csp_violations(self):
        return [m for m in self.console if "Content Security Policy" in m]

    def load(self):
        self.page.goto(self.entry, wait_until="load")

    def figure(self, source, timeout=60000):
        return self.page.evaluate("(s) => window.SKTikzStandin.figure(s)", source)

    def close(self):
        self.context.close()


def launch(p, chrome="/usr/bin/google-chrome"):
    return p.chromium.launch(executable_path=chrome, headless=True,
                             args=["--disable-background-networking", "--no-first-run", "--disable-component-update",
                                   "--disable-domain-reliability", "--disable-sync", "--metrics-recording-only"])
