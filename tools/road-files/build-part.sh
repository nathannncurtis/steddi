#!/usr/bin/env bash
# Builds the files of a list of regions from what cut-roads.sh wrote.
# Usage: build-part.sh <file with one region a line> <folder of outlines> <folder of cut roads>
#   <date of the map data, YYYY-MM-DD> <output folder>
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
while read -r region; do
  printf '\n### %s\n\n' "$region"
  python3 "$here/build.py" "$3/$region.osm.pbf" "$2/$region.poly" "$5" --region "$region" --data-date "$4" </dev/null
done <"$1"
