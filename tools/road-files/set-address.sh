#!/usr/bin/env bash
# Writes the ROAD_FILES_URL repository variable into the app before an archive.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
address=${ROAD_FILES_URL-$(gh variable get ROAD_FILES_URL)}
if [ -n "$address" ] && [[ $address != https://* ]]; then
  echo "The road file address must be https" >&2
  exit 1
fi
printf '{ "address": "%s" }\n' "${address%/}" >"$here/../../Steddi/Resources/RoadFiles.json"
