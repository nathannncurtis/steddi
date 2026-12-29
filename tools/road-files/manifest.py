"""Joins the regions built in one run, and the ones it couldn't build, into the manifest phones read first."""

import argparse
import json
from datetime import date, datetime, timezone
from pathlib import Path

import roadfile

OLDEST_DAYS = 60
LICENSE = {
    "attribution": "\u00a9 OpenStreetMap contributors",
    "license": "Open Database License 1.0",
    "licenseURL": "https://opendatacommons.org/licenses/odbl/1-0/",
    "attributionURL": "https://www.openstreetmap.org/copyright",
}


def manifest(folder, wanted, previous, now):
    """The manifest, a line about each region, and what is wrong with it."""
    built = {r["region"]: r for r in (json.loads(p.read_text()) for p in sorted(folder.glob("*.region.json")))}
    served = {r["region"]: r for r in (previous or {}).get("regions", [])}
    regions, lines, problems = [], [], []
    for name in wanted:
        new, old = built.get(name), served.get(name)
        if new and not (old and old["dataDate"] > new["dataDate"]):
            region, source = new, "built in this run"
        elif old:
            region, source = old, "**not refreshed, previous files kept**"
        else:
            lines.append(f"| {name} | | **never built** |")
            problems.append(f"{name} has never been built")
            continue
        regions.append(region)
        lines.append(f"| {name} | {region['dataDate']} | {source} |")
        age = (now.date() - date.fromisoformat(region["dataDate"])).days
        if age > OLDEST_DAYS:
            problems.append(f"{name} is served from data {age} days old")
    if not regions:
        raise SystemExit("no regions were built")
    regions.sort(key=lambda r: (r["south"], r["west"], r["pack"]["file"]))
    made = {"format": roadfile.FORMAT, "builtAt": now.strftime("%Y-%m-%dT%H:%M:%SZ"), **LICENSE, "regions": regions}
    return made, lines, problems


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("folder", type=Path)
    parser.add_argument("regions", type=Path, help="file with one region a line")
    parser.add_argument("--previous", type=Path, help="the manifest served now")
    options = parser.parse_args()
    previous = json.loads(options.previous.read_text(encoding="utf-8")) if options.previous else None
    made, lines, problems = manifest(
        options.folder, options.regions.read_text().split(), previous, datetime.now(timezone.utc))
    text = json.dumps(made, indent=1, ensure_ascii=False)
    (options.folder / "manifest.json").write_text(text + "\n", encoding="utf-8")
    (options.folder / "problems.txt").write_text("".join(p + "\n" for p in problems))
    print("| Region | Map data from | |\n|---|---|---|", *lines, sep="\n")


if __name__ == "__main__":
    main()
