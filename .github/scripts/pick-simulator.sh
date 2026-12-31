#!/usr/bin/env bash
# Prints the UDID of an iPhone on the given iOS version, or on the newest one installed.
set -euo pipefail

xcrun simctl list devices available -j | python3 -c '
import json, re, sys
wanted = sys.argv[1] if len(sys.argv) > 1 else None
best = None
for runtime, devices in json.load(sys.stdin)["devices"].items():
    m = re.search(r"iOS-(\d+)-(\d+)", runtime)
    if not m or (wanted and wanted != m[1] + "." + m[2]):
        continue
    for d in devices:
        if d["name"].startswith("iPhone"):
            key = (int(m[1]), int(m[2]), d["name"])
            if best is None or key > best[0]:
                best = (key, d["udid"])
if best is None:
    sys.exit("no iPhone simulator installed")
print("%d.%d %s" % best[0], file=sys.stderr)
print(best[1])
' "$@"
