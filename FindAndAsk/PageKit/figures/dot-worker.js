/*
 * Graphviz in a dedicated worker, so figures/dot.js can stop a layout that
 * runs too long by terminating it. The worker gets the page's policy from
 * its own response; it loads viz.js from the bundle and nothing else.
 *
 * In:  {id, source, options}      Out: {ready: true} | {ready: false, error}
 *                                      {id, ok: true, svg} | {id, ok: false, error}
 */
'use strict';

var vizPromise = null;
try {
    importScripts('../vendor/viz/viz-global.js');
    vizPromise = self.Viz.instance();
    vizPromise.then(function () {
        self.postMessage({ ready: true });
    }, function (error) {
        self.postMessage({ ready: false, error: 'WebAssembly refused: ' + String(error && error.message || error) });
    });
} catch (error) {
    self.postMessage({ ready: false, error: 'viz.js did not load in the worker: ' + String(error && error.message || error) });
}

self.onmessage = function (event) {
    var message = event.data || {};
    if (!vizPromise) {
        self.postMessage({ id: message.id, ok: false, error: 'viz.js is not available in the worker' });
        return;
    }
    vizPromise.then(function (viz) {
        var result = viz.render(String(message.source), message.options || {});
        if (result.status === 'success' && typeof result.output === 'string') {
            self.postMessage({ id: message.id, ok: true, svg: result.output });
        } else {
            var errors = (result.errors || []).filter(function (e) { return e.level !== 'warning'; })
                .map(function (e) { return String(e.message).trim(); });
            self.postMessage({ id: message.id, ok: false, error: 'Graphviz: ' + (errors.join(' ') || 'could not lay out the graph') });
        }
    }, function (error) {
        self.postMessage({ id: message.id, ok: false, error: 'WebAssembly refused: ' + String(error && error.message || error) });
    });
};
