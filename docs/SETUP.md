# Setup

## What you need
- Xcode with the iOS 26 SDK
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- An iOS 26 device or simulator
- Python 3.10 or later with pytest, for the Python tests

No API keys. Steddi uses MapKit, WeatherKit, the public OSRM server and public Overpass servers.

## Generate the project

```
git clone https://github.com/nathannncurtis/steddi.git
cd steddi
xcodegen generate
```

Run `xcodegen generate` again after you change `project.yml` or add, move or delete a Swift file, and commit the result. The Info.plist files come from `project.yml`, so change them there.

## Signing

Signing is automatic. To run on a device, set `DEVELOPMENT_TEAM` in `project.yml` to your own team for all four targets.

Capabilities the app uses:
- App Group `group.to.nathancurtis.steddi`, shared by the app, the widget and the Live Activity
- WeatherKit. Without it the map shows no weather and the theme follows the time of day only.
- CarPlay navigation (`com.apple.developer.carplay-maps`). Apple has to approve it. Remove it from `Steddi/Steddi.entitlements` if your account doesn't have it.

## Build

Run the `Steddi` scheme in Xcode, or:

```
xcodebuild -project Steddi.xcodeproj -scheme Steddi -destination 'generic/platform=iOS Simulator' build
```

## Test

- Swift: run the `SteddiTests` target in Xcode, or `xcodebuild test` with a simulator as the destination.
- Python: `python3 -m pytest tests -v`. See [tests/README.md](../tests/README.md).

## Drive a route in the simulator

`tests/sim/drive.sh` builds the app, installs it, starts navigation with a `steddi://navigate` link, moves the simulator along a waypoint file and takes five screenshots.

```bash
tests/sim/drive.sh [udid] [waypoints-file] [speed-m/s] [screenshot-dir]
```

With no arguments it uses the newest iPhone simulator, `tests/sim/national-mall.waypoints`, 15 m/s and `/tmp/steddi-run`. That route goes from the Lincoln Memorial to Union Station in Washington, DC, in about seven minutes. It turns up 18th Street, off the direct way, so Steddi has to find a new route.

A waypoint file has one `lat,lon` per line. Navigation goes to the last one. The screenshots are taken 1, 8, 14 and 40 percent of the way and just after the end, so `02-on-route`, `03-off-route` and `04-rerouted` fit the default route.
