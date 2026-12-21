#!/bin/sh
# Rebuilds FindAndAsk/PageKit/vendor/tikzjax (everything of TikZ lives in
# that one folder; removing it leaves the rest of PageKit working and a
# ```tikz fence falls back to its source).
#
# From npm (@drgrice1/tikzjax): run-tex.js (the worker: TeX in WebAssembly +
# DVI to SVG), tex.wasm.gz, core.dump.gz, tex_files/*.gz, fonts.css and the
# woff2 faces the two CSS files name. Not copied: tikzjax.js (the page-side
# loader: script-tag scanning, IndexedDB cache, a loader image;
# figures/tikz.js drives the worker itself), the source maps and bakoma/ (the
# same faces again as TrueType; the woff2 files are made from them).
#
# Added to tex_files/ (gzip'd, contents unchanged):
#   - pgfplots 1.18.1 libraries and pgfplotstable, from GitHub
#     pgf-tikz/pgfplots at tag 1.18.1 (the bundled pgfplots is that version;
#     the script checks the npm build's files are byte-identical to the tag);
#   - Euler font definitions, euscript/eufrak/eucal (amsfonts) and
#     latexsym.sty/ulasy.fd (LaTeX base), from TeX Live 2023 as installed by
#     Debian (texlive-base, texlive-latex-base) under $TEXMF.
# run-tex.js is patched by patch_run_tex.py: data only (font metrics and
# glyph maps for the Euler and lasy fonts); the script proves the code is
# unchanged and the patch idempotent. Metrics: TeX Live's amsfonts TFMs.
#
# Ours and kept: sk-tikz-worker.js (its TEX_FILES list is regenerated from
# tex_files/) and sk-extra-fonts.css.
#
#   FindAndAsk/Tests/pagekit/tikz/update_tikzjax.sh [tikzjax-version]
set -eu

TIKZJAX=${1:-1.0.0-beta24}
SPDX=6.12.0
WAWOFF2=2.0.1
PGFPLOTS_TAG=1.18.1
TEXMF=${TEXMF:-/usr/share/texlive/texmf-dist}

here=$(cd "$(dirname "$0")" && pwd)
dest="$here/../../../PageKit/vendor/tikzjax"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

(cd "$work" && npm init -y >/dev/null &&
    npm install --ignore-scripts --no-audit --no-fund --silent \
        "@drgrice1/tikzjax@$TIKZJAX" "spdx-license-list@$SPDX" "wawoff2@$WAWOFF2")
dist="$work/node_modules/@drgrice1/tikzjax/dist"
spdx="$work/node_modules/spdx-license-list/licenses"
git clone --quiet --depth 1 --branch "$PGFPLOTS_TAG" https://github.com/pgf-tikz/pgfplots.git "$work/pgfplots" 2>/dev/null
pgfplots="$work/pgfplots/tex"

mkdir -p "$dest"
for own in sk-tikz-worker.js sk-extra-fonts.css; do cp "$dest/$own" "$work/$own"; done
find "$dest" -mindepth 1 -delete
for own in sk-tikz-worker.js sk-extra-fonts.css; do cp "$work/$own" "$dest/$own"; done
mkdir -p "$dest/tex_files" "$dest/fonts"

cp "$dist/tex.wasm.gz" "$dist/core.dump.gz" "$dist/fonts.css" "$dest/"
cp "$dist"/tex_files/*.gz "$dest/tex_files/"
for face in $(sed -n "s/.*url('fonts\/\([^']*\.woff2\)').*/\1/p" "$dist/fonts.css" "$dest/sk-extra-fonts.css" | grep -v '^sk-'); do
    cp "$dist/fonts/$face" "$dest/fonts/"
done
if cat "$dist/fonts.css" "$dest/sk-extra-fonts.css" | grep -v "url('fonts/[A-Za-z0-9_.-]*\.woff2') format('woff2')" | grep -q 'url('; then
    echo "update_tikzjax.sh: a CSS file names something other than fonts/*.woff2" >&2
    exit 1
fi

# pgfplots libraries and pgfplotstable.
for f in pgfplots.code.tex pgfplotscoordprocessing.code.tex pgfplotslibrary.code.tex; do
    if ! gzip -dc "$dist/tex_files/$f.gz" | cmp -s - "$(find "$pgfplots" -name "$f" | head -1)"; then
        echo "update_tikzjax.sh: bundled $f differs from pgfplots $PGFPLOTS_TAG" >&2
        exit 1
    fi
done
lib="$pgfplots/generic/pgfplots/libs"
for f in tikzlibrarypgfplots.groupplots.code.tex tikzlibrarypgfplots.fillbetween.code.tex \
         tikzlibrarypgfplots.polar.code.tex tikzlibrarypgfplots.statistics.code.tex \
         tikzlibrarypgfplots.dateplot.code.tex tikzlibrarypgfplots.colormaps.code.tex \
         tikzlibrarypgfplots.units.code.tex tikzlibrarypgfplots.ternary.code.tex \
         tikzlibrarypgfplots.smithchart.code.tex tikzlibrarypgfplots.patchplots.code.tex \
         tikzlibrarypgfplots.decorations.softclip.code.tex \
         pgflibrarypgfplots.colorbrewer.code.tex pgflibrarypgfplots.colortol.code.tex \
         tikzlibrarycolorbrewer.code.tex tikzlibrarycolortol.code.tex; do
    gzip -n -9 -c "$lib/$f" > "$dest/tex_files/$f.gz"
done
for f in pgflibraryfillbetween.code.tex tikzlibraryfillbetween.code.tex tikzlibrarydecorations.softclip.code.tex; do
    gzip -n -9 -c "$pgfplots/generic/pgfplots/pgfcontrib/$f" > "$dest/tex_files/$f.gz"
done
for f in pgfplotstable.code.tex pgfplotstable.coltype.code.tex; do
    gzip -n -9 -c "$pgfplots/generic/pgfplots/numtable/$f" > "$dest/tex_files/$f.gz"
done
gzip -n -9 -c "$pgfplots/latex/pgfplots/pgfplotstable.sty" > "$dest/tex_files/pgfplotstable.sty.gz"

# Euler and latexsym support files from TeX Live.
for f in amsfonts/ueuf.fd amsfonts/ueus.fd amsfonts/ueur.fd amsfonts/ueuex.fd amsfonts/euscript.sty \
         amsfonts/eufrak.sty amsfonts/eucal.sty base/latexsym.sty base/ulasy.fd; do
    gzip -n -9 -c "$TEXMF/tex/latex/$f" > "$dest/tex_files/$(basename "$f").gz"
done

# rsfs (\mathscr): our conversion of the Type 1 fonts, under names of our own.
python3 -I "$here/make_rsfs_faces.py" "$TEXMF/fonts/type1/public/rsfs" "$work/rsfs"
for size in 5 7 10; do
    NODE_PATH="$work/node_modules" node "$here/woff2_tool.js" compress "$work/rsfs/sk-rsfs$size.otf" "$dest/fonts/sk-rsfs$size.woff2"
done
for f in mathtools/mathtools.sty mathtools/mhsetup.sty tools/calc.sty graphics/keyval.sty; do
    gzip -n -9 -c "$TEXMF/tex/latex/$f" > "$dest/tex_files/$(basename "$f").gz"
done
for f in mathrsfs.sty ursfs.fd; do
    gzip -n -9 -c "$TEXMF/tex/latex/jknapltx/$f" > "$dest/tex_files/$f.gz"
done

# run-tex.js with Euler, rsfs and lasy metrics and glyph maps (data only), and a
# second run on the result to show the patch is idempotent.
patch() {
    NODE_PATH="$work/node_modules" python3 -I "$here/patch_run_tex.py" "$1" "$2" \
        "$TEXMF/fonts/tfm/public/amsfonts/euler:$TEXMF/fonts/tfm/public/rsfs" "$dest/fonts" "$dest/fonts.css" "$dest/sk-extra-fonts.css" \
        --cmap-tool "$here/woff2_tool.js"
}
patch "$dist/run-tex.js" "$dest/run-tex.js"
patch "$dest/run-tex.js" "$work/run-tex.again.js" >/dev/null
cmp -s "$dest/run-tex.js" "$work/run-tex.again.js" || { echo "update_tikzjax.sh: patch is not idempotent" >&2; exit 1; }

# The app serves only path components matching ^[A-Za-z0-9_.-]+$.
bad=$(cd "$dest" && find . -mindepth 1 | sed 's#^\./##' | tr '/' '\n' | grep -Ev '^[A-Za-z0-9_.-]+$' || true)
if [ -n "$bad" ]; then
    echo "update_tikzjax.sh: names the app cannot serve: $bad" >&2
    exit 1
fi

SPDX_DIR="$spdx" python3 -I - "$dest" <<'PY'
import json, os, re, sys
dest = sys.argv[1]
names = sorted(f[:-3] for f in os.listdir(os.path.join(dest, "tex_files")) if f.endswith(".gz"))
path = os.path.join(dest, "sk-tikz-worker.js")
src = open(path, encoding="utf-8").read()
new, n = re.subn(r"(/\* BEGIN TEX_FILES[^\n]*\n)[^\n]*\n(\s*/\* END TEX_FILES \*/)",
                 lambda m: m.group(1) + "    var TEX_FILES = " + json.dumps(names, separators=(",", ":")) + ";\n" + m.group(2), src)
if n != 1:
    sys.exit("update_tikzjax.sh: TEX_FILES markers not found in sk-tikz-worker.js")
open(path, "w", encoding="utf-8").write(new)
for spdx_id, out in (("GPL-3.0-or-later", "LICENSE"), ("LPPL-1.3c", "LICENSE-LPPL-1.3c"), ("OFL-1.1", "LICENSE-OFL-1.1"), ("GPL-2.0-only", "LICENSE-GPL-2.0")):
    text = json.load(open(os.path.join(os.environ.get("SPDX_DIR", ""), spdx_id + ".json"), encoding="utf-8"))["licenseText"]
    open(os.path.join(dest, out), "w", encoding="utf-8").write(text.rstrip() + "\n")
PY

cat > "$dest/LICENSE-NOTES" <<NOTES
TikZ for Claude's Pages: what this folder holds and under which licences.

@drgrice1/tikzjax $TIKZJAX (npm), https://github.com/drgrice1/tikzjax
  Jim Fowler, Glenn Rice. GPL-3.0-or-later (package.json "GPL-3.0+"); the
  licence text is LICENSE. run-tex.js bundles @drgrice1/dvi2html (GPL-3.0),
  pako (MIT and Zlib), buffer, events, readable-stream, string_decoder,
  base64-js, ieee754 (MIT) and threads (MIT). tex.wasm.gz is TeX (Knuth's
  licence: free to use, changes only under another name) compiled by
  web2js; core.dump.gz is a LaTeX format with standalone, xcolor and
  PGF/TikZ 3.1.10 preloaded.

run-tex.js IS A MODIFIED COPY of the published file. Changed by
  Tests/pagekit/tikz/patch_run_tex.py (run from update_tikzjax.sh) in two
  data strings of dvi2html only, the font metrics (JSON.parse('{"cmss10":"...)
  and the glyph maps (JSON.parse('{"cmss10":{"0":...)): metrics were added
  for the Euler fonts eufm, eufb, eurm, eurb, eusm, eusb (5 to 10) and
  euex7 to euex10, from the TFM files of TeX Live 2023 amsfonts
  ($TEXMF/fonts/tfm/public/amsfonts/euler/, Debian package
  texlive-fonts-recommended; AMS fonts, SIL Open Font License 1.1,
  LICENSE-OFL-1.1); glyph maps were added or completed for those fonts and
  for lasy5 to lasy10 and lasyb10 (TeX character code to the private-use
  code point of the BaKoMa-derived woff2 face). The script asserts that the
  file outside those two strings is byte-identical to the published one.
  Also added: metrics and glyph maps for rsfs5, rsfs7, rsfs10 (TFM files of
  TeX Live 2023 package rsfs, $TEXMF/fonts/tfm/public/rsfs/; their header is
  padded to 18 words and their parameter table to 7, with zeros, because
  dvi2html's TFM reader assumes both; TeX reads them the same way).

fonts/sk-rsfs5.woff2, sk-rsfs7.woff2, sk-rsfs10.woff2 (CSS families skrsfs5,
  skrsfs7, skrsfs10; figures/tikz.js renames font-family="rsfsN" to
  "skrsfsN" in the SVG): A MODIFIED FORM of Ralph Smith's Formal Script,
  converted by Tests/pagekit/tikz/make_rsfs_faces.py from the Type 1 fonts
  of TeX Live 2023 package rsfs ($TEXMF/fonts/type1/public/rsfs/rsfs5.pfb,
  rsfs7.pfb, rsfs10.pfb; Debian package texlive-fonts-recommended): the same
  outlines, re-encoded as CFF OpenType with each glyph at the private-use
  code point dvi2html writes, then compressed to woff2. Named "SK RSFS <size>
  (converted)" so they cannot be mistaken for the originals.
  Copyright lines in the .pfb files: "Conversion from mf curves by Metafog
  (c) 1995 Richard Kinch" and "Copyright (c) Taco Hoekwater, 1998. All rights
  reserved." The METAFONT source is by Ralph A. Smith (1991).
  Licence: CTAN's package page for rsfs, https://ctan.org/pkg/rsfs ("rsfs -
  Ralph Smith's Formal Script font", version 1998-04-24, maintainers Taco
  Hoekwater and Ralph Smith, in TeX Live as rsfs) lists the licence as "Free
  license not otherwise listed". The package README on CTAN (fonts/rsfs)
  begins its terms with "You are welcome to use and distribute these files;
  if you modify them," (the rest of the sentence was not available to us; no
  README is installed on the build machine, so it is not quoted in full).

tex_files/: as shipped in the npm package (LaTeX, AMS, PGF/TikZ, pgfplots,
  tikz-cd, tikz-3dplot, etoolbox, expl3/xparse, hf-tikz, array, ifthen; most
  LPPL-1.3c, LICENSE-LPPL-1.3c; PGF also GPL-2.0; pgfplots GPL-3.0 / LPPL),
  plus, gzip'd and otherwise unchanged:
  - from pgfplots $PGFPLOTS_TAG (https://github.com/pgf-tikz/pgfplots, tag
    $PGFPLOTS_TAG; GPL-3.0-or-later or LPPL-1.3): the libraries groupplots,
    fillbetween, polar, statistics, dateplot, colormaps, units, ternary,
    smithchart, patchplots, decorations.softclip, colorbrewer, colortol, and
    pgfplotstable (pgfplotstable.sty, .code.tex, .coltype.code.tex);
  - from TeX Live 2023 (Debian package texlive-base),
    $TEXMF/tex/latex/amsfonts/: ueuf.fd, ueus.fd, ueur.fd, ueuex.fd,
    euscript.sty, eufrak.sty, eucal.sty. Their header: "Copyright 2001, 2009,
    2013 American Mathematical Society. ... Unlimited copying and
    redistribution of this file are permitted as long as this file is not
    modified. Modifications, and distribution of modified versions, are
    permitted, but only if the resulting file is renamed."
  - from TeX Live 2023 (Debian package texlive-latex-recommended,
    jknapltx), $TEXMF/tex/latex/jknapltx/: mathrsfs.sty, ursfs.fd, by Jörg
    Knappen, "Licence: GNU licence version 2" (LICENSE-GPL-2.0);
  - from TeX Live 2023 (Debian package texlive-latex-recommended, mathtools),
    $TEXMF/tex/latex/mathtools/: mathtools.sty, mhsetup.sty (Morten Hoegholm,
    Lars Madsen, the LaTeX3 project; LPPL-1.3c);
  - from TeX Live 2023 (Debian package texlive-latex-base),
    $TEXMF/tex/latex/tools/calc.sty and $TEXMF/tex/latex/graphics/keyval.sty
    (LPPL-1.3c), for mathtools;
  - from TeX Live 2023 (Debian package texlive-latex-base),
    $TEXMF/tex/latex/base/: latexsym.sty, ulasy.fd (LPPL-1.3c or later).
  Each file names its own terms in its header.
fonts/: woff2 faces made by TikZJax's build from the BaKoMa TrueType versions
  of Computer Modern, AMS (msam, msbm) and Euler fonts (Basil K. Malyshev;
  Computer Modern by Donald Knuth; AMS and Euler fonts by the American
  Mathematical Society).
fonts.css: TikZJax's @font-face list for those faces.
sk-extra-fonts.css: Find and Ask's @font-face lines for 12 faces TikZJax
  ships with metrics but does not name (lasy*, lcmss*, cmbsy5, cmmib5) and
  for the converted rsfs faces.
sk-tikz-worker.js: Find and Ask's own worker shell around run-tex.js.

Rebuilt by FindAndAsk/Tests/pagekit/tikz/update_tikzjax.sh.
NOTES

# One line for PageKit/vendor/VERSIONS (update_vendor.sh appends this file).
cat > "$dest/VERSIONS" <<VERSIONS
@drgrice1/tikzjax $TIKZJAX (GPL-3.0-or-later; run-tex.js MODIFIED: font-table data added by Tests/pagekit/tikz/patch_run_tex.py; bundles @drgrice1/dvi2html GPL-3.0, pako MIT AND Zlib, threads MIT; tex_files mostly LPPL-1.3c, plus pgfplots $PGFPLOTS_TAG libraries and pgfplotstable from github.com/pgf-tikz/pgfplots amsfonts/latexsym/mathrsfs/mathtools files from TeX Live 2023; Euler TFM data OFL-1.1; fonts/sk-rsfs*.woff2 converted from TeX Live rsfs Type 1 (CTAN: free license not otherwise listed); fonts from BaKoMa Computer Modern/AMS/Euler; see tikzjax/LICENSE-NOTES) https://github.com/drgrice1/tikzjax (dist/run-tex.js, tex.wasm.gz, core.dump.gz, tex_files/, fonts.css and the fonts/*.woff2 the CSS names; not tikzjax.js, bakoma/, source maps)
VERSIONS

du -sh "$dest"
