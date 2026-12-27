# Audit: iOS alignment, hidden glitches and heat (#161)

Phase 1A, Opus 5.6. For GPT 6.3 Astra to check and challenge in Phase 1B. No fixes are made here.

- Base: `500170b0` (`experiment/mapbox-2`), branch `fix/ios-alignment-thermal-audit-161`.
- **Everything below comes from reading the code.** No build, test, simulator or Instruments run was made in this phase, so nothing has been seen on a screen or measured. "Arithmetic" means the numbers in the code prove it; "likely" means it needs a screenshot or trace.
- Coverage: the map screen, home chrome, trip overlay, floor switcher, Duo handling, location, timers and the main refresh services were read closely. Search, place, directions, guides and settings pages were checked for layout constants and loops, not line by line. CarPlay layout, widgets and `ViewModels/IndoorViewModel.swift` were not audited in depth.
- Paths are under `Waypoint/`. `MapScreen` means `Views/Map/MapScreen.swift`.
- Severity: High = users will meet it or it wastes notable work; Medium = visible in common states; Low = polish or rare.

## Form factors

| Form | Width | Layout | Simulator |
|---|---|---|---|
| Regular iPhone | about 375–440pt | System sheet, bottom controls | None exists. Create one in Round 2 |
| Duo folded | 466pt | In-window card, status rail on the trailing side | `CD2590FA-D269-42C2-A0DD-568337D8866D` |
| Duo unfolded | 951pt landscape, 669pt portrait | `isWideLayout` (600pt and up); card docks leading in landscape | Same simulator, unfolded |

`-WaypointDebugDeviceSize 402x874` imitates a regular iPhone on the Duo, but adds a 0.2 s timer (`App/DebugDeviceSize.swift:32`, debug builds only). Don't use it for heat or idle measurements.

## A. Alignment

### All form factors

| # | Severity | Where | What happens | Proposed fix |
|---|---|---|---|---|
| A1 | High (arithmetic) | `MapScreen:423-432`, `3589-3605`, `4729`; `Views/Map/OfflineBanner.swift` | Offline on the home screen, the banner starts 8pt under the search chrome and spans the window less 40pt a side. "Search Here" starts at 12pt and the weather chip at 20pt in the same band. The banner also reaches about 24pt into the layers button on phones. | Give the top overlays one stack: offline, then Search Here, then the chip and layers row. Failing that, publish the banner height and push the others down. |
| A2 | Medium (arithmetic) | `MapScreen:3589-3598`, `3626-3653`; `Views/Home/HomeChrome.swift:193, 212` | The right-hand column centres controls of 48 (compass, floor), 52 (location) and 58 (Directions). Trailing edges are ragged, and the separate 52pt layers button is centred 3pt nearer the edge than the column below it. | One column width token (58) and one round-button size (52). Put the layers button in a 58pt-wide frame so all centres match. |
| A3 | Medium (arithmetic) | `MapScreen:3611-3621`, `4788`, `4810-4830`, `4878`, `4328`, `4703` | Round controls change size by state: 48 on the left, 52 on the right, 48 with a card up, 60 on a trip beside a 48 location button. | Two named sizes: browse and trip. Use the trip size for the trip location button too. |
| A4 | Medium (likely) | `Views/Support/ScaledFont.swift`; fixed frames at `HomeChrome.swift:193, 212`, `MapScreen:4707-4712, 4788`, `NavigationBottomBar.swift:291, 317, 330, 349, 373`, `PlaceDetailContent.swift:319-321` | Glyphs grow with Dynamic Type but their 34–60pt frames do not, so at accessibility sizes they crowd or leave their circles. | Cap floating controls at `.accessibility1` with one shared modifier, as `NavigationBanner` does. Keep text pages uncapped. |
| A5 | Medium (likely) | `Views/Navigation/LaneGuidanceBar.swift:41, 50` | Lane cells have a fixed width and 40pt height around 26pt scaled arrows. Many lanes, or several arrows per lane, overflow. | Size the arrow from the cell, and cap its scaling. |
| A6 | Medium (likely) | `MapScreen:1117, 2664` | The map modes card is fixed at 300pt with no scrolling, so large text can be cut off. | Measure the content for the detent, or allow scrolling and add `.large`. |
| A7 | Low (arithmetic) | `HomeChrome.swift` chips (9pt vertical padding, about 38pt tall) | Under the 44pt tap minimum. | Extend the hit area to 44pt; keep the look. |
| A8 | Low (likely) | `MapScreen:4871` | The Look Around spinner is white on regular glass, so it is faint in light mode. | Drop the white tint; use `.primary`. |
| A9 | Low (likely) | `MapScreen:2800` | The inline card's grabber is white at 70%, faint on a light card with no photo. | Use `.secondary` when there is no hero photo. |
| A10 | Low (code) | `Views/Navigation/SpeedLimitSign.swift:16` | Every km/h region gets the Spanish "VELOCIDAD MAXIMA". | Choose by country; a number-only sign elsewhere. |
| A11 | Low (code) | `Views/Map/IndoorVenueControls.swift:279, 313, 401, 404, 425` | Floor label, floor banner and Browse text use fixed sizes and ignore Dynamic Type. | Move to `scaledFont` with the A4 cap. |

### Regular iPhone

| # | Severity | Where | What happens | Proposed fix |
|---|---|---|---|---|
| A12 | Low (likely) | `MapScreen:3655` | The centred "Browse <venue>" pill has no limit against the side columns; a long name on 375pt can reach them. | Limit its width to the gap between columns, then truncate. |
| A13 | Low (likely) | `Views/Guides/WaypointGuides.swift:184` | The guide close button is a fixed 56pt from the physical top. Dynamic Island phones have about a 62pt inset, so its top edge sits in the status area. | Use the safe-area top plus 8. |

### Duo folded

| # | Severity | Where | What happens | Proposed fix |
|---|---|---|---|---|
| A14 | Medium (likely) | `MapScreen:4526-4537` | In the rail layout the trip overlay is widened to the whole window. The road-name pill is centred on that width; the turn banner is inset 80pt for the rail. Their centres can differ by about 40pt. | Decide on one centre line for banner, pill and trip bar, then check on screen. |
| A15 | Low (likely) | `MapScreen:1466-1482, 1510`; `MapOrnamentLayout.statusColumnCentreInset` | Rail geometry is typed in (172, 124, 80, 70, 48). A different status cluster would break it. | Read the reserved regions where available; keep the constants as fallback. |

### Duo unfolded

| # | Severity | Where | What happens | Proposed fix |
|---|---|---|---|---|
| A16 | High (code) | `MapScreen:4375-4399`, `4504-4521` | The transit trip card and the faster-route card are not capped at `wideNavigationWidth` (520). They stretch across the window while the turn banner, lanes, notices and trip bar stay 520 and leading. | Apply the same two frames. `MapOrnamentLayout.tripCreditsBottom` assumes a full-width transit card, so change it together. |
| A17 | Medium (arithmetic) | `MapScreen:3563, 3597, 3656, 4728, 4347` | Leading edges disagree: search pill 12, but weather chip, 3D and floating controls 28. On a trip the location button is at 16. | One leading inset for wide layouts (28), including pill and chips. |
| A18 | Medium (code) | `MapScreen:3655, 3750` | The Browse pill centres on the row, not on the map left visible beside a docked card. | Offset by half the docked card's reach (`searchSheetReach`). |
| A19 | Low (code) | `MapScreen:423-432` | The offline banner on the home screen spans almost the full 951pt. | Cap at the trip width, leading. |

Settings toggles and rows use system `Toggle` and `Label`, icons scale, and no custom frames were found, so no settings alignment defect is recorded.

## B. Hidden glitches and heat

| # | Severity | Where | Mechanism and impact | Proposed fix |
|---|---|---|---|---|
| B1 | **High** (code) | `Services/RoadworkService.swift`: `refreshIfNeeded`, `RoadworkFeedWorker.events(for:)`; `MapScreen:871, 2162` | Every 30 s while fixes arrive, each covering feed goes back through the worker. A fresh cache entry avoids the download, but **the whole raw statewide feed is parsed again** (`JSONSerialization` plus date parsing) to give the same list. `snapshots = nearby` is then assigned even when unchanged, and `MapScreen` reads `roadwork.events`, so the screen and its pins are re-evaluated too. It runs off the main thread, but it is repeated CPU work for a whole drive. Up to 20 parses per 10-minute cache life. | Keep the parsed snapshot in the worker, keyed by URL and `cachedAt`. Assign `snapshots` only on a real change. Test: two refreshes, one parse, no second notification. |
| B2 | **High** (arithmetic) | `Services/LocationManager.swift:172, 282-292` | `headingFilter = 2` with a 25% blend per callback. When the phone stops turning, callbacks stop and the blend never finishes. After a steady turn in 2° steps the stored heading is left about 6° behind; larger after a fast turn. It feeds the cone and heading-up map. | After about 200 ms with no callback, settle on the last raw reading (one cancellable task). Or blend by elapsed time. |
| B3 | Medium (code) | `Services/LocationManager.swift:128-135, 200-205` | If the location stream ends by itself (permission lost), `runUpdates` exits without `stopUpdatingHeading()`, so the compass can stay on. `stop()` also keeps `smoothedHeading`, so a restart blends from an old direction. Nothing in the app calls `stopLocationUpdates()`. | Stop heading on every final exit of the current generation; clear the smoothing state. |
| B4 | Medium (code) | `MapScreen:874-880`; `Services/WeatherService.swift` | Failed weather is retried every 20 s for as long as fixes come, with no backoff. Each try is WeatherKit plus a fallback request. Once it succeeds it is never refreshed, so a long session or drive shows old weather. | Back off 20 s to 10 min, skip when offline, retry on reconnect. Refresh after about 30 min or 10 km. |
| B5 | Medium (code) | `MapScreen:420-423, 4375-4399` | The home offline banner is hidden on trips because the trip overlay has its own, but the transit branch has none. Offline transit riders are told nothing; failed-stop notices are missing too. | Show both above the transit card. |
| B6 | Medium (code) | `Views/Navigation/TransitItinerarySheet.swift:84-108` | Subway, alert and bus data refresh every 30 s with no scene check. During a trip, background location keeps the app running, so this continues with the phone locked if the sheet was left open. | Key the task on `scenePhase == .active`, as `NearbyDepartures` does. |
| B7 | Low (code) | `Views/Map/TrafficCameraSheet.swift:51-54` | The same gap: a new camera frame every 4 s with no scene check. | Same gate. |
| B8 | Low (code) | `Views/ReservedRegionAvoidance.swift:123-141` | One poll per modifier instance every 1–2 s on every iOS 27.1 iPhone, including those with no reserved regions. Small, but it wakes an idle phone for ever. #157 already stops it in the background. | Skip on devices that are not a Duo; on a Duo, slow to 5 s once stable. |
| B9 | Low (code) | `Views/ReservedRegionAvoidance.swift:192-202`; `MapScreen:1324, 1365, 1877` | Each fold signal starts two controller-tree walks (now and 600 ms later). A fold raises several signals, so walks stack up during the transition. | Hold one task and cancel it when a new request comes. |
| B10 | Low (needs a trace) | `Views/Map/MapboxMapSurface.swift:1531-1543` | At `.critical` heat, browsing still allows 60 frames a second, the same as `.serious`. | 30 at `.critical` in all modes. Agree with #160 first. |
| B11 | Low (code) | `MapScreen:163, 2411, 4015-4018` | `metresPerPoint` feeds only `accuracyRadiusInPoints`, which nothing uses. Dead code. No heat effect is claimed. | Delete both. |
| B12 | Low (code) | `MapScreen:4623` | Night mode is worked out from the clock only when the screen redraws, so 8 pm can pass unnoticed on an idle map. | One wake-up scheduled for the next boundary. |

### Checked, no fault found

- **Per-fix redraws:** the puck reaches the map through a closure (`MapScreen:1683`), not as a value read in `body`. The trip overlay's distance and time are read inside a `GeometryReader` (`4312`), so I do not claim they re-run the whole screen.
- **Map drawing at idle:** the glide display link pauses when still and stops off screen. The camera-warning glow runs only while warning.
- **Trip timers:** the 0.5 s dead-reckoning task ends with the trip. The speed-limit expiry timer stops itself. The transit 5 s loop is cheap, and it is there for underground riding.
- **Retries:** traffic reports, reroutes, tree and green tiles, indoor search and street places all have a throttle, a limit or a backoff. Green tiles are compared by id, so a retry does not upload them again.
- **Trip saving:** at most every 15 s, off the main thread.
- **Extra buildings:** switched off (`BuildingFootprintService.isEnabled = false`).
- **Announcement and update banners:** hidden during trips.

## Suggested order for fixes

1. B1, B2, B3: small, testable, and the clearest heat and accuracy gains.
2. A1, A16, B5: overlaps, stretched cards, and the missing offline notice.
3. A2, A3, A17, A18: one set of size and inset tokens, in one commit.
4. B4, B6, B7, B9, then A4–A6.
5. The rest, as time allows.

This should be one PR on `experiment/mapbox-2` with `Fixes #161` and a `CHANGELOG.md` line. B2, B3 and any other shared code may also need a paired PR for `main`; that was not checked.

## Questions for Astra

1. B1: how large are the feeds for New York and Florida, and what does one parse cost on a device? That decides whether it is truly High.
2. B2: is a settle task or time-based blending the safer choice, given `HeadingContinuityTests` and the cone's own jitter hold?
3. B3: does iOS deliver heading while the app is in the background on a trip? If so, should heading stop there too?
4. A2/A3: is the larger Directions button meant to stand out, and should 48, 52 and 60 become two sizes?
5. A14: should the folded rail layout centre on the window or on the space beside the rail?
6. A16: should transit credits then sit beside the card, as they do for driving?
7. Does the `GeometryReader` claim above hold in a SwiftUI trace?
8. Which of B8 and B10 belong to #160?

## Round 2 checks

- Create a regular iPhone: `xcrun simctl create "iPhone 17" com.apple.CoreSimulator.SimDeviceType.iPhone-17 com.apple.CoreSimulator.SimRuntime.iOS-27-1`. Use the Duo only when #160 has finished with it.
- Take home, card, trip, transit trip and floor list on all three forms, light and dark, at default and accessibility text sizes; repeat home and transit offline.
- Trace a 10-minute simulated drive before and after B1. Real heat needs a physical phone.
