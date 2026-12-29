#!/usr/bin/env bash
# Downloads one Geofabrik extract, unless the kept one is still the latest.
# Usage: fetch-region.sh <region path, such as north-america/us/delaware> <downloads folder>
# On failure an earlier download stays as it was.
set -euo pipefail

region=$1
if [[ ! $region =~ ^[a-z0-9][a-z0-9/-]*$ ]]; then
  echo "::error::A region is a Geofabrik path in lower case, without a file name" >&2
  exit 1
fi

site=https://download.geofabrik.de
folder=$2/$region
fresh=$(mktemp -d)
trap 'rm -rf "$fresh"' EXIT

fetch() { curl --fail --silent --show-error --location --proto '=https' --connect-timeout 20 --retry 6 --retry-delay 15 --retry-all-errors --max-time 3600 -o "$2" "$1"; }
sum() { cut -d' ' -f1 "$1"; }

fetch "$site/$region-latest.osm.pbf.md5" "$fresh/md5"
if [ -f "$folder/map.osm.pbf" ] && [ "$(sum "$fresh/md5")" = "$(sum "$folder/md5")" ]; then
  exit 0
fi
fetch "$site/$region.poly" "$fresh/area.poly"
fetch "$site/$region-latest.osm.pbf" "$fresh/map.osm.pbf"
echo "$(sum "$fresh/md5")  $fresh/map.osm.pbf" | md5sum --check --quiet >&2

rm -rf "$folder"
mkdir -p "$folder"
mv "$fresh"/* "$folder/"
