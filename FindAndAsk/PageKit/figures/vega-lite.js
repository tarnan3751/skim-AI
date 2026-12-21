/*
 * ```vega-lite (alias ```vegalite) fences: charts and function plots, as a
 * Vega-Lite JSON spec with its data inline.
 *
 * Vega compiles expressions with new Function, which the page's policy
 * forbids, so it runs with the AST interpreter (vega-interpreter) instead.
 * Its loader refuses everything: data must be "values" or a "sequence",
 * never a URL, and there are no image marks or links. The chart is rendered
 * headless to an SVG string. Fonts, colours and line weights come from the
 * page; a spec may set everything else.
 */
(function () {
    'use strict';

    var MAX_SEQUENCE = 20000;   // rows a "sequence" generator may make
    var MAX_BINS = 400;
    var MAX_DEPTH = 40;

    function refuse() {
        return Promise.reject(new Error('Vega-Lite: data and images must be inline; nothing is loaded'));
    }
    var LOADER = { load: refuse, sanitize: refuse, http: refuse, file: refuse };

    function fail(message) {
        throw new Error('Vega-Lite: ' + message);
    }

    // Walks the spec and refuses what could load something, run away, or
    // break the one look.
    function check(node, depth) {
        if (depth > MAX_DEPTH)
            fail('the spec is nested too deeply');
        if (Array.isArray(node)) {
            node.forEach(function (child) { check(child, depth + 1); });
            return;
        }
        if (!node || typeof node !== 'object')
            return;
        Object.keys(node).forEach(function (name) {
            var value = node[name];
            if (name === 'url' || name === 'loader')
                fail('data must be inline ("values" or "sequence"), not loaded from a URL');
            if (name === 'href')
                fail('links are not supported');
            if (name === 'mark' && (value === 'image' || (value && value.type === 'image')))
                fail('image marks are not supported');
            if (name === 'sequence' && value && typeof value === 'object') {
                var start = Number(value.start), stop = Number(value.stop), step = Number(value.step === undefined ? 1 : value.step);
                if (!isFinite(start) || !isFinite(stop) || !isFinite(step) || step === 0 || Math.abs((stop - start) / step) > MAX_SEQUENCE)
                    fail('a sequence may make at most ' + MAX_SEQUENCE + ' rows');
            }
            if (name === 'maxbins' && typeof value === 'number' && value > MAX_BINS)
                fail('at most ' + MAX_BINS + ' bins');
            check(value, depth + 1);
        });
    }

    // The spec's own config may not change the type or the colours of text.
    function dropFonts(config) {
        if (!config || typeof config !== 'object')
            return;
        Object.keys(config).forEach(function (name) {
            if (/^font$|Font$|^background$/.test(name))
                delete config[name];
            else if (config[name] && typeof config[name] === 'object')
                dropFonts(config[name]);
        });
    }

    function pageConfig(env) {
        var p = env.palette;
        var font = env.fontFamily;
        var series = p.series.length ? p.series.slice() : [p.accent];
        var label = { labelFont: font, labelFontSize: 10, labelColor: '#3a3a3a', titleFont: font, titleFontSize: 10.5,
                      titleFontWeight: 600, titleColor: p.text };
        return {
            background: '#ffffff',
            font: font,
            padding: 4,
            autosize: { type: 'pad' },
            view: { continuousWidth: 380, continuousHeight: 220, discreteWidth: { step: 22 }, discreteHeight: { step: 20 }, stroke: null },
            axis: Object.assign({ domainColor: '#8a8a8a', domainWidth: 0.8, tickColor: '#8a8a8a', tickWidth: 0.8, tickSize: 4,
                                  gridColor: '#e7e7e5', gridWidth: 0.6, labelPadding: 3, titlePadding: 7, labelOverlap: true, labelSeparation: 6 }, label),
            legend: Object.assign({ symbolSize: 70, symbolStrokeWidth: 1.6, rowPadding: 3, titlePadding: 5 }, label),
            header: { labelFont: font, labelFontSize: 10.5, labelColor: p.text, titleFont: font, titleFontSize: 11, titleColor: p.text },
            title: { font: font, fontSize: 12, fontWeight: 650, color: p.text, anchor: 'start', offset: 8,
                     subtitleFont: font, subtitleFontSize: 10.5, subtitleColor: p.muted },
            range: { category: series },
            mark: { color: series[0] },
            line: { strokeWidth: 1.7 },
            trail: { color: series[0] },
            point: { size: 34, filled: true },
            circle: { size: 34 },
            square: { size: 34 },
            bar: { color: series[0], binSpacing: 1, discreteBandSize: { band: 0.78 } },
            area: { color: series[0], opacity: 0.85 },
            rule: { color: '#555555', strokeWidth: 1 },
            text: { font: font, fontSize: 10.5, color: p.text },
            tick: { color: series[0] }
        };
    }

    function render(source, env) {
        var vega = window.vega, vegaLite = window.vegaLite, interpreter = window.vegaExpressionInterpreter;
        if (!vega || !vegaLite || typeof interpreter !== 'object')
            return Promise.reject(new Error('Vega-Lite did not load'));
        var spec;
        try {
            spec = JSON.parse(String(source));
        } catch (error) {
            return Promise.reject(new Error('Vega-Lite: the spec is not valid JSON (' + String(error && error.message) + ')'));
        }
        if (!spec || typeof spec !== 'object' || Array.isArray(spec))
            return Promise.reject(new Error('Vega-Lite: the spec must be a JSON object'));
        var view = null;
        return Promise.resolve().then(function () {
            check(spec, 0);
            delete spec.$schema;
            dropFonts(spec.config);
            if (spec.width === 'container')
                spec.width = Math.round(env.columnWidth * 0.8);
            var compiled;
            try {
                compiled = vegaLite.compile(spec, { config: pageConfig(env) }).spec;
            } catch (error) {
                fail(String(error && error.message || error));
            }
            var runtime = vega.parse(compiled, null, { ast: true });
            view = new vega.View(runtime, { expr: interpreter, renderer: 'none', loader: LOADER, logLevel: vega.None || 0, hover: false });
            return view.runAsync();
        }).then(function () {
            return view.toSVG();
        }).then(function (svg) {
            view.finalize();
            return { svg: svg };
        }, function (error) {
            if (view)
                view.finalize();
            var message = String(error && error.message || error);
            throw new Error(/^Vega-Lite:/.test(message) ? message : 'Vega: ' + message);
        });
    }

    window.SKPageKitFigures.define({
        kind: 'vega-lite',
        aliases: ['vegalite'],
        scripts: ['vendor/vega/vega.min.js', 'vendor/vega/vega-lite.min.js', 'vendor/vega/vega-interpreter.js'],
        styles: [],
        budget: 8000,
        render: render
    });
})();
