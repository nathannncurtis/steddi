import json
import re
from datetime import datetime, timezone
from pathlib import Path

import pytest

import build
import manifest
import roadfile
from roadfile import Node, Relation, Way

REPO = Path(__file__).resolve().parents[2]

# RoadFilesTests.swift reads the same bytes.
SAMPLE = (
    "0106" "07686967687761790b7265736964656e7469616c0474797065" "0b7265737472696374696f6e0466726f6d03766961"
    "02" "14283b00" "040a0000"
    "01" "0a010001" "020002"
    "01" "0e010203" "02010a04000e05"
)
SAMPLE_CONTENT = (
    [Node(10, 20, -30), Node(12, 25, -30)],
    [Way(5, (("highway", "residential"),), (10, 12))],
    [Relation(7, (("type", "restriction"),), (("way", 5, "from"), ("node", 12, "via")))],
)

# An invented town at 39.05 N, 98.05 W in a square area with the corner cut off.
AREA = """area
1
   -98.20   39.00
   -97.90   39.00
   -97.90   39.30
   -98.10   39.30
   -98.20   39.20
   -98.20   39.00
END
END
"""
TOWN = """<?xml version="1.0"?>
<osm version="0.6" generator="test">
 <node id="1" lat="39.05" lon="-98.05" version="1"/>
 <node id="2" lat="39.05" lon="-98.04" version="1"><tag k="highway" v="traffic_signals"/><tag k="note" v="x"/></node>
 <node id="3" lat="39.05" lon="-97.95" version="1"/>
 <node id="4" lat="39.06" lon="-98.04" version="1"/>
 <node id="5" lat="39.0601" lon="-98.04" version="1"/>
 <node id="6" lat="39.052" lon="-98.045" version="1"><tag k="highway" v="speed_camera"/><tag k="direction" v="90"/></node>
 <node id="7" lat="39.15" lon="-98.05" version="1"><tag k="man_made" v="surveillance"/></node>
 <way id="100" version="1"><nd ref="1"/><nd ref="2"/><nd ref="3"/><tag k="highway" v="primary"/><tag k="maxspeed" v="45 mph"/><tag k="surface" v="asphalt"/></way>
 <way id="101" version="1"><nd ref="2"/><nd ref="4"/><tag k="highway" v="residential"/><tag k="name" v="Elm Street"/></way>
 <way id="102" version="1"><nd ref="4"/><nd ref="5"/><tag k="highway" v="service"/><tag k="service" v="driveway"/></way>
 <way id="103" version="1"><nd ref="1"/><nd ref="4"/><tag k="highway" v="footway"/></way>
 <relation id="200" version="1"><member type="way" ref="100" role="from"/><member type="node" ref="2" role="via"/><member type="way" ref="101" role="to"/><tag k="type" v="restriction"/><tag k="restriction" v="no_left_turn"/></relation>
 <relation id="201" version="1"><member type="node" ref="7" role="device"/><member type="node" ref="1" role="from"/><tag k="type" v="enforcement"/><tag k="enforcement" v="traffic_signals"/></relation>
</osm>
"""


@pytest.fixture
def town(tmp_path):
    source, polygon, pack = tmp_path / "town.osm", tmp_path / "area.poly", tmp_path / "pack"
    source.write_text(TOWN)
    polygon.write_text(AREA)
    entries, _ = build.build(build.read(source), build.read_polygon(polygon), pack)
    data = pack.read_bytes()
    blocks = {
        (e.layer, e.row, e.column): roadfile.decode_block(roadfile.inflate(data[e.offset:e.offset + e.length]))
        for e in entries if e.length
    }
    return entries, blocks, pack


def test_the_bytes_the_app_reads():
    assert roadfile.encode_block(*SAMPLE_CONTENT).hex() == SAMPLE
    assert roadfile.decode_block(bytes.fromhex(SAMPLE)) == SAMPLE_CONTENT


@pytest.mark.parametrize("value", [0, 1, -1, 63, 64, -64, -65, 2**40, -(2**40)])
def test_signed_numbers(value):
    assert roadfile.Reader(roadfile.signed(value)).signed() == value


def test_index_round_trip(town):
    entries, _, _ = town
    assert roadfile.decode_index(roadfile.encode_index(entries)) == sorted(entries)


def test_roads_land_in_their_layer_and_every_square_they_touch(town):
    _, blocks, _ = town
    found = {key: [way.id for way in ways] for key, (_, ways, _) in blocks.items() if ways}
    assert found == {
        (build.ARTERIAL, 390, -981): [100], (build.ARTERIAL, 390, -980): [100],
        (build.LOCAL, 390, -981): [101], (build.DOORSTEP, 390, -981): [102],
    }


def test_only_tags_the_app_reads_are_kept(town):
    _, blocks, _ = town
    nodes, ways, _ = blocks[build.ARTERIAL, 390, -981]
    assert ways[0].tags == (("highway", "primary"), ("maxspeed", "45 mph"))
    assert nodes[1] == Node(2, 390500000, -980400000, (("highway", "traffic_signals"),))


def test_a_restriction_comes_with_every_road_it_names(town):
    _, blocks, _ = town
    for key in [(build.ARTERIAL, 390, -981), (build.ARTERIAL, 390, -980), (build.LOCAL, 390, -981)]:
        assert [r.id for r in blocks[key][2]] == [200]


def test_cameras_are_kept_though_no_road_runs_through_them(town):
    _, blocks, _ = town
    nodes, _, relations = blocks[roadfile.CAMERAS, 390, -981]
    assert 6 in [node.id for node in nodes]
    assert [r.id for r in relations] == [201]
    nodes, _, relations = blocks[roadfile.CAMERAS, 391, -981]
    assert {1, 7} == {node.id for node in nodes}
    assert [r.id for r in relations] == [201]


def test_cells_cut_by_the_boundary_are_not_covered(town):
    entries, _, _ = town
    covered = {}
    for entry in entries:
        for place in range(100):
            if entry.covered[place // 8] >> (place % 8) & 1:
                covered.setdefault(entry.layer, set()).add(
                    (entry.row * 10 + place // 10, entry.column * 10 + place % 10))
    assert len(covered) == len(build.LAYER_NAMES)
    cells = covered[0]
    assert (3905, -9805) in cells
    assert (3925, -9816) not in cells, "outside the cut corner"
    assert (3925, -9815) not in cells, "on the slanted edge"
    assert (3925, -9812) in cells
    assert (3899, -9805) not in cells
    assert all(3900 <= row < 3930 and -9820 <= column < -9790 for row, column in cells)


def test_an_area_without_roads_is_listed_as_empty(town):
    entries, _, _ = town
    empty = [e for e in entries if (e.layer, e.row, e.column) == (build.ARTERIAL, 391, -980)]
    assert [e.length for e in empty] == [0]


def test_a_long_straight_road_is_in_the_squares_it_passes_over():
    import numpy as np
    squares = build.squares_along(np.array([390500000, 390500000]), np.array([-980500000, -977500000]))
    assert {(390, column) for column in range(-981, -977)} <= squares


def test_verify_notices_damage(town):
    entries, _, pack = town
    build.verify(entries, pack)
    data = bytearray(pack.read_bytes())
    data[-1] ^= 0xFF
    pack.write_bytes(data)
    with pytest.raises(ValueError):
        build.verify(entries, pack)


@pytest.mark.parametrize("tags, layer", [
    ({"highway": "motorway_link"}, build.ARTERIAL),
    ({"highway": "tertiary"}, build.CONNECTOR),
    ({"highway": "service"}, build.LOCAL),
    ({"highway": "service", "service": "alley"}, build.LOCAL),
    ({"highway": "service", "service": "parking_aisle"}, build.DOORSTEP),
    ({"highway": "service", "service": "emergency_access"}, None),
    ({"highway": "residential", "service": "driveway"}, None),
    ({"highway": "footway"}, None),
])
def test_layers(tags, layer):
    assert build.layer_of(tags) == layer


def test_layers_match_the_app():
    source = (REPO / "Steddi/Services/Routing/RoadTiles.swift").read_text(encoding="utf-8")
    for line in ['"^(motorway|trunk|primary)(_link)?$"', '"^(secondary|tertiary)(_link)?$"',
                 '"^(unclassified|residential|living_street|service)$"',
                 '"^(driveway|parking_aisle|drive-through|emergency_access)$"',
                 '"^(driveway|parking_aisle|drive-through)$"']:
        assert line in source


def test_every_tag_the_app_reads_is_kept():
    read = set()
    for path in (REPO / "Steddi/Services").rglob("*.swift"):
        read |= set(re.findall(r'\btags\??\["([a-z_:]+)"', path.read_text(encoding="utf-8")))
    assert {"highway", "maxspeed", "tunnel"} <= read
    assert read - build.KEEP == set()


def test_manifest_carries_the_license(tmp_path):
    region = {"south": 39.0, "west": -98.2, "pack": {"file": "a.roads"}}
    (tmp_path / "a.region.json").write_text(json.dumps(region))
    made = manifest.manifest(tmp_path, datetime(2026, 1, 2, tzinfo=timezone.utc))
    assert made["regions"] == [region]
    assert made["builtAt"] == "2026-01-02T00:00:00Z"
    assert "OpenStreetMap" in made["attribution"] and "odbl" in made["licenseURL"]


def test_an_empty_run_makes_no_manifest(tmp_path):
    with pytest.raises(SystemExit):
        manifest.manifest(tmp_path, datetime.now(timezone.utc))
