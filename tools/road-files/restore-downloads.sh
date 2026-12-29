#!/usr/bin/env bash
# Brings back the extracts an earlier run on this branch kept. Finding none is fine.
# Usage: restore-downloads.sh <artifact name> <downloads folder>
set -euo pipefail

mkdir -p "$2"
# Runs for pull requests, forks included, can store artifacts under any name.
run=$(gh api "repos/$GITHUB_REPOSITORY/actions/artifacts?name=$1&per_page=100" | jq -r --arg branch "$GITHUB_REF_NAME" '
  [.artifacts[] | select(.expired | not) | select(.workflow_run.head_branch == $branch
    and .workflow_run.head_repository_id == .workflow_run.repository_id)]
  | max_by(.created_at) | .workflow_run.id // empty') || run=
if [ -z "$run" ]; then
  echo "No kept downloads"
  exit 0
fi
if ! gh run download "$run" --name "$1" --dir "$2"; then
  echo "::warning::The kept downloads could not be read"
  rm -rf "$2"
  mkdir -p "$2"
fi
