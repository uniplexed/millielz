# SPDX-License-Identifier: MIT

"""The logo: Millie, a dog, with a zipped folder. python tools/make_logo.py OUT.svg|OUT.png

Drawn as text, one character a pixel. Millie is NeoMillie's, in her colours. Outside the drawing stays transparent and
a line is drawn around it, so the logo reads on a light or a dark page. A .png is 640 pixels wide."""
import struct
import sys
import zlib

SIZE = 40        # the canvas: Millie is 36 x 36, at (2, 2)
LINE = "#2b2320"
# "#" fur, "+" and "-" ears, "o" an eye, "*" its glint, "n" nose and mouth, "h" harness, "t" tongue; the folder: "f" its
# front, "b" its tab and back, "k" its line, "z" the zip's teeth, "s" the tape under them, "p" the zip's pull
COLOUR = {"#": "#fbf4e6", "+": "#c9a578", "-": "#a8855c", "o": LINE, "*": "#ffffff", "n": LINE, "h": "#3a3a44",
          "t": "#e8818f", "f": "#f2b84b", "b": "#d9942e", "k": LINE, "z": "#e9eef2", "s": "#5b6670", "p": "#4a90d9"}
MILLIE = [
    "....................................",
    "....................................",
    "..............#..##..#..............",
    ".............#.######.#.............",
    ".......++....##########....++.......",
    ".....+++++.##############.+++++.....",
    "....++++++################++++++....",
    "....+++++##################+++++....",
    "...++++++##################++++++...",
    "...+++-+####################++-++...",
    "...+++-+####################++-++...",
    "...+++-+###oooo######oooo###++-++...",
    "...+++++###o*oo######o*oo###+++++...",
    "...++-+####oooo######oooo####++-+...",
    "...++-++###oooo######oooo###+++-+...",
    "...++-++###oooo######oooo###+++-+...",
    "...+++++#########nn#########+++++...",
    "..+++-+#########nnnn#########++-++..",
    ".++++-+#########nnnn#########++-+++.",
    ".++++-+##########nn##########++-+++.",
    ".++++++#######n##nn##n#######++++++.",
    "..++-++########n####n########+++-+..",
    "...+-++#########nnnn#########+++-...",
    ".....+...########tt########...+.....",
    ".................tt.................",
    "............############............",
    "..........hh############hh..........",
    "........###hh##########hh###........",
    ".......#####hh########hh#####.......",
    "......#######hh######hh#######......",
    "......########hh####hh########......",
    "......#########hh##hh#########......",
    "......########hhhhhhhh########......",
    "......########hhhhhhhh########......",
    "......########hhhhhhhh########......",
    ".......##########hh##########.......",
]
# The folder and the paws that hold it, centred on her, with their top left at (AT_X, AT_Y); "/" keeps Millie's pixel
AT_X, AT_Y = 9, 26
FOLDER = [
    "///kkkkk//////////////",
    "//kbbbbbkkkkkkkkkkkk//",
    "//kbbbbbbbbbbbbbbbbk//",
    "//kkkkkkkkkkkkkkkkkk//",
    "//kzszszszszszszszsk//",
    "//kszszszszszszszszk//",
    "/kkkkkkkkkppkkkkkkkkk/",
    "k####kfffkppkfffk####k",
    "k####kffkppppkffk####k",
    "k#k##kffkpkkpkffk##k#k",
    "/kkkkfffkppppkfffkkkk/",
    "//kbbbbbbkkkkbbbbbbk//",
]


def pixels():
    rows = [list(r.center(SIZE, ".")) for r in [""] * 2 + MILLIE + [""] * 2]
    for j, row in enumerate(FOLDER):
        for i, c in enumerate(row):
            if c != "/":
                rows[AT_Y + j][AT_X + i] = c
    # off pixels the edge can reach are outside; any other is inside her, so it is fur
    out, todo = set(), [(x, y) for y in range(-1, SIZE + 1) for x in range(-1, SIZE + 1) if not (0 <= x < SIZE and 0 <= y < SIZE)]
    seen = set(todo)
    while todo:
        x, y = todo.pop()
        for p in ((x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)):
            if p not in seen and 0 <= p[0] < SIZE and 0 <= p[1] < SIZE and rows[p[1]][p[0]] == ".":
                seen.add(p)
                out.add(p)
                todo.append(p)

    def colour(x, y):
        if (x, y) not in out:
            return COLOUR.get(rows[y][x], COLOUR["#"])
        near = ((x + a, y + b) for a in (-1, 0, 1) for b in (-1, 0, 1))
        return LINE if any(0 <= i < SIZE and 0 <= j < SIZE and (i, j) not in out for i, j in near) else None
    return [[colour(x, y) for x in range(SIZE)] for y in range(SIZE)]


def svg():
    runs = []
    for y, row in enumerate(pixels()):
        x = 0
        while x < SIZE:
            w = 1
            while x + w < SIZE and row[x + w] == row[x]:
                w += 1
            if row[x]:
                runs.append(f'<rect x="{x}" y="{y}" width="{w}" height="1" fill="{row[x]}"/>')
            x += w
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {SIZE} {SIZE}" width="288" height="288" '
            f'shape-rendering="crispEdges" role="img" aria-label="MillieLZ"><title>MillieLZ</title>'
            + "".join(runs) + "</svg>\n").encode("ascii")


def png(scale=16):
    raw = b""
    for row in pixels():
        line = b"".join((bytes.fromhex(c[1:]) + b"\xff" if c else bytes(4)) * scale for c in row)
        raw += (b"\0" + line) * scale

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    n = SIZE * scale
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", n, n, 8, 6, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1][-4:] not in (".svg", ".png"):
        sys.exit(__doc__)
    assert len(MILLIE) == 36 and all(len(r) == 36 for r in MILLIE) and len({len(r) for r in FOLDER}) == 1
    with open(sys.argv[1], "wb") as f:
        f.write(svg() if sys.argv[1].endswith(".svg") else png())
