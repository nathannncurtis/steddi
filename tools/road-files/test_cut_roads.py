import subprocess
from pathlib import Path

import pytest

import build

SCRIPT = Path(__file__).resolve().parent / "cut-roads.sh"

# Two invented areas that meet at 98 W, and a road through both that runs on past the outline around them.
TOWN = """<?xml version="1.0"?>
<osm version="0.6" generator="test">
 <node id="1" lat="39.05" lon="-98.10" version="1"/>
 <node id="2" lat="39.05" lon="-98.05" version="1"/>
 <node id="3" lat="39.05" lon="-97.92" version="1"/>
 <node id="4" lat="39.05" lon="-97.00" version="1"/>
 <node id="5" lat="39.06" lon="-98.05" version="1"/>
 <node id="6" lat="39.07" lon="-98.05" version="1"><tag k="highway" v="speed_camera"/></node>
 <node id="7" lat="39.08" lon="-98.05" version="1"/>
 <node id="8" lat="39.09" lon="-98.05" version="1"/>
 <way id="100" version="1"><nd ref="1"/><nd ref="2"/><nd ref="3"/><nd ref="4"/><tag k="highway" v="primary"/></way>
 <way id="101" version="1"><nd ref="2"/><nd ref="5"/><tag k="highway" v="residential"/></way>
 <way id="102" version="1"><nd ref="5"/><nd ref="7"/><nd ref="8"/><nd ref="5"/><tag k="building" v="yes"/></way>
 <relation id="200" version="1"><member type="way" ref="100" role="from"/><member type="node" ref="2" role="via"/><member type="way" ref="101" role="to"/><tag k="type" v="restriction"/></relation>
 <relation id="201" version="1"><member type="node" ref="7" role="device"/><member type="node" ref="1" role="from"/><tag k="type" v="enforcement"/></relation>
</osm>
"""


def outline(west, east):
    corners = [(west, 39.0), (east, 39.0), (east, 39.2), (west, 39.2), (west, 39.0)]
    return "\n".join(["area", "1", *(f"  {x}  {y}" for x, y in corners), "END", "END", ""])


@pytest.fixture
def cut(tmp_path):
    (tmp_path / "town.osm").write_text(TOWN)
    (tmp_path / "around.poly").write_text(outline(-98.3, -97.7))
    (tmp_path / "outlines").mkdir()
    (tmp_path / "outlines/west.poly").write_text(outline(-98.2, -97.97))
    (tmp_path / "outlines/east.poly").write_text(outline(-98.03, -97.8))
    subprocess.run(["osmium", "cat", tmp_path / "town.osm", "-o", tmp_path / "town.pbf"], check=True)

    def run(data):
        out = tmp_path / "out"
        result = subprocess.run(["bash", SCRIPT, tmp_path / "around.poly", tmp_path / "outlines", out],
                                input=data, capture_output=True, timeout=60)
        return result, out

    return run, (tmp_path / "town.pbf").read_bytes()


def test_a_road_over_a_border_is_whole_on_both_sides(cut):
    run, data = cut
    result, out = run(data)
    assert result.returncode == 0, result.stderr
    assert sorted(path.name for path in out.iterdir()) == ["east.osm.pbf", "west.osm.pbf"]
    for side in ("west", "east"):
        roads = build.read(out / f"{side}.osm.pbf")
        assert roads.ways[0].nodes == (1, 2, 3, 4)
        assert {1, 2, 3} <= set(roads.ids.tolist())
        assert 4 not in roads.ids


def test_restrictions_and_cameras_are_kept_and_buildings_are_not(cut):
    run, data = cut
    result, out = run(data)
    assert result.returncode == 0, result.stderr
    roads = build.read(out / "west.osm.pbf")
    assert [way.id for way in roads.ways] == [100, 101]
    assert [relation.id for relation in roads.restrictions] == [200]
    assert [relation.id for relation in roads.enforcements] == [201]
    assert roads.cameras == [6]
    assert set(roads.ids.tolist()) == {1, 2, 3, 5, 6, 7}


def test_data_that_stops_early_leaves_nothing_behind(cut):
    run, data = cut
    result, out = run(data[:-20])
    assert result.returncode != 0
    assert list(out.iterdir()) == []
