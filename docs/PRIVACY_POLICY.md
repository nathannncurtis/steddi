# Steddi Privacy Policy

**Effective date:** December 28, 2026

## The short version

Steddi has no accounts, no ads, no analytics and no tracking, and we run no servers. Your commutes, routes and drive history are stored on your device.

Navigation does need outside services. To find routes, speed limits, cameras and weather, Steddi sends locations and parts of your route to the services listed below. They get no name or account from Steddi, but like any website they see your device's IP address.

## What Steddi stores on your device

- Saved places, commutes, trips, routes and no-go zones
- Drive history, including the GPS trace of each drive
- How the phone turned and when the car stopped on each of those drives, and GPS positions too rough for the trace. Steddi uses them on your phone to fill in roads where GPS was lost, and never sends them. They are deleted with the drive or with Delete All Data. Otherwise, a later drive's save deletes them once they are 60 days old or 60 newer drives have been kept.
- Road and camera reports you add. They are not sent to anyone.
- Your settings
- An emergency contact number if you add one, encrypted in the iPhone's Keychain
- Road, speed limit and camera data downloaded for your routes. Steddi keeps the roads along a whole route, not only the part you are driving, so directions work without signal. It also keeps the roads around your saved places, commute ends and trip stops, and between them, so a new trip can start without signal. Up to 200 MB of road map is kept. It is refreshed after 30 days, and older roads are still used when there is no signal.

If you back up your device, this data may be part of that backup.

## What Steddi sends, and to whom

**Apple** (Maps, search and WeatherKit)
- Your location, your destination and the text of your place searches, for maps, directions and addresses
- Your current location and points along the route ahead, about every five minutes while you drive, for travel times with traffic
- Your location and destination when you leave the route. If Apple does not answer within a few seconds, Steddi finds the way back from the roads on your phone, and asks Apple again to check it against traffic.
- Points along a route you plan or have saved, for its travel time
- Pairs of your saved places, commute ends and trip stops, to learn the way between them and save its roads ahead of time
- Your location and your commute destinations, for weather
- Apple's privacy policy applies.

**OSRM, a public routing service** (`router.project-osrm.org`)
- The recorded GPS points and times of a drive you save as a route, when the roads it used cannot be downloaded to your phone
- The points you draw or choose, when you plan a route or draw a no-go zone

**OpenStreetMap data servers, known as Overpass** (`overpass-api.de` and `overpass.private.coffee`)
- The area around your route, or around you if you leave it, to download roads, speed limits, cameras and tunnels
- The areas around and between your saved places, commute ends and trip stops, to download their roads ahead of time. This happens when you are not driving, on Wi-Fi or another connection that is not metered.
- Steddi asks these servers in the order listed and moves to the next one only if the one before it fails.

**GitHub** (`github.com`)
- Some versions of Steddi first look for road map files that Steddi publishes on GitHub. Each request asks for the part of a region's file that covers the area around your route, around you if you leave it, or around and between your saved places.

These requests identify the app as Steddi. They do not identify you. We do not control how long these services keep their logs.

## When you choose to open or share something

- Review and map links open Yelp (`www.yelp.com`) or Google Maps (`www.google.com`) with the place's name and address. If you saved the place without an address, Steddi first asks Apple for the address at its location.
- "View in Apple Maps" opens Apple Maps with the place's name and location.
- Emergency services search opens Apple Maps with your location.
- "Text My Location" and "Share Another Way" give your location, as coordinates and an Apple Maps link (`maps.apple.com`), to the person or app you pick.
- Data credit links open `www.openstreetmap.org` and `developer.apple.com`.
- Tips are paid through Apple. Steddi never sees your payment details.

## Permissions

- **Location:** for guidance, including while the screen is locked during a drive, and to record your drives. Steddi asks for access only while you use it.
- **Precise location:** needed for turn-by-turn directions. If it is off, Steddi asks to turn it on for the drive.
- **Notifications:** for commute alerts and the offer to save a route.
- **Apple Music:** to show and control what is playing. This stays on your device.

## What we don't do

- We don't create user accounts
- We don't use analytics, telemetry or advertising
- We don't sell your data
- We don't receive your location or your drives

## Deleting your data

**Settings > Delete All Data** deletes your places, commutes, trips, routes, drives and what was recorded with them, no-go zones, reports, statistics, downloaded route and map data, and your emergency contact number. Your settings stay until you delete the app.

Deleting the app removes everything Steddi stored on the device except the emergency contact number, because iOS can keep Keychain items after an app is deleted. To remove the number, use **Delete All Data** or **Settings > Emergency contact > Remove Contact** before you delete the app.

## Contact

If you have questions about this policy, reach out at **hello@steddi.io**.
