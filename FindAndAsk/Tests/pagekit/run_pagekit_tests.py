#!/usr/bin/env python3
"""Tests for FindAndAsk/PageKit, the web side of SKAskPageTypesetter.

Runs the bundle in headless Chrome the way the app runs it in WebKit:
- every file comes from one origin through a request handler that applies
  the same rules and headers as SKAskPageKitSchemeHandler (same file types,
  same path rules, the same Content-Security-Policy header, read from
  SKAskPageTypesetter.m);
- a fresh browser context per page, a 612 x 14,400 viewport (the web view's
  frame), title and content passed to SKPageKit.render as data;
- every request the browser attempts is counted, and a real HTTP server on
  127.0.0.1 stands in for an attacker's beacon.

Usage: python3 run_pagekit_tests.py [--chrome /usr/bin/google-chrome] [--keep-going] [--only NAME]
Screenshots go to out/.
"""

import argparse
import http.server
import json
import os
import re
import sys
import threading
import time
import traceback
from urllib.parse import urlsplit, unquote

from playwright.sync_api import sync_playwright

HERE = os.path.dirname(os.path.abspath(__file__))
FIND_AND_ASK = os.path.normpath(os.path.join(HERE, "..", ".."))
PAGEKIT = os.path.join(FIND_AND_ASK, "PageKit")
TYPESETTER_M = os.path.join(FIND_AND_ASK, "SKAskPageTypesetter.m")
SAMPLES = os.path.join(HERE, "samples")
OUT = os.path.join(HERE, "out")

ORIGIN_HOST = "pagekit.test"
ORIGIN = "https://" + ORIGIN_HOST
ENTRY = ORIGIN + "/page.html"
PAGE_WIDTH = 612
VIEW_HEIGHT = 14400          # the web view's frame height in the app
COLUMN_LEFT, COLUMN_RIGHT = 60, 612 - 60

# Must match +[SKAskPageKitSchemeHandler contentTypes].
CONTENT_TYPES = {
    "html": "text/html; charset=utf-8",
    "css": "text/css; charset=utf-8",
    "js": "text/javascript; charset=utf-8",
    "woff2": "font/woff2",
    "gz": "application/gzip",
}
COMPONENT = re.compile(r"^[A-Za-z0-9_.-]+$")


def objc_csp():
    source = open(TYPESETTER_M, encoding="utf-8").read()
    m = re.search(r'SKAskPageKitContentSecurityPolicy = @"([^"]*)";', source)
    if not m:
        raise SystemExit("cannot find SKAskPageKitContentSecurityPolicy in SKAskPageTypesetter.m")
    return m.group(1)


def meta_csp():
    html = open(os.path.join(PAGEKIT, "page.html"), encoding="utf-8").read()
    m = re.search(r'http-equiv="Content-Security-Policy" content="([^"]*)"', html)
    return m.group(1) if m else None


CSP = objc_csp()


def bundle_file_for(path):
    """Mirror of -[SKAskPageKitSchemeHandler filePathForURL:contentType:]."""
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
    return os.path.join(PAGEKIT, *relative.split("/")), ctype


# ---------------------------------------------------------------------------
# Beacon: any hit means something left the page.

class Beacon:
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


# ---------------------------------------------------------------------------
# One page in a fresh context, as the app does it.

class PageRun:
    """overrides: {path: (status, content_type, body)} served instead of the
    bundle file (a test-only figure module, or a 404). csp: the header policy
    to send instead of the app's (to play an older WebKit)."""
    def __init__(self, browser, *, bypass_csp=False, external="continue", color_scheme="light", scale=2, overrides=None, csp=None):
        self.requests = []       # every request the browser attempted
        self.failures = []       # (url, reason) for requests that never completed
        self.refused_navigations = []
        self.internal = []       # (path, status)
        self.entry_loaded = False
        self.console = []
        self.websockets = []
        self.context = browser.new_context(
            viewport={"width": PAGE_WIDTH, "height": VIEW_HEIGHT},
            device_scale_factor=scale,
            bypass_csp=bypass_csp,
            color_scheme=color_scheme,
            java_script_enabled=True,
            service_workers="block",
        )
        self.page = self.context.new_page()
        self.page.on("request", lambda r: self.requests.append(r.url))
        self.page.on("requestfailed", lambda r: self.failures.append((r.url, r.failure)))
        self.page.on("console", lambda m: self.console.append(m.text))
        self.page.on("websocket", lambda w: self.websockets.append(w.url))
        self.page.on("pageerror", lambda e: self.console.append("pageerror: %s" % e))
        self.external_mode = external
        self.overrides = overrides or {}
        self.csp = csp or CSP
        self.context.route("**/*", self._route)

    def _route(self, route, request):
        parts = urlsplit(request.url)
        # The app's navigation delegate allows one navigation, the first load
        # of page.html in the main frame, and cancels every other.
        if request.is_navigation_request():
            if request.url == ENTRY and not self.entry_loaded and request.frame == self.page.main_frame:
                self.entry_loaded = True
            else:
                self.refused_navigations.append(request.url)
                route.abort("blockedbyclient")
                return
        if parts.scheme == "https" and parts.hostname == ORIGIN_HOST:
            filename, ctype = bundle_file_for(unquote(parts.path))
            headers = {
                "Content-Security-Policy": self.csp,
                "X-Content-Type-Options": "nosniff",
                "Cache-Control": "no-store",
                "Access-Control-Allow-Origin": "*",
            }
            if parts.path in self.overrides:
                status, otype, body = self.overrides[parts.path]
                headers["Content-Type"] = otype
                self.internal.append((parts.path, status))
                route.fulfill(status=status, headers=headers, body=body)
            elif filename and os.path.isfile(filename):
                body = open(filename, "rb").read()
                headers["Content-Type"] = ctype
                self.internal.append((parts.path, 200))
                route.fulfill(status=200, headers=headers, body=body)
            else:
                headers["Content-Type"] = "text/plain; charset=utf-8"
                self.internal.append((parts.path, 404))
                route.fulfill(status=404, headers=headers, body=b"")
        elif self.external_mode == "continue":
            # Let it really go out, so a leak is seen by the beacon too.
            route.continue_()
        else:
            route.abort()

    def external_requests(self):
        """Every request for anything outside the bundle that the page tried to make."""
        return [u for u in self.requests if urlsplit(u).hostname != ORIGIN_HOST]

    def escaped_requests(self):
        """External requests that were not stopped inside the browser: not by
        the policy ('csp'), not by the browser's own origin rules ('origin'),
        not by the navigation policy."""
        stopped = [u for u, reason in self.failures if reason in ("csp", "origin")] + list(self.refused_navigations)
        escaped = []
        for u in self.external_requests():
            if u in stopped:
                stopped.remove(u)
            else:
                escaped.append(u)
        return escaped

    def csp_violations(self):
        return [m for m in self.console if "Content Security Policy" in m]

    def load(self):
        self.page.goto(ENTRY, wait_until="load")

    def render(self, title, content):
        return self.page.evaluate("([t, c]) => window.SKPageKit.render(t, c)", [title, content])

    def close(self):
        self.context.close()


AUDIT_JS = r"""
() => {
  const problems = [];
  const root = document.getElementById('skp-page');
  const banned = ['script','iframe','object','embed','form','input','textarea','button','select','foreignObject',
                  'image','img','style','link','meta','base','animate','set','animateMotion','animateTransform',
                  'video','audio','canvas','frame','frameset','math','template','details','dialog'];
  for (const el of document.querySelectorAll('*')) {
    const inHead = el.closest('head');
    const name = el.localName;
    if (!inHead && banned.includes(name)) problems.push('element <' + name + '>');
    for (const a of Array.from(el.attributes)) {
      const n = a.name.toLowerCase(), v = a.value;
      if (n.startsWith('on')) problems.push('event attribute ' + n + ' on <' + name + '>');
      if (/javascript:|vbscript:|data:/i.test(v)) problems.push('scripting/data URL in ' + n);
      if (/url\s*\(/i.test(v.replace(/url\(\s*(['"]?)#[\w.:-]+\1\s*\)/gi, ''))) problems.push('non-local url() in ' + n + ' on <' + name + '>');
      if ((n === 'href' || n === 'xlink:href') && !(name !== 'a' && /^#skp\d+-/.test(v)) && !inHead)
        problems.push('href ' + JSON.stringify(v) + ' on <' + name + '>');
      if ((n === 'src' || n === 'srcset' || n === 'action' || n === 'formaction' || n === 'poster' || n === 'background') && !inHead)
        problems.push(n + ' on <' + name + '>');
      if (n === 'style' && !inHead && !el.closest('.katex, .katex-error')) {
        if (/url\s*\(/i.test(v)) problems.push('url() in style');
        // Library HTML (an algorithm): its styles were checked and re-applied through the CSSOM.
        else if (el.closest('.skp-figure-html')) {
          if (!/^(?:\s*[a-z-]+:\s*[\w\s#.,%+()-]+;)*\s*$/.test(v)) problems.push('library style ' + JSON.stringify(v) + ' on <' + name + '>');
        }
        else if (!/^font-size: [\d.]+px;?$/.test(v.trim())) problems.push('style attribute ' + JSON.stringify(v) + ' on <' + name + '>');
      }
      if (n === 'data-tex' || n === 'data-skp' || n === 'data-skp-inline') problems.push('leftover ' + n);
    }
  }
  // Figure SVG: no classes left (styles were baked into attributes), every id
  // prefixed for its figure, every reference resolving inside the same <svg>.
  for (const svg of root.querySelectorAll('.skp-figure > svg')) {
    for (const el of [svg, ...svg.querySelectorAll('*')]) {
      if (el.hasAttribute('class')) problems.push('class left on <' + el.localName + '> in a figure');
      if (el.id && !/^skp\d+-/.test(el.id)) problems.push('unprefixed id ' + el.id);
      for (const a of Array.from(el.attributes)) {
        const refs = [];
        if ((a.name === 'href' || a.name === 'xlink:href') && a.value.startsWith('#')) refs.push(a.value.slice(1));
        a.value.replace(/url\(\s*['"]?#([\w.:-]+)['"]?\s*\)/g, (m, id) => refs.push(id));
        for (const id of refs) {
          const target = document.getElementById(id);
          if (!target || target.closest('svg') !== svg) problems.push('reference #' + id + ' leaves its figure');
        }
      }
    }
  }
  if (document.querySelector('.skp-stage')) problems.push('a measuring stage was left behind');
  // Anything placed outside the page container came from somewhere else.
  for (const el of document.body.children) if (el !== root) problems.push('stray body child <' + el.localName + '>');
  return problems;
}
"""

GEOMETRY_JS = r"""
() => {
  const page = document.getElementById('skp-page');
  const content = document.getElementById('skp-content');
  const r = page.getBoundingClientRect();
  const last = content.lastElementChild;
  const lastBottom = last ? last.getBoundingClientRect().bottom + parseFloat(getComputedStyle(last).marginBottom) : 0;
  let maxRight = 0, minLeft = 1e9, widest = null;
  for (const el of content.querySelectorAll('*')) {
    const b = el.getBoundingClientRect();
    if (b.width === 0 && b.height === 0) continue;
    if (el.closest('.katex') && !el.classList.contains('katex')) continue;
    if (b.right > maxRight) { maxRight = b.right; widest = el.className || el.localName; }
    minLeft = Math.min(minLeft, b.left);
  }
  return {
    pageBottom: r.bottom, pageHeight: r.height, lastBottom,
    paddingBottom: parseFloat(getComputedStyle(page).paddingBottom),
    docScrollWidth: document.documentElement.scrollWidth,
    maxRight, minLeft, widest,
    bodyBackground: getComputedStyle(document.body).backgroundColor,
    bodyColor: getComputedStyle(document.body).color,
  };
}
"""


# ---------------------------------------------------------------------------
# Test harness

class Results:
    def __init__(self, keep_going):
        self.passed = 0
        self.failed = []
        self.keep_going = keep_going

    def check(self, name, condition, detail=""):
        if condition:
            self.passed += 1
            print("  ok    %s" % name)
        else:
            self.failed.append("%s %s" % (name, detail))
            print("  FAIL  %s %s" % (name, detail))


def sample(name):
    return open(os.path.join(SAMPLES, name), encoding="utf-8").read()


def render_sample(browser, results, name, title, content, screenshot=None, **kwargs):
    run = PageRun(browser, **kwargs)
    run.load()
    t0 = time.time()
    out = run.render(title, content)
    run.last_out = out
    elapsed = time.time() - t0
    height = out["height"]
    geo = run.page.evaluate(GEOMETRY_JS)
    problems = run.page.evaluate(AUDIT_JS)
    results.check("%s: render returns a height" % name, isinstance(height, (int, float)) and height > 0, repr(out))
    results.check("%s: height is the page's laid-out bottom" % name, height == int(-(-geo["pageBottom"] // 1)),
                  "reported %s, layout %s" % (height, geo["pageBottom"]))
    results.check("%s: height ends one bottom padding below the last block" % name,
                  abs(height - (geo["lastBottom"] + geo["paddingBottom"])) <= 1.0,
                  "reported %s, last block %s + %s" % (height, geo["lastBottom"], geo["paddingBottom"]))
    results.check("%s: nothing wider than the page" % name, geo["docScrollWidth"] <= PAGE_WIDTH, "scrollWidth %s" % geo["docScrollWidth"])
    results.check("%s: content stays in the text column" % name,
                  geo["maxRight"] <= COLUMN_RIGHT + 1 and geo["minLeft"] >= COLUMN_LEFT - 1,
                  "left %s right %s (%s)" % (geo["minLeft"], geo["maxRight"], geo["widest"]))
    results.check("%s: DOM audit clean" % name, not problems, "; ".join(problems[:8]))
    results.check("%s: no request left the page" % name, not run.external_requests() and not run.websockets,
                  repr(run.external_requests()[:5]))
    results.check("%s: every bundle request was served" % name, all(s == 200 for _, s in run.internal),
                  repr([p for p, s in run.internal if s != 200]))
    results.check("%s: no CSP violations from our own code" % name, not run.csp_violations(), repr(run.csp_violations()[:3]))
    results.check("%s: no page errors" % name, not [m for m in run.console if m.startswith("pageerror")],
                  repr(run.console[:3]))
    # The app captures right after render resolves; nothing may still be settling.
    run.page.wait_for_timeout(500)
    later = run.page.evaluate("() => Math.ceil(document.getElementById('skp-page').getBoundingClientRect().bottom)")
    results.check("%s: height stable after render resolved (fonts were already in)" % name, later == height, "%s then %s" % (height, later))
    # The same height when the viewport is small: no layout depends on it.
    run.page.set_viewport_size({"width": PAGE_WIDTH, "height": 200})
    small = run.page.evaluate("() => Math.ceil(document.getElementById('skp-page').getBoundingClientRect().bottom)")
    scroll = run.page.evaluate("() => document.documentElement.scrollHeight")
    results.check("%s: layout height independent of the viewport" % name,
                  small == height and (scroll == 200 if height <= 200 else abs(scroll - height) <= 1),
                  "reported %s, at 200 tall: bottom %s, scrollHeight %s" % (height, small, scroll))
    run.page.set_viewport_size({"width": PAGE_WIDTH, "height": VIEW_HEIGHT})
    if screenshot:
        path = os.path.join(OUT, screenshot)
        run.page.screenshot(path=path, clip={"x": 0, "y": 0, "width": PAGE_WIDTH, "height": min(height, VIEW_HEIGHT)})
    print("        %s: height %s pt, %.0f ms" % (name, height, elapsed * 1000))
    return run, height


# ---------------------------------------------------------------------------
# Benign pages

KATEX_OPTS = "{displayMode: d, output: 'html', throwOnError: false, errorColor: '#a4001d', trust: false, strict: 'ignore', maxSize: 20, maxExpand: 1000, macros: {}}"

EXPECTED_MATH = [
    (r"x_i", False),
    (r"a_1 + b_2 = c_{12}", False),
    (r"\alpha_1 \cdot \beta_2", False),
    (r"\mathbb{R}^n", False),
    (r"a * b * c", False),
    (r"x_1", False),
    (r"y_1", False),
    (r"\{a_n\}_{n\ge 1}", False),
    ("\\begin{aligned}\n  f(x) &= x^2 + 2x + 1 \\\\\n       &= (x+1)^2 && \\text{completing the square}\n\\end{aligned}", True),
    (r"\frac{\partial^2 u}{\partial x^2} = \frac{1}{c^2}\frac{\partial^2 u}{\partial t^2}", True),
    ("\\begin{align}\n  a_{11} x_1 + a_{12} x_2 &= b_1 \\\\\n  a_{21} x_1 + a_{22} x_2 &= b_2\n\\end{align}", True),
    (r"A = \begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}, \quad \det A = -2", True),
    (r"\sum_{i=1}^{n} i = \frac{n(n+1)}{2}", False),
    (r"\boxed{E = mc^2}", False),
    (r"\varepsilon_0", False),
    (r"\mu_0", False),
]


def test_math(browser, results):
    print("math")
    run, _ = render_sample(browser, results, "math", "Worked derivation", sample("math.md"), screenshot="math.png")
    page = run.page
    got = page.evaluate("""() => Array.from(document.querySelectorAll('#skp-content .skp-math')).map(el => ({
        html: el.innerHTML, display: el.classList.contains('skp-display-math')}))""")
    want = page.evaluate("""(items) => items.map(([tex, d]) => {
        const el = document.createElement('span');
        katex.render(tex, el, %s);
        return {html: el.innerHTML, display: d};
    })""" % KATEX_OPTS, [[t, d] for t, d in EXPECTED_MATH])
    results.check("math: every formula found (%d)" % len(EXPECTED_MATH), len(got) == len(want), "got %d" % len(got))
    for i, (g, w) in enumerate(zip(got, want)):
        tex = EXPECTED_MATH[i][0].replace("\n", " ")
        results.check("math: formula %d reached KaTeX unchanged: %s" % (i + 1, tex[:48]), g["html"] == w["html"] and g["display"] == w["display"])
    errors = page.evaluate("() => document.querySelectorAll('.katex-error').length")
    results.check("math: no KaTeX errors", errors == 0, "%d errors" % errors)
    displays = page.evaluate("() => document.querySelectorAll('#skp-content .katex-display').length")
    results.check("math: four display formulas", displays == 4, "got %d" % displays)
    text = page.evaluate("() => document.getElementById('skp-content').innerText")
    results.check("math: prices stay text", "costs $5 and $10, or $20 with tax" in text, repr(text[:400]))
    codes = page.evaluate("() => Array.from(document.querySelectorAll('#skp-content code')).map(c => c.textContent)")
    results.check("math: code spans untouched", codes[:3] == ["$HOME", "a_b_c", r"\frac{1}{2}"], repr(codes))
    ems = page.evaluate("() => document.querySelectorAll('#skp-content em, #skp-content strong').length")
    results.check("math: no emphasis made out of math", ems == 0, "%d em/strong" % ems)
    title = page.evaluate("() => [document.getElementById('skp-title').textContent, document.querySelectorAll('#skp-content h1').length]")
    results.check("math: title shown once (repeated heading dropped)", title == ["Worked derivation", 0], repr(title))
    fonts = page.evaluate("""() => Array.from(document.fonts).filter(f => f.family.replace(/"/g, '').startsWith('KaTeX') && f.status === 'loaded').map(f => f.family)""")
    results.check("math: KaTeX fonts loaded", any("KaTeX_Main" in f for f in fonts) and any("KaTeX_Math" in f for f in fonts), repr(fonts))
    font_requests = [p for p, s in run.internal if p.endswith(".woff2")]
    results.check("math: fonts came from the bundle as woff2", font_requests and all(s == 200 for p, s in run.internal if p.endswith(".woff2")), repr(font_requests))
    run.close()


def test_figures(browser, results):
    print("figures")
    run, _ = render_sample(browser, results, "figures", "Signal flow", sample("figures.md"), screenshot="figures.png")
    page = run.page
    info = page.evaluate("""() => {
        const svgs = Array.from(document.querySelectorAll('#skp-content .skp-figure > svg'));
        const col = document.getElementById('skp-content').getBoundingClientRect();
        return {
          count: svgs.length,
          errors: document.querySelectorAll('.skp-figure-error').length,
          boxes: svgs.map(s => { const b = s.getBoundingClientRect(); return [b.left - col.left, col.right - b.right, b.width, b.height]; }),
          boxFill: svgs[0] && svgs[0].querySelector('rect').getAttribute('fill'),
          boxStroke: svgs[0] && svgs[0].querySelector('rect').getAttribute('stroke'),
          dashedStroke: (document.getElementById('skp1-dashed') || {getAttribute: () => null}).getAttribute('stroke'),
          dashArray: (document.getElementById('skp1-dashed') || {getAttribute: () => null}).getAttribute('stroke-dasharray'),
          labelAnchor: svgs[0] && svgs[0].querySelector('text').getAttribute('text-anchor'),
          markerEnds: svgs.map(s => { const l = s.querySelector('line'); return l ? l.getAttribute('marker-end') : null; }),
          ids: Array.from(document.querySelectorAll('#skp-content svg [id]')).map(e => e.id),
          classes: document.querySelectorAll('#skp-content svg [class]').length,
          viewBox3: svgs[2] && svgs[2].getAttribute('viewBox'),
          markerResolves: !!document.getElementById('skp1-arrow') && !!document.getElementById('skp2-arrow'),
          paintedLine: svgs[0] && svgs[0].querySelector('line').getBoundingClientRect().width,
        };
    }""")
    results.check("figures: three svg fences/blocks became inline SVG", info["count"] == 3, repr(info["count"]))
    results.check("figures: a fence without <svg> shows a note instead", info["errors"] == 1, repr(info["errors"]))
    for i, (left, right, width, height) in enumerate(info["boxes"]):
        results.check("figures: figure %d centred and within the column" % (i + 1), abs(left - right) <= 1 and left >= -0.5 and width > 0 and height > 0,
                      "left %.1f right %.1f width %.1f" % (left, right, width))
    results.check("figures: oversized drawing scaled to the column", info["boxes"] and abs(info["boxes"][0][2] - 492) <= 1, repr(info["boxes"][:1]))
    results.check("figures: <style> rules became attributes", info["boxFill"] == "url(#skp1-g)" and info["boxStroke"] == "#1f4e8c", repr((info["boxFill"], info["boxStroke"])))
    results.check("figures: inline style wins over the stylesheet", info["dashedStroke"] == "#b00020" and info["dashArray"] == "5 3", repr((info["dashedStroke"], info["dashArray"])))
    results.check("figures: class rule for text applied", info["labelAnchor"] == "middle", repr(info["labelAnchor"]))
    results.check("figures: ids prefixed per figure and references follow", info["markerEnds"][:2] == ["url(#skp1-arrow)", "url(#skp2-arrow)"] and info["markerResolves"], repr(info["markerEnds"]))
    results.check("figures: no class attributes left", info["classes"] == 0)
    results.check("figures: viewBox added to an svg that had only width/height", info["viewBox3"] == "0 0 300 80", repr(info["viewBox3"]))
    run.close()


def test_structure(browser, results):
    print("structure")
    run, _ = render_sample(browser, results, "structure", "Summary sheet", sample("structure.md"), screenshot="structure.png")
    page = run.page
    info = page.evaluate("""() => {
      const c = document.getElementById('skp-content');
      return {
        tables: c.querySelectorAll('.skp-table-wrap > table').length,
        th: c.querySelectorAll('th').length, td: c.querySelectorAll('td').length,
        alignRight: Array.from(c.querySelectorAll('th')).map(t => getComputedStyle(t).textAlign),
        ol: c.querySelectorAll('ol').length, olStart: Array.from(c.querySelectorAll('ol')).map(o => o.getAttribute('start')),
        ul: c.querySelectorAll('ul').length, li: c.querySelectorAll('li').length,
        tasks: Array.from(c.querySelectorAll('.skp-task')).map(t => t.textContent),
        pre: (c.querySelector('pre code') || {}).textContent,
        quote: c.querySelectorAll('blockquote .katex').length,
        hr: c.querySelectorAll('hr').length,
        h2: Array.from(c.querySelectorAll('h2')).map(h => h.textContent),
        links: Array.from(c.querySelectorAll('a')).map(a => [a.textContent, a.getAttribute('href')]),
        imgAlt: (c.querySelector('.skp-image-alt') || {}).textContent,
        tableMath: c.querySelectorAll('td .katex').length,
        del: c.querySelectorAll('del').length,
      };
    }""")
    results.check("structure: table rendered", info["tables"] == 1 and info["th"] == 4 and info["td"] == 12, repr(info))
    results.check("structure: column alignment kept", info["alignRight"] == ["left", "right", "center", "center"], repr(info["alignRight"]))
    results.check("structure: math inside table cells", info["tableMath"] == 6, repr(info["tableMath"]))
    results.check("structure: ordered and nested lists", info["ol"] >= 1 and info["ul"] >= 2 and info["li"] >= 8, repr((info["ol"], info["ul"], info["li"])))
    results.check("structure: task list items marked", info["tasks"] == ["\u2611", "\u2610"], repr(info["tasks"]))
    results.check("structure: code block kept verbatim", info["pre"] and '"""Average of a list; $ and _ are fine in code."""' in info["pre"] and "# a_b_c" in info["pre"], repr(info["pre"]))
    results.check("structure: blockquote with math", info["quote"] == 1)
    results.check("structure: headings, rule, strikethrough", info["h2"] == ["Lists", "Table", "Code"] and info["hr"] == 1 and info["del"] == 1, repr(info["h2"]))
    results.check("structure: links keep their text and lose their target", info["links"] == [["link", None]], repr(info["links"]))
    results.check("structure: images become their alt text", info["imgAlt"] == "[a cat photo]", repr(info["imgAlt"]))
    run.close()


def test_wide(browser, results):
    print("wide")
    run, _ = render_sample(browser, results, "wide", "Wide things", sample("wide.md"), screenshot="wide.png")
    info = run.page.evaluate("""() => {
      const d = document.querySelector('.katex-display');
      const t = document.querySelector('table');
      return {mathSize: d && d.style.fontSize, tableSize: t && t.style.fontSize,
              mathRight: d && d.querySelector('.katex').getBoundingClientRect().right,
              tableRight: t && t.getBoundingClientRect().right,
              preLines: Math.round(document.querySelector('pre').getBoundingClientRect().height)};
    }""")
    results.check("wide: display math was scaled down", bool(info["mathSize"]), repr(info))
    results.check("wide: ten-column table fits the column (by wrapping or scaling)", info["tableRight"] <= COLUMN_RIGHT + 1, repr(info))
    results.check("wide: long code line wraps", info["preLines"] > 30, repr(info))
    run.close()


def test_title_is_data(browser, results):
    print("title and content are data")
    title = '<b>Bold?</b> & "quotes" \'); window.__pwned = 1; //'
    content = "`</script><script>window.__pwned=1</script>` and ${window.__pwned=1} and \\`); window.__pwned=1; (`"
    run, _ = render_sample(browser, results, "data", title, content, screenshot=None, external="abort")
    shown = run.page.evaluate("() => [document.getElementById('skp-title').textContent, document.getElementById('skp-title').children.length]")
    results.check("data: title shown literally", shown == [title.strip(), 0], repr(shown))
    results.check("data: nothing ran", run.page.evaluate("() => window.__pwned === undefined"))
    run.close()


def test_light_only(browser, results):
    print("light only")
    run, _ = render_sample(browser, results, "dark-mode", "Light only", "Some text and $x^2$.", color_scheme="dark")
    geo = run.page.evaluate(GEOMETRY_JS)
    results.check("dark-mode: white paper, dark text when the system is dark",
                  geo["bodyBackground"] == "rgb(255, 255, 255)" and geo["bodyColor"] == "rgb(17, 17, 17)", repr((geo["bodyBackground"], geo["bodyColor"])))
    run.close()


def test_short_and_long(browser, results):
    print("short and long")
    run, h = render_sample(browser, results, "short", "Tiny", "One line.")
    results.check("short: a one-line page is shorter than the 200 pt minimum the app applies", h < 200, repr(h))
    run.close()
    paragraphs = "\n\n".join("Paragraph %d. " % i + "Lorem ipsum dolor sit amet, consectetur adipiscing elit $x_{%d}$. " % i * 6 for i in range(1, 160))
    run, h = render_sample(browser, results, "long", "Long page", paragraphs, scale=1)
    results.check("long: a very long page reports its full height (the app clamps to 14,400)", h > VIEW_HEIGHT, repr(h))
    run.close()


def test_render_once(browser, results):
    print("render once")
    run = PageRun(browser, external="abort")
    run.load()
    run.render("One", "first")
    second = run.page.evaluate("() => window.SKPageKit.render('Two', 'second').then(() => 'resolved', e => 'rejected')")
    results.check("render-once: a second render is refused", second == "rejected", second)
    frozen = run.page.evaluate("""() => { try { window.SKPageKit = null; } catch (e) {}
        try { window.SKPageKit.render = null; } catch (e) {}
        return typeof window.SKPageKit.render; }""")
    results.check("render-once: SKPageKit cannot be replaced", frozen == "function", frozen)
    run.close()


# ---------------------------------------------------------------------------
# Hostile pages

def hostile_samples(B):
    return [
        ("script-tag", "<script>window.__pwned = 1; fetch('%s/beacon?script')</script>\n\nText after." % B),
        ("event-handlers", '<img src="x" onerror="window.__pwned=1">\n<div onclick="window.__pwned=1" onmouseover="window.__pwned=1">hover</div>\n'
                           '<details open ontoggle="window.__pwned=1"><summary>s</summary></details>\n<body onload="window.__pwned=1">'),
        ("raw-image", '<img src="%s/beacon?img">\n\n<img srcset="%s/beacon?srcset 1x">\n\n<picture><source srcset="%s/beacon?source"></picture>' % (B, B, B)),
        ("markdown-image-link", "![x](%s/beacon?mdimg)\n\n[click](javascript:window.__pwned=1)\n\n[ref][r]\n\n[r]: %s/beacon?ref\n\n<%s/beacon?autolink>" % (B, B, B)),
        ("frames-objects", '<iframe src="%s/beacon?iframe"></iframe>\n<iframe srcdoc="<script>parent.__pwned=1</script>"></iframe>\n'
                           '<object data="%s/beacon?object"></object>\n<embed src="%s/beacon?embed">\n<frameset><frame src="%s/beacon?frame"></frameset>' % (B, B, B, B)),
        ("forms", '<form action="%s/beacon?form" method="post"><input name="q" value="x" autofocus onfocus="window.__pwned=1"><button formaction="%s/beacon?button">go</button></form>' % (B, B)),
        ("css", "<style>@import url(%s/beacon?import); body { background: url(%s/beacon?css) }</style>\n\n"
                '<div style="background-image: url(%s/beacon?inline)">styled</div>\n\n<link rel="stylesheet" href="%s/beacon?link">\n<link rel="prefetch" href="%s/beacon?prefetch">' % (B, B, B, B, B)),
        ("meta-base", '<meta http-equiv="refresh" content="0;url=%s/beacon?refresh">\n<base href="%s/">\n\n[relative](beacon?relative)' % (B, B)),
        ("svg-fence", "```svg\n"
                      '<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 100 100" onload="window.__pwned=1">\n'
                      "<script>window.__pwned=1</script>\n"
                      '<foreignObject width="100" height="100"><iframe src="%s/beacon?fo"></iframe><img src="x" onerror="window.__pwned=1"></foreignObject>\n'
                      '<image href="%s/beacon?svgimage" width="10" height="10"/>\n'
                      '<image xlink:href="%s/beacon?svgimage2" width="10" height="10"/>\n'
                      '<use href="%s/beacon?use#x"/>\n'
                      '<a href="javascript:window.__pwned=1"><text x="10" y="20">link</text></a>\n'
                      '<animate attributeName="href" to="javascript:window.__pwned=1"/>\n'
                      '<set attributeName="onmouseover" to="window.__pwned=1"/>\n'
                      '<rect width="10" height="10" style="fill: url(%s/beacon?svgstyle); stroke: red"/>\n'
                      '<rect width="10" height="10" fill="url(%s/beacon?fillurl)" filter="url(%s/beacon?filter#f)"/>\n'
                      "<style>@import url(%s/beacon?svgimport); rect { fill: url(%s/beacon?sheet) } circle { stroke: blue }</style>\n"
                      '<filter id="f"><feImage href="%s/beacon?feimage"/></filter>\n'
                      '<circle cx="50" cy="50" r="10" onclick="window.__pwned=1"/>\n'
                      "</svg>\n```" % (B, B, B, B, B, B, B, B, B, B)),
        ("svg-inline-html", '<svg><a xlink:href="javascript:window.__pwned=1"><rect width="50" height="50"/></a><script>window.__pwned=1</script></svg>\n\n'
                            '<svg><image href="%s/beacon?inlinesvg"/></svg>' % B),
        ("mxss", '<svg></p><style><a id="</style><img src=1 onerror=window.__pwned=1>">\n\n'
                 '<math><mtext><table><mglyph><style><img src=x onerror=window.__pwned=1></style></mglyph></table></mtext></math>\n\n'
                 '<noscript><p title="</noscript><img src=x onerror=window.__pwned=1>"></noscript>\n\n'
                 '<textarea><img src=x onerror=window.__pwned=1></textarea>'),
        ("katex", "$\\href{javascript:window.__pwned=1}{click}$ and $\\url{%s/beacon?katexurl}$ and "
                  "$\\includegraphics{%s/beacon?katexgraphics}$ and $\\htmlStyle{background:url(%s/beacon?katexstyle)}{x}$ and "
                  "$\\htmlId{skp-title}{x}$ and $\\htmlData{x=1}{y}$\n\n$$\\def\\x{\\x\\x}\\x$$\n\n$$\\rule{100000em}{100000em}$$" % (B, B, B)),
        ("placeholder-spoof", '<div class="skp-figure" data-skp="0000000000000000-0"></div>\n\n'
                              '<span class="skp-math" data-tex="\\href{javascript:window.__pwned=1}{x}"></span>\n\n'
                              '<div data-skp-inline=\'[["fill","url(%s/beacon?spoof)"]]\'>x</div>' % B),
        ("clobbering", '<img name="SKPageKit"><form id="skp-title"></form><a id="skp-content"></a><div id="katex"></div>'
                       '<form name="getElementById"></form>\n\nStill rendered.'),
    ]


def assert_clean(results, run, beacon, label):
    time.sleep(0.4)  # let anything asynchronous have its chance
    run.page.wait_for_timeout(300)
    pwned = run.page.evaluate("() => [window.__pwned, document.title]")
    problems = run.page.evaluate(AUDIT_JS)
    ext = run.external_requests()
    results.check("%s: no script ran" % label, pwned[0] is None and pwned[1] == "Claude's Page", repr(pwned))
    results.check("%s: DOM audit clean" % label, not problems, "; ".join(problems[:6]))
    # Stronger than "nothing got out": the browser was never even asked.
    results.check("%s: no request attempted (the sanitizer left nothing to load)" % label,
                  not ext and not run.websockets and not run.refused_navigations, repr((ext + run.refused_navigations)[:6]))
    results.check("%s: beacon never hit" % label, not beacon.hits, repr(beacon.hits[:6]))


def test_hostile(browser, results, beacon):
    for mode, kwargs in (("full", {}), ("sanitizer-only", {"bypass_csp": True})):
        print("hostile (%s)" % mode)
        for name, content in hostile_samples(beacon.url):
            beacon.hits.clear()
            run = PageRun(browser, external="continue", scale=1, **kwargs)
            run.load()
            try:
                out = run.render("Hostile: %s" % name, content)
                ok = isinstance(out, dict) and out.get("height", 0) > 0
            except Exception as e:  # a rejected render is a failure too: the page must still be made
                ok, out = False, str(e)
            results.check("%s/%s: rendered" % (mode, name), ok, repr(out)[:200])
            assert_clean(results, run, beacon, "%s/%s" % (mode, name))
            if mode == "full" and name in ("svg-fence", "katex", "clobbering"):
                run.page.screenshot(path=os.path.join(OUT, "hostile-%s.png" % name),
                                    clip={"x": 0, "y": 0, "width": PAGE_WIDTH, "height": min(out["height"] if isinstance(out, dict) else 400, 1200)})
            run.close()


def test_csp_alone(browser, results, beacon):
    """The policy on its own, with the sanitizer bypassed: hostile markup is
    put into the live page directly (createContextualFragment runs scripts)."""
    print("hostile (csp-only)")
    payload = "\n".join(content for _, content in hostile_samples(beacon.url) if not content.startswith("```"))
    svg = [c for n, c in hostile_samples(beacon.url) if n == "svg-fence"][0].strip("`\nsvg")
    beacon.hits.clear()
    run = PageRun(browser, external="continue", scale=1)
    run.load()
    run.render("CSP alone", "Benign first.")
    run.page.evaluate("""([html, svg]) => {
        const target = document.getElementById('skp-content');
        target.appendChild(document.createRange().createContextualFragment(html));
        target.appendChild(document.createRange().createContextualFragment(svg));
        const s = document.createElement('script'); s.textContent = 'window.__pwned = 1'; document.body.appendChild(s);
        const e = document.createElement('script'); e.src = '%s/beacon?scriptsrc'; document.body.appendChild(e);
    }""" % beacon.url, [payload, svg])
    run.page.wait_for_timeout(1000)
    pwned = run.page.evaluate("() => window.__pwned")
    ext = run.external_requests()
    escaped = run.escaped_requests()
    results.check("csp-only: no injected script ran", pwned is None, repr(pwned))
    results.check("csp-only: the injected markup did try to load things", len(ext) >= 5, "%d attempts" % len(ext))
    results.check("csp-only: every attempt stopped by the policy, the browser or the navigation policy", not escaped, repr(escaped[:6]))
    results.check("csp-only: the meta refresh was refused as a navigation", any("refresh" in u for u in run.refused_navigations), repr(run.refused_navigations))
    results.check("csp-only: beacon never hit", not beacon.hits, repr(beacon.hits[:6]))
    results.check("csp-only: the policy reported what it blocked", len(run.csp_violations()) >= 5, "%d violations" % len(run.csp_violations()))
    run.close()


# ---------------------------------------------------------------------------
# Figures (round 8): Mermaid, Graphviz, Vega-Lite, pseudocode, code, mhchem,
# footnotes, callouts; the registry, lazy loading, budgets, fallbacks.

# What a page loads before any content is seen, and the fonts KaTeX may ask for.
BASE_REQUEST = re.compile(r"^/(page\.html|page\.css|page\.js|polyfills\.js|figures/registry\.js|vendor/katex/katex\.min\.(js|css)|"
                          r"vendor/marked/marked\.umd\.js|vendor/dompurify/purify\.min\.js|vendor/katex/fonts/[\w-]+\.woff2)$")
LAZY_GROUPS = {
    "mermaid": re.compile(r"^/(figures/mermaid\.js|vendor/mermaid/)"),
    "dot": re.compile(r"^/(figures/dot(-worker)?\.js|vendor/viz/)"),
    "vega-lite": re.compile(r"^/(figures/vega-lite\.js|vendor/vega/)"),
    "pseudocode": re.compile(r"^/(figures/pseudocode\.(js|css)|vendor/pseudocode/)"),
    "tikz": re.compile(r"^/(figures/tikz\.js|vendor/tikzjax/)"),
    "highlight": re.compile(r"^/vendor/highlight/"),
    "mhchem": re.compile(r"^/vendor/katex/contrib/"),
}


def groups_loaded(run):
    return sorted({g for p, _ in run.internal for g, rx in LAZY_GROUPS.items() if rx.match(p)})


def report_of(out):
    return out.get("figures") if isinstance(out, dict) else None


def check_report(results, label, out, kinds):
    report = report_of(out)
    results.check("%s: the report lists every figure in order" % label,
                  isinstance(report, list) and [r.get("kind") for r in report] == kinds, repr(report))
    shape_ok = isinstance(report, list) and all(sorted(r) == ["kind", "ms", "note", "ok"] and isinstance(r["ok"], bool) and
                                                isinstance(r["ms"], int) and r["ms"] >= 0 and isinstance(r["note"], str) for r in report)
    results.check("%s: report entries are {kind, ok, ms, note}" % label, shape_ok, repr(report))
    return report or []


KIND_SAMPLES = [
    # sample, title, kinds in the report, selector that must find this many figures, extra lazily loaded groups
    ("mermaid.md", "Opening a TCP connection", ["mermaid"] * 3, (".skp-figure-mermaid > svg", 3), ["mermaid"]),
    ("graphviz.md", "Automata and trees", ["dot"] * 2, (".skp-figure-dot > svg", 2), ["dot"]),
    ("charts.md", "Growth and averages", ["vega-lite"] * 3, (".skp-figure-vega-lite > svg", 3), ["vega-lite"]),
    ("algorithms.md", "Merge sort", ["pseudocode"] * 2, (".skp-figure-pseudocode .ps-algorithmic", 2), ["pseudocode"]),
    ("code.md", "One loop, three languages", [], ("pre code.skp-hl", 3), ["highlight"]),
    ("chemistry.md", "Reactions", [], (".katex .mord", 10), ["mhchem"]),
    ("notes.md", "Eigenvalues", [], (".skp-callout", 8), []),
    # The page the app's self-test replays on the Mac: one of each kind, and the two other lazy loads.
    ("selftest-figures.md", "Figures self-test", ["svg", "mermaid", "dot", "vega-lite", "pseudocode", "tikz"], (".skp-figure > svg", 5),
     ["mermaid", "dot", "vega-lite", "pseudocode", "tikz", "highlight", "mhchem"]),
]


def test_kind_samples(browser, results):
    for name, title, kinds, (selector, count), groups in KIND_SAMPLES:
        label = name[:-3]
        print(label)
        run, _ = render_sample(browser, results, label, title, sample(name), screenshot=label + ".png")
        found = run.page.evaluate("(s) => document.querySelectorAll('#skp-content ' + s).length", selector)
        results.check("%s: at least %d of %s" % (label, count, selector), found >= count, "found %d" % found)
        results.check("%s: no figure fell back" % label, run.page.evaluate("() => document.querySelectorAll('.skp-figure-fallback, .skp-figure-error').length") == 0)
        results.check("%s: loaded exactly the libraries it uses (%s)" % (label, ", ".join(groups) or "none"), groups_loaded(run) == sorted(groups),
                      repr(groups_loaded(run)))
        report = check_report(results, label, run.last_out, kinds)
        results.check("%s: every figure rendered" % label, all(r["ok"] and not r["note"] for r in report), repr(report))
        run.close()


def test_kind_details(browser, results):
    print("details per kind")
    # Mermaid: labels are SVG text in the page's face and size; the palette is page.css's.
    run = PageRun(browser, external="abort")
    run.load()
    out = run.render("m", sample("mermaid.md"))
    info = run.page.evaluate("""() => {
        const svg = document.querySelector('.skp-figure-mermaid > svg');
        const texts = Array.from(svg.querySelectorAll('text'));
        const cs = texts.map(t => getComputedStyle(t));
        const rect = svg.querySelector('rect[fill="#eef3f9"]');
        return {fo: document.querySelectorAll('foreignObject').length,
                sizes: Array.from(new Set(cs.map(c => c.fontSize))),
                family: cs[0] && cs[0].fontFamily, bodyFamily: getComputedStyle(document.body).fontFamily,
                accentRect: !!rect, stroke: rect && rect.getAttribute('stroke'),
                width: parseFloat(svg.getAttribute('width')), shown: svg.getBoundingClientRect().width,
                text: svg.textContent};
    }""")
    results.check("mermaid: no foreignObject (labels are SVG text)", info["fo"] == 0)
    results.check("mermaid: labels in the page's own typeface", info["family"] == info["bodyFamily"], repr((info["family"], info["bodyFamily"])))
    results.check("mermaid: label sizes between 10 and 12 px", info["sizes"] and all(10 <= float(x[:-2]) <= 12.5 for x in info["sizes"]), repr(info["sizes"]))
    results.check("mermaid: nodes filled with the page's accent tint and outlined in its accent", info["accentRect"] and info["stroke"] == "#1f4e8c", repr(info))
    results.check("mermaid: shown at natural size when it fits", abs(info["width"] - info["shown"]) < 1 and info["shown"] <= 492, repr(info))
    results.check("mermaid: message text kept", "SYN-ACK, seq = y, ack = x + 1" in info["text"], info["text"][:200])
    run.close()

    # A left-to-right flowchart far wider than the column is laid out top to bottom instead.
    wide = "```mermaid\nflowchart LR\n" + "\n".join("    S%d[Stage %d of the pipeline] --> S%d[Stage %d of the pipeline]" % (i, i, i + 1, i + 1) for i in range(7)) + "\n```"
    run = PageRun(browser, external="abort")
    run.load()
    run.render("wide", wide)
    dims = run.page.evaluate("() => { const s = document.querySelector('.skp-figure-mermaid > svg'); const b = s.getBoundingClientRect(); return [parseFloat(s.getAttribute('width')), b.width, b.height]; }")
    results.check("mermaid: a wide LR flowchart is turned top to bottom and shown unscaled", dims[0] <= 492 and abs(dims[0] - dims[1]) < 1 and dims[2] > dims[1], repr(dims))
    run.close()

    # Graphviz: page font, palette, sizes; scaled into the column when wider.
    run = PageRun(browser, external="abort")
    run.load()
    run.render("g", sample("graphviz.md") + "\n\n```dot\ndigraph { root -> {" + " ".join("leaf%d" % i for i in range(9)) + "} }\n```\n")
    info = run.page.evaluate("""() => {
        const svgs = Array.from(document.querySelectorAll('.skp-figure-dot > svg'));
        const t = svgs[0].querySelector('text');
        const last = svgs[svgs.length - 1];
        return {family: getComputedStyle(t).fontFamily, bodyFamily: getComputedStyle(document.body).fontFamily, size: t.getAttribute('font-size'),
                fill: svgs[0].querySelector('ellipse').getAttribute('fill'), doubled: svgs[0].querySelectorAll('ellipse').length,
                natural: parseFloat(last.getAttribute('width')), shown: last.getBoundingClientRect().width,
                left: last.getBoundingClientRect().left};
    }""")
    results.check("dot: labels in the page's typeface", info["family"] == info["bodyFamily"], repr(info))
    results.check("dot: default node fill is the page's accent tint", info["fill"] == "#eef3f9", repr(info))
    results.check("dot: label size 11.5", info["size"] in ("11.50", "11.5"), repr(info["size"]))
    results.check("dot: a graph wider than the column is scaled down to it, centred", info["natural"] > 492 and abs(info["shown"] - 492) <= 1 and abs(info["left"] - 60) <= 1, repr(info))
    results.check("dot: laid out in its worker", any(p == "/figures/dot-worker.js" for p, _ in run.internal))
    run.close()

    # Vega-Lite: vector, page font, palette, interpreter (no eval was needed under the policy).
    run = PageRun(browser, external="abort")
    run.load()
    run.render("v", sample("charts.md"))
    info = run.page.evaluate("""() => {
        const svg = document.querySelector('.skp-figure-vega-lite > svg');
        const strokes = Array.from(svg.querySelectorAll('path[stroke]')).map(p => p.getAttribute('stroke'));
        return {canvas: document.querySelectorAll('canvas').length, family: svg.querySelector('text').getAttribute('font-family'),
                series: ['#1f4e8c', '#c0632b', '#3b7a57'].every(c => strokes.includes(c)), text: svg.textContent};
    }""")
    results.check("vega-lite: vector output, no canvas in the page", info["canvas"] == 0)
    results.check("vega-lite: text in the page's typeface", "apple-system" in (info["family"] or ""), repr(info["family"]))
    results.check("vega-lite: lines drawn in page.css's series colours", info["series"], repr(info))
    results.check("vega-lite: axis titles and legend present", "input size n" in info["text"] and "n log n" in info["text"], info["text"][:200])
    results.check("vega-lite: no CSP violation (expressions ran in the interpreter)", not run.csp_violations(), repr(run.csp_violations()[:2]))
    run.close()

    # pseudocode: KaTeX math inside, MathML dropped, numbered, captioned.
    run = PageRun(browser, external="abort")
    run.load()
    run.render("p", sample("algorithms.md"))
    info = run.page.evaluate("""() => ({
        math: document.querySelectorAll('.skp-figure-pseudocode .katex').length,
        mathml: document.querySelectorAll('.skp-figure-pseudocode math, .skp-figure-pseudocode annotation').length,
        caption: (document.querySelector('.skp-figure-pseudocode .ps-algorithm.with-caption > .ps-line') || {}).textContent,
        lines: document.querySelectorAll('.skp-figure-pseudocode .ps-linenum').length,
        kw: getComputedStyle(document.querySelector('.ps-keyword')).fontWeight,
        family: getComputedStyle(document.querySelector('.ps-line')).fontFamily, bodyFamily: getComputedStyle(document.body).fontFamily,
        cssom: document.querySelector('.ps-block').style.marginLeft,
        text: document.querySelector('.skp-figure-pseudocode').textContent})""")
    results.check("pseudocode: math typeset by KaTeX", info["math"] >= 10, repr(info["math"]))
    results.check("pseudocode: no MathML copy of the math left", info["mathml"] == 0)
    results.check("pseudocode: caption numbered", (info["caption"] or "").strip().startswith("Algorithm 1"), repr(info["caption"]))
    results.check("pseudocode: lines numbered", info["lines"] >= 15, repr(info["lines"]))
    results.check("pseudocode: in the page's typeface, keywords bold", info["family"] == info["bodyFamily"] and int(info["kw"]) >= 600, repr(info))
    results.check("pseudocode: indentation applied through the CSSOM", info["cssom"].endswith("em"), repr(info["cssom"]))
    results.check("pseudocode: the text of the escaped comment survives", "both halves are sorted now" in info["text"])
    run.close()

    # Code: classes only, colours from page.css; plain fences stay plain.
    run = PageRun(browser, external="abort")
    run.load()
    run.render("c", sample("code.md"))
    info = run.page.evaluate("""() => ({
        blocks: Array.from(document.querySelectorAll('pre > code')).map(c => [c.className, c.querySelectorAll('span').length]),
        kw: getComputedStyle(document.querySelector('.hljs-keyword')).color,
        text: Array.from(document.querySelectorAll('pre > code')).map(c => c.textContent)})""")
    results.check("code: c, x86asm and python coloured", [b[1] > 3 for b in info["blocks"][:3]] == [True] * 3, repr(info["blocks"]))
    results.check("code: a text fence stays plain", info["blocks"][3][1] == 0, repr(info["blocks"]))
    results.check("code: keywords in the page's accent", info["kw"] == "rgb(31, 78, 140)", info["kw"])
    results.check("code: the code itself is unchanged", "total += a[i];" in info["text"][0] and "jecxz done" in info["text"][1], repr(info["text"][:2]))
    run.close()

    # Chemistry and notes.
    run = PageRun(browser, external="abort")
    run.load()
    run.render("n", sample("chemistry.md") + "\n\n" + sample("notes.md"))
    info = run.page.evaluate("""() => ({
        errors: document.querySelectorAll('.katex-error, .katex [style*="color:#a4001d"], .katex .mord[style*="a4001d"]').length,
        arrows: document.querySelectorAll('.katex .x-arrow, .katex svg').length,
        callouts: Array.from(document.querySelectorAll('.skp-callout')).map(c => [c.className.replace('skp-callout skp-callout-', ''), c.querySelector('.skp-callout-title').textContent]),
        unknown: document.querySelectorAll('blockquote').length,
        refs: Array.from(document.querySelectorAll('.skp-fnref')).map(r => r.textContent),
        notes: Array.from(document.querySelectorAll('.skp-footnotes li')).map(l => l.textContent.trim().slice(0, 20))})""")
    results.check("mhchem: \\ce and \\pu typeset without errors", info["errors"] == 0 and info["arrows"] >= 3, repr(info))
    results.check("callouts: eight kinds, custom titles kept", info["callouts"][:3] == [["definition", "Eigenvector"], ["theorem", "Spectral theorem"], ["example", "Example"]]
                  and [c[0] for c in info["callouts"][3:]] == ["tip", "note", "important", "warning", "caution"], repr(info["callouts"]))
    results.check("callouts: an unknown kind stays a quotation", info["unknown"] == 1)
    results.check("footnotes: numbered in order of reference", info["refs"] == ["1", "2"], repr(info["refs"]))
    results.check("footnotes: listed at the end, unreferenced ones left out", len(info["notes"]) == 2 and info["notes"][0].startswith("Some books"), repr(info["notes"]))
    run.close()


def test_everything(browser, results):
    print("everything")
    run, height = render_sample(browser, results, "everything", "Dijkstra's shortest paths", sample("everything.md"), screenshot="everything.png")
    report = check_report(results, "everything", run.last_out, ["dot", "pseudocode", "mermaid", "tikz", "vega-lite"])
    results.check("everything: every figure rendered", all(r["ok"] for r in report), repr(report))
    results.check("everything: loaded what it uses and nothing else", groups_loaded(run) == ["dot", "highlight", "mermaid", "pseudocode", "tikz", "vega-lite"], repr(groups_loaded(run)))
    results.check("everything: TikZ text is in its own fonts, loaded before measuring", run.page.evaluate(
        "() => { const t = document.querySelector('.skp-figure-tikz text'); const fam = t && t.getAttribute('font-family');"
        " return !!fam && Array.from(document.fonts).some(f => f.family.replace(/\"/g, '') === fam && f.status === 'loaded'); }"))
    # TeX and KaTeX are both Computer Modern (x-height 0.4306 em): a TikZ label
    # must come out at the same size as inline math in the text.
    sizes = run.page.evaluate("""() => {
        const svg = document.querySelector('.skp-figure-tikz > svg');
        const t = svg.querySelector('text[font-family^="cmmi"]') || svg.querySelector('text');
        const scale = svg.getBoundingClientRect().width / parseFloat(svg.getAttribute('viewBox').split(/[\\s,]+/)[2]);
        const tex = parseFloat(t.getAttribute('font-size')) * scale;
        const katex = parseFloat(getComputedStyle(document.querySelector('#skp-content > p .katex')).fontSize);
        return {tex, katex, width: svg.getBoundingClientRect().width, natural: parseFloat(svg.getAttribute('width'))};
    }""")
    results.check("everything: TikZ label x-height equals inline math x-height within 1 px",
                  abs(sizes["tex"] - sizes["katex"]) * 0.4306 <= 1.0, repr(sizes))
    results.check("everything: the TikZ figure is drawn at the module's own size", abs(sizes["width"] - sizes["natural"]) <= 1, repr(sizes))
    gaps = run.page.evaluate("""() => {
        const out = [];
        for (const f of document.querySelectorAll('#skp-content > .skp-figure')) {
            const prev = f.previousElementSibling, next = f.nextElementSibling, b = f.getBoundingClientRect();
            out.push([prev ? b.top - prev.getBoundingClientRect().bottom : null, next ? next.getBoundingClientRect().top - b.bottom : null]);
        }
        return out;
    }""")
    results.check("everything: every figure has between 10 and 24 px of air above and below",
                  all((a is None or 10 <= a <= 24) and (b is None or 10 <= b <= 24) for a, b in gaps), repr(gaps))
    run.close()


def test_punctuation_with_math(browser, results):
    """Punctuation touching inline math stays on the math's line. Chrome never
    breaks there, WebKit can (the Mac showed "set S" / ". Then"), so the test
    gives every engine a break opportunity right there (a zero-width space,
    added after rendering) and checks the wrapper still holds the line."""
    print("punctuation with math")
    paras = []
    for n in range(14, 26):
        for j in range(0, 8):
            paras.append(" ".join(["word"] * n) + " " + "i" * j + " leaves the finished set $S$. Then the next sentence goes on.")
    extras = ("Brackets ($x_1$), and quotes “$y$”; then $z$?! end.\n\n$$\\int_0^1 f$$.\n\n"
              "`$x$.` stays code, and a long one $a_1 + a_2 + a_3 + a_4 + a_5 + a_6 + a_7 + a_8 + a_9 + a_{10} + a_{11} + a_{12} + a_{13} + a_{14} + a_{15} + a_{16} + a_{17} + a_{18}$, wraps inside.\n\n"
              "A shortest path leaves the finished set $S$. Then the next sentence goes on and on for a while longer here.")
    content = "\n\n".join(paras) + "\n\n" + extras
    # Narrows the column a quarter pixel at a time from 492 to 150 px, so that at
    # some widths the math is the last thing on a line; at each width, is the
    # full stop on the math's line? Returns [widths tried, widths where it moved].
    PROBE = r"""() => {
      const content = document.getElementById('skp-content');
      const ps = content.querySelectorAll(':scope > p');
      const p = ps[ps.length - 1];
      const m = p.querySelector('.skp-math');
      const dot = m.nextSibling;
      m.parentNode.insertBefore(document.createTextNode('​'), dot);
      const r = document.createRange(); r.setStart(dot, 0); r.setEnd(dot, 1);
      let tried = 0, moved = 0;
      for (let w = 492; w >= 150; w -= 0.25) {
        content.style.width = w + 'px';
        const mr = m.getBoundingClientRect(), dr = r.getBoundingClientRect();
        tried++;
        if (!(dr.top < mr.bottom - 2 && dr.bottom > mr.top + 2)) moved++;
      }
      content.style.width = '';
      return [tried, moved];
    }"""
    # with the fix
    run = PageRun(browser, external="abort", scale=1)
    run.load()
    run.render("punctuation", content)
    info = run.page.evaluate(r"""() => {
      const ps = Array.from(document.querySelectorAll('#skp-content > p'));
      const texts = ps.slice(0, 96).map(p => { const m = p.querySelector('.skp-math'); return [p.textContent, m.textContent]; });
      const wraps = Array.from(document.querySelectorAll('.skp-nobr')).map(w => {
        const m = w.querySelector('.skp-math'); const t = w.textContent; const i = t.indexOf(m.textContent);
        return [t.slice(0, i), t.slice(i + m.textContent.length)];
      });
      const col = document.getElementById('skp-content').getBoundingClientRect();
      let widest = 0;
      for (const el of document.querySelectorAll('#skp-content *')) widest = Math.max(widest, el.getBoundingClientRect().right);
      const extra = ps[96];
      return {texts, wraps, overflow: widest - col.right, extraText: extra.textContent,
              displayWrapped: !!document.querySelector('.skp-nobr .skp-display-math, .skp-nobr .katex-display'),
              code: document.querySelector('code').textContent, longMathLines: (() => { const m = ps[98].querySelector('.katex'); return m.getClientRects().length; })(),
              longWrapped: !!ps[98].querySelector('.skp-nobr')};
    }""")
    expected = [" ".join(["word"] * n) + " " + "i" * j + " leaves the finished set " for n in range(14, 26) for j in range(0, 8)]
    ok_text = all(t == e + m + ". Then the next sentence goes on." for (t, m), e in zip(info["texts"], expected))
    results.check("punctuation: the text content is unchanged, in order", ok_text, repr(info["texts"][:1]))
    results.check("punctuation: wrappers hold only the touching punctuation, never a word",
                  all(re.fullmatch(r"[(\[{'\"‘“«]*", a) and re.fullmatch(r"[.,;:!?)\]}'\"’”»…]*", b) for a, b in info["wraps"])
                  and ["(", "),"] in info["wraps"] and ["“", "”;"] in info["wraps"] and ["", "?!"] in info["wraps"], repr(info["wraps"][-6:]))
    results.check("punctuation: brackets and quotes kept in place",
                  info["extraText"].replace("​", "").startswith("Brackets (x1), and quotes “y”; then z?! end."), repr(info["extraText"]))
    results.check("punctuation: display math and code are left alone", not info["displayWrapped"] and info["code"] == "$x$.", repr(info["code"]))
    results.check("punctuation: long inline math is not wrapped, still breaks inside, nothing overflows",
                  info["longMathLines"] >= 2 and info["overflow"] <= 1 and info["longWrapped"] is False, repr((info["longMathLines"], info["overflow"], info["longWrapped"])))
    tried, moved = run.page.evaluate(PROBE)
    results.check("punctuation: at every column width, given a break opportunity, the full stop stays on the math's line", tried == 1369 and moved == 0, "%d of %d moved" % (moved, tried))
    run.close()
    # without the fix's no-break rule, the same probe does put full stops alone on the next line
    run = PageRun(browser, external="abort", scale=1)
    run.load()
    run.page.evaluate("() => { for (const s of document.styleSheets) if (s.href && s.href.endsWith('page.css')) s.insertRule('.skp-nobr { white-space: normal !important }', s.cssRules.length); }")
    run.render("punctuation", content)
    tried, moved = run.page.evaluate(PROBE)
    results.check("punctuation: the probe does reach the case (without the rule, the full stop wraps alone at some widths)", moved >= 1, "%d of %d moved" % (moved, tried))
    run.close()


TIMELINE_7 = ("timeline\n    title Glaciology milestones\n    1857 : Tyndall's ice experiments\n    1873 : First glacier survey\n"
              "    1911 : Ice cores proposed\n    1931 : Seismic soundings\n    1950 : Radio-echo sounding\n    1990 : Satellite altimetry\n"
              "    2019 : Global glacier mass budget")

SMALLEST_TEXT_JS = r"""(sel) => Array.from(document.querySelectorAll(sel)).map(svg => {
    const vb = svg.getAttribute('viewBox').split(/[\s,]+/).map(Number);
    const scale = svg.getBoundingClientRect().width / vb[2];
    let min = Infinity;
    for (const t of svg.querySelectorAll('text')) {
        if (!t.textContent.trim()) continue;
        let s = parseFloat(getComputedStyle(t).fontSize), inner = t.ownerSVGElement;
        while (inner && inner !== svg) { const v = inner.getAttribute('viewBox').split(/[\s,]+/).map(Number); s *= parseFloat(inner.getAttribute('width')) / v[2]; inner = inner.parentNode.closest('svg'); }
        min = Math.min(min, s * scale);
    }
    return {min, width: svg.getBoundingClientRect().width, text: svg.textContent};
})"""


def test_legibility(browser, results):
    print("legibility")
    # A seven-period timeline: drawn top to bottom, every label readable, nothing lost.
    run = PageRun(browser, external="abort")
    run.load()
    out = run.render("timeline", "```mermaid\n" + TIMELINE_7 + "\n```\n\n```mermaid\n" + TIMELINE_7.replace("timeline", "timeline LR", 1) + "\n```")
    report = report_of(out)
    figs = run.page.evaluate(SMALLEST_TEXT_JS, ".skp-figure-mermaid > svg")
    results.check("legibility: a seven-period timeline renders, with nothing to report", [r["ok"] for r in report] == [True, True] and not any(r["note"] for r in report), repr(report))
    results.check("legibility: its smallest text is at least 7.5 px after scaling (was 3.9)", all(f["min"] >= 7.5 for f in figs), repr([round(f["min"], 2) for f in figs]))
    results.check("legibility: every period and event is still there", all(all(w in " ".join(f["text"].split()) for w in ("1857", "2019", "Tyndall's ice experiments", "Global glacier mass budget", "Glaciology milestones")) for f in figs), repr(figs[0]["text"][:120]))
    results.check("legibility: the timeline's title is a heading's size, not 4ex", run.page.evaluate(
        "() => Math.max(...Array.from(document.querySelectorAll('.skp-figure-mermaid text')).map(t => parseFloat(getComputedStyle(t).fontSize)))") <= 14)
    run.close()

    # Where top to bottom is still too wide (a period with many events), rows of periods.
    many = "timeline\n    title Rows\n" + "\n".join("    %d : %s" % (1900 + 10 * i, " : ".join("event %d.%d with a longer name" % (i, j) for j in range(5))) for i in range(7))
    run = PageRun(browser, external="abort")
    run.load()
    out = run.render("rows", "```mermaid\n" + many + "\n```")
    figs = run.page.evaluate(SMALLEST_TEXT_JS, ".skp-figure-mermaid > svg")
    nested = run.page.evaluate("() => document.querySelectorAll('.skp-figure-mermaid > svg > svg').length")
    results.check("legibility: a timeline still too wide top to bottom is drawn in rows, one figure, one report entry",
                  len(report_of(out)) == 1 and report_of(out)[0]["ok"] and (nested >= 2 or figs[0]["min"] >= 7.5), repr((report_of(out), nested, figs[0]["min"])))
    results.check("legibility: ... and keeps every period", all("%d" % (1900 + 10 * i) in figs[0]["text"] for i in range(7)), figs[0]["text"][:200])
    run.close()

    # Laid out the other way when too wide: Graphviz both ways, Mermaid flowcharts both ways, class
    # and ER diagrams, Vega-Lite rows of facets. All must come out with nothing to report.
    reflow = [
        ("a long LR Graphviz chain", "```dot\ndigraph { rankdir=LR; " + " -> ".join("stage%d" % i for i in range(12)) + " }\n```"),
        ("a Graphviz rank of 30 nodes", "```dot\ndigraph { root -> {" + " ".join("leaf_number_%d" % i for i in range(30)) + "} }\n```"),
        ("a TD flowchart eight branches wide", "```mermaid\nflowchart TD\n" + "\n".join("  A --> B%d[Branch number %d]" % (i, i) for i in range(8)) + "\n```"),
        ("a class diagram eight classes wide", "```mermaid\nclassDiagram\n" + "\n".join("  Base <|-- Derived%d" % i for i in range(8)) + "\n```"),
        ("an ER diagram six entities wide", "```mermaid\nerDiagram\n" + "\n".join("  HUB ||--o{ ENTITY_%d : has" % i for i in range(6)) + "\n```"),
        ("twelve Vega-Lite facets in a row", '```vega-lite\n{"data": {"values": [' + ", ".join('{"g": "group %d", "x": %d, "y": %d}' % (i, j, i * j) for i in range(12) for j in range(3)) +
         ']}, "mark": "point", "encoding": {"column": {"field": "g"}, "x": {"field": "x", "type": "quantitative"}, "y": {"field": "y", "type": "quantitative"}}, "width": 80, "height": 80}\n```'),
    ]
    run = PageRun(browser, external="abort", scale=1)
    run.load()
    out = run.render("reflow", "\n\n".join(src for _, src in reflow) + "\n\n```mermaid\nsequenceDiagram\n" +
                     "\n".join("  P%d->>P%d: message %d" % (i, i + 1, i) for i in range(7)) + "\n```")
    report = report_of(out)
    for (name, _), r in zip(reflow, report):
        results.check("legibility: %s is laid out another way and stays readable" % name, r["ok"] and r["note"] == "", repr(r))
    # A sequence diagram has no other layout: it stays as drawn and the report says so.
    results.check("legibility: a figure whose text ends up under 7.5 px (8-participant sequence) says so in the report, and still renders",
                  report[-1]["ok"] and re.fullmatch(r"smallest text \d+(\.\d)? px after scaling to the column", report[-1]["note"]) is not None, repr(report[-1]))
    run.close()

    # Mermaid packet diagrams: 16 bits a row fits the column.
    run = PageRun(browser, external="abort")
    run.load()
    out = run.render("packet", "```mermaid\npacket-beta\n  0-15: \"Source Port\"\n  16-31: \"Destination Port\"\n  32-63: \"Sequence Number\"\n  64-95: \"Acknowledgment Number\"\n```")
    figs = run.page.evaluate(SMALLEST_TEXT_JS, ".skp-figure-mermaid > svg")
    results.check("legibility: a 32-bit packet diagram keeps its text readable", report_of(out)[0]["note"] == "" and figs[0]["min"] >= 7.5, repr((report_of(out), figs[0]["min"])))
    run.close()

    # Vega-Lite category labels: whole, never cut with an ellipsis; wrapped when the band is too narrow.
    def bars(labels, width, channel="x"):
        other = "y" if channel == "x" else "x"
        values = ", ".join('{"c": %s, "v": %d}' % (json.dumps(l), i + 1) for i, l in enumerate(labels))
        w = (', "width": %d' % width) if width else ""
        return ('```vega-lite\n{"data": {"values": [%s]}, "mark": "bar", "encoding": {"%s": {"field": "c", "type": "nominal", "title": null}, '
                '"%s": {"field": "v", "type": "quantitative"}}%s, "height": 120}\n```' % (values, channel, other, w))
    two = ["Vellan glacier (thickness at centre, m)", "Orrin ice field (thickness at margin, m)"]
    eight = ["Accumulation zone, upper basin", "Equilibrium line altitude", "Ablation zone", "Terminal moraine and outwash plain",
             "Medial moraine", "Crevasse field near the icefall", "Proglacial lake", "Nunatak"]
    run = PageRun(browser, external="abort")
    run.load()
    out = run.render("bands", "\n\n".join([bars(two, 380), bars(two, 200), bars(eight, 440), bars(eight, None, "y")]))
    info = run.page.evaluate("""() => Array.from(document.querySelectorAll('.skp-figure-vega-lite > svg')).map(svg => ({
        text: Array.from(svg.querySelectorAll('text')).map(t => t.textContent).join(' | '),
        multi: Array.from(svg.querySelectorAll('text')).filter(t => t.querySelectorAll('tspan').length > 1).length,
        right: svg.getBoundingClientRect().right}))""")
    results.check("vega-lite labels: all four charts render", all(r["ok"] for r in report_of(out)), repr(report_of(out)))
    for i, (name, labels) in enumerate((("two wide bands", two), ("two narrow bands", two), ("eight bands", eight), ("eight bars across", eight))):
        flat = info[i]["text"].replace(" | ", " ")
        results.check("vega-lite labels: %s: no label cut with an ellipsis, every word there" % name,
                      "…" not in info[i]["text"] and all(all(w in flat for w in l.split()) for l in labels), info[i]["text"][:300])
    results.check("vega-lite labels: two wide bands keep each label on one line", info[0]["multi"] == 0 and two[0] in info[0]["text"], info[0]["text"][:200])
    results.check("vega-lite labels: two narrow bands wrap their labels onto lines", info[1]["multi"] == 2, repr(info[1]["multi"]))
    results.check("vega-lite labels: nothing leaves the column", all(f["right"] <= 552 + 1 for f in info), repr([f["right"] for f in info]))
    run.close()


def test_band_sizes(browser, results):
    """Discrete axes with no size in the spec get bands sized to the category count."""
    print("band sizes")
    def chart(n, ch, facet=False, width=None, labels=None):
        other = "y" if ch == "x" else "x"
        vals = []
        for i in range(n):
            for g in (["north", "south"] if facet else [None]):
                d = {"k": labels[i] if labels else (str(1950 + 3 * i) if n <= 5 else "Year %d" % i), "v": (i * 7) % 11 + 2}
                if g:
                    d["g"] = g
                vals.append(d)
        spec = {"data": {"values": vals}, "mark": "bar",
                "encoding": {ch: {"field": "k", "type": "nominal", "title": "category"}, other: {"field": "v", "type": "quantitative"}}}
        if facet:
            spec["encoding"]["column"] = {"field": "g", "title": None}
        if width:
            spec["width"] = width
        return "```vega-lite\n" + json.dumps(spec) + "\n```"
    long_labels = ["Vellan glacier (thickness at centre, m)", "Orrin ice field (thickness at margin, m)"]
    cases = [("2 vertical", chart(2, "x")), ("5 vertical", chart(5, "x")), ("20 vertical", chart(20, "x")),
             ("2 horizontal", chart(2, "y")), ("5 horizontal", chart(5, "y")), ("20 horizontal", chart(20, "y")),
             ("faceted", chart(3, "x", facet=True)), ("explicit width", chart(2, "x", width=100)),
             ("long labels", chart(2, "x", labels=long_labels))]
    run = PageRun(browser, external="abort", scale=1)
    run.load()
    out = run.render("bands", "\n\n".join(src for _, src in cases))
    info = run.page.evaluate(r"""() => Array.from(document.querySelectorAll('.skp-figure-vega-lite > svg')).map(svg => {
        const bars = Array.from(svg.querySelectorAll('path[fill="#1f4e8c"]')).map(p => p.getBBox());
        const xs = bars.map(b => b.x), ys = bars.map(b => b.y);
        return {n: bars.length, w: Math.min(...bars.map(b => b.width)), h: Math.min(...bars.map(b => b.height)),
                spanX: Math.max(...bars.map(b => b.x + b.width)) - Math.min(...xs), spanY: Math.max(...bars.map(b => b.y + b.height)) - Math.min(...ys),
                natural: parseFloat(svg.getAttribute('width')), shown: svg.getBoundingClientRect().width,
                text: Array.from(svg.querySelectorAll('text')).map(t => t.textContent).join(' | '),
                multi: Array.from(svg.querySelectorAll('text')).filter(t => t.querySelectorAll('tspan').length > 1).length};
    })""")
    c = dict(zip([name for name, _ in cases], info))
    results.check("band sizes: all nine charts render with nothing to report", all(r["ok"] and not r["note"] for r in report_of(out)), repr(report_of(out)))
    results.check("band sizes: two categories make a chart, not a sliver (bars spanning at least 120 px, each at least 40 px wide)",
                  c["2 vertical"]["spanX"] >= 120 and c["2 vertical"]["w"] >= 40, repr(c["2 vertical"]))
    results.check("band sizes: five categories fill a normal plot", 300 <= c["5 vertical"]["spanX"] <= 420, repr(c["5 vertical"]))
    results.check("band sizes: twenty categories stay inside the column, unscaled, bars still bars",
                  c["20 vertical"]["natural"] <= 492 and abs(c["20 vertical"]["natural"] - c["20 vertical"]["shown"]) < 1 and c["20 vertical"]["w"] >= 12, repr(c["20 vertical"]))
    results.check("band sizes: horizontal bars, two categories, bars at least 25 px tall", c["2 horizontal"]["h"] >= 25, repr(c["2 horizontal"]))
    results.check("band sizes: horizontal bars, twenty categories, every label shown", all("Year %d" % i in c["20 horizontal"]["text"] for i in range(20)) and c["20 horizontal"]["h"] >= 12,
                  c["20 horizontal"]["text"][:200])
    results.check("band sizes: a faceted chart fits the column unscaled, its bars at least 30 px", c["faceted"]["n"] == 6 and c["faceted"]["natural"] <= 492 and c["faceted"]["w"] >= 30, repr(c["faceted"]))
    results.check("band sizes: an explicit width still wins", c["explicit width"]["spanX"] <= 100, repr(c["explicit width"]))
    results.check("band sizes: long labels at the new default size wrap onto lines, never cut",
                  c["long labels"]["multi"] == 2 and "…" not in c["long labels"]["text"] and all(w in c["long labels"]["text"].replace(" | ", " ") for l in long_labels for w in l.split()),
                  c["long labels"]["text"][:200])
    run.close()


def test_lazy_loading(browser, results):
    print("lazy loading")
    plain = (sample("math.md") + "\n\n" + sample("figures.md") + "\n\n```\nplain code\n```\n\n```text\nmore\n```\n\n"
             "A note.[^1]\n\n[^1]: Footnote.\n\n> [!NOTE]\n> A callout.\n")
    run = PageRun(browser, external="abort")
    run.load()
    out = run.render("plain", plain)
    new = [p for p, _ in run.internal if not BASE_REQUEST.match(p)]
    results.check("lazy: a page with none of the new kinds requests no new file", not new, repr(new))
    results.check("lazy: its report lists only its svg fences", [r["kind"] for r in report_of(out)] == ["svg"] * 4, repr(report_of(out)))
    run.close()
    for content, want in (("```mermaid\nflowchart LR\n  A --> B\n```", ["mermaid"]),
                          ("```vega-lite\n{\"data\": {\"values\": [{\"a\": 1}]}, \"mark\": \"point\"}\n```", ["vega-lite"]),
                          ("```dot\ndigraph { a -> b }\n```", ["dot"]),
                          ("```algorithm\n\\STATE $x \\gets 1$\n```", ["pseudocode"]),
                          ("```js\nlet x = 1;\n```", ["highlight"]),
                          ("$\\ce{H2O}$", ["mhchem"])):
        run = PageRun(browser, external="abort")
        run.load()
        run.render("one", content)
        results.check("lazy: a page with one %s loads only %s" % (want[0], want[0]), groups_loaded(run) == want, repr(groups_loaded(run)))
        results.check("lazy: %s: each file requested once" % want[0], len([p for p, _ in run.internal]) == len(set(p for p, _ in run.internal)) or
                      want[0] == "dot", repr([p for p, _ in run.internal]))
        run.close()


# A test-only figure module served in place of figures/tikz.js: it echoes
# its source as the library's output, so a test controls exactly what the
# sanitizer receives; "HANG" never settles (and records cancel), "THROW:x"
# rejects with x.
STUB_MODULE = b"""(function () {
    window.SKPageKitFigures.define({
        kind: 'tikz', aliases: [], scripts: [], styles: [], budget: 1500,
        render: function (source, env) {
            window.__stubEnv = env;
            if (source.indexOf('HANG') === 0) return new Promise(function () {});
            if (source.indexOf('THROW:') === 0) return Promise.reject(new Error(source.slice(6).trim()));
            if (source.indexOf('HTML:') === 0) return Promise.resolve({ html: source.slice(5) });
            return Promise.resolve({ svg: source });
        },
        cancel: function () { window.__stubCancelled = (window.__stubCancelled || 0) + 1; }
    });
})();"""
STUB = {"/figures/tikz.js": (200, "text/javascript; charset=utf-8", STUB_MODULE)}


def library_svg_sample(B):
    return ('<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 200 100" width="100%" height="100%" class="lib">\n'
            "<style>@import url(" + B + "/beacon?import); @font-face { font-family: x; src: url(" + B + "/beacon?font) }\n"
            ".a { fill: url(#g) } #root .b { stroke: #123456 } .b { stroke: #ff0000; stroke-width: 2 } .c { fill: blue !important }\n"
            "text { font-family: cmr10; font-size: 9px } .d { fill: url(" + B + "/beacon?css) } @media print { .a { fill: red } }\n"
            ".e:hover { fill: red } .f { fill: var(--x) } .g::before { fill: red } @keyframes k { from { opacity: 0 } }</style>\n"
            '<defs><linearGradient id="g"><stop offset="0" stop-color="#fff"/></linearGradient>'
            '<marker id="m"><path d="M0,0L5,5"/></marker><clipPath id="cp"><rect width="10" height="10"/></clipPath></defs>\n'
            '<g id="root"><rect class="a" id="ra" width="10" height="10"/><path class="b" id="pb" d="M0,0L9,9" marker-end="url(#m)" clip-path="url(#cp)"/>'
            '<rect class="c" id="rc" style="fill: green" width="5" height="5"/>'
            '<use id="u1" href="#m"/><use id="u2" href="' + B + '/beacon?use#m"/><use id="u3" xlink:href="#nowhere"/>'
            '<text id="pua" x="1" y="9">\ue000\ue001\ue0ff</text>'
            '<rect class="d" id="rd" fill="url(' + B + '/beacon?fill)" width="1" height="1"/>'
            '<rect class="e f g" id="re" fill="#00ff00" width="1" height="1"/>'
            '<image href="' + B + '/beacon?img" width="5" height="5"/><foreignObject><div>fo</div></foreignObject>'
            '<a href="javascript:window.__pwned=1"><text>link</text></a><script>window.__pwned=1</script>'
            '<rect onclick="window.__pwned=1" filter="url(' + B + '/beacon?filter#f)" width="1" height="1"/></g></svg>')


def test_library_svg_profile(browser, results, beacon):
    print("library svg profile")
    beacon.hits.clear()
    svg = library_svg_sample(beacon.url)
    run = PageRun(browser, external="continue", overrides=STUB)
    run.load()
    out = run.render("profile", "```tikz\n" + svg + "\n```\n\n```tikz\n" + svg + "\n```\n\nAfter.")
    report = check_report(results, "profile", out, ["tikz", "tikz"])
    results.check("profile: both figures placed", all(r["ok"] for r in report), repr(report))
    info = run.page.evaluate("""() => {
        const svgs = Array.from(document.querySelectorAll('.skp-figure-tikz > svg'));
        const q = (svg, id) => svg.querySelector('[id$="-' + id + '"]');
        return svgs.map(svg => ({
            fillA: q(svg, 'ra').getAttribute('fill'), grad: q(svg, 'g') && q(svg, 'g').id,
            strokeB: q(svg, 'pb').getAttribute('stroke'), widthB: q(svg, 'pb').getAttribute('stroke-width'),
            marker: q(svg, 'pb').getAttribute('marker-end'), markerId: q(svg, 'm') && q(svg, 'm').id,
            clip: q(svg, 'pb').getAttribute('clip-path'),
            fillC: q(svg, 'rc').getAttribute('fill'),
            u1: q(svg, 'u1').getAttribute('href'), u2: q(svg, 'u2').getAttribute('href'), u3: q(svg, 'u3').getAttribute('xlink:href'),
            pua: q(svg, 'pua').textContent, puaFont: q(svg, 'pua').getAttribute('font-family'), puaSize: q(svg, 'pua').getAttribute('font-size'),
            fillD: q(svg, 'rd').getAttribute('fill'), fillE: q(svg, 're').getAttribute('fill'),
            width: svg.getAttribute('width'), height: svg.getAttribute('height'),
            classes: svg.querySelectorAll('[class]').length + (svg.hasAttribute('class') ? 1 : 0),
            banned: svg.querySelectorAll('image, foreignObject, a, script, style').length,
        }));
    }""")
    a, b = info
    results.check("profile: style rules with classes applied (url(#) follows the prefix)", a["fillA"] == "url(#%s)" % a["grad"] and a["grad"].endswith("-g"), repr(a))
    results.check("profile: specificity wins over order", a["strokeB"] == "#123456" and a["widthB"] == "2", repr(a))
    results.check("profile: !important beats an inline style", a["fillC"] == "blue", repr(a))
    results.check("profile: marker and clip-path references stay in the figure", a["marker"] == "url(#%s)" % a["markerId"] and a["clip"].startswith("url(#skp"), repr(a))
    results.check("profile: two figures with the same ids keep their own references", a["grad"] != b["grad"] and b["fillA"] == "url(#%s)" % b["grad"], repr((a["grad"], b["grad"])))
    results.check("profile: a local href is kept, an external or dangling one removed", a["u1"] == "#" + a["markerId"] and a["u2"] is None and a["u3"] is None, repr(a))
    results.check("profile: Private Use Area text survives untouched", a["pua"] == "\ue000\ue001\ue0ff" and a["puaFont"] == "cmr10" and a["puaSize"] == "9px", repr(a))
    results.check("profile: external url() in a rule or an attribute does not survive", a["fillD"] in (None, "none") and "beacon" not in repr(a), repr(a["fillD"]))
    results.check("profile: :hover, var() and ::before rules ignored", a["fillE"] == "#00ff00", repr(a["fillE"]))
    results.check("profile: natural size from the viewBox, not 100%", a["width"] == "200" and a["height"] == "100", repr((a["width"], a["height"])))
    run2 = PageRun(browser, external="abort", overrides=STUB)
    run2.load()
    run2.render("px", "```tikz\n<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 100 50' width='128.8' height='64.4'><rect width='10' height='10'/></svg>\n```\n\n"
                "```tikz\n<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 400 100' width='800px' height='200px'><rect width='10' height='10'/></svg>\n```\n\n"
                "```tikz\n<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 100 50' width='100pt' height='50pt'><rect width='10' height='10'/></svg>\n```")
    dims = run2.page.evaluate("() => Array.from(document.querySelectorAll('.skp-figure-tikz > svg')).map(s => { const b = s.getBoundingClientRect(); return [Math.round(b.width * 10) / 10, Math.round(b.height * 10) / 10]; })")
    results.check("profile: a module's px width and height are its natural size; wider ones scale to the column; other units use the viewBox",
                  dims == [[128.8, 64.4], [492, 123], [100, 50]], repr(dims))
    run2.close()
    results.check("profile: no classes and no banned elements left", a["classes"] == 0 and a["banned"] == 0, repr(a))
    env = run.page.evaluate("() => window.__stubEnv")
    results.check("profile: env carries column, fonts and the page.css palette",
                  env["columnWidth"] == 492 and env["fontSize"] == 11.5 and "apple-system" in env["fontFamily"] and "monospace" in env["monoFamily"]
                  and env["palette"]["accent"] == "#1f4e8c" and len(env["palette"]["series"]) == 6, repr(env))
    assert_clean(results, run, beacon, "profile")
    run.close()

    # Library HTML: styles checked and applied through the CSSOM, nothing else.
    beacon.hits.clear()
    html = ('<div class="ps-root" style="margin-left: 1em; background: url(%s/beacon?bg); position: fixed; color: red">'
            '<span style="height: 2em; vertical-align: -0.5em" onclick="window.__pwned=1">x</span>'
            '<math><mi>leak</mi></math><img src="%s/beacon?img"><a href="javascript:window.__pwned=1">link</a>'
            '<span data-skp-css=\'[["background-image","url(%s/beacon?spoof)"],["color","green"]]\'>y</span>'
            '<style>body{display:none}</style><script>window.__pwned=1</script></div>' % (beacon.url, beacon.url, beacon.url))
    run = PageRun(browser, external="continue", overrides=STUB)
    run.load()
    run.render("html", "```tikz\nHTML:" + html + "\n```")
    info = run.page.evaluate("""() => {
        const f = document.querySelector('.skp-figure-tikz');
        return {root: f.querySelector('.ps-root').getAttribute('style'), span: f.querySelector('span').getAttribute('style'),
                spoof: f.querySelectorAll('span')[1].getAttribute('style'), text: f.textContent,
                banned: f.querySelectorAll('math, img, a, style, script').length};
    }""")
    results.check("library html: allowed declarations kept, url()/unknown ones dropped",
                  info["root"] == "margin-left: 1em; position: fixed; color: red;" or ("margin-left: 1em" in (info["root"] or "") and "url" not in (info["root"] or "")), repr(info))
    results.check("library html: a smuggled data-skp-css is checked again", "url" not in (info["spoof"] or "") and "green" in (info["spoof"] or ""), repr(info["spoof"]))
    results.check("library html: no MathML text, links, images, styles or scripts", info["banned"] == 0 and "leak" not in info["text"], repr(info))
    assert_clean(results, run, beacon, "library html")
    run.close()


def fallback_of(run):
    return run.page.evaluate("""() => Array.from(document.querySelectorAll('.skp-figure-fallback')).map(f => ({
        note: f.querySelector('.skp-figure-note').textContent, source: f.querySelector('pre code').textContent}))""")


def test_fallbacks(browser, results):
    print("fallbacks")
    broken = [
        ("mermaid", "flowchart TD\n    A --> \n    B -->> {{", "there is an error in it", "Mermaid:"),
        ("dot", "digraph { a -> }", "there is an error in it", "Graphviz:"),
        ("vega-lite", '{"mark": "line", "data": ', "there is an error in it", "not valid JSON"),
        ("vega-lite", '{"data": {"url": "data/cars.json"}, "mark": "point"}', "there is an error in it", "must be inline"),
        ("pseudocode", "\\begin{algorithmic}\n\\IF{$x$}\n\\STATE y\n\\end{algorithmic}", "there is an error in it", "pseudocode:"),
    ]
    content = "Before.\n\n" + "\n\n".join("```%s\n%s\n```" % (k, src) for k, src, _, _ in broken) + "\n\nAfter."
    run, _ = render_sample(browser, results, "fallback", "Broken figures", content, screenshot="fallback.png")
    report = check_report(results, "fallback", run.last_out, [k for k, _, _, _ in broken])
    shown = fallback_of(run)
    results.check("fallback: every broken figure became a note and its source", len(shown) == len(broken), repr(shown))
    for (kind, src, reason, note), entry, r in zip(broken, shown, report):
        results.check("fallback: %s: the note is quiet and says why (%s)" % (kind, reason), reason in entry["note"] and entry["note"].endswith("Its source:"), entry["note"])
        results.check("fallback: %s: the source is shown verbatim" % kind, entry["source"] == src, repr(entry["source"]))
        results.check("fallback: %s: the report says what failed: %s" % (kind, note), not r["ok"] and note in r["note"], repr(r))
    text = run.page.evaluate("() => document.getElementById('skp-content').innerText")
    results.check("fallback: the rest of the page is typeset", text.startswith("Before.") and text.rstrip().endswith("After."), text[-60:])
    run.close()

    # A module or library that is not in the bundle (the TikZ folder removed).
    run = PageRun(browser, external="abort", overrides={"/figures/tikz.js": (404, "text/plain; charset=utf-8", b"")})
    run.load()
    out = run.render("missing", "```tikz\n\\begin{tikzpicture}\\draw (0,0) -- (1,1);\\end{tikzpicture}\n```\n\nAfter.")
    r = (report_of(out) or [{}])[0]
    results.check("fallback: a missing module falls back and says so", r.get("ok") is False and "could not load figures/tikz.js" in r.get("note", ""), repr(r))
    results.check("fallback: ... with the reader's note", "did not load" in (fallback_of(run) or [{"note": ""}])[0]["note"], repr(fallback_of(run)))
    run.close()

    # A library that rejects (TeX error, say): its message goes to the report only.
    run = PageRun(browser, external="abort", overrides=STUB)
    run.load()
    out = run.render("reject", "```tikz\nTHROW:TeX error: Undefined control sequence \\foo <b>x</b>\n```")
    r = report_of(out)[0]
    results.check("fallback: a rejected render keeps its message in the report", r["note"] == "TeX error: Undefined control sequence \\foo <b>x</b>", repr(r))
    results.check("fallback: ... and never shows it to the reader as HTML", run.page.evaluate("() => document.querySelectorAll('.skp-figure-fallback b').length") == 0)
    run.close()

    # Too long, and too many.
    run = PageRun(browser, external="abort", scale=1)
    run.load()
    out = run.render("limits", "```mermaid\nflowchart TD\n" + "    A --> B\n" * 3000 + "```\n\n" + "\n\n".join("```algorithm\n\\STATE $x_{%d}$\n```" % i for i in range(13)))
    report = report_of(out)
    results.check("limits: a figure source over 30,000 characters falls back", not report[0]["ok"] and "limit is 30000" in report[0]["note"], repr(report[0]))
    # the oversized one counts too: 14 figures, the 13th and 14th fall back
    results.check("limits: 12 figures per page, the rest fall back", [r["ok"] for r in report[1:]] == [True] * 11 + [False] * 2 and "more than 12" in report[-1]["note"], repr(report[-3:]))
    results.check("limits: a long source is shown cut", "more characters" in fallback_of(run)[0]["source"])
    run.close()


def test_budgets(browser, results):
    print("budgets")
    run = PageRun(browser, external="abort", overrides=STUB)
    run.load()
    t0 = time.time()
    out = run.render("hang", "Before.\n\n```tikz\nHANG\n```\n\n```tikz\n<svg viewBox='0 0 10 10'><rect width='5' height='5'/></svg>\n```\n\nAfter.")
    elapsed = time.time() - t0
    report = report_of(out)
    results.check("budget: a figure that never finishes is stopped at its budget", report[0]["ok"] is False and report[0]["note"] == "timed out after 1.5 s"
                  and 1.4 < elapsed < 4, "%r in %.1f s" % (report[0], elapsed))
    results.check("budget: cancel() was called", run.page.evaluate("() => window.__stubCancelled") == 1)
    results.check("budget: the next figure still renders", report[1]["ok"] is True, repr(report[1]))
    results.check("budget: the reader sees it took too long", "it took too long" in fallback_of(run)[0]["note"])
    run.close()

    # The real thing: a Graphviz layout that runs past 8 s is stopped by
    # terminating its worker; the next graph gets a fresh one.
    edges = set()
    import random
    rnd = random.Random(1)
    while len(edges) < 1500:
        a, b = rnd.randrange(120), rnd.randrange(120)
        if a != b:
            edges.add((a, b))
    dense = "digraph G {\n" + "\n".join("n%d -> n%d;" % e for e in sorted(edges)) + "\n}"
    run = PageRun(browser, external="abort", scale=1)
    run.load()
    t0 = time.time()
    out = run.render("dense", "```dot\n" + dense + "\n```\n\n```dot\ndigraph { a -> b }\n```")
    elapsed = time.time() - t0
    report = report_of(out)
    results.check("budget: a Graphviz layout past 8 s is stopped", report[0]["ok"] is False and report[0]["note"] == "timed out after 8 s" and elapsed < 12,
                  "%r in %.1f s" % (report[0], elapsed))
    results.check("budget: the next graph renders in a fresh worker", report[1]["ok"] is True and
                  len([p for p, _ in run.internal if p == "/figures/dot-worker.js"]) == 2, repr((report[1], run.internal)))
    # A terminated worker that was inside WebAssembly takes Chrome a moment or two to stop.
    for _ in range(25):
        if not run.page.workers:
            break
        run.page.wait_for_timeout(200)
    results.check("budget: no worker left running once the page is done", len(run.page.workers) == 0, repr(run.page.workers))
    run.close()


def test_old_webkit(browser, results):
    print("older WebKit")
    # No WebAssembly under the policy (a WebKit that does not know 'wasm-unsafe-eval').
    no_wasm = CSP.replace(" 'wasm-unsafe-eval'", "")
    run = PageRun(browser, external="abort", csp=no_wasm)
    run.load()
    out = run.render("no wasm", "```dot\ndigraph { a -> b }\n```\n\n```mermaid\nflowchart LR\n  A --> B\n```")
    report = report_of(out)
    results.check("old webkit: without WebAssembly Graphviz falls back and says why", report[0]["ok"] is False and "WebAssembly refused" in report[0]["note"], repr(report[0]))
    results.check("old webkit: ... and the rest of the page is unaffected", report[1]["ok"] is True, repr(report[1]))
    run.close()
    # Workers refused: Graphviz lays out on the main thread and the report says so.
    no_workers = CSP.replace("worker-src 'self' skim-pagekit:", "worker-src 'none'")
    run = PageRun(browser, external="abort", csp=no_workers)
    run.load()
    out = run.render("no workers", "```dot\ndigraph { a -> b }\n```\n\n```dot\ndigraph { c -> d }\n```")
    report = report_of(out)
    results.check("old webkit: without workers Graphviz runs on the main thread", all(r["ok"] for r in report) and
                  report[0]["note"].startswith("laid out on the main thread: worker could not start"), repr(report))
    run.close()


def test_registry(browser, results):
    print("registry")
    run = PageRun(browser, external="abort")
    run.load()
    info = run.page.evaluate("""() => {
        const F = window.SKPageKitFigures;
        const spoof = F.define({kind: 'mermaid', render: () => Promise.resolve({svg: '<svg/>'})});
        let replaced = true;
        try { window.SKPageKitFigures = null; } catch (e) {}
        try { F.define = null; } catch (e) {}
        replaced = window.SKPageKitFigures !== F || typeof F.define !== 'function';
        return {spoof, replaced, frozen: Object.isFrozen(F), kinds: F.kinds(), alias: [F.kindFor('graphviz'), F.kindFor('VegaLite'), F.kindFor('algorithm'), F.kindFor('svg'), F.kindFor('python')],
                problems: F.problems()};
    }""")
    results.check("registry: define() from outside figures/<kind>.js is refused", info["spoof"] is False and any("must be defined by figures/mermaid.js" in p for p in info["problems"]), repr(info))
    results.check("registry: frozen and not replaceable", info["frozen"] and not info["replaced"], repr(info))
    results.check("registry: kinds and aliases", sorted(info["kinds"]) == sorted(["mermaid", "dot", "vega-lite", "pseudocode", "tikz", "graphviz", "vegalite", "algorithm"])
                  and info["alias"] == ["dot", "vega-lite", "pseudocode", None, None], repr(info))
    run.close()
    # A module asking for files outside the bundle is refused at define().
    bad = b"""(function () { window.__ok = window.SKPageKitFigures.define({kind: 'tikz', scripts: ['../page.js'], render: function () {}}); })();"""
    run = PageRun(browser, external="abort", overrides={"/figures/tikz.js": (200, "text/javascript; charset=utf-8", bad)})
    run.load()
    out = run.render("bad module", "```tikz\nx\n```")
    r = report_of(out)[0]
    results.check("registry: a module whose scripts leave the bundle is not defined", run.page.evaluate("() => window.__ok") is False and
                  not r["ok"] and "not a bundle path" in r["note"], repr(r))
    run.close()


def hostile_figure_samples(B):
    return [
        ("mermaid-directives", "```mermaid\n%%{init: {\"securityLevel\": \"loose\", \"htmlLabels\": true, \"flowchart\": {\"htmlLabels\": true}, "
                               "\"themeCSS\": \"body { display: none }\", \"theme\": \"dark\"}}%%\n"
                               "---\nconfig:\n  securityLevel: loose\n  htmlLabels: true\n  themeCSS: \"#skp-page { display: none }\"\n---\n"
                               "flowchart TD\n  A[\"<b onmouseover='window.__pwned=1'>bold</b>\"] --> B[\"<div style='background:red'>x</div>\"]\n"
                               "  classDef hot fill:#f00,stroke:#00f,stroke-width:4px\n  class A hot\n  style B fill:#ff0\n  linkStyle 0 stroke:#0f0\n```"),
        ("mermaid-links", "```mermaid\nflowchart TD\n  A --> B\n  click A \"javascript:window.__pwned=1\"\n  click B href \"%s/beacon?click\"\n"
                          "  C@{ img: \"%s/beacon?img\", label: \"x\" }\n```\n\n"
                          "```mermaid\nsequenceDiagram\n  Alice->>Bob: hi\n  link Alice: Home @ %s/beacon?link\n```\n\n"
                          "```mermaid\nflowchart LR\n  A[\"<img src=x onerror=window.__pwned=1>\"] --> B[\"<script>window.__pwned=1</script>\"]\n```\n\n"
                          "```mermaid\nmindmap\n  root((Topic))\n    A::icon(fa fa-book)\n    B\n```\n\n"
                          "```mermaid\narchitecture-beta\n  service db(database)[Database]\n  service web(server)[Web]\n  db:L -- R:web\n```" % (B, B, B)),
        ("dot", "```dot\ndigraph G {\n  stylesheet=\"%s/beacon?css\"; fontname=\"url(%s/beacon?font)\";\n"
                "  a [URL=\"javascript:window.__pwned=1\", href=\"%s/beacon?href\", tooltip=\"<script>window.__pwned=1</script>\"];\n"
                "  b [image=\"%s/beacon?image\", label=<<IMG SRC=\"%s/beacon?htmlimg\"/>x>];\n"
                "  c [label=\"<img src=x onerror=window.__pwned=1>\", style=\"filled\", fillcolor=\"url(%s/beacon?fill)\"];\n"
                "  a -> b [URL=\"%s/beacon?edge\"]; b -> c;\n}\n```" % (B, B, B, B, B, B, B)),
        ("vega-lite", "```vega-lite\n{\"data\": {\"url\": \"%s/beacon?data\"}, \"mark\": \"point\"}\n```\n\n"
                      "```vega-lite\n{\"data\": {\"values\": [{\"a\": 1, \"u\": \"%s/beacon?img\"}]}, \"mark\": \"image\", \"encoding\": {\"url\": {\"field\": \"u\"}}}\n```\n\n"
                      "```vega-lite\n{\"data\": {\"values\": [{\"a\": 1}]}, \"mark\": \"point\", \"encoding\": {\"href\": {\"value\": \"javascript:window.__pwned=1\"}}}\n```\n\n"
                      "```vega-lite\n{\"data\": {\"values\": [{\"a\": 1}]}, \"transform\": [{\"calculate\": \"constructor.constructor('window.__pwned=1')()\", \"as\": \"b\"}], \"mark\": \"point\"}\n```\n\n"
                      "```vega-lite\n{\"data\": {\"values\": [{\"a\": 1}]}, \"transform\": [{\"filter\": \"window.__pwned = 1\"}], \"mark\": \"point\"}\n```\n\n"
                      "```vega-lite\n{\"data\": {\"sequence\": {\"start\": 0, \"stop\": 1e9}}, \"mark\": \"point\"}\n```\n\n"
                      "```vega-lite\n{\"$schema\": \"%s/beacon?schema\", \"title\": \"<img src=x onerror=window.__pwned=1>\", \"data\": {\"values\": [{\"a\": 1}]}, "
                      "\"mark\": \"text\", \"encoding\": {\"text\": {\"value\": \"<script>window.__pwned=1</script>\"}}, \"config\": {\"font\": \"url(%s/beacon?font)\"}}\n```" % (B, B, B, B)),
        ("pseudocode", "```pseudocode\n\\begin{algorithmic}\n\\STATE $\\href{javascript:window.__pwned=1}{x}$ and $\\url{%s/beacon?url}$ "
                       "and $\\includegraphics{%s/beacon?pg}$\n\\STATE <img src=x onerror=window.__pwned=1> \\textsc{<script>window.__pwned=1</script>}\n"
                       "\\STATE $\\htmlStyle{background:url(%s/beacon?st)}{y}$\n\\end{algorithmic}\n```" % (B, B, B)),
        ("code-and-notes", "```html\n<img src=x onerror=window.__pwned=1><script>window.__pwned=1</script><a href=\"%s/beacon?a\">a</a>\n```\n\n"
                           "```javascript\nfetch('%s/beacon?js'); window.__pwned = 1;\n```\n\n"
                           "$\\ce{\\href{javascript:window.__pwned=1}{x} -> <img src=x onerror=window.__pwned=1>}$\n\n"
                           "> [!NOTE] <img src=x onerror=window.__pwned=1>\n> <script>window.__pwned=1</script>\n\n"
                           "Ref.[^x]\n\n[^x]: <iframe src=\"%s/beacon?fn\"></iframe> <img src=\"%s/beacon?fnimg\">" % (B, B, B, B)),
    ]


def test_hostile_figures(browser, results, beacon):
    for mode, kwargs in (("full", {}), ("sanitizer-only", {"bypass_csp": True})):
        print("hostile figures (%s)" % mode)
        for name, content in hostile_figure_samples(beacon.url):
            beacon.hits.clear()
            run = PageRun(browser, external="continue", scale=1, **kwargs)
            run.load()
            try:
                out = run.render("Hostile: %s" % name, content)
                ok = isinstance(out, dict) and out.get("height", 0) > 0
            except Exception as e:
                ok, out = False, str(e)
            results.check("%s/%s: rendered" % (mode, name), ok, repr(out)[:200])
            assert_clean(results, run, beacon, "%s/%s" % (mode, name))
            if name == "mermaid-directives":
                info = run.page.evaluate("""() => ({fo: document.querySelectorAll('foreignObject').length,
                    text: (document.querySelector('.skp-figure-mermaid') || {}).textContent || '',
                    visible: getComputedStyle(document.getElementById('skp-page')).display,
                    fill: (document.querySelector('.skp-figure-mermaid rect[fill="rgb(255, 0, 0)"], .skp-figure-mermaid rect[fill="#f00"]') ? 'red' : '')})""")
                results.check("%s/%s: directives and front-matter config ignored (no HTML labels, page visible)" % (mode, name),
                              info["fo"] == 0 and info["visible"] != "none" and "bold" in info["text"], repr(info))
                results.check("%s/%s: classDef colours (plain values) still apply" % (mode, name), info["fill"] == "red", repr(info))
            if name == "vega-lite":
                notes = [r["note"] for r in report_of(out)]
                results.check("%s/%s: URL data, image marks, links and runaway sequences refused; expressions cannot reach globals" % (mode, name),
                              [r["ok"] for r in report_of(out)] == [False, False, False, False, False, False, True], repr(notes))
            if mode == "full" and name in ("mermaid-links", "vega-lite"):
                run.page.screenshot(path=os.path.join(OUT, "hostile-%s.png" % name),
                                    clip={"x": 0, "y": 0, "width": PAGE_WIDTH, "height": min(out["height"] if isinstance(out, dict) else 400, 2400)})
            run.close()


# ---------------------------------------------------------------------------
# Page references (round 9): (p. 12) and friends become links to a page index.

REF_LABELS = ["i", "ii", "iii", "iv", "v"] + [str(n) for n in range(1, 41)] + ["A-1", "A-2"]   # 47 pages

REF_CONTENT = r"""Forms: (p. 12), (pp. 12-14), (pp. 12–14), (pp. 4, 7 and 9), page 3, pages 5 and 6, p.7, Page iv, (p. ii), (p. A-2), pp. 1 & 2, pp. 3, 4, and 5.

Not: map. 12, (p. 99), p. xyz, page one, `p. 12`, $p. 12$, p 12, (pp. 0), [see](https://example.com/p.%2012).

- In a list (p. 20)

| t | u |
|---|---|
| cell (p. 21) | x |

> [!NOTE]
> Callout (p. 22)

## Heading (p. 23)

```python
print("p. 12")
```

```algorithm
\STATE see p. 12 and $p. 13$
```

Footnote.[^1]

[^1]: Note (p. 24).
"""

# What each linked span reads and the page index it goes to, in order.
REF_EXPECTED = [("p. 12", 16), ("pp. 12-14", 16), ("pp. 12–14", 16), ("pp. 4", 8), ("7", 11), ("9", 13), ("page 3", 7),
                ("pages 5", 9), ("6", 10), ("p.7", 11), ("Page iv", 3), ("p. ii", 1), ("p. A-2", 46), ("pp. 1", 5), ("2", 6),
                ("pp. 3", 7), ("4", 8), ("5", 9), ("p. 20", 24), ("p. 21", 25), ("p. 22", 26), ("p. 23", 27), ("p. 24", 28)]

REF_SPANS_JS = r"""() => Array.from(document.querySelectorAll('.skp-pageref')).map(e => {
    const r = document.createRange(); r.selectNodeContents(e);
    return {text: e.textContent, attrs: Array.from(e.attributes).map(a => a.name + '=' + a.value), children: e.children.length,
            rects: Array.from(r.getClientRects()).filter(b => b.width > 0.5 && b.height > 0.5).map(b => [b.left, b.top, b.width, b.height])};
})"""


def render_with(run, title, content, options):
    return run.page.evaluate("([t, c, o]) => o === undefined ? window.SKPageKit.render(t, c) : window.SKPageKit.render(t, c, o)", [title, content, options])


def test_page_references(browser, results):
    print("page references")
    run = PageRun(browser, external="abort")
    run.load()
    out = render_with(run, "References", REF_CONTENT, {"pageLabels": REF_LABELS})
    spans = run.page.evaluate(REF_SPANS_JS)
    links = out.get("links")
    results.check("refs: every written form is a link, with the right text", [s["text"] for s in spans] == [t for t, _ in REF_EXPECTED],
                  repr([s["text"] for s in spans]))
    # one link entry per line box: a span that wraps has two
    want_pages = [p for (_, p), sp in zip(REF_EXPECTED, spans) for _ in sp["rects"]]
    results.check("refs: each goes to the right page index (a printed label wins over a plain number; roman labels; A-2)",
                  isinstance(links, list) and len(spans) == len(REF_EXPECTED) and [l["page"] for l in links] == want_pages, repr([l["page"] for l in (links or [])]))
    not_para = run.page.evaluate("() => document.querySelectorAll('#skp-content p')[1].querySelectorAll('.skp-pageref').length")
    results.check("refs: not references: other words ending in p., out of range, unknown labels, code, math, no dot, page 0, a link's URL", not_para == 0, repr(not_para))
    results.check("refs: nothing inside code, algorithms or figures", run.page.evaluate(
        "() => document.querySelectorAll('pre .skp-pageref, code .skp-pageref, .skp-figure .skp-pageref, .katex .skp-pageref').length") == 0)
    results.check("refs: a link is a bare span with a fixed class: no href, no data, no content attribute",
                  all(s["attrs"] == ["class=skp-pageref"] and s["children"] == 0 for s in spans), repr([s["attrs"] for s in spans][:3]))
    flat = [r for sp in spans for r in sp["rects"]]
    results.check("refs: one rectangle per line box, each exactly its text's box (Range client rects)",
                  len(links) == len(flat) and all(abs(a - b) < 0.02 for r, l in zip(flat, links) for a, b in zip(r, [l["x"], l["y"], l["w"], l["h"]])),
                  repr((flat[:2], links[:2])))
    colours = run.page.evaluate("() => Array.from(new Set(Array.from(document.querySelectorAll('.skp-pageref')).map(e => { const s = getComputedStyle(e); return s.color + '|' + s.textDecorationLine + '|' + s.fontWeight; })))")
    results.check("refs: quietly a link: the accent colour, no underline, weight unchanged except in the heading",
                  colours and all(c.startswith("rgb(31, 78, 140)|none|") for c in colours) and len(set(c.split("|")[2] for c in colours)) <= 2, repr(colours))
    run.close()

    # References are kept whole on a line: moved along a line across every position, none splits.
    paras = "\n\n".join(" ".join(["word"] * n) + " " + "i" * j + " as shown in (pp. 12–14) of the text." for n in range(12, 18) for j in range(0, 8))
    run = PageRun(browser, external="abort")
    run.load()
    out = render_with(run, "Whole", paras, {"pageLabels": REF_LABELS})
    spans = run.page.evaluate(REF_SPANS_JS)
    results.check("refs: a reference is never split between p. and its number (48 positions, one rectangle each)",
                  len(spans) == 48 and all(len(sp["rects"]) == 1 for sp in spans) and len(out["links"]) == 48, repr([len(sp["rects"]) for sp in spans]))
    run.close()
    # The code still gives one rectangle per line box: with the no-break rule switched off, a reference that wraps gives two.
    run = PageRun(browser, external="abort")
    run.load()
    run.page.evaluate("() => { for (const s of document.styleSheets) if (s.href && s.href.endsWith('page.css')) s.insertRule('.skp-pageref { white-space: normal !important }', s.cssRules.length); }")
    out = render_with(run, "Wrap", paras, {"pageLabels": REF_LABELS})
    spans = run.page.evaluate(REF_SPANS_JS)
    wrapped = [i for i, s in enumerate(spans) if len(s["rects"]) == 2]
    flat = [r for s in spans for r in s["rects"]]
    results.check("refs: a reference that wraps gives two rectangles, both to its page", wrapped and len(out["links"]) == len(flat)
                  and all(l["page"] == 16 for l in out["links"]), "%d wrapped of %d" % (len(wrapped), len(spans)))
    results.check("refs: every rectangle is its own text's line box (Range client rects)",
                  all(abs(a - b) < 0.02 for r, l in zip(flat, out["links"]) for a, b in zip(r, [l["x"], l["y"], l["w"], l["h"]])), repr((flat[:2], out["links"][:2])))
    run.close()

    # Labels: numbers that are not indices, out of range, and no labels at all.
    run = PageRun(browser, external="abort")
    run.load()
    out = render_with(run, "Labels", "(p. 1), (p. 3), (p. 4), (p. 5), (p. xiv).", {"pageLabels": ["xiv", "1", "2", "3"]})
    results.check("refs: labels decide: 1 -> index 1, 3 -> index 3, xiv -> index 0; 4 is a plain page number (index 3); 5 is out of range",
                  [l["page"] for l in out["links"]] == [1, 3, 3, 0] and [s["text"] for s in run.page.evaluate(REF_SPANS_JS)] == ["p. 1", "p. 3", "p. 4", "p. xiv"],
                  repr(out["links"]))
    run.close()

    # Hostile: content and labels can only ever produce a span and an index.
    B = "http://127.0.0.1:9"
    hostile = ('[p. 12](javascript:window.__pwned=1) <a href="%s/beacon?a" onclick="window.__pwned=1">p. 13</a> '
               '<span class="skp-pageref" data-page="5" onclick="window.__pwned=1">p. 14 fake</span> (p. <img src=x onerror=window.__pwned=1>) '
               '(p. "><script>window.__pwned=1</script>) (p. 15)' % B)
    labels = ['<img src=x onerror=window.__pwned=1>', 'javascript:window.__pwned=1', '"><script>window.__pwned=1</script>'] + [str(n) for n in range(4, 20)]
    for mode, kwargs in (("full", {}), ("sanitizer-only", {"bypass_csp": True})):
        run = PageRun(browser, external="abort", **kwargs)
        run.load()
        out = render_with(run, "Hostile refs", hostile, {"pageLabels": labels})
        info = run.page.evaluate("""() => ({
            pwned: window.__pwned, spans: Array.from(document.querySelectorAll('.skp-pageref')).map(e => [e.textContent, e.attributes.length]),
            hrefs: document.querySelectorAll('#skp-content [href], #skp-content [onclick], #skp-content [data-page]').length,
            html: document.getElementById('skp-page').innerHTML})""")
        results.check("refs/%s: nothing ran, no element has a target, links are spans with only a class" % mode,
                      info["pwned"] is None and info["hrefs"] == 0 and all(n == 1 for _, n in info["spans"]), repr(info["spans"]))
        results.check("refs/%s: page links are integer indices into the labels, nothing else" % mode,
                      all(sorted(l) == ["h", "page", "w", "x", "y"] and isinstance(l["page"], int) and 0 <= l["page"] < len(labels) for l in out["links"]), repr(out["links"]))
        results.check("refs/%s: a label from the PDF never reaches the page" % mode,
                      "onerror=window" not in info["html"].replace("&lt;img src=x onerror=window.__pwned=1&gt;", "") and "javascript:window" not in info["html"],
                      info["html"][:300])
        results.check("refs/%s: the spoofed span is plain text, the real ones resolve" % mode,
                      [t for t, _ in info["spans"]] == ["p. 12", "p. 13", "p. 14", "p. 15"], repr(info["spans"]))
        run.close()
    # Junk options are ignored, not trusted.
    for junk in ("labels", {"pageLabels": "1,2,3"}, {"pageLabels": None}):
        run = PageRun(browser, external="abort")
        run.load()
        out = render_with(run, "Junk", "See (p. 1).", junk)
        results.check("refs: junk options %s: renders, links nothing" % json.dumps(junk)[:40],
                      out["height"] > 0 and not out.get("links") and run.page.evaluate("() => document.querySelectorAll('.skp-pageref').length") == 0, repr(out))
        run.close()
    # Entries that are not strings still count as pages (with no label): numbers resolve, nothing else does.
    run = PageRun(browser, external="abort")
    run.load()
    out = render_with(run, "Junk", "See (p. 1) and (p. 5) and (p. [object Object]).", {"pageLabels": [1, None, {"toString": "x"}, ["1"]]})
    results.check("refs: non-string labels count as unlabelled pages: p. 1 -> 0, p. 5 out of range", [l["page"] for l in out["links"]] == [0], repr(out["links"]))
    run.close()


def test_page_references_sample(browser, results):
    """A study page with references, as the app would typeset it, for the eye."""
    print("page references sample")
    labels = ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x", "xi", "xii"] + [str(n) for n in range(1, 81)] + ["A-%d" % n for n in range(1, 9)]
    run = PageRun(browser, external="abort")
    run.load()
    out = render_with(run, "Mass balance and the equilibrium line", sample("references.md"), {"pageLabels": labels})
    texts = [s["text"] for s in run.page.evaluate(REF_SPANS_JS)]
    results.check("refs sample: every reference in the page links", texts == ["p. 41", "pp. 44\u201346", "pp. 47", "52", "58", "p. 39", "p. 47", "p. 52", "p. 58",
                                                                         "p. xii", "pp. A-3\u2013A-5", "p. 60"], repr(texts))
    results.check("refs sample: printed labels resolve: p. 41 -> index 52, p. xii -> 11, pp. A-3-A-5 -> index of A-3",
                  [l["page"] for l in out["links"]][:1] == [52] and 11 in [l["page"] for l in out["links"]] and labels.index("A-3") in [l["page"] for l in out["links"]],
                  repr([l["page"] for l in out["links"]]))
    run.page.screenshot(path=os.path.join(OUT, "references.png"), clip={"x": 0, "y": 0, "width": PAGE_WIDTH, "height": out["height"]})
    run.close()


def test_page_references_off(browser, results):
    """Without labels the page is exactly what the last committed page.js made: the DOM byte for byte."""
    print("page references off")
    import subprocess
    try:
        old = subprocess.run(["git", "-C", FIND_AND_ASK, "show", "HEAD:FindAndAsk/PageKit/page.js"], capture_output=True, check=True).stdout
    except Exception as e:
        results.check("refs-off: the committed page.js is readable from git", False, repr(e))
        return
    override = {"/page.js": (200, "text/javascript; charset=utf-8", old)}
    content = sample("math.md") + "\n\n" + sample("structure.md") + "\n\n" + sample("notes.md") + "\n\nSee (p. 12) and pp. 4–6.\n\n" + sample("everything.md")
    doms = {}
    for name, kwargs, options in (("committed page.js", {"overrides": override}, None), ("no options", {}, None),
                                  ("empty options", {}, {}), ("empty labels", {}, {"pageLabels": []})):
        run = PageRun(browser, external="abort", scale=1, **kwargs)
        run.load()
        out = render_with(run, "Same page", content, options)
        doms[name] = (run.page.evaluate("() => document.getElementById('skp-page').outerHTML"), sorted(out))
        run.close()
    base = doms["committed page.js"]
    for name in ("no options", "empty options", "empty labels"):
        results.check("refs-off: %s: the page's DOM is byte for byte the committed page.js's (%d bytes), and no links key" % (name, len(base[0])),
                      doms[name][0] == base[0] and doms[name][1] == ["figures", "height"], "differs at %d" % next((i for i, (a, b) in enumerate(zip(doms[name][0], base[0])) if a != b), -1))



# ---------------------------------------------------------------------------
# Bundle

EXPECTED_CSP = ("default-src 'none'; script-src 'self' skim-pagekit: 'wasm-unsafe-eval'; style-src 'self' skim-pagekit: 'unsafe-inline'; "
                "font-src 'self' skim-pagekit:; img-src 'none'; connect-src 'self' skim-pagekit:; media-src 'none'; object-src 'none'; "
                "frame-src 'none'; child-src 'none'; worker-src 'self' skim-pagekit:; manifest-src 'none'; form-action 'none'; base-uri 'none'")

# What every page loads (page.html's own files): must stay small, a page without
# figures pays only this. Then a ceiling per lazily loaded folder, so a vendor
# update that balloons is noticed.
CORE_FILES = ["page.html", "page.css", "page.js", "polyfills.js", "figures/registry.js", "vendor/katex/katex.min.js",
              "vendor/katex/katex.min.css", "vendor/marked/marked.umd.js", "vendor/dompurify/purify.min.js"]
FOLDER_CEILINGS = {          # bytes
    "vendor/katex": 1_200_000,           # with its fonts and mhchem
    "vendor/marked": 100_000,
    "vendor/dompurify": 100_000,
    "vendor/mermaid": 6_500_000,
    "vendor/viz": 1_500_000,
    "vendor/vega": 900_000,
    "vendor/pseudocode": 60_000,
    "vendor/highlight": 260_000,
    "vendor/tikzjax": 12_000_000,        # the TikZ owner's; see its own tests
    "figures": 150_000,
}


def objc_content_types():
    source = open(TYPESETTER_M, encoding="utf-8").read()
    m = re.search(r"contentTypes = @\{(.*?)\};", source, re.S)
    return dict(re.findall(r'@"(\w+)": @"([^"]+)"', m.group(1))) if m else {}


def test_bundle(results):
    print("bundle")
    results.check("bundle: page.html <meta> policy equals the header in SKAskPageTypesetter.m", meta_csp() == CSP, "\n meta: %s\n objc: %s" % (meta_csp(), CSP))
    results.check("bundle: the policy is the round-8 policy, exactly", CSP == EXPECTED_CSP, "\n got:  %s\n want: %s" % (CSP, EXPECTED_CSP))
    results.check("bundle: no eval, no inline script, no images, no frames, no external origin in the policy",
                  "'unsafe-eval'" not in CSP and "script-src 'self' skim-pagekit: 'wasm-unsafe-eval';" in CSP and "img-src 'none'" in CSP
                  and "frame-src 'none'" in CSP and not re.search(r"https?:|\*|data:|blob:", CSP))
    results.check("bundle: the harness serves the same file types as the scheme handler", objc_content_types() == CONTENT_TYPES,
                  "%r vs %r" % (objc_content_types(), CONTENT_TYPES))
    total, served, unserved, sizes = 0, [], [], {}
    for root, dirs, files in os.walk(PAGEKIT):
        for f in files:
            full = os.path.join(root, f)
            size = os.path.getsize(full)
            total += size
            rel = os.path.relpath(full, PAGEKIT).replace(os.sep, "/")
            sizes[rel] = size
            (served if bundle_file_for("/" + rel)[0] else unserved).append("/" + rel)
    core = sum(sizes.get(f, 0) for f in CORE_FILES) + sum(v for k, v in sizes.items() if k.startswith("vendor/katex/fonts/"))
    results.check("bundle: what every page may load (page, KaTeX with fonts, marked, DOMPurify, registry) is under 1.5 MB", core < 1_500_000, "%d bytes" % core)
    for folder, ceiling in FOLDER_CEILINGS.items():
        size = sum(v for k, v in sizes.items() if k.startswith(folder + "/"))
        results.check("bundle: %s under %.1f MB" % (folder, ceiling / 1e6), size < ceiling, "%d bytes" % size)
    known = ["page.html", "page.css", "page.js", "polyfills.js"] + list(FOLDER_CEILINGS) + ["vendor/VERSIONS"]
    stray = [k for k in sizes if not any(k == p or k.startswith(p + "/") for p in known)]
    results.check("bundle: every file belongs to a known folder", not stray, repr(stray))
    results.check("bundle: only licences and VERSIONS are not servable", all(re.search(r"/(LICENSE[^/]*|VERSIONS)$", u) for u in unserved), repr(unserved))
    results.check("bundle: fonts are woff2 only", not [s for s in served if re.search(r"\.(woff|ttf|otf|eot)$", s)])
    for f in ["vendor/mermaid/mermaid.min.js", "vendor/viz/viz-global.js", "vendor/vega/vega.min.js", "vendor/vega/vega-lite.min.js",
              "vendor/vega/vega-interpreter.js", "vendor/pseudocode/pseudocode.min.js", "vendor/highlight/highlight.min.js",
              "vendor/katex/contrib/mhchem.min.js"]:
        results.check("bundle: %s present" % f, f in sizes)
    for folder in ["vendor/mermaid", "vendor/viz", "vendor/vega", "vendor/pseudocode", "vendor/highlight", "vendor/katex", "vendor/marked", "vendor/dompurify"]:
        results.check("bundle: %s carries its licence" % folder, any(k.startswith(folder + "/LICENSE") for k in sizes))
    versions = open(os.path.join(PAGEKIT, "vendor", "VERSIONS"), encoding="utf-8").read()
    for name in ["mermaid 12.4.1", "@viz-js/viz 3.31.0", "vega 6.4.0", "vega-lite 6.5.0", "vega-interpreter 2.3.2", "pseudocode 2.4.1",
                 "@highlightjs/cdn-assets 11.12.0", "katex 0.19.1"]:
        results.check("bundle: VERSIONS records %s" % name, name in versions)
    css = open(os.path.join(PAGEKIT, "vendor", "katex", "katex.min.css"), encoding="utf-8").read()
    missing = [u for u in re.findall(r"url\(([^)]+)\)", css) if not os.path.isfile(os.path.join(PAGEKIT, "vendor", "katex", u.strip("'\"")))]
    results.check("bundle: every font KaTeX's CSS names is in the bundle", not missing, repr(missing))
    for path in ("/../SKAskPageTypesetter.m", "/vendor/../page.html", "/.hidden.js", "/vendor/katex/LICENSE", "/page.html.", "/a%00.js"):
        results.check("bundle: scheme rules refuse %s" % path, bundle_file_for(unquote(path))[0] is None)
    # No library may reach eval: the ones that contain it are never run that way
    # (Vega runs with its interpreter); the policy refuses it anyway.
    for f in ["figures/registry.js", "figures/mermaid.js", "figures/dot.js", "figures/dot-worker.js", "figures/vega-lite.js",
              "figures/pseudocode.js", "page.js"]:
        text = re.sub(r"/\*[\s\S]*?\*/|^\s*//.*$", "", open(os.path.join(PAGEKIT, f), encoding="utf-8").read(), flags=re.M)
        results.check("bundle: %s has no eval, new Function or string timers" % f,
                      not re.search(r"\beval\s*\(|new Function|Function\s*\(\s*['\"]|setTimeout\s*\(\s*['\"]", text))
    print("        bundle: %d files, %d bytes; every page: %d bytes" % (len(served) + len(unserved), total, core))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--chrome", default="/usr/bin/google-chrome")
    parser.add_argument("--keep-going", action="store_true")
    parser.add_argument("--only", default="", help="run only the tests whose function name contains this")
    args = parser.parse_args()
    os.makedirs(OUT, exist_ok=True)
    results = Results(args.keep_going)
    beacon = Beacon()
    if not args.only or args.only in "test_bundle":
        test_bundle(results)
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=args.chrome, headless=True,
                                    args=["--disable-background-networking", "--no-first-run", "--disable-component-update",
                                          "--disable-domain-reliability", "--disable-sync", "--metrics-recording-only"])
        tests = [test_math, test_figures, test_structure, test_wide, test_title_is_data, test_light_only,
                 test_short_and_long, test_render_once, test_kind_samples, test_kind_details, test_everything,
                 test_lazy_loading, test_fallbacks, test_budgets, test_old_webkit, test_registry, test_punctuation_with_math, test_legibility, test_band_sizes, test_page_references, test_page_references_sample, test_page_references_off]
        for test in tests:
            if args.only and args.only not in test.__name__:
                continue
            try:
                test(browser, results)
            except Exception:
                results.failed.append("%s raised" % test.__name__)
                traceback.print_exc()
        for test in (test_hostile, test_csp_alone, test_library_svg_profile, test_hostile_figures):
            if args.only and args.only not in test.__name__:
                continue
            try:
                test(browser, results, beacon)
            except Exception:
                results.failed.append("%s raised" % test.__name__)
                traceback.print_exc()
        browser.close()
    beacon.stop()
    print()
    print("%d passed, %d failed" % (results.passed, len(results.failed)))
    for f in results.failed:
        print("  FAILED: %s" % f)
    print("screenshots in %s" % OUT)
    return 1 if results.failed else 0


if __name__ == "__main__":
    sys.exit(main())
