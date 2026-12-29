#!/usr/bin/env bash
# Lays the example out the way fetch-region.sh leaves a download.
# Usage: prepare.sh <downloads folder>
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
folder=$1/example
mkdir -p "$folder"
cp "$here/area.poly" "$folder/area.poly"
osmium cat --no-progress --overwrite --output-header=osmosis_replication_timestamp=2026-12-29T00:00:00Z \
  -o "$folder/map.osm.pbf" "$here/map.osm"
(cd "$folder" && md5sum map.osm.pbf >md5)
