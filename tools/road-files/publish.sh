#!/usr/bin/env bash
# Puts built files on the repository's road-files release. The manifest goes last, so phones
# never read about a file that isn't there yet.
# Usage: publish.sh <folder with *.roads, *.index and *.region.json> <file with one region a line>
set -euo pipefail

folder=$1
regions=$2
here=$(cd "$(dirname "$0")" && pwd)
tag=road-files
address="https://github.com/$GITHUB_REPOSITORY/releases/download/$tag"
if [ "${ROAD_FILES_URL%/}" != "$address" ]; then
  echo "::error::ROAD_FILES_URL must be $address, where this job publishes"
  exit 1
fi
if [ "$GITHUB_REF" != refs/heads/main ]; then
  echo "::error::Files are only published from main"
  exit 1
fi
mkdir -p "$folder"

too_large=$(find "$folder" -name '*.roads' -size +2047M)
if [ -n "$too_large" ]; then
  echo "::error::A release file must be under 2 GiB: split this region into smaller ones"
  exit 1
fi

assets() { gh release view "$tag" --json assets --jq '.assets[].name'; }
names() { jq -r '.regions[] | .pack.file, .index.file' "$1"; }

# A list that can't be read stops here, so an outage never looks like a first run.
releases=$(gh release list --limit 1000 --json tagName --jq '.[].tagName')
previous=()
keep=
if grep -qxF "$tag" <<<"$releases"; then
  present=$(assets)
  if grep -qxF manifest.json <<<"$present"; then
    old=$(mktemp -d)
    gh release download "$tag" --pattern manifest.json --dir "$old"
    previous=(--previous "$old/manifest.json")
    keep=$(names "$old/manifest.json")
  fi
fi
python3 "$here/manifest.py" "$folder" "$regions" "${previous[@]}" | tee -a "$GITHUB_STEP_SUMMARY"

if ! grep -qxF "$tag" <<<"$releases"; then
  gh release create "$tag" --prerelease --latest=false --title "Road files" --notes-file "$here/LICENSE-DATA.txt"
fi

cp "$here/LICENSE-DATA.txt" "$folder/LICENSE-DATA.txt"
shopt -s nullglob
gh release upload "$tag" "$folder"/*.roads "$folder"/*.index "$folder/LICENSE-DATA.txt" --clobber

present=$(assets)
while read -r name; do
  if ! grep -qxF -- "$name" <<<"$present"; then
    echo "::error::$name is missing from the release"
    exit 1
  fi
done < <(names "$folder/manifest.json")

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
present=$(assets)
while read -r name; do
  grep -qxF -- "$name" <<<"$keep" || gh release delete-asset "$tag" "$name" --yes
done <<<"$present"

# Every region that could be served is served by now.
if [ -s "$folder/problems.txt" ]; then
  sed 's/^/::error::/' "$folder/problems.txt"
  exit 1
fi
