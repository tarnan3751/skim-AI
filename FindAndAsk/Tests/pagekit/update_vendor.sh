#!/bin/sh
# Rebuilds FindAndAsk/PageKit/vendor from npm, except vendor/tikzjax (the
# TikZ owner's, left alone). Only the dist files the page loads are copied,
# and KaTeX's CSS is cut down to woff2 so the bundle carries (and the page can
# request) nothing else.
#
#   FindAndAsk/Tests/pagekit/update_vendor.sh
#
# Versions are pinned below; change them here and run again.
set -eu

KATEX=0.19.1
MARKED=18.4.1
DOMPURIFY=3.5.1
MERMAID=12.4.1
VIZ=3.31.0
VEGA=6.4.0
VEGALITE=6.5.0
VEGAINTERP=2.3.2
PSEUDOCODE=2.4.1
HLJS=11.12.0
SPDX=6.10.0   # only for the EPL-1.0 text that Graphviz (inside viz.js) is under

# highlight.js: the "common" build plus these, for course material
HLJS_EXTRA="x86asm armasm mipsasm matlab haskell latex scheme lisp ocaml verilog vhdl prolog julia fortran scala elixir dart"

here=$(cd "$(dirname "$0")" && pwd)
vendor="$here/../../PageKit/vendor"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

(cd "$work" && npm init -y >/dev/null &&
    npm install --ignore-scripts --no-audit --no-fund --silent \
        "katex@$KATEX" "marked@$MARKED" "dompurify@$DOMPURIFY" "mermaid@$MERMAID" "@viz-js/viz@$VIZ" \
        "vega@$VEGA" "vega-lite@$VEGALITE" "vega-interpreter@$VEGAINTERP" "pseudocode@$PSEUDOCODE" \
        "@highlightjs/cdn-assets@$HLJS" "spdx-license-list@$SPDX")
nm="$work/node_modules"

for d in katex marked dompurify mermaid viz vega pseudocode highlight VERSIONS; do
    rm -rf "${vendor:?}/$d"
done
mkdir -p "$vendor/katex/fonts" "$vendor/katex/contrib" "$vendor/marked" "$vendor/dompurify" "$vendor/mermaid" \
    "$vendor/viz" "$vendor/vega" "$vendor/pseudocode" "$vendor/highlight"

cp "$nm/katex/dist/katex.min.js" "$nm/katex/LICENSE" "$vendor/katex/"
cp "$nm/katex/dist/contrib/mhchem.min.js" "$vendor/katex/contrib/"
cp "$nm"/katex/dist/fonts/*.woff2 "$vendor/katex/fonts/"
# url(a.woff2) format("woff2"),url(a.woff) format("woff"),url(a.ttf) format("truetype")
#   -> url(a.woff2) format("woff2")
sed -E 's/,url\([^)]*\.woff\) format\("woff"\),url\([^)]*\.ttf\) format\("truetype"\)//g' \
    "$nm/katex/dist/katex.min.css" > "$vendor/katex/katex.min.css"
if grep -Eq '\.(woff|ttf)\)' "$vendor/katex/katex.min.css"; then
    echo "update_vendor.sh: KaTeX CSS still refers to woff/ttf fonts; adjust the sed" >&2
    exit 1
fi

cp "$nm/marked/lib/marked.umd.js" "$nm/marked/LICENSE" "$vendor/marked/"
cp "$nm/dompurify/dist/purify.min.js" "$nm/dompurify/LICENSE" "$vendor/dompurify/"
[ -f "$nm/dompurify/LICENSE-MPL" ] && cp "$nm/dompurify/LICENSE-MPL" "$vendor/dompurify/"

cp "$nm/mermaid/dist/mermaid.min.js" "$nm/mermaid/LICENSE" "$vendor/mermaid/"

# viz.js has no licence file in its package: its MIT notice is the header of
# the dist file, and Graphviz (EPL-1.0) and Expat (MIT) are compiled into it.
cp "$nm/@viz-js/viz/dist/viz-global.js" "$vendor/viz/"
{
    echo "Viz.js $VIZ, Copyright (c) Michael Daines, MIT License (see the header of viz-global.js"
    echo "and https://github.com/mdaines/viz-js). viz-global.js contains, in object code form:"
    echo "  Graphviz (https://www.graphviz.org), Eclipse Public License 1.0, text in LICENSE-EPL-1.0;"
    echo "    its source is at https://gitlab.com/graphviz/graphviz"
    echo "  Expat (https://libexpat.github.io), MIT License."
} > "$vendor/viz/LICENSE"
node -e 'process.stdout.write(require(process.argv[1]).licenseText)' "$nm/spdx-license-list/licenses/EPL-1.0.json" > "$vendor/viz/LICENSE-EPL-1.0"

cp "$nm/vega/build/vega.min.js" "$vendor/vega/"
cp "$nm/vega/LICENSE" "$vendor/vega/LICENSE"
cp "$nm/vega-lite/build/vega-lite.min.js" "$vendor/vega/"
cp "$nm/vega-lite/LICENSE" "$vendor/vega/LICENSE-vega-lite"
cp "$nm/vega-interpreter/LICENSE" "$vendor/vega/LICENSE-vega-interpreter"
# vega-interpreter ships only as an ES module that imports vega-util; the
# global vega build exports those names, so wrap it as a classic script that
# sets window.vegaExpressionInterpreter.
{
    echo "/* vega-interpreter $VEGAINTERP (BSD-3-Clause), wrapped as a classic script by update_vendor.sh */"
    echo "(function () {"
    echo "'use strict';"
    sed -E \
        -e "s#^import \{ *([A-Za-z, ]+) *\} from 'vega-util';#var { \1 } = window.vega;#" \
        -e 's#^export \{ expression as expressionInterpreter \};#window.vegaExpressionInterpreter = expression;#' \
        -e '/^\/\/# sourceMappingURL/d' \
        "$nm/vega-interpreter/build/vega-interpreter.js"
    echo "})();"
} > "$vendor/vega/vega-interpreter.js"
if grep -Eq "^(import|export) " "$vendor/vega/vega-interpreter.js"; then
    echo "update_vendor.sh: vega-interpreter's imports or exports changed; adjust the sed" >&2
    exit 1
fi

# pseudocode's own CSS @imports KaTeX from a CDN, so it is not copied: the
# look is in PageKit/figures/pseudocode.css.
cp "$nm/pseudocode/build/pseudocode.min.js" "$nm/pseudocode/LICENSE" "$vendor/pseudocode/"

{
    cat "$nm/@highlightjs/cdn-assets/highlight.min.js"
    for lang in $HLJS_EXTRA; do
        echo
        cat "$nm/@highlightjs/cdn-assets/languages/$lang.min.js"
    done
    echo
} > "$vendor/highlight/highlight.min.js"
cp "$nm/@highlightjs/cdn-assets/LICENSE" "$vendor/highlight/"

cat > "$vendor/VERSIONS" <<VERSIONS
katex $KATEX (MIT) https://github.com/KaTeX/KaTeX (with contrib/mhchem)
marked $MARKED (MIT) https://github.com/markedjs/marked
dompurify $DOMPURIFY (MPL-2.0 OR Apache-2.0) https://github.com/cure53/DOMPurify
mermaid $MERMAID (MIT) https://github.com/mermaid-js/mermaid (dist/mermaid.min.js)
@viz-js/viz $VIZ (MIT; contains Graphviz, EPL-1.0, and Expat, MIT) https://github.com/mdaines/viz-js (dist/viz-global.js)
vega $VEGA (BSD-3-Clause) https://github.com/vega/vega (build/vega.min.js)
vega-lite $VEGALITE (BSD-3-Clause) https://github.com/vega/vega-lite (build/vega-lite.min.js)
vega-interpreter $VEGAINTERP (BSD-3-Clause) https://github.com/vega/vega (build/vega-interpreter.js, wrapped as a classic script)
pseudocode $PSEUDOCODE (MIT) https://github.com/SaswatPadhi/pseudocode.js (build/pseudocode.min.js; its CSS is not used)
@highlightjs/cdn-assets $HLJS (BSD-3-Clause) https://github.com/highlightjs/highlight.js (highlight.min.js, common set, plus: $HLJS_EXTRA)
VERSIONS
if [ -d "$vendor/tikzjax" ] && [ -f "$vendor/tikzjax/VERSIONS" ]; then
    cat "$vendor/tikzjax/VERSIONS" >> "$vendor/VERSIONS"
fi

du -sh "$vendor"
