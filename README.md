# Steddi

An iOS navigation app for commuters who already know their routes. You pick the route. Steddi suggests another one only when it saves enough time to matter.

## What it does

**Routes and commutes**
- Saves places, commutes in both directions, and trips with several stops.
- Records a drive so you can save it as a commute's route, or lets you draw a route on the map.
- Suggests one of your other saved routes when it beats your threshold. The threshold depends on how much of the drive is left.
- Avoids tolls and highways, for every drive or per commute and trip.
- Goes around no-go zones when it finds a way. If it can't, voice guidance says so when the drive starts. A zone can be a circle, a road or a shape you draw, with set days and hours.

**Driving**
- Turn-by-turn directions from Steddi's own navigation engine, with voice and haptics.
- Finds a new way when you leave the route.
- Speed limits, cameras and tunnels from OpenStreetMap.
- Your own reports of cameras, potholes and construction. They stay on your iPhone.
- Lowers music for directions and shows what Apple Music is playing. In CarPlay the map also shows the song from Apple Music, or from Spotify once you connect it.
- Larger text and icons, and an accessibility mode with high contrast and shorter directions.
- An emergency screen that calls for help, texts your location and finds services nearby.

**Around the drive**
- Alerts to leave early when traffic or weather is bad on your commute.
- Drive history, averages and trends.
- CarPlay, a home screen widget, a Live Activity and Siri shortcuts for starting a commute and checking its time.
- Themes that follow the sun, the weather and tunnels.
- The weather and temperature on the map, on the phone and in CarPlay.

## Privacy

Steddi has no accounts, ads or analytics, and no server of its own. It sends locations to Apple and to public map servers to find routes, traffic, speed limits and weather. If you connect Spotify, it asks Spotify what you are playing. The [privacy policy](docs/PRIVACY_POLICY.md) names each one and what it gets.

## How it is built

Swift, SwiftUI and SwiftData for iOS 26. Maps, search, traffic and most routes come from MapKit, and weather comes from WeatherKit. OSRM routes the points you draw. Overpass serves the OpenStreetMap data.

Steddi also has its own router, which searches OpenStreetMap roads. The Developer switch in Settings uses it to plan commute routes, and Apple Maps takes over when it finds none.

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the parts and [docs/SETUP.md](docs/SETUP.md) to build it.

## Build

You need no API keys. The Xcode project is generated from `project.yml`:

```
xcodegen generate
```

Then run the `Steddi` scheme in Xcode.

## License

All rights reserved. See [LICENSE](LICENSE).
