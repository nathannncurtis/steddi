#!/usr/bin/env bash
# Puts built files on the repository's road-files release. The manifest goes last, so phones
# never read about a file that isn't there yet.
# Usage: publish.sh <folder with *.roads, *.index and manifest.json>
set -euo pipefail

folder=$1
here=$(cd "$(dirname "$0")" && pwd)
tag=road-files
address="https://github.com/$GITHUB_REPOSITORY/releases/download/$tag"
if [ "${ROAD_FILES_URL%/}" != "$address" ]; then
  echo "::error::ROAD_FILES_URL must be $address, where this job publishes"
  exit 1
fi

too_large=$(find "$folder" -name '*.roads' -size +2047M)
if [ -n "$too_large" ]; then
  echo "::error::A release file must be under 2 GiB: split this region into smaller ones"
  exit 1
fi

if ! gh release view "$tag" >/dev/null 2>&1; then
  gh release create "$tag" --prerelease --latest=false --title "Road files" --notes-file "$here/LICENSE-DATA.txt"
fi

names() { jq -r '.regions[] | .pack.file, .index.file' "$1"; }
previous=$(mktemp)
if curl --fail --silent --location --proto '=https' -o "$previous" "$address/manifest.json"; then
  keep=$(names "$previous")
else
  keep=
fi

cp "$here/LICENSE-DATA.txt" "$folder/LICENSE-DATA.txt"
gh release upload "$tag" "$folder"/*.roads "$folder"/*.index "$folder/LICENSE-DATA.txt" --clobber

# The app reads small parts of a pack, so a host that ignores ranges is no use.
sample=$(jq -r '.regions[0].pack.file' "$folder/manifest.json")
status=$(curl --silent --location --proto '=https' --retry 6 --retry-delay 15 --retry-all-errors --range 0-3 -o /dev/null -w '%{http_code}' "$address/$sample")
if [ "$status" != 206 ]; then
  echo "::error::Reading part of a file answered $status, not 206"
  exit 1
fi
gh release upload "$tag" "$folder/manifest.json" --clobber

# Phones keep a manifest for a day, so the files it names stay for one more run.
keep=$(printf '%s\n' "$keep" "$(names "$folder/manifest.json")" manifest.json LICENSE-DATA.txt)
gh release view "$tag" --json assets --jq '.assets[].name' | while read -r name; do
  grep -qxF -- "$name" <<<"$keep" || gh release delete-asset "$tag" "$name" --yes
done
