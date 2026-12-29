"""The road file format. Steddi/Services/Routing/RoadFileFormat.swift reads what this writes."""

import hashlib
import struct
import zlib
from typing import NamedTuple

FORMAT = 1
INDEX_MAGIC = b"SRI1"
PACK_MAGIC = b"SRP1"
DEGREE_UNITS = 10_000_000
CELLS_PER_DEGREE = 100
CELLS_PER_SQUARE = 10
CAMERAS = 4

ENTRY = struct.Struct("<Bii13sQI16s")


class Node(NamedTuple):
    id: int
    lat: int
    lon: int
    tags: tuple = ()


class Way(NamedTuple):
    id: int
    tags: tuple
    nodes: tuple


class Relation(NamedTuple):
    id: int
    tags: tuple
    members: tuple


class Entry(NamedTuple):
    layer: int
    row: int
    column: int
    covered: bytes
    offset: int
    length: int
    check: bytes


MEMBER_TYPES = ("node", "way", "relation")


def varint(value):
    out = bytearray()
    while value > 0x7F:
        out.append(value & 0x7F | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def signed(value):
    return varint(value << 1 if value >= 0 else (-value << 1) - 1)


class Reader:
    def __init__(self, data):
        self.data = data
        self.at = 0

    def varint(self):
        value = shift = 0
        while True:
            byte = self.data[self.at]
            self.at += 1
            value |= (byte & 0x7F) << shift
            if byte < 0x80:
                return value
            shift += 7

    def signed(self):
        value = self.varint()
        return -((value + 1) >> 1) if value & 1 else value >> 1

    def text(self):
        size = self.varint()
        self.at += size
        return self.data[self.at - size:self.at].decode("utf-8")


def encode_block(nodes, ways, relations):
    strings = {}

    def text(value):
        return varint(strings.setdefault(value, len(strings)))

    def tags(pairs):
        return varint(len(pairs)) + b"".join(text(k) + text(v) for k, v in pairs)

    body = bytearray(varint(len(nodes)))
    place = {}
    last_id = last_lat = last_lon = 0
    for index, node in enumerate(nodes):
        place[node.id] = index
        body += signed(node.id - last_id) + signed(node.lat - last_lat) + signed(node.lon - last_lon)
        body += tags(node.tags)
        last_id, last_lat, last_lon = node.id, node.lat, node.lon

    body += varint(len(ways))
    last_id = last_place = 0
    for way in ways:
        body += signed(way.id - last_id) + tags(way.tags) + varint(len(way.nodes))
        last_id = way.id
        for node in way.nodes:
            body += signed(place[node] - last_place)
            last_place = place[node]

    body += varint(len(relations))
    last_id = 0
    for relation in relations:
        body += signed(relation.id - last_id) + tags(relation.tags) + varint(len(relation.members))
        last_id = relation.id
        last_ref = 0
        for kind, ref, role in relation.members:
            body += bytes([MEMBER_TYPES.index(kind)]) + signed(ref - last_ref) + text(role)
            last_ref = ref

    table = bytearray([FORMAT]) + varint(len(strings))
    for value in strings:
        raw = value.encode("utf-8")
        table += varint(len(raw)) + raw
    return bytes(table + body)


def decode_block(data):
    reader = Reader(data)
    if reader.varint() != FORMAT:
        raise ValueError("unknown block format")
    strings = [reader.text() for _ in range(reader.varint())]

    def tags():
        return tuple((strings[reader.varint()], strings[reader.varint()]) for _ in range(reader.varint()))

    nodes = []
    ident = lat = lon = 0
    for _ in range(reader.varint()):
        ident += reader.signed()
        lat += reader.signed()
        lon += reader.signed()
        nodes.append(Node(ident, lat, lon, tags()))

    ways = []
    ident = place = 0
    for _ in range(reader.varint()):
        ident += reader.signed()
        pairs = tags()
        refs = []
        for _ in range(reader.varint()):
            place += reader.signed()
            refs.append(nodes[place].id)
        ways.append(Way(ident, pairs, tuple(refs)))

    relations = []
    ident = 0
    for _ in range(reader.varint()):
        ident += reader.signed()
        pairs = tags()
        members = []
        ref = 0
        for _ in range(reader.varint()):
            kind = MEMBER_TYPES[reader.varint()]
            ref += reader.signed()
            members.append((kind, ref, strings[reader.varint()]))
        relations.append(Relation(ident, pairs, tuple(members)))
    return nodes, ways, relations


def deflate(data):
    packer = zlib.compressobj(9, zlib.DEFLATED, -15)
    return packer.compress(data) + packer.flush()


def inflate(data):
    return zlib.decompress(data, -15)


def check(data):
    return hashlib.sha256(data).digest()[:16]


def covered_bits(cells):
    """`cells` holds (row, column) inside the square, each 0 to 9."""
    bits = bytearray(13)
    for row, column in cells:
        place = row * CELLS_PER_SQUARE + column
        bits[place // 8] |= 1 << (place % 8)
    return bytes(bits)


def encode_index(entries):
    ordered = sorted(entries)
    return INDEX_MAGIC + deflate(struct.pack("<I", len(ordered)) + b"".join(ENTRY.pack(*e) for e in ordered))


def decode_index(data):
    if data[:4] != INDEX_MAGIC:
        raise ValueError("not a road file index")
    raw = inflate(data[4:])
    count, = struct.unpack_from("<I", raw)
    return [Entry(*ENTRY.unpack_from(raw, 4 + i * ENTRY.size)) for i in range(count)]
