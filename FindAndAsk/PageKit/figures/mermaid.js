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
            themeCSS: '.edgeLabel rect, .labelBkg { opacity: 1 !important; fill: #ffffff !important; } ' +
                      // a timeline's title is drawn at 4ex, larger than the page's own title: a heading's size instead
                      '& > text[font-size="4ex"] { font-size: 13px !important; font-weight: 650 !important; }',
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
        // 32 bits a row is twice the column; 16 keeps the field names readable
        config.packet.bitsPerRow = 16;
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

    // Text in a Mermaid figure is 11.5 px; once a figure is scaled down to the
    // column it should stay at 9 px or more, so a figure may be up to this
    // many column widths wide before it is laid out again.
    var MAX_WIDTH_COLUMNS = 11.5 / 9;

    function svgSize(svg) {
        var m = /viewBox="\s*([-\d.e]+)[\s,]+([-\d.e]+)[\s,]+([\d.e]+)[\s,]+([\d.e]+)/i.exec(svg);
        return m ? { width: parseFloat(m[3]), height: parseFloat(m[4]) } : { width: NaN, height: NaN };
    }

    // A timeline has one column per period, so a long one is far wider than
    // the page. It is split into rows of as many periods as fit at a readable
    // size, drawn one under the other in one figure: the title on the first
    // row, a section's heading again where a row starts inside it.
    function timelineRows(text) {
        var lines = text.split('\n');
        var header = -1;
        for (var i = 0; i < lines.length; i++) {
            if (/^\s*timeline\b/.test(lines[i])) {
                header = i;
                break;
            }
        }
        if (header < 0)
            return null;
        var head = lines.slice(0, header + 1), title = null, section = null, periods = [];
        lines.slice(header + 1).forEach(function (line) {
            if (!line.trim() || /^\s*%%/.test(line))
                return;
            if (/^\s*title\b/.test(line))
                title = line;
            else if (/^\s*section\b/.test(line))
                section = line;
            else if (/^\s*:/.test(line) && periods.length)
                periods[periods.length - 1].lines.push(line);
            else
                periods.push({ section: section, lines: [line] });
        });
        return { head: head, title: title, periods: periods };
    }

    function timelineChunk(parsed, from, to, first) {
        var out = parsed.head.slice();
        if (first && parsed.title)
            out.push(parsed.title);
        var current = null;
        parsed.periods.slice(from, to).forEach(function (period) {
            if (period.section && period.section !== current)
                out.push(period.section);
            current = period.section;
            out = out.concat(period.lines);
        });
        return out.join('\n');
    }

    // One <svg> holding the rows, each a nested <svg> at its own size.
    function stack(rows) {
        var GAP = 10, y = 0, width = 0, parts = [];
        rows.forEach(function (svg) {
            var size = svgSize(svg);
            var open = svg.indexOf('>');
            var tag = svg.slice(0, open).replace(/\s(?:width|height|x|y|style)="[^"]*"/g, '');
            parts.push(tag + ' x="0" y="' + y + '" width="' + size.width + '" height="' + size.height + '"' + svg.slice(open));
            y += size.height + GAP;
            width = Math.max(width, size.width);
        });
        var height = y - GAP;
        return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ' + width + ' ' + height + '" width="' + width + '" height="' + height + '">' +
            parts.join('') + '</svg>';
    }

    var TIMELINE_ACROSS = /^(\s*(?:---[\s\S]*?---\s*)?\s*timeline)(?:[ \t]+LR)?[ \t]*$/m;

    // Too wide: drawn top to bottom (one period a row) if the timeline runs
    // across; if that is still too wide, in rows of periods.
    function renderTimeline(text, svg, env) {
        var limit = env.columnWidth * MAX_WIDTH_COLUMNS;
        if (!(svgSize(svg).width > limit))
            return Promise.resolve({ svg: svg });
        if (!TIMELINE_ACROSS.test(text))
            return renderTimelineRows(text, svg, env);
        return renderOnce(text.replace(TIMELINE_ACROSS, '$1 TD'), env).then(function (down) {
            if (svgSize(down).width <= limit)
                return { svg: down };
            return renderTimelineRows(text, svgSize(down).width < svgSize(svg).width ? down : svg, env);
        }, function () {
            return renderTimelineRows(text, svg, env);
        });
    }

    function renderTimelineRows(text, svg, env) {
        var limit = env.columnWidth * MAX_WIDTH_COLUMNS;
        var parsed = timelineRows(text);
        var width = svgSize(svg).width;
        if (!parsed || parsed.periods.length < 2 || !(width > limit) || !TIMELINE_ACROSS.test(text))
            return Promise.resolve({ svg: svg });
        var count = parsed.periods.length;
        var perRow = Math.max(1, Math.floor(limit / (width / count)));
        var rowCount = Math.ceil(count / perRow);
        var chunks = [];
        // as even as possible: 7 periods at most 3 a row are 3, 2, 2
        for (var r = 0, start = 0; r < rowCount; r++) {
            var size = Math.floor(count / rowCount) + (r < count % rowCount ? 1 : 0);
            chunks.push(timelineChunk(parsed, start, start + size, r === 0));
            start += size;
        }
        var rows = [];
        var chain = Promise.resolve();
        chunks.forEach(function (chunk) {
            chain = chain.then(function () { return renderOnce(chunk, env); }).then(function (row) { rows.push(row); });
        });
        return chain.then(function () { return { svg: stack(rows) }; }, function () { return { svg: svg }; });
    }

    // The same diagram laid out the other way: a flowchart's direction
    // flipped (left-to-right <-> top-to-bottom), or a class, state or ER
    // diagram given (or flipped) a direction statement. null if the kind has
    // no other layout.
    function otherDirection(text) {
        var lines = text.split('\n'), i = 0;
        if (/^\s*---\s*$/.test(lines[0] || '')) {
            for (i = 1; i < lines.length && !/^\s*---\s*$/.test(lines[i]); i++) {}
            i++;
        }
        for (; i < lines.length && (!lines[i].trim() || /^\s*%%/.test(lines[i])); i++) {}
        if (i >= lines.length)
            return null;
        var flow = /^(\s*(?:flowchart|graph))(?:[ \t]+(LR|RL|TB|TD|BT))?([ \t]*;?[ \t]*)$/i.exec(lines[i]);
        if (flow) {
            var across = flow[2] && /^(LR|RL)$/i.test(flow[2]);
            lines[i] = flow[1] + ' ' + (across ? 'TB' : 'LR') + flow[3];
            return lines.join('\n');
        }
        if (/^\s*(?:classDiagram(?:-v2)?|stateDiagram(?:-v2)?|erDiagram)\s*$/.test(lines[i])) {
            for (var j = i + 1; j < lines.length; j++) {
                var dir = /^(\s*direction\s+)(LR|RL|TB|TD|BT)(\s*)$/i.exec(lines[j]);
                if (dir) {
                    lines[j] = dir[1] + (/^(LR|RL)$/i.test(dir[2]) ? 'TB' : 'LR') + dir[3];
                    return lines.join('\n');
                }
            }
            lines.splice(i + 1, 0, '    direction LR');
            return lines.join('\n');
        }
        return null;
    }

    function render(source, env) {
        mermaidLib = mermaidLib || window.mermaid;
        if (!mermaidLib || typeof mermaidLib.render !== 'function')
            return Promise.reject(new Error('Mermaid did not load'));
        if (!configured)
            configure(env);
        var text = prepare(source);
        return renderOnce(text, env).then(function (svg) {
            if (/^\s*(?:---[\s\S]*?---\s*)?\s*timeline\b/.test(text))
                return renderTimeline(text, svg, env);
            // A diagram much wider than the column would be shrunk until its
            // labels cannot be read: lay it out the other way, and keep that
            // if it is narrower.
            var width = viewBoxWidth(svg);
            var other = width > env.columnWidth * MAX_WIDTH_COLUMNS ? otherDirection(text) : null;
            if (!other)
                return { svg: svg };
            return renderOnce(other, env).then(function (tall) {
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
