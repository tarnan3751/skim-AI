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

    // Category (band) axis labels: Vega cuts a long one with an ellipsis at a
    // fixed length, whatever room the band has. Here each label is measured
    // in the page's font and, if it does not fit the room its band has, it is
    // wrapped onto up to three lines (a labelExpr of string literals only).
    var LABEL_FONT_PX = 10;
    var MAX_LABEL_LINES = 3;
    var measureCanvas = null;

    function textWidth(text, env) {
        if (!measureCanvas)
            measureCanvas = document.createElement('canvas').getContext('2d');
        measureCanvas.font = LABEL_FONT_PX + 'px ' + env.fontFamily;
        return measureCanvas.measureText(text).width;
    }

    function wrapLabel(text, room, env) {
        var words = String(text).split(/\s+/).filter(Boolean), lines = [], line = '';
        words.forEach(function (word) {
            var next = line ? line + ' ' + word : word;
            if (!line || textWidth(next, env) <= room)
                line = next;
            else {
                lines.push(line);
                line = word;
            }
        });
        if (line)
            lines.push(line);
        if (lines.length > MAX_LABEL_LINES) {
            lines = lines.slice(0, MAX_LABEL_LINES);
            lines[MAX_LABEL_LINES - 1] += '\u2026';
        }
        return lines;
    }

    // A discrete axis is sized by a step per category, so two categories
    // make a sliver of a chart. When the spec says nothing about the size,
    // bands are sized to the category count instead: a chart-like plot for
    // two or three categories, never past the column for twenty.
    var BAND = { x: { total: 380, min: 22, max: 80, least: 160, most: 420, size: 'width' },
                 y: { total: 220, min: 20, max: 40, least: 110, most: 440, size: 'height' } };

    function categoryCount(spec, field) {
        var values = spec.data && Array.isArray(spec.data.values) ? spec.data.values : null;
        if (!values || typeof field !== 'string' || /[.\[\\]/.test(field))
            return 0;
        var seen = [];
        values.forEach(function (row) {
            var v = row && typeof row === 'object' ? row[field] : undefined;
            if (v !== undefined && v !== null && seen.indexOf(String(v)) < 0)
                seen.push(String(v));
        });
        return seen.length;
    }

    function bandSizes(spec) {
        if (!spec.encoding || (spec.config && spec.config.view))
            return;
        ['x', 'y'].forEach(function (channel) {
            var enc = spec.encoding[channel], band = BAND[channel];
            if (!enc || (enc.type !== 'nominal' && enc.type !== 'ordinal') || spec[band.size] !== undefined)
                return;
            var n = categoryCount(spec, enc.field);
            if (!n)
                return;
            // side by side facets share the width: up to three to a row
            var across = 1;
            var facet = spec.encoding.column || (channel === 'x' && spec.encoding.facet);
            if (channel === 'x' && facet && typeof facet.field === 'string')
                across = Math.max(1, Math.min(categoryCount(spec, facet.field), spec.columns || 3, 3));
            var total = band.total / across, most = band.most / across;
            var step = Math.max(band.min, Math.min(band.max, total / n));
            var size = Math.max(Math.min(band.least, most), Math.min(most, n * step));
            spec[band.size] = Math.round(size);
        });
    }

    function bandLabels(spec, env) {
        var values = spec.data && Array.isArray(spec.data.values) ? spec.data.values : null;
        if (!values || !spec.encoding)
            return;
        ['x', 'y'].forEach(function (channel) {
            var enc = spec.encoding[channel];
            if (!enc || typeof enc.field !== 'string' || /[.\[\\]/.test(enc.field) || (enc.type !== 'nominal' && enc.type !== 'ordinal') || enc.axis === null)
                return;
            var axis = enc.axis && typeof enc.axis === 'object' ? enc.axis : {};
            if (axis.labelExpr !== undefined || axis.labelLimit !== undefined)
                return;
            var labels = [];
            values.forEach(function (row) {
                var v = row && typeof row === 'object' ? row[enc.field] : undefined;
                if (v !== undefined && v !== null && labels.indexOf(String(v)) < 0)
                    labels.push(String(v));
            });
            if (!labels.length || labels.length > 40)
                return;
            var widest = Math.max.apply(null, labels.map(function (l) { return textWidth(l, env); }));
            var room;
            if (channel === 'x') {
                var size = spec.width;
                var band = typeof size === 'number' ? size / labels.length : size && typeof size.step === 'number' ? size.step : 22;
                if (band >= 56 || widest <= band - 4) {
                    room = band - 6;            // across, wrapped under its bar if need be
                    if (axis.labelAngle === undefined)
                        axis.labelAngle = 0;
                } else {
                    room = 180;                 // turned, as Vega-Lite does when bands are narrow
                }
            } else {
                room = 170;
            }
            axis.labelLimit = Math.ceil(room) + 2;
            if (widest > room) {
                var expr = 'datum.label';
                labels.forEach(function (label) {
                    var lines = wrapLabel(label, room, env);
                    if (lines.length > 1 || lines[0] !== label)
                        expr = 'datum.label === ' + JSON.stringify(label) + ' ? [' + lines.map(function (l) { return JSON.stringify(l); }).join(', ') + '] : ' + expr;
                });
                axis.labelExpr = expr;
                axis.labelLineHeight = 12;
            }
            enc.axis = axis;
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

    // Text is 10 px: a chart wider than this many columns would shrink it
    // below 7.5 px. A row of "column" facets is then wrapped into rows of as
    // many facets as fit (Vega-Lite's "facet" with "columns").
    var MAX_WIDTH_COLUMNS = 10 / 7.5;

    function svgWidth(svg) {
        var m = /viewBox="\s*[-\d.e]+[\s,]+[-\d.e]+[\s,]+([\d.e]+)/i.exec(svg) || /\swidth="([\d.]+)"/.exec(svg);
        return m ? parseFloat(m[1]) : NaN;
    }

    function wrapFacets(spec, svg, env) {
        var width = svgWidth(svg);
        var limit = env.columnWidth * MAX_WIDTH_COLUMNS;
        var column = spec.encoding && spec.encoding.column;
        var values = spec.data && Array.isArray(spec.data.values) ? spec.data.values : null;
        if (!(width > limit) || !column || typeof column.field !== 'string' || spec.encoding.facet || !values)
            return { svg: svg };
        var groups = [];
        values.forEach(function (row) {
            var v = row && typeof row === 'object' ? String(row[column.field]) : undefined;
            if (v !== undefined && groups.indexOf(v) < 0)
                groups.push(v);
        });
        // each facet carries its own axes, so aim a little narrower than the limit
        var perRow = Math.max(1, Math.floor(0.85 * groups.length * limit / width));
        if (perRow >= groups.length)
            return { svg: svg };
        var wrapped = JSON.parse(JSON.stringify(spec));
        wrapped.encoding.facet = wrapped.encoding.column;
        delete wrapped.encoding.column;
        wrapped.columns = perRow;
        var vega = window.vega, view;
        return Promise.resolve().then(function () {
            var compiled = window.vegaLite.compile(wrapped, { config: pageConfig(env) }).spec;
            view = new vega.View(vega.parse(compiled, null, { ast: true }), { expr: window.vegaExpressionInterpreter, renderer: 'none', loader: LOADER, logLevel: 0, hover: false });
            return view.runAsync();
        }).then(function () {
            return view.toSVG();
        }).then(function (rows) {
            view.finalize();
            return { svg: svgWidth(rows) < width ? rows : svg };
        }, function () {
            if (view)
                view.finalize();
            return { svg: svg };
        });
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
            bandSizes(spec);
            bandLabels(spec, env);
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
            return wrapFacets(spec, svg, env);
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
