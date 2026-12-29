"""Makes the outlines kept here from the Census Bureau's state boundaries. Needs shapely 2.

The boundaries are tl_2025_us_state.zip from https://www2.census.gov/geo/tiger/TIGER2025/STATE/.
Usage: make-outlines.py tl_2025_us_state.zip
"""

import struct
import sys
import zipfile
from pathlib import Path

from shapely import box, make_valid, set_precision, union_all
from shapely.geometry import Polygon

NOT_STATES = {"AS", "GU", "MP", "PR", "VI"}
# A cell on a state line must lie wholly inside at least one outline, and a cell's diagonal is
# 0.0142 degrees.
STATE_MARGIN, STATE_DETAIL = 0.03, 0.005
# The cut keeps more than any outline, so roads run on past the outer border.
CUT_MARGIN, CUT_DETAIL = 0.13, 0.02
WORLD = box(-180, -90, 180, 90)


def states(path):
    with zipfile.ZipFile(path) as archive:
        stem = next(name[:-4] for name in archive.namelist() if name.endswith(".shp"))
        shapes, table = archive.read(stem + ".shp"), archive.read(stem + ".dbf")
    fields, at, start = {}, 32, 1
    while table[at] != 0x0D:
        name = table[at:at + 11].split(b"\0")[0].decode()
        fields[name] = (start, start + table[at + 16])
        start += table[at + 16]
        at += 32
    header, width = struct.unpack_from("<HH", table, 8)
    place, row = 100, 0
    while place < len(shapes):
        words, = struct.unpack_from(">i", shapes, place + 4)
        parts, points = struct.unpack_from("<ii", shapes, place + 8 + 36)
        starts = [*struct.unpack_from(f"<{parts}i", shapes, place + 8 + 44), points]
        flat = struct.unpack_from(f"<{points * 2}d", shapes, place + 8 + 44 + 4 * parts)
        rings = [list(zip(flat[a * 2:b * 2:2], flat[a * 2 + 1:b * 2:2])) for a, b in zip(starts, starts[1:])]
        shape = make_valid(Polygon())
        for ring in rings:
            shape = shape.symmetric_difference(make_valid(Polygon(ring)))
        record = table[header + row * width:]
        yield (*(record[slice(*fields[f])].decode().strip() for f in ("STUSPS", "NAME")), shape)
        place += 8 + words * 2
        row += 1


def widened(shape, margin, detail):
    wide = shape.buffer(margin, quad_segs=4)
    filled = union_all([Polygon(part.exterior) for part in getattr(wide, "geoms", [wide])])
    return set_precision(filled.simplify(detail).intersection(WORLD), 0.0001)


def write(path, name, shape):
    lines = [name]
    for count, polygon in enumerate(getattr(shape, "geoms", [shape]), 1):
        lines += [str(count), *(f"   {x:.4f}   {y:.4f}" for x, y in polygon.exterior.coords), "END"]
    path.write_text("\n".join([*lines, "END", ""]), encoding="ascii", newline="\n")


def main():
    folder = Path(__file__).resolve().parent / "outlines"
    everything = []
    for code, name, shape in states(sys.argv[1]):
        if code in NOT_STATES:
            continue
        slug = name.lower().replace(" ", "-")
        write(folder / f"{slug}.poly", slug, widened(shape, STATE_MARGIN, STATE_DETAIL))
        everything.append(shape.simplify(0.002))
    write(folder.parent / "united-states.poly", "united-states",
          widened(union_all(everything), CUT_MARGIN, CUT_DETAIL))


if __name__ == "__main__":
    main()
