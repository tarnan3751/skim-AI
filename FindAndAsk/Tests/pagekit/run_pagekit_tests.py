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

Usage: python3 run_pagekit_tests.py [--chrome /usr/bin/google-chrome] [--keep-going]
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
    def __init__(self, browser, *, bypass_csp=False, external="continue", color_scheme="light", scale=2):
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
                "Content-Security-Policy": CSP,
                "X-Content-Type-Options": "nosniff",
                "Cache-Control": "no-store",
                "Access-Control-Allow-Origin": "*",
            }
            if filename and os.path.isfile(filename):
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
        if (!/^font-size: [\d.]+px;?$/.test(v.trim())) problems.push('style attribute ' + JSON.stringify(v) + ' on <' + name + '>');
      }
      if (n === 'data-tex' || n === 'data-skp' || n === 'data-skp-inline') problems.push('leftover ' + n);
    }
  }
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
# Bundle

def test_bundle(results):
    print("bundle")
    results.check("bundle: page.html <meta> policy equals the header in SKAskPageTypesetter.m", meta_csp() == CSP, "\n meta: %s\n objc: %s" % (meta_csp(), CSP))
    total, served, unserved = 0, [], []
    for root, dirs, files in os.walk(PAGEKIT):
        for f in files:
            full = os.path.join(root, f)
            total += os.path.getsize(full)
            rel = "/" + os.path.relpath(full, PAGEKIT).replace(os.sep, "/")
            (served if bundle_file_for(rel)[0] else unserved).append(rel)
    results.check("bundle: under 2 MB", total < 2 * 1024 * 1024, "%d bytes" % total)
    results.check("bundle: only licences and VERSIONS are not servable", all(re.search(r"/(LICENSE[^/]*|VERSIONS)$", u) for u in unserved), repr(unserved))
    results.check("bundle: fonts are woff2 only", not [s for s in served if re.search(r"\.(woff|ttf|otf|eot)$", s)])
    css = open(os.path.join(PAGEKIT, "vendor", "katex", "katex.min.css"), encoding="utf-8").read()
    missing = [u for u in re.findall(r"url\(([^)]+)\)", css) if not os.path.isfile(os.path.join(PAGEKIT, "vendor", "katex", u.strip("'\"")))]
    results.check("bundle: every font KaTeX's CSS names is in the bundle", not missing, repr(missing))
    for path in ("/../SKAskPageTypesetter.m", "/vendor/../page.html", "/.hidden.js", "/vendor/katex/LICENSE", "/page.html.", "/a%00.js"):
        results.check("bundle: scheme rules refuse %s" % path, bundle_file_for(unquote(path))[0] is None)
    print("        bundle: %d files, %d bytes" % (len(served) + len(unserved), total))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--chrome", default="/usr/bin/google-chrome")
    parser.add_argument("--keep-going", action="store_true")
    args = parser.parse_args()
    os.makedirs(OUT, exist_ok=True)
    results = Results(args.keep_going)
    beacon = Beacon()
    test_bundle(results)
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=args.chrome, headless=True,
                                    args=["--disable-background-networking", "--no-first-run", "--disable-component-update",
                                          "--disable-domain-reliability", "--disable-sync", "--metrics-recording-only"])
        tests = [test_math, test_figures, test_structure, test_wide, test_title_is_data, test_light_only,
                 test_short_and_long, test_render_once]
        for test in tests:
            try:
                test(browser, results)
            except Exception:
                results.failed.append("%s raised" % test.__name__)
                traceback.print_exc()
        for test in (test_hostile, test_csp_alone):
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
