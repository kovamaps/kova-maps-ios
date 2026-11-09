# Waypoint — MapKit edition (parked)

Waypoint is an iOS maps app I'm building to practice SwiftUI and working with real APIs. The goal is basically a smaller version of Apple Maps — same look and feel, MapKit under the hood — but with richer place info (photos, ratings, reviews) pulled from Google Places, since Apple's built-in POI data is pretty bare.

Driving, walking and bike routes, search and the map itself run on Apple's frameworks. Driving traffic colours on the route line are estimated from Apple's own live ETAs (`AppleTrafficEstimator`), so the route that's drawn is the route Apple would drive. Google covers what Apple won't give a third-party app: place content (photos, ratings, reviews), transit directions, and bike routes where Apple has no cycling coverage.

> **This is the MapKit edition — parked.** It stays close to Apple Maps and only gets fixes. Waypoint's main, actively designed edition is rendered with Mapbox and lives on [`experiment/mapbox-2`](https://github.com/xDaniel1/waypoint-ios) (the repository's front page).

> **Web edition.** Kova Maps also runs in the browser at [app.kovamaps.com](https://app.kovamaps.com), built in its own repo, [`kova-web`](https://github.com/xDaniel1/kova-web). It signs in to the same Supabase project and reads the same `sync_snapshots` row, so favorites and recents stay in step with the phone.

*(screenshots coming soon)*

## What it does

- [x] Map centered on your current location, handles denied/restricted location permission
- [x] Search with a bottom sheet like Apple Maps — category shortcuts, autocomplete, recent searches, voice search
- [x] Custom map controls (3D, compass, map style, location) positioned like Apple Maps
- [x] Local Favorites/"Places" with a quick-add button
- [x] Weather widget using WeatherKit (needs the WeatherKit capability + paid dev account to actually show up), falls back to free/keyless Open-Meteo when WeatherKit isn't available
- [x] Place detail sheet with photos, ratings, reviews, hours, phone number, website, and address (from Google Places)
- [x] In-app directions — Drive/Walk/Transit/Bike, route drawn right on the map, distance/ETA, no bouncing out to Apple Maps
- [x] Multi-stop routing — add extra stops and it routes through all of them, not just A to B
- [x] Turn-by-turn voice guidance and auto-reroute if you go off path
- [x] Course-up navigation camera that turns with you, tilts, and zooms out as you speed up
- [x] Speed limits and lane guidance on the navigation screen, sourced free from OpenStreetMap (Google's version needs a license I don't have)
- [x] Live traffic congestion drawn right on the route line, not just a badge — estimated from Apple's data, free, and it survives a reroute
- [x] Indoor maps for NYC airports, malls and stations: floor picker, rooms, and every store, restroom and escalator Apple knows about, styled like Apple Maps
- [x] Discover and city guides, photo-led shelves built from top-rated nearby places
- [x] Search along route — find gas, food, coffee, EV charging or parking mid-trip and add it as a stop
- [x] Leave-at / arrive-by planning and bicycle directions
- [x] Delete your account from inside the app (removes the account, synced data and your traffic reports)
- [x] Traffic incident reports, shared through Supabase
- [x] Trip persistence — a trip you leave survives the app being killed
- [x] Sign in with Apple or Google, with favorites and recents syncing across your devices
- [x] CarPlay
- [x] Home screen widgets and Live Activities
- [x] Siri Shortcuts ("get directions to work") and Spotlight search for favorites
- [x] On-device crash/hang diagnostics, no third-party crash SDK

Check the [Roadmap](#roadmap) below for what's done vs. what's next.

## Built with

- Swift 6 / SwiftUI
- Liquid Glass UI (iOS 26+ only)
- MapKit for the map itself
- WeatherKit for the weather widget
- Speech framework + AVFoundation for voice search and voice guidance
- Google Places API for place content (photos, ratings, reviews, hours)
- MapKit's `MKDirections` for driving, walking and cycling, with traffic colours estimated by comparing live drive times against the same stretch at night
- Google Routes API for transit and for bike routes where MapKit has no cycling coverage
- OpenStreetMap's Overpass API for speed limits, lane guidance and indoor floor geometry (free, keyless, through one shared polite client), with NYC DOT open data layered in inside the five boroughs
- MTA's real-time feeds (GTFS-Realtime for subway, SIRI for buses) for live arrival times
- Supabase (Postgres + Auth + an Edge Function for account deletion) for accounts, favorites/recents sync, and traffic reports
- ActivityKit + WidgetKit for Live Activities and home screen widgets
- CoreSpotlight + App Intents for Spotlight search and Siri Shortcuts
- MetricKit for crash/hang diagnostics — on-device only, no third-party SDK
- Plain URLSession/async-await for networking — didn't want to pull in a networking library for a project this size
- MVVM
- XcodeGen to generate the Xcode project from `project.yml` (the `.xcodeproj` isn't committed)
- No CocoaPods, just Swift Package Manager

## Setup

### You'll need

- Xcode 26+ (I'm on the Xcode 27 beta)
- iOS 26+ simulator or device
- [Homebrew](https://brew.sh)
- A Google Cloud project with the Places API (New) turned on, and an API key

### Steps

1. Clone it:
   ```sh
   git clone https://github.com/<your-account>/waypoint-ios.git
   cd waypoint-ios
   ```
2. Get XcodeGen if you don't have it:
   ```sh
   brew install xcodegen
   ```
3. Copy the secrets template and drop in your own API key:
   ```sh
   cp Secrets.xcconfig.example Secrets.xcconfig
   # edit Secrets.xcconfig and set GOOGLE_PLACES_API_KEY
   ```
   `Secrets.xcconfig` is gitignored so your key doesn't end up on GitHub. Also worth restricting the key to iOS apps in Google Cloud Console and locking it to this bundle ID (`com.danielguzman.waypoint`).

   That one key is enough to run the app. `Secrets.xcconfig.example` has three more, all optional — the app just quietly no-ops the feature without them: `MTA_BUS_TIME_API_KEY` (live bus arrivals, free), `SUPABASE_URL`/`SUPABASE_ANON_KEY` (accounts and sync), and `GOOGLE_IOS_CLIENT_ID`/`GOOGLE_IOS_URL_SCHEME` (Sign in with Google).
4. Generate the project:
   ```sh
   xcodegen generate
   ```
5. Open `Waypoint.xcodeproj` and run it.
6. If you want the weather widget working, you need a paid Apple Developer account with WeatherKit enabled for your team — otherwise it just stays hidden and everything else still works fine.

See [TESTFLIGHT.md](TESTFLIGHT.md) for shipping a beta build to testers.

### Running the tests

```sh
xcodebuild test -project Waypoint.xcodeproj -scheme Waypoint \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:WaypointTests
```

A handful of tests talk to live third-party endpoints — MTA Bus Time, Overpass, NYC Open Data.
They're skipped by default, because those are free shared services that interfere with each other
when the suite runs them back to back, and a busy endpoint shouldn't look like a broken app. Run
them deliberately when you want to check the real data path:

```sh
TEST_RUNNER_WAYPOINT_LIVE_TESTS=1 xcodebuild test ... -only-testing:WaypointTests
```

The UI suite needs location authorised on the simulator first, or the app never gets a fix and
every map assertion fails for a reason that has nothing to do with the code:

```sh
xcrun simctl privacy booted grant location-always com.danielguzman.waypoint
xcrun simctl location booted set 40.6782,-73.9442
```

The `TEST_RUNNER_` prefix is required — `xcodebuild` only forwards variables named that way into
the test process, and strips the prefix on the way in. Without it the tests just skip.

## Project structure

```
Waypoint/
├── Waypoint/
│   ├── App/            # entry point
│   ├── Models/          # Place, Review, PlacePhoto, etc.
│   ├── ViewModels/      # MapViewModel, PlaceDetailViewModel, etc.
│   ├── Views/
│   │   ├── Map/
│   │   ├── Navigation/
│   │   ├── PlaceDetail/
│   │   ├── Account/
│   │   └── Search/
│   ├── Services/        # LocationManager, GooglePlacesService, MTA/OSM services, etc.
│   ├── Accounts/        # sign in + Supabase sync
│   ├── CarPlay/         # the car-screen front-end
│   └── Resources/       # bundled MTA data, indoor venue geometry, privacy manifest
├── WaypointWidgets/     # home screen widgets + Live Activity, separate app extension target
├── WaypointTests/
├── WaypointUITests/
├── supabase/            # schema.sql + the delete-account Edge Function
├── docs/                # privacy, terms and support pages (GitHub Pages)
├── Scripts/             # archive.sh, indoor venue fetcher, device install helpers
├── ci_scripts/          # Xcode Cloud hooks
├── project.yml               # XcodeGen config, source of truth
├── Secrets.xcconfig          # gitignored, your real key goes here
├── Secrets.xcconfig.example
├── README.md
├── CHANGELOG.md
├── ROADMAP.md
├── TESTFLIGHT.md
├── RELEASE.md
└── LICENSE
```

## Architecture

High-level view of how a screen turns into an API call (or, ideally, doesn't):

```mermaid
flowchart TD
    subgraph UI["SwiftUI Views"]
        MapScreen
        SearchSheet
        PlaceDetailContent
        DirectionsCard
        NavigationBanner
        TransitItinerarySheet
        ProfileSheet
    end

    subgraph CarPlayLayer["CarPlay — a second front-end, same brain"]
        CarPlayController
        CarPlayMapViewController
    end

    subgraph VM["ViewModels — MVVM, @Observable"]
        MapViewModel
        SearchViewModel
        DiscoverViewModel
        GuidesViewModel
        IndoorViewModel
        SearchAlongRouteViewModel
        DirectionsViewModel
        NavigationViewModel
        PlaceDetailViewModel
    end

    subgraph AppleServices["Apple-only services"]
        LocationManager
        AppleRoutesService
        DrivingRoutesService
        AppleTrafficEstimator
        BicycleRoutesService
        AppleIndoorPlacesService
        ActiveTripStore
        WeatherService
        VoiceGuidanceService
        LiveActivityService
        SpotlightIndexer
        WaypointIntents
        CrashReportingService
        NetworkMonitor
    end

    subgraph GoogleServices["Google — all through GoogleAPIRequest"]
        GooglePlacesService
        GoogleTransitService
        GoogleBicycleService
    end

    subgraph FreeDataServices["Free/open data"]
        SpeedLimitService
        LaneGuidanceService
        IndoorMapService
    end

    subgraph MTAServices["MTA real-time"]
        MTARealtimeService
        MTABusRealtimeService
        MTASubwayData
    end

    subgraph AccountsSync["Accounts & sync"]
        AccountStore
        SyncCoordinator
        SupabaseBackend
        TrafficReportsService
        DeleteAccountFunction["delete-account Edge Function"]
    end

    subgraph Cache["Caching layer"]
        DiskCache["DiskCache&lt;T&gt; — TTL'd, offline fallback"]
        PhotoCache["PhotoCache — decoded off the main thread"]
    end

    subgraph Widgets["WaypointWidgets extension"]
        NextDestinationWidget
        NavigationLiveActivityWidget
    end

    subgraph External["External APIs / systems"]
        GooglePlacesAPI[("Google Places API")]
        GoogleRoutesAPI[("Google Routes API — transit, driving traffic, bike fallback")]
        SupabaseAPI[("Supabase — Postgres + Auth")]
        AppleFrameworks[("MapKit / CoreLocation / WeatherKit")]
        OpenMeteo[("Open-Meteo — free weather + AQI fallback")]
        Overpass[("OSM Overpass — speed limits, lane guidance")]
        NYCOpenData[("NYC Open Data — VZV speed limits")]
        MTAFeeds[("MTA GTFS-Realtime (subway) / SIRI (bus)")]
        AppGroup[("App Group — shared storage for widgets")]
    end

    UI --> VM
    CarPlayLayer --> NavigationViewModel
    VM --> AppleServices
    VM --> GoogleServices
    VM --> FreeDataServices
    VM --> MTAServices
    VM --> AccountsSync

    GooglePlacesService --> DiskCache
    GooglePlacesService --> PhotoCache
    GoogleTransitService --> DiskCache
    GoogleBicycleService --> DiskCache
    SpeedLimitService --> DiskCache
    LaneGuidanceService --> DiskCache
    GoogleServices -. cache miss .-> GooglePlacesAPI
    GoogleServices -. cache miss .-> GoogleRoutesAPI
    PhotoCache -. cache miss .-> GooglePlacesAPI

    AppleRoutesService --> AppleFrameworks
    LocationManager --> AppleFrameworks
    WeatherService --> AppleFrameworks
    WeatherService -. fallback .-> OpenMeteo
    DrivingRoutesService --> AppleTrafficEstimator
    DrivingRoutesService --> AppleFrameworks
    BicycleRoutesService --> AppleFrameworks
    BicycleRoutesService -. no cycling coverage .-> GoogleBicycleService
    AppleIndoorPlacesService --> AppleFrameworks
    IndoorMapService --> Overpass
    SpeedLimitService --> Overpass
    SpeedLimitService -. inside NYC .-> NYCOpenData
    LaneGuidanceService --> Overpass
    MTARealtimeService --> MTAFeeds
    MTABusRealtimeService --> MTAFeeds
    MTASubwayData -. bundled, no network .-> MTARealtimeService

    SyncCoordinator --> SupabaseBackend --> SupabaseAPI
    SupabaseBackend --> DeleteAccountFunction --> SupabaseAPI
    TrafficReportsService --> SupabaseAPI

    LiveActivityService --> AppGroup --> Widgets
```

- **Views only talk to ViewModels** — every screen (`MapScreen`, `SearchSheet`, `PlaceDetailContent`, etc.) is plain SwiftUI reading `@Observable` state, no networking or persistence code in the view layer.
- **ViewModels own the async work** — they call into `Services` and publish results back to the view; this is the MVVM boundary. `DirectionsViewModel` in particular juggles separate routing backends depending on the mode (below).
- **Each mode picks its routing provider** — walking is `AppleRoutesService` over `MKDirections`. Driving is `DrivingRoutesService` over MapKit, which is free and already includes live traffic in its ETA. MapKit won't say *where* along a route the traffic is, so `AppleTrafficEstimator` cuts the route into chunks and compares each chunk's drive time now against the same chunk at 3am: twice as long is a jam, half again as long is slow. It's coarser than a per-street feed but costs nothing and always lands on the route actually being driven. Bikes ask MapKit first (`BicycleRoutesService`) and only fall back to `GoogleBicycleService` where Apple has no cycling coverage. Transit is Google's alone, because `MKDirections` doesn't return transit legs to third-party apps.
- **Every Google call goes through a shared `GoogleAPIRequest` helper, then a cache** — it's what attaches the `X-Ios-Bundle-Identifier` header Google's key restriction requires, so `GooglePlacesService`, `GoogleTransitService` and `GoogleBicycleService` all set it the same way instead of places that could drift. Each checks `DiskCache` first and only calls out on a real miss. Photos go through a separate `PhotoCache` that also decodes bitmaps off the main thread so scrolling doesn't stutter.
- **`DiskCache<T>` is generic and TTL'd, with an offline fallback** — place details cache for 6 hours, nearby search for 2 hours (a week for "long-lived" categories like landmarks), transit routes for 3 minutes since departure times go stale fast. `NetworkMonitor` lets a place card serve stale cache instead of spinning forever when there's no connection at all.
- **Speed limits and lane guidance are free, not Google** — Google's Roads API is gated behind an Asset Tracking license this account doesn't have, so both come from OpenStreetMap's Overpass API instead, with NYC DOT's own open data layered in inside the five boroughs since OSM's coverage has real gaps on NYC residential streets. The sign/lane markers just hide when neither source has data, rather than guessing.
- **Indoor maps combine two sources** — `IndoorMapService` pulls OpenStreetMap indoor geometry (rooms, corridors, floors) for the ~660 m cell you're looking at, with bundled venue files for major NYC buildings; `AppleIndoorPlacesService` adds the shops, restrooms and escalators Apple's own POI search knows about. Apple's floor plans aren't public, so we draw our own from OSM and label them the way Apple Maps does.
- **A trip survives the app dying** — `ActiveTripStore` keeps the route and turn list on disk, so a crash or a swipe-away at a red light doesn't lose the drive. (Apple's map tiles can't be pre-downloaded by third-party apps, so this is the achievable slice of offline navigation.)
- **Real-time transit is its own path** — bundled, offline GTFS data (`MTASubwayData`) gives stop names and line geometry for free; `MTARealtimeService` (GTFS-Realtime) and `MTABusRealtimeService` (SIRI, a different protocol) hit MTA's live feeds for actual arrival times, and fall back to the static schedule if a feed's unreachable.
- **Accounts and sync are whole-snapshot, not per-item** — favorites and recents live in on-device storage and work fully signed out. Signing in hands them to `SyncCoordinator`, which pushes to Supabase (`SupabaseBackend`) on local edits and pulls once at sign-in — last-writer-wins on the whole snapshot, not a per-item merge. `TrafficReportsService` (crowdsourced incident reports) rides the same Supabase backend and just stays local-only when signed out.
- **CarPlay is a second front-end, not a second implementation** — `CarPlayController` drives the exact same `NavigationViewModel` the phone screen uses, so turn-by-turn guidance can't drift out of sync between the car screen and the phone.
- **Widgets and the Live Activity read from a shared App Group container** — `LiveActivityService`/`NavigationWidgetDataStore` write a trip snapshot there while navigating; the `WaypointWidgets` extension just reads it back on its own timeline, no IPC or push needed.
- **Crash diagnostics never leave the phone** — `CrashReportingService` subscribes to MetricKit for crash/hang reports and keeps them in a local file, no third-party crash SDK, no server.

## Roadmap

**Done**
- [x] Map + location permission handling
- [x] Search
- [x] Recents/favorites, local and synced
- [x] Place detail sheet
- [x] In-app directions
- [x] Multi-stop routing
- [x] Voice guidance + auto-reroute
- [x] Accounts / sign in (Apple + Google, synced through Supabase)
- [x] CarPlay
- [x] Speed limits, lane guidance, traffic reports
- [x] Home screen widgets + Live Activities
- [x] Siri Shortcuts + Spotlight search
- [x] Apple-routed driving with estimated traffic colours
- [x] Indoor venue maps (NYC)
- [x] Discover, city guides, search along route
- [x] Account deletion, legal pages and release process (1.0 readiness)

See [RELEASE.md](RELEASE.md) for how a build reaches testers and the App Store, and [ROADMAP.md](ROADMAP.md) for the working list — what's actually still broken, what's genuinely not possible with public APIs, and why.

**Maybe later**
- Saved lists
- Offline maps
- Android (probably not, but who knows)

## Notes

Solo project, just me working on it in feature branches. Not really looking for contributors right now but feel free to open an issue if something's broken.

## License

MIT — see [LICENSE](LICENSE).
