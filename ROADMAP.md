# Waypoint — Apple Maps parity roadmap

Working list. Top section gets fixed first, in order. Bottom section is the honest
"can't do with public APIs" list — noted so we stop rediscovering it, not to be built.

Status: `[ ]` todo · `[~]` in progress · `[x]` done

---

## 1. Bugs / regressions (fix these first)

- [x] **Traffic-unaware ETAs.** `AppleRoutesService` uses `MKRoute.expectedTravelTime`, which
      Apple documents as travel time *under ideal conditions*. Traffic-aware timing only comes
      from `MKDirections.calculateETA()` → `MKETAResponse.expectedTravelTime`. Every ETA and
      duration shown today is optimistic. Regression from the Google Routes → MapKit migration,
      since Google's numbers were traffic-aware.
      *Fix:* call `calculateETA` for the selected route and display that.

- [x] **Speed limit.** Confirmed Google's Roads `ListSpeedLimits` returns `API_KEY_SERVICE_BLOCKED`
      even with billing fully active — it's gated behind an Asset Tracking licence, not spend.
      MapKit exposes no speed-limit API at all. *Now sourced from OpenStreetMap via the Overpass
      API* (free, keyless), with **NYC DOT's VZV Speed Limits** open data layered underneath
      inside the five boroughs — OSM turned out to have no `maxspeed` at all on Brooklyn
      residential streets, which is why the sign never appeared. Both are real posted limits; the
      sign hides when neither has data rather than guessing.

- [x] **Nav banner didn't look like Apple's.** It floated as a rounded card with the map and status
      bar above it. Now full-bleed to the top edge with only the bottom corners rounded, a deeper
      adaptive blue, and a "Then …" shelf. Also fixed an off-by-one: the banner paired the distance
      to the *next* maneuver with the *current* step's instruction, which MapKit leaves empty — so
      it read as a distance above a blank line.

- [x] **No traffic overlay.** `showsTraffic` is never set on the `Map`. Native, free, one property.

- [x] **Add Stop sheet doesn't open.** FIXED. Root cause was never the sheet: the endpoint row's
      hit region collapsed to just its text (accessibility frame came back 19.8pt tall for a ~40pt
      row), so the tap never reached the Button and its action never ran. A `Logger` line in the
      closure proved it never fired — which is why four structural sheet fixes over three sessions
      all changed nothing. `.contentShape(Rectangle())` on the row fixes it; `test11` passes.

- [x] **Stop reordering.** Grips now appear only on stop rows, and only with 2+ stops, and open a
      Move Up / Move Down menu wired to `moveStops`. Previously every row (origin, destination,
      even "Add Stop") drew a grip and none did anything. Apple uses drag-to-reorder; these rows
      live in a plain VStack rather than a List, so a menu is the honest interim.

- [x] **Transit detail sheet outruns its data.** Every row now comes from Google's transit
      legs (lines, headsigns, agency, vehicle, times, stop counts, walk steps), the bundled MTA
      stop lists, or the MTA live feeds (departures for the first ride, alerts per ride), and a
      row with no source is left out. Walks are built in travel order and include the walk to
      the destination; the fare reads Google's `nanos`. No ADA/elevator data is bundled, so the
      sheet shows none beyond what the MTA alerts feed says.

- [ ] **UI test suite is NOT green.** The unit suite (`WaypointTests`) passes. This is the UI
      suite, last full run 2026-08-12: 15 passed, 6 failed. Failures:
      `test03` (search field not found), `test07_inAppDirections`, `test10_navigationVoiceAndControls`
      (reported as an app crash, but passes in isolation — likely suite state pollution),
      `test11` (Add Stop), `test13` (bottom bar toggle), `test15` (swipe-to-edit a favorite).
      Several of these sit under roadmap items previously marked done.

## 2. Additions that are possible with public APIs

- [x] **Leave at / arrive by.** `MKDirections.Request` supports `departureDate` / `arrivalDate`
      and we never set them. Apple Maps offers this; it's a real shippable feature.
- [x] **Route step list** ("Details") during active navigation.
- [x] **CarPlay support.** `CarPlayController` / `CarPlayMapViewController` / `CarPlaySceneDelegate`
      are in and drive off the same `AppleRoutesService` as the phone. Still wants a real-car
      shakedown — the simulator doesn't exercise everything.
- [ ] **Apple Watch companion.**
- [x] **Guides shelves.** Five themed collections (Great Coffee, Dinner Tonight, Parks & Outdoors,
      Nightlife, Arts & Culture) as Apple-style photo cards, each opening a list of real places.
      Apple's guides are licensed editorial with no API, so these are assembled from top-rated
      nearby places and the card says so rather than posing as curation. Note: had to switch to
      Google's `includedPrimaryTypes` — `includedTypes` matches anywhere that merely *has* a cafe,
      which put UNIQLO and Barnes & Noble in "Great Coffee".

## 3. Can't match with public APIs — do not chase

Recorded so we stop re-investigating. All of these need private APIs or licensed data.

- ~~**Lane guidance**~~ — `MKRoute` returns no lane data, but OpenStreetMap's `turn:lanes` does,
  and `LaneGuidanceService` reads it off Overpass. Same route as the speed limits above.
- **Junction View** (3D road-level view at complex interchanges) — private to Apple Maps.
- **Speed limits / speed cameras** — no public API ([Apple dev forums](https://developer.apple.com/forums/thread/656038)).
- **Offline maps** — MapKit doesn't expose tile downloads to third-party apps. Apple Maps can do
  this; an app built on MapKit cannot. The only route to real offline tiles is `MKTileOverlay`
  with a non-Apple tile source, which means giving up Apple's rendering — i.e. giving up the one
  thing this app is for. Not a gap to close, a trade not worth making.
  *What is buildable, and is now done:* everything either side of the map keeps working without a
  network. Place cards, guides and nearby results fall back to expired cache rather than nothing
  (`DiskCache.value(forKey:allowingStale:)`), favorites and recents are local anyway, and an
  active trip survives being killed. Transit is deliberately excluded — see `GoogleTransitService`.
- ~~**Crowdsourced hazard reports**~~ — Apple's is fleet-sourced at a scale we can't touch, but
  reports now persist to Supabase and come back to other signed-in devices, which is the useful
  part of the feature at this size.
- **EV routing** with charge/elevation-aware stops — Maps app feature, not in MapKit.
- **Place photos / ratings / reviews / hours from Apple** — not exposed to third parties at any
  price, which is why the app runs a Google hybrid for place content.

## Reference

- [MKDirections](https://developer.apple.com/documentation/mapkit/mkdirections)
- [MKDirections.ETAResponse](https://developer.apple.com/documentation/mapkit/mkdirections/etaresponse)
- [Apple Maps feature list](https://www.apple.com/maps/)
