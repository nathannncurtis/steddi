"""Finds OpenStreetMap's newest planet file and streams it from its AWS mirror to standard output."""

import argparse
import hashlib
import http.client
import json
import re
import sys
import threading
import time
from collections import deque
from concurrent.futures import ThreadPoolExecutor

LATEST_HOST = "planet.openstreetmap.org"
LATEST_PATH = "/pbf/planet-latest.osm.pbf"
MIRROR_HOST = "osm-planet-us-west-2.s3.us-west-2.amazonaws.com"
PART = 32 * 1024 * 1024
AT_ONCE = 8
TRIES = 8
# A busy or broken server may do better in a moment. Any other answer is final.
PASSING = {500, 502, 503, 504}


class Refused(Exception):
    pass


class Source:
    """One host, with a connection for each thread that asks."""

    def __init__(self, host, connect=http.client.HTTPSConnection, wait=time.sleep):
        self.host = host
        self.connect = connect
        self.wait = wait
        self.local = threading.local()
        self.dropped = 0

    def ask(self, method, path, headers, expected, read):
        connection = getattr(self.local, "connection", None)
        if connection is None:
            connection = self.local.connection = self.connect(self.host, timeout=60)
        try:
            connection.request(method, path, headers={"User-Agent": "Mozilla/5.0", **headers})
            answer = connection.getresponse()
            if answer.status in PASSING:
                raise ConnectionError(f"status {answer.status}")
            if answer.status != expected:
                raise Refused(f"{self.host}{path} answered {answer.status}")
            return read(answer)
        except BaseException:
            connection.close()
            self.local.connection = None
            raise

    def retry(self, attempt):
        for tried in range(TRIES):
            try:
                return attempt()
            except (OSError, http.client.HTTPException) as error:
                problem = error
                self.dropped += 1
                if tried + 1 < TRIES:
                    self.wait(min(2 ** (tried + 1), 60))
        raise ConnectionError(f"{self.host} failed {TRIES} times: {problem!r}")

    def head(self, path, expected=200):
        return self.retry(lambda: self.ask("HEAD", path, {}, expected, lambda answer: (answer.read(), answer.headers)[1]))

    def get(self, path):
        return self.retry(lambda: self.ask("GET", path, {}, 200, lambda answer: answer.read()))

    def part(self, path, first, last, etag):
        """A dropped connection goes on from the last byte that arrived."""
        got = bytearray()

        def read(answer):
            while piece := answer.read1(1 << 20):
                got.extend(piece)
            if len(got) != last - first + 1:
                raise ConnectionError("the answer was cut short")

        def attempt():
            if len(got) <= last - first:
                self.ask("GET", path, {"Range": f"bytes={first + len(got)}-{last}", "If-Match": etag}, 206, read)

        self.retry(attempt)
        return bytes(got)


def newest(latest, mirror):
    """The file that planet-latest stands for now, on the mirror. Raises if the mirror lacks it."""
    location = latest.head(LATEST_PATH, 302).get("Location", "")
    match = re.search(r"/planet-(\d\d)(\d\d)(\d\d)\.osm\.pbf$", location)
    if not match:
        raise Refused(f"{LATEST_PATH} does not lead to a dated planet file")
    path = f"/planet/pbf/20{match[1]}{match[0]}"
    headers = mirror.head(path)
    checksum = mirror.get(path + ".md5").split()[0].decode()
    if not re.fullmatch(r"[0-9a-f]{32}", checksum):
        raise Refused("the checksum file holds no checksum")
    return {"path": path, "date": f"20{match[1]}-{match[2]}-{match[3]}",
            "bytes": int(headers["Content-Length"]), "etag": headers["ETag"], "md5": checksum}


def stream(source, planet, write, limit=None):
    """Writes the file in order. Raises if what arrived is not what was published."""
    size = min(planet["bytes"], limit or planet["bytes"])
    starts = iter(range(0, size, PART))
    digest = hashlib.md5(usedforsecurity=False)
    waiting = deque()
    pool = ThreadPoolExecutor(AT_ONCE)

    def ask():
        start = next(starts, None)
        if start is not None:
            waiting.append(pool.submit(
                source.part, planet["path"], start, min(start + PART, size) - 1, planet["etag"]))

    began = told = time.monotonic()
    done = 0
    try:
        for _ in range(AT_ONCE):
            ask()
        while waiting:
            part = waiting.popleft().result()
            ask()
            digest.update(part)
            write(part)
            done += len(part)
            now = time.monotonic()
            if now - told > 60 or done == size:
                told = now
                print(f"{done / 1e9:.1f} of {size / 1e9:.1f} GB, {done / 1e6 / max(now - began, 1e-3):.0f} MB/s, "
                      f"{source.dropped} drops", file=sys.stderr, flush=True)
    finally:
        pool.shutdown(wait=False, cancel_futures=True)
    if size == planet["bytes"] and digest.hexdigest() != planet["md5"]:
        raise ValueError("the planet file does not match its checksum")


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("find", help="prints which file to read, as JSON")
    read = commands.add_parser("read", help="writes the file named by that JSON to standard output")
    read.add_argument("planet", type=argparse.FileType())
    read.add_argument("--limit", type=int, help="stop after this many bytes")
    options = parser.parse_args()
    try:
        if options.command == "find":
            print(json.dumps(newest(Source(LATEST_HOST), Source(MIRROR_HOST)), indent=1))
        else:
            stream(Source(MIRROR_HOST), json.load(options.planet), sys.stdout.buffer.write, options.limit)
            sys.stdout.buffer.flush()
    except (Refused, OSError, ValueError) as error:
        sys.exit(f"::error::{error}")


if __name__ == "__main__":
    main()
