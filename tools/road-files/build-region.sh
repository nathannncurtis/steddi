#!/usr/bin/env bash
# Downloads one Geofabrik extract, cuts it to roads and builds its files.
# Usage: build-region.sh <region path, such as north-america/us/delaware> <output folder>
set -euo pipefail

region=$1
output=$2
if [[ ! $region =~ ^[a-z0-9][a-z0-9/-]*$ ]]; then
  echo "::error::A region is a Geofabrik path in lower case, without a file name"
  exit 1
fi

here=$(cd "$(dirname "$0")" && pwd)
site=https://download.geofabrik.de
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fetch() { curl --fail --silent --show-error --location --proto '=https' --connect-timeout 20 --retry 6 --retry-delay 15 --retry-all-errors --max-time 3600 -o "$2" "$1"; }

fetch "$site/$region.poly" "$work/area.poly"
fetch "$site/$region-latest.osm.pbf" "$work/all.osm.pbf"
fetch "$site/$region-latest.osm.pbf.md5" "$work/md5"
echo "$(cut -d' ' -f1 "$work/md5")  $work/all.osm.pbf" | md5sum --check --quiet

date=$(osmium fileinfo -g header.option.osmosis_replication_timestamp "$work/all.osm.pbf" | cut -c1-10)
bytes=$(stat -c %s "$work/all.osm.pbf")

kinds=motorway,motorway_link,trunk,trunk_link,primary,primary_link,secondary,secondary_link
kinds+=,tertiary,tertiary_link,unclassified,residential,living_street,service
osmium tags-filter --no-progress -o "$work/roads.osm.pbf" "$work/all.osm.pbf" \
  "w/highway=$kinds" r/type=restriction,enforcement n/highway=speed_camera n/enforcement
rm "$work/all.osm.pbf"

python3 "$here/build.py" "$work/roads.osm.pbf" "$work/area.poly" "$output" --data-date "$date" --source-bytes "$bytes"
