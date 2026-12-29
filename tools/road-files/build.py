"""Turns one OpenStreetMap extract into a pack of road blocks, an index and a manifest entry."""

import argparse
import hashlib
import json
import math
import re
import sys
from collections import defaultdict
from pathlib import Path

import numpy as np
import osmium

import roadfile
from roadfile import CELLS_PER_DEGREE, CELLS_PER_SQUARE, DEGREE_UNITS, Entry, Node, Relation, Way

SQUARE_UNITS = DEGREE_UNITS * CELLS_PER_SQUARE // CELLS_PER_DEGREE
CELL_UNITS = DEGREE_UNITS // CELLS_PER_DEGREE

# The four road tiers match RoadTier in RoadTiles.swift.
ARTERIAL, CONNECTOR, LOCAL, DOORSTEP = range(4)
LAYER_NAMES = ("arterial", "connector", "local", "doorstep", "cameras")
HIGHWAY_LAYER = {
    **{kind + link: ARTERIAL for kind in ("motorway", "trunk", "primary") for link in ("", "_link")},
    **{kind + link: CONNECTOR for kind in ("secondary", "tertiary") for link in ("", "_link")},
    **{kind: LOCAL for kind in ("unclassified", "residential", "living_street", "service")},
}
DOORSTEP_SERVICE = {"driveway", "parking_aisle", "drive-through"}

ACCESS_KEYS = ("motorcar", "motor_vehicle", "vehicle", "access")
KEEP = {
    "highway", "service", "name", "ref", "exit_to", "junction", "oneway", "oneway:conditional", "hov",
    "maxspeed", "maxspeed:forward", "maxspeed:backward", "lanes", "lanes:forward", "lanes:backward",
    "turn:lanes", "turn:lanes:forward", "turn:lanes:backward", "tunnel", "bridge", "toll",
    "traffic_signals", "traffic_signals:direction", "direction", "barrier",
    "type", "except", "enforcement", "speed_camera",
    *ACCESS_KEYS, *(key + ":conditional" for key in ACCESS_KEYS),
    *(key + end for key in ("destination", "destination:ref", "destination:street", "junction:ref")
      for end in ("", ":forward", ":backward")),
    *(base + end for base in ("restriction", "restriction:motorcar", "restriction:motor_vehicle")
      for end in ("", ":conditional")),
}


def layer_of(tags):
    layer = HIGHWAY_LAYER.get(tags.get("highway"))
    service = tags.get("service")
    if layer != LOCAL or service is None:
        return layer
    if service in DOORSTEP_SERVICE:
        return DOORSTEP if tags["highway"] == "service" else None
    return None if service == "emergency_access" else LOCAL


def is_camera(tags):
    return tags.get("highway") == "speed_camera" or "enforcement" in tags


def kept(tags):
    return tuple(sorted((sys.intern(k), sys.intern(v)) for k, v in tags.items() if k in KEEP))


# MARK: reading


class Roads:
    def __init__(self):
        self.ways = []
        self.layers = []
        self.restrictions = []
        self.enforcements = []
        self.node_tags = {}
        self.cameras = []
        self.ids = np.empty(0, np.int64)
        self.lats = np.empty(0, np.int32)
        self.lons = np.empty(0, np.int32)

    def index_of(self, ids):
        """Positions of the ids that are in the extract."""
        ids = np.asarray(ids, np.int64)
        if not len(self.ids):
            return np.empty(0, np.int64)
        places = np.searchsorted(self.ids, ids)
        places[places == len(self.ids)] = 0
        return places[self.ids[places] == ids]


def read(path):
    """`path` is an extract already cut down to roads, restrictions and cameras."""
    roads = Roads()
    ids, lats, lons = [], [], []
    for item in osmium.FileProcessor(str(path)):
        if item.is_node():
            if not item.location.valid():
                continue
            ids.append(item.id)
            lats.append(round(item.location.lat * DEGREE_UNITS))
            lons.append(round(item.location.lon * DEGREE_UNITS))
            if len(item.tags):
                tags = kept(dict(item.tags))
                if tags:
                    roads.node_tags[item.id] = tags
                    if is_camera(dict(tags)):
                        roads.cameras.append(item.id)
        elif item.is_way():
            tags = dict(item.tags)
            layer = layer_of(tags)
            if layer is not None:
                roads.ways.append(Way(item.id, kept(tags), tuple(node.ref for node in item.nodes)))
                roads.layers.append(layer)
        elif item.is_relation():
            tags = dict(item.tags)
            kind = tags.get("type")
            if kind not in ("restriction", "enforcement"):
                continue
            relation = Relation(item.id, kept(tags), tuple(
                ({"n": "node", "w": "way", "r": "relation"}[m.type], m.ref, m.role) for m in item.members
            ))
            (roads.restrictions if kind == "restriction" else roads.enforcements).append(relation)

    order = np.argsort(np.array(ids, np.int64), kind="stable")
    roads.ids = np.array(ids, np.int64)[order]
    roads.lats = np.array(lats, np.int32)[order]
    roads.lons = np.array(lons, np.int32)[order]
    return roads


def read_polygon(path):
    """Rings of an extract's boundary file as (is_hole, [(lon, lat), ...])."""
    rings, ring = [], None
    for line in Path(path).read_text().splitlines()[1:]:
        words = line.split()
        if not words:
            continue
        if words[0] == "END":
            if ring is None:
                break
            rings.append(ring)
            ring = None
        elif ring is None:
            ring = (words[0].startswith("!"), [])
        else:
            ring[1].append((float(words[0]), float(words[1])))
    if not rings:
        raise ValueError("the boundary file has no rings")
    return rings


# MARK: coverage


def covered_cells(rings):
    """0.01 degree cells wholly inside the boundary; roads are missing in the ones it cuts."""
    scaled = [[(x * CELLS_PER_DEGREE, y * CELLS_PER_DEGREE) for x, y in points] for _, points in rings]
    cut = set()
    crossings = defaultdict(list)
    for points in scaled:
        for (x0, y0), (x1, y1) in zip(points, points[1:] + points[:1]):
            if (x0, y0) == (x1, y1):
                continue
            low, high = sorted(((y0, x0), (y1, x1)))
            for row in range(math.floor(low[0]), math.floor(high[0]) + 1):
                if high[0] == low[0]:
                    left, right = sorted((x0, x1))
                else:
                    slope = (high[1] - low[1]) / (high[0] - low[0])
                    a = low[1] + slope * (max(low[0], row) - low[0])
                    b = low[1] + slope * (min(high[0], row + 1) - low[0])
                    left, right = sorted((a, b))
                    middle = row + 0.5
                    if low[0] <= middle < high[0]:
                        crossings[row].append(low[1] + slope * (middle - low[0]))
                cut.update((row, column) for column in range(math.floor(left), math.floor(right) + 1))
    cells = set()
    for row, edges in crossings.items():
        edges.sort()
        for left, right in zip(edges[::2], edges[1::2]):
            for column in range(math.ceil(left - 0.5), math.floor(right - 0.5) + 1):
                if (row, column) not in cut:
                    cells.add((row, column))
    return cells


def squares_along(lats, lons):
    """0.1 degree squares that a line's pieces could touch."""
    if len(lats) == 1:
        return {(int(lats[0]) // SQUARE_UNITS, int(lons[0]) // SQUARE_UNITS)}
    rows, columns = lats // SQUARE_UNITS, lons // SQUARE_UNITS
    found = set(zip(rows.tolist(), columns.tolist()))
    for i in np.nonzero((rows[1:] != rows[:-1]) & (columns[1:] != columns[:-1]))[0]:
        found |= {(int(rows[i]), int(columns[i + 1])), (int(rows[i + 1]), int(columns[i]))}
    # One long straight piece can pass over whole squares.
    for i in np.nonzero((abs(rows[1:] - rows[:-1]) > 1) | (abs(columns[1:] - columns[:-1]) > 1))[0]:
        for row in range(min(rows[i], rows[i + 1]), max(rows[i], rows[i + 1]) + 1):
            for column in range(min(columns[i], columns[i + 1]), max(columns[i], columns[i + 1]) + 1):
                found.add((int(row), int(column)))
    return found


# MARK: building


def build(roads, rings, pack_path):
    squares = defaultdict(set)
    for row, column in covered_cells(rings):
        square = (row // CELLS_PER_SQUARE, column // CELLS_PER_SQUARE)
        squares[square].add((row % CELLS_PER_SQUARE, column % CELLS_PER_SQUARE))
    if not squares:
        raise ValueError("the boundary covers nothing")

    content = defaultdict(lambda: ([], [], []))
    way_blocks = defaultdict(list)
    ways = {}
    for way, layer in zip(roads.ways, roads.layers):
        places = roads.index_of(way.nodes)
        if len(places) < 2:
            continue
        ways[way.id] = way._replace(nodes=tuple(roads.ids[places].tolist()))
        for square in squares_along(roads.lats[places], roads.lons[places]):
            if square in squares:
                content[layer, square][1].append(way.id)
                way_blocks[way.id].append((layer, square))
    for relation in roads.restrictions:
        blocks = {b for kind, ref, _ in relation.members if kind == "way" for b in way_blocks.get(ref, ())}
        for block in blocks:
            content[block][2].append(relation)

    def add_camera(ids, relation=None):
        places = roads.index_of(ids)
        for place in places:
            square = (int(roads.lats[place]) // SQUARE_UNITS, int(roads.lons[place]) // SQUARE_UNITS)
            if square not in squares:
                continue
            nodes, _, relations = content[roadfile.CAMERAS, square]
            nodes.extend(roads.ids[places].tolist())
            if relation is not None and relation not in relations:
                relations.append(relation)

    for camera in roads.cameras:
        add_camera([camera])
    for relation in roads.enforcements:
        add_camera([ref for kind, ref, _ in relation.members if kind == "node"], relation)

    sizes = [0] * len(LAYER_NAMES)
    entries = []
    with open(pack_path, "wb") as pack:
        pack.write(roadfile.PACK_MAGIC)
        # A trip reads the two sparse layers over a wide band, so they sit together.
        keys = [(layer >= LOCAL, square, layer) for square in squares for layer in range(len(LAYER_NAMES))]
        for _, square, layer in sorted(keys):
            covered = roadfile.covered_bits(squares[square])
            camera_nodes, way_ids, relations = content.get((layer, square), ((), (), ()))
            if not way_ids and not camera_nodes:
                entries.append(Entry(layer, *square, covered, 0, 0, bytes(16)))
                continue
            order = dict.fromkeys(camera_nodes)
            chosen = [ways[ident] for ident in way_ids]
            for way in chosen:
                order.update(dict.fromkeys(way.nodes))
            places = roads.index_of(list(order))
            nodes = [
                Node(ident, lat, lon, roads.node_tags.get(ident, ()))
                for ident, lat, lon in zip(
                    roads.ids[places].tolist(), roads.lats[places].tolist(), roads.lons[places].tolist()
                )
            ]
            block = roadfile.deflate(roadfile.encode_block(nodes, chosen, relations))
            entries.append(Entry(layer, *square, covered, pack.tell(), len(block), roadfile.check(block)))
            pack.write(block)
            sizes[layer] += len(block)
    return entries, sizes


def verify(entries, pack_path):
    """Reads every block back, so a pack that can't be read is never kept."""
    ways = 0
    with open(pack_path, "rb") as pack:
        for entry in entries:
            if not entry.length:
                continue
            pack.seek(entry.offset)
            block = pack.read(entry.length)
            if roadfile.check(block) != entry.check:
                raise ValueError("a block does not match its checksum")
            ways += len(roadfile.decode_block(roadfile.inflate(block))[1])
    if not ways:
        raise ValueError("the pack holds no roads")
    return ways


def digest(path):
    with open(path, "rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("roads", type=Path)
    parser.add_argument("polygon", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--region", required=True, help="the name the manifest lists it under")
    parser.add_argument("--data-date", required=True, help="date of the OpenStreetMap data, YYYY-MM-DD")
    parser.add_argument("--source-bytes", type=int, default=0)
    options = parser.parse_args()
    if not re.fullmatch(r"\d{4}-\d\d-\d\d", options.data_date):
        parser.error("--data-date must be YYYY-MM-DD")
    options.output.mkdir(parents=True, exist_ok=True)

    rings = read_polygon(options.polygon)
    roads = read(options.roads)
    draft = options.output / "draft"
    entries, sizes = build(roads, rings, draft)
    ways = verify(entries, draft)

    # Files are named by content, so a phone never pairs an index with another version's pack.
    pack_digest = digest(draft)
    stem = f"{options.data_date}-{pack_digest[:16]}"
    pack = draft.rename(options.output / f"{stem}.roads")
    index = options.output / f"{stem}.index"
    index.write_bytes(roadfile.encode_index(entries))

    rows = [e.row for e in entries]
    columns = [e.column for e in entries]
    scale = CELLS_PER_DEGREE // CELLS_PER_SQUARE
    region = {
        "region": options.region,
        "south": min(rows) / scale, "west": min(columns) / scale,
        "north": (max(rows) + 1) / scale, "east": (max(columns) + 1) / scale,
        "dataDate": options.data_date,
        "pack": {"file": pack.name, "bytes": pack.stat().st_size, "sha256": pack_digest},
        "index": {"file": index.name, "bytes": index.stat().st_size, "sha256": digest(index)},
    }
    (options.output / f"{stem}.region.json").write_text(json.dumps(region, indent=1) + "\n")

    def megabytes(count):
        return f"{count / 1e6:.2f} MB"

    print("| Part | Blocks with data | Size |\n|---|---:|---:|")
    for layer, name in enumerate(LAYER_NAMES):
        blocks = sum(1 for e in entries if e.layer == layer and e.length)
        print(f"| {name} | {blocks} | {megabytes(sizes[layer])} |")
    print(f"| index | {len(entries)} listed | {megabytes(index.stat().st_size)} |")
    print(f"| **total** | | **{megabytes(pack.stat().st_size + index.stat().st_size)}** |")
    if options.source_bytes:
        print(f"| source extract | | {megabytes(options.source_bytes)} |")
    largest = max(e.length for e in entries)
    print(f"\n{len(roads.ways)} roads, {ways} counting each block, {len(roads.restrictions)} turn restrictions, "
          f"{len(roads.cameras)} cameras. Largest block {largest / 1e3:.0f} KB.")


if __name__ == "__main__":
    main()
