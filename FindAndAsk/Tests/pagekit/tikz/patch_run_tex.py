#!/usr/bin/env python3 -I
"""Adds fonts to TikZJax's run-tex.js by changing data only.

run-tex.js (dvi2html inside it) knows a font only if it has
  - its TeX metrics: a base64 TFM in the table JSON.parse('{"cmss10":"...",...}')
  - its glyph map: TeX character code -> private-use code point of the web
    face, in the table JSON.parse('{"cmss10":{"0":61601,...},...}')
and the page has a face for it (an @font-face in fonts.css or
sk-extra-fonts.css). This script adds metrics and fills in glyph maps in
those two JSON strings and nothing else, and proves it:
  - both strings parse before and after; existing entries are unchanged;
  - the entry counts are the expected ones;
  - every font it touches ends with metric, map and a named face, and every
    map target exists in that face's cmap;
  - the file outside the two strings is byte-identical to the input.
It starts from the published file and is idempotent (running it on its own
output changes nothing).

usage: patch_run_tex.py PUBLISHED_RUN_TEX OUT_RUN_TEX TFM_DIRS FACES_DIR CSS... --cmap-tool NODE_SCRIPT
  TFM_DIRS: directories holding the .tfm files to add, separated by ":"
  FACES_DIR: the woff2 faces; NODE_SCRIPT decompresses woff2 -> ttf (wawoff2)
"""

import argparse
import base64
import json
import os
import re
import subprocess
import sys
import tempfile

from fontTools.ttLib import TTFont

METRIC_KEY = "JSON.parse('{\"cmss10\":\""
MAP_KEY = "JSON.parse('{\"cmss10\":{\"0\":"

# Fonts whose metrics are added (TeX Live 2023 amsfonts, Euler).
ADD_METRICS = ["eu%s%s" % (s, n) for s in ("fm", "fb", "rm", "rb", "sm", "sb") for n in (5, 6, 7, 8, 9, 10)] + \
              ["euex7", "euex8", "euex9", "euex10", "rsfs5", "rsfs7", "rsfs10"]
# TeX font -> the face (file name without .woff2, and CSS family) when they
# differ: the rsfs faces are our conversion and carry names of their own;
# figures/tikz.js renames font-family="rsfsN" to "skrsfsN" in the SVG.
FACES = {"rsfs5": ("sk-rsfs5", "skrsfs5"), "rsfs7": ("sk-rsfs7", "skrsfs7"), "rsfs10": ("sk-rsfs10", "skrsfs10")}
# Fonts whose glyph maps are completed (metrics already in the table, map partial).
COMPLETE_MAPS = ["lasy5", "lasy6", "lasy7", "lasy8", "lasy9", "lasy10", "lasyb10"]


def table_span(text, key):
    if text.count(key) != 1:
        sys.exit("patch_run_tex: expected one %r, found %d" % (key, text.count(key)))
    start = text.index(key) + len("JSON.parse('")
    end = text.index("')", start)
    body = text[start:end]
    if "\\" in body or "'" in body:
        sys.exit("patch_run_tex: table string has escapes; refusing to edit")
    return start, end, json.loads(body)


def dump(table):
    text = json.dumps(table, separators=(",", ":"), ensure_ascii=True)
    assert "'" not in text and "\\" not in text
    return text


def tfm_codes(data):
    """Character codes present in a TFM (width index non-zero)."""
    lf, lh, bc, ec = (int.from_bytes(data[i:i + 2], "big") for i in (0, 2, 4, 6))
    base = 24 + 4 * lh
    codes = []
    for c in range(bc, ec + 1):
        info = data[base + 4 * (c - bc): base + 4 * (c - bc) + 4]
        if info[0] != 0:
            codes.append(c)
    return codes


def pad_header(data):
    """dvi2html's TFM reader assumes a header of at least 18 words (it reads
    max(18, lh)); TeX allows 2. Pad a short header with zero words (the
    optional coding-scheme and family fields, left empty) and fix lf and lh.
    Only rsfs needs this; TeX reads the padded file the same way."""
    lf, lh = int.from_bytes(data[0:2], "big"), int.from_bytes(data[2:4], "big")
    if lh < 18:
        extra = 18 - lh
        head = (lf + extra).to_bytes(2, "big") + (18).to_bytes(2, "big") + data[4:24]
        data = head + data[24:24 + 4 * lh] + bytes(4 * extra) + data[24 + 4 * lh:]
    # It also reads 7 font parameters unless the coding scheme says math;
    # append zero parameters (extra space 0) to a shorter table.
    lf, np_ = int.from_bytes(data[0:2], "big"), int.from_bytes(data[22:24], "big")
    if np_ < 7:
        extra = 7 - np_
        data = (lf + extra).to_bytes(2, "big") + data[2:22] + (7).to_bytes(2, "big") + data[24:] + bytes(4 * extra)
    assert int.from_bytes(data[0:2], "big") * 4 == len(data)
    return data


def rule(code):
    """BaKoMa's placement of TeX codes, as TikZJax's existing maps use it."""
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


def face_cmap(faces_dir, name, node_script, tmp):
    woff2 = os.path.join(faces_dir, name + ".woff2")
    if not os.path.isfile(woff2):
        return None
    ttf = os.path.join(tmp, name + ".ttf")
    subprocess.run(["node", node_script, "decompress", woff2, ttf], check=True)
    return set(TTFont(ttf).getBestCmap())


def css_faces(paths):
    names = set()
    for p in paths:
        names.update(re.findall(r"font-family:\s*([A-Za-z0-9]+);", open(p, encoding="utf-8").read()))
    return names


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("published")
    ap.add_argument("out")
    ap.add_argument("tfm_dir")
    ap.add_argument("faces_dir")
    ap.add_argument("css", nargs="+")
    ap.add_argument("--cmap-tool", required=True)
    args = ap.parse_args()

    original = open(args.published, encoding="utf-8").read()
    m_start, m_end, metrics = table_span(original, METRIC_KEY)
    g_start, g_end, maps = table_span(original, MAP_KEY)
    assert m_end < g_start, "metric table expected before map table"
    before_metrics, before_maps = dict(metrics), json.loads(json.dumps(maps))
    named = css_faces(args.css)

    tfms = {}
    for tfm_dir in args.tfm_dir.split(":"):
        for root, _, files in os.walk(tfm_dir):
            for f in files:
                if f.endswith(".tfm"):
                    tfms[f[:-4]] = os.path.join(root, f)

    added_metrics, filled = [], {}
    with tempfile.TemporaryDirectory() as tmp:
        for name in ADD_METRICS:
            if name not in tfms:
                sys.exit("patch_run_tex: no TFM for %s in %s" % (name, args.tfm_dir))
            data = pad_header(open(tfms[name], "rb").read())
            encoded = base64.b64encode(data).decode("ascii")
            if name in metrics and metrics[name] != encoded:
                sys.exit("patch_run_tex: %s already has different metrics" % name)
            if name not in metrics:
                metrics[name] = encoded
                added_metrics.append(name)
        for name in ADD_METRICS + COMPLETE_MAPS:
            data = base64.b64decode(metrics[name])
            face_file, family = FACES.get(name, (name, name))
            cmap = face_cmap(args.faces_dir, face_file, args.cmap_tool, tmp)
            if cmap is None or family not in named:
                sys.exit("patch_run_tex: %s has no face named in the CSS" % name)
            entry = maps.setdefault(name, {})
            missing = []
            for code in tfm_codes(data):
                key = str(code)
                if key in entry:
                    continue
                target = rule(code)
                if target in cmap:
                    entry[key] = target
                    filled[name] = filled.get(name, 0) + 1
                else:
                    missing.append(code)
            bad = [k for k, v in entry.items() if v not in cmap]
            if bad and name not in before_maps:
                sys.exit("patch_run_tex: %s map points outside its face: %s" % (name, bad[:5]))
            if missing:
                print("patch_run_tex: %s: %d codes have no glyph in the face (TeX may still use them): %s"
                      % (name, len(missing), missing[:12]))

    # Checks: nothing existing changed; every touched font is complete.
    for name, value in before_metrics.items():
        assert metrics[name] == value, name
    for name, value in before_maps.items():
        for k, v in value.items():
            assert maps[name][k] == v, (name, k)
    for name in ADD_METRICS + COMPLETE_MAPS:
        assert name in metrics and name in maps and maps[name] and FACES.get(name, (name, name))[1] in named, name
    expected_metrics = len(before_metrics) + len([n for n in ADD_METRICS if n not in before_metrics])
    expected_maps = len(before_maps) + len([n for n in ADD_METRICS + COMPLETE_MAPS if n not in before_maps])
    assert len(metrics) == expected_metrics, (len(metrics), expected_metrics)
    assert len(maps) == expected_maps, (len(maps), expected_maps)

    patched = original[:m_start] + dump(metrics) + original[m_end:g_start] + dump(maps) + original[g_end:]
    # Outside the two strings, byte-identical.
    p_m_start, p_m_end, again_metrics = table_span(patched, METRIC_KEY)
    p_g_start, p_g_end, again_maps = table_span(patched, MAP_KEY)
    assert patched[:p_m_start] == original[:m_start]
    assert patched[p_m_end:p_g_start] == original[m_end:g_start]
    assert patched[p_g_end:] == original[g_end:]
    assert again_metrics == metrics and again_maps == maps
    open(args.out, "w", encoding="utf-8").write(patched)
    print("patch_run_tex: metrics %d -> %d (+%s), maps %d -> %d, glyph entries filled: %s; code outside the tables unchanged"
          % (len(before_metrics), len(metrics), ",".join(added_metrics) or "none", len(before_maps), len(maps),
             ", ".join("%s %d" % kv for kv in sorted(filled.items())) or "none"))


if __name__ == "__main__":
    main()
