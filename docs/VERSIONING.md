# Versioning and releases

Every Kova product carries a version. No exceptions.

## The scheme

- **One shared version** across iOS, Android, the web app, kovamaps.com and Tower, in semantic
  form `MAJOR.MINOR.PATCH`. It is `1.0.0` now. Fixes bump the last number, new features the
  middle one. Platforms move to a new version together where that is sensible.
- **One build number per platform** that only ever goes up, with every upload or deploy,
  whether or not the version changed. A build number is never reused.

| Product | Version | Build | Shown to the user |
|---|---|---|---|
| iOS | `MARKETING_VERSION` in `project.yml` (CFBundleShortVersionString) | `CURRENT_PROJECT_VERSION` in `project.yml` (CFBundleVersion) | Profile, About: Version and Build |
| Android | `versionName` | `versionCode` | Settings, About |
| Web app, kovamaps.com | `1.0.0` | build or commit | Footer or settings |
| Tower | `1.0.0` | build | Footer |

## Tags

`ios-v1.0.0-b5`, `android-v1.0.0-b1`, `web-v1.0.0`, `tower-v1.0.0`. A plain `v1.0.0` marks the
public release once every platform is on it.

## iOS release steps

1. Bump `CURRENT_PROJECT_VERSION` in `project.yml` (and `MARKETING_VERSION` for a new version).
   Never edit the Xcode project by hand; `xcodegen generate` reads `project.yml`. The widget
   takes both numbers from the same settings, so they cannot drift apart.
2. In `CHANGELOG.md`, turn `## [Unreleased]` into `## [1.0.0] build N - YYYY-MM-DD` and start a
   fresh `## [Unreleased]` above it.
3. Run the full test suite. It includes a check that the app carries a `x.y.z` version and a
   whole-number build.
4. Archive, export and upload. Release device builds are signed with the distribution certificate and the App Store profiles named in `project.yml`, so the archive needs no Apple account in Xcode; the profiles must be installed in `~/Library/MobileDevice/Provisioning Profiles/`.
5. Only after Apple accepts the upload: tag that exact commit `ios-v<version>-b<N>` and push
   the tag. A rejected or failed upload gets no tag, and its build number is still spent.

## History

| Build | Version | Uploaded | Notes |
|---|---|---|---|
| 3 | 1.0.0 | 2026-11-08 | First external beta, passed Beta App Review |
| 4 | 1.0.0 | 2026-11-08 | Internal only, "Kova Maps" wording everywhere |
| 5 | 1.0.0 | 2026-11-10 | Tag `ios-v1.0.0-b5`. Airport arrival, Tower controls, shared CarPlay trip, field-test fixes |
| 6 | 1.0.0 | 2026-11-11 | Tag `ios-v1.0.0-b6`. Florida transit, street speed limits and venues from our database; Duo trip-card fixes; heading-up; Tower's newer switches |
| 7 | 1.0.0 | 2026-11-11 | Tag `ios-v1.0.0-b7`. First build with CarPlay (entitlement granted 2026-11-11) |
| 8 | 1.0.0 | 2026-11-11 | Tag `ios-v1.0.0-b8`. Places named on the map at venues and on streets; theme parks |
| 9 | 1.0.0 | 2026-11-12 | Tag `ios-v1.0.0-b9`. Duo trip screen laid out like Apple Maps; round trip buttons; flat map for the turn |
| 10 | 1.0.0 | 2026-11-12 | Tag `ios-v1.0.0-b10`. Trip buttons centred on the Duo's status rail, Apple's size |
| 11 | 1.0.0 | 2026-11-12 | Tag `ios-v1.0.0-b11`. Duo turn banner full width beside the rail on a real phone |
| 12 | 1.0.0 | 2026-11-12 | Tag `ios-v1.0.0-b12`. Check-in sends `channel` and `config_keys` to Tower |
| 13 | 1.0.0 | 2026-11-12 | Tag `ios-v1.0.0-b13`. Street places and transit kept on disk; venue stores hidden on the Transit map |
| 14 | 1.0.0 | 2026-11-12 | Tag `ios-v1.0.0-b14`. Floor plans for eight more Florida airports; mall stores get their floors; map sized to the phone's memory and storage; place card reopen guard |
| 15 | 1.0.0 | 2026-11-12 | Tag `ios-v1.0.0-b15`. Fixes the CarPlay crash on starting a drive (builds 7-14); CarPlay switch is now `carplay_safe` |
| 16 | 1.0.0 | 2026-11-13 | Tag `ios-v1.0.0-b16`. Apple Maps style trip bar and glass turn banner; includes the build 15 CarPlay fix |
| 17 | 1.0.0 | 2026-11-13 | Tag `ios-v1.0.0-b17`. CarPlay crash fixed from the phone's crash log (builds 7-16); banner width, route line cut at the dot, smoother turns; New York State speed limits; CarPlay switch is now `carplay_b17` |
| 18 | 1.0.0 | 2026-11-14 | Tag `ios-v1.0.0-b18`. Car screen: miles, dark turn card, buttons that stay, the phone's 3D map; compact incident report card; traffic lights and stop signs on the route; speed limits asked for anywhere in the US |
| 19 | 1.0.0 | 2026-11-14 | Tag `ios-v1.0.0-b19`. 3D trees across Florida from satellite tree cover; road-name pill under the car; street-name bubbles at the next turns; wider roads on a drive; `features.map_trees` switch |
| 20 | 1.0.0 | 2026-11-14 | Tag `ios-v1.0.0-b20`. Single trees at their real spots and heights from a 1 m canopy height map (Florida first); trees and wider roads on the car screen |
| 21 | 1.0.0 | 2026-11-14 | Tag `ios-v1.0.0-b21`. Apple's four-row trip list; overhead map 0.3 miles before a turn; tree tiles read from Cloudflare R2 first; fewer paid Google and Mapbox requests |
| 22 | 1.0.0 | 2026-11-14 | Tag `ios-v1.0.0-b22`. Car screen: planted trees and widened roads taken off after a slow map and a freeze in a real car; route line keeps its blue on the night map |
| 23 | 1.0.0 | 2026-11-14 | Tag `ios-v1.0.0-b23`. Car screen sends the car far fewer updates; crash reports keep call stacks and can be shared; car trees and wider roads behind a Settings switch |
| 24 | 1.0.0 | 2026-11-14 | Tag `ios-v1.0.0-b24`. Green ground where the trees are, as Apple paints it; 3D trees only in New York on a tilted map |
| 25 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b25`. 3D trees in Miami as well as New York, and only from about zoom 17, as Apple brings them in |
| 26 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b26`. Add Stop searches the whole road ahead, nearest first, with how far ahead and how far off route; saved and recent places when planning |
| 27 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b27`. Add Stop results show the place photo and open to a page with photos, hours and Add Stop |
| 28 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b28`. A place opened from Add Stop shows the full place card, with Add Stop as its main button |
| 29 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b29`. Both maps draw at 30 a second with a car connected; car trip preview fixed (shown, with time and distance, framed); car map follows the car's day and night |
| 30 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b30`. With a car connected the phone shows the turn list and no map, as Apple Maps does; fewer buttons on the car screen |
| 31 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b31`. End button and speed limit sign on the car screen; build 30 measured at 15 to 20% of a core on a car trip, from 50 to 70% |
| 32 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b32`. Car map shows your speed beside the limit and a voice mute button; phone map reopens where you are after a car trip. Build 31 is the public one |
| 33 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b33`. Fixes to build 32 found on the CarPlay Simulator: cut-off speed limit sign, missing speed, phone map reopening over Manhattan |
| 34 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b34`. Phone map opens where you are after a car trip (start position, not a later move); car speed worked out when a fix reports zero |
| 35 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b35`. Add Stop from the car; green ground and closer in-town view with buildings on the car map; car speed readout fixed. Build 34 is the public one |
| 36 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b36`. Car speed limit redrawn as one compact pill, after Apple's and Google's |
| 37 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b37`. The car looks up the speed limit itself, so it shows with the phone in a pocket |
| 38 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b38`. Car map: smooth dot and route line cut at the dot (the phone's), Apple-style speed limit sign that shows with the speed, smaller Mapbox marks |
| 39 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b39`. Fixes agreed in a three-model review of build 38: car torn down on disconnect, glide timed by the car's screen, dot held on the road in bends, whole-route view no longer freezes the dot |
| 40 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b40`. Second three-model review: car dot moved by distance along the road and never backward, 60 degrees a second turn cap, car reroutes itself off route, shorter turn card |
| 41 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b41`. Third three-model review: car no longer clears the phone's voice and rerouting on unplug; dot moves at the car's speed with a gentle correction and cannot reverse |
| 42 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b42`. Round 4 with four reviewers and an 8.5 bar: dot motion as one tested unit, arrival card, Then line, car search and Add Stop fixes, reroutes keep the trip's mode and settings |
| 43 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b43`. Round 5 must-haves: arrival tied to its trip, no reroute after arriving, stale routes dropped, stop rollback from either screen, crawl speed, Then only for close turns |
| 44 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b44`. Round 6: one shared rerouter for the trip (phone and car), trip keeps its travel mode, new car session per trip, steady speed from fixes, speed taken down when fixes stop |
| 45 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b45`. Round 7: rerouter keeps requests across a trip change, stops have identities, routes saved under the trip's mode, faster-route offers tied to their trip |
| 46 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b46`. Round 8 correctness lists: offers tied to the stops' state, stop identity through the itinerary, pending stops settled, waiting reroutes only for their own trip |
| 47 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b47`. Round 9: routes worked out before a stop was passed are not adopted; a stop dropped at arrival is reported |
| 48 | 1.0.0 | 2026-11-15 | Tag `ios-v1.0.0-b48`. Car map: building shapes, route alternatives in the preview, exit numbers on the turn card. Build 47 is the public one (8.5 from all three reviewers) |
| 49 | 1.0.0 | 2026-11-16 | Tag `ios-v1.0.0-b49`. Car freeze fix: one map while a car is connected, car building layers off by default |
| 50 | 1.0.0 | 2026-11-17 | Tag `ios-v1.0.0-b50`. Car browse map: the dot glides every frame; zoom buttons hold |
| 51 | 1.0.0 | 2026-11-17 | Tag `ios-v1.0.0-b51`. Round 15 fixes: parked car map rests, safe-area framing, guide map with a car connected |
| 52 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b52`. CarPlay Dashboard card; trip zoom buttons; closer zoom at turns |
| 53 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b53`. Routes matched onto the map's roads (wrong-carriageway fix); route width by zoom; logo bottom right in trips |
| 54 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b54`. CarPlay Dashboard card setting moved into the scene manifest; delegate selectors pinned |
| 55 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b55`. CarPlay review round 1: one map on the car, Dashboard route line, shortcut readiness, zoom fixes |
| 56 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b56`. CarPlay review rounds 2-3: main map hidden when connected behind the Dashboard, Home wait cancellable, last-turn zoom hold |
| 57 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b57`. Dashboard buttons open Kova via kovamaps://; widget Drive Home |
| 58 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b58`. CarPlay review round 4: phone Drive Home, no early car map, open failures logged |
| 59 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b59`. Dashboard shortcut path logged end to end |
| 60 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b60`. Google-style route line; lane arrows on the car's turn card |
| 61 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b61`. Lane review round 1: Apple's lane row, lanes tied to their turn |
| 62 | 1.0.0 | 2026-11-18 | Tag `ios-v1.0.0-b62`. Lane review rounds 2-3: lane row size and steadiness |

Builds 3 and 4 predate this scheme and have no tags. Update a build's row with its upload date and tag once Apple accepts it.
