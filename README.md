<p align="center">
  <img src="./Waypoint/Resources/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="88" height="88" alt="Kova Maps app icon" />
</p>

<h1 align="center">Kova Maps</h1>
<p align="center"><strong>Driving, live NYC transit, and airport maps in one iPhone app.</strong></p>
<p align="center">
  <a href="#what-you-can-do">Features</a> ·
  <a href="#build-from-source"><strong>Build from source</strong></a> ·
  <a href="./CHANGELOG.md">Changelog</a> ·
  <a href="./ROADMAP.md">Roadmap</a>
</p>

<p align="center">
  <img src="./docs/readme/kova-hero.svg" width="100%" alt="Illustrated route with three stops. Every leg of the trip, one map." />
</p>

Kova Maps is built for trips that don’t end at the curb. Compare routes, check your next subway or bus, or switch floors to find a gate without opening another app.

## What you can do

- **Drive with more context.** Compare routes and stops, follow spoken turn-by-turn guidance, and see traffic, lane guidance, speed limits, and road alerts where supported.
- **Catch the next ride.** Check live NYC subway and bus arrivals when the feeds are available. Compare transit options by travel time, walking, or transfers. Connection Lab simulates a missed transfer; it doesn’t predict one.
- **Find your way inside.** Switch floors and browse gates, shops, and other points of interest at supported airports and venues, including Orlando International, Penn Station, and Grand Central. This is floor-plan browsing, not indoor turn-by-turn navigation.
- **Find and save places.** Search by name, category, or voice. Browse photos and hours where available, save favorites, or find your parked car after a trip.
- **Take the map offline.** Download the map around a route. New routes and live information still need a connection.

## Where it works

Built for **iPhone on iOS 26 or later**. New York City has the deepest transit and local data coverage. Traffic alerts, speed limits, indoor maps, and other provider-backed features vary by location. CarPlay code is in the repo; device availability depends on the build and Apple entitlements. See the [changelog](./CHANGELOG.md) for what’s in the current source and the [roadmap](./ROADMAP.md) for what’s next.

## Build from source

Use Xcode 27, an iOS 26+ simulator, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
cp Secrets.xcconfig.example Secrets.xcconfig
# Add your own public Mapbox token to Secrets.xcconfig, then:
xcodegen generate
open Waypoint.xcodeproj
```

Run the `Waypoint` scheme on an iOS simulator. The project and scheme still use the original Waypoint name. The [example configuration](./Secrets.xcconfig.example) documents additional keys for places, live bus arrivals, sync, and sign-in. Never commit real keys. For device signing and beta distribution, see [the TestFlight guide](./TESTFLIGHT.md).

```sh
xcodebuild test -project Waypoint.xcodeproj -scheme Waypoint \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:WaypointTests
```

Live endpoint tests are opt-in (`TEST_RUNNER_WAYPOINT_LIVE_TESTS=1`). UI tests need simulator location permission and a simulated location.

## Technical notes

SwiftUI handles the interface, Mapbox draws the map, and the app combines routing, search, and transit sources. Supabase handles optional account sync, reports, and feedback.

- [Indoor maps](./docs/INDOOR.md)
- [Transit](./docs/TRANSIT.md)
- [Road-work feeds](./docs/INCIDENT_FEEDS.md)
- [Privacy](./docs/privacy.md)
- [Source code license](./LICENSE)

<details>
<summary>Architecture, providers, caching, and data</summary>

### How it all connects

- **The screen you see:** SwiftUI views draw the buttons, cards, and panels. Mapbox draws the map.
- **The brains behind each screen:** view models keep track of selections, routes, and what to show next.
- **Connections to the outside world:** services request places, directions, weather, and road information.
- **Copies kept nearby:** caches save answers and photos on the phone so repeat visits load faster.
- **The database in the cloud:** Supabase stores accounts, synced places, shared reports, and growing lists of venues and road-work feeds.

```text
+-----------------------+
| Phone app             |
| Screens + view models |
+-----------+-----------+
            |
            v
+-----------------------+     +------------------------+
| Services              |---->| Outside providers      |
| Check phone caches    |<----| Maps, routes, places,  |
| before asking again   |     | transit, weather, roads|
+-----------+-----------+     +------------------------+
            ^
            | read / write
            v
+-----------------------------------------------------+
| Supabase                                            |
| Accounts + sync_snapshots | traffic_reports          |
| venues | incident_feeds   | feedback (send only)      |
+-----------------------------------------------------+
```

**Who provides what**

- **Mapbox:** the map itself, traffic colouring, airport floor plans, and an additional source of nationwide speed limits.
- **Apple:** driving routes and arrival estimates, walking routes, search autocomplete, Look Around, and weather through WeatherKit. Bike routes try Apple first.
- **Google:** place details, photos, reviews, transit routes, and bike routes where Apple has no coverage.
- **OpenStreetMap:** speed limits outside NYC and fallback coverage, lane guidance, indoor plans, and mapped speed and red-light cameras.
- **MTA and NYC Open Data:** New York live transit times and city speed limits.
- **State transport agencies and partners:** road-work feeds in WZDx, a shared format for construction and closure information.
- **Supabase:** accounts, sync, shared reports, feedback, and the venue and feed tables.
- **Open-Meteo:** air quality and backup weather when WeatherKit cannot answer.

Apple's travel times also help estimate traffic along the chosen route. That estimate is separate from Mapbox's road traffic colours.

**Free sources:** Apple's in-app routing, OpenStreetMap, MTA, NYC Open Data, and the four bundled road-work feeds have no per-request charge to this project.

**Running costs:** Google requests are billed; [Mapbox](https://www.mapbox.com/pricing) and [Supabase](https://supabase.com/pricing) have free allowances and paid usage or plans. [WeatherKit](https://developer.apple.com/weatherkit/) includes an allowance with paid Apple Developer membership. [Open-Meteo](https://open-meteo.com/en/pricing) is free within its non-commercial limits; commercial use needs a subscription.

### How it stays fast and cheap

A cache is a saved copy of something the app already fetched. Kova Maps checks these copies before asking an outside service again. This cuts waiting, mobile data use, and repeated paid requests. Some saved information can still open when the connection drops.

- **Places:** details last 6 hours; nearby results last 2 hours, or 7 days for categories that rarely change.
- **Photos:** saved for 14 days and prepared away from the work that draws the screen.
- **Routes:** Google transit results last 3 minutes; Google bike routes last 15 minutes. Old transit results are not passed off as current departures.
- **Indoor plans:** the public `waypoint-site` project builds OpenStreetMap plans nightly and publishes them on [GitHub Pages](https://xdaniel1.github.io/waypoint-site/). Its CDN—a network that delivers saved files—serves plans before the app tries public OpenStreetMap servers. Some plans also ship with the app.
- **Offline maps:** downloaded map areas stay on the phone and can be managed in Settings.

### Where the data lives and how it grows without an update

Supabase holds tables: lists of records that the app can read over the internet. Venue and feed lists refresh once per launch, with bundled and saved copies as a fallback.

- **`venues`:** airports, stations, and malls, with their names and locations. Add an enabled row for a venue with available plans, and every connected phone gets it on its next launch refresh.
- **`incident_feeds`:** addresses of supported state road-work feeds. Add an enabled row for a compatible public WZDx feed, and every connected phone gets it on its next launch refresh.
- **`traffic_reports`:** what drivers report, including speed traps, with a location and time. Add a report and other signed-in phones nearby can receive it on their next refresh; old reports stop appearing.
- **Accounts and `sync_snapshots`:** each account's saved places and recent searches. Each person can read and change only their own backup. Sync replaces the saved list as a whole, so concurrent edits can overwrite each other.
- **`feedback`:** messages sent to the developer. The app can submit feedback but cannot read other people's submissions. Attached screenshots go into private storage.

Adding a venue does not create a missing floor plan. New feed formats also need code support.

The separate public [waypoint-site repository](https://github.com/xDaniel1/waypoint-site) handles nightly indoor-plan publishing. A conversion script can also turn published Apple IMDF files—an indoor-map file format—into plans the app understands.

</details>
