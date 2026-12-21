#!/usr/bin/env python3 -I
"""Converts Ralph Smith's Formal Script Type 1 fonts (rsfs5/7/10, TeX Live
package rsfs) into the CFF-flavoured OpenType files TikZJax's text needs:
each glyph at the private-use code point dvi2html writes for its TeX code
(the BaKoMa placement the other faces use: code c >= 33 -> U+F000 + c,
127 -> U+F0C4). The result is a modified form of the fonts, so it gets names
of its own: family "skrsfs<size>", full name "SK RSFS <size> (converted)",
file sk-rsfs<size>.otf (compressed to woff2 by woff2_tool.js).

usage: make_rsfs_faces.py PFB_DIR OUT_DIR
"""

import os
import sys

from fontTools import t1Lib
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.boundsPen import BoundsPen
from fontTools.pens.recordingPen import RecordingPen
from fontTools.pens.t2CharStringPen import T2CharStringPen


def code_point(code):
    if code < 10:
        return 0xF0A1 + code
    if code < 32:
        return 0xF0A3 + code
    if code == 32:
        return 0xF0C3
    if code == 127:
        return 0xF0C4
    if code == 128:
        return 0xF0AC
    return 0xF000 + code


def convert(pfb, out, size):
    t1 = t1Lib.T1Font(pfb)
    t1.parse()
    font = t1.font
    assert font["FontMatrix"][:4] == [0.001, 0, 0, 0.001], font["FontMatrix"]
    glyphs = t1.getGlyphSet()
    encoding = font["Encoding"]
    names = [".notdef"] + sorted(n for n in glyphs.keys() if n != ".notdef")
    cmap = {code_point(code): encoding[code] for code in range(256) if encoding[code] != ".notdef"}
    charstrings, metrics = {}, {}
    for name in names:
        glyph = glyphs[name]
        recording = RecordingPen()
        glyph.draw(recording)          # running the Type 1 charstring also sets its width
        width = int(round(glyph.width))
        pen = T2CharStringPen(width, glyphs)
        recording.replay(pen)
        charstrings[name] = pen.getCharString()
        bounds = BoundsPen(glyphs)
        recording.replay(bounds)
        lsb = int(round(bounds.bounds[0])) if bounds.bounds else 0
        metrics[name] = (width, lsb)
    family = "skrsfs%d" % size
    full = "SK RSFS %d (converted)" % size
    fb = FontBuilder(1000, isTTF=False)
    fb.setupGlyphOrder(names)
    fb.setupCharacterMap(cmap)
    fb.setupCFF(family, {"FullName": full, "FamilyName": family,
                         "Notice": "Converted by Find and Ask from TeX Live rsfs%d.pfb; see LICENSE-NOTES" % size},
                charstrings, {})
    fb.setupHorizontalMetrics(metrics)
    fb.setupHorizontalHeader(ascent=900, descent=-300)
    fb.setupNameTable({"familyName": family, "styleName": "Regular", "fullName": full, "psName": family,
                       "copyright": "Converted from rsfs%d.pfb (Taco Hoekwater, 1998; curves by Metafog, Richard Kinch, from "
                                    "Ralph Smith's METAFONT source). Not the original font." % size})
    fb.setupOS2(sTypoAscender=900, sTypoDescender=-300, usWinAscent=900, usWinDescent=300)
    fb.setupPost()
    # Fixed timestamps (1998-04-24, the rsfs release), so the build is reproducible.
    fb.updateHead(created=2976134400, modified=2976134400)
    fb.save(out)
    return len(cmap)


def main():
    pfb_dir, out_dir = sys.argv[1], sys.argv[2]
    os.makedirs(out_dir, exist_ok=True)
    for size in (5, 7, 10):
        n = convert(os.path.join(pfb_dir, "rsfs%d.pfb" % size), os.path.join(out_dir, "sk-rsfs%d.otf" % size), size)
        print("make_rsfs_faces: sk-rsfs%d.otf, %d glyphs mapped" % (size, n))


if __name__ == "__main__":
    main()
