#!/usr/bin/env bash
#
# Builds Steddi, installs it in the simulator, starts navigation and drives it
# along a waypoint file, taking screenshots on the way.
#
# Usage: tests/sim/drive.sh [udid] [waypoints-file] [speed-m/s] [screenshot-dir]
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

UDID="${1:-$(bash "$REPO_ROOT/.github/scripts/pick-simulator.sh")}"
WAYPOINTS="${2:-$SCRIPT_DIR/national-mall.waypoints}"
SPEED="${3:-15}"
SHOT_DIR="${4:-/tmp/steddi-run}"

BUNDLE_ID="to.nathancurtis.steddi"
DERIVED_DATA="/tmp/steddi-dd"
APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/Steddi.app"

[[ -f "$WAYPOINTS" ]] || { echo "waypoints file not found: $WAYPOINTS" >&2; exit 1; }

WAYPOINT_ARGS=()
while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    WAYPOINT_ARGS+=("$line")
done < "$WAYPOINTS"
[[ ${#WAYPOINT_ARGS[@]} -ge 2 ]] || { echo "need at least 2 waypoints" >&2; exit 1; }

DESTINATION="${WAYPOINT_ARGS[${#WAYPOINT_ARGS[@]}-1]}"

DRIVE_SECONDS="$(printf '%s\n' "${WAYPOINT_ARGS[@]}" | awk -F, -v speed="$SPEED" '
    { lat = $1 * 0.0174533; lng = $2 * 0.0174533 }
    NR > 1 {
        x = (lng - lastLng) * cos((lat + lastLat) / 2); y = lat - lastLat
        meters += 6371000 * sqrt(x * x + y * y)
    }
    { lastLat = lat; lastLng = lng }
    END { printf "%d", meters / speed + 0.5 }')"

cleanup() {
    xcrun simctl location "$UDID" clear || true
    xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
}
trap cleanup EXIT

# Waits until the given percent of the drive is done, then takes a screenshot.
shot_at() {
    local wait=$((DRIVE_SECONDS * $1 / 100 - (SECONDS - DRIVE_START)))
    if [[ $wait -gt 0 ]]; then sleep "$wait"; fi
    xcrun simctl io "$UDID" screenshot "$SHOT_DIR/$2.png"
    echo "screenshot: $SHOT_DIR/$2.png"
}

mkdir -p "$SHOT_DIR"

echo "== boot $UDID"
xcrun simctl bootstatus "$UDID" -b

echo "== build"
(cd "$REPO_ROOT" && xcodegen generate --quiet)
xcodebuild -project "$REPO_ROOT/Steddi.xcodeproj" -scheme Steddi \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$DERIVED_DATA" build -quiet

echo "== install + prep"
xcrun simctl install "$UDID" "$APP_PATH"
xcrun simctl privacy "$UDID" grant location "$BUNDLE_ID"
xcrun simctl spawn "$UDID" defaults write "$BUNDLE_ID" hasCompletedOnboarding -bool true
# Without this, `simctl openurl` stops at the "Open in Steddi?" question.
xcrun simctl spawn "$UDID" defaults write com.apple.launchservices.schemeapproval \
    "com.apple.CoreSimulator.CoreSimulatorBridge-->steddi" -string "$BUNDLE_ID"
xcrun simctl location "$UDID" set "${WAYPOINT_ARGS[0]}"

echo "== launch + start navigation"
xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
xcrun simctl launch "$UDID" "$BUNDLE_ID"
xcrun simctl openurl "$UDID" "steddi://navigate?lat=${DESTINATION%,*}&lng=${DESTINATION#*,}&name=Test%20Drive"
sleep 12

echo "== drive: ${#WAYPOINT_ARGS[@]} waypoints at ${SPEED} m/s, about $DRIVE_SECONDS s"
xcrun simctl location "$UDID" start --speed="$SPEED" --interval=1 "${WAYPOINT_ARGS[@]}"
DRIVE_START=$SECONDS

shot_at 1 01-start
shot_at 8 02-on-route
shot_at 14 03-off-route
shot_at 40 04-rerouted
shot_at 103 05-arrival

echo "== done"
