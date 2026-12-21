/*
 * Test stand-in for page.js's side of the figure registry, used by
 * run_tikz_tests.py until page.js drives figures itself. It does what the
 * contract says page.js does, and nothing of TikZ's own:
 *   - loads figures/<kind>.js (and its scripts and styles) lazily, on the
 *     first figure of that kind;
 *   - enforces the module's budget per figure and calls cancel() when it
 *     runs out;
 *   - sanitizes what render resolves to with DOMPurify's SVG profile minus
 *     everything that loads or runs (as page.js does for ```svg), prefixes
 *     ids, places the figure, then loads every font face the figure's text
 *     names and waits for document.fonts.ready.
 * window.SKTikzStandin.figure(source) -> {ok, ms, note, width, height}
 */
(function () {
    'use strict';

    var registry = window.SKPageKitFigures;
    var DOMPurify = window.DOMPurify;
    var doc = document;
    var loading = Object.create(null);
    var figureCount = 0;

    function load(tag, attrs) {
        return new Promise(function (resolve, reject) {
            var el = doc.createElement(tag);
            Object.keys(attrs).forEach(function (k) { el.setAttribute(k, attrs[k]); });
            el.onload = function () { resolve(); };
            el.onerror = function () { reject(new Error('could not load ' + (attrs.src || attrs.href))); };
            doc.head.appendChild(el);
        });
    }

    function module(kind) {
        if (!loading[kind]) {
            loading[kind] = load('script', { src: registry.moduleURL(kind) }).then(function () {
                var entry = registry.get(kind);
                if (!entry)
                    throw new Error('module did not define ' + kind + ': ' + registry.problems().join('; '));
                var chain = Promise.resolve();
                entry.scripts.forEach(function (s) { chain = chain.then(function () { return load('script', { src: s }); }); });
                return chain.then(function () {
                    return Promise.all(entry.styles.map(function (s) { return load('link', { rel: 'stylesheet', href: s }); }));
                }).then(function () { return entry; });
            });
        }
        return loading[kind];
    }

    var SVG_FORBID_TAGS = ['script', 'style', 'foreignObject', 'image', 'feImage', 'iframe', 'object', 'embed', 'video',
        'audio', 'canvas', 'a', 'animate', 'animateMotion', 'animateTransform', 'animateColor', 'set', 'mpath', 'discard',
        'handler', 'listener', 'cursor', 'font-face', 'font-face-uri', 'color-profile', 'view', 'form', 'input', 'link',
        'meta', 'base', 'math'];
    var LOCAL_URL = /url\(\s*(['"]?)#[\w.:-]+\1\s*\)/gi;
    var purifier = DOMPurify(window);
    purifier.addHook('uponSanitizeAttribute', function (node, data) {
        var name = data.attrName;
        var value = String(data.attrValue);
        if (name === 'style') {
            data.keepAttr = false;
            return;
        }
        if (name === 'href' || name === 'xlink:href') {
            if (!/^#[\w.:-]+$/.test(value.trim()))
                data.keepAttr = false;
            return;
        }
        if (/^on/i.test(name) || /url\s*\(/i.test(value.replace(LOCAL_URL, '')) || /javascript:|data:/i.test(value))
            data.keepAttr = false;
    });
    var SVG_CONFIG = {
        USE_PROFILES: { svg: true, svgFilters: true },
        FORBID_TAGS: SVG_FORBID_TAGS,
        FORBID_ATTR: ['xml:base', 'xlink:actuate', 'xlink:show', 'requiredExtensions', 'systemLanguage', 'externalResourcesRequired'],
        ALLOW_DATA_ATTR: false,
        ALLOW_ARIA_ATTR: false,
        RETURN_DOM_FRAGMENT: true
    };

    function sanitize(text) {
        var fragment = purifier.sanitize(text, SVG_CONFIG);
        for (var node = fragment.firstChild; node; node = node.nextSibling) {
            if (node.nodeType === 1 && node.localName === 'svg')
                return node;
        }
        return null;
    }

    function prefixIds(svg, prefix) {
        var map = Object.create(null);
        Array.prototype.forEach.call(svg.querySelectorAll('[id]'), function (el) {
            map[el.id] = prefix + el.id;
            el.id = prefix + el.id;
        });
        [svg].concat(Array.prototype.slice.call(svg.querySelectorAll('*'))).forEach(function (el) {
            Array.prototype.slice.call(el.attributes).forEach(function (a) {
                if ((a.name === 'href' || a.name === 'xlink:href') && a.value.charAt(0) === '#')
                    el.setAttribute(a.name, map[a.value.slice(1)] ? '#' + map[a.value.slice(1)] : '#none');
                else if (/url\(/.test(a.value))
                    el.setAttribute(a.name, a.value.replace(LOCAL_URL, function (m) {
                        var id = m.replace(/^url\(\s*['"]?#/, '').replace(/['"]?\s*\)$/, '');
                        return map[id] ? 'url(#' + map[id] + ')' : 'none';
                    }));
            });
        });
    }

    function waitForFonts(svg) {
        var families = {};
        Array.prototype.forEach.call(svg.querySelectorAll('[font-family]'), function (el) {
            families[el.getAttribute('font-family').replace(/["']/g, '')] = true;
        });
        var loads = [];
        doc.fonts.forEach(function (face) {
            if (families[face.family.replace(/["']/g, '')] && face.status !== 'loaded')
                loads.push(face.load().catch(function () { return null; }));
        });
        return Promise.all(loads).then(function () { return doc.fonts.ready; });
    }

    function figure(source, kind) {
        kind = kind || 'tikz';
        var started = performance.now();
        var content = doc.getElementById('skp-content');
        var env = { columnWidth: content.clientWidth, fontFamily: 'sans-serif', fontSize: 11.5, palette: {} };
        var timer = 0;
        return module(kind).then(function (entry) {
            return Promise.race([
                Promise.resolve().then(function () { return entry.render(source, env); }),
                new Promise(function (resolve, reject) {
                    timer = setTimeout(function () {
                        try { entry.cancel(); } catch (e) {}
                        reject(new Error('budget of ' + entry.budget + ' ms ran out'));
                    }, entry.budget);
                })
            ]);
        }).then(function (out) {
            clearTimeout(timer);
            var svg = out && typeof out.svg === 'string' ? sanitize(out.svg) : null;
            if (!svg)
                throw new Error('no svg after sanitizing');
            figureCount += 1;
            prefixIds(svg, 'skp' + figureCount + '-');
            var div = doc.createElement('div');
            div.className = 'skp-figure';
            div.appendChild(svg);
            content.appendChild(div);
            return waitForFonts(svg).then(function () {
                var box = svg.getBoundingClientRect();
                return { ok: true, ms: Math.round(performance.now() - started), note: '', width: box.width, height: box.height, index: figureCount };
            });
        }, function (error) {
            clearTimeout(timer);
            var div = doc.createElement('div');
            div.className = 'skp-figure-error';
            div.textContent = String(error && error.message || error);
            content.appendChild(div);
            return { ok: false, ms: Math.round(performance.now() - started), note: String(error && error.message || error) };
        });
    }

    window.SKTikzStandin = Object.freeze({ figure: figure });
})();
