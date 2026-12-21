#!/usr/bin/env python3
#
#  make_selftest_pdf.py
#  Skim - Find and Ask
#
#  Writes selftest.pdf, the document the app self-test opens: six pages of
#  distinct, searchable English prose (one topic per page) with a real text
#  layer, and a seventh page that is a figure (a bar chart drawn with PDF path
#  operators, with a one-line caption and axis labels: very little text), for
#  the page-image scenarios, and an eighth page with /Rotate 90 and a crop box
#  that does not start at (0,0): a short ferry notice, "TOP" at the displayed
#  top edge and an arrow to the displayed top left corner, so a wrongly
#  rotated, mirrored or cropped rendering is obvious. The six text pages come
#  first and are unchanged, so retrieval, the replay server's citations and the citation mapper
#  have something to find. Round 6: an outline (table of contents) with four
#  top-level entries of two children each, for read_section; its titles are
#  words that appear on no page ("Workshop Trades", ...), so the replay
#  server can tell whether the document map was sent. Pure Python, standard library only, deterministic
#  (same bytes on every run). Standard Helvetica with WinAnsiEncoding, ASCII
#  text only, so PDFKit and other extractors read the text back exactly.
#
#  Usage: python3 make_selftest_pdf.py [output.pdf]
#  (default: selftest.pdf next to this script)
#

import os
import sys
import textwrap

PAGE_WIDTH = 612   # US Letter, points
PAGE_HEIGHT = 792
MARGIN = 72
FONT_SIZE = 11
LEADING = 15
WRAP = 88          # characters per line (Helvetica 11pt fits about 95)

# One topic per page. Each page has a heading line and several paragraphs.
# Distinctive words per page ("lighthouse", "glacier", "bakery", ...) let a
# reader check that retrieval and citations land on the right page.
PAGES = [
    ("Page One: The Lighthouse Keepers of Corran Point",
     ["The lighthouse at Corran Point was built in 1861 to guard the narrow channel between the headland and the Black Skerries. Its lamp burned whale oil for the first twenty years and paraffin after that.",
      "Three keepers lived at the station at any time. Each keeper stood a watch of four hours, trimmed the wicks at dusk and at midnight, and wrote the state of the weather in the station logbook.",
      "The principal keeper was responsible for the stores, the fog signal and the monthly report to the Lighthouse Board. Supplies arrived by boat every second Thursday when the sea allowed it.",
      "In the winter of 1893 the relief boat could not land for six weeks. The keepers rationed their flour and burned driftwood, and the light never failed during that time."]),
    ("Page Two: Glaciers and the Shaping of Valleys",
     ["A glacier is a body of ice that moves under its own weight. Snow that survives the summer is compressed into firn and, over decades, into dense glacial ice.",
      "As a glacier flows it plucks blocks of rock from its bed and drags them along, grinding the valley floor. This abrasion turns a narrow V-shaped river valley into a broad U-shaped trough.",
      "Where a glacier stops advancing it leaves a ridge of debris called a terminal moraine. Lakes often form behind these ridges once the ice has melted away.",
      "Hanging valleys are tributary valleys left high above the main trough. Waterfalls such as those of Yosemite pour from hanging valleys carved during the last ice age."]),
    ("Page Three: Running a Village Bakery",
     ["The bakery on Mill Lane opens at six in the morning, but the work begins at three. The baker shapes the sourdough loaves that were left to rise slowly in the cold room overnight.",
      "A sourdough starter is a culture of wild yeast and lactic acid bacteria. It is fed with equal weights of flour and water every day and kept at about twenty-four degrees Celsius.",
      "Rye bread needs a sour starter because rye flour contains enzymes that would otherwise break down its starch. The acidity keeps the crumb moist and firm.",
      "On Saturdays the bakery sells cinnamon buns, and the queue reaches the post office by half past seven. Anything left at closing time is given to the shelter on Bridge Street."]),
    ("Page Four: The Mechanics of a Pendulum Clock",
     ["A pendulum clock keeps time because the period of a pendulum depends mainly on its length. A pendulum about one metre long beats once per second and is called a seconds pendulum.",
      "The escapement releases the gear train one tooth at a time and gives the pendulum a small push on every swing. The anchor escapement, invented around 1657, made accurate long-case clocks possible.",
      "Temperature changes the length of the pendulum rod. Harrison's gridiron pendulum combined brass and steel rods so that their expansions cancelled out.",
      "The weight that drives the clock must be wound up once a week. As it descends it turns the great wheel, which carries the motion through the train to the hands."]),
    ("Page Five: Migratory Birds and Navigation",
     ["Arctic terns travel from their breeding grounds in the Arctic to the Antarctic and back every year, a round trip of more than seventy thousand kilometres.",
      "Birds navigate with several compasses at once. They use the position of the sun during the day, the rotation of the star field at night, and the Earth's magnetic field in all weathers.",
      "Young birds of many species migrate alone on their first journey, guided by an inherited direction and distance. Experience later lets them correct for wind drift and displacement.",
      "Stopover sites such as estuaries and wetlands let migrating birds rest and refuel. Losing these sites can matter as much to a population as losing its breeding grounds."]),
    ("Page Six: Brewing Tea the Traditional Way",
     ["Green tea is brewed with water well below boiling, around seventy to eighty degrees Celsius, because hotter water draws out bitter catechins from the leaves.",
      "Black tea is fully oxidised before it is dried. It tolerates boiling water and a steeping time of three to five minutes, which gives a stronger, darker cup.",
      "In the gongfu method a small clay pot is packed with leaves and the tea is steeped many times for a few seconds each. Each infusion tastes slightly different from the one before.",
      "Water quality matters as much as the leaves. Soft water with little dissolved mineral content lets the aroma of the tea come through clearly."]),
]


# The outline: (title, first page index, [(child title, page index), ...]).
# No title occurs in any page's text. Top-level ranges: s1 pages 1-2,
# s2 pages 3-4, s3 pages 5-6, s4 pages 7-8 (1-based).
OUTLINE = [
    ("Coastal Watch", 0, [("Keepers of the Light", 0), ("Ice Ages Remembered", 1)]),
    ("Workshop Trades", 2, [("Ovens Before Dawn", 2), ("Escapements and Weights", 3)]),
    ("Field Notes", 4, [("Long Flights", 4), ("Leaf and Water", 5)]),
    ("Plates and Notices", 6, [("Rain Gauge Plate", 6), ("Harbour Timetable", 7)]),
]


def pdf_escape(text):
    return text.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")


def page_lines(title, paragraphs):
    lines = [(title, True), ("", False)]
    for paragraph in paragraphs:
        for line in textwrap.wrap(paragraph, WRAP):
            lines.append((line, False))
        lines.append(("", False))
    return lines


def content_stream(title, paragraphs):
    out = ["BT", "/F1 %d Tf" % FONT_SIZE, "%d TL" % LEADING,
           "%d %d Td" % (MARGIN, PAGE_HEIGHT - MARGIN)]
    for line, is_title in page_lines(title, paragraphs):
        if is_title:
            out.append("/F2 14 Tf")
            out.append("(%s) Tj" % pdf_escape(line))
            out.append("/F1 %d Tf" % FONT_SIZE)
            out.append("T*")
        elif line:
            out.append("(%s) Tj T*" % pdf_escape(line))
        else:
            out.append("T*")
    out.append("ET")
    return ("\n".join(out) + "\n").encode("ascii")


# Page seven: a bar chart of monthly rainfall, mostly vector graphics.
FIGURE_CAPTION = "Figure 1: Monthly rainfall at Kestrel Bay, in millimetres."
RAINFALL = [92, 71, 64, 48, 35, 22, 18, 30, 66, 118, 160, 131]   # Jan..Dec, mm
MONTHS = "JFMAMJJASOND"


def figure_stream():
    left, bottom, width, height = 126, 300, 360, 300   # plot area
    scale = height / 175.0                             # mm -> points
    slot = width / 12.0
    out = ["q", "0.6 w", "0 0 0 RG",
           # axes
           "%d %d m %d %d l S" % (left, bottom, left, bottom + height),
           "%d %d m %d %d l S" % (left, bottom, left + width, bottom)]
    # grid lines every 50 mm
    out.append("0.85 0.85 0.85 RG")
    for mm in (50, 100, 150):
        y = bottom + mm * scale
        out.append("%d %.1f m %d %.1f l S" % (left + 1, y, left + width, y))
    # bars, the wettest month darker
    for i, mm in enumerate(RAINFALL):
        x = left + i * slot + slot * 0.2
        colour = "0.15 0.35 0.65" if mm == max(RAINFALL) else "0.45 0.65 0.85"
        out.append("%s rg %.1f %d %.1f %.1f re f" % (colour, x, bottom, slot * 0.6, mm * scale))
    out.append("Q")
    # text: axis labels and the caption only
    out += ["BT", "0 0 0 rg", "/F1 9 Tf"]
    for mm in (0, 50, 100, 150):
        out.append("1 0 0 1 %d %.1f Tm (%d) Tj" % (left - 22, bottom + mm * scale - 3, mm))
    for i, letter in enumerate(MONTHS):
        out.append("1 0 0 1 %.1f %d Tm (%s) Tj" % (left + i * slot + slot * 0.4, bottom - 14, letter))
    out.append("/F2 11 Tf")
    out.append("1 0 0 1 %d %d Tm (%s) Tj" % (left, bottom - 44, pdf_escape(FIGURE_CAPTION)))
    out.append("ET")
    return ("\n".join(out) + "\n").encode("ascii")


# Page eight: shown landscape (/Rotate 90 turns it clockwise for display).
# Its words appear on no other page and in no other self-test question.
ROTATED_TITLE = "Quillon Ferry Notice"
ROTATED_LINE = "The Quillon ferry leaves the north jetty at quarter past every hour."
ROTATED_CROP = (36, 36, 576, 756)   # x0 y0 x1 y1, inside the 612 x 792 media box


def rotated_stream():
    x0, y0, x1, y1 = ROTATED_CROP
    # With /Rotate 90 the unrotated left edge (small x) is shown at the top,
    # small y at the left, and +y points right: text runs along +y with the
    # matrix [0 1 -1 0], its glyphs' tops toward small x.
    mid_y = (y0 + y1) / 2.0
    out = ["q",
           # red bars outside the crop box: they must never show
           "1 0 0 rg 0 0 %d %d re f %d 0 %d %d re f" % (x0, 792, x1, 612 - x1, 792),
           # a border 8 pt inside the crop box
           "0 0 0 RG 2 w %d %d %d %d re S" % (x0 + 8, y0 + 8, x1 - x0 - 16, y1 - y0 - 16),
           # an arrow from the middle to the displayed top left corner (x0, y0)
           "0.1 0.4 0.8 RG 6 w %d %.1f m %d %d l S" % (x0 + 190, mid_y, x0 + 60, y0 + 60),
           "0.1 0.4 0.8 rg %d %d m %d %d l %d %d l h f" % (x0 + 28, y0 + 28, x0 + 92, y0 + 52, x0 + 52, y0 + 92),
           "Q",
           "BT", "0 0 0 rg",
           "/F2 28 Tf 0 1 -1 0 %d %.1f Tm (TOP) Tj" % (x0 + 50, mid_y - 30),
           "/F2 16 Tf 0 1 -1 0 %d %d Tm (TOP LEFT) Tj" % (x0 + 118, y0 + 40),
           "/F2 20 Tf 0 1 -1 0 %d %d Tm (%s) Tj" % (x0 + 230, y0 + 140, pdf_escape(ROTATED_TITLE)),
           "/F1 14 Tf 0 1 -1 0 %d %d Tm (%s) Tj" % (x0 + 270, y0 + 140, pdf_escape(ROTATED_LINE)),
           "ET"]
    return ("\n".join(out) + "\n").encode("ascii")


def build_pdf():
    objects = []  # index i holds object number i + 1

    def add(body):
        objects.append(body)
        return len(objects)

    catalog = add(None)
    pages = add(None)
    font_regular = add(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    font_bold = add(b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>")
    page_ids = []
    for title, paragraphs in PAGES:
        stream = content_stream(title, paragraphs)
        content = add(b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"endstream")
        page = add(("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 %d %d] "
                    "/Resources << /Font << /F1 %d 0 R /F2 %d 0 R >> >> /Contents %d 0 R >>"
                    % (pages, PAGE_WIDTH, PAGE_HEIGHT, font_regular, font_bold, content)).encode("ascii"))
        page_ids.append(page)
    stream = figure_stream()
    content = add(b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"endstream")
    page = add(("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 %d %d] "
                "/Resources << /Font << /F1 %d 0 R /F2 %d 0 R >> >> /Contents %d 0 R >>"
                % (pages, PAGE_WIDTH, PAGE_HEIGHT, font_regular, font_bold, content)).encode("ascii"))
    page_ids.append(page)
    stream = rotated_stream()
    content = add(b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"endstream")
    page = add(("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 %d %d] /CropBox [%d %d %d %d] /Rotate 90 "
                "/Resources << /Font << /F1 %d 0 R /F2 %d 0 R >> >> /Contents %d 0 R >>"
                % ((pages, PAGE_WIDTH, PAGE_HEIGHT) + ROTATED_CROP + (font_regular, font_bold, content))).encode("ascii"))
    page_ids.append(page)
    # the outline: every entry open, each pointing at its page with /Fit
    outlines = add(None)
    top_ids = [add(None) for _ in OUTLINE]
    child_ids = [[add(None) for _ in children] for _, _, children in OUTLINE]
    for i, (title, page_index, children) in enumerate(OUTLINE):
        fields = ["/Title (%s)" % pdf_escape(title), "/Parent %d 0 R" % outlines,
                  "/Dest [%d 0 R /Fit]" % page_ids[page_index]]
        if i > 0:
            fields.append("/Prev %d 0 R" % top_ids[i - 1])
        if i < len(OUTLINE) - 1:
            fields.append("/Next %d 0 R" % top_ids[i + 1])
        if children:
            fields += ["/First %d 0 R" % child_ids[i][0], "/Last %d 0 R" % child_ids[i][-1], "/Count %d" % len(children)]
        objects[top_ids[i] - 1] = ("<< %s >>" % " ".join(fields)).encode("ascii")
        for j, (child_title, child_page) in enumerate(children):
            cf = ["/Title (%s)" % pdf_escape(child_title), "/Parent %d 0 R" % top_ids[i],
                  "/Dest [%d 0 R /Fit]" % page_ids[child_page]]
            if j > 0:
                cf.append("/Prev %d 0 R" % child_ids[i][j - 1])
            if j < len(children) - 1:
                cf.append("/Next %d 0 R" % child_ids[i][j + 1])
            objects[child_ids[i][j] - 1] = ("<< %s >>" % " ".join(cf)).encode("ascii")
    visible = len(OUTLINE) + sum(len(c) for _, _, c in OUTLINE)
    objects[outlines - 1] = ("<< /Type /Outlines /First %d 0 R /Last %d 0 R /Count %d >>"
                             % (top_ids[0], top_ids[-1], visible)).encode("ascii")
    objects[catalog - 1] = ("<< /Type /Catalog /Pages %d 0 R /Outlines %d 0 R >>" % (pages, outlines)).encode("ascii")
    objects[pages - 1] = ("<< /Type /Pages /Kids [%s] /Count %d >>"
                          % (" ".join("%d 0 R" % p for p in page_ids), len(page_ids))).encode("ascii")
    info = add(b"<< /Title (Find and Ask self-test document) /Producer (make_selftest_pdf.py) >>")

    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for number, body in enumerate(objects, start=1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    for offset in offsets:
        out += b"%010d 00000 n \n" % offset
    out += (b"trailer\n<< /Size %d /Root %d 0 R /Info %d 0 R >>\nstartxref\n%d\n%%%%EOF\n"
            % (len(objects) + 1, catalog, info, xref))
    return bytes(out)


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.abspath(__file__)), "selftest.pdf")
    data = build_pdf()
    with open(path, "wb") as f:
        f.write(data)
    print("wrote %s (%d bytes, %d pages)" % (path, len(data), len(PAGES) + 2))


if __name__ == "__main__":
    main()
