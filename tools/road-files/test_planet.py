import hashlib
import io
import threading
from datetime import date

import pytest

import planet

FILE = bytes(range(256)) * 40
ETAG = '"abc"'
FOUND = {"path": "/planet/pbf/2026/planet-261221.osm.pbf", "date": "2026-12-21", "bytes": len(FILE),
         "etag": ETAG, "md5": hashlib.md5(FILE).hexdigest()}
OLDER = "/planet/pbf/2026/planet-261214.osm.pbf"


class Answer(io.BytesIO):
    def __init__(self, status, headers=None, body=b"", cut=None):
        super().__init__(body if cut is None else body[:cut])
        self.status, self.headers = status, headers or {}


class Mirror:
    """Stands in for the host. `trouble` maps the number of a request to an error, a status or a cut."""

    def __init__(self, trouble=None, missing=()):
        self.trouble = trouble or {}
        self.there = {name + end for name in (FOUND["path"], OLDER) for end in ("", ".md5")} - set(missing)
        self.asked = []
        self.lock = threading.Lock()

    def __call__(self, host, timeout):
        return Connection(self)


class Connection:
    def __init__(self, mirror):
        self.mirror = mirror

    def close(self):
        pass

    def request(self, method, path, headers):
        with self.mirror.lock:
            self.number = len(self.mirror.asked)
            self.mirror.asked.append((method, path, headers.get("Range")))
        self.method, self.path, self.headers = method, path, headers

    def getresponse(self):
        trouble = self.mirror.trouble.get(self.number)
        if isinstance(trouble, Exception):
            raise trouble
        if trouble in (403, 503):
            return Answer(trouble)
        if self.path not in self.mirror.there:
            return Answer(404)
        if self.method == "HEAD":
            return Answer(200, {"Content-Length": str(len(FILE)), "ETag": ETAG})
        if self.path.endswith(".md5"):
            return Answer(200, body=f"{FOUND['md5']}  planet.osm.pbf\n".encode())
        assert self.headers["If-Match"] == ETAG
        first, last = map(int, self.headers["Range"].removeprefix("bytes=").split("-"))
        return Answer(206, body=FILE[first:last + 1], cut=trouble)


def source(mirror):
    return planet.Source(connect=mirror, wait=lambda seconds: None)


def test_the_newest_planet_file_is_found():
    mirror = Mirror()
    assert planet.newest(source(mirror), date(2026, 12, 29)) == FOUND
    assert mirror.asked[0][1] == "/planet/pbf/2026/planet-261229.osm.pbf"


def test_a_file_without_its_checksum_is_passed_over():
    found = planet.newest(source(Mirror(missing=[FOUND["path"] + ".md5"])), date(2026, 12, 29))
    assert found["path"] == OLDER and found["date"] == "2026-12-14"


def test_the_year_folder_follows_the_date():
    assert planet.newest(source(Mirror()), date(2027, 1, 2)) == FOUND


def test_a_mirror_without_a_recent_file_stops_the_run():
    mirror = Mirror()
    with pytest.raises(planet.Refused):
        planet.newest(source(mirror), date(2027, 2, 1))
    assert len(mirror.asked) == planet.DAYS_BACK + 1


@pytest.fixture
def small_parts(monkeypatch):
    monkeypatch.setattr(planet, "PART", 1000)


def test_the_file_arrives_whole_and_in_order(small_parts):
    out = bytearray()
    planet.stream(source(Mirror()), FOUND, out.extend)
    assert out == FILE


def test_a_dropped_connection_goes_on_where_it_stopped(small_parts):
    out, mirror = bytearray(), Mirror(trouble={0: 400, 3: ConnectionResetError(), 5: 503})
    planet.stream(source(mirror), FOUND, out.extend)
    assert out == FILE
    first = int(mirror.asked[0][2].removeprefix("bytes=").split("-")[0])
    last = min(first + 1000, len(FILE)) - 1
    assert ("GET", FOUND["path"], f"bytes={first + 400}-{last}") in mirror.asked


def test_a_refusal_is_not_asked_again(small_parts):
    mirror = Mirror(trouble={number: 403 for number in range(100)})
    with pytest.raises(planet.Refused):
        planet.stream(source(mirror), FOUND, bytearray().extend)
    parts = [wanted for _, _, wanted in mirror.asked]
    assert len(parts) == len(set(parts))


def test_a_connection_that_stays_down_fails_the_run(small_parts):
    mirror = Mirror(trouble={number: ConnectionResetError() for number in range(1000)})
    with pytest.raises(ConnectionError):
        planet.stream(source(mirror), FOUND, bytearray().extend)


def test_a_file_that_does_not_match_its_checksum_fails_the_run(small_parts):
    with pytest.raises(ValueError):
        planet.stream(source(Mirror()), {**FOUND, "md5": "0" * 32}, bytearray().extend)
