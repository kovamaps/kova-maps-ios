# Performance audit for #160 (Phase 1A)

Root causes behind the five #160 numbers, measured on `500170b0` (branch `perf/ios-deep-speed-memory-160`), 2026-12-25. Nothing here is implemented. It is written for GPT 6.3 Astra to challenge before any fix is agreed.

All `file:line` references are to the unmodified `500170b0` source. SDK references are to MapboxMaps 11.31.0 (`Sources/MapboxMaps/…`).

## Summary

| Metric | #157 figure | Before, this audit (median, range, n) | Main cause | Best first fix |
|---|---|---|---|---|
| Cold launch → map loaded | 3,092 ms | **3,190 ms** (3,103–4,053, n=6) | About 1,400 ms passes before our code runs, **about 1,150 ms of it from two Apple frameworks**; then a ~700 ms first SwiftUI frame; then style load and mounting 98 layers | Stop loading AuthenticationServices and PhotosUI at launch |
| Longest launch stall | 1,557 ms | **1,668 ms** (1,521–1,792, n=6) | The run loop never rests between the first frame and the map being up: a chain of steps, not one function | Don't mount empty indoor and plan layers at launch |
| Memory after launch | 139.1 MB | **139.8 MB** (138.3–141.9, n=6) | Mapbox: C++ heap and Metal buffers. Kova's own Swift data is about 5 MB | Empty layers (−13 MB); fine detail (−16 MB, visible) |
| Peak, switching cities (Transit) | 201.6 MB | **212.1 MB** (200.4–215.1, n=3) | **Bus routes: about 50 MB of the peak. Rail: about 24 MB** | Give the map only the streets near the view |
| Rapid interaction | 17.8 fps | **14.7 fps** (22.4 / 5.5 / 20.4 / 8.9, n=4) | Sheets, mostly search (~150 ms per open) and layers (~67 ms). The camera alone runs at 57 fps | Stop search and sheets from rebuilding and re-laying the whole screen |

Four findings that change the plan:

1. **Over a third of cold launch is two frameworks used only for signing in and attaching a screenshot.** An empty app reaches its code in 243 ms. Linked to Kova's system frameworks it takes 1,417 ms, the same as Kova. #157 treated this time as a fixed cost of the simulator. A phone may show much less of it.
2. **The city spike is the bus routes, not the tile cache.** Without them the peak falls from 207–221 MB to 161–165 MB.
3. **Making the map's content cheaper will not fix the rapid-interaction rate.** Freezing it completely gave no gain. The cost is SwiftUI and Core Animation work for the sheets.
4. **There is a correctness bug.** In 2 of about 16 launches of the instrumented build, neither "map loaded" nor "map idle" arrived. The map drew, but without the location dot. The fallback from #157 needs one of those two events, so it does not cover this.

## How it was measured

- iPhone Duo simulator (iOS 27.1), voice muted, optimized Debug build, no physical phone.
- Build:

  ```sh
  xcodebuild -project Waypoint.xcodeproj -scheme Waypoint -configuration Debug \
    -destination 'platform=iOS Simulator,id=CD2590FA-D269-42C2-A0DD-568337D8866D' -derivedDataPath <tmp> \
    'SWIFT_OPTIMIZATION_LEVEL=$(KOVA_OPT_$(TARGET_NAME):default=-O)' \
    KOVA_OPT_IssueReporting=-Onone KOVA_OPT_IssueReportingPackageSupport=-Onone \
    SWIFT_COMPILATION_MODE=wholemodule ENABLE_DEBUG_DYLIB=NO ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO build
  ```

- Every run is a fresh launch through `agent-device open com.danielguzman.waypoint.mapbox --relaunch` with these arguments. Results are read from `Library/Caches/bench.jsonl`.

  | Metric | Launch arguments, besides `-WaypointDebugCamera 40.7549,-73.984,z15.5 -waypoint.voiceMuted YES` | Field |
  |---|---|---|
  | Launch | `-WaypointBench launch` | `mapLoaded` |
  | Stall | same runs | longest main-thread turn (`Waypoint/App/DebugBench.swift:265`) |
  | Memory after launch | same runs | `memory.launch` → `footprintMB` |
  | City peak | `-WaypointBench cities -WaypointDebugMapMode transit` (5 s per city; `flick` holds 0.3 s) | `memory.cities` → `footprintPeakMB` |
  | Rapid interaction | `-WaypointBench storm` | `storm` → fps |

- **Baseline** figures come from the unmodified build. **Attribution** figures come from a second build with counters and on/off switches in Kova and in the Mapbox SDK, compared only against its own "base" runs. That instrumentation has been removed.
- Timings from `sample` are used only as shares of time, because sampling roughly doubled launch time.
- The baseline ran with a load average of 3–4. Its slowest launch (4,053 ms) was the first after installing. Two earlier baselines, taken while the Mac was busier, gave launch medians of about 3,470 ms (n=10) and 3,327 ms (n=3) and 3.5–20.4 fps, so **compare fixes only in alternating runs, never against this table**.

## 1 and 2. Cold launch and the launch stall

### Where the time goes (attribution build, median of 4 base runs)

| Step | Reached at | Cost |
|---|---|---|
| Process start → `WaypointApp.init` | ~1,400 ms | **~1,400 ms** of loading libraries, before our code |
| `WaypointApp.init` (`Waypoint/App/WaypointApp.swift:18`) | ~1,415 ms | ~15 ms |
| First SwiftUI frame of `MapScreen` | 2,124 ms | **~700 ms**, of which `MapView.init` is 145–212 ms |
| Style loaded | 2,380–2,850 ms | Mapbox parsing the Standard style |
| Map loaded | 3,169 ms | includes mounting 98 layers |

The 1,532 ms stall covers everything after the first line. The run loop never reaches its rest point in that time, so each step below adds to one long turn.

### Root causes

1. **AuthenticationServices and PhotosUI, about 1,150 ms before `main`.** I timed process start → `App.init` in an empty SwiftUI app with different frameworks linked:

   | Empty app linked to | Quiet Mac | Busier Mac (median of 5) |
   |---|---|---|
   | Nothing extra | 243 ms (n=5) | – |
   | All 37 public system frameworks Kova links | **1,417 ms** (n=5) | 2,058 ms |
   | The same, without these two | – | **509 ms** |
   | Only these two | – | 1,830 ms |
   | AuthenticationServices alone / PhotosUI alone | 1,313 / 1,497 ms (n=1 each) | – |
   | Any one of the other 35 | 235–458 ms (n=1 each) | – |

   Either one costs nearly the full amount, so they probably share the expensive part, and **removing only one gains little**. Kova uses them in `Waypoint/Accounts/AppleSignIn.swift:1`, `Waypoint/Services/SyncCoordinator.swift:1`, `Waypoint/Views/Account/ProfileSheet.swift:1` (the Apple button, `:198`) and `Waypoint/Views/Account/FeedbackForm.swift:1` (the photo picker, `:137`). Supabase Auth and AppAuth import AuthenticationServices too.

   Relinking Kova with `-delay_framework` for these **fails**. The linker reports that references to the SwiftUI sign-in button "cannot be delayed". So a fix must first remove the two SwiftUI views from the main binary. I have not shown the gain in Kova itself, only in the empty app.
2. **Kova mounts indoor layers everywhere, including where there is no venue.** `MapboxIndoorLayers` (`Waypoint/Views/Map/MapScreen.swift:1941`) and three `IndoorPlanLayers` (`:1956`, `:1965`, `:1990`) are always present, empty or not. Leaving them out:

   | | Base (n=4) | Without them (n=3) | Difference |
   |---|---|---|---|
   | Map loaded | 3,169 ms | 3,020 ms | −149 ms |
   | Longest stall | 1,532 ms | 1,334 ms | **−198 ms** |
   | Style-reload walk | 172 ms | 64 ms | −108 ms |
   | Memory after launch | 139.7 MB | 126.4 MB | **−13 MB** |

   Each plan instance brings three GeoJSON sources and 14 or more layers (`Waypoint/Views/Map/IndoorPlanLayers.swift:70`). The airport layers also open a second `mapbox-streets-v8` source everywhere (`Waypoint/Views/Map/MapboxIndoorLayers.swift:74`, `:79`).
3. **The same content is walked again and again before the style is ready.** On each SwiftUI pass before that, the SDK evaluates the whole content tree and throws it away (`ContentBuilders/Tree/MapContentReconciler.swift:56`): 109 ms over about 4 passes. Turning this off saved only 79 ms of launch and 54 ms of stall, because the work partly moved into the reload walk (172 → 384 ms).
4. **Every update moves every layer.** `MountedLayer.tryUpdate` calls `moveStyleLayer` whether or not anything changed (`ContentBuilders/MapStyleContent/MapStyleMountedComponents.swift:71`). One launch made 908–971 layer updates, of which 13 were real changes. Content updates took 234 ms in total.
5. **Closures defeat the SDK's "nothing changed" check.** It skips a content value only if all its stored properties compare equal (`Foundation/PropertiesEquality.swift:2`), and a closure never does. That affects `IndoorPlanLayers` (`IndoorPlanLayers.swift:65`, `:68`), `IndoorLookInsideLayer` (`IndoorLookInsideLayer.swift:33`) and `StreetPlaceLayers` (`StreetPlaceLayers.swift:29`, whose `Content` at `:20` is not `Equatable` either).
6. **The first frame builds the whole screen.** `MapScreen` creates 36 `@State` objects with initial values (from `MapScreen.swift:35`), including voice guidance, live activity, roadwork and rerouting, and its `body` (`:953`) covers every mode. I have the ~700 ms total but not a split per object.
7. **Fine detail.** With facades and landmark icons off (`Waypoint/Views/Map/MapboxMapSurface.swift:400`, `:455`, `:459`) launch was 215 ms and the stall 129 ms shorter (n=3).

These savings overlap and can't be added up.

## 3. Memory after launch

### Where it is (one run, 143 MB)

| Part | Size |
|---|---|
| Small heap allocations | 74 MB |
| Untagged regions, about 1,900, matching the ~1,897 simulator Metal buffers | 42 MB |
| Library data (`__DATA`) | 15 MB |
| Stacks, page tables, other | ~12 MB |

By owner, the heap is almost all C and C++ objects (86.6 MB, mostly Mapbox). Kova's own Swift data is about 5 MB, so trimming our models will not move this number.

### Root causes

| Cause | Where | Measured |
|---|---|---|
| Facades and landmark icons | `MapboxMapSurface.swift:455`, `:459` | **−16 MB** settled; launch peak falls from 232–247 to 180–190 MB |
| Empty indoor and plan layers | `MapScreen.swift:1941`, `:1956`, `:1965`, `:1990` | **−13 MB** |
| Tile cache of 160 MB on large phones | `Waypoint/Models/DeviceCapacity.swift:26`, set at `MapboxMapSurface.swift:687` | No change after launch in Transit (173 MB either way). Not tested in Explore |

**A larger number nobody was tracking:** in Explore, the footprint peaks at 232–247 MB *during* launch and then settles near 140 MB. That is higher than the city-switch peak in #160.

## 4. Peak memory while switching cities

### What each part costs (Transit, attribution build, 2 runs each)

| Variant | After launch | Peak | At the end |
|---|---|---|---|
| Base | 173 / 175 MB | **221 / 207 MB** | 158 / 157 MB |
| Tile cache 48 MB instead of 160 | 173 / 173 | 192 / 202 | 150 / 145 |
| No bus routes | 148 / 149 | **161 / 165** | 145 / 144 |
| No bus routes, no rail | 126 / 125 | **140 / 138** | 137 / 136 |

So the average peak of 214 MB is roughly **51 MB of bus routes, 24 MB of rail, and 139 MB of map**. A smaller tile cache takes off about 17 MB, but its two runs differ by 10 MB.

The spike comes early: New York alone reaches 192–193 MB during launch, and London and Paris raise it to the peak. Later cities never exceed it. Memory does come back, to 146–148 MB by Berlin, so this is **not a leak**. It is the cost of building and handing over one large city while the previous one is still held.

### Root causes

1. **A whole city's bus streets go to the map at once.** `updateBusRoutes` loads up to two cities (`Waypoint/ViewModels/TransitMapModel.swift:164`) and `showBusRoutes` hands over every street in them (`:191`), however little is on screen. `MapboxTransitLayers.update` then replaces the whole source (`Waypoint/Views/Map/MapboxTransitLayers.swift:85`).
2. **The map's own copy is the expensive one.** In New York the heap is 191 MB with bus routes and 145 MB without. Of that 46 MB, about 38 MB is C and C++ memory and about 7 MB is Swift.
3. **Every street is its own feature with its own dictionary** (`TransitMapModel.swift:325`). That added about 16,000 dictionaries and 136,000 small allocations for New York.
4. **Several copies live at once:** the per-city store (`TransitMapModel.swift:86`), the flattened copy (`:191`), the copy kept in the layers object (`MapboxTransitLayers.swift:72`), and the map's. Swift shares storage between some of these.
5. **The old city stays until the new one is ready** (`TransitMapModel.swift:189`). This avoids a blank map, and it is why two cities overlap at the peak.
6. **Rail for up to six cities is kept after leaving** (`:99`, `:243`). The rail switch shows ~24 MB in total; I did not separate the kept cities from the visible one.

Explore mode, one run: it peaked at 243 MB during launch, never went above that while switching, and ended at 196 MB, 56 MB above where it started. With no Transit data loaded, tiles are the likely reason, but I did not test that.

## 5. Rapid interaction

The benchmark swings the camera every frame and taps something every 125 ms for 12 s: a place, a floor, search, or layers (`DebugBench.swift:159`).

**Memory:** in the final baseline the footprint peaked at 379–432 MB during this run, about twice the city-switch peak, and was still 188–306 MB four seconds after it. I did not find out why.

### What limits it (attribution build)

| Variant | fps |
|---|---|
| Everything (base) | 11.9 / 4.5 / 16.9 |
| Camera only, no taps | **56.5 / 58.5** |
| Camera and place cards only | **52.7 / 54.8** |
| Taps only, camera still | 13.4 / 37.4 |
| Everything, map content frozen | 6.3 / 10.9 |
| Everything, layer moves off | 23.0 / 13.0 / 14.6 (inconclusive) |

Mapbox draws fast enough, and place cards are nearly free. What is left is search, layers and floors. Cost per open at Grand Central:

| Action | Later opens | Worst frame, later opens |
|---|---|---|
| Search | 143–182 ms | 151–183 ms |
| Layers | 55–84 ms | 64–78 ms |
| Floor | 11–33 ms | 17–45 ms |

A search open is one frozen frame of about 150 ms, and the benchmark asks for one every second. The main thread was about 87% busy. Shares below overlap:

| Main-thread work | Share |
|---|---|
| Core Animation commit | 38% |
| SwiftUI graph update | 33% |
| Hosting-view layout | 26% |
| Handing content to the map | 7% |
| Metal drawing | 6% |
| Keyboard focus | 5% |
| `indoor.cameraMoving` | 3% |

### Root causes

1. **Search is built from nothing on every open.** It is an `if` inside `MapScreen.body` (`MapScreen.swift:463`), so each open creates the page and each close destroys it.
2. **Its first frame is costly to composite.** A full-page `.ultraThinMaterial` over a moving map (`Waypoint/Views/Search/WaypointSearchScreen.swift:51`), glass on the header (`:136`, `:161`, `:199`), glass cards (`:288`, `:322`, `:372`, `:412`) and a glass circle on every suggestion row (`:502`).
3. **The keyboard arrives 250 ms later** (`:59`–`:61`), in the middle of the animation.
4. **State for one sheet re-evaluates the whole screen.** `mapSurface` (`MapScreen.swift:1666`) was rebuilt 212 times in 12 s, against 143 frames drawn. `updateMapCamera` (`:2363`) also writes `currentCamera` inside an animation (`:2422`), and `mapSurface` reads it back (`:1690`).
5. **The map's part of this is wasteful but small.** 13,890 layer moves for 364 real changes, 655 ms in 12 s (about 5.5%).

## 6. Lost load events (correctness)

- **Seen:** 2 of about 16 instrumented launches got neither event, both with a switch on (no indoor layers; no fine detail). One was still waiting after 120 s, one after 56 s. A screenshot showed the map drawn without the location dot.
- **Effect:** `mapDidLoad` (`MapboxMapSurface.swift:665`) installs the dot, route line, camera pins, Transit lines and tile cache. It runs only from `onMapLoaded` (`:597`) or the first idle (`:598`).
- **Likely cause, not proven:** the SDK drops and re-adds all event listeners on every SwiftUI pass (`SwiftUI/MapBasicCoordinator.swift:105`), and "loaded" is sent once. #157 suspected the same. The missing idle suggests the engine itself may also stop, so resubscribing may not be the whole story.
- **Not seen in the unmodified build during this audit:** all 16 final baseline launches loaded.

## Proposed fixes, ranked

Gains are what the switch-off tests showed, so they are upper limits for a real fix. "Expected" marks my judgement, not a measurement.

| # | Fix | Helps | Gain | Risk |
|---|---|---|---|---|
| 1 | Get AuthenticationServices and PhotosUI out of launch: use the UIKit sign-in button and photo picker so the frameworks can be delay-loaded, or move both screens into a framework opened on demand | Launch | Up to **−1,150 ms** on the simulator; unknown on a phone | **Medium.** Touches sign-in, and Supabase and AppAuth must be delayable too |
| 2 | Send the map only the bus streets around the view (about 2× the screen), refreshed when the camera settles near the edge | City peak | Up to −51 MB peak, −25 MB after a Transit launch | **Medium.** Streets could be missing during a fast pan |
| 3 | Mount indoor and plan layers only once the style is loaded and a venue is near, then keep them | Launch, stall, memory | Up to −149 ms, −198 ms, −13 MB | **Medium.** #157 tried late plan layers: 67 ms faster but about 20 MB more at venues, and adding layers re-lays labels |
| 4 | Make search cheap to open: keep it warm, one plain background instead of stacked glass, keyboard after the animation | Rapid interaction | Expected to be the largest fps gain; a search open costs ~150 ms today | **Medium.** Changes how the page looks |
| 5 | Move sheet and search state out of `MapScreen` into small observable objects, so opening one doesn't rebuild `mapSurface` | Rapid interaction, first frame | Expected; targets the 33% spent on SwiftUI updates | **Medium to high.** The file is over 5,000 lines |
| 6 | Run `mapDidLoad` from `onStyleLoaded` too, or from a listener that SwiftUI doesn't replace | Correctness | Fixes a missing dot and Transit lines | **Low** |
| 7 | One feature per bus route label (multi-line) instead of one per street; drop our copy after handing it over | City peak | Expected: most of the 7 MB Swift part, some of the 38 MB map part | **Low to medium.** Label placement may change |
| 8 | Clear the old bus source before handing over a city more than a screen away | City peak | Expected: removes the two-city overlap | **Low.** Lines vanish briefly |
| 9 | Put the layers' closures behind one stable reference and make `StreetPlaceLayers.Content` `Equatable`, so the SDK skips them | Launch, rapid interaction | Part of the 234 ms launch and 655 ms storm totals | **Low** |
| 10 | Smaller tile cache in Transit, and trimmed on a jump to another city | City peak | About −17 MB (noisy) | **Low to medium.** More reloads when zooming out |
| 11 | Turn on facades and landmark icons after the first full frame, or only up close | Launch, memory | Up to −215 ms, −16 MB, and −50 MB or more at the launch peak | **Product decision.** Detail would appear late |
| 12 | Create trip-only services when a trip starts | First frame | Unknown; not measured per object | **Low** |
| 13 | Patch the SDK: skip unchanged layer moves and the pre-style walk | Launch | At most −79 ms for the walk; moves inconclusive | **High.** We would maintain a fork |

**Suggested order:** 6 first, as it is a bug. Then 1, 2 with 8, 3 with 9, and 4. Decide on 5 after measuring 4. I would leave 13 out.

**What to expect.** On the simulator, fix 1 could bring launch to about 2.0 s, and fix 3 a little under that. It will not shorten the longest stall, which is measured from after that point. On a phone the gain from fix 1 is unknown and should be measured before relying on it.

## Open questions for Astra

1. **Framework loading:** which route is safest for fix 1, UIKit controls with delayed loading or a separate framework? And can we time one launch on a real iPhone before spending effort on it?
2. **Bus streets:** a window around the view, bus routes as vector tiles on the CDN, or a custom geometry source? Tiles would remove the parsing but lose offline use, which `BusAtlas.bin` gives us today.
3. **Indoor layers:** is there a way to mount late without #157's extra 20 MB at venues? Would adding them by hand, as `MapboxTransitLayers` does, avoid it?
4. **Is the storm benchmark a fair target?** Eight taps a second on top of a camera moved every frame is harsher than real use, and it varies about fourfold between runs. I suggest also gating on search-open time and p95 frame time, which are steadier.
5. **Search design:** is it acceptable to replace the full-page material with a flat tint, or must the map stay visible behind it?
6. **Fine detail:** may facades and landmark icons appear a moment after the map does?
7. **The lost events:** what would prove or rule out the resubscription theory? I would log subscribe, unsubscribe and engine events over 50 or more launches.
8. **Untracked peaks:** should the launch peak (232–247 MB) and the rapid-interaction peak (379–432 MB) join the metrics?

## Limits

- **No physical iPhone was measured.** Framework loading and Metal buffers in particular will differ there.
- Attribution samples are small (1–4 runs per variant). The bus, rail, indoor and camera-only results are far larger than their spread. The tile-cache, layer-move and pre-style-walk results are not.
- The sheet timings, the heap breakdowns and the Explore city run are one run each.
- `-WaypointDebugCamera` turns Google off, so network place details are not included.
- No unit tests were run, since no code changed.
- #160 could not be added to Project #1: the GitHub token has no project permission.
