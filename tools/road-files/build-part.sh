#!/usr/bin/env bash
# Downloads and builds a list of regions. One that can't be downloaded is built from its kept
# download, or left out for publish.sh to keep serving its previous files.
# Usage: build-part.sh <file with one region a line> <downloads folder> <output folder>
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$2" "$3"
mapfile -t kept < <(find "$2" -name map.osm.pbf -printf '%P\n')
for file in "${kept[@]}"; do
  grep -qxF -- "${file%/map.osm.pbf}" "$1" || rm -f "$2/${file%/*}"/{map.osm.pbf,md5,area.poly}
done
while read -r region; do
  printf '\n### %s\n\n' "$region"
  if ! "$here/fetch-region.sh" "$region" "$2" </dev/null; then
    if [ ! -f "$2/$region/map.osm.pbf" ]; then
      printf 'The download failed. Nothing was built.\n'
      continue
    fi
    printf 'The download failed. Built from the kept download.\n\n'
  fi
  "$here/build-region.sh" "$region" "$2" "$3" </dev/null
done <"$1"
