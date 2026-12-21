/*
 * ```pseudocode (alias ```algorithm) fences: textbook algorithms in the
 * LaTeX algorithmic syntax (\begin{algorithmic} ... \end{algorithmic},
 * optionally inside \begin{algorithm} with a \caption), typeset by
 * pseudocode.js with the page's KaTeX for the math.
 *
 * The result is HTML, which page.js sanitizes (classes kept, style
 * attributes checked and re-applied through the CSSOM, MathML dropped).
 * Its look is figures/pseudocode.css, in the page's type and rules.
 */
(function () {
    'use strict';

    var captions = 0;

    function render(source) {
        var pseudocode = window.pseudocode;
        if (!pseudocode || typeof pseudocode.renderToString !== 'function' || !window.katex)
            return Promise.reject(new Error('pseudocode.js did not load'));
        var text = String(source).trim();
        if (!/\\begin\{algorithmic\}/.test(text))
            text = '\\begin{algorithmic}\n' + text + '\n\\end{algorithmic}';
        if (/\\caption\s*\{/.test(text) && !/\\begin\{algorithm\}/.test(text))
            text = '\\begin{algorithm}\n' + text + '\n\\end{algorithm}';
        var html;
        try {
            html = pseudocode.renderToString(text, {
                indentSize: '1.3em',
                commentDelimiter: '\u2003\u25B7 ',
                lineNumber: true,
                lineNumberPunc: '',
                noEnd: false,
                scopeLines: false,
                captionCount: captions,
                titlePrefix: 'Algorithm'
            });
        } catch (error) {
            return Promise.reject(new Error('pseudocode: ' + String(error && error.message || error).split('\n')[0]));
        }
        captions += (text.match(/\\caption\s*\{/g) || []).length;
        return Promise.resolve({ html: html });
    }

    window.SKPageKitFigures.define({
        kind: 'pseudocode',
        aliases: ['algorithm'],
        scripts: ['vendor/pseudocode/pseudocode.min.js'],
        styles: ['figures/pseudocode.css'],
        budget: 4000,
        render: render
    });
})();
