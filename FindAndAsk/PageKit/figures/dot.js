/*
 * ```dot (alias ```graphviz) fences: graphs, trees, automata, laid out by
 * Graphviz (viz.js, WebAssembly).
 *
 * The layout runs in a worker (figures/dot-worker.js) so that cancel()
 * can stop it. Where the worker cannot start (an older WebKit, or a scheme
 * that will not serve workers), it runs on the main thread instead, and the
 * report says so. Where WebAssembly is refused, the figure falls back.
 * Defaults (font, colours, line weights) come from the page; anything the
 * source sets itself wins. Graphviz's links and images go nowhere: the
 * sanitizer removes <a> and <image>.
 */
(function () {
    'use strict';

    var WORKER_URL = 'figures/dot-worker.js';
    var WORKER_START_MS = 5000;

    var worker = null;          // a started worker, or null
    var workerFailed = '';      // why the worker cannot be used, once known
    var workerReady = null;     // Promise for the current worker
    var pending = Object.create(null);
    var nextId = 0;
    var mainViz = null;

    function stopWorker(reason) {
        if (worker) {
            try { worker.terminate(); } catch (e) {}
        }
        worker = null;
        workerReady = null;
        Object.keys(pending).forEach(function (id) {
            pending[id].reject(new Error(reason));
            delete pending[id];
        });
    }

    function startWorker() {
        if (workerReady)
            return workerReady;
        workerReady = new Promise(function (resolve, reject) {
            var timer = window.setTimeout(function () {
                reject(new Error('worker did not start within ' + WORKER_START_MS / 1000 + ' s'));
            }, WORKER_START_MS);
            var w;
            try {
                w = new Worker(WORKER_URL);
            } catch (error) {
                window.clearTimeout(timer);
                reject(new Error('worker could not start: ' + String(error && error.message || error)));
                return;
            }
            worker = w;
            w.onerror = function (event) {
                window.clearTimeout(timer);
                var message = 'worker could not start' + (event && event.message ? ': ' + event.message : '');
                if (event && event.preventDefault)
                    event.preventDefault();
                stopWorker(message);
                reject(new Error(message));
            };
            w.onmessage = function (event) {
                var data = event.data || {};
                if (data.ready === true) {
                    window.clearTimeout(timer);
                    resolve(w);
                } else if (data.ready === false) {
                    window.clearTimeout(timer);
                    reject(Object.assign(new Error(String(data.error)), { fatal: /WebAssembly/.test(String(data.error)) }));
                } else if (data.id !== undefined && pending[data.id]) {
                    var job = pending[data.id];
                    delete pending[data.id];
                    if (data.ok)
                        job.resolve(String(data.svg));
                    else
                        job.reject(new Error(String(data.error)));
                }
            };
        });
        workerReady.catch(function () {
            stopWorker('worker stopped');
        });
        return workerReady;
    }

    // A worker with nothing to do is stopped soon after, so a typeset page
    // leaves nothing running; the next graph on the page starts a new one.
    var IDLE_MS = 1000;
    var idleTimer = null;

    function stopWhenIdle() {
        window.clearTimeout(idleTimer);
        idleTimer = window.setTimeout(function () {
            if (!Object.keys(pending).length)
                stopWorker('idle');
        }, IDLE_MS);
    }

    function renderInWorker(source, options) {
        window.clearTimeout(idleTimer);
        return startWorker().then(function (w) {
            return new Promise(function (resolve, reject) {
                var id = ++nextId;
                pending[id] = { resolve: resolve, reject: reject };
                w.postMessage({ id: id, source: source, options: options });
            });
        }).then(function (svg) {
            stopWhenIdle();
            return svg;
        }, function (error) {
            stopWhenIdle();
            throw error;
        });
    }

    function renderOnMainThread(source, options) {
        var Viz = window.Viz;
        if (!Viz || typeof Viz.instance !== 'function')
            return Promise.reject(new Error('viz.js did not load'));
        mainViz = mainViz || Viz.instance().catch(function (error) {
            throw new Error('WebAssembly refused: ' + String(error && error.message || error));
        });
        return mainViz.then(function (viz) {
            var result = viz.render(source, options);
            if (result.status === 'success')
                return result.output;
            var errors = (result.errors || []).filter(function (e) { return e.level !== 'warning'; }).map(function (e) { return String(e.message).trim(); });
            throw new Error('Graphviz: ' + (errors.join(' ') || 'could not lay out the graph'));
        });
    }

    function attr(value) {
        return String(value).replace(/"/g, "'").replace(/[<>&]/g, '');
    }

    function options(env) {
        var p = env.palette;
        return {
            format: 'svg',
            graphAttributes: { fontname: 'Helvetica', fontsize: 12, fontcolor: p.text, bgcolor: 'transparent', pad: 0.04,
                               nodesep: 0.28, ranksep: 0.36 },
            nodeAttributes: { fontname: 'Helvetica', fontsize: 11.5, fontcolor: p.text, shape: 'box', style: 'rounded,filled',
                              fillcolor: p.accentFill, color: p.accent, penwidth: 1, margin: '0.13,0.06', height: 0.32 },
            edgeAttributes: { fontname: 'Helvetica', fontsize: 10.5, fontcolor: p.text, color: p.line, penwidth: 0.9,
                              arrowsize: 0.65 }
        };
    }

    // Graphviz measures with its own Helvetica metrics; the page's font is
    // close to them, so labels are set in it (Courier becomes the page's mono).
    function restyle(svg, env) {
        return svg.replace(/font-family="([^"]*)"/g, function (match, family) {
            return 'font-family="' + attr(/courier|mono/i.test(family) ? env.monoFamily : env.fontFamily) + '"';
        });
    }

    // Edge labels are 10.5 px: a graph wider than this many columns would
    // shrink them below 7.5 px, so it is laid out the other way (left to
    // right <-> top to bottom) and that is kept when it is narrower.
    var MAX_WIDTH_COLUMNS = 10.5 / 7.5;
    var RANKDIR_LR = /\brankdir\s*=\s*"?(?:LR|RL)"?/i;
    var RANKDIR_LR_ALL = /\brankdir\s*=\s*"?(?:LR|RL)"?/gi;

    function naturalWidth(svg) {
        var m = /viewBox="\s*[-\d.e]+[\s,]+[-\d.e]+[\s,]+([\d.e]+)/i.exec(svg);
        return m ? parseFloat(m[1]) : NaN;
    }

    function render(source, env) {
        var text = String(source);
        var limit = env.columnWidth * MAX_WIDTH_COLUMNS;
        return renderAsWritten(text, env).then(function (out) {
            var width = naturalWidth(out.svg);
            if (!(width > limit))
                return out;
            // the other way: left-to-right becomes top-to-bottom, and a graph
            // with no direction (wide ranks) is tried left to right
            var other = RANKDIR_LR.test(text) ? text.replace(RANKDIR_LR_ALL, 'rankdir=TB') :
                        !/\brankdir\s*=/i.test(text) ? text.replace(/\{/, '{ rankdir=LR; ') : null;
            if (!other)
                return out;
            return renderAsWritten(other, env).then(function (tall) {
                return naturalWidth(tall.svg) < width ? tall : out;
            }, function () {
                return out;
            });
        });
    }

    function renderAsWritten(text, env) {
        var opts = options(env);
        var path;
        if (workerFailed)
            path = renderOnMainThread(text, opts).then(function (svg) { return { svg: restyle(svg, env), note: 'laid out on the main thread: ' + workerFailed }; });
        else
            path = renderInWorker(text, opts).then(function (svg) { return { svg: restyle(svg, env) }; }, function (error) {
                if (error && error.fatal)
                    throw error;
                if (/^worker /.test(String(error && error.message))) {
                    workerFailed = String(error.message);
                    return renderOnMainThread(text, opts).then(function (svg) {
                        return { svg: restyle(svg, env), note: 'laid out on the main thread: ' + workerFailed };
                    });
                }
                throw error;
            });
        return path;
    }

    window.SKPageKitFigures.define({
        kind: 'dot',
        aliases: ['graphviz'],
        scripts: ['vendor/viz/viz-global.js'],
        styles: [],
        budget: 8000,
        render: render,
        cancel: function () { stopWorker('timed out: the Graphviz worker was stopped'); }
    });
})();
