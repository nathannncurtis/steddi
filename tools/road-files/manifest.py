"""Joins the regions built in one run into the manifest that phones read first."""

import argparse
import json
from datetime import datetime, timezone
from pathlib import Path

import roadfile

LICENSE = {
    "attribution": "\u00a9 OpenStreetMap contributors",
    "license": "Open Database License 1.0",
    "licenseURL": "https://opendatacommons.org/licenses/odbl/1-0/",
    "attributionURL": "https://www.openstreetmap.org/copyright",
}


def manifest(folder, now):
    regions = [json.loads(path.read_text()) for path in sorted(folder.glob("*.region.json"))]
    if not regions:
        raise SystemExit("no regions were built")
    regions.sort(key=lambda r: (r["south"], r["west"], r["pack"]["file"]))
    return {"format": roadfile.FORMAT, "builtAt": now.strftime("%Y-%m-%dT%H:%M:%SZ"), **LICENSE, "regions": regions}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    folder = parser.parse_args().folder
    text = json.dumps(manifest(folder, datetime.now(timezone.utc)), indent=1, ensure_ascii=False)
    (folder / "manifest.json").write_text(text + "\n", encoding="utf-8")
