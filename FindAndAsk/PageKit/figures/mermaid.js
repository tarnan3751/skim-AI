/*
 * ```mermaid fences: flowcharts, sequence, state, class and ER diagrams,
 * timelines, mind maps, pie charts and the rest of Mermaid's diagrams.
 *
 * Mermaid lays text out in the live DOM (in a hidden stage) and returns an
 * SVG string, which page.js sanitizes. Configuration: securityLevel strict,
 * no HTML labels (they would be <foreignObject>, which the sanitizer drops),
 * the base theme coloured from page.css, no interaction, no directives or
 * front-matter configuration from the content (only a title), and no
 * links, images or icons at all.
 */
(function () {
    'use strict';

    var SCRIPTS = ['vendor/mermaid/mermaid.min.js'];
    var MAX_TEXT = 20000;
    var MAX_EDGES = 300;
    var configured = false;
    var counter = 0;
    var mermaidLib = null;

    // Every top-level key, so nothing in a diagram can change the configuration.
    var SECURE = ['secure', 'securityLevel', 'startOnLoad', 'maxTextSize', 'maxEdges', 'suppressErrorRendering', 'theme',
        'themeVariables', 'themeCSS', 'fontFamily', 'altFontFamily', 'fontSize', 'htmlLabels', 'look', 'handDrawnSeed',
        'layout', 'elk', 'darkMode', 'logLevel', 'arrowMarkerAbsolute', 'deterministicIds', 'deterministicIDSeed',
        'dompurifyConfig', 'legacyMathML', 'forceLegacyMathML', 'markdownAutoWrap', 'wrap', 'flowchart', 'sequence',
        'gantt', 'journey', 'timeline', 'class', 'state', 'er', 'pie', 'quadrantChart', 'xyChart', 'requirement',
        'architecture', 'mindmap', 'kanban', 'gitGraph', 'sankey', 'packet', 'block', 'radar', 'treeView', 'venn',
        'ishikawa', 'swimlane', 'agentflow', 'eventmodeling', 'usecase', 'cynefin', 'railroad', 'lineHops', 'icons',
        'iconPacks', 'fontawesome'];

    var DIAGRAM_KEYS = ['flowchart', 'sequence', 'gantt', 'journey', 'timeline', 'class', 'state', 'er', 'pie',
        'quadrantChart', 'xyChart', 'requirement', 'architecture', 'mindmap', 'kanban', 'gitGraph', 'sankey', 'packet',
        'block', 'radar', 'treeView', 'venn', 'ishikawa'];

    function configure(env) {
        var p = env.palette;
        var font = env.fontFamily;
        var series = p.series.length ? p.series : ['#1f4e8c'];
        var vars = {
            fontFamily: font,
            fontSize: '11.5px',
            background: '#ffffff',
            primaryColor: p.accentFill,
            primaryBorderColor: p.accent,
            primaryTextColor: p.text,
            secondaryColor: '#f7efe7',
            secondaryBorderColor: series[1] || p.accent,
            secondaryTextColor: p.text,
            tertiaryColor: '#f7f7f6',
            tertiaryBorderColor: p.rule,
            tertiaryTextColor: p.text,
            mainBkg: p.accentFill,
            nodeBorder: p.accent,
            nodeTextColor: p.text,
            textColor: p.text,
            titleColor: p.text,
            lineColor: p.line,
            defaultLinkColor: p.line,
            edgeLabelBackground: '#ffffff',
            clusterBkg: '#fafaf9',
            clusterBorder: p.rule,
            noteBkgColor: '#fbf6e4',
            noteBorderColor: '#d8c88a',
            noteTextColor: p.text,
            actorBkg: p.accentFill,
            actorBorder: p.accent,
            actorTextColor: p.text,
            actorLineColor: '#9a9a9a',
            signalColor: p.line,
            signalTextColor: p.text,
            labelBoxBkgColor: p.accentFill,
            labelBoxBorderColor: p.accent,
            labelTextColor: p.text,
            loopTextColor: p.text,
            activationBkgColor: '#e4ebf4',
            activationBorderColor: p.accent,
            sequenceNumberColor: '#ffffff',
            stateBkg: p.accentFill,
            stateBorder: p.accent,
            altBackground: '#f5f5f4',
            compositeBackground: '#fafaf9',
            compositeTitleBackground: '#fafaf9',
            transitionColor: p.line,
            specialStateColor: p.line,
            innerEndBackground: p.line,
            classText: p.text,
            attributeBackgroundColorOdd: '#ffffff',
            attributeBackgroundColorEven: '#f7f7f6',
            pieStrokeColor: '#ffffff',
            pieStrokeWidth: '1px',
            pieOuterStrokeColor: '#ffffff',
            pieOuterStrokeWidth: '0px',
            pieTitleTextSize: '12.5px',
            pieTitleTextColor: p.text,
            pieSectionTextSize: '10.5px',
            pieSectionTextColor: '#ffffff',
            pieLegendTextSize: '11px',
            pieLegendTextColor: p.text,
            pieOpacity: '1',
            sectionBkgColor: p.accentFill,
            altSectionBkgColor: '#ffffff',
            sectionBkgColor2: '#f7efe7',
            taskBkgColor: series[0],
            taskBorderColor: series[0],
            taskTextColor: '#ffffff',
            taskTextOutsideColor: p.text,
            taskTextLightColor: '#ffffff',
            activeTaskBkgColor: series[1] || series[0],
            activeTaskBorderColor: series[1] || series[0],
            doneTaskBkgColor: '#c9c9c9',
            doneTaskBorderColor: '#9a9a9a',
            critBkgColor: '#a4001d',
            critBorderColor: '#a4001d',
            gridColor: p.rule,
            todayLineColor: series[1] || p.accent,
            quadrant1Fill: '#eef3f9',
            quadrant2Fill: '#f3f7f4',
            quadrant3Fill: '#f7f7f6',
            quadrant4Fill: '#f9f1ea',
            quadrantPointFill: series[0],
            quadrantTitleFill: p.text,
            quadrantXAxisTextFill: p.text,
            quadrantYAxisTextFill: p.text,
            quadrantInternalBorderStrokeFill: p.rule,
            quadrantExternalBorderStrokeFill: p.rule,
            relationColor: p.line,
            relationLabelColor: p.text,
            relationLabelBackground: '#ffffff',
            requirementBackground: p.accentFill,
            requirementBorderColor: p.accent,
            requirementTextColor: p.text
        };
        series.forEach(function (c, i) {
            vars['pie' + (i + 1)] = c;
            vars['git' + i] = c;
        });
        // Timelines, mind maps and journeys colour their sections from cScale:
        // light tints keep the black text readable.
        var tints = ['#e3ebf5', '#f6e6da', '#e1eee6', '#efe1ea', '#f3ecd5', '#ebebea'];
        for (var i = 0; i < 12; i++) {
            vars['cScale' + i] = tints[i % tints.length];
            vars['cScaleLabel' + i] = p.text;
            vars['cScalePeer' + i] = p.rule;
            vars['cScaleInv' + i] = p.text;
        }
        var config = {
            startOnLoad: false,
            securityLevel: 'strict',
            secure: SECURE,
            theme: 'base',
            themeVariables: vars,
            // Ours, not the content's (themeCSS is in SECURE): edge labels sit on solid paper.
            themeCSS: '.edgeLabel rect, .labelBkg { opacity: 1 !important; fill: #ffffff !important; }',
            look: 'classic',
            // dagre, which honours rankSpacing/nodeSpacing (Mermaid 12's default, ELK, ignores them)
            layout: 'dagre',
            fontFamily: font,
            altFontFamily: font,
            fontSize: 11.5,
            htmlLabels: false,
            markdownAutoWrap: false,
            maxTextSize: MAX_TEXT,
            maxEdges: MAX_EDGES,
            deterministicIds: true,
            suppressErrorRendering: true,
            logLevel: 5,
            arrowMarkerAbsolute: false,
            darkMode: false
        };
        DIAGRAM_KEYS.forEach(function (key) {
            config[key] = { useMaxWidth: false };
        });
        config.flowchart = { useMaxWidth: false, htmlLabels: false, curve: 'basis', nodeSpacing: 24, rankSpacing: 26,
                             padding: 8, diagramPadding: 4, minNodeWidth: 50, wrappingWidth: 180, look: 'classic' };
        config.class.htmlLabels = false;
        config.state.htmlLabels = false;
        config.state.minNodeWidth = 40;
        config.sequence = { useMaxWidth: false, mirrorActors: false, showSequenceNumbers: false, diagramMarginX: 8,
                            diagramMarginY: 6, actorMargin: 50, width: 120, height: 34, boxMargin: 8, boxTextMargin: 4,
                            noteMargin: 8, messageMargin: 30, messageAlign: 'center', bottomMarginAdj: 1,
                            actorFontSize: 11.5, actorFontFamily: font, actorFontWeight: 500,
                            noteFontSize: 10.5, noteFontFamily: font, messageFontSize: 11, messageFontFamily: font,
                            wrap: false };
        config.gantt.useWidth = env.columnWidth;
        config.gantt.axisFormat = '%b %-d';
        config.gantt.fontSize = 11;
        config.gantt.sectionFontSize = 11;
        config.gantt.barHeight = 18;
        config.gantt.barGap = 5;
        config.gantt.topPadding = 40;
        config.gantt.leftPadding = 80;
        config.er.fontSize = 11;
        config.pie.textPosition = 0.68;
        config.timeline = { useMaxWidth: false, disableMulticolor: false, leftMargin: 10, width: 110, padding: 8,
                            diagramMarginX: 8, diagramMarginY: 8 };
        config.xyChart.plotColorPalette = series.join(', ');
        config.xyChart.width = Math.min(480, env.columnWidth);
        config.xyChart.height = 300;
        config.mindmap.padding = 10;
        mermaidLib.initialize(config);
        configured = true;
    }

    var FORBIDDEN = /:\/\/|\bdata:|url\s*\(|javascript:|<\/?(?:img|image|iframe|object|embed|link|style|script|foreignobject|svg|a|base|meta|form|input)\b|@\{[^}]*\b(?:img|icon|image)\s*:/i;

    // The diagram as Mermaid gets it: no configuration but a title, no
    // interaction, nothing that refers to anything outside the page.
    function prepare(source) {
        var text = String(source).replace(/\r\n?/g, '\n');
        if (FORBIDDEN.test(text))
            throw new Error('links, images and icons are not supported in a Mermaid diagram');
        text = text.replace(/%%\{[\s\S]*?\}%%/g, '');
        var fm = /^\s*---[ \t]*\n([\s\S]*?)\n---[ \t]*(?:\n|$)/.exec(text);
        if (fm) {
            var title = /^title:[ \t]*([^\n{}\[\]:]{1,160})$/m.exec(fm[1]);
            text = (title ? '---\ntitle: ' + title[1].trim() + '\n---\n' : '') + text.slice(fm[0].length);
        }
        text = text.replace(/^[ \t]*(?:click|href|callback|link|links|properties)\b[^\n]*$/gim, '');
        text = text.replace(/::icon\([^)\n]*\)/g, '');
        if (!text.trim())
            throw new Error('the diagram is empty');
        return text;
    }

    function cleanUp(id, stage) {
        ['d' + id, id, 'i' + id].forEach(function (elementId) {
            var el = document.getElementById(elementId);
            if (el && el.parentNode)
                el.parentNode.removeChild(el);
        });
        if (stage && stage.parentNode)
            stage.parentNode.removeChild(stage);
    }

    function viewBoxWidth(svg) {
        var m = /viewBox="\s*[-\d.e]+[\s,]+[-\d.e]+[\s,]+([\d.e]+)/i.exec(svg);
        return m ? parseFloat(m[1]) : NaN;
    }

    function renderOnce(text, env) {
        counter += 1;
        var id = 'skp-mermaid-' + counter;
        var stage = document.createElement('div');
        stage.className = 'skp-stage';
        // Diagrams that size themselves to their container (Gantt) get the column.
        stage.style.width = env.columnWidth + 'px';
        document.body.appendChild(stage);
        return Promise.resolve().then(function () {
            return mermaidLib.render(id, text, stage);
        }).then(function (result) {
            cleanUp(id, stage);
            if (!result || typeof result.svg !== 'string')
                throw new Error('Mermaid returned no SVG');
            return result.svg;
        }, function (error) {
            cleanUp(id, stage);
            var message = String(error && (error.message || error.str) || error || 'Mermaid error');
            throw new Error('Mermaid: ' + message.split('\n').slice(0, 3).join(' '));
        });
    }

    var LEFT_RIGHT = /^((?:---[\s\S]*?---\s*)?\s*(?:flowchart|graph)[ \t]+)(LR|RL)\b/;

    function render(source, env) {
        mermaidLib = mermaidLib || window.mermaid;
        if (!mermaidLib || typeof mermaidLib.render !== 'function')
            return Promise.reject(new Error('Mermaid did not load'));
        if (!configured)
            configure(env);
        var text = prepare(source);
        return renderOnce(text, env).then(function (svg) {
            // A left-to-right flowchart much wider than the column would be
            // shrunk until its labels cannot be read: try it top to bottom.
            var width = viewBoxWidth(svg);
            if (!(width > env.columnWidth * 1.3) || !LEFT_RIGHT.test(text))
                return { svg: svg };
            return renderOnce(text.replace(LEFT_RIGHT, '$1TB'), env).then(function (tall) {
                return { svg: viewBoxWidth(tall) < width ? tall : svg };
            }, function () {
                return { svg: svg };
            });
        });
    }

    window.SKPageKitFigures.define({
        kind: 'mermaid',
        aliases: [],
        scripts: SCRIPTS,
        styles: [],
        budget: 8000,
        render: render
    });
})();
