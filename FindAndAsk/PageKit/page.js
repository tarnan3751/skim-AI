/*
 * PageKit: typesets one of Claude's Pages.
 *
 * The app calls SKPageKit.render(title, content) once, with both strings
 * passed as data (never spliced into script or HTML), and gets back
 * {height}: the height in CSS px (= PDF points) of the laid-out page.
 *
 * The content is model output written after reading an arbitrary PDF, so it
 * is treated as hostile. Layers, each of which would be enough on its own
 * for the common attacks:
 *   1. Markdown is turned into HTML, and that HTML goes through DOMPurify
 *      with a short allowlist: no scripts, no event handlers, no links, no
 *      images, no style attributes, no forms, no frames.
 *   2. Each ```svg fence is sanitized on its own with DOMPurify's SVG profile
 *      minus everything that can load or run anything; inline styles and
 *      <style> rules are turned into checked presentation attributes.
 *   3. The page's Content-Security-Policy allows scripts, styles and fonts
 *      from the bundle only and nothing else at all (no images, no
 *      connections), so a sanitizer miss still cannot run or fetch anything.
 *   4. The app serves the bundle from its own URL scheme and refuses every
 *      other load and navigation.
 * Math never passes through the Markdown parser's text handling: it is cut
 * out as a token, carried in a data attribute, and handed to KaTeX (trust
 * off, expansion limited) after sanitizing.
 */
(function () {
    'use strict';

    // Captured now, before any content exists, so nothing the content
    // does to the DOM can stand in for them.
    var katex = window.katex;
    var markedLib = window.marked;
    var DOMPurify = window.DOMPurify;
    var doc = document;

    function publish(render) {
        Object.defineProperty(window, 'SKPageKit', {
            value: Object.freeze({ render: render }),
            writable: false,
            configurable: false,
            enumerable: false
        });
    }

    // A WebKit too old for one of the libraries fails here, loudly, so the
    // app marks the page Failed (and shows its source) instead of a page
    // that silently lost its math or its formatting.
    if (!katex || typeof katex.render !== 'function' || !markedLib || typeof markedLib.Marked !== 'function' ||
        typeof DOMPurify !== 'function' || !DOMPurify.isSupported) {
        publish(function () { return Promise.reject(new Error('PageKit: a bundled library did not load')); });
        return;
    }

    var COLUMN_FONT_PX = 11.5;
    var MIN_FIT_SCALE = 0.45;
    var FONT_WAIT_MS = 5000;

    var rendered = false;
    var figureCount = 0;

    function escapeHTML(text) {
        return String(text).replace(/[&<>"']/g, function (c) {
            return c === '&' ? '&amp;' : c === '<' ? '&lt;' : c === '>' ? '&gt;' : c === '"' ? '&quot;' : '&#39;';
        });
    }

    function makeNonce() {
        var bytes = new Uint8Array(8);
        window.crypto.getRandomValues(bytes);
        return Array.prototype.map.call(bytes, function (b) { return (b + 256).toString(16).slice(1); }).join('');
    }

    // ---------------------------------------------------------------------
    // Markdown with math

    var MATH_ENVIRONMENTS = 'equation|align|alignat|gather|multline|flalign|eqnarray|split|aligned|gathered|cases|matrix|pmatrix|bmatrix|Bmatrix|vmatrix|Vmatrix|array|CD';

    var blockMathRules = [
        /^ {0,3}\$\$([\s\S]+?)\$\$[ \t]*(?:\n+|$)/,
        /^ {0,3}\\\[([\s\S]+?)\\\][ \t]*(?:\n+|$)/,
        new RegExp('^ {0,3}(\\\\begin\\{(' + MATH_ENVIRONMENTS + ')\\*?\\}[\\s\\S]+?\\\\end\\{\\2\\*?\\})[ \\t]*(?:\\n+|$)')
    ];

    var blockMath = {
        name: 'skpBlockMath',
        level: 'block',
        // Only at the start of a line: anywhere else a paragraph would be cut
        // in two at an inline $$...$$.
        start: function (src) {
            var m = /(?:^|\n) {0,3}(?:\$\$|\\\[|\\begin\{)/.exec(src);
            if (!m)
                return undefined;
            return src.charAt(m.index) === '\n' ? m.index + 1 : m.index;
        },
        tokenizer: function (src) {
            for (var i = 0; i < blockMathRules.length; i++) {
                var m = blockMathRules[i].exec(src);
                if (m && m[1].trim().length > 0)
                    return { type: 'skpBlockMath', raw: m[0], text: m[1].trim() };
            }
            return undefined;
        },
        renderer: function (token) {
            return '<div class="skp-display-math skp-math" data-display="1" data-tex="' + escapeHTML(token.text) + '"></div>\n';
        }
    };

    var inlineMathRules = [
        { re: /^\$\$([\s\S]+?)\$\$/, display: true },
        { re: /^\\\[([\s\S]+?)\\\]/, display: true },
        { re: /^\\\(([\s\S]+?)\\\)/, display: false }
    ];

    // Pandoc's rule for $...$, so prices stay prices: no space just inside
    // either dollar, and no digit right after the closing one. Stricter than
    // Pandoc in two ways that keep "$5 and $10" on one line and a later
    // `$HOME` from pairing up: inline math stays on one line and never
    // contains a backtick. Written as a scan because a regex would need
    // lookbehind, which older WebKit lacks.
    function scanDollarMath(src) {
        if (src.charAt(0) !== '$' || /^\$[\s$]/.test(src) || src.length < 3)
            return null;
        for (var i = 1; i < src.length; i++) {
            var c = src.charAt(i);
            if (c === '\\') {
                i++;
                continue;
            }
            if (c === '\n' || c === '`')
                return null;
            if (c === '$') {
                if (/\s/.test(src.charAt(i - 1)) || /\d/.test(src.charAt(i + 1)))
                    return null;
                return { raw: src.slice(0, i + 1), text: src.slice(1, i) };
            }
        }
        return null;
    }

    var inlineMath = {
        name: 'skpInlineMath',
        level: 'inline',
        start: function (src) {
            var m = /\$|\\\(|\\\[/.exec(src);
            return m ? m.index : undefined;
        },
        tokenizer: function (src) {
            for (var i = 0; i < inlineMathRules.length; i++) {
                var m = inlineMathRules[i].re.exec(src);
                if (m && m[1].trim().length > 0)
                    return { type: 'skpInlineMath', raw: m[0], text: m[1].trim(), display: inlineMathRules[i].display };
            }
            var d = scanDollarMath(src);
            if (d && d.text.trim().length > 0)
                return { type: 'skpInlineMath', raw: d.raw, text: d.text.trim(), display: false };
            return undefined;
        },
        renderer: function (token) {
            return '<span class="skp-math' + (token.display ? ' skp-display-math' : '') + '"' + (token.display ? ' data-display="1"' : '') +
                ' data-tex="' + escapeHTML(token.text) + '"></span>';
        }
    };

    function makeMarkdown(figures, nonce) {
        function figurePlaceholder(source) {
            figures.push(source);
            return '<div class="skp-figure" data-skp="' + nonce + '-' + (figures.length - 1) + '"></div>\n';
        }
        var md = new markedLib.Marked({ gfm: true, breaks: false, async: false, silent: false });
        md.use({
            extensions: [blockMath, inlineMath],
            renderer: {
                code: function (token) {
                    var lang = String(token.lang || '').trim().split(/\s+/)[0].toLowerCase();
                    if (lang === 'svg' || lang === 'image/svg+xml')
                        return figurePlaceholder(token.text);
                    return false;
                },
                // Claude sometimes writes the <svg> straight into the Markdown.
                html: function (token) {
                    if (token.block && /^\s*<svg[\s>]/i.test(token.text))
                        return figurePlaceholder(token.text);
                    return false;
                },
                checkbox: function (token) {
                    return '<span class="skp-task">' + (token.checked ? '☑' : '☐') + '</span>';
                },
                // No raster images on a page; keep the alt text so nothing silently vanishes.
                image: function (token) {
                    var alt = String(token.text || '').trim();
                    return alt ? '<span class="skp-image-alt">[' + escapeHTML(alt) + ']</span>' : '';
                }
            }
        });
        return md;
    }

    // ---------------------------------------------------------------------
    // HTML sanitizer

    var HTML_TAGS = ['p', 'br', 'hr', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'strong', 'b', 'em', 'i', 'u', 's', 'del', 'ins',
        'mark', 'sub', 'sup', 'small', 'code', 'pre', 'kbd', 'samp', 'var', 'abbr', 'cite', 'q', 'dfn', 'blockquote',
        'ul', 'ol', 'li', 'dl', 'dt', 'dd', 'table', 'thead', 'tbody', 'tfoot', 'tr', 'th', 'td', 'caption', 'colgroup',
        'col', 'span', 'div', 'figure', 'figcaption', 'a'];
    var HTML_ATTRS = ['align', 'colspan', 'rowspan', 'span', 'start', 'reversed', 'class', 'data-tex', 'data-display', 'data-skp'];
    var CLASS_TOKEN = /^(?:skp-[a-z-]+|language-[\w+#.-]{1,40})$/;

    var htmlPurifier = DOMPurify(window);
    htmlPurifier.addHook('uponSanitizeAttribute', function (node, data) {
        if (data.attrName === 'class') {
            data.attrValue = data.attrValue.split(/\s+/).filter(function (t) { return CLASS_TOKEN.test(t); }).join(' ');
            if (!data.attrValue)
                data.keepAttr = false;
        } else if ((data.attrName === 'colspan' || data.attrName === 'rowspan' || data.attrName === 'span' || data.attrName === 'start') &&
                   !/^\d{1,4}$/.test(data.attrValue)) {
            data.keepAttr = false;
        }
    });

    var HTML_CONFIG = {
        ALLOWED_TAGS: HTML_TAGS,
        ALLOWED_ATTR: HTML_ATTRS,
        ALLOW_DATA_ATTR: false,
        ALLOW_ARIA_ATTR: false,
        ALLOW_UNKNOWN_PROTOCOLS: false,
        ALLOW_SELF_CLOSE_IN_ATTR: false,
        SAFE_FOR_TEMPLATES: false,
        SANITIZE_DOM: true,
        KEEP_CONTENT: true,
        WHOLE_DOCUMENT: false,
        RETURN_DOM_FRAGMENT: true
    };

    // ---------------------------------------------------------------------
    // SVG sanitizer

    var SVG_FORBID_TAGS = ['script', 'style', 'foreignObject', 'image', 'feImage', 'iframe', 'object', 'embed', 'video',
        'audio', 'canvas', 'a', 'animate', 'animateMotion', 'animateTransform', 'animateColor', 'set', 'mpath', 'discard',
        'handler', 'listener', 'cursor', 'font-face', 'font-face-uri', 'color-profile', 'view', 'form', 'input', 'link',
        'meta', 'base', 'math'];

    // CSS properties that SVG also accepts as presentation attributes; inline
    // styles and <style> rules are rewritten into these (and only these).
    var PRESENTATION = ['fill', 'fill-opacity', 'fill-rule', 'stroke', 'stroke-width', 'stroke-opacity', 'stroke-dasharray',
        'stroke-dashoffset', 'stroke-linecap', 'stroke-linejoin', 'stroke-miterlimit', 'opacity', 'font-family',
        'font-size', 'font-weight', 'font-style', 'font-variant', 'text-anchor', 'dominant-baseline', 'alignment-baseline',
        'baseline-shift', 'letter-spacing', 'word-spacing', 'text-decoration', 'color', 'visibility', 'display',
        'marker-start', 'marker-mid', 'marker-end', 'stop-color', 'stop-opacity', 'clip-rule', 'paint-order',
        'vector-effect', 'shape-rendering', 'text-rendering', 'writing-mode'];
    var SAFE_CSS_VALUE = /^[\w\s#.,%+()'"\/-]{0,200}$/;
    var LOCAL_URL = /url\(\s*(['"]?)#[\w.:-]+\1\s*\)/gi;

    function hasOnlyLocalURLs(value) {
        return !/url\s*\(/i.test(String(value).replace(LOCAL_URL, ''));
    }

    function safePresentationValue(value) {
        value = String(value).trim().replace(/\s*!important\s*$/i, '');
        if (!SAFE_CSS_VALUE.test(value) || !hasOnlyLocalURLs(value) || /expression|javascript|@/i.test(value))
            return null;
        return value;
    }

    function parseDeclarations(text) {
        var result = [];
        String(text).split(';').forEach(function (decl) {
            var colon = decl.indexOf(':');
            if (colon < 0)
                return;
            var name = decl.slice(0, colon).trim().toLowerCase();
            var value = safePresentationValue(decl.slice(colon + 1));
            if (PRESENTATION.indexOf(name) >= 0 && value !== null && value !== '')
                result.push([name, value]);
        });
        return result;
    }

    // [[selector, declarations]] for the simple rules of a <style> element.
    // A sheet with an at-rule, an escape or a URL that is not a #reference
    // is skipped whole.
    function parseStyleSheet(text) {
        var rules = [];
        text = String(text).replace(/\/\*[\s\S]*?\*\//g, '');
        if (/[@\\]/.test(text) || !hasOnlyLocalURLs(text))
            return rules;
        text.split('}').forEach(function (chunk) {
            var brace = chunk.indexOf('{');
            if (brace < 0)
                return;
            var selector = chunk.slice(0, brace).trim();
            if (!/^[\w\s.#,>*-]{1,200}$/.test(selector))
                return;
            var decls = parseDeclarations(chunk.slice(brace + 1));
            if (decls.length)
                rules.push([selector, decls]);
        });
        return rules;
    }

    var pendingStyleSheets = [];
    var svgPurifier = DOMPurify(window);
    svgPurifier.addHook('uponSanitizeElement', function (node, data) {
        if (data.tagName === 'style')
            pendingStyleSheets.push(node.textContent || '');
    });
    svgPurifier.addHook('uponSanitizeAttribute', function (node, data) {
        var name = data.attrName;
        var value = String(data.attrValue);
        if (name === 'style') {
            var decls = parseDeclarations(value);
            if (decls.length)
                node.setAttribute('data-skp-inline', JSON.stringify(decls));
            data.keepAttr = false;
            return;
        }
        if (name === 'data-skp-inline')
            return;
        if (name === 'href' || name === 'xlink:href') {
            if (!/^#[\w.:-]+$/.test(value.trim()))
                data.keepAttr = false;
            return;
        }
        if (/^on/i.test(name) || !hasOnlyLocalURLs(value) || /javascript:|data:/i.test(value))
            data.keepAttr = false;
    });

    var SVG_CONFIG = {
        USE_PROFILES: { svg: true, svgFilters: true },
        FORBID_TAGS: SVG_FORBID_TAGS,
        FORBID_ATTR: ['xml:base', 'xlink:actuate', 'xlink:show', 'requiredExtensions', 'systemLanguage', 'externalResourcesRequired'],
        ADD_ATTR: ['data-skp-inline'],
        ALLOW_DATA_ATTR: false,
        ALLOW_ARIA_ATTR: false,
        ALLOW_UNKNOWN_PROTOCOLS: false,
        SANITIZE_DOM: true,
        KEEP_CONTENT: true,
        RETURN_DOM_FRAGMENT: true
    };

    function setPresentation(element, decls, locked) {
        decls.forEach(function (decl) {
            if (locked && locked.indexOf(decl[0]) >= 0)
                return;
            element.setAttribute(decl[0], decl[1]);
        });
    }

    // Two figures on a page may both define "arrow"; give each figure's ids
    // their own prefix and follow the references along.
    function prefixIds(svg, prefix) {
        var map = Object.create(null);
        Array.prototype.forEach.call(svg.querySelectorAll('[id]'), function (el) {
            var id = el.getAttribute('id');
            var fresh = prefix + id.replace(/[^\w.:-]/g, '_');
            map[id] = fresh;
            el.setAttribute('id', fresh);
        });
        var all = [svg].concat(Array.prototype.slice.call(svg.querySelectorAll('*')));
        all.forEach(function (el) {
            Array.prototype.slice.call(el.attributes).forEach(function (attr) {
                var value = attr.value;
                var next = value;
                if ((attr.name === 'href' || attr.name === 'xlink:href') && value.charAt(0) === '#') {
                    var target = map[value.slice(1)];
                    next = target ? '#' + target : null;
                } else if (/url\(/i.test(value)) {
                    next = value.replace(LOCAL_URL, function (match, quote) {
                        var id = match.replace(/^url\(\s*['"]?#/i, '').replace(/['"]?\s*\)$/, '');
                        return map[id] ? 'url(#' + map[id] + ')' : 'none';
                    });
                }
                if (next === null)
                    el.removeAttribute(attr.name);
                else if (next !== value)
                    el.setAttribute(attr.name, next);
            });
        });
    }

    function figureError(message) {
        var div = doc.createElement('div');
        div.className = 'skp-figure-error';
        div.textContent = message;
        return div;
    }

    function buildFigure(source) {
        var text = String(source);
        var start = text.search(/<svg[\s>]/i);
        var end = text.toLowerCase().lastIndexOf('</svg>');
        if (start < 0 || end < start)
            return figureError('(This drawing could not be shown: it has no complete <svg> element.)');
        text = text.slice(start, end + 6);

        pendingStyleSheets = [];
        var fragment = svgPurifier.sanitize(text, SVG_CONFIG);
        var sheets = pendingStyleSheets;
        pendingStyleSheets = [];
        var svg = null;
        for (var node = fragment.firstChild; node; node = node.nextSibling) {
            if (node.nodeType === 1 && node.localName === 'svg') {
                svg = node;
                break;
            }
        }
        if (!svg)
            return figureError('(This drawing could not be shown.)');

        var styled = [svg].concat(Array.prototype.slice.call(svg.querySelectorAll('[data-skp-inline]')));
        var inlineLocks = new Map();
        styled.forEach(function (el) {
            var raw = el.getAttribute('data-skp-inline');
            if (!raw)
                return;
            el.removeAttribute('data-skp-inline');
            var decls;
            try { decls = JSON.parse(raw); } catch (e) { return; }
            // The hook wrote these from checked values; check again rather than trust the attribute.
            decls = decls.filter(function (d) {
                return Array.isArray(d) && PRESENTATION.indexOf(d[0]) >= 0 && safePresentationValue(d[1]) !== null;
            });
            setPresentation(el, decls, null);
            inlineLocks.set(el, decls.map(function (d) { return d[0]; }));
        });
        // <style> rules sit between presentation attributes and inline styles.
        sheets.forEach(function (sheet) {
            parseStyleSheet(sheet).forEach(function (rule) {
                var matches;
                try { matches = svg.querySelectorAll(rule[0]); } catch (e) { return; }
                Array.prototype.forEach.call(matches, function (el) {
                    setPresentation(el, rule[1], inlineLocks.get(el) || []);
                });
            });
        });
        Array.prototype.forEach.call(svg.querySelectorAll('[class]'), function (el) { el.removeAttribute('class'); });
        svg.removeAttribute('class');

        figureCount += 1;
        prefixIds(svg, 'skp' + figureCount + '-');

        // Without a viewBox the drawing cannot scale down to the column.
        if (!svg.hasAttribute('viewBox')) {
            var w = parseFloat(svg.getAttribute('width'));
            var h = parseFloat(svg.getAttribute('height'));
            if (w > 0 && h > 0 && !/%/.test(svg.getAttribute('width') + svg.getAttribute('height')))
                svg.setAttribute('viewBox', '0 0 ' + w + ' ' + h);
        }
        svg.removeAttribute('x');
        svg.removeAttribute('y');

        var figure = doc.createElement('div');
        figure.className = 'skp-figure';
        figure.appendChild(svg);
        return figure;
    }

    // ---------------------------------------------------------------------
    // Rendering

    function renderMath(root) {
        Array.prototype.forEach.call(root.querySelectorAll('[data-tex]'), function (el) {
            var tex = el.getAttribute('data-tex') || '';
            var display = el.getAttribute('data-display') === '1';
            el.removeAttribute('data-tex');
            el.removeAttribute('data-display');
            if (!/(?:^|\s)skp-math(?:\s|$)/.test(el.className))
                return;
            try {
                katex.render(tex, el, {
                    displayMode: display,
                    output: 'html',
                    throwOnError: false,
                    errorColor: '#a4001d',
                    trust: false,
                    strict: 'ignore',
                    maxSize: 20,
                    maxExpand: 1000,
                    macros: {}
                });
            } catch (e) {
                el.textContent = tex;
                el.className = 'katex-error';
            }
        });
    }

    function placeFigures(root, figures, nonce) {
        Array.prototype.forEach.call(root.querySelectorAll('.skp-figure[data-skp]'), function (el) {
            var key = el.getAttribute('data-skp') || '';
            var prefix = nonce + '-';
            var index = key.indexOf(prefix) === 0 ? parseInt(key.slice(prefix.length), 10) : -1;
            if (!(index >= 0 && index < figures.length)) {
                // Not one of ours: the content imitated a placeholder.
                el.parentNode.removeChild(el);
                return;
            }
            el.parentNode.replaceChild(buildFigure(figures[index]), el);
        });
    }

    function wrapTables(root) {
        Array.prototype.forEach.call(root.querySelectorAll('table'), function (table) {
            var wrap = doc.createElement('div');
            wrap.className = 'skp-table-wrap';
            table.parentNode.insertBefore(wrap, table);
            wrap.appendChild(table);
        });
    }

    function dropRepeatedTitle(root, title) {
        var first = root.firstElementChild;
        var norm = function (s) { return String(s).replace(/\s+/g, ' ').trim().toLowerCase(); };
        if (first && /^H[12]$/.test(first.tagName) && norm(first.textContent) === norm(title) && norm(title))
            root.removeChild(first);
    }

    // A PDF page cannot scroll: wide display math and tables are made smaller
    // until they fit the column (down to a limit), instead of being clipped.
    function fitToColumn(root) {
        var column = root.clientWidth;
        function shrink(el, measure) {
            for (var pass = 0; pass < 3; pass++) {
                var needed = measure();
                // KaTeX's .vlist-s struts stick out 2px by design; that is not overflow.
                if (needed <= column + 3)
                    return;
                var current = parseFloat(window.getComputedStyle(el).fontSize) || COLUMN_FONT_PX;
                var scale = Math.max(MIN_FIT_SCALE * COLUMN_FONT_PX / current, (column / needed) * 0.98);
                if (scale >= 1)
                    return;
                el.style.fontSize = (current * scale).toFixed(2) + 'px';
                if (current * scale <= MIN_FIT_SCALE * COLUMN_FONT_PX + 0.01)
                    return;
            }
        }
        Array.prototype.forEach.call(root.querySelectorAll('.katex-display'), function (el) {
            var inner = el.querySelector('.katex') || el;
            shrink(el, function () { return Math.max(el.scrollWidth, inner.scrollWidth); });
        });
        Array.prototype.forEach.call(root.querySelectorAll('.skp-table-wrap > table'), function (table) {
            shrink(table, function () { return table.getBoundingClientRect().width; });
        });
    }

    // The page is measured and captured once, so every font it uses must be
    // in before that. fonts.ready alone is not enough: a browser may start
    // a load a moment after the layout that needs it (WebKit batches font
    // loads), and ready read before that is already resolved. So when there
    // is math, every KaTeX face is loaded explicitly (they are local and
    // small), then ready is awaited for anything else.
    function waitForFonts(root) {
        var loads = [];
        if (!doc.fonts || !doc.fonts.ready)
            return Promise.resolve();
        if (root.querySelector('.katex') && typeof doc.fonts.forEach === 'function') {
            doc.fonts.forEach(function (face) {
                if (/^["']?KaTeX_/.test(face.family) && face.status !== 'loaded')
                    loads.push(face.load().catch(function () { return null; }));
            });
        }
        // Hidden web views may throttle timers, so the timer is only a backstop.
        return Promise.race([
            Promise.all(loads).then(function () { return doc.fonts.ready; }),
            new Promise(function (resolve) { window.setTimeout(resolve, FONT_WAIT_MS); })
        ]);
    }

    function measure() {
        var page = doc.getElementById('skp-page');
        var rect = page.getBoundingClientRect();
        return Math.ceil(rect.bottom + (window.scrollY || 0));
    }

    function renderInto(contentEl, content) {
        var figures = [];
        var nonce = makeNonce();
        var html = makeMarkdown(figures, nonce).parse(content);
        var fragment = htmlPurifier.sanitize(html, HTML_CONFIG);
        contentEl.appendChild(fragment);
        placeFigures(contentEl, figures, nonce);
        renderMath(contentEl);
        wrapTables(contentEl);
    }

    function render(title, content) {
        if (rendered)
            return Promise.reject(new Error('PageKit renders one page per load'));
        rendered = true;
        title = typeof title === 'string' ? title : '';
        content = typeof content === 'string' ? content : '';

        var titleEl = doc.getElementById('skp-title');
        var contentEl = doc.getElementById('skp-content');
        titleEl.textContent = title.trim();
        try {
            renderInto(contentEl, content);
            dropRepeatedTitle(contentEl, title);
        } catch (e) {
            // Better the source as plain text than no page at all.
            contentEl.textContent = '';
            var pre = doc.createElement('pre');
            pre.textContent = content;
            contentEl.appendChild(pre);
        }
        void contentEl.offsetHeight;   // lay out now, so the fonts that are needed start loading
        return waitForFonts(contentEl).then(function () {
            fitToColumn(contentEl);
            return { height: measure() };
        });
    }

    publish(render);
})();
