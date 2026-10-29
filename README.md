# Waypoint

Waypoint is an iOS maps app I'm building to practice SwiftUI and working with real APIs. The goal is basically a smaller version of Apple Maps — same look and feel, Mapbox rendering on this experiment branch — but with richer place info (photos, ratings, reviews) pulled from Google Places, since Apple's built-in POI data is pretty bare.

**This is Waypoint MB, the Mapbox edition** (installs as its own app next to the MapKit one). Mapbox Maps SDK 11.31.0 renders the phone and CarPlay maps, and this edition is where Waypoint's own design is evolving: a Liquid Glass home screen, a full-screen photo-led search page, Discover and Waypoint Guides, and layouts for iPhone Duo. The Apple-like MapKit edition lives on [`main`](https://github.com/xDaniel1/waypoint-ios).

Driving, walking and bike routes and search still run on Apple's frameworks, with driving traffic colours estimated from Apple's live ETAs (`AppleTrafficEstimator`). Google covers what Apple won't give a third-party app: place content, transit directions, and bike routes where Apple has no cycling coverage.

*(screenshots coming soon)*

## Mapbox experiment

`experiment/mapbox` swaps the renderer while preserving the existing search, routing, Google Places/Routes, Supabase, and MTA services. It does not use Mapbox Search or Navigation SDKs. Existing MapKit model types are converted at the renderer boundary.

Set `MAPBOX_ACCESS_TOKEN` to a public `pk.` token in the ignored `Secrets.xcconfig`, then run `xcodegen generate` and open `Waypoint.xcodeproj`. The `MBXAccessToken` Info.plist entry reads that setting. For Xcode Cloud, configure the same environment variable. See [Mapbox's installation guide](https://docs.mapbox.com/ios/maps/guides/install/).

Explore uses Mapbox Standard, Driving adds Mapbox traffic, Transit retains the bundled MTA overlays, and Satellite uses Standard Satellite. Google congestion remains attached to Google's route geometry. Mapbox POI taps open the existing Google-backed detail card using the place's name and coordinate. Mapbox logo and attribution controls stay above the bottom card.

Camera distance is translated to Mapbox zoom; flight paths, label placement, and map styling differ from Apple's renderer. Physical-device driving and CarPlay road testing are still needed before treating this experiment as production-ready.

## Mapbox 2 experiment

`experiment/mapbox-2` starts at `5f9aee0` and keeps the original `experiment/mapbox` branch intact.
Indoor floors and places are scoped to one mapped terminal/station outline. Nearby Apple places
are filtered to that boundary; unknown floors are identified in the directory and omitted from
floor overlays. Multiple floors and decimal levels are preserved. POI badges are tappable and
the floor picker scrolls for longer lists.

Navigation presentation uses a viewport-facing circular arrow, a screen-padded follow camera,
and timestamped GPS fixes with bounded prediction along the matched route,
and separate heading updates. Panning and overview release the camera; the bottom-left location
button restores course-up following. The map extends beneath the bottom safe area. Prediction stops advancing after 1.6 seconds without a new fix;
backgrounding or leaving the map stops the display driver. These changes do not predict route
progress or guidance. Simulator checks cover venue separation and irregular fixes; physical
road testing is still needed to assess smoothness, frame pacing, and battery use. This branch
does not add proprietary indoor geometry, a Studio style, or another city's transit data.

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
- [x] Live traffic congestion drawn right on the route line, not just a badge
- [x] Liquid Glass home: floating search pill, category chips, glass tab bar (Explore, Discover, You) and a full-screen photo-led search page
- [x] Discover and Waypoint Guides — numbered map pins and a swipeable strip that flies the map place to place
- [x] Distinct map modes (Explore, Driving, Transit, Satellite) plus a Map Light picker (Auto, Day, Dawn, Dusk, Night)
- [x] Posted speed limits anywhere in the US (Mapbox Map Matching, with OpenStreetMap fallback and NYC DOT inside the five boroughs)
- [x] Indoor maps for airport terminals and NYC venues, scoped to each venue's outline, with a floor picker and tappable POI badges
- [x] Restaurant pages with a Menu card: typical spend per person and menu pages found in the place's own photos by on-device text recognition
- [x] iPhone Duo support: layouts for the closed screen, unfolded, and wide windows with a side search panel
- [x] Smooth driving camera: timestamped GPS fixes with bounded route prediction, course-up follow camera
- [x] Search along route, leave-at / arrive-by, and account deletion from inside the app
- [x] Region gating: New York-only data (MTA, bundled venues, NYC DOT) never leaks onto other cities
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
- Mapbox Maps SDK for visible maps; MapKit retained for search, routing fallbacks, and shared geometry
- WeatherKit for the weather widget
- Speech framework + AVFoundation for voice search and voice guidance
- Google Places API for place content (photos, ratings, reviews, hours)
- MapKit's `MKDirections` for driving, walking and cycling, with traffic colours estimated from live vs. night-time drive times
- Mapbox Map Matching for nationwide speed limits
- Google Routes API for transit and for bike routes where MapKit has no cycling coverage
- OpenStreetMap's Overpass API for lane guidance, indoor geometry and fallback speed limits (free, keyless, with a second server when the first is busy), with NYC DOT open data layered in inside the five boroughs
- MTA's real-time feeds (GTFS-Realtime for subway, SIRI for buses) for live arrival times
- Supabase (Postgres + Auth) for accounts, favorites/recents sync, and traffic reports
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
xcrun simctl privacy booted grant location-always com.danielguzman.waypoint.mapbox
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
│   └── Resources/
├── WaypointWidgets/     # home screen widgets + Live Activity, separate app extension target
├── WaypointTests/
├── project.yml               # XcodeGen config, source of truth
├── Secrets.xcconfig          # gitignored, your real key goes here
├── Secrets.xcconfig.example
├── README.md
├── CHANGELOG.md
├── ROADMAP.md
├── TESTFLIGHT.md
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
        MenuPhotoDetector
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
    TrafficReportsService --> SupabaseAPI

    LiveActivityService --> AppGroup --> Widgets
```

- **Views only talk to ViewModels** — every screen (`MapScreen`, `SearchSheet`, `PlaceDetailContent`, etc.) is plain SwiftUI reading `@Observable` state, no networking or persistence code in the view layer.
- **ViewModels own the async work** — they call into `Services` and publish results back to the view; this is the MVVM boundary. `DirectionsViewModel` in particular juggles three separate routing backends depending on the mode (below).
- **Each mode picks its routing provider** — walking is `AppleRoutesService` over `MKDirections`. Driving is `DrivingRoutesService` over MapKit, which is free and already includes live traffic in its ETA. MapKit won't say *where* along a route the traffic is, so `AppleTrafficEstimator` compares each chunk's drive time now against the same chunk at 3am and colours the line accordingly. Bikes ask MapKit first (`BicycleRoutesService`) and only fall back to `GoogleBicycleService` where Apple has no cycling coverage. Transit is Google's alone, because `MKDirections` doesn't return transit legs to third-party apps.
- **Every Google call goes through a shared `GoogleAPIRequest` helper, then a cache** — it's what attaches the `X-Ios-Bundle-Identifier` header Google's key restriction requires, so `GooglePlacesService`, `GoogleTransitService` and `GoogleBicycleService` all set it the same way instead of places that could drift. Each checks `DiskCache` first and only calls out on a real miss. Photos go through a separate `PhotoCache` that also decodes bitmaps off the main thread so scrolling doesn't stutter.
- **`DiskCache<T>` is generic and TTL'd, with an offline fallback** — place details cache for 6 hours, nearby search for 2 hours (a week for "long-lived" categories like landmarks), transit routes for 3 minutes since departure times go stale fast. `NetworkMonitor` lets a place card serve stale cache instead of spinning forever when there's no connection at all.
- **Speed limits and lane guidance are free, not Google** — Google's Roads API is gated behind an Asset Tracking license this account doesn't have, so both come from OpenStreetMap's Overpass API instead, with NYC DOT's own open data layered in inside the five boroughs since OSM's coverage has real gaps on NYC residential streets. The sign/lane markers just hide when neither source has data, rather than guessing.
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
- [x] Speed limits (nationwide), lane guidance, traffic reports
- [x] Liquid Glass home, Discover and Guides
- [x] Indoor maps, iPhone Duo layouts, menu cards
- [x] Apple-routed driving with estimated traffic colours
- [x] Home screen widgets + Live Activities
- [x] Siri Shortcuts + Spotlight search

See [ROADMAP.md](ROADMAP.md) for the working list — what's actually still broken, what's genuinely not possible with public APIs, and why.

**Maybe later**
- Saved lists
- Offline maps
- Android (probably not, but who knows)

## Notes

Solo project, just me working on it in feature branches. Not really looking for contributors right now but feel free to open an issue if something's broken.

## License

MIT — see [LICENSE](LICENSE).
