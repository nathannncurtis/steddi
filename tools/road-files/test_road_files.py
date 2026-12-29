import json
import os
import re
import shutil
import subprocess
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


def tag_readers():
    files = {}
    for path in (REPO / "Steddi/Services").rglob("*.swift"):
        found = set(re.findall(r'\btags\??\["([a-z_:]+)"', path.read_text(encoding="utf-8")))
        if found:
            files[path.relative_to(REPO).as_posix()] = found
    return files


def test_every_tag_the_app_reads_is_kept():
    read = set().union(*tag_readers().values())
    assert {"highway", "maxspeed", "tunnel"} <= read
    assert read - build.KEEP == set()


def test_the_workflow_runs_when_a_file_read_here_changes():
    workflow = (REPO / ".github/workflows/road-files.yml").read_text(encoding="utf-8")
    listed = set(re.findall(r"^ +- (Steddi/\S+\.swift)$", workflow, re.MULTILINE))
    assert listed == {*tag_readers(), "Steddi/Services/Routing/RoadTiles.swift"}


NOW = datetime(2026, 3, 3, tzinfo=timezone.utc)


def region(name, day, file):
    return {"region": name, "south": 39.0, "west": -98.2, "dataDate": day,
            "pack": {"file": f"{file}.roads"}, "index": {"file": f"{file}.index"}}


def store(folder, *regions):
    folder.mkdir(exist_ok=True)
    for entry in regions:
        (folder / f"{entry['pack']['file']}.region.json").write_text(json.dumps(entry))


def test_manifest_carries_the_license(tmp_path):
    new = region("a", "2026-03-01", "new")
    store(tmp_path, new)
    made, _, problems = manifest.manifest(tmp_path, ["a"], None, NOW)
    assert made["regions"] == [new]
    assert made["builtAt"] == "2026-03-03T00:00:00Z"
    assert "OpenStreetMap" in made["attribution"] and "odbl" in made["licenseURL"]
    assert problems == []


def test_a_region_that_was_not_built_keeps_its_previous_files(tmp_path):
    new, old = region("a", "2026-03-01", "new"), region("b", "2026-02-01", "old")
    store(tmp_path, new)
    previous = {"regions": [region("a", "2026-02-01", "older"), old, region("dropped", "2026-02-01", "x")]}
    made, lines, problems = manifest.manifest(tmp_path, ["a", "b"], previous, NOW)
    assert sorted(r["pack"]["file"] for r in made["regions"]) == ["new.roads", "old.roads"]
    assert "previous files kept" in lines[1] and "previous files kept" not in lines[0]
    assert problems == []


@pytest.mark.parametrize("day, count", [("2026-01-02", 0), ("2026-01-01", 1)])
def test_files_over_sixty_days_old_are_served_but_reported(tmp_path, day, count):
    made, _, problems = manifest.manifest(tmp_path, ["a"], {"regions": [region("a", day, "old")]}, NOW)
    assert len(made["regions"]) == 1
    assert len(problems) == count


def test_a_region_never_built_is_reported_and_the_rest_are_served(tmp_path):
    store(tmp_path, region("a", "2026-03-01", "new"))
    made, _, problems = manifest.manifest(tmp_path, ["a", "b"], None, NOW)
    assert [r["region"] for r in made["regions"]] == ["a"]
    assert problems == ["b has never been built"]


def test_an_older_kept_download_never_replaces_newer_files(tmp_path):
    store(tmp_path, region("a", "2026-01-20", "kept"))
    made, _, _ = manifest.manifest(tmp_path, ["a"], {"regions": [region("a", "2026-02-01", "served")]}, NOW)
    assert made["regions"][0]["pack"]["file"] == "served.roads"


def test_an_empty_run_makes_no_manifest(tmp_path):
    with pytest.raises(SystemExit):
        manifest.manifest(tmp_path, ["a"], None, NOW)


# MARK: the scripts, with stand-ins for curl and gh


GH = """#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
  "release list") [ ! -d "$RELEASE" ] || echo road-files ;;
  "release create") mkdir "$RELEASE" ;;
  "release view") ls "$RELEASE" ;;
  "release download") cp "$RELEASE/manifest.json" "$7/" ;;
  "release upload") shift 3; for file; do [ "$file" = --clobber ] || cp "$file" "$RELEASE/"; done ;;
  "release delete-asset") rm "$RELEASE/$4" ;;
  *) exit 9 ;;
esac
"""


def script(tmp_path, name, *arguments, curl, ref="refs/heads/main"):
    tools = tmp_path / "bin"
    tools.mkdir(exist_ok=True)
    for tool, text in {"gh": GH, "curl": "#!/usr/bin/env bash\n" + curl}.items():
        (tools / tool).write_text(text)
        (tools / tool).chmod(0o755)
    repository = "someone/something"
    return subprocess.run(
        ["bash", str(REPO / "tools/road-files" / name), *map(str, arguments)],
        capture_output=True, text=True, timeout=60,
        env={**os.environ, "PATH": f"{tools}:{os.environ['PATH']}", "RELEASE": str(tmp_path / "release"),
             "GITHUB_REPOSITORY": repository, "GITHUB_REF": ref, "GITHUB_STEP_SUMMARY": str(tmp_path / "summary"),
             "ROAD_FILES_URL": f"https://github.com/{repository}/releases/download/road-files"})


def publish(tmp_path, wanted, *built, **options):
    out = tmp_path / "out"
    shutil.rmtree(out, ignore_errors=True)
    store(out, *built)
    for entry in built:
        for part in ("pack", "index"):
            (out / entry[part]["file"]).write_text("x")
    (tmp_path / "regions").write_text("\n".join(wanted) + "\n")
    return script(tmp_path, "publish.sh", out, tmp_path / "regions", curl="printf 206", **options)


def test_publishing_through_a_month_without_downloads(tmp_path):
    today = datetime.now(timezone.utc).date().isoformat()
    release, always = tmp_path / "release", {"manifest.json", "LICENSE-DATA.txt"}
    first = publish(tmp_path, ["a", "b"], region("a", today, "a1"), region("b", today, "b1"))
    assert first.returncode == 0, first.stderr
    second = publish(tmp_path, ["a", "b"])
    assert second.returncode == 0, second.stderr
    assert "previous files kept" in (tmp_path / "summary").read_text()
    assert {p.name for p in release.iterdir()} == always | {"a1.roads", "a1.index", "b1.roads", "b1.index"}
    third = publish(tmp_path, ["a", "c"], region("a", today, "a2"))
    assert third.returncode == 1
    assert "::error::c has never been built" in third.stdout
    assert [r["pack"]["file"] for r in json.loads((release / "manifest.json").read_text())["regions"]] == ["a2.roads"]


def test_another_branch_never_publishes(tmp_path):
    today = datetime.now(timezone.utc).date().isoformat()
    result = publish(tmp_path, ["a"], region("a", today, "a1"), ref="refs/heads/other")
    assert result.returncode == 1
    assert not (tmp_path / "release").exists()


def test_every_outline_can_be_read():
    folder = REPO / "tools/road-files/outlines"
    names = sorted(path.stem for path in folder.glob("*.poly"))
    assert len(names) == 51
    assert {"delaware", "district-of-columbia", "hawaii"} <= set(names)
    for name in names:
        assert build.read_polygon(folder / f"{name}.poly")


def test_cells_on_a_state_line_are_covered():
    def cells(name):
        return build.covered_cells(build.read_polygon(REPO / f"tools/road-files/outlines/{name}.poly"))
    # Kansas and Nebraska meet at 40 north, Delaware and Maryland near 75.79 west.
    kansas, nebraska = cells("kansas"), cells("nebraska")
    for column in range(-10150, -9600):
        assert (4000, column) in kansas and (3999, column) in nebraska
    delaware, maryland = cells("delaware"), cells("maryland")
    for row in range(3850, 3970):
        assert all((row, column) in delaware | maryland for column in range(-7600, -7560))
