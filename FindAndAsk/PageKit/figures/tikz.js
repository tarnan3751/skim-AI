/*
 * ```tikz figures: TikZ typeset by real TeX (TikZJax: TeX compiled to
 * WebAssembly with a preloaded LaTeX + PGF/TikZ format, DVI turned into
 * SVG), all of it inside a dedicated worker.
 *
 * - The worker (vendor/tikzjax/sk-tikz-worker.js, a classic worker that
 *   loads run-tex.js) is created on first use and kept for the page's later
 *   figures; cancel() terminates it, which stops TeX wherever it is (an
 *   endless \loop included) and releases its 160 MB memory. The next figure
 *   gets a fresh worker.
 * - The worker has no network of its own: it asks this page for the bundle
 *   files it needs by name (tex.wasm.gz, core.dump.gz, tex_files/*.gz; it
 *   refuses every other name itself) and this page fetches them from the
 *   bundle's own origin, once per page load. The files are gunzipped in the
 *   worker (pako, inside run-tex.js) and WebAssembly is instantiated from an
 *   ArrayBuffer: no DecompressionStream, no streaming compilation, no
 *   application/wasm content type needed.
 * - The fence is TeX for the body of a standalone document. \usepackage
 *   lines are taken out and checked against the packages the bundle has;
 *   \usetikzlibrary / \usepgfplotslibrary go to the preamble; a tikzcd or a
 *   pgfplots axis loads its package by itself. TeX runs in \nonstopmode and
 *   any TeX error rejects the figure with the first error line.
 * - What comes back is untrusted (TeX can put raw SVG into the output with
 *   \special); page.js sanitizes it like a ```svg fence. This file only cuts
 *   the <svg> element out and sizes it so 10 pt TeX text matches the page's
 *   math.
 * - The SVG's text is set in Computer Modern faces from fonts.css; render()
 *   resolves only after every face the SVG names has loaded.
 */
(function () {
    'use strict';

    var registry = window.SKPageKitFigures;
    if (!registry || typeof registry.define !== 'function')
        return;

    var doc = document;
    var WorkerCtor = window.Worker;
    var fetchFn = typeof window.fetch === 'function' ? window.fetch.bind(window) : null;
    var setTimer = window.setTimeout.bind(window);
    var clearTimer = window.clearTimeout.bind(window);
    var DOMParserCtor = window.DOMParser;
    var SerializerCtor = window.XMLSerializer;

    var BASE = 'vendor/tikzjax/';
    var WORKER_URL = BASE + 'sk-tikz-worker.js';
    var ROOT = 'sk-tikz';                 // must match ROOT in sk-tikz-worker.js
    var BUDGET = 15000;                   // ms; the first figure loads and unpacks the 5.8 MB core
    var BACKSTOP = BUDGET + 3000;         // our own limit, in case nobody calls cancel()
    var MAX_SOURCE = 20000;               // characters
    var MAX_SVG = 3 * 1024 * 1024;        // characters of SVG
    var MAX_LOG_LINES = 2000;
    var FONT_WAIT_MS = 5000;
    var FATAL = /^(?:! Emergency stop\.|! TeX capacity exceeded|\*\*\* \(job aborted|! ==> Fatal error)/;
    var TEX_PT_TO_PX = 11.5 * 1.12 / 10;  // 10 pt TeX text = the page's KaTeX size (page.css: .katex 1.12em of 11.5px)

    // \usepackage{...} names that work, mapped to what to load. tikz, pgf and
    // xcolor are in the preloaded format already (xcolor with svgnames).
    var PACKAGES = {
        'tikz': null, 'pgf': null, 'xcolor': null, 'pgfplots': 'pgfplots',
        'tikz-cd': 'tikz-cd', 'tikz-3dplot': 'tikz-3dplot', 'amsmath': 'amsmath',
        'amssymb': 'amssymb', 'amsfonts': 'amsfonts', 'amsbsy': 'amsbsy', 'amstext': 'amstext',
        'amsopn': 'amsopn', 'array': 'array', 'etoolbox': 'etoolbox', 'xparse': 'xparse',
        'ifthen': 'ifthen', 'hf-tikz': 'hf-tikz', 'pgfplotstable': 'pgfplotstable',
        'latexsym': 'latexsym', 'eufrak': 'eufrak', 'euscript': 'euscript', 'eucal': 'eucal', 'mathrsfs': 'mathrsfs', 'mathtools': 'mathtools'
    };
    // The only package options passed on to TeX.
    var PACKAGE_OPTIONS = { 'euscript': ['mathscr', 'mathcal'], 'eucal': ['mathscr', 'mathcal'] };

    // ---------------------------------------------------------------------
    // Source to TeX input

    // Driver additions, before any library is loaded (libraries declare
    // fadings when they load). TikZJax's driver (pgfsys-ximera.def on
    // pgfsys-common-svg.def, pgf 3.1.10) leaves three things unimplemented:
    //  - \pgf@sys@svg@make@defs / @ref@defs, which pattern fills use: the
    //    definition is kept and written as a local <defs> where it is first
    //    used;
    //  - \pgfsys@fadingfrombox / \pgfsys@usefading (fadings, and the shadows
    //    that use them): the fading picture is kept in a box and written as a
    //    local luminance <mask> at each use, placed the way pdfTeX's driver
    //    places its soft mask (the fading's matrix, then centred on the box).
    // Only TeX macros; what they write is checked like any other output.
    var DRIVER_ADDITIONS = '\\makeatletter\\def\\pgf@sys@svg@make@defs#1#2{\\expandafter\\gdef\\csname skp@defs@#1\\endcsname{#2}}\\def\\pgf@sys@svg@ref@defs#1{\\expandafter\\ifx\\csname skp@defs@#1\\endcsname\\relax\\else\\expandafter\\ifx\\csname skp@done@#1\\endcsname\\relax\\expandafter\\gdef\\csname skp@done@#1\\endcsname{}\\pgfsysprotocol@literal{<defs>\\csname skp@defs@#1\\endcsname</defs>}\\fi\\fi}\\newcount\\skp@maskcount\\def\\pgfsys@fadingfrombox#1#2{\\expandafter\\ifx\\csname skp@fb@#1\\endcsname\\relax\\expandafter\\newbox\\csname skp@fb@#1\\endcsname\\fi\\expandafter\\global\\expandafter\\setbox\\csname skp@fb@#1\\endcsname=\\box#2}\\def\\pgfsys@usefading#1#2#3#4#5#6#7{\\expandafter\\ifx\\csname skp@fb@#1\\endcsname\\relax\\pgferror{Undefined fading \'#1\'}\\else\\global\\advance\\skp@maskcount by1 {\\expandafter\\let\\expandafter\\skp@b\\csname skp@fb@#1\\endcsname\\pgf@x=-.5\\wd\\skp@b\\pgf@y=-.5\\ht\\skp@b\\advance\\pgf@y by.5\\dp\\skp@b\\pgf@xa=#6\\relax\\pgf@ya=#7\\relax\\pgfsysprotocol@literal{<defs><mask id="skpmask\\the\\skp@maskcount" maskUnits="userSpaceOnUse" x="-50000" y="-50000" width="100000" height="100000"><g transform="matrix(#2 #3 #4 #5 \\pgf@sys@tonumber\\pgf@xa\\space\\pgf@sys@tonumber\\pgf@ya)"><g transform="translate(\\pgf@sys@tonumber\\pgf@x,\\pgf@sys@tonumber\\pgf@y)">}\\pgfsys@beginscope\\setbox\\pgfutil@tempboxa=\\hbox{\\copy\\skp@b}\\pgfsys@hbox\\pgfutil@tempboxa\\pgfsys@endscope\\pgfsysprotocol@literal{</g></g></mask></defs>}}\\pgf@sys@svg@gs@color{mask="url(\\#skpmask\\the\\skp@maskcount)"}\\fi}\\makeatother';

    function figureError(message) {
        return new Error('TikZ: ' + message);
    }

    function stripComment(line) {
        for (var i = 0; i < line.length; i++) {
            if (line.charAt(i) === '\\')
                i++;
            else if (line.charAt(i) === '%')
                return line.slice(0, i);
        }
        return line;
    }

    // Returns {preamble, body} or throws.
    function prepare(source) {
        var text = String(source).replace(/\r\n?/g, '\n');
        if (text.length > MAX_SOURCE)
            throw figureError('the figure is longer than ' + MAX_SOURCE + ' characters');
        if (/[^\t\n\x20-\x7e -￿]/.test(text))
            throw figureError('the figure contains control characters');

        var packages = [];
        var libraries = [];
        var plotLibraries = [];
        var problem = null;

        var options = {};
        function addPackage(name, optionText) {
            name = name.trim();
            if (!name)
                return;
            if (!Object.prototype.hasOwnProperty.call(PACKAGES, name)) {
                problem = problem || ('package "' + name.slice(0, 40) + '" is not available');
                return;
            }
            if (PACKAGES[name] && packages.indexOf(PACKAGES[name]) < 0)
                packages.push(PACKAGES[name]);
            String(optionText || '').split(',').forEach(function (option) {
                option = option.trim();
                if (option && PACKAGE_OPTIONS[name] && PACKAGE_OPTIONS[name].indexOf(option) >= 0)
                    options[name] = option;
            });
        }
        function addLibraries(list, into) {
            list.split(',').forEach(function (name) {
                name = name.trim();
                if (!name)
                    return;
                if (!/^[A-Za-z0-9][A-Za-z0-9.-]{0,60}$/.test(name))
                    problem = problem || ('library name "' + name.slice(0, 40) + '" is not valid');
                else if (into.indexOf(name) < 0)
                    into.push(name);
            });
        }

        // Preamble commands are taken out line by line (only outside comments),
        // so the line numbers of TeX errors still match the fence.
        var lines = text.split('\n').map(function (line) {
            var code = stripComment(line);
            var rest = code
                .replace(/\\documentclass\s*(?:\[[^\]\n]*\])?\s*\{[^}\n]*\}/g, '')
                .replace(/\\(?:begin|end)\s*\{document\}/g, '')
                .replace(/\\usepackage\s*(?:\[([^\]\n]*)\])?\s*\{([^}\n]*)\}/g, function (m, optionText, names) {
                    names.split(',').forEach(function (name) { addPackage(name, optionText); });
                    return '';
                })
                .replace(/\\usetikzlibrary\s*\{([^}\n]*)\}/g, function (m, names) {
                    addLibraries(names, libraries);
                    return '';
                })
                .replace(/\\usepgfplotslibrary\s*\{([^}\n]*)\}/g, function (m, names) {
                    addLibraries(names, plotLibraries);
                    return '';
                });
            return rest === code ? line : rest;
        });
        if (problem)
            throw figureError(problem);
        var body = lines.join('\n');

        if (/\\begin\s*\{tikzcd\}/.test(body))
            addPackage('tikz-cd');
        if (/\\begin\s*\{(?:axis|semilogxaxis|semilogyaxis|loglogaxis|polaraxis|groupplot|ternaryaxis|smithchart)\}|\\addplot|\\pgfplotsset|\\nextgroupplot/.test(body) || plotLibraries.length)
            addPackage('pgfplots');
        if (/\\tdplot[A-Za-z]/.test(body))
            addPackage('tikz-3dplot');
        // amsmath and amssymb for math in labels, when the figure uses them.
        if (/\\(?:text|mathbb|mathfrak|operatorname|dfrac|tfrac|binom|dbinom|tbinom|boldsymbol|varnothing|leqslant|geqslant|lesssim|gtrsim|square|blacksquare|checkmark|nmid|iint|iiint|overset|underset|xrightarrow|xleftarrow|substack|eqref|DeclareMathOperator)\b|\\begin\s*\{(?:[pbvBV]?matrix|smallmatrix|cases|aligned|gathered|split)\}/.test(body)) {
            addPackage('amsmath');
            addPackage('amssymb');
        }

        // \mathscr is Ralph Smith's Formal Script (mathrsfs) unless euscript
        // or eucal was asked to provide it.
        if (/\\mathscr\b/.test(body) && options.euscript !== 'mathscr' && options.eucal !== 'mathscr')
            addPackage('mathrsfs');
        if (/\\(?:Box|Diamond|mho|Join|lhd|rhd|unlhd|unrhd|leadsto|sqsubset|sqsupset)\b/.test(body))
            addPackage('latexsym');
        if (!/\\begin\s*\{(?:tikzpicture|tikzcd)\}|\\tikz\b/.test(body)) {
            if (!/\\(?:draw|fill|filldraw|path|node|shade|shadedraw|clip|coordinate|foreach|pic|matrix)\b/.test(body))
                throw figureError('the fence has no tikzpicture');
            body = '\\begin{tikzpicture}' + body + '\\end{tikzpicture}';
        }

        // One line, so that TeX's "l.N" is the fence's line N + 1.
        var preamble = '\\nonstopmode' + DRIVER_ADDITIONS;
        packages.forEach(function (name) {
            preamble += '\\usepackage' + (options[name] ? '[' + options[name] + ']' : '') + '{' + name + '}';
        });
        if (packages.indexOf('pgfplots') >= 0 && !/compat\s*=/.test(body))
            preamble += '\\pgfplotsset{compat=1.18}';
        if (libraries.length)
            preamble += '\\usetikzlibrary{' + libraries.join(',') + '}';
        if (plotLibraries.length)
            preamble += '\\usepgfplotslibrary{' + plotLibraries.join(',') + '}';
        return { preamble: preamble, body: body };
    }

    // ---------------------------------------------------------------------
    // Bundle files, fetched by the page for the worker

    var files = Object.create(null);   // name -> Promise<ArrayBuffer|null>

    function bundleFile(name) {
        if (!/^(?:tex\.wasm\.gz|core\.dump\.gz|tex_files\/[A-Za-z0-9_][A-Za-z0-9_.-]*\.gz)$/.test(name) || !fetchFn)
            return Promise.resolve(null);
        if (!files[name]) {
            files[name] = fetchFn(BASE + name, { credentials: 'omit', redirect: 'error' })
                .then(function (response) { return response.ok ? response.arrayBuffer() : null; })
                .catch(function () { return null; });
        }
        return files[name];
    }

    // ---------------------------------------------------------------------
    // The worker

    var worker = null;      // {thread, ready, calls, log, uid}
    var queue = [];         // jobs waiting: {source, resolve, reject}
    var current = null;     // the job running

    function stopWorker() {
        if (!worker)
            return;
        var old = worker;
        worker = null;
        try { old.thread.terminate(); } catch (e) {}
        Object.keys(old.calls).forEach(function (uid) {
            old.calls[uid].reject(figureError('stopped'));
        });
        old.calls = {};
    }

    function call(w, method, args) {
        return new Promise(function (resolve, reject) {
            var uid = ++w.uid;
            w.calls[uid] = { resolve: resolve, reject: reject };
            w.thread.postMessage({ type: 'run', uid: uid, method: method, args: args });
        });
    }

    function startWorker() {
        if (typeof WorkerCtor !== 'function')
            throw figureError('workers are not available');
        if (typeof WebAssembly !== 'object')
            throw figureError('WebAssembly is not available');
        var w = { thread: new WorkerCtor(WORKER_URL), calls: {}, log: [], uid: 0 };
        var initialised;
        var init = new Promise(function (resolve, reject) { initialised = { resolve: resolve, reject: reject }; });
        w.fail = function (message) {
            initialised.reject(figureError(message));
            if (worker === w) {
                Object.keys(w.calls).forEach(function (uid) { w.calls[uid].reject(figureError(message)); });
                w.calls = {};
                stopWorker();
            }
        };
        w.thread.onmessage = function (event) {
            if (worker !== w)
                return;
            var data = event.data;
            if (typeof data === 'string') {
                if (w.log.length < MAX_LOG_LINES)
                    w.log.push(data);
                // After a fatal error TikZJax's TeX never reports that it
                // finished; stop it now rather than wait for the budget.
                if (FATAL.test(data))
                    w.fail(texError(w.log) || 'TeX stopped');
                return;
            }
            if (!data || typeof data !== 'object')
                return;
            switch (data.type) {
            case 'sk-file':
                bundleFile(String(data.name)).then(function (bytes) {
                    if (worker === w)
                        w.thread.postMessage({ type: 'sk-file', id: data.id, bytes: bytes });
                });
                break;
            case 'sk-limit':
                w.fail('the figure produced too much output');
                break;
            case 'init':
                initialised.resolve();
                break;
            case 'result':
            case 'error':
                var pending = w.calls[data.uid];
                if (!pending)
                    return;
                delete w.calls[data.uid];
                if (data.type === 'result')
                    pending.resolve(data.payload);
                else
                    pending.reject(figureError(String((data.error && data.error.message) || 'TeX failed').slice(0, 200)));
                break;
            case 'uncaughtError':
                w.fail(String((data.error && data.error.message) || 'the worker failed').slice(0, 200));
                break;
            }
        };
        w.thread.onerror = function (event) {
            if (event && typeof event.preventDefault === 'function')
                event.preventDefault();
            w.fail('the worker could not run');
        };
        w.ready = init.then(function () { return call(w, 'load', [ROOT]); });
        worker = w;
        return w;
    }

    function texError(log) {
        for (var i = 0; i < log.length; i++) {
            var line = log[i];
            if (line.charAt(0) === '!' || /^\*\*\* \(job aborted/.test(line)) {
                var message = line.replace(/^!\s*/, '').replace(/^\*\*\* /, '').trim();
                for (var j = i + 1; j < Math.min(log.length, i + 12); j++) {
                    var m = /^l\.(\d+)/.exec(log[j]);
                    if (m) {
                        var n = parseInt(m[1], 10) - 1;
                        if (n >= 1)
                            message += ' (line ' + n + ')';
                        break;
                    }
                }
                return message.slice(0, 160);
            }
        }
        return null;
    }

    // ---------------------------------------------------------------------
    // Output

    // What TikZJax's SVG is made of (pgfsys-ximera driver + dvi2html). TeX
    // can add raw markup with \special{dvisvgm:raw ...}, so everything else
    // is dropped here, before page.js's own sanitizer sees it.
    var SVG_NS = 'http://www.w3.org/2000/svg';
    var ELEMENTS = ['svg', 'g', 'path', 'text', 'tspan', 'defs', 'clipPath', 'mask', 'linearGradient', 'radialGradient',
        'stop', 'pattern', 'use', 'rect', 'circle', 'ellipse', 'line', 'polyline', 'polygon', 'marker', 'symbol'];
    var PAINT = ['fill', 'fill-opacity', 'fill-rule', 'stroke', 'stroke-width', 'stroke-opacity', 'stroke-dasharray',
        'stroke-dashoffset', 'stroke-linecap', 'stroke-linejoin', 'stroke-miterlimit', 'opacity', 'stop-color',
        'stop-opacity', 'clip-path', 'clip-rule', 'mask', 'font-family', 'font-size', 'font-weight', 'font-style',
        'text-anchor', 'alignment-baseline', 'dominant-baseline', 'visibility', 'display'];
    var GEOMETRY = ['d', 'transform', 'x', 'y', 'x1', 'y1', 'x2', 'y2', 'cx', 'cy', 'r', 'rx', 'ry', 'fx', 'fy', 'width',
        'height', 'points', 'offset', 'viewBox', 'preserveAspectRatio', 'gradientUnits', 'gradientTransform',
        'spreadMethod', 'patternUnits', 'patternContentUnits', 'patternTransform', 'maskUnits', 'maskContentUnits',
        'clipPathUnits', 'markerWidth', 'markerHeight', 'markerUnits', 'refX', 'refY', 'orient', 'dx', 'dy', 'id', 'version'];
    var ATTRIBUTES = PAINT.concat(GEOMETRY);
    // Our converted rsfs faces have names of their own (sk-extra-fonts.css).
    var FONT_RENAMES = { 'rsfs5': 'skrsfs5', 'rsfs7': 'skrsfs7', 'rsfs10': 'skrsfs10' };
    var SAFE_VALUE = /^[\w\s#.,%+()\/-]{0,4000}$/;
    var LOCAL_REF = /^url\(#[A-Za-z][\w.-]{0,80}\)$/;

    function safeValue(name, value) {
        value = String(value).trim();
        if (name === 'd' || name === 'points' || name === 'transform' || name === 'gradientTransform' || name === 'patternTransform')
            return /^[\d\s.,eE+()a-zA-Z-]{0,200000}$/.test(value) && !/url|script|:/i.test(value) ? value : null;
        if (name === 'id')
            return /^[A-Za-z][\w.-]{0,80}$/.test(value) ? value : null;
        if (name === 'font-family')
            return /^[A-Za-z0-9]{1,20}$/.test(value) ? (FONT_RENAMES[value] || value) : null;
        if (/url\s*\(/i.test(value))
            return LOCAL_REF.test(value) ? value : null;
        if (!SAFE_VALUE.test(value) || /expression|script|:/i.test(value))
            return null;
        return value;
    }

    function cleanElement(el) {
        Array.prototype.slice.call(el.attributes).forEach(function (attr) {
            var name = attr.name;
            var value = attr.value;
            if (name === 'style') {
                el.removeAttribute(name);
                value.split(';').forEach(function (decl) {
                    var colon = decl.indexOf(':');
                    if (colon < 0)
                        return;
                    var prop = decl.slice(0, colon).trim().toLowerCase();
                    var v = safeValue(prop, decl.slice(colon + 1));
                    if (PAINT.indexOf(prop) >= 0 && v !== null)
                        el.setAttribute(prop, v);
                });
                return;
            }
            if (name === 'xlink:href' || name === 'href') {
                el.removeAttribute(name);
                if (/^#[A-Za-z][\w.-]{0,80}$/.test(value.trim()))
                    el.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', value.trim());
                return;
            }
            if (name === 'xmlns' || name === 'xmlns:xlink')
                return;
            var safe = ATTRIBUTES.indexOf(name) >= 0 && attr.namespaceURI === null ? safeValue(name, value) : null;
            if (safe === null)
                el.removeAttribute(name);
            else if (safe !== value)
                el.setAttribute(name, safe);
        });
    }

    function cleanTree(node) {
        var child = node.firstChild;
        while (child) {
            var nextChild = child.nextSibling;
            if (child.nodeType === 1) {
                if (child.namespaceURI !== SVG_NS || ELEMENTS.indexOf(child.localName) < 0 || child.localName === 'svg') {
                    node.removeChild(child);
                } else {
                    cleanElement(child);
                    cleanTree(child);
                }
            } else if (child.nodeType !== 3) {
                node.removeChild(child);    // comments, processing instructions, CDATA
            }
            child = nextChild;
        }
    }

    // pgf's pattern code relies on <use> (DOMPurify drops it) and on a
    // <pattern> inheriting another pattern's geometry through xlink:href.
    // Resolve both here, within the figure, so the result needs neither.
    var MAX_INLINED_NODES = 20000;
    function resolveReferences(svg) {
        var byId = {};
        Array.prototype.forEach.call(svg.querySelectorAll('[id]'), function (el) { byId[el.getAttribute('id')] = el; });
        function target(el) {
            var ref = el.getAttribute('xlink:href') || el.getAttribute('href') || '';
            return ref.charAt(0) === '#' ? byId[ref.slice(1)] || null : null;
        }
        Array.prototype.forEach.call(svg.getElementsByTagName('pattern'), function (pattern) {
            var source = target(pattern);
            if (source && source.localName === 'pattern') {
                ['width', 'height', 'x', 'y', 'viewBox', 'patternUnits', 'patternContentUnits', 'patternTransform'].forEach(function (name) {
                    if (!pattern.hasAttribute(name) && source.hasAttribute(name))
                        pattern.setAttribute(name, source.getAttribute(name));
                });
                if (!pattern.firstElementChild)
                    Array.prototype.forEach.call(source.childNodes, function (n) { pattern.appendChild(n.cloneNode(true)); });
            }
            pattern.removeAttributeNS('http://www.w3.org/1999/xlink', 'href');
            pattern.removeAttribute('href');
        });
        var budget = MAX_INLINED_NODES;
        for (var pass = 0; pass < 4; pass++) {
            var uses = Array.prototype.slice.call(svg.getElementsByTagName('use'));
            if (!uses.length)
                break;
            uses.forEach(function (use) {
                var source = target(use);
                var g = use.ownerDocument.createElementNS(SVG_NS, 'g');
                if (source && source !== use && !source.contains(use)) {
                    var size = source.getElementsByTagName('*').length + 1;
                    if (size <= budget) {
                        budget -= size;
                        Array.prototype.forEach.call(source.childNodes, function (n) { g.appendChild(n.cloneNode(true)); });
                        Array.prototype.forEach.call(g.querySelectorAll('[id]'), function (el) { el.removeAttribute('id'); });
                    }
                    var x = parseFloat(use.getAttribute('x')) || 0;
                    var y = parseFloat(use.getAttribute('y')) || 0;
                    var transform = (use.getAttribute('transform') || '') + (x || y ? ' translate(' + x + ',' + y + ')' : '');
                    if (transform.trim())
                        g.setAttribute('transform', transform.trim());
                }
                use.parentNode.replaceChild(g, use);
            });
        }
        Array.prototype.forEach.call(svg.querySelectorAll('use'), function (use) { use.parentNode.removeChild(use); });
        Array.prototype.forEach.call(svg.querySelectorAll('symbol'), function (sym) { sym.parentNode.removeChild(sym); });
    }

    // The <svg> element of TikZJax's output, cleaned and sized, as a string; or null.
    function extractSVG(html) {
        html = String(html || '');
        var start = html.search(/<svg[\s>]/i);
        var end = html.toLowerCase().lastIndexOf('</svg>');
        if (start < 0 || end < start)
            return null;
        var text = html.slice(start, end + 6);
        // A picture placed inside another (a fading's picture inside its
        // mask) can come out of dvi2html with an <svg> start tag of its own
        // and no end tag; drop every <svg> start tag after the first.
        var first = text.indexOf('>') + 1;
        text = text.slice(0, first) + text.slice(first).replace(/<svg\b[^>]*>/gi, '');
        if (/<!(?!--)/.test(text))
            return null;   // no DOCTYPE or entity declarations
        // Even an inert parse makes Chrome look at SVG onload handlers (it
        // reports them to the policy); rename every on* attribute first. The
        // allowlist below drops the renamed ones.
        text = text.replace(/([\s"'\/])on([a-z]+\s*=)/gi, '$1x-on$2');
        var parsed = new DOMParserCtor().parseFromString(text, 'image/svg+xml');
        var svg = parsed.documentElement;
        if (!svg || svg.localName !== 'svg' || svg.namespaceURI !== SVG_NS || parsed.getElementsByTagName('parsererror').length)
            return null;
        var width = parseFloat(svg.getAttribute('width'));
        var height = parseFloat(svg.getAttribute('height'));
        var viewBox = svg.getAttribute('viewBox');
        cleanElement(svg);
        cleanTree(svg);
        resolveReferences(svg);
        if (!(width > 0 && height > 0) || !/^[-\d.]+(?:[ ,]+[-\d.]+){3}$/.test(String(viewBox).trim()))
            return null;
        // TeX sizes are in pt (1/72.27 in) as plain numbers in the viewBox;
        // the outer size is set in CSS px so 10 pt text matches the page's math.
        svg.setAttribute('viewBox', viewBox.trim());
        svg.setAttribute('width', (width * TEX_PT_TO_PX).toFixed(2));
        svg.setAttribute('height', (height * TEX_PT_TO_PX).toFixed(2));
        svg.removeAttribute('x');
        svg.removeAttribute('y');
        return new SerializerCtor().serializeToString(svg);
    }

    function fontsUsed(svg) {
        var names = [];
        var re = /font-family="([A-Za-z0-9]{1,20})"/g;
        var m;
        while ((m = re.exec(svg)) !== null) {
            if (names.indexOf(m[1]) < 0)
                names.push(m[1]);
        }
        return names;
    }

    // Load the Computer Modern faces the figure uses, now, so they are in
    // before the page is measured and captured.
    function loadFonts(names) {
        if (!names.length || !doc.fonts || typeof doc.fonts.load !== 'function')
            return Promise.resolve();
        var loads = names.map(function (name) {
            return doc.fonts.load('10px "' + name + '"').catch(function () { return null; });
        });
        return Promise.race([
            Promise.all(loads),
            new Promise(function (resolve) { setTimer(resolve, FONT_WAIT_MS); })
        ]);
    }

    // ---------------------------------------------------------------------
    // Jobs

    function finish(job, error, value) {
        if (job.done)
            return;
        job.done = true;
        clearTimer(job.timer);
        if (current === job)
            current = null;
        if (error)
            job.reject(error);
        else
            job.resolve(value);
        next();
    }

    function next() {
        if (current || !queue.length)
            return;
        var job = current = queue.shift();
        var w;
        try {
            w = worker || startWorker();
        } catch (e) {
            finish(job, e);
            return;
        }
        job.timer = setTimer(function () {
            if (worker === w)
                stopWorker();
            finish(job, figureError('the figure took longer than ' + (BACKSTOP / 1000) + ' s'));
        }, BACKSTOP);
        w.ready.then(function () {
            if (job.done)
                return null;
            w.log = [];
            return call(w, 'texify', [job.tex.body, { addToPreamble: job.tex.preamble, showConsole: 'true' }]);
        }).then(function (html) {
            if (job.done)
                return;
            var log = w.log;
            w.log = [];
            var error = texError(log);
            if (error)
                throw figureError(error);
            if (typeof html !== 'string' || html.length > MAX_SVG + 4096)
                throw figureError('the figure is too large');
            var svg = extractSVG(html);
            if (!svg)
                throw figureError('TeX produced no picture');
            if (svg.length > MAX_SVG)
                throw figureError('the figure is too large');
            return loadFonts(fontsUsed(svg)).then(function () { finish(job, null, { svg: svg }); });
        }).catch(function (e) {
            if (job.done)
                return;
            var message = e && /^TikZ: /.test(e.message) ? e.message : 'TikZ: ' + String((e && e.message) || e).slice(0, 160);
            if (/Could not find file input\.dvi/.test(message)) {
                var error = texError(w.log);
                message = 'TikZ: ' + (error || 'TeX produced no output');
            }
            finish(job, new Error(message));
        });
    }

    function render(source) {
        var tex;
        try {
            tex = prepare(source);
        } catch (e) {
            return Promise.reject(e);
        }
        return new Promise(function (resolve, reject) {
            queue.push({ tex: tex, resolve: resolve, reject: reject, done: false, timer: 0 });
            next();
        });
    }

    // Stops everything: the worker is terminated (TeX with it) and every
    // figure not yet finished is rejected. The next render starts a fresh
    // worker; fetched bundle files are kept.
    function cancel() {
        var jobs = (current ? [current] : []).concat(queue);
        queue = [];
        stopWorker();
        jobs.forEach(function (job) { finish(job, figureError('cancelled')); });
    }

    registry.define({
        kind: 'tikz',
        aliases: [],
        scripts: [],
        styles: [BASE + 'fonts.css', BASE + 'sk-extra-fonts.css'],
        budget: BUDGET,
        render: render,
        cancel: cancel
    });
})();
