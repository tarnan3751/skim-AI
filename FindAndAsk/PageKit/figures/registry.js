/*
 * PageKit figure registry: the one global that figure modules use.
 *
 * A fence such as ```mermaid names a kind. page.js asks kindFor(language)
 * which kind (if any) a fence language belongs to, loads figures/<kind>.js
 * the first time the page needs it, and that file calls define() once:
 *
 *   SKPageKitFigures.define({
 *       kind: 'tikz',                 // the fence language, lower case
 *       aliases: [],                  // other fence languages (must be in ALIASES below)
 *       scripts: ['vendor/tikzjax/tikzjax.js'],   // loaded once, in order, on first use; may be []
 *       styles: ['vendor/tikzjax/fonts.css'],     // likewise
 *       budget: 15000,                // ms of wall clock for one figure
 *       // source: the fence's text. env: { columnWidth, fontFamily, fontSize, palette, ... }.
 *       // Resolves to { svg: '<svg ...>...</svg>' } or { html: '...' }; rejects with an
 *       // Error whose message is safe to log (never shown to the reader as HTML).
 *       render: function (source, env) { return Promise; },
 *       cancel: function () {}        // optional: stop work in progress (terminate a worker)
 *   });
 *
 * page.js decides when to load a module, enforces the budget, sanitizes what
 * render resolves to, places it and records the outcome. A module never
 * touches the page's DOM outside what its library needs for measuring.
 *
 * The table of kinds is fixed here, not taken from the modules: a module is
 * only loaded because its kind is in this table, so the table must be known
 * before any module is.
 */
(function () {
    'use strict';

    // kind -> true. The module file is figures/<kind>.js.
    var KINDS = Object.freeze({
        'mermaid': true,
        'dot': true,
        'vega-lite': true,
        'pseudocode': true,
        'tikz': true
    });

    // other fence languages -> kind
    var ALIASES = Object.freeze({
        'graphviz': 'dot',
        'vegalite': 'vega-lite',
        'algorithm': 'pseudocode'
    });

    var DEFAULT_BUDGET = 8000;
    var MAX_BUDGET = 30000;
    // A bundle path: plain names, no "." or ".." component, a .js or .css file.
    var ASSET_PATH = /^(?:vendor|figures)(?:\/[A-Za-z0-9_-][A-Za-z0-9_.-]*[A-Za-z0-9_-])+\.(?:js|css)$/;

    var defined = Object.create(null);
    var problems = [];

    function own(object, key) {
        return Object.prototype.hasOwnProperty.call(object, key);
    }

    function kindFor(language) {
        var lang = String(language || '').trim().toLowerCase();
        if (own(KINDS, lang))
            return lang;
        if (own(ALIASES, lang))
            return ALIASES[lang];
        return null;
    }

    function assetList(list, extension, kind) {
        if (list === undefined || list === null)
            return [];
        if (!Array.isArray(list))
            throw new Error(kind + ': scripts and styles must be arrays');
        return list.map(function (path) {
            path = String(path);
            if (!ASSET_PATH.test(path) || /\/\.|\.\.|\.\//.test(path) || path.slice(-extension.length - 1) !== '.' + extension)
                throw new Error(kind + ': not a bundle path: ' + path);
            return path;
        });
    }

    function define(spec) {
        try {
            if (!spec || typeof spec !== 'object')
                throw new Error('define needs an object');
            var kind = String(spec.kind || '');
            if (!own(KINDS, kind))
                throw new Error('unknown figure kind: ' + kind);
            if (own(defined, kind))
                throw new Error(kind + ' is already defined');
            // Only figures/<kind>.js may define <kind>.
            var script = document.currentScript;
            var src = script && script.src ? String(script.src) : '';
            if (!/\/figures\/[a-z-]+\.js$/.test(src) || src.slice(src.lastIndexOf('/') + 1) !== kind + '.js')
                throw new Error(kind + ' must be defined by figures/' + kind + '.js');
            if (typeof spec.render !== 'function')
                throw new Error(kind + ': render must be a function');
            if (spec.cancel !== undefined && typeof spec.cancel !== 'function')
                throw new Error(kind + ': cancel must be a function');
            var aliases = Array.isArray(spec.aliases) ? spec.aliases.map(function (a) { return String(a).toLowerCase(); }) : [];
            aliases.forEach(function (alias) {
                if (ALIASES[alias] !== kind)
                    problems.push(kind + ': alias "' + alias + '" is not in the registry table and is ignored');
            });
            var budget = Number(spec.budget);
            if (!(budget > 0))
                budget = DEFAULT_BUDGET;
            var entry = Object.freeze({
                kind: kind,
                aliases: Object.freeze(aliases.filter(function (alias) { return ALIASES[alias] === kind; })),
                scripts: Object.freeze(assetList(spec.scripts, 'js', kind)),
                styles: Object.freeze(assetList(spec.styles, 'css', kind)),
                budget: Math.min(MAX_BUDGET, Math.round(budget)),
                render: spec.render,
                cancel: typeof spec.cancel === 'function' ? spec.cancel : function () {}
            });
            defined[kind] = entry;
            return true;
        } catch (e) {
            problems.push(String(e && e.message || e));
            return false;
        }
    }

    function get(kind) {
        return own(defined, kind) ? defined[kind] : null;
    }

    Object.defineProperty(window, 'SKPageKitFigures', {
        value: Object.freeze({
            define: define,
            kindFor: kindFor,
            get: get,
            moduleURL: function (kind) { return own(KINDS, kind) ? 'figures/' + kind + '.js' : null; },
            kinds: function () { return Object.keys(KINDS).concat(Object.keys(ALIASES)); },
            problems: function () { return problems.slice(); },
            DEFAULT_BUDGET: DEFAULT_BUDGET,
            MAX_BUDGET: MAX_BUDGET
        }),
        writable: false,
        configurable: false,
        enumerable: false
    });
})();
