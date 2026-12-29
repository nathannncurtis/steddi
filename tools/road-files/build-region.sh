#!/usr/bin/env bash
# Cuts one downloaded extract to roads and builds its files.
# Usage: build-region.sh <region> <downloads folder> <output folder>
set -euo pipefail

region=$1
folder=$2/$region
output=$3

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "$(cut -d' ' -f1 "$folder/md5")  $folder/map.osm.pbf" | md5sum --check --quiet

date=$(osmium fileinfo -g header.option.osmosis_replication_timestamp "$folder/map.osm.pbf" | cut -c1-10)
bytes=$(stat -c %s "$folder/map.osm.pbf")

kinds=motorway,motorway_link,trunk,trunk_link,primary,primary_link,secondary,secondary_link
kinds+=,tertiary,tertiary_link,unclassified,residential,living_street,service
osmium tags-filter --no-progress -o "$work/roads.osm.pbf" "$folder/map.osm.pbf" \
  "w/highway=$kinds" r/type=restriction,enforcement n/highway=speed_camera n/enforcement

python3 "$here/build.py" "$work/roads.osm.pbf" "$folder/area.poly" "$output" \
  --region "$region" --data-date "$date" --source-bytes "$bytes"
