#!/bin/sh
# Rebuilds FindAndAsk/PageKit/vendor from npm. Only the dist files the page
# loads are copied, and KaTeX's CSS is cut down to woff2 so the bundle carries
# (and the page can request) nothing else.
#
#   FindAndAsk/Tests/pagekit/update_vendor.sh [katex-version marked-version dompurify-version]
set -eu

KATEX=${1:-0.19.1}
MARKED=${2:-18.4.1}
DOMPURIFY=${3:-3.5.1}

here=$(cd "$(dirname "$0")" && pwd)
vendor="$here/../../PageKit/vendor"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

(cd "$work" && npm init -y >/dev/null &&
    npm install --ignore-scripts --no-audit --no-fund --silent \
        "katex@$KATEX" "marked@$MARKED" "dompurify@$DOMPURIFY")
nm="$work/node_modules"

rm -rf "$vendor"
mkdir -p "$vendor/katex/fonts" "$vendor/marked" "$vendor/dompurify"

cp "$nm/katex/dist/katex.min.js" "$nm/katex/LICENSE" "$vendor/katex/"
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

cat > "$vendor/VERSIONS" <<VERSIONS
katex $KATEX (MIT) https://github.com/KaTeX/KaTeX
marked $MARKED (MIT) https://github.com/markedjs/marked
dompurify $DOMPURIFY (MPL-2.0 OR Apache-2.0) https://github.com/cure53/DOMPurify
VERSIONS

du -sh "$vendor"
