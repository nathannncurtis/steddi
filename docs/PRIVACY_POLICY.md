# Steddi Privacy Policy

**Effective date:** December 31, 2026

## The short version

Steddi has no accounts, no ads, no analytics and no tracking, and we run no servers. Your commutes, routes and drive history are stored on your device.

Navigation does need outside services. To find routes, speed limits, cameras and weather, Steddi sends locations and parts of your route to the services listed below. They get no name or account from Steddi, but like any website they see your device's IP address. Spotify is the exception: if you connect it, it knows the account you signed in with.

## What Steddi stores on your device

- Saved places, commutes, trips, routes and no-go zones
- Drive history, including the GPS trace of each drive
- How the phone turned and when the car stopped on each of those drives, and GPS positions too rough for the trace. Steddi uses them on your phone to fill in roads where GPS was lost, and never sends them. They are deleted with the drive or with Delete All Data. Otherwise, a later drive's save deletes them once they are 60 days old or 60 newer drives have been kept.
- Road and camera reports you add. They are not sent to anyone.
- A problem report when CarPlay stops showing Steddi's cards: the times and kinds of updates sent to the car and CarPlay's own messages. It leaves your phone only if you share it, and Delete All Data removes it.
- Your settings
- An emergency contact if you add one (the number, and the name and kind of number when you pick it from Contacts), encrypted in the iPhone's Keychain
- Roughly where you were last, to about 70 miles, to work out sunset
- The keys to your Spotify account if you connect it, encrypted in the iPhone's Keychain. Steddi never sees your Spotify password.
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

**OpenStreetMap data servers, known as Overpass** (`overpass.private.coffee` and `overpass-api.de`)
- The area around your route, or around you if you leave it, to download roads, speed limits, cameras and tunnels
- The areas around and between your saved places, commute ends and trip stops, to download their roads ahead of time. This happens when you are not driving, on Wi-Fi or another connection that is not metered.
- Steddi asks these servers in the order listed and moves to the next one only if the one before it fails.

**GitHub** (`github.com`)
- Steddi first looks for road map files that it publishes on GitHub. Each request asks for the part of a region's file that covers the area around your route, around you if you leave it, or around and between your saved places.

**Spotify** (`accounts.spotify.com`, `api.spotify.com` and `i.scdn.co`), only if you connect it
- You sign in on Spotify's own page, and allow Steddi to see what your account is playing and on which device. Steddi can't change what plays.
- While you drive and another app is playing sound, Steddi asks Spotify what your account is playing, to show the song on the map. It downloads the cover from the address Spotify gives, which is on its image server.
- Steddi sends Spotify no location and nothing about your drive. It keeps the song only while it is on screen.
- Spotify's privacy policy applies.

Except for Spotify, these requests identify the app as Steddi. They do not identify you. We do not control how long these services keep their logs.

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
- **Apple Music:** to show and control what is playing, on the phone and in CarPlay. This stays on your device.

## What we don't do

- We don't create user accounts. Connecting Spotify uses the account you already have.
- We don't use analytics, telemetry or advertising
- We don't sell your data
- We don't receive your location or your drives

## Deleting your data

**Settings > Delete All Data** deletes your places, commutes, trips, routes, drives and what was recorded with them, no-go zones, reports, statistics, downloaded route and map data, your emergency contact and the Spotify connection. Your settings stay until you delete the app.

**Settings > Disconnect Spotify** deletes only the Spotify connection. To also end it at Spotify, remove Steddi under Apps on your Spotify account page.

Deleting the app removes everything Steddi stored on the device except the emergency contact and the Spotify connection, because iOS can keep Keychain items after an app is deleted. To remove both, use **Delete All Data** before you delete the app. To remove one, use **Settings > Emergency contact > Remove Contact** or **Settings > Disconnect Spotify**.

## Contact

If you have questions about this policy, reach out at **hello@steddi.io**.
