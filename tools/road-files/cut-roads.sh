#!/usr/bin/env bash
# Reads OpenStreetMap data once, from standard input, and writes the roads of each outline.
# Usage: cut-roads.sh <outline around all of them> <folder of outlines> <output folder>
set -euo pipefail

around=$1
outlines=$2
output=$3
mkdir -p "$output"
work=$(mktemp -d -p "$output")
trap 'rm -rf "$work"' EXIT

kinds=motorway,motorway_link,trunk,trunk_link,primary,primary_link,secondary,secondary_link
kinds+=,tertiary,tertiary_link,unclassified,residential,living_street,service
small=pbf,add_metadata=false
plain=pbf,add_metadata=false,pbf_compression=none

step() { printf '%s %s; disk free %s\n' "$(date -u +%H:%M:%S)" "$1" "$(df -h --output=avail "$output" | tail -1)" >&2; }

# Nodes come before the roads that use them, so every node near the outlines is kept until the
# roads are known.
step "reading"
mkfifo "$work/for-nodes" "$work/for-roads"
osmium cat -t node -F pbf -f "$small" -o "$work/nodes.pbf" "$work/for-nodes" &
nodes=$!
osmium tags-filter -R -F pbf -f "$small" -o "$work/roads.pbf" "$work/for-roads" \
  "w/highway=$kinds" r/type=restriction,enforcement n/highway=speed_camera n/enforcement &
roads=$!
osmium extract --strategy simple -p "$around" -F pbf -f "$plain" -o - - |
  tee "$work/for-nodes" >"$work/for-roads"
wait "$nodes"
wait "$roads"
step "read; $(du -h "$work/nodes.pbf" | cut -f1) of nodes, $(du -h "$work/roads.pbf" | cut -f1) of roads"

# getid ends with 1 when an id is missing, as they are for roads that leave the outline.
if ! osmium getid --no-progress -f "$small" -o "$work/used.pbf" -I "$work/roads.pbf" "$work/nodes.pbf" 2>"$work/said"; then
  if ! grep -q '^Did not find' "$work/said"; then
    cat "$work/said" >&2
    exit 1
  fi
fi
rm "$work/nodes.pbf"
osmium merge --no-progress -f "$small" -o "$work/all.pbf" "$work/used.pbf" "$work/roads.pbf"
rm "$work/used.pbf" "$work/roads.pbf"
step "kept the nodes of roads; $(du -h "$work/all.pbf" | cut -f1) in all"

mkdir "$work/cut"
find "$outlines" -name '*.poly' | sort | xargs -n 3 | while read -ra batch; do
  jq -n --arg folder "$work/cut" '{directory: $folder, extracts: [$ARGS.positional[] | {
    output: (split("/")[-1] | sub("poly$"; "osm.pbf")), polygon: {file_name: ., file_type: "poly"}}]}' \
    --args "${batch[@]}" >"$work/config"
  osmium extract --no-progress --strategy complete_ways -f "$small" -c "$work/config" "$work/all.pbf" </dev/null
done
mv "$work/cut"/* "$output/"
step "cut the outlines"
