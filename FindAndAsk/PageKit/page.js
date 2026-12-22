/*
 * PageKit: typesets one of Claude's Pages.
 *
 * The app calls SKPageKit.render(title, content) once, with both strings
 * passed as data (never spliced into script or HTML), and gets back
 * {height, figures}: the height in CSS px (= PDF points) of the laid-out
 * page, and one {kind, ok, ms, note} per figure (note: empty, or a short
 * plain line saying which step failed).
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
 *   3. Figure libraries (Mermaid, Graphviz, Vega-Lite, pseudocode, TikZ; see
 *      figures/registry.js) are trusted code fed hostile input, so what they
 *      return is untrusted: SVG goes through the same SVG profile (its <style>
 *      rules, with real selectors and specificity, become presentation
 *      attributes; classes go; ids are prefixed per figure), HTML through an
 *      HTML profile whose style attributes are checked and re-applied
 *      through the CSSOM. Libraries run with their loaders switched off and
 *      never with eval (Vega uses its AST interpreter).
 *   4. The page's Content-Security-Policy allows scripts, fonts, workers and
 *      fetches from the bundle only, images from nowhere, and no eval (only
 *      WebAssembly compilation), so a sanitizer miss still cannot run or
 *      fetch anything from outside. Styles may be inline because Mermaid
 *      lays text out with its own <style>; with every fetch closed a style
 *      can only change how this page looks.
 *   5. The app serves the bundle from its own URL scheme and refuses every
 *      other load and navigation.
 * Math never passes through the Markdown parser's text handling: it is cut
 * out as a token, carried in a data attribute, and handed to KaTeX (trust
 * off, expansion limited) after sanitizing.
 *
 * A page with no figure fences, no highlighted code and no \ce loads
 * nothing beyond page.html's own files. A figure can fail; the page cannot:
 * a broken, slow or unloadable figure becomes a one-line note and its source.
 */
(function () {
    'use strict';

    // Captured now, before any content exists, so nothing the content
    // does to the DOM can stand in for them.
    var katex = window.katex;
    var markedLib = window.marked;
    var DOMPurify = window.DOMPurify;
    var Figures = window.SKPageKitFigures;
    var doc = document;
    var now = function () { return window.performance && performance.now ? performance.now() : Date.now(); };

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
        typeof DOMPurify !== 'function' || !DOMPurify.isSupported || !Figures || typeof Figures.kindFor !== 'function') {
        publish(function () { return Promise.reject(new Error('PageKit: a bundled library did not load')); });
        return;
    }

    var COLUMN_FONT_PX = 11.5;
    var MIN_FIT_SCALE = 0.45;
    var FONT_WAIT_MS = 5000;

    // Budgets and limits for figures. Each figure has its module's budget
    // (default 8 s) from the moment its render is called; the whole page has
    // PAGE_BUDGET_MS for all of its figures together, after which the rest
    // fall back. The app's own backstop (SKAskPageTimeout) is 60 s.
    var PAGE_BUDGET_MS = 40000;
    var LOAD_BUDGET_MS = 10000;     // loading one kind's module and libraries
    var MAX_FIGURES = 12;           // library figures per page (```svg fences not counted)
    var MAX_FIGURE_SOURCE = 30000;  // characters of one figure's source
    var MAX_FALLBACK_SOURCE = 4000; // characters of source shown in place of a figure
    var MAX_HIGHLIGHT_BLOCKS = 40;
    var MAX_HIGHLIGHT_CHARS = 20000;
    var HIGHLIGHT_SCRIPT = 'vendor/highlight/highlight.min.js';
    var MHCHEM_SCRIPT = 'vendor/katex/contrib/mhchem.min.js';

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

    function oneLine(text, limit) {
        text = String(text === undefined || text === null ? '' : text).replace(/\s+/g, ' ').trim();
        return text.length > limit ? text.slice(0, limit - 1) + '…' : text;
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

    // ---------------------------------------------------------------------
    // Callouts: a blockquote whose first line is [!NOTE] (GitHub's five,
    // plus three for study pages), optionally followed by a title.

    var CALLOUTS = {
        note: 'Note', tip: 'Tip', important: 'Important', warning: 'Warning', caution: 'Caution',
        definition: 'Definition', theorem: 'Theorem', example: 'Example'
    };
    var CALLOUT_RE = /^ {0,3}> ?\[!([A-Za-z]{2,12})\][ \t]*([^\n]*)(?:\n|$)((?: {0,3}>[^\n]*(?:\n|$))*)/;

    var callout = {
        name: 'skpCallout',
        level: 'block',
        start: function (src) {
            var m = /(?:^|\n) {0,3}> ?\[![A-Za-z]{2,12}\]/.exec(src);
            if (!m)
                return undefined;
            return src.charAt(m.index) === '\n' ? m.index + 1 : m.index;
        },
        tokenizer: function (src) {
            var m = CALLOUT_RE.exec(src);
            if (!m || !Object.prototype.hasOwnProperty.call(CALLOUTS, m[1].toLowerCase()))
                return undefined;
            var body = m[3].split('\n').map(function (line) { return line.replace(/^ {0,3}> ?/, ''); }).join('\n');
            var token = { type: 'skpCallout', raw: m[0], kind: m[1].toLowerCase(), title: [], tokens: [] };
            if (m[2].trim())
                this.lexer.inline(m[2].trim(), token.title);
            this.lexer.blockTokens(body, token.tokens);
            return token;
        },
        renderer: function (token) {
            var title = token.title.length ? this.parser.parseInline(token.title) : escapeHTML(CALLOUTS[token.kind]);
            return '<div class="skp-callout skp-callout-' + token.kind + '"><div class="skp-callout-title">' + title + '</div>' +
                this.parser.parse(token.tokens) + '</div>\n';
        },
        childTokens: ['title', 'tokens']
    };

    // ---------------------------------------------------------------------
    // Footnotes: [^id] in the text, "[^id]: text" anywhere (continued by
    // indented lines). Numbered in the order they are first referred to and
    // listed at the end of the page; a reference without a note stays text.

    function makeFootnotes() {
        var defined = Object.create(null);   // id -> tokens
        var numbers = Object.create(null);   // id -> number
        var order = [];
        var DEF_RE = /^ {0,3}\[\^([^\]\s]{1,40})\]:[ \t]*([^\n]*(?:\n(?![ \t]*\n)(?! {0,3}\[\^[^\]\s]{1,40}\]:)[^\n]*)*(?:\n\n(?: {2,}|\t)[^\n]*(?:\n(?![ \t]*\n)[^\n]*)*)*)(?:\n+|$)/;

        var definition = {
            name: 'skpFootnoteDef',
            level: 'block',
            start: function (src) {
                var m = /(?:^|\n) {0,3}\[\^[^\]\s]{1,40}\]:/.exec(src);
                if (!m)
                    return undefined;
                return src.charAt(m.index) === '\n' ? m.index + 1 : m.index;
            },
            tokenizer: function (src) {
                var m = DEF_RE.exec(src);
                if (!m)
                    return undefined;
                var text = m[2].split('\n').map(function (line) { return line.replace(/^(?: {2,4}|\t)/, ''); }).join('\n');
                var token = { type: 'skpFootnoteDef', raw: m[0], id: m[1].toLowerCase(), tokens: [] };
                this.lexer.blockTokens(text, token.tokens);
                return token;
            },
            renderer: function () { return ''; }
        };

        var reference = {
            name: 'skpFootnoteRef',
            level: 'inline',
            start: function (src) {
                var i = src.indexOf('[^');
                return i >= 0 ? i : undefined;
            },
            tokenizer: function (src) {
                var m = /^\[\^([^\]\s]{1,40})\]/.exec(src);
                return m ? { type: 'skpFootnoteRef', raw: m[0], id: m[1].toLowerCase() } : undefined;
            },
            renderer: function (token) {
                if (!defined[token.id])
                    return escapeHTML(token.raw);
                if (!numbers[token.id]) {
                    order.push(token.id);
                    numbers[token.id] = order.length;
                }
                return '<sup class="skp-fnref">' + numbers[token.id] + '</sup>';
            }
        };

        return {
            extensions: [definition, reference],
            walkTokens: function (token) {
                if (token.type === 'skpFootnoteDef' && !defined[token.id])
                    defined[token.id] = token.tokens;
            },
            // Called once, after the page's own HTML: the notes, numbered.
            // Notes are rendered here, so a reference inside a note gets a
            // number too and is listed after the others.
            notes: function (parser) {
                if (!order.length)
                    return '';
                var items = [];
                for (var i = 0; i < order.length && i < 200; i++)
                    items.push('<li>' + parser.parse(defined[order[i]]) + '</li>');
                return '<div class="skp-footnotes"><ol>' + items.join('') + '</ol></div>\n';
            }
        };
    }

    function makeMarkdown(figures, nonce) {
        var footnotes = makeFootnotes();
        function figurePlaceholder(kind, source) {
            figures.push({ kind: kind, source: String(source) });
            return '<div class="skp-figure" data-skp="' + nonce + '-' + (figures.length - 1) + '"></div>\n';
        }
        var md = new markedLib.Marked({ gfm: true, breaks: false, async: false, silent: false });
        md.use({
            extensions: [blockMath, inlineMath, callout].concat(footnotes.extensions),
            walkTokens: footnotes.walkTokens,
            renderer: {
                code: function (token) {
                    var lang = String(token.lang || '').trim().split(/\s+/)[0].toLowerCase();
                    if (lang === 'svg' || lang === 'image/svg+xml')
                        return figurePlaceholder('svg', token.text);
                    var kind = Figures.kindFor(lang);
                    if (kind)
                        return figurePlaceholder(kind, token.text);
                    return false;
                },
                // Claude sometimes writes the <svg> straight into the Markdown.
                html: function (token) {
                    if (token.block && /^\s*<svg[\s>]/i.test(token.text))
                        return figurePlaceholder('svg', token.text);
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
        return {
            parse: function (content) {
                var tokens = md.lexer(content);
                md.walkTokens(tokens, footnotes.walkTokens);
                var parser = new markedLib.Parser(md.defaults);
                var html = parser.parse(tokens);
                return html + footnotes.notes(parser);
            }
        };
    }

    // ---------------------------------------------------------------------
    // HTML sanitizer

    var HTML_TAGS = ['p', 'br', 'hr', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'strong', 'b', 'em', 'i', 'u', 's', 'del', 'ins',
        'mark', 'sub', 'sup', 'small', 'code', 'pre', 'kbd', 'samp', 'var', 'abbr', 'cite', 'q', 'dfn', 'blockquote',
        'ul', 'ol', 'li', 'dl', 'dt', 'dd', 'table', 'thead', 'tbody', 'tfoot', 'tr', 'th', 'td', 'caption', 'colgroup',
        'col', 'span', 'div', 'figure', 'figcaption', 'a'];
    var HTML_ATTRS = ['align', 'colspan', 'rowspan', 'span', 'start', 'reversed', 'class', 'data-tex', 'data-display', 'data-skp'];
    var CLASS_TOKEN = /^(?:skp-[a-z-]+|language-[\w+#.-]{1,40})$/;
    // Classes only page.js itself may give: a page reference must not be imitated.
    var RESERVED_CLASS = /^skp-(?:pageref|nobr)$/;

    var htmlPurifier = DOMPurify(window);
    htmlPurifier.addHook('uponSanitizeAttribute', function (node, data) {
        if (data.attrName === 'class') {
            data.attrValue = data.attrValue.split(/\s+/).filter(function (t) { return CLASS_TOKEN.test(t) && !RESERVED_CLASS.test(t); }).join(' ');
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
    // SVG sanitizer (```svg fences, and what figure libraries return)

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
        if (!SAFE_CSS_VALUE.test(value) || !hasOnlyLocalURLs(value) || /expression|javascript|@|var\s*\(/i.test(value))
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

    function svgAttributeHook(node, data) {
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
    }

    function styleElementHook(node, data) {
        if (data.tagName === 'style')
            pendingStyleSheets.push(node.textContent || '');
    }

    var svgPurifier = DOMPurify(window);
    svgPurifier.addHook('uponSanitizeElement', styleElementHook);
    svgPurifier.addHook('uponSanitizeAttribute', svgAttributeHook);

    // The library profile is the same, except that class tokens are kept
    // (checked) until the figure's own style rules have been applied.
    var LIBRARY_CLASS_TOKEN = /^[A-Za-z_][\w-]{0,80}$/;
    var librarySvgPurifier = DOMPurify(window);
    librarySvgPurifier.addHook('uponSanitizeElement', styleElementHook);
    librarySvgPurifier.addHook('uponSanitizeAttribute', function (node, data) {
        if (data.attrName === 'class') {
            data.attrValue = String(data.attrValue).split(/\s+/).filter(function (t) { return LIBRARY_CLASS_TOKEN.test(t); }).join(' ');
            if (!data.attrValue)
                data.keepAttr = false;
            return;
        }
        svgAttributeHook(node, data);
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

    // Library output may reuse its own shapes (<use href="#glyph">); the href
    // hook keeps only #local references and prefixIds drops dangling ones.
    var LIBRARY_SVG_CONFIG = Object.assign({}, SVG_CONFIG, { ADD_TAGS: ['use'] });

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
        if (svg.hasAttribute('id'))
            svg.removeAttribute('id');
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

    // The <svg> element of a sanitized fragment, or null.
    function sanitizeSVGText(text, purifier, config) {
        pendingStyleSheets = [];
        var fragment = purifier.sanitize(text, config || SVG_CONFIG);
        var sheets = pendingStyleSheets;
        pendingStyleSheets = [];
        for (var node = fragment.firstChild; node; node = node.nextSibling) {
            if (node.nodeType === 1 && node.localName === 'svg')
                return { svg: node, sheets: sheets };
        }
        return { svg: null, sheets: sheets };
    }

    // Inline styles become presentation attributes; returns which properties
    // each element got from its own style (they beat normal <style> rules).
    function applyInlineStyles(svg) {
        var styled = [svg].concat(Array.prototype.slice.call(svg.querySelectorAll('[data-skp-inline]')));
        var inlineLocks = new Map();
        styled.forEach(function (el) {
            var raw = el.getAttribute('data-skp-inline');
            if (!raw)
                return;
            el.removeAttribute('data-skp-inline');
            var decls;
            try { decls = JSON.parse(raw); } catch (e) { return; }
            if (!Array.isArray(decls))
                return;
            // The hook wrote these from checked values; check again rather than trust the attribute.
            decls = decls.filter(function (d) {
                return Array.isArray(d) && PRESENTATION.indexOf(d[0]) >= 0 && safePresentationValue(d[1]) !== null;
            });
            setPresentation(el, decls, null);
            inlineLocks.set(el, decls.map(function (d) { return d[0]; }));
        });
        return inlineLocks;
    }

    // Without a viewBox the drawing cannot scale down to the column.
    function finishSVG(svg, natural) {
        var w = parseFloat(svg.getAttribute('width'));
        var h = parseFloat(svg.getAttribute('height'));
        var unitless = !/%|em|ex|rem|vw|vh/.test((svg.getAttribute('width') || '') + (svg.getAttribute('height') || ''));
        if (!svg.hasAttribute('viewBox') && w > 0 && h > 0 && unitless)
            svg.setAttribute('viewBox', '0 0 ' + w + ' ' + h);
        if (natural) {
            // A library's own width and height in px are its natural size (TikZ
            // draws TeX points larger than 1 px each, so its text matches the
            // page's math). Anything else ("100%", "200pt", none): the viewBox
            // is the natural size. Never shown larger than that.
            var plainPx = /^\s*\d+(?:\.\d+)?(?:px)?\s*$/;
            var vb = String(svg.getAttribute('viewBox') || '').trim().split(/[\s,]+/).map(parseFloat);
            if (plainPx.test(svg.getAttribute('width') || '') && plainPx.test(svg.getAttribute('height') || '') && w > 0 && h > 0) {
                svg.setAttribute('width', String(Math.round(w * 100) / 100));
                svg.setAttribute('height', String(Math.round(h * 100) / 100));
            } else if (vb.length === 4 && vb[2] > 0 && vb[3] > 0) {
                svg.setAttribute('width', String(Math.round(vb[2] * 100) / 100));
                svg.setAttribute('height', String(Math.round(vb[3] * 100) / 100));
            }
        }
        svg.removeAttribute('x');
        svg.removeAttribute('y');
    }

    function buildFigure(source) {
        var text = String(source);
        var start = text.search(/<svg[\s>]/i);
        var end = text.toLowerCase().lastIndexOf('</svg>');
        if (start < 0 || end < start)
            return figureError('(This drawing could not be shown: it has no complete <svg> element.)');
        text = text.slice(start, end + 6);

        var result = sanitizeSVGText(text, svgPurifier);
        var svg = result.svg;
        if (!svg)
            return figureError('(This drawing could not be shown.)');

        var inlineLocks = applyInlineStyles(svg);
        // <style> rules sit between presentation attributes and inline styles.
        result.sheets.forEach(function (sheet) {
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
        finishSVG(svg, false);

        var figure = doc.createElement('div');
        figure.className = 'skp-figure';
        figure.appendChild(svg);
        return figure;
    }

    // ---- Library style sheets ----
    // Libraries style their SVG with real CSS (classes, descendant
    // selectors, :not(), !important) and some at-rules. Rules are parsed
    // here, at-rules dropped, and each simple rule applied in cascade order
    // (importance, specificity, order) as presentation attributes. Only
    // presentation properties with checked values get through.

    var LIB_SELECTOR = /^[\w\s.#,>+~*:()\[\]="'|^$-]{1,400}$/;
    var LIB_DYNAMIC = /::|:(?:hover|focus|focus-within|focus-visible|active|visited|link|target|checked|root|host)\b/i;
    var MAX_LIBRARY_RULES = 3000;

    // Splits at `sep` outside brackets, parentheses and quotes.
    function splitTopLevel(text, sep) {
        var parts = [], depth = 0, quote = null, start = 0;
        for (var i = 0; i < text.length; i++) {
            var c = text.charAt(i);
            if (quote) {
                if (c === quote)
                    quote = null;
            } else if (c === '"' || c === "'") {
                quote = c;
            } else if (c === '(' || c === '[') {
                depth++;
            } else if (c === ')' || c === ']') {
                depth = Math.max(0, depth - 1);
            } else if (c === sep && depth === 0) {
                parts.push(text.slice(start, i));
                start = i + 1;
            }
        }
        parts.push(text.slice(start));
        return parts;
    }

    // Index just past the block that opens at text[open] === '{'.
    function skipBlock(text, open) {
        var depth = 0;
        for (var i = open; i < text.length; i++) {
            var c = text.charAt(i);
            if (c === '{')
                depth++;
            else if (c === '}' && --depth === 0)
                return i + 1;
        }
        return text.length;
    }

    function parseLibraryStyleSheet(text) {
        var rules = [];
        text = String(text).replace(/\/\*[\s\S]*?\*\//g, '');
        // Escapes could spell anything; such a sheet is not used at all.
        if (/\\/.test(text))
            return rules;
        var i = 0;
        while (i < text.length && rules.length < MAX_LIBRARY_RULES) {
            while (i < text.length && /\s/.test(text.charAt(i)))
                i++;
            if (i >= text.length)
                break;
            var open = text.indexOf('{', i);
            if (text.charAt(i) === '@') {
                // @import ...; or @keyframes/@media/@font-face {...}: dropped whole
                var semi = text.indexOf(';', i);
                if (semi >= 0 && (open < 0 || semi < open)) {
                    i = semi + 1;
                    continue;
                }
                if (open < 0)
                    break;
                i = skipBlock(text, open);
                continue;
            }
            if (open < 0)
                break;
            var selector = text.slice(i, open).trim();
            var end = skipBlock(text, open);
            var body = text.slice(open + 1, end - 1);
            i = end;
            if (/[{}]/.test(body) || !LIB_SELECTOR.test(selector) || LIB_DYNAMIC.test(selector) || /url/i.test(selector))
                continue;
            var decls = [];
            splitTopLevel(body, ';').forEach(function (decl) {
                var colon = decl.indexOf(':');
                if (colon < 0)
                    return;
                var name = decl.slice(0, colon).trim().toLowerCase();
                var raw = decl.slice(colon + 1);
                var important = /!\s*important\s*$/i.test(raw);
                var value = safePresentationValue(raw.replace(/!\s*important\s*$/i, ''));
                if (PRESENTATION.indexOf(name) >= 0 && value !== null && value !== '')
                    decls.push([name, value, important]);
            });
            if (!decls.length)
                continue;
            splitTopLevel(selector, ',').forEach(function (single) {
                single = single.trim();
                if (single)
                    rules.push({ selector: single, decls: decls, specificity: specificity(single), order: rules.length });
            });
        }
        return rules;
    }

    function specificity(selector) {
        var s = selector.replace(/"[^"]*"|'[^']*'/g, '""');
        var ids = (s.match(/#[\w-]+/g) || []).length;
        var classes = (s.match(/\.[\w-]+|\[[^\]]*\]|:(?!not\()[\w-]+(?:\([^)]*\))?/g) || []).length;
        var types = (s.replace(/#[\w-]+|\.[\w-]+|\[[^\]]*\]|:[\w-]+(?:\([^)]*\))?/g, ' ').match(/[A-Za-z][\w-]*/g) || []).length;
        return ids * 1e6 + classes * 1e3 + types;
    }

    function matchAll(svg, selector) {
        var list;
        try {
            list = Array.prototype.slice.call(svg.querySelectorAll(selector));
            if (svg.matches(selector))
                list.unshift(svg);
        } catch (e) {
            return [];
        }
        return list;
    }

    function applyLibraryStyleSheets(svg, sheets, inlineLocks) {
        var rules = [];
        sheets.forEach(function (sheet) {
            parseLibraryStyleSheet(sheet).forEach(function (rule) {
                rule.order = rules.length;
                rules.push(rule);
            });
        });
        rules = rules.slice(0, MAX_LIBRARY_RULES);
        rules.sort(function (a, b) { return a.specificity - b.specificity || a.order - b.order; });
        var cache = new Map();
        function matches(rule) {
            if (!cache.has(rule.selector))
                cache.set(rule.selector, matchAll(svg, rule.selector));
            return cache.get(rule.selector);
        }
        [false, true].forEach(function (importantPass) {
            rules.forEach(function (rule) {
                var decls = rule.decls.filter(function (d) { return d[2] === importantPass; });
                if (!decls.length)
                    return;
                matches(rule).forEach(function (el) {
                    var locked = importantPass ? [] : (inlineLocks.get(el) || []);
                    decls.forEach(function (d) {
                        if (locked.indexOf(d[0]) < 0)
                            el.setAttribute(d[0], d[1]);
                    });
                });
            });
        });
    }

    function buildLibrarySVG(text) {
        text = String(text);
        var start = text.search(/<svg[\s>]/i);
        var end = text.toLowerCase().lastIndexOf('</svg>');
        if (start < 0 || end < start)
            throw new Error('the library returned no <svg>');
        var result = sanitizeSVGText(text.slice(start, end + 6), librarySvgPurifier, LIBRARY_SVG_CONFIG);
        var svg = result.svg;
        if (!svg)
            throw new Error('the library returned no usable <svg>');
        var inlineLocks = applyInlineStyles(svg);
        applyLibraryStyleSheets(svg, result.sheets, inlineLocks);
        Array.prototype.forEach.call(svg.querySelectorAll('[class]'), function (el) { el.removeAttribute('class'); });
        svg.removeAttribute('class');
        figureCount += 1;
        prefixIds(svg, 'skp' + figureCount + '-');
        finishSVG(svg, true);
        return svg;
    }

    // ---------------------------------------------------------------------
    // Library HTML (pseudocode with KaTeX inside, highlighted code)

    // CSS a library may set on its own HTML; applied through the CSSOM.
    var LIBRARY_HTML_PROPERTIES = ['height', 'width', 'min-width', 'max-width', 'min-height', 'vertical-align', 'top', 'bottom',
        'left', 'right', 'position', 'margin', 'margin-left', 'margin-right', 'margin-top', 'margin-bottom', 'padding',
        'padding-left', 'padding-right', 'padding-top', 'padding-bottom', 'border-bottom-width', 'border-top-width',
        'border-left-width', 'border-right-width', 'border-style', 'border-bottom-style', 'border-top-style', 'border-color',
        'font-size', 'font-style', 'font-weight', 'color', 'text-indent', 'text-align', 'display', 'line-height', 'white-space'];
    var LIBRARY_HTML_VALUE = /^[\w\s#.,%+()-]{0,120}$/;
    var LIBRARY_HTML_TAGS = HTML_TAGS.filter(function (t) { return t !== 'a'; }).concat(['svg', 'path', 'line', 'g', 'rect']);
    var LIBRARY_HTML_ATTRS = ['class', 'colspan', 'rowspan', 'align', 'width', 'height', 'viewBox', 'preserveAspectRatio',
        'd', 'x', 'y', 'x1', 'y1', 'x2', 'y2', 'fill', 'stroke', 'stroke-width', 'transform', 'data-skp-css'];

    function libraryDeclarations(text) {
        var result = [];
        String(text).split(';').forEach(function (decl) {
            var colon = decl.indexOf(':');
            if (colon < 0)
                return;
            var name = decl.slice(0, colon).trim().toLowerCase();
            var value = decl.slice(colon + 1).trim();
            if (LIBRARY_HTML_PROPERTIES.indexOf(name) >= 0 && LIBRARY_HTML_VALUE.test(value) &&
                !/url|expression|javascript|var\s*\(|attr\s*\(|image/i.test(value))
                result.push([name, value]);
        });
        return result;
    }

    var libraryHtmlPurifier = DOMPurify(window);
    libraryHtmlPurifier.addHook('uponSanitizeAttribute', function (node, data) {
        var name = data.attrName;
        if (name === 'style') {
            var decls = libraryDeclarations(data.attrValue);
            if (decls.length)
                node.setAttribute('data-skp-css', JSON.stringify(decls));
            data.keepAttr = false;
        } else if (name === 'class') {
            data.attrValue = String(data.attrValue).split(/\s+/).filter(function (t) { return LIBRARY_CLASS_TOKEN.test(t); }).join(' ');
            if (!data.attrValue)
                data.keepAttr = false;
        } else if (name !== 'data-skp-css' && (/^on/i.test(name) || /url\s*\(|javascript:|data:/i.test(String(data.attrValue)))) {
            data.keepAttr = false;
        }
    });

    var LIBRARY_HTML_CONFIG = {
        ALLOWED_TAGS: LIBRARY_HTML_TAGS,
        ALLOWED_ATTR: LIBRARY_HTML_ATTRS,
        ADD_FORBID_CONTENTS: ['math', 'annotation', 'semantics', 'style', 'script'],
        ALLOW_DATA_ATTR: false,
        ALLOW_ARIA_ATTR: false,
        ALLOW_UNKNOWN_PROTOCOLS: false,
        SANITIZE_DOM: true,
        KEEP_CONTENT: true,
        RETURN_DOM_FRAGMENT: true
    };

    function buildLibraryHTML(html) {
        var fragment = libraryHtmlPurifier.sanitize(String(html), LIBRARY_HTML_CONFIG);
        Array.prototype.forEach.call(fragment.querySelectorAll('[data-skp-css]'), function (el) {
            var raw = el.getAttribute('data-skp-css');
            el.removeAttribute('data-skp-css');
            var decls;
            try { decls = JSON.parse(raw); } catch (e) { return; }
            if (!Array.isArray(decls))
                return;
            decls.forEach(function (d) {
                // Checked again: the attribute could have come from the library's output.
                if (Array.isArray(d) && libraryDeclarations(d[0] + ':' + d[1]).length === 1)
                    el.style.setProperty(d[0], d[1]);
            });
        });
        return fragment;
    }

    var codePurifier = DOMPurify(window);
    codePurifier.addHook('uponSanitizeAttribute', function (node, data) {
        if (data.attrName === 'class') {
            data.attrValue = String(data.attrValue).split(/\s+/).filter(function (t) { return /^(?:hljs-[\w-]{1,40}|[a-z]{1,20}_)$/.test(t); }).join(' ');
            if (!data.attrValue)
                data.keepAttr = false;
        }
    });
    var CODE_CONFIG = { ALLOWED_TAGS: ['span'], ALLOWED_ATTR: ['class'], KEEP_CONTENT: true, ALLOW_DATA_ATTR: false, ALLOW_ARIA_ATTR: false, RETURN_DOM_FRAGMENT: true };

    // ---------------------------------------------------------------------
    // Loading bundle files on demand

    var loads = Object.create(null);

    function loadAsset(path) {
        if (loads[path])
            return loads[path];
        loads[path] = new Promise(function (resolve, reject) {
            var el;
            if (/\.css$/.test(path)) {
                el = doc.createElement('link');
                el.rel = 'stylesheet';
                el.href = path;
            } else {
                el = doc.createElement('script');
                el.async = false;
                el.src = path;
            }
            el.onload = function () { resolve(); };
            el.onerror = function () { reject(new Error('could not load ' + path)); };
            doc.head.appendChild(el);
        });
        return loads[path];
    }

    function timeout(promise, ms, message, onTimeout) {
        var timer = null;
        return Promise.race([
            promise,
            new Promise(function (resolve, reject) {
                timer = window.setTimeout(function () {
                    if (onTimeout) {
                        try { onTimeout(); } catch (e) {}
                    }
                    reject(new Error(message));
                }, Math.max(0, ms));
            })
        ]).then(function (value) {
            window.clearTimeout(timer);
            return value;
        }, function (error) {
            window.clearTimeout(timer);
            throw error;
        });
    }

    var kindLoads = Object.create(null);

    // The module's spec once its module, scripts and styles are in.
    function loadKind(kind) {
        if (kindLoads[kind])
            return kindLoads[kind];
        kindLoads[kind] = loadAsset(Figures.moduleURL(kind)).then(function () {
            var spec = Figures.get(kind);
            if (!spec)
                throw new Error('figures/' + kind + '.js did not define ' + kind + (Figures.problems().length ? ' (' + Figures.problems().join('; ') + ')' : ''));
            var chain = Promise.resolve();
            spec.scripts.forEach(function (path) {
                chain = chain.then(function () { return loadAsset(path); });
            });
            return Promise.all([chain].concat(spec.styles.map(loadAsset))).then(function () { return spec; });
        });
        return kindLoads[kind];
    }

    // ---------------------------------------------------------------------
    // Figures

    var KIND_NAMES = {
        'svg': 'drawing', 'mermaid': 'Mermaid diagram', 'dot': 'Graphviz graph', 'vega-lite': 'chart',
        'pseudocode': 'algorithm', 'tikz': 'TikZ figure'
    };

    function cssVar(name) {
        return window.getComputedStyle(doc.documentElement).getPropertyValue(name).trim();
    }

    function makeEnv(contentEl) {
        var palette = {
            text: cssVar('--skp-text'), muted: cssVar('--skp-muted'), rule: cssVar('--skp-rule'),
            faint: cssVar('--skp-faint'), accent: cssVar('--skp-accent'), accentFill: cssVar('--skp-accent-fill'),
            line: cssVar('--skp-line'), series: []
        };
        for (var i = 1; i <= 8; i++) {
            var c = cssVar('--skp-series-' + i);
            if (c)
                palette.series.push(c);
        }
        Object.freeze(palette.series);
        return Object.freeze({
            columnWidth: contentEl.clientWidth || 492,
            fontFamily: window.getComputedStyle(doc.body).fontFamily,
            monoFamily: cssVar('--skp-mono'),
            fontSize: COLUMN_FONT_PX,
            palette: Object.freeze(palette)
        });
    }

    // What the reader sees in place of a figure that could not be drawn.
    function figureFallback(kind, reason, source) {
        var wrap = doc.createElement('div');
        wrap.className = 'skp-figure-fallback';
        var note = doc.createElement('div');
        note.className = 'skp-figure-note';
        note.textContent = 'This ' + (KIND_NAMES[kind] || 'figure') + ' could not be drawn (' + reason + '). Its source:';
        var pre = doc.createElement('pre');
        var code = doc.createElement('code');
        code.textContent = source.length > MAX_FALLBACK_SOURCE ?
            source.slice(0, MAX_FALLBACK_SOURCE) + '\n… (' + (source.length - MAX_FALLBACK_SOURCE) + ' more characters)' : source;
        pre.appendChild(code);
        wrap.appendChild(note);
        wrap.appendChild(pre);
        return wrap;
    }

    function placeLibraryFigure(kind, output) {
        var figure = doc.createElement('div');
        figure.className = 'skp-figure skp-figure-' + kind;
        if (output && typeof output.svg === 'string') {
            figure.appendChild(buildLibrarySVG(output.svg));
        } else if (output && typeof output.html === 'string') {
            figure.className += ' skp-figure-html';
            figure.appendChild(buildLibraryHTML(output.html));
            if (!figure.textContent.trim())
                throw new Error('the library returned empty HTML');
        } else {
            throw new Error('the library returned neither svg nor html');
        }
        return figure;
    }

    // Runs one library figure; resolves (never rejects) to {node, ok, ms, note}.
    function runFigure(entry, env, deadline) {
        var started = now();
        var kind = entry.kind;
        function failed(reason, note) {
            return { node: figureFallback(kind, reason, entry.source), ok: false, ms: Math.round(now() - started), note: oneLine(note, 300) };
        }
        if (entry.source.length > MAX_FIGURE_SOURCE)
            return Promise.resolve(failed('it is too long', 'source is ' + entry.source.length + ' characters, the limit is ' + MAX_FIGURE_SOURCE));
        if (deadline - now() < 250)
            return Promise.resolve(failed('the page ran out of time', 'not started: the page budget of ' + PAGE_BUDGET_MS / 1000 + ' s was used up'));
        var phase = 'load';
        var spec = null;
        return timeout(loadKind(kind), Math.min(LOAD_BUDGET_MS, deadline - now()),
                       'loading the ' + kind + ' module and libraries timed out').then(function (loaded) {
            spec = loaded;
            phase = 'render';
            var budget = Math.min(spec.budget, deadline - now());
            var renderStart = now();
            return timeout(Promise.resolve().then(function () { return spec.render(entry.source, env); }), budget,
                           'timed out after ' + Math.round(budget / 100) / 10 + ' s' + (budget < spec.budget ? ' (page budget)' : ''),
                           function () { spec.cancel(); }).then(function (output) {
                phase = 'sanitize';
                var node = placeLibraryFigure(kind, output);
                // A module may say how it got there (e.g. Graphviz without its worker).
                var note = output && typeof output.note === 'string' ? oneLine(output.note, 300) : '';
                return { node: node, ok: true, ms: Math.round(now() - started), note: note, renderMs: Math.round(now() - renderStart) };
            });
        }).catch(function (error) {
            var message = String(error && error.message || error || 'unknown error');
            var reason = /timed out/.test(message) ? 'it took too long' :
                         phase === 'load' ? 'the drawing library did not load' :
                         phase === 'sanitize' ? 'its output was not usable' : 'there is an error in it';
            if (phase === 'load' && !/^could not load|module|timed out/.test(message))
                message = 'load: ' + message;
            return failed(reason, message);
        });
    }

    // ```svg fences are placed at once; the others are collected for runFigures.
    function placeFigures(root, figures, nonce, report) {
        var pending = [];
        Array.prototype.forEach.call(root.querySelectorAll('.skp-figure[data-skp]'), function (el) {
            var key = el.getAttribute('data-skp') || '';
            var prefix = nonce + '-';
            var index = key.indexOf(prefix) === 0 && /^\d{1,4}$/.test(key.slice(prefix.length)) ? parseInt(key.slice(prefix.length), 10) : -1;
            if (!(index >= 0 && index < figures.length) || figures[index].placed) {
                // Not one of ours: the content imitated a placeholder.
                el.parentNode.removeChild(el);
                return;
            }
            var entry = figures[index];
            entry.placed = true;
            if (entry.kind === 'svg') {
                var started = now();
                var node = buildFigure(entry.source);
                var ok = node.className !== 'skp-figure-error';
                el.parentNode.replaceChild(node, el);
                entry.report = { kind: 'svg', ok: ok, ms: Math.round(now() - started), note: ok ? '' : oneLine(node.textContent, 200) };
                report.push(entry.report);
            } else {
                entry.element = el;
                el.removeAttribute('data-skp');
                entry.report = { kind: entry.kind, ok: false, ms: 0, note: '' };
                report.push(entry.report);
                pending.push(entry);
            }
        });
        return pending;
    }

    // One after another, in document order: libraries share global state
    // and the report's times then mean something.
    function runFigures(pending, env, deadline) {
        var chain = Promise.resolve();
        pending.forEach(function (entry, i) {
            chain = chain.then(function () {
                var result;
                if (i >= MAX_FIGURES) {
                    result = Promise.resolve({ node: figureFallback(entry.kind, 'the page has too many figures', entry.source), ok: false, ms: 0,
                                               note: 'not started: more than ' + MAX_FIGURES + ' figures on the page' });
                } else {
                    result = runFigure(entry, env, deadline);
                }
                return result.then(function (outcome) {
                    entry.node = outcome.ok ? outcome.node : null;
                    if (entry.element.parentNode)
                        entry.element.parentNode.replaceChild(outcome.node, entry.element);
                    entry.report.ok = outcome.ok;
                    entry.report.ms = outcome.ms;
                    entry.report.note = outcome.note;
                });
            });
        });
        return chain;
    }

    // The smallest text of a placed figure as it will be printed, in px:
    // each <text>'s size in the drawing's own units times how much the
    // drawing was scaled to fit the column; for an HTML figure, its type size.
    var MIN_TEXT_PX = 7.5;

    function smallestText(figure) {
        var svg = figure.querySelector(':scope > svg');
        if (!svg)
            return parseFloat(window.getComputedStyle(figure).fontSize) || null;
        var vb = String(svg.getAttribute('viewBox') || '').trim().split(/[\s,]+/).map(parseFloat);
        var shown = svg.getBoundingClientRect().width;
        if (!(vb.length === 4 && vb[2] > 0 && shown > 0))
            return null;
        // nested <svg> rows (a split timeline) are drawn at their own size inside the outer one
        var scale = shown / vb[2];
        var smallest = Infinity;
        var texts = svg.querySelectorAll('text');
        for (var i = 0; i < texts.length && i < 3000; i++) {
            if (!texts[i].textContent.trim())
                continue;
            var size = parseFloat(window.getComputedStyle(texts[i]).fontSize);
            var inner = texts[i].ownerSVGElement;
            var innerScale = 1;
            while (inner && inner !== svg) {
                var ivb = String(inner.getAttribute('viewBox') || '').trim().split(/[\s,]+/).map(parseFloat);
                var iw = parseFloat(inner.getAttribute('width'));
                if (ivb.length === 4 && ivb[2] > 0 && iw > 0)
                    innerScale *= iw / ivb[2];
                inner = inner.parentNode && inner.parentNode.closest ? inner.parentNode.closest('svg') : null;
            }
            if (size > 0)
                smallest = Math.min(smallest, size * innerScale * scale);
        }
        return isFinite(smallest) ? smallest : null;
    }

    // Says so in the report when a figure's text came out smaller than can be read.
    function noteSmallText(pending) {
        pending.forEach(function (entry) {
            if (!entry.report.ok || !entry.node)
                return;
            var px = smallestText(entry.node);
            if (px !== null && px < MIN_TEXT_PX) {
                var note = 'smallest text ' + (Math.round(px * 10) / 10) + ' px after scaling to the column';
                entry.report.note = entry.report.note ? entry.report.note + '; ' + note : note;
            }
        });
    }

    // ---------------------------------------------------------------------
    // Code highlighting (any fence language that is not a figure)

    var PLAIN_LANGUAGES = ['', 'text', 'txt', 'plain', 'plaintext', 'output', 'none', 'nohighlight'];

    function highlightCode(root, report) {
        var blocks = [];
        Array.prototype.forEach.call(root.querySelectorAll('pre > code[class]'), function (code) {
            var m = /(?:^|\s)language-([\w+#.-]{1,40})(?:\s|$)/.exec(code.className);
            if (m && PLAIN_LANGUAGES.indexOf(m[1].toLowerCase()) < 0 && code.textContent.length <= MAX_HIGHLIGHT_CHARS)
                blocks.push({ code: code, lang: m[1].toLowerCase() });
        });
        if (!blocks.length)
            return Promise.resolve();
        blocks = blocks.slice(0, MAX_HIGHLIGHT_BLOCKS);
        var started = now();
        return timeout(loadAsset(HIGHLIGHT_SCRIPT), LOAD_BUDGET_MS, 'loading highlight.js timed out').then(function () {
            var hljs = window.hljs;
            if (!hljs || typeof hljs.highlight !== 'function')
                throw new Error('highlight.js did not define hljs');
            hljs.configure({ ignoreUnescapedHTML: true, throwUnescapedHTML: false });
            blocks.forEach(function (block) {
                if (!hljs.getLanguage(block.lang))
                    return;
                try {
                    var html = hljs.highlight(block.code.textContent, { language: block.lang, ignoreIllegals: true }).value;
                    var fragment = codePurifier.sanitize(html, CODE_CONFIG);
                    block.code.textContent = '';
                    block.code.appendChild(fragment);
                    block.code.classList.add('skp-hl');
                } catch (e) {
                    // the block stays plain
                }
            });
        }).catch(function (error) {
            report.push({ kind: 'highlight', ok: false, ms: Math.round(now() - started), note: oneLine(error && error.message, 200) });
        });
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

    // Punctuation that touches inline math stays on the math's line: KaTeX's
    // box and the text after it are separate boxes, so WebKit could break
    // "set $S$." before the full stop. The adjacent punctuation (only that,
    // never a word) and the math go into one wrapper that does not break, so
    // they move to the next line together. Only for math that is short (one
    // KaTeX box, which cannot break anyway, or at most 40% of the column):
    // long inline math keeps its own break points and is never at risk of
    // overflowing. The text and its order are unchanged.
    var NOBR_MAX_FRACTION = 0.4;
    var CLOSING_PUNCTUATION = /^[.,;:!?)\]}'"\u2019\u201D\u00BB\u2026]{1,4}/;
    var OPENING_PUNCTUATION = /[(\[{'"\u2018\u201C\u00AB]{1,3}$/;

    function keepPunctuationWithMath(root) {
        var column = root.clientWidth || 492;
        Array.prototype.forEach.call(root.querySelectorAll('.skp-math'), function (el) {
            if (/(?:^|\s)skp-display-math(?:\s|$)/.test(el.className) || el.closest('pre, code, .skp-figure, .skp-nobr') || !el.parentNode)
                return;
            var bases = el.querySelectorAll('.katex-html > .katex-base, .katex-html > .base').length;
            var rects = el.getClientRects();
            if (bases > 1 && !(rects.length === 1 && rects[0].width <= column * NOBR_MAX_FRACTION))
                return;
            var next = el.nextSibling, prev = el.previousSibling;
            var after = next && next.nodeType === 3 ? CLOSING_PUNCTUATION.exec(next.data) : null;
            var before = prev && prev.nodeType === 3 ? OPENING_PUNCTUATION.exec(prev.data) : null;
            if (!after && !before)
                return;
            var wrap = doc.createElement('span');
            wrap.className = 'skp-nobr';
            el.parentNode.insertBefore(wrap, el);
            if (before) {
                prev.data = prev.data.slice(0, prev.data.length - before[0].length);
                wrap.appendChild(doc.createTextNode(before[0]));
            }
            wrap.appendChild(el);
            if (after) {
                next.data = next.data.slice(after[0].length);
                wrap.appendChild(doc.createTextNode(after[0]));
            }
        });
    }

    // \ce and \pu (chemistry) come from KaTeX's mhchem extension, loaded
    // only for a page that uses them.
    function loadChemistry(root, report) {
        var needs = Array.prototype.some.call(root.querySelectorAll('.skp-math[data-tex]'), function (el) {
            return /\\(?:ce|pu)\s*\{/.test(el.getAttribute('data-tex') || '');
        });
        if (!needs)
            return Promise.resolve();
        var started = now();
        return timeout(loadAsset(MHCHEM_SCRIPT), LOAD_BUDGET_MS, 'loading mhchem timed out').catch(function (error) {
            report.push({ kind: 'mhchem', ok: false, ms: Math.round(now() - started), note: oneLine(error && error.message, 200) });
        });
    }

    function wrapTables(root) {
        Array.prototype.forEach.call(root.querySelectorAll('table'), function (table) {
            if (table.closest('.skp-figure'))
                return;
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
            if (el.closest('.skp-figure'))
                return;
            var inner = el.querySelector('.katex') || el;
            shrink(el, function () { return Math.max(el.scrollWidth, inner.scrollWidth); });
        });
        Array.prototype.forEach.call(root.querySelectorAll('.skp-table-wrap > table'), function (table) {
            shrink(table, function () { return table.getBoundingClientRect().width; });
        });
        // An HTML figure (an algorithm) that is too wide is scaled as a whole.
        Array.prototype.forEach.call(root.querySelectorAll('.skp-figure-html'), function (figure) {
            shrink(figure, function () { return figure.scrollWidth; });
        });
    }

    // Font families used by text in figures (TikZ brings its own fonts).
    function figureFontFamilies(root) {
        var families = Object.create(null);
        var texts = root.querySelectorAll('.skp-figure text, .skp-figure tspan');
        for (var i = 0; i < texts.length && i < 5000; i++) {
            window.getComputedStyle(texts[i]).fontFamily.split(',').forEach(function (f) {
                families[f.trim().replace(/^["']|["']$/g, '').toLowerCase()] = true;
            });
        }
        return families;
    }

    // The page is measured and captured once, so every font it uses must be
    // in before that. fonts.ready alone is not enough: a browser may start
    // a load a moment after the layout that needs it (WebKit batches font
    // loads), and ready read before that is already resolved. So when there
    // is math, every KaTeX face is loaded explicitly (they are local and
    // small), likewise every face a figure's text names, then ready is
    // awaited for anything else.
    function waitForFonts(root) {
        var loads = [];
        if (!doc.fonts || !doc.fonts.ready)
            return Promise.resolve();
        var hasMath = !!root.querySelector('.katex');
        var families = root.querySelector('.skp-figure text') ? figureFontFamilies(root) : Object.create(null);
        if (typeof doc.fonts.forEach === 'function') {
            doc.fonts.forEach(function (face) {
                var family = String(face.family).replace(/^["']|["']$/g, '');
                if (face.status !== 'loaded' && ((hasMath && /^KaTeX_/.test(family)) || families[family.toLowerCase()]))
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

    function renderInto(contentEl, content, report) {
        var figures = [];
        var nonce = makeNonce();
        var html = makeMarkdown(figures, nonce).parse(content);
        var fragment = htmlPurifier.sanitize(html, HTML_CONFIG);
        contentEl.appendChild(fragment);
        return placeFigures(contentEl, figures, nonce, report);
    }

    function showSource(contentEl, content) {
        contentEl.textContent = '';
        var pre = doc.createElement('pre');
        pre.textContent = content;
        contentEl.appendChild(pre);
    }

    // ---------------------------------------------------------------------
    // Page references: (p. 12), (pp. 12-14), (pp. 4, 7 and 9), page xii ...
    //
    // With options.pageLabels (the document's printed page labels, index =
    // page index), references in running text are resolved to a page index:
    // a printed label that matches (ignoring case; the first page with it)
    // wins, else a plain number from 1 to the page count; anything else stays
    // text. A range links to its first page; each item of a list is its own
    // link, the first one including the "p."/"pp."/"page"/"pages". A resolved
    // reference becomes <span class="skp-pageref">, nothing more: its page
    // index stays in this script, and its rectangles (one per line box) are
    // returned with the page. Never inside code, math, figures, algorithms or
    // footnote markers. Without labels the page is not touched at all.

    var MAX_PAGE_LABELS = 100000;
    var MAX_PAGE_REFS = 2000;
    var REF_MARK = /(^|[^0-9A-Za-z\u00C0-\u024F])(pp?\.|pages?)(?=[ \t\u00A0]{0,2}[0-9A-Za-z])/gi;
    var REF_SPACE = /[ \t\u00A0]{0,2}/y;
    var REF_RUN = /[0-9A-Za-z]{1,12}(?:[-.][0-9A-Za-z]{1,12}){0,3}(?![0-9A-Za-z])/y;
    var REF_TOKEN = /(?:[A-Za-z]{0,4}[0-9][0-9A-Za-z]{0,7}|[ivxlcdm]{1,8})(?![0-9A-Za-z])/iy;
    var REF_RANGE = /[ \t\u00A0]{0,2}[-\u2013][ \t\u00A0]{0,2}/y;
    var REF_LIST = /(?:[ \t\u00A0]{0,2},[ \t\u00A0]{0,2}(?:and[ \t\u00A0]{1,2})?|[ \t\u00A0]{1,2}(?:and|&)[ \t\u00A0]{1,2})/iy;
    var REF_SKIP = 'pre, code, kbd, samp, .katex, .skp-math, .skp-figure, .skp-figure-fallback, .skp-figure-error, .skp-fnref, svg, .skp-pageref';

    function makePageResolver(labels) {
        var byLabel = Object.create(null);
        labels.forEach(function (label, index) {
            var key = label.trim().toLowerCase();
            if (key && !(key in byLabel))
                byLabel[key] = index;
        });
        return function (token) {
            var key = String(token).toLowerCase();
            if (key in byLabel)
                return byLabel[key];
            if (/^[0-9]{1,6}$/.test(key)) {
                var n = parseInt(key, 10);
                if (n >= 1 && n <= labels.length)
                    return n - 1;
            }
            return -1;
        };
    }

    function sticky(re, text, at) {
        re.lastIndex = at;
        var m = re.exec(text);
        return m && m.index === at ? m : null;
    }

    // One item at `at`: a printed label as a whole ("A-3", "2.4"), else a
    // token or a range of two. {end, page} or null when there is no item.
    function readRefEnd(text, at, resolve) {
        var run = sticky(REF_RUN, text, at);
        if (run && /[-.]/.test(run[0]) && resolve(run[0]) >= 0)
            return run[0];
        var token = sticky(REF_TOKEN, text, at);
        return token ? token[0] : null;
    }

    function readRefItem(text, at, resolve) {
        var first = readRefEnd(text, at, resolve);
        if (!first)
            return null;
        var end = at + first.length;
        var dash = sticky(REF_RANGE, text, end);
        if (dash) {
            var second = readRefEnd(text, end + dash[0].length, resolve);
            if (second)
                end = end + dash[0].length + second.length;
        }
        return { end: end, page: resolve(first) };
    }

    // [{start, end, page}] for the references in one string; page may be -1.
    function findRefs(text, resolve) {
        var found = [];
        REF_MARK.lastIndex = 0;
        var m;
        while ((m = REF_MARK.exec(text)) && found.length < MAX_PAGE_REFS) {
            var start = m.index + m[1].length;
            var at = start + m[2].length;
            at += sticky(REF_SPACE, text, at)[0].length;
            var item = readRefItem(text, at, resolve);
            if (!item)
                continue;
            found.push({ start: start, end: item.end, page: item.page });
            at = item.end;
            for (;;) {
                var sep = sticky(REF_LIST, text, at);
                var next = sep ? readRefItem(text, at + sep[0].length, resolve) : null;
                if (!next)
                    break;
                found.push({ start: at + sep[0].length, end: next.end, page: next.page });
                at = next.end;
            }
            REF_MARK.lastIndex = Math.max(REF_MARK.lastIndex, at);
        }
        return found;
    }

    function linkPageRefs(root, labels) {
        var resolve = makePageResolver(labels);
        var refs = [];
        var walker = doc.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        var nodes = [];
        for (var node = walker.nextNode(); node; node = walker.nextNode()) {
            if (/p|P/.test(node.data) && !(node.parentNode && node.parentNode.closest && node.parentNode.closest(REF_SKIP)))
                nodes.push(node);
        }
        nodes.forEach(function (textNode) {
            var found = findRefs(textNode.data, resolve).filter(function (r) { return r.page >= 0; });
            var inNode = [];
            // from the end, so earlier offsets stay valid
            for (var i = found.length - 1; i >= 0 && refs.length + inNode.length < MAX_PAGE_REFS; i--) {
                var ref = found[i];
                var tail = textNode.splitText(ref.start);
                tail.splitText(ref.end - ref.start);
                var span = doc.createElement('span');
                span.className = 'skp-pageref';
                tail.parentNode.insertBefore(span, tail);
                span.appendChild(tail);
                inNode.unshift({ element: span, page: ref.page });
            }
            refs = refs.concat(inNode);
        });
        return refs;
    }

    // One rectangle per line box, in CSS px from the top left of the page.
    function pageRefRects(refs) {
        var links = [];
        var sx = window.scrollX || 0, sy = window.scrollY || 0;
        refs.forEach(function (ref) {
            Array.prototype.forEach.call(ref.element.getClientRects(), function (r) {
                if (r.width > 0.5 && r.height > 0.5 && links.length < MAX_PAGE_REFS)
                    links.push({ page: ref.page, x: Math.round((r.left + sx) * 100) / 100, y: Math.round((r.top + sy) * 100) / 100,
                                 w: Math.round(r.width * 100) / 100, h: Math.round(r.height * 100) / 100 });
            });
        });
        return links;
    }

    function pageLabelsOf(options) {
        var labels = options && typeof options === 'object' && Array.isArray(options.pageLabels) ? options.pageLabels : [];
        return labels.slice(0, MAX_PAGE_LABELS).map(function (label) { return typeof label === 'string' ? label.slice(0, 40) : ''; });
    }

    function render(title, content, options) {
        if (rendered)
            return Promise.reject(new Error('PageKit renders one page per load'));
        rendered = true;
        title = typeof title === 'string' ? title : '';
        content = typeof content === 'string' ? content : '';

        var labels = pageLabelsOf(options);
        var refs = [];
        var deadline = now() + PAGE_BUDGET_MS;
        var titleEl = doc.getElementById('skp-title');
        var contentEl = doc.getElementById('skp-content');
        var report = [];
        var pending = [];
        titleEl.textContent = title.trim();
        try {
            pending = renderInto(contentEl, content, report);
            dropRepeatedTitle(contentEl, title);
        } catch (e) {
            // Better the source as plain text than no page at all.
            showSource(contentEl, content);
            pending = [];
            report.length = 0;
        }
        var env = makeEnv(contentEl);
        return loadChemistry(contentEl, report).then(function () {
            renderMath(contentEl);
            keepPunctuationWithMath(contentEl);
            if (labels.length)
                refs = linkPageRefs(contentEl, labels);
            return highlightCode(contentEl, report);
        }).then(function () {
            return runFigures(pending, env, deadline);
        }).then(function () {
            wrapTables(contentEl);
        }).catch(function () {
            // Each step handles its own failures; this is the last resort.
            showSource(contentEl, content);
        }).then(function () {
            void contentEl.offsetHeight;   // lay out now, so the fonts that are needed start loading
            return waitForFonts(contentEl);
        }).then(function () {
            fitToColumn(contentEl);
            noteSmallText(pending);
            var result = { height: measure(), figures: report.map(function (r) { return { kind: r.kind, ok: r.ok, ms: r.ms, note: r.note }; }) };
            if (labels.length)
                result.links = pageRefRects(refs);
            return result;
        });
    }

    publish(render);
})();
