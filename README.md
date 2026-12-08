# Kova Maps

Kova Maps is a maps app for iPhone that aims to be the one app you never have to switch away from: directions, places, transit, airport interiors, and driving alerts together.
Built by one developer, it brings the project previously called Waypoint under a new name.

## What it does today

**Find places**

- Search by name, category, or voice, with suggestions as you type.
- See photos, reviews, ratings, opening hours, and contact details.
- Find food, coffee, parking, gas, and EV charging nearby or ahead on a drive.
- See street-level views with Apple's Look Around where available.

**Get there**

- Drive with live traffic and estimated arrival times. Add stops and compare routes.
- Walk, bike, or take transit without opening another maps app.
- Hand a trip to Uber or Lyft from the Ride tab: the installed app opens with pickup and drop-off filled in and shows its own prices.
- Plan when to leave or arrive. Compare transit trips by time, walking, or transfers.
- See live New York subway and bus arrivals. Other cities use scheduled transit times.
- Try Connection Lab to see how a delay could affect a transfer. It is a schedule simulation, not a live prediction.

**While driving**

- Follow a turn banner, spoken directions, and automatic rerouting.
- See lane arrows and posted speed limits where the sources have data.
- Get speed-camera and red-light-camera warnings, with distance and spoken alerts.
- See road work and closures from supported feeds. Routes that avoid reported problems are preferred when available.
- Report accidents, hazards, closures, slow traffic, and speed traps. Sign in to share reports and see other drivers' reports.
- Keep a pin for the parked car when a drive ends, with walking directions back.

Camera and road-work coverage depends on the source. A missing warning does not mean a road is clear.

**Inside buildings**

- Switch floors at airports with Mapbox floor plans. Tap gates, shops, and other mapped places.
- Open **Browse** for a directory of places inside a venue.
- Explore New York stations and area malls, including Grand Central, Penn Station, Macy's, and Roosevelt Field.
- Browse Orlando International Airport (MCO), including the main terminal, four airsides, and Terminal C.

Floor plans and directories vary by building. Indoor maps are not indoor turn-by-turn directions.

**Offline maps**

- Choose **Download route for offline** to save the surrounding map on the phone.
- View download sizes and delete saved areas in Settings → Offline Maps.
- Downloads cover up to 150 km per side. New routes and live information still need a connection.

**Discover and Guides**

- Browse nearby places through photos and guides built from highly rated places.
- Follow numbered map pins and swipe from one stop to the next.

**Your stuff**

- Keep saved places and recent searches without an account. Set Home and Work.
- Sign in with Apple or Google to sync saved places and recents across devices.
- Delete the account from the Profile sheet, including its saved-place backup and traffic reports.
- Send feedback with an optional screenshot and location.

**iPhone Duo**

- Layouts adapt to folded and unfolded screens, with panels beside the map on wider displays.
- Place cards, directions, and search use a horizontal status bar on the closed screen.

**CarPlay**

- Use the car display for maps, saved destinations, and driving guidance.
- Phone and CarPlay use the same navigation logic to keep the trip in step.

## How it all connects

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

## How it stays fast and cheap

A cache is a saved copy of something the app already fetched. Kova Maps checks these copies before asking an outside service again. This cuts waiting, mobile data use, and repeated paid requests. Some saved information can still open when the connection drops.

- **Places:** details last 6 hours; nearby results last 2 hours, or 7 days for categories that rarely change.
- **Photos:** saved for 14 days and prepared away from the work that draws the screen.
- **Routes:** Google transit results last 3 minutes; Google bike routes last 15 minutes. Old transit results are not passed off as current departures.
- **Indoor plans:** the public `waypoint-site` project builds OpenStreetMap plans nightly and publishes them on [GitHub Pages](https://xdaniel1.github.io/waypoint-site/). Its CDN—a network that delivers saved files—serves plans before the app tries public OpenStreetMap servers. Some plans also ship with the app.
- **Offline maps:** downloaded map areas stay on the phone and can be managed in Settings.

## Where the data lives and how it grows without an update

Supabase holds tables: lists of records that the app can read over the internet. Venue and feed lists refresh once per launch, with bundled and saved copies as a fallback.

- **`venues`:** airports, stations, and malls, with their names and locations. Add an enabled row for a venue with available plans, and every connected phone gets it on its next launch refresh.
- **`incident_feeds`:** addresses of supported state road-work feeds. Add an enabled row for a compatible public WZDx feed, and every connected phone gets it on its next launch refresh.
- **`traffic_reports`:** what drivers report, including speed traps, with a location and time. Add a report and other signed-in phones nearby can receive it on their next refresh; old reports stop appearing.
- **Accounts and `sync_snapshots`:** each account's saved places and recent searches. Each person can read and change only their own backup. Sync replaces the saved list as a whole, so concurrent edits can overwrite each other.
- **`feedback`:** messages sent to the developer. The app can submit feedback but cannot read other people's submissions. Attached screenshots go into private storage.

Adding a venue does not create a missing floor plan. New feed formats also need code support.

The separate public [waypoint-site repository](https://github.com/xDaniel1/waypoint-site) handles nightly indoor-plan publishing. A conversion script can also turn published Apple IMDF files—an indoor-map file format—into plans the app understands.

## Privacy, in one breath

Location and searches go to the providers needed to answer them. Signing in adds a name, email, account ID, and synced places and recents; shared road reports include their location and account link. There are no ads or advertising tracking. Mapbox collects location, usage, and diagnostic information for its services and analytics; its map information button offers a telemetry opt-out. The app's crash reports stay on the phone. Feedback can include a screenshot and basic diagnostics; diagnostics start enabled, while approximate location requires opting in. Voice search uses Apple's speech recognizer; recordings are not stored or sent to the developer. Contacts, health, financial information, browsing history, purchases, and advertising data are not collected.

Deleting an account removes its sync backup and traffic reports. Feedback remains with its account link removed; its message, optional contact details, and attachments are not automatically deleted. See the [privacy disclosure draft](PRIVACY_LABEL.md) for the full breakdown.

## Status

Kova Maps is preparing for TestFlight, Apple's beta-testing service. It is built for iPhone on iOS 26 or later.

Maps, place search, and directions work nationwide where providers have coverage. New York has the deepest support, especially live transit, local speed limits, and station interiors. Physical driving and CarPlay testing are still needed before a wider release.

Road-work coverage starts with Minnesota, New Jersey, Washington, and Arizona's Maricopa region. These feeds cover work zones, not every crash or closure nationwide. The [feed inventory](docs/INCIDENT_FEEDS.md) separates working sources from candidates still being checked.

Next: more state feeds and live transit feeds for more cities. Android and web are longer-term plans. See [CHANGELOG.md](CHANGELOG.md) for shipped changes.

## For developers

- Requirements: Xcode 27, an iOS 26+ simulator or device, and XcodeGen (`brew install xcodegen`).
- Copy `Secrets.xcconfig.example` to the ignored `Secrets.xcconfig`; use a public `pk.` Mapbox token and a Google key with Places API (New) and Routes API enabled.
- Optional keys: `SUPABASE_URL` (bare host), `SUPABASE_ANON_KEY` (publishable/anon only), `GOOGLE_IOS_CLIENT_ID`, and `GOOGLE_IOS_URL_SCHEME`. No Google or MTA key: those stay on Kova's server, and `Scripts/check-release-secrets.sh` refuses a build that carries one.
- **Rollout order for build 85:** before build 85 ships, the database needs the full iOS schema (`supabase/schema.sql`), or kova-web's `20261205140000` together with its after-mobile `20261205150000` (which drops Tower's `sync_snapshots_touch` clamp). The version-only migration is not enough. Without the `version` column, build 85 stops syncing places. Steps and checks: [TESTFLIGHT.md](TESTFLIGHT.md) step 3b.
- For accounts, apply [supabase/schema.sql](supabase/schema.sql) and configure Apple/Google sign-in. WeatherKit needs the capability and paid Apple Developer membership.
- The standalone schema limits each traffic reporter to 3 inserts per UTC hour during their first 24 hours and 10 per hour afterward. Withdrawing a report keeps the count for that hour. The [SQL test](supabase/tests/traffic_report_limits.sql) exercises the limits on a disposable database.
- On a Tower-managed database, apply the iOS schema after Tower migration 0027. Keep `supabase/admin.sql` for standalone installs. The iOS schema preserves Tower's screenshot upload gate, report policies, speed-limit filters and snapshot size cap. Its venue and incident-feed rows are seeds only: re-applying it never changes a row that already exists, so an edit made in Tower (a feed turned off, a venue's radius) stays.
- The newest-wins trigger replaces Tower's snapshot timestamp clamp and the web's earlier version-only trigger. It commits the validated timestamp and rejects writes more than five minutes ahead. The web's after-mobile migration (`supabase/after-mobile/20261205150000_sync_snapshots_newest_wins.sql` in kova-web) uses the same acceptance rules and also drops Tower's `sync_snapshots_touch` clamp. Coordinate the trigger rollout before enabling newest-wins on a shared project.
- Run `supabase/tests/schema_compatibility.sh /path/to/kova-admin /path/to/kova-web` on local PostgreSQL to check the standalone schema and the Tower overlay. The web checkout is optional.
- Generate: `xcodegen generate`; then open `Waypoint.xcodeproj`. Existing project and target names still use Waypoint.
- Build: `xcodebuild build -project Waypoint.xcodeproj -scheme Waypoint -destination 'generic/platform=iOS Simulator'`.
- Tests: `xcodebuild test -project Waypoint.xcodeproj -scheme Waypoint -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:WaypointTests`.
- Live endpoint tests are opt-in: prefix that command with `TEST_RUNNER_WAYPOINT_LIVE_TESTS=1`. UI tests need simulator location permission and a simulated location.
- [Scripts/archive.sh](Scripts/archive.sh) creates and exports a Release archive; it does not upload it. See [TESTFLIGHT.md](TESTFLIGHT.md) for signing and distribution.
- `Scripts/remote-install.sh` lives in the sibling `Waypoint iOS` checkout, not this one; it builds Release by default and serves private device installs over Tailscale.
- [fetch_indoor_venues.py](Scripts/fetch_indoor_venues.py) refreshes bundled indoor data; [imdf_to_indoor.py](Scripts/imdf_to_indoor.py) converts IMDF archives.
- Sibling repositories: [waypoint-ios](https://github.com/xDaniel1/waypoint-ios) holds the MapKit edition; [waypoint-site](https://github.com/xDaniel1/waypoint-site) publishes the public site and nightly indoor plans.
