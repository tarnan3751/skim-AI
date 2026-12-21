#!/usr/bin/env python3
#
#  make_selftest_pdf.py
#  Skim - Find and Ask
#
#  Writes selftest.pdf, the document the app self-test opens: six pages of
#  distinct, searchable English prose (one topic per page) with a real text
#  layer, so retrieval, the replay server's citations and the citation mapper
#  have something to find. Pure Python, standard library only, deterministic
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
    objects[catalog - 1] = ("<< /Type /Catalog /Pages %d 0 R >>" % pages).encode("ascii")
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
    print("wrote %s (%d bytes, %d pages)" % (path, len(data), len(PAGES)))


if __name__ == "__main__":
    main()
