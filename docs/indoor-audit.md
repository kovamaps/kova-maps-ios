# Indoor venue audit (2026-11-23)

Goal from the owner: indoor maps for airports, malls and similar venues complete and correct
(every floor, every store, gate and amenity on the right floor and in the right place), with
Apple Maps as the reference.

What this covers: the bundled venue cells (`Waypoint/Resources/IndoorVenues`), the pipeline that
builds them (`Scripts/fetch_indoor_venues.py`), the code that turns them into a plan, floors and
a directory (`IndoorMapParsing`, `IndoorViewModel`, `AppleIndoorPlacesService`, the directory
view), and a diff against Apple Maps. Porting details for Android and web stay in
[`INDOOR.md`](INDOOR.md), updated alongside.

How to reproduce:

```sh
python3 Scripts/indoor_inventory.py                    # inventory table (below)
python3 Scripts/indoor_inventory.py --issues           # every data problem, per venue
python3 Scripts/indoor_inventory.py --check            # exit 1 on lost coverage (for CI or before a commit)
python3 Scripts/indoor_inventory.py --json > docs/indoor-audit/inventory.json
TEST_RUNNER_INDOOR_AUDIT=1 xcodebuild test -scheme Waypoint \
  -destination 'platform=iOS Simulator,name=iPhone 17' -only-testing:WaypointTests/IndoorAppleAuditTests
python3 Scripts/indoor_inventory.py --apple-diff       # summarises docs/indoor-audit/apple-diff.json
```

`TEST_RUNNER_INDOOR_AUDIT_VENUES="JFK,ORD"` limits a run to some venues and merges them into the
last report; `TEST_RUNNER_INDOOR_AUDIT_DEPTH` sets how often a full answer is split (default 2).

## 1. Where the data comes from, and what can be compared

| Source | Used for | Floors? | Licence |
|---|---|---|---|
| OpenStreetMap indoor tagging (bundled cells, CDN, Overpass) | Outlines, rooms, gates, stores with `level` | Yes | ODbL, credited in the directory footer |
| Mapbox `indoor-v3` tiles | The drawn plan at airports Mapbox maps (JFK, LGA, EWR, MCO, ATL, LAX, ORD, MIA, DFW, TPA, and seen at SFO, BOS) | Yes | Mapbox terms (the app's Mapbox account) |
| Apple MapKit points-of-interest search (at run time, on the phone) | Names and positions of places in the directory | **No** (only when an address says "Level 2") | MapKit terms: shown in the app, not stored |

So Apple Maps is the reference for **which places exist and where they stand**, not for floors:
MapKit gives apps no floor field and Apple's IMDF venue data isn't available to third-party apps.
A floor can only be checked where Apple's address states one. The diff is a check run in the
simulator. Nothing Apple returns goes into the bundle or is committed: the raw report
(`docs/indoor-audit/apple-diff.json`, with Apple's names and positions) is git-ignored and stays
on the machine that ran it. This document keeps only counts, distances, our own OSM ids and a
few example names per venue, for a person to act on in OSM.

## 2. Inventory

43 venues, 341 bundled cells, 14.3 MB (was 39 venues, 282 cells, 14.3 MB: older raw cells were
rebuilt in the compact form, which paid for the new ones).

Floors are those a floor button would list (`IndoorViewModel.floorValues`: not stairs, lifts or
shafts), **pooled over every outline in the venue's area**. The button itself shows one
building's floors: the selected terminal's, station's or mall's.
"Bare floors" have 3+ places and no room or corridor outline: labels float on an empty plan.

| Venue | Kind | Cells | Outlines | Floors | Gates (with floor) | Shops | Food | Restrooms | Other amenities | Rooms/areas | Lifts/stairs | Dupes | Bare floors |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| JFK | airport | 20/20 | 8 | 0, 1, 2, 3 | 132 (15) | 41 | 34 | 22 | 18 | 4 | 125 | 0 | 0 |
| LGA | airport | 18/18 | 9 | 1, 2, 3, 4 | 79 (0) | 6 | 14 | 1 | 1 | 0 | 72 | 0 | 1, 3, 4 |
| EWR | airport | 16/16 | 10 | 0, 1, 2 | 80 (4) | 0 | 3 | 0 | 0 | 1 | 152 | 0 | — |
| MCO | airport | 42/42 | 8 | 2, 3, 6 | 110 (0) | 0 | 2 | 1 | 0 | 5 | 106 | 0 | — |
| ATL | airport | 18/18 | 13 | 0, 1 | 201 (182) | 10 | 17 | 3 | 1 | 1 | 36 | 0 | — |
| LAX | airport | 12/12 | 17 | 0–6 | 118 (10) | 43 | 41 | 18 | 28 | 15 | 119 | 0 | 0, 1, 2, 3, 5, 6 |
| ORD | airport | 18/18 | 22 | B2, B1, 0–5 | 204 (195) | 117 | 91 | 184 | 65 | 802 | 229 | 0 | — |
| SFO | airport | 12/12 | 11 | B1, 0, 0.5, 1, 2, 3 | 121 (75) | 69 | 75 | 97 | 113 | 454 | 246 | 0 | — |
| MIA | airport | 15/15 | 8 | 1, 2 | 129 (0) | 37 | 34 | 9 | 8 | 3 | 40 | 0 | 1 |
| DFW | airport | 20/20 | 11 | 0, 1 | 151 (20) | 47 | 66 | 14 | 10 | 0 | 235 | 2 | 0, 1 |
| BOS | airport | 16/16 | 6 | B1, 0–4 | 113 (102) | 60 | 68 | 47 | 60 | 52 | 115 | 1 | — |
| TPA *(new)* | airport | 16/16 | 6 | 0, 1, 2, 3, 8 | 60 (0) | 1 | 8 | 4 | 2 | 11 | 90 | 0 | — |
| FLL | airport | 12/12 *(was 9)* | 5 | 0, 1 | 67 (0) | 0 | 0 | 17 | 16 | 0 | 47 | 0 | 0, 1 |
| JAX | airport | 9/9 *(was 6)* | 4 | 1, 2 | 20 (2) | 8 | 10 | 14 | 13 | 0 | 7 | 0 | 1, 2 |
| PBI | airport | 6/6 *(was 4)* | 4 | 0, 1 | 36 (32) | 0 | 0 | 0 | 0 | 0 | 35 | 0 | — |
| RSW | airport | 12/12 *(was 9)* | 5 | 0, 1 | 28 (28) | 25 | 18 | 13 | 8 | 0 | 22 | 0 | 0, 1 |
| SFB | airport | 6/6 *(was 4)* | 4 | — | 16 (0) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | — |
| SRQ | airport | 9/9 *(was 4)* | 1 | 0, 1 | 18 (13) | 2 | 8 | 10 | 0 | 10 | 12 | 0 | — |
| PIE | airport | 12/12 *(was 6)* | 3 | 0, 1, 1.5 | 12 (12) | 3 | 3 | 6 | 4 | 20 | 5 | 1 | — |
| DAB | airport | 6/6 *(was 4)* | 2 | — | 7 (0) | 0 | 0 | 0 | 0 | 0 | 0 | 0 | — |
| Dolphin Mall | mall | 4/4 | 1 *(was 0)* | 0, 1 | — | 156 | 38 | 0 | 4 | 3 | 6 | 1 | — |
| Dadeland Mall | mall | 4/4 *(was 2)* | 1 *(was 0)* | 0, 1, 2 | — | 38 | 15 | 0 | 3 | 0 | 2 | 0 | 0, 1 |
| Brickell City Centre | mall | 1/1 | 1 | 0–3 | — | 46 | 7 | 1 | 1 | 0 | 0 | 0 | 0, 1, 2 |
| International Plaza | mall | 4/4 *(was 2)* | 2 *(was 0)* | 1, 2 | — | 39 | 1 | 2 | 0 | 0 | 0 | 0 | 1, 2 |
| Altamonte Mall | mall | 4/4 | 1 *(was 0)* | 0 | — | 48 | 0 | 2 | 2 | 8 | 0 | 0 | — |
| Aventura Mall | mall | 4/4 | 4 *(was 1)* | 0–3 | — | 2 (+5 named rooms) | 2 | 0 | 1 | 273 | 0 | 0 | — |
| Mall of America *(new)* | mall | 6/6 | 1 | B1, 0, 1, 2, 4 | — | 211 | 51 | 8 | 6 | 8 | 3 | 1 | — |
| King of Prussia *(new)* | mall | 6/6 | 1 | 0, 1, 2 | — | 66 | 13 | 0 | 2 | 0 | 0 | 0 | 0, 1, 2 |
| Westfield WTC / Oculus | mall | 1/1 | 3 | B2, B1, 3 | — | 25 | 1 | 1 | 0 | 6 | 9 | 0 | — |
| Brookfield Place | mall | 1/1 | 0 | 2 | — | 0 | 14 | 0 | 0 | 0 | 0 | 0 | 2 |
| Hudson Yards | mall | 1/1 | 1 *(was 0)* | 0–4, 8 | — | 9 | 6 | 0 | 2 | 0 | 1 | 0 | 0, 1, 2, 4 |
| Staten Island Mall | mall | 1/1 | 4 *(was 0)* | 0, 1, 2 | — | 172 (+13 named rooms) | 35 | 3 | 21 | 33 | 12 | 0 | — |
| Roosevelt Field | mall | 1/1 | 1 *(was 0)* | B1, 0, 1 | — | 185 | 35 | 7 | 4 | 1 | 0 | 0 | 0, 1 |
| Newport Centre | mall | 1/1 | 1 | 0, 1, 2 | — | 7 | 3 | 0 | 1 | 1 | 0 | 0 | 1 |
| Columbus Circle *(cell new)* | mall | 1/1 | 1 | B3–4 | — | 28 | 6 | 4 | 2 | 7 | 17 | 1 | 0, 1, 2 |
| Macy's Herald Square | mall | 1/1 | 0 | 0 | — | 1 | 0 | 0 | 0 | 0 | 0 | 0 | — |
| Grand Central | station | 1/1 | 1 | B2, B1, B0.5, 0, 1 | — | 6 | 8 | 1 | 11 | 79 | 36 | 0 | — |
| Penn Station | station | 1/1 | 1 *(was 0)* | B2, B1, 0, 1 | — | 6 | 22 | 0 | 5 | 4 | 18 | 0 | 0, 1 |
| Moynihan Train Hall | station | 1/1 | 0 | B1, 0, 1 | — | 3 | 16 | 1 | 3 | 1 | 0 | 0 | 0 |
| Fulton Center | station | 1/1 | 2 | B2, B1, 0, 2 | — | 0 | 4 | 0 | 3 | 4 | 20 | 0 | 0 |
| Port Authority | station | 1/1 | 1 | B3, B1, 0, 1, 2 | — | 0 | 6 | 1 | 1 | 4 | 21 | 0 | 0, 1 |
| Jamaica Station | station | 1/1 | 3 | 0 | — | 0 | 1 | 0 | 0 | 0 | 22 | 0 | — |
| Atlantic Terminal | station | 1/1 | 4 | B2, B1, 0, 1 | — | 1 | 2 | 0 | 0 | 5 | 50 | 0 | — |

Before the fixes several floor lists held phantom floors: ORD B3, B1.1, 0.1 and 6–11; Grand
Central B4, B0.6, B0.4, 0.3, 0.7; JFK B1, 4 and 7; Dolphin Mall 0.5–3; Brookfield Place 64
(section 4).

### Missing venues

Probed in OpenStreetMap on 2026-11-23 (`api.openstreetmap.org`, counts inside each venue's box):

| Venue | Region | OSM indoor data | Done |
|---|---|---|---|
| TPA Tampa | Florida, top-30 US | 6 terminals, 60 gates (none with floor), 232 indoor features | **Added** (cells + listed venue) |
| The Shops at Columbus Circle | NYC | 30 floored shops, 27 indoor features | **Added** (was listed, had no cell) |
| Mall of America | MN, largest US mall | 212 floored shops, 51 food, outline | **Added** |
| King of Prussia | PA, 2nd-largest | 66 floored shops, outline | **Added** |
| American Dream | NJ | 12 floored shops | Not added: too thin |
| Garden State Plaza, Queens Center, Kings Plaza, Manhattan Mall | NYC | ≤ 3 floored shops each | Not added (no data) |
| Sawgrass Mills, Florida Mall, Mall at Millenia, Town Center Boca, Westfield Brandon, Wellington Green, Galleria FTL | Florida | 0–1 floored shops each (outline only) | Not added (no data); they are in the `venues` table for the directory-only treatment |
| Bal Harbour Shops | Florida | 6 floored shops | Not added: too thin |
| HPN, ISP, PNS, TLH, MLB | NY / FL | No indoor data | Not added |
| DEN (601 indoor, 54/59 gates floored), SEA (747 indoor), MSP (103/106 gates floored), IAH, SAN, IAD, PHL, BWI, LAS, PHX, DTW, DCA, CLT, SLC | Top-30 US, outside NY/FL | Good to fair | **Not added**: outside the covered regions; each is ~0.3–1 MB. Recommended next, through the `venues` table and the CDN job rather than the bundle (section 6) |
| BNA, AUS | Top-30 US | Gates only | Not added |

## 3. Apple Maps diff

The harness (`WaypointTests/IndoorAppleAuditTests.swift`) searches Apple's places over each
venue (a 200 m grid with 140 m circles; at an airport only where a terminal is within reach),
splitting a full answer (45+ places) into quarters exactly as the app does
(`AppleIndoorPlacesService.refinedCentres`) but twice over and with no cap on extra searches:
it wants every place, where the app has a budget. It then compares them with our places as the
app builds them (`mappedPlaces`, gate rows, `floorValues`, `resolvedFloors`):

- **Matched**: same name (exact key; "loose" when one name starts with the other, "Hudson" /
  "Hudson News") within 150 m. Restrooms, lifts, "Information" and the like are skipped.
- **Position > 25 m** from Apple's.
- **Floor disagrees**: only where Apple's address states a floor.
- **Apple-only**: Apple has it, OSM doesn't (the app still shows it, from Apple, but has to
  work out its floor; the last column says how).
- **Ours not at Apple**: an OSM shop, eatery or lounge with no Apple place of that name within
  150 m: closed, renamed, or missing at Apple.

*Interim: JFK and LGA ran on the data before the fixes (split depth 3); the rerun over every
venue on the rebuilt data is pending the simulator.*

| Venue | Apple places | Our places (+gates) | Matched (loose) | Apple-only shops/food | Ours not at Apple | Position > 25 m | Floor disagrees | Dupes | Apple places floored by: twin / stated / room / neighbour / guess |
|---|---|---|---|---|---|---|---|---|---|
| JFK | 1129 | 136 (+133) | 134 (31) | 198 | 26 | 72 | 0 | 3 | 125 / 0 / 56 / 312 / 352 |
| LGA | 500 | 39 (+80) | 89 (2) | 93 | 2 | 6 | 0 | 0 | 87 / 2 / 0 / 99 / 194 |

- **JFK**
  - 39 m from Apple's: our gate:4085519259 “B38”
  - 32 m from Apple's: our gate:4085519271 “B41”
  - 39 m from Apple's: our gate:4085519269 “B36”
  - 39 m from Apple's: our gate:4085519274 “B32”
  - 38 m from Apple's: our gate:4085519278 “B34”
  - 41 m from Apple's: our gate:4085519282 “B33”
  - 38 m from Apple's: our osm:11951091077 “Blue/Point”
  - 38 m from Apple's: our gate:4085507327 “B30”
  - duplicate: Restroom — osm:11104747056 and osm:4109992502, 19 m apart
  - duplicate: Elevator — osm:10570387347 and osm:10570387355, 24 m apart
  - duplicate: Restroom — osm:11009135681 and osm:11009135683, 8 m apart
  - ours, not at Apple (closed or renamed?): Boulevard Bistro, La Brea Bakery, The Stacks, Camden Food Co., Turkish airways lounge, Korean  Lounge, TREA+, Lego, XpresSpa, XpresRecover, DFS Duty Free, Brooks Brothers …

- **LGA**
  - 25 m from Apple's: our gate:13436809295 “Gate 70”
  - 27 m from Apple's: our gate:6106777385 “Gate 58”
  - 26 m from Apple's: our gate:9834318943 “Gate 15”
  - 50 m from Apple's: our osm:11059543340 “Delta Sky Club”
  - 64 m from Apple's: our osm:11059543340 “Delta Sky Club”
  - 67 m from Apple's: our osm:7613111258 “Dunkin'”
  - ours, not at Apple (closed or renamed?): The Queen’s Corner, Sweetleaf Coffee Roasters

Apple-only places are counted, not named: their names and positions stay in the local
report. The app shows them anyway, from Apple at run time.

## 4. Fixes

Code (each with tests in `WaypointTests/IndoorVenueAuditFixTests.swift` unless noted):

1. **Phantom floors from comma lists.** `level=0,1;0;1` (O'Hare lifts) was read as floors 0.1, 0
   and 1, and `-1,1` as B1.1: the comma-list rule only applied without a `;`. Now each `;` part
   is read on its own (`IndoorMapParsing.levels`).
2. **Ranges written high to low** (`-1--2`, O'Hare stairs) were dropped; now read.
3. **Floors only stairs, lifts or shafts reach** no longer get a floor button
   (`IndoorViewModel.floorValues`; a feature on more than 4 floors is a shaft: ORD's rooms
   tagged `-1-11` added floors 2–11). The default floor is always a listed one.
4. **Private places** (`access=private|no|permit` shops and amenities) are dropped, in the app and
   in the bundle script: the 64th-floor staff café of 1 WTC gave Brookfield Place a floor 64.
5. **Malls draw a plan.** A `shop=mall` outline is now a venue outline (subtype `mall`), so a
   mall with its stores mapped gets floor switching and its stores on their floors, like a
   terminal. A mall outline must hold at least 3 stores, amenities or named rooms, not counting
   lifts or stations on a floor (Atlantic Terminal's mall, holding the subway's and the LIRR's
   station nodes, their stairs and two food stands, would otherwise have
   taken the station's place), and one repeating a station's outline (same corners, in any order) is dropped (Westfield
   WTC's relation reuses Fulton Center's building). The venue's floor numbering (for Apple's
   "Level 2") now ignores outlines, whose relation form carries a made-up level 0. The Overpass query gains `way|rel[shop=mall]` (app, script; the CDN job still
   lacks it, see section 5). Twelve malls now have their outline bundled.
6. **Mall anchors and tenants mapped as bare rooms** (`indoor=room` + `name`, no `shop`) are
   places in a mall: Aventura's Macy's, Bloomingdale's, JCPenney and AMC, 13 tenants at Staten
   Island Mall. Not at airports, where named rooms are vestibules and meeting rooms.
7. **Duplicates**: the same name on the same floors within 15 m is one place (DFW's Texas Rodeo
   Bar 3 m apart, Dolphin Mall's H&M 10 m apart).
8. **Apple's venue search was cut short.** MapKit answers at most ~50 places per search; at the
   Oculus every 140 m circle came back full: in the audit's sample run three searches found 111
   places where 175 split searches found 621 (the harness, with no cap). The app now searches a
   full answer (45+) again as four overlapping quarters, up to 16 extra searches per venue
   (`AppleIndoorPlacesService.refinedCentres`), so it gets part of the way there, not all of it.
9. **Guessed floors are no longer stated.** An Apple place with no twin, address, room or
   neighbour to floor it was put on the venue's busiest floor and listed as "Level B1" like a
   known one: at the Oculus 380 of 621 places were. Now (`IndoorPOI.floorIsGuess`, in venues with
   more than one floor) it is still drawn on that floor but named after places whose floor is
   known, the directory states no floor, and picking it doesn't switch floors (ours or Mapbox's).
   (380 of the Oculus's 621 places in the sample run were floored this way.)
10. **Offices in the tower above** a mall (addresses on a floor far above the plan, over the Oculus) are not
    places in the venue (`IndoorViewModel.isAboveVenue`).
11. **Directory search** matches each word against the name, category and kind: "coffee" finds
    cafés, "gate b22" the gate labelled "B22", "bathroom" the restrooms (`IndoorPOI.matches`).
12. **Report a problem**: a directory row's context menu reports a wrong floor, wrong spot, wrong
    name or a closed place, and the directory has "Report a Missing Place" (section 6).
13. `IndoorViewModel.resolvedFloors` / `mappedPlaces` are now static, so the audit grades places
    exactly as the app does.

Data, all through `Scripts/fetch_indoor_venues.py` (OSM API mode; the Overpass servers were at
capacity all day), never by hand:

- Rebuilt: the 13 mall areas (now with `shop=mall` outlines), the 7 NYC station cells (raw
  Overpass dumps from an older pipeline: now trimmed, filtered, with Penn Station's outline),
  and the 8 smaller Florida airports (were built without the landside flag, so the app asked
  Overpass again on every first visit).
- Filled: 26 cells inside the Florida airports' boxes that were never bundled.
- Added: TPA, Columbus Circle, Mall of America, King of Prussia (cells and listed venues).
- `--refresh` now takes the point venues by name too.

## 5. What remains, and why

- **Stores without a floor in OSM can't be floored from OSM.** Aventura has 75 stores with no
  `level`, Dadeland 84, the Oculus 20. Taking the floor of the room a store stands in was tried
  and rejected: at Aventura every one stands inside rooms of several stacked floors (57
  ambiguous, 0 single-floor), so it would guess. They stay Apple's places with no stated floor.
- **Gates without a floor**: MCO 110/110, LGA 79/79, MIA 129/129, FLL 67/67, TPA 60/60. Mapbox
  draws MCO, LGA, MIA and TPA, so the plan is right there; the directory can't switch to a gate's
  floor. FLL draws ours: its gates show on every floor as outlined tags (the existing rule).
- **Gate positions** at JFK Terminal 4 (B30–B41) sit ~38 m from Apple's consistently: OSM's
  `aeroway=gate` nodes are at the aircraft stands, Apple's at the hold rooms. Not an error to fix.
- **Floor numbering**: Apple's addresses count the ground floor as 1, OSM as 0 at most venues.
  `StatedFloor.level(forStatedFloor:venueLevels:)` converts by whether the venue has a floor 0.
  At the Oculus one store's OSM level and the floor its address states read as one floor apart
  under that rule: one of the two is off by one, and nothing in either source says which.
- **No outline in OSM**: Brookfield Place, Moynihan Train Hall (an `indoor=area`), Macy's Herald
  Square: directory only, no plan (`indoor_inventory.py --check` lists them as known gaps).
- **Bare floors** (places but no room outlines) at LGA, LAX, DFW, FLL, RSW, several malls: labels
  on an empty plan. Needs mapping in OSM.
- **The CDN cells** (`kovamaps.com/indoor`) come from the `indoor-plans.yml` job in the
  `waypoint-site` repo, which still runs the old query (no landside, `repeat_on`, lift or
  `shop=mall` clauses). Bundled cells win over the CDN, so the venues above are fine; any venue
  only on the CDN has no mall outline until that job is updated (not in this repo).
- **Airports outside NY/FL** with good OSM data (DEN, SEA, MSP, IAH…) are not bundled (section 2).
- **CarPlay** shows no indoor maps (driving); nothing to change there.
- **Not verified on a device**: everything here ran in the simulator; see the list at the end.

## 6. Keeping the data improving (proposal)

Privacy rule for all of it: nothing about the person — no location of theirs, no identifiers,
no venue visit history. Only what the venue is and what the app showed.

| Piece | Status |
|---|---|
| **Report a problem** in the directory (wrong floor / spot / name / closed, missing place). Sent as `map_data` feedback through the existing `FeedbackService`: insert-only RLS, offline queue, 30 s cool-down, remote kill switch (`RemoteFlags.feedback`). The message is tagged `[indoor]` and holds the venue, the place's name, category, the floor shown (and whether guessed), its source id (`osm:…` or `apple:…`) and its position. Diagnostics carry build and device model only; the reporter's location is never included. | **Done** (`Waypoint/Models/IndoorPlaceReport.swift`). No schema change. Triage with `select * from feedback where message like '[indoor]%'`. |
| **Coverage check**: `indoor_inventory.py --check` fails on a venue missing cells or its outline, a cell not rebuilt with the airport query, or an orphan cell. | **Done** (script). Wiring it into CI (`ci_scripts/`, Xcode Cloud) is left to the owner. |
| **Coverage metrics**: `indoor_inventory.py --json` per venue (floors, places by category, gates with floor, duplicates, bare floors) and `--apple-diff` for the Apple comparison. Run monthly and diff against `docs/indoor-audit/inventory.json` to see what moved. | **Done** (script); scheduling is not. |
| **Scheduled refresh**: a monthly job running `fetch_indoor_venues.py --refresh --osm-api`, then `--check`, opening a PR with the changed cells and the inventory diff, so a person reviews OSM changes (vandalism, a terminal deleted) before they ship. | **Proposed.** Needs a runner with network (GitHub Actions in this repo, or the `waypoint-site` job) and the owner's decision on cadence. |
| **CDN job parity**: update `indoor-plans.yml` in `waypoint-site` to `IndoorMapService.overpassQuery` (landside, `repeat_on`, lifts, `shop=mall`) and to `fetch_indoor_venues.py`'s trimming. | **Proposed** (other repo). |
| **Report → OSM loop**: a weekly look at `[indoor]` reports; fixes go into OpenStreetMap (with an account that follows OSM's organised-editing guidelines), and the next refresh brings them back. Aggregate counts per venue (reports per 1,000 directory opens) as a quality metric would need a count of directory opens, which is analytics the app doesn't collect today. | **Proposed**; the metric is flagged rather than built. |
| **Overture Maps places** (CDLA-Permissive-2.0) as a second name source where Apple's search is thin: it has no floors either, so it would only help Android and web, which have no Apple search. | **Proposed** for the ports only. |

## 7. Verify on the phone

Simulator-only so far. On the phone (Mapbox build):

1. **Roosevelt Field** (or Staten Island Mall): standing in the mall, our plan now draws with a
   floor button (B1 / 0 / 1); stores switch with the floor; a store's directory row flies to it
   on its floor. Before this change malls had no plan.
2. **Westfield WTC / Oculus**: the directory is much longer (the split search); Apple-only stores
   show **no** floor in the directory and tapping one does not change floor; the Oculus hall
   itself still selects as "Oculus" at its centre; no offices from the towers above.
3. **Aventura Mall**: Macy's, Bloomingdale's and JCPenney appear in the directory with floors.
4. **O'Hare Terminal 1/2/3** where our plan would draw (or via the directory): the floor list has
   no 0.1, B1.1, B3 or 6–11; Mapbox's plan still draws (ours stays off).
5. **Grand Central**: floors B2, B1, B0.5, 0, 1 only (no B4 / 0.3 / 0.7).
6. **Brookfield Place**: no floor "64" / no "Well& by Durst" in the directory.
7. **JFK Terminal 4** directory: search "coffee", "gate b32", "bathroom"; a row's long-press
   offers "Report a Problem"; send one (it arrives in `feedback` as `[indoor] …`, kind
   `map_data`, no location in diagnostics).
8. **TPA**: arriving or panning over the airport, "Browse TPA" appears with Airside A/C/E/F gates;
   Mapbox's plan draws.
9. **FLL** (our plan): gates on every floor as outlined tags, floors 0 and 1; first visit
   doesn't wait on Overpass for the car parks (cells now carry the landside flag).
10. **DFW Terminal**: one "Texas Rodeo Bar" in the directory, not two.
