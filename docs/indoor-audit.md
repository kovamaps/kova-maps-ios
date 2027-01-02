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
| Overture Maps Places (bundle and CDN, via `Scripts/indoor_enrich.py`) | Names for unnamed OSM shop units; in malls and stations, store points on a floor the address or the units under them state (section 11) | **No** field | Per record: CDLA-Permissive-2.0, Apache-2.0 (Foursquare OS Places) or CC0-1.0 (AllThePlaces); others skipped (section 8) |
| Apple MapKit points-of-interest search (at run time, on the phone) | Names and positions of places in the directory | **No** (only when an address says "Level 2") | MapKit terms: shown in the app, not stored |

So Apple Maps is the reference for **which places exist and where they stand**, not for floors:
MapKit gives apps no floor field and Apple's IMDF venue data isn't available to third-party apps.
A floor can only be checked where Apple's address states one. The diff is a check run in the
simulator. Nothing Apple returns goes into the bundle or is committed: the raw report
(`docs/indoor-audit/apple-diff.json`, with Apple's names and positions) is git-ignored and stays
on the machine that ran it. This document keeps only counts, distances, our own OSM ids and a
few example names per venue, for a person to act on in OSM.

## 2. Inventory

47 venues, 420 bundled cells, 18 MB after section 8 (43 venues, 341 cells, 14.3 MB at the audit;
39 venues, 282 cells, 14.3 MB before it: older raw cells were rebuilt in the compact form, which
paid for the new ones). "N from neighbours" counts gates floored by `indoor_enrich.py` (section 8).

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
| ATL | airport | 18/18 | 13 | 0, 1 | 201 (187, 5 from neighbours) | 10 | 17 | 3 | 1 | 1 | 36 | 0 | — |
| LAX | airport | 12/12 | 17 | 0–6 | 118 (10) | 44 | 41 | 18 | 28 | 14 | 119 | 0 | 0, 1, 2, 3, 5, 6 |
| ORD | airport | 18/18 | 22 | B2, B1, 0–5 | 204 (199, 4 from neighbours) | 119 | 98 | 184 | 65 | 793 | 229 | 0 | — |
| SFO | airport | 12/12 | 11 | B1, 0, 0.5, 1, 2, 3 | 121 (88, 13 from neighbours) | 69 | 75 | 97 | 113 | 454 | 246 | 0 | — |
| MIA | airport | 15/15 | 8 | 1, 2 | 129 (0) | 37 | 34 | 9 | 8 | 3 | 40 | 0 | 1 |
| DFW | airport | 20/20 | 11 | 0, 1 | 151 (24, 4 from neighbours) | 47 | 66 | 14 | 10 | 0 | 235 | 2 | 0, 1 |
| BOS | airport | 16/16 | 6 | B1, 0–4 | 113 (105, 3 from neighbours) | 60 | 68 | 47 | 60 | 52 | 115 | 1 | — |
| TPA *(new)* | airport | 16/16 | 6 | 0, 1, 2, 3, 8 | 60 (0) | 1 | 8 | 4 | 2 | 11 | 90 | 0 | — |
| DEN *(new, §8)* | airport | 25/25 | 12 | 0–6 | 177 (176, 4 from neighbours) | 63 | 65 | 23 | 15 | 27 | 231 | 0 | 6 |
| SEA *(new, §8)* | airport | 9/9 | 12 | B1, 0–6 | 103 (33, 3 from neighbours) | 37 | 53 | 43 | 33 | 97 | 183 | 1 | 3, 4 |
| MSP *(new, §8)* | airport | 35/35 | 14 | B1, 0, 1, 2 | 121 (121, 3 from neighbours) | 10 | 28 | 10 | 2 | 2 | 121 | 1 | 1 |
| IAH *(new, §8)* | airport | 10/10 | 8 | 1, 2 | 149 (26) | 13 | 18 | 6 | 6 | 0 | 101 | 0 | 1, 2 |
| FLL | airport | 12/12 *(was 9)* | 5 | 0, 1 | 67 (0) | 0 | 0 | 17 | 16 | 0 | 47 | 0 | 0, 1 |
| JAX | airport | 9/9 *(was 6)* | 4 | 1, 2 | 20 (2) | 8 | 10 | 14 | 13 | 0 | 7 | 0 | 1, 2 |
| PBI | airport | 6/6 *(was 4)* | 4 | 0, 1 | 36 (36, 4 from neighbours) | 0 | 0 | 0 | 0 | 0 | 35 | 0 | — |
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
| Staten Island Mall | mall | 1/1 | 4 *(was 0)* | 0, 1, 2 | — | 172 (+13 named rooms) | 36 | 3 | 21 | 32 | 12 | 0 | — |
| Roosevelt Field | mall | 1/1 | 1 *(was 0)* | B1, 0, 1 | — | 185 | 35 | 7 | 4 | 1 | 0 | 0 | 0, 1 |
| Newport Centre | mall | 1/1 | 1 | 0, 1, 2 | — | 7 | 3 | 0 | 1 | 1 | 0 | 0 | 1 |
| Columbus Circle *(cell new)* | mall | 1/1 | 1 | B3–4 | — | 28 | 6 | 4 | 2 | 7 | 17 | 1 | 0, 1, 2 |
| Macy's Herald Square | mall | 1/1 | 0 | 0 | — | 1 | 0 | 0 | 0 | 0 | 0 | 0 | — |
| Grand Central | station | 1/1 | 1 | B2, B1, B0.5, 0, 1 | — | 6 | 9 | 1 | 11 | 78 | 36 | 0 | — |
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
| DEN, SEA, MSP, IAH | Top-30 US, outside NY/FL | Good to fair | **Added** after the audit (section 8): cells, listed venues and `venues` rows |
| SAN, IAD, PHL, BWI, LAS, PHX, DTW, DCA, CLT, SLC | Top-30 US, outside NY/FL | Good to fair | Not added; each is ~0.3–1 MB. Next through the `venues` table and the CDN job (section 8) rather than the bundle |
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

Run on 2026-11-23 over all 43 venues on the rebuilt data (iPhone 17 simulator, iOS 27.2;
3,325 MapKit searches, none failed; 85 minutes). The four venues whose floor calibration settles
(ORD at 0, i.e. levels match the signs; Brickell City Centre, Mall of America and Columbus
Circle at −1, the old rule) were run again on the final code; their numbers didn't change.

**Totals.** Apple: 22,257 places inside the venues. Ours: 3,140 places plus 1,734 gate rows.
Matched: 2,750 by exact name and 441 loosely. 15,108 Apple places have no twin in OSM; 5,185
of them are shops or eateries. 740 of our shops, eateries and lounges have no Apple place of
that name nearby. 733 matches stand more than 25 m apart, 289 of them gates. Address floor
against our floor: 9 disagree, against 11 under the old numbering rule. 53 duplicate pairs.

How the app floors Apple's places, all venues: 2,603 from an OSM twin, 887 from the address,
1,352 from the room they stand in, 4,880 from a neighbour within 25 m, 8,470 guessed (the
venue's main floor, now shown without a floor in the directory), 107 with nothing to go by.

**What the numbers say.**

- **Coverage is Apple's, floors are ours.** OSM names a seventh of what Apple has. The app shows
  Apple's places regardless; what OSM adds is the floor, and only where it maps the place, the
  room it is in or a neighbour. Guessed floors are the bulk: 38 % of Apple's places.
- **Gates sit about 35 m from Apple's, consistently** (MIA 92 of its 121 gate rows, DFW 52, FLL 43, JFK T4):
  OSM puts `aeroway=gate` at the aircraft stand, Apple at the hold room. Not an error.
- **Other position gaps.** At ORD about half of the 36 involve a name Apple has more than once
  (two Starbucks), matched to the nearer twin. At Mall of America that explains only a few of
  the 92; 28 of
  its matches are 100 m or more apart, real candidates for a store mapped in the wrong unit in
  OSM. The OSM ids are listed below; fixing them needs a look on the ground or at the mall's
  own directory, not Apple's data.
- **Floor numbering.** Every off-by-one between an address and OSM had the OSM level equal to
  the address's number at venues with a floor 0 (ORD ×4, Fulton Center, Hudson Yards, Columbus
  Circle), against the old rule that such venues count from zero. Fixed by per-venue
  calibration (section 4). Four venues have enough evidence to settle: ORD at "levels match
  the signs" (its 4 disagreements become 2), and Brickell City Centre, Mall of America and
  Columbus Circle at "counts from zero", the old rule, so Columbus Circle's one off-by-one is a
  single place off by one (its address or its OSM level). Fulton Center and Hudson Yards stay unsettled (one
  place each) and keep the old rule.
- **Point venues in Manhattan overcount.** Grand Central (1,738), Penn Station (1,025), the Oculus
  and Brookfield Place search a circle that takes in the streets and office towers around them:
  their Apple-only counts are mostly not in the station or mall.
- **Thinnest OSM coverage** (ours against Apple's): SFB and DAB (no places), PBI (5 of 191),
  Aventura Mall (10 of 1,046: its stores are mapped as unnamed rooms), Port Authority, Jamaica,
  Macy's, TPA (8 matched of 426).
- **Best** (matched against matched plus Apple-only shops and eateries, venues with 50+
  matches): ORD 83 %, BOS 75 %, SFO 73 %, Staten Island Mall 69 %, Roosevelt Field 64 %,
  Dolphin Mall 61 %. Of the small ones, JAX reaches 74 % (32 matches).

| Venue | Apple places | Our places (+gates) | Matched (loose) | Apple-only shops/food | Ours not at Apple | Position > 25 m | Floor disagrees (old rule) | Dupes | Apple places floored by: twin / stated / room / neighbour / guess |
|---|---|---|---|---|---|---|---|---|---|
| JFK | 1101 | 135 (+133) | 134 (31) | 189 | 26 | 72 | 0 | 2 | 125 / 0 / 56 / 308 / 335 |
| LGA | 500 | 39 (+80) | 89 (2) | 93 | 2 | 6 | 0 | 0 | 87 / 2 / 0 / 99 / 194 |
| EWR | 834 | 38 (+101) | 78 (6) | 173 | 0 | 8 | 0 | 2 | 76 / 1 / 0 / 156 / 345 |
| MCO | 804 | 27 (+113) | 93 (5) | 154 | 0 | 9 | 0 | 3 | 93 / 3 / 56 / 169 / 306 |
| ATL | 1465 | 32 (+201) | 214 (6) | 304 | 6 | 4 | 0 | 0 | 214 / 0 / 7 / 439 / 375 |
| LAX | 1228 | 146 (+129) | 157 (15) | 141 | 36 | 19 | 0 | 3 | 154 / 1 / 11 / 257 / 309 |
| ORD | 971 | 320 (+212) | 269 (58) | 68 | 69 | 36 | 2 (4) | 10 | 264 / 9 / 114 / 258 / 22 |
| SFO | 425 | 272 (+109) | 171 (22) | 71 | 56 | 34 | 0 | 14 | 162 / 5 / 43 / 156 / 33 |
| MIA | 984 | 88 (+121) | 157 (14) | 185 | 22 | 100 | 0 | 1 | 156 / 4 / 2 / 159 / 328 |
| DFW | 1355 | 192 (+165) | 208 (24) | 204 | 52 | 63 | 0 | 3 | 196 / 4 / 0 / 491 / 288 |
| BOS | 807 | 217 (+110) | 169 (44) | 71 | 52 | 49 | 0 | 3 | 156 / 0 / 248 / 85 / 35 |
| FLL | 464 | 28 (+67) | 65 (0) | 90 | 0 | 43 | 0 | 1 | 65 / 0 / 0 / 80 / 166 |
| JAX | 152 | 34 (+20) | 29 (3) | 11 | 7 | 1 | 0 | 5 | 29 / 0 / 0 / 24 / 58 |
| PBI | 191 | 5 (+32) | 30 (0) | 30 | 0 | 0 | 0 | 1 | 30 / 0 / 0 / 21 / 66 |
| RSW | 86 | 64 (+28) | 13 (13) | 18 | 24 | 14 | 0 | 2 | 11 / 0 / 0 / 61 / 5 |
| SFB | 68 | 0 (+16) | 0 (0) | 23 | 0 | 0 | 0 | 0 | 0 / 0 / 0 / 0 / 0 |
| SRQ | 49 | 21 (+18) | 4 (2) | 17 | 8 | 5 | 0 | 0 | 3 / 0 / 6 / 34 / 6 |
| PIE | 37 | 19 (+12) | 4 (1) | 13 | 3 | 1 | 0 | 2 | 4 / 0 / 7 / 19 / 7 |
| DAB | 48 | 0 (+7) | 0 (0) | 9 | 0 | 0 | 0 | 0 | 0 / 0 / 0 / 0 / 0 |
| TPA | 426 | 57 (+60) | 5 (3) | 81 | 2 | 0 | 0 | 0 | 5 / 0 / 111 / 44 / 132 |
| Dolphin Mall | 306 | 198 (+0) | 110 (36) | 93 | 51 | 13 | 0 | 0 | 107 / 0 / 13 / 140 / 21 |
| Dadeland Mall | 308 | 55 (+0) | 41 (10) | 168 | 6 | 3 | 0 | 0 | 41 / 0 / 0 / 103 / 154 |
| Brickell City Centre | 403 | 53 (+0) | 34 (2) | 142 | 15 | 21 | 1 (1) | 0 | 24 / 14 / 34 / 91 / 239 |
| International Plaza | 263 | 41 (+0) | 30 (5) | 158 | 6 | 4 | 0 | 0 | 28 / 0 / 5 / 69 / 137 |
| Altamonte Mall | 440 | 52 (+0) | 35 (11) | 195 | 12 | 9 | 0 | 0 | 34 / 6 / 70 / 78 / 227 |
| Aventura Mall | 1046 | 10 (+0) | 6 (4) | 500 | 3 | 4 | 0 | 0 | 6 / 13 / 375 / 1 / 607 |
| Mall of America | 516 | 274 (+0) | 159 (29) | 221 | 102 | 92 | 1 (1) | 0 | 121 / 14 / 26 / 212 / 143 |
| King of Prussia | 528 | 75 (+0) | 56 (6) | 287 | 16 | 7 | 0 | 0 | 52 / 1 / 0 / 173 / 248 |
| Grand Central | 1738 | 21 (+0) | 9 (9) | 266 | 3 | 11 | 0 | 0 | 7 / 230 / 32 / 235 / 1230 |
| Oculus | 515 | 33 (+0) | 13 (5) | 120 | 13 | 6 | 0 | 0 | 12 / 89 / 0 / 98 / 243 |
| Brookfield Place | 494 | 14 (+0) | 7 (4) | 81 | 3 | 1 | 0 | 0 | 7 / 167 / 1 / 11 / 263 |
| Fulton Center | 213 | 9 (+0) | 6 (0) | 43 | 0 | 1 | 1 (1) | 0 | 6 / 26 / 0 / 95 / 56 |
| Penn Station | 1025 | 33 (+0) | 11 (8) | 246 | 14 | 12 | 0 | 0 | 9 / 128 / 6 / 259 / 619 |
| Moynihan Train Hall | 43 | 22 (+0) | 11 (2) | 10 | 8 | 9 | 0 | 0 | 6 / 2 / 0 / 8 / 26 |
| Port Authority | 396 | 9 (+0) | 1 (1) | 102 | 5 | 0 | 0 | 0 | 1 / 27 / 0 / 21 / 347 |
| Hudson Yards | 268 | 18 (+0) | 12 (1) | 113 | 2 | 4 | 1 (1) | 0 | 11 / 33 / 0 / 109 / 78 |
| Staten Island Mall | 279 | 194 (+0) | 126 (24) | 68 | 51 | 27 | 0 | 0 | 118 / 0 / 90 / 30 / 18 |
| Roosevelt Field | 382 | 226 (+0) | 158 (16) | 100 | 51 | 17 | 0 | 0 | 151 / 0 / 15 / 79 / 86 |
| Newport Centre | 346 | 12 (+0) | 7 (13) | 61 | 3 | 12 | 1 (1) | 0 | 7 / 28 / 24 / 9 / 274 |
| Jamaica Station | 101 | 4 (+0) | 0 (1) | 47 | 1 | 1 | 0 | 0 | 0 / 4 / 0 / 10 / 85 |
| Atlantic Terminal | 197 | 8 (+0) | 4 (3) | 73 | 0 | 5 | 0 | 0 | 2 / 21 / 0 / 53 / 119 |
| Macy's Herald Square | 230 | 2 (+0) | 0 (0) | 96 | 1 | 0 | 0 | 0 | 0 / 43 / 0 / 1 / 186 |
| Columbus Circle | 225 | 43 (+0) | 25 (2) | 50 | 9 | 10 | 2 (2) | 1 | 23 / 12 / 0 / 135 / 54 |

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
  - ours, not at Apple (closed or renamed?): Boulevard Bistro, La Brea Bakery, The Stacks, Camden Food Co., Turkish airways lounge, Korean  Lounge, TREA+, Lego, XpresSpa, XpresRecover, DFS Duty Free, Brooks Brothers …

- **LGA**
  - 25 m from Apple's: our gate:13436809295 “Gate 70”
  - 27 m from Apple's: our gate:6106777385 “Gate 58”
  - 26 m from Apple's: our gate:9834318943 “Gate 15”
  - 50 m from Apple's: our osm:11059543340 “Delta Sky Club”
  - 64 m from Apple's: our osm:11059543340 “Delta Sky Club”
  - 67 m from Apple's: our osm:7613111258 “Dunkin'”
  - ours, not at Apple (closed or renamed?): The Queen’s Corner, Sweetleaf Coffee Roasters

- **EWR**
  - 142 m from Apple's: our gate:10559608086 “A26”
  - 45 m from Apple's: our gate:10559608090 “A24”
  - 33 m from Apple's: our gate:10559608092 “A23”
  - 62 m from Apple's: our gate:10559608094 “A22”
  - 42 m from Apple's: our gate:10559608088 “A25”
  - 29 m from Apple's: our gate:2401095538 “B68”
  - 44 m from Apple's: our gate:2401095442 “B60”
  - 25 m from Apple's: our gate:662007434 “C83”
  - duplicate: Elevator — osm:10559608047 and osm:12219640437, 20 m apart
  - duplicate: Elevator — osm:10559608049 and osm:12219640437, 17 m apart

- **MCO**
  - 111 m from Apple's: our osm:13469755336 “Starbucks”
  - 102 m from Apple's: our osm:13469755337 “Starbucks”
  - 52 m from Apple's: our osm:13469755337 “Starbucks”
  - 56 m from Apple's: our osm:13469755337 “Starbucks”
  - 37 m from Apple's: our osm:13469755337 “Starbucks”
  - 30 m from Apple's: our gate:4661289167 “Gate 4”
  - 39 m from Apple's: our gate:4661289168 “Gate 6”
  - 35 m from Apple's: our gate:4661289403 “Gate 25”
  - duplicate: Elevator — osm:11040030164 and osm:11040030181, 21 m apart
  - duplicate: Elevator — osm:11040030164 and osm:11040030185, 21 m apart
  - duplicate: Elevator — osm:11040030168 and osm:11040030173, 21 m apart

- **ATL**
  - 38 m from Apple's: our gate:7034630332 “E1”
  - 25 m from Apple's: our gate:7034679063 “T16”
  - 28 m from Apple's: our gate:2924175957 “E34”
  - 26 m from Apple's: our gate:7034630334 “E3”
  - ours, not at Apple (closed or renamed?): Admirals Club, Gordon Biersch Brewery Restaurant, The Beauty Lounge, Proof of the Pudding, Brookstone, Z Market

- **LAX**
  - 29 m from Apple's: our osm:13307072252 “Treat me Sweet”
  - 99 m from Apple's: our osm:5338488654 “Starbucks”
  - 32 m from Apple's: our gate:3268466358 “75A”
  - 34 m from Apple's: our osm:13307072602 “Emirates Lounge”
  - 84 m from Apple's: our osm:13307072602 “Emirates Lounge”
  - 43 m from Apple's: our gate:13001956105 “Gate 61”
  - 26 m from Apple's: our gate:3268466373 “Gate 131”
  - 106 m from Apple's: our osm:13307072277 “Star Alliance Lounge”
  - duplicate: Restroom — osm:3448133717 and osm:13307072238, 19 m apart
  - duplicate: Elevator — osm:9976740315 and osm:9976740316, 21 m apart
  - duplicate: Restroom — osm:10563199877 and osm:10563199878, 21 m apart
  - ours, not at Apple (closed or renamed?): Duty Free, Centurion Lounge, Duty Free, CNN Newsstand Los Angeles, The Hollywood Reporter, Fan Shop, Burberry, Gucci, KAL Lounge, Playa Vista, To Centurion Lounge, oneWorld Alliance Lounge …

- **ORD**
  - 112 m from Apple's: our osm:6419715442 “Hudson News”
  - 94 m from Apple's: our osm:6419715442 “Hudson News”
  - 143 m from Apple's: our osm:6321771532 “Hudson”
  - 141 m from Apple's: our osm:6321771532 “Hudson”
  - 34 m from Apple's: our osm:2322673317 “"Nuts on Clark"”
  - 67 m from Apple's: our osm:2322673352 “Starbucks”
  - 133 m from Apple's: our osm:2322413115 “Brookstone”
  - 89 m from Apple's: our osm:12793911315 “Air France”
  - floor disagrees with its stated address: our osm:6071623298
  - floor disagrees with its stated address: our osm:6391409138
  - duplicate: Restroom — osm:682399129 and osm:682399130, 24 m apart
  - duplicate: Restroom — osm:682476626 and osm:682476627, 18 m apart
  - duplicate: Restroom — osm:682587963 and osm:682587964, 18 m apart
  - duplicate: Restroom — osm:682587995 and osm:682587996, 19 m apart
  - duplicate: Restroom — osm:682588016 and osm:682588018, 17 m apart
  - ours, not at Apple (closed or renamed?): Goose Island, Home Run Inn, Hudson News, Half Moon Empanadas, Cubs Bar & Grill, Argo Tea, Hudson News, ICE Dishes and Drinks, McDonald's, Argo Tea, Hudson Nonstop, The Field Museum Store …

- **SFO**
  - 25 m from Apple's: our osm:1072444849 “Valencia St.”
  - 33 m from Apple's: our osm:1072444856 “Gott's Roadside”
  - 43 m from Apple's: our gate:8132837733 “B20”
  - 29 m from Apple's: our gate:8132837732 “B19”
  - 60 m from Apple's: our gate:8132837731 “B27”
  - 38 m from Apple's: our osm:1162386900 “Gateside Market”
  - 63 m from Apple's: our gate:6883873644 “B21”
  - 31 m from Apple's: our osm:9508266006 “Black Point Cafe”
  - duplicate: Restroom — osm:1165017651 and osm:1165017657, 19 m apart
  - duplicate: Restroom — osm:9508266007 and osm:9508266008, 15 m apart
  - duplicate: Restroom — osm:9508266008 and osm:9508266009, 17 m apart
  - duplicate: Elevator — osm:10079956957 and osm:10079956987, 20 m apart
  - duplicate: Restroom — osm:1162386925 and osm:1162386926, 18 m apart
  - ours, not at Apple (closed or renamed?): Coach, New Stand, DFS Duty Free, Roasting Plant Coffee, Sky Terrace Cafe, TripTel, Drake's Brewing Co., DFS Watches, Saint Laurent, Burberry, The Manufactory, British Airways lounge …

- **MIA**
  - 41 m from Apple's: our gate:3342088835 “F18”
  - 40 m from Apple's: our gate:2874230485 “G19”
  - 35 m from Apple's: our gate:2874230477 “G16”
  - 43 m from Apple's: our gate:2874230472 “G15”
  - 45 m from Apple's: our gate:2874230473 “G10”
  - 38 m from Apple's: our gate:2874230482 “G11”
  - 33 m from Apple's: our gate:2874230487 “G8”
  - 31 m from Apple's: our gate:1244362476 “H15”
  - duplicate: Elevator — osm:10570222500 and osm:12847642818, 18 m apart
  - ours, not at Apple (closed or renamed?): Guava and Java, Guava and Java, Quiznos, Tous, DFA, My Ceviche, Penguin, Fig and Fennel, Miami Inter CF, Books and Books, Corona Express, Juan Valdez Café …

- **DFW**
  - 45 m from Apple's: our gate:5943936738 “E31”
  - 47 m from Apple's: our gate:4130873007 “E15”
  - 45 m from Apple's: our gate:6538220033 “E14”
  - 27 m from Apple's: our gate:9708475328 “D1”
  - 34 m from Apple's: our gate:9708475327 “D2”
  - 39 m from Apple's: our gate:6538220008 “E4”
  - 32 m from Apple's: our gate:6538220052 “E2”
  - 59 m from Apple's: our gate:6538220045 “E5”
  - duplicate: Starbucks — osm:4612592668 and osm:4612592911, 24 m apart
  - duplicate: Elevator — osm:10076713661 and osm:10076713663, 19 m apart
  - duplicate: Starbucks — osm:3516114653 and osm:9216847294, 19 m apart
  - ours, not at Apple (closed or renamed?): Pizzavino, Duty Free, Simply Books, CRÚ Food & Wine Bar, Stampede 66 Express, Reata Grill, Starbucks, Aveda, MAC Cosmetics, Sunglass Icon, Shinsei, Cool River Cafe …

- **BOS**
  - 77 m from Apple's: our gate:2687238421 “A13”
  - 100 m from Apple's: our osm:4757969681 “Hudson News”
  - 32 m from Apple's: our osm:4971417647 “Bank of America”
  - 32 m from Apple's: our osm:13321821733 “United Club”
  - 32 m from Apple's: our osm:2687238427 “NewsLink”
  - 38 m from Apple's: our osm:1219851170 “Delta Sky Club - Gate A18”
  - 35 m from Apple's: our osm:2687238417 “Boston Bruins”
  - 29 m from Apple's: our osm:4757957508 “Starbucks”
  - duplicate: Hudson — osm:5380535022 and osm:5380557021, 17 m apart
  - duplicate: Restroom — osm:5380572922 and osm:9325687269, 16 m apart
  - duplicate: Restroom — osm:1249779052 and osm:1249779054, 20 m apart
  - ours, not at Apple (closed or renamed?): Legal Sea Foods, Hudson, Samuel Adams Brewhouse, Ozone, Temazcal Tacos & Tortas, Hudson, Hudson, InMotion, Dunkin', Ink by Hudson, 5th & Sunset Luxury Eyewear, Au Bon Pain …

- **FLL**
  - 31 m from Apple's: our gate:3395638169 “F10”
  - 40 m from Apple's: our gate:3395638170 “F9”
  - 34 m from Apple's: our gate:3395638168 “F8”
  - 26 m from Apple's: our gate:3395638166 “F2”
  - 39 m from Apple's: our gate:3395638167 “F4”
  - 33 m from Apple's: our gate:3395638173 “F3”
  - 40 m from Apple's: our gate:3395638165 “F6”
  - 27 m from Apple's: our gate:3395638171 “F5”
  - duplicate: Restroom — osm:5269856803 and osm:8270647031, 19 m apart

- **JAX**
  - 122 m from Apple's: our osm:4823139902 “Starbucks”
  - duplicate: Restroom — osm:4600333436 and osm:4823139897, 22 m apart
  - duplicate: Restroom — osm:4600333437 and osm:4600333438, 21 m apart
  - duplicate: Restroom — osm:4823139898 and osm:4823139899, 20 m apart
  - duplicate: Restroom — osm:4823139900 and osm:4823139901, 21 m apart
  - duplicate: Elevator — osm:11778632917 and osm:12882726739, 21 m apart
  - ours, not at Apple (closed or renamed?): River City Travel Mart, Firehouse Subs, PGA Tour Shops, Riverside Walk, Southern Grounds, The Catwalk, The Verdi Market

- **PBI**
  - duplicate: Elevator — osm:11639620172 and osm:11639620173, 19 m apart

- **RSW**
  - 72 m from Apple's: our osm:3646879846 “American Airlines”
  - 28 m from Apple's: our osm:3646879803 “Palm City Market”
  - 105 m from Apple's: our osm:3649443082 “Concourse D TSA Security Screening”
  - 54 m from Apple's: our osm:3646879820 “Quiznos”
  - 27 m from Apple's: our osm:3646879843 “United Airlines”
  - 55 m from Apple's: our osm:3646879847 “Delta Airlines”
  - 114 m from Apple's: our osm:3646879841 “Air Canada”
  - 54 m from Apple's: our osm:3646879824 “Coastal News”
  - duplicate: Restroom — osm:3649840771 and osm:3649840772, 19 m apart
  - duplicate: Restroom — osm:3646879793 and osm:3646879794, 18 m apart
  - ours, not at Apple (closed or renamed?): PGA Shop, Tropical Expressions, Dunkin', The Beaches Travelmart, Southwest Airlines, Great American Bagels, Island Paradise, Great American Bagel, Books & Sanibel Bean, Starbucks, Comfort Zone, The Beaches Travelmart …

- **SRQ**
  - 45 m from Apple's: our osm:9550976521 “Budget”
  - 27 m from Apple's: our osm:1953651982 “Dewars Clubhouse”
  - 62 m from Apple's: our osm:5474296673 “Alamo”
  - 64 m from Apple's: our osm:5474296672 “National”
  - 62 m from Apple's: our osm:1155575430 “Gulf Coast Express”
  - ours, not at Apple (closed or renamed?): Dunkin', Starbucks, Gulf Breeze, Restaurant and Bar, CNBC Store SRQ, Kona Brewery, Jimmy John's, Dunkin', Anna Maria Oyster Bar

- **PIE**
  - 58 m from Apple's: our osm:1572271535 “Mazzaro's Italian Market”
  - duplicate: Restroom — osm:1178026855 and osm:1195896319, 16 m apart
  - duplicate: Enterprise — osm:1572271523 and osm:1572271524, 19 m apart
  - ours, not at Apple (closed or renamed?): Sand and Sky Shoppe, The District Pub, Hudson

- **TPA**
  - ours, not at Apple (closed or renamed?): Beers Of The World, Delta Sky Club

- **Dolphin Mall**
  - 78 m from Apple's: our osm:12961687213 “Nicole Lee”
  - 32 m from Apple's: our osm:12961587027 “Fragrance Market”
  - 40 m from Apple's: our osm:6819328524 “Starbucks”
  - 95 m from Apple's: our osm:12961587021 “Aldo”
  - 96 m from Apple's: our osm:12961587021 “Aldo”
  - 85 m from Apple's: our osm:11969044352 “Lids”
  - 29 m from Apple's: our osm:1282621757 “Saks Off 5th”
  - 40 m from Apple's: our osm:1282621766 “Burlington”
  - ours, not at Apple (closed or renamed?): GameStop, Gap, Metropol Restaurant And Bar, Racing Miami, Envy, Aeropostale, Kay Jewelers, Baya, Torrid, Cilantro Fresh Mex, Charleys Philly Steaks, Ross …

- **Dadeland Mall**
  - 32 m from Apple's: our osm:12466215151 “west elm”
  - 57 m from Apple's: our osm:12197880108 “Luli Fama Miami”
  - 45 m from Apple's: our osm:9397969496 “JCPenney”
  - ours, not at Apple (closed or renamed?): Starbucks, Steps New York, Chicken Guy!, UDON, Carrot Express, Rolex

- **Brickell City Centre**
  - 122 m from Apple's: our osm:11214375083 “Rhone”
  - 42 m from Apple's: our osm:1178593088 “Saks Fifth Avenue”
  - 52 m from Apple's: our osm:11214375098 “Ted Baker”
  - 141 m from Apple's: our osm:1179066266 “Nike”
  - 28 m from Apple's: our osm:11214375089 “Domain”
  - 27 m from Apple's: our osm:11214375108 “Häagen-Dazs”
  - 76 m from Apple's: our osm:11214375106 “Roy de France”
  - 58 m from Apple's: our osm:11214375097 “Warby Parker”
  - floor disagrees with its stated address: our osm:11214375088
  - ours, not at Apple (closed or renamed?): Tumi, Azulu, Privé Porter, Apple Store, Jo Malone, Ché by Chelsey, Diptyque', Aesop, INTERMIX, Santa Maria Novella, Lululemon, Victoria's Secret …

- **International Plaza**
  - 121 m from Apple's: our osm:13988266517 “Robert Graham”
  - 29 m from Apple's: our osm:524312554 “Dillard's”
  - 26 m from Apple's: our osm:13338492682 “Blind Tiger”
  - 107 m from Apple's: our osm:13988266516 “Vineyard Vines”
  - ours, not at Apple (closed or renamed?): Build-A-Bear Workshop, Britto, AS Revival, Body and Sole Massage, Peloton, Diamond Nails and Lashes

- **Altamonte Mall**
  - 35 m from Apple's: our osm:1093360123 “Journeys Kidz”
  - 30 m from Apple's: our osm:1093338157 “Shoe Carnival”
  - 29 m from Apple's: our osm:1093338144 “David's Bridal”
  - 45 m from Apple's: our osm:1093360092 “Sunglass Hut”
  - 31 m from Apple's: our osm:1093360104 “JCPenney”
  - 142 m from Apple's: our osm:1093360107 “Buckle”
  - 27 m from Apple's: our osm:1093360109 “Champs Sports”
  - 77 m from Apple's: our osm:1093360092 “Sunglass Hut”
  - ours, not at Apple (closed or renamed?): Things Remembered, Aeropostale, GNC, Forever 21, Sunelli, Mr. Pet, T-Mobile, Emmanuel Mensware, H & Q Jewelers, Lovisa, AT&T, Monaco Heritage

- **Aventura Mall**
  - 40 m from Apple's: our osm:729423150 “Bloomingdales”
  - 26 m from Apple's: our osm:729423146 “Nordstrom”
  - 45 m from Apple's: our osm:729423146 “Nordstrom”
  - 29 m from Apple's: our osm:729423147 “JCPenney”
  - ours, not at Apple (closed or renamed?): AMC Theaters, Macy's, Ladurée - Aventura

- **Mall of America**
  - 86 m from Apple's: our osm:5739829638 “Famous Footwear”
  - 89 m from Apple's: our osm:5739829703 “Sunglass Hut”
  - 58 m from Apple's: our osm:5739830152 “UGG”
  - 42 m from Apple's: our osm:5739829635 “Cadillac Ranch”
  - 33 m from Apple's: our osm:5739829633 “Noodles & Company”
  - 31 m from Apple's: our osm:5739830149 “Madewell”
  - 47 m from Apple's: our osm:5739830046 “Brighton Collectibles”
  - 105 m from Apple's: our osm:5739830055 “Carter's”
  - floor disagrees with its stated address: our osm:5739830184
  - ours, not at Apple (closed or renamed?): Holiday, MOA Transit Station, Huntington Bank Rotunda, Paddle North, Ruby Thai Cuisine, A&W, Baking Betty's, Love From Minnesota, I Love Minnesota, Lids, L.A. Nails, Sunglass Hut …

- **King of Prussia**
  - 95 m from Apple's: our osm:6618563921 “Intimissimi”
  - 42 m from Apple's: our osm:11993052279 “Dick's Sporting Goods”
  - 121 m from Apple's: our osm:6618563917 “Auntie Anne's”
  - 51 m from Apple's: our osm:11993052276 “Primark”
  - 74 m from Apple's: our osm:6618563919 “Abercrombie & Fitch”
  - 41 m from Apple's: our osm:6618563923 “Sunglass Hut”
  - 67 m from Apple's: our osm:9153322355 “Lids”
  - ours, not at Apple (closed or renamed?): Starbucks, Rigby & Peller, Boss, Forever 21, Torrid, AT&T, Apple Store, Shake Shack, Pink's Hot Dogs, Gap Kids, Bose, Lolli and Pops …

- **Grand Central**
  - 76 m from Apple's: our osm:473560414 “Zaro's Family Bakery”
  - 32 m from Apple's: our osm:13370072999 “Melba's American Comfort Food.”
  - 119 m from Apple's: our osm:6615147359 “Grand Central”
  - 147 m from Apple's: our osm:473560416 “Metro-North Railroad”
  - 54 m from Apple's: our osm:473560414 “Zaro's Family Bakery”
  - 34 m from Apple's: our osm:6615147359 “Grand Central”
  - 146 m from Apple's: our osm:6615147359 “Grand Central”
  - 47 m from Apple's: our osm:4035588419 “Shake Shack”
  - ours, not at Apple (closed or renamed?): MTA Metro-North, Apple Store, Grand Central, Amazon Go

- **Oculus**
  - 54 m from Apple's: our osm:6422403985 “Under Armour”
  - 31 m from Apple's: our osm:10281405382 “Épicerie Boulud”
  - 29 m from Apple's: our osm:4397706291 “Eataly”
  - 44 m from Apple's: our osm:1279337146 “World Trade Center”
  - 102 m from Apple's: our osm:1279337146 “World Trade Center”
  - 103 m from Apple's: our osm:10281405384 “Karma and Luck”
  - ours, not at Apple (closed or renamed?): Michele Lopeiore, John Varvatos, Stuart Weltzman, Venus et Fleur, London Jewelers, Kingdom Of Sweets, COS, Kate Spade New York, The Canvas, Cole Haan, Rebag, Casper …

- **Brookfield Place**
  - 26 m from Apple's: our osm:311311054 “Hudson Eats”
  - ours, not at Apple (closed or renamed?): Dig, Dos Dorros, Mah Ze Dahr

- **Fulton Center**
  - 33 m from Apple's: our osm:6121853241 “Shake Shack”
  - floor disagrees with its stated address: our osm:6121853241

- **Penn Station**
  - 67 m from Apple's: our osm:12947494289 “Cha Cha Matcha”
  - 45 m from Apple's: our osm:10000660281 “Vesuvio”
  - 36 m from Apple's: our osm:12947534826 “La Durée”
  - 34 m from Apple's: our osm:12947534827 “Davey’s Ice Cream”
  - 141 m from Apple's: our osm:11865529110 “Starbucks”
  - 51 m from Apple's: our osm:11865426867 “Chick-fil-A”
  - 27 m from Apple's: our osm:11865529110 “Starbucks”
  - 37 m from Apple's: our osm:12323976457 “Mas Tacos”
  - ours, not at Apple (closed or renamed?): Pizza Suprema, Magnolia Bakery, 4 Boy 99¢ Pizza, Threes Brewing, Maman, H&H Bagels, Burger Joint, Chopt, Raising Cane's, Pastrami Queen, Alidoro, Yono Sushi …

- **Moynihan Train Hall**
  - 93 m from Apple's: our osm:10000660263 “Threes Brewing”
  - 66 m from Apple's: our osm:10000660278 “Chopt”
  - 58 m from Apple's: our osm:12947498608 “Pastrami Queen”
  - 58 m from Apple's: our osm:12947498611 “Yono Sushi”
  - 112 m from Apple's: our osm:12947498609 “Alidoro”
  - 124 m from Apple's: our osm:9556861354 “Magnolia Bakery”
  - 70 m from Apple's: our osm:10000660267 “Duane Reade”
  - 30 m from Apple's: our osm:10000660273 “Moynihan Food Hall”
  - ours, not at Apple (closed or renamed?): Blue Bottle Coffee, Jacob’s Pickles, Maman, H&H Bagels, Vesuvio, Cha Cha Matcha, The Corner Deli;La Esquina, Amtrak Metropolitan Lounge

- **Port Authority**
  - ours, not at Apple (closed or renamed?): Beer Authority, The Times Eatery, Chick-fil-A, Burger Mania, Fushimi Times Square

- **Hudson Yards**
  - 27 m from Apple's: our osm:10995386326 “Louis Vuitton”
  - 65 m from Apple's: our osm:6407373286 “Mercado Little Spain”
  - 33 m from Apple's: our osm:10995386321 “Shake Shack”
  - 26 m from Apple's: our osm:9719135038 “Muji”
  - floor disagrees with its stated address: our osm:7674767845
  - ours, not at Apple (closed or renamed?): Kenzo, Kamasu By Kissaki

- **Staten Island Mall**
  - 45 m from Apple's: our osm:904206131 “Lidl”
  - 37 m from Apple's: our osm:904436302 “JCPenney”
  - 29 m from Apple's: our osm:904436302 “JCPenney”
  - 106 m from Apple's: our osm:904169946 “Cosmo”
  - 113 m from Apple's: our osm:8512192852 “Auntie Anne's”
  - 131 m from Apple's: our osm:904169954 “Foot Locker”
  - 61 m from Apple's: our osm:904169966 “Dave & Buster's”
  - 25 m from Apple's: our osm:904169985 “Apple Staten Island”
  - ours, not at Apple (closed or renamed?): Mon Cheri, Waffles N Crȇpes, Picture People, H&M, Against All Odds, Charleys Philly Steaks, Rȇver, Popeyes, Aeropostale, Chico's, Charlotte Russe, LED Neon Signs by Lightlab …

- **Roosevelt Field**
  - 81 m from Apple's: our osm:8783488123 “Adidas”
  - 127 m from Apple's: our osm:12342378329 “Kara New York”
  - 89 m from Apple's: our osm:12342378333 “GOAT USA”
  - 106 m from Apple's: our osm:12344541976 “Roosevelt Field Dental”
  - 59 m from Apple's: our osm:12344541977 “ClawCADE”
  - 103 m from Apple's: our osm:12342378377 “Zagg”
  - 118 m from Apple's: our osm:12342378340 “The North Face”
  - 97 m from Apple's: our osm:12342378342 “Apple”
  - ours, not at Apple (closed or renamed?): Dining District, Forever 21, LGX, Auntie Anne's, LensCrafters, MAC Cosmetics, Auntie Anne's, Hallmark, Kiehl's, Lego, A Sneaker City, minimL …

- **Newport Centre**
  - 114 m from Apple's: our osm:1293095286 “Newport”
  - 54 m from Apple's: our osm:632347279 “LensCrafters”
  - 63 m from Apple's: our osm:1293095286 “Newport”
  - 69 m from Apple's: our osm:1293095286 “Newport”
  - 69 m from Apple's: our osm:1293095286 “Newport”
  - 97 m from Apple's: our osm:1293095286 “Newport”
  - 65 m from Apple's: our osm:1293095286 “Newport”
  - 65 m from Apple's: our osm:1293095286 “Newport”
  - floor disagrees with its stated address: our osm:632347279
  - ours, not at Apple (closed or renamed?): Kings of Kobe, Diamond Hut Jewlers, The Body Shop

- **Jamaica Station**
  - 91 m from Apple's: our osm:6624448793 “Jamaica”
  - ours, not at Apple (closed or renamed?): Pizzería Cocoluah

- **Atlantic Terminal**
  - 46 m from Apple's: our osm:7087064771 “Atlantic Terminal”
  - 69 m from Apple's: our osm:11152071680 “Wetzel's Pretzels”
  - 61 m from Apple's: our osm:11152071680 “Wetzel's Pretzels”
  - 42 m from Apple's: our osm:5106080553 “Atlantic Avenue–Barclays Center”
  - 116 m from Apple's: our osm:11152084762 “Starbucks”

- **Macy's Herald Square**
  - ours, not at Apple (closed or renamed?): Hairroin Salon

- **Columbus Circle**
  - 44 m from Apple's: our osm:3248816726 “H&M”
  - 44 m from Apple's: our osm:13231885813 “La Maison du Chocolat”
  - 63 m from Apple's: our osm:10552745600 “BOGGI Milano”
  - 52 m from Apple's: our osm:6392122786 “Dizzy’s Club”
  - 33 m from Apple's: our osm:13231885812 “Therabody”
  - 34 m from Apple's: our osm:6422307085 “Tartinery”
  - 63 m from Apple's: our osm:999526102 “Whole Foods Market”
  - 29 m from Apple's: our osm:3932353664 “Masa”
  - floor disagrees with its stated address: our osm:3932353665
  - floor disagrees with its stated address: our osm:6392122786
  - duplicate: J.Crew — osm:3248816727 and osm:13232117763, 15 m apart
  - ours, not at Apple (closed or renamed?): Vineyard Vines, Starbucks, Bluebird London NYC, Hugo Boss, J.Crew, Fleet Feet, MAC Cosmetics, Swarovski, Ladurée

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
14. **Floor numbering per venue** (found by the audit). An address's "Level 2" was put on OSM
    level 1 at any venue with a floor 0; at ORD (and, by one place each, Fulton Center and
    Hudson Yards) OSM numbers floors like the signs. Now places with both an address floor and an OSM twin
    vote (one vote per twin, at least two, two-to-one) and the venue's floors, the above-the-venue
    check and the directory's "Level N" follow the result; without a clear vote the old rule
    stands (`StatedFloor.calibratedOffset`, `IndoorViewModel.statedFloorOffset`).
15. **Mall rooms by what their name says**: a bare room named "Restroom", "Toilets" or "WC" is a
    restroom, "Information Desk" an info point, "Gate 3", "Entrance A" or "Escalator" other
    (none of them tenants); the rest are shops, flagged as a guess so an Apple twin's own
    category (a restaurant, a cinema) wins.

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
- **Gates without a floor**: MCO 110/110, LGA 79/79, MIA 129/129, FLL 67/67, TPA 60/60, IAH
  123/149, SEA 70/103. No floored gate or single-floor room stands near them, so section 8's
  neighbour rule has nothing to go on and nothing else is reliable enough to state. Mapbox
  draws MCO, LGA, MIA and TPA, so the plan is right there; the directory can't switch to a gate's
  floor. FLL draws ours: its gates show on every floor as outlined tags (the existing rule).
- **Gate positions** at JFK Terminal 4 (B30–B41) sit ~38 m from Apple's consistently: OSM's
  `aeroway=gate` nodes are at the aircraft stands, Apple's at the hold rooms. Not an error to fix.
- **Floor numbering**: Apple's addresses count the ground floor as 1, OSM as 0 at most venues.
  `StatedFloor.level(forStatedFloor:venueLevels:)` converts by whether the venue has a floor 0,
  unless the venue's own places settle it (fix 14).
  At the Oculus one store's OSM level and the floor its address states read as one floor apart
  under that rule: one of the two is off by one, and nothing in either source says which.
- **No outline in OSM**: Brookfield Place, Moynihan Train Hall (an `indoor=area`), Macy's Herald
  Square, and the Canal Street and Lexington Avenue–59th Street subway complexes (platforms and
  stop areas only): directory only, no plan (`indoor_inventory.py --check` lists them as known gaps).
- **Bare floors** (places but no room outlines) at LGA, LAX, DFW, FLL, RSW, several malls: labels
  on an empty plan. Needs mapping in OSM.
- **The CDN cells** (`kovamaps.com/indoor`): fixed on the `indoor/refresh-job` branch of
  `waypoint-site` (section 8), not merged yet. Until then the job runs the old query (no landside, `repeat_on`, lift or
  `shop=mall` clauses). Bundled cells win over the CDN, so the venues above are fine; any venue
  only on the CDN has no mall outline until that job is updated (not in this repo).
- **Airports outside NY/FL**: DEN, SEA, MSP and IAH are bundled now (section 8); the rest are not (section 2).
- **CarPlay** shows no indoor maps (driving); nothing to change there.
- **Floors stated in words** ("Upper Level", "Ground floor") vote in the floor calibration like
  "Level 2" does; a UK-style "First floor" can split a vote. No bundled venue is affected today.
- **Category edges** (not changed: they need a test run): a mall's bare room named like a
  bank ("Chase") is listed as a shop over Apple's generic "service"; a tenant named with a
  passage word ("Golden Gate …", "Exit 9 …") is listed as other and not counted as a tenant, and
  the passage words lack some forms (gates, entrances, exits, lift).
- **One numbering per airport**: the calibration comes from the terminal showing, and labels the
  directory's rows from other terminals too. Right while an airport numbers floors one way.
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
| **CDN job parity**: update `indoor-plans.yml` in `waypoint-site` to `IndoorMapService.overpassQuery` (landside, `repeat_on`, lifts, `shop=mall`) and to `fetch_indoor_venues.py`'s trimming. | **Done on a branch** (`waypoint-site` `indoor/refresh-job`, section 8); not merged. |
| **Report → OSM loop**: a weekly look at `[indoor]` reports; fixes go into OpenStreetMap (with an account that follows OSM's organised-editing guidelines), and the next refresh brings them back. Aggregate counts per venue (reports per 1,000 directory opens) as a quality metric would need a count of directory opens, which is analytics the app doesn't collect today. | **Proposed**; the metric is flagged rather than built. |
| **Overture Maps places** as a second name source | **Done, narrowly** (section 8): only to name OSM units that already have a floor. Overture has no floor field, so its own places stay out of the bundle; Apple covers them on iOS. |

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
11. **O'Hare** directory: a place whose address says "Level 1" sits on the floor button's 1 and
    its row reads "Level 1" (it read "Level 2" before the calibration).

## 8. Gaps closed after the audit (2026-11-23, branch `indoor/gaps`)

All of it through the scripts, never by hand: `fetch_indoor_venues.py` (now runs
`indoor_enrich.py` on every area it writes), `indoor_enrich.py` (new, tests in
`Scripts/test_indoor_enrich.py`), `indoor_inventory.py --check` (now 47 venues, 0 problems).
Nothing from Apple was used or committed.

### Overture licence review

The earlier check (section 6) said "CDLA-Permissive-2.0". Checked again per record, over every
Overture place in the bundled venues' boxes (release `2026-10-21.0`, 87,371 places, each with
one or more `sources`): the licences are **CDLA-Permissive-2.0** (232,173 source records: Meta,
Microsoft, Overture, Overture-signals, PinMeTo, Uberall, Birdeye), **Apache-2.0** (6,262:
Foursquare Open Source Places) and **CC0-1.0** (654: AllThePlaces). So the earlier check missed
two licences, though both are permissive too. None is share-alike, so the values can go into
the ODbL cells. CDLA-Permissive-2.0 and Apache-2.0 ask for the licence and credit to go with the
data: the credits screen gains an "Overture Maps Places" line naming all three
(`Attribution.swift`). `indoor_enrich.LICENCES` is an allow-list: a record with any other
licence, or none, is skipped, so a new source with different terms in a later release is left
out until someone reviews it.

### What Overture can and can't fill

Overture places have no floor, and among the ~50,000 open ones with confidence ≥ 0.6 in these
boxes one address states a floor (an office tower's). The app drops shops with no floor
(left to Apple, which on iOS lists 22,257 places here against Overture's ~14,000), so adding
Overture's places as places of their own would add nothing on iOS and would put places on a
guessed floor in the CDN cells. So Overture is used only to **name a unit OSM already put on a
floor**. Rules (`indoor_enrich.py` docstring): open, confidence ≥ 0.8, a shop or food
category, alone inside one unnamed public non-vacant unit, no unit of another floor under it,
no same-named OSM place within 40 m. Looser rules were tried and named units wrongly
("Chicago Ohare International Airport" in a BOS room, a beach, a dentist in a private room).
The unit gets `name`, a `shop`/`amenity` if it had neither, `name:source=overture` and
`ref:overture=<GERS id>`. It keeps its OSM id and floor.

### Gate floors

A gate with no `level` takes the floor that at least 3 gates with OSM levels within 120 m all
share. Leave-one-out over the 848 floored gates of 24 airports: 844 right, 4 wrong. Those 4 disagree
with every neighbour and look like OSM mistakes; they are reported, not changed: ORD L28 (node
13522893199, level 0, neighbours 1), SFO node 10040598869 (2 vs 1), RSW D9 (node 616942847, 0 vs 1),
DEN C31 (node 2412802669, 2 vs 1). Rejected: the floor of the rooms around a gate (139 of 152 right at
ORD). Added tags: `level` and `level:inferred=gates`.

### Grand Central B2

Supported by the source, and listed already: the lower-level track platforms 102–115 (10
`railway=platform` areas) and the 42nd Street subway platforms are `level=-2`, reached by three
stairs from B1 about 30 m from the concourse. `indoor_inventory.py --check` now fails if B2 stops
being listed (`REQUIRED_FLOORS`). Grand Central Madison's levels (B4 mezzanine, B2 concourse) lie
250–400 m east, outside the venue's 230 m, and don't add floors.

### New airports

Fetched with `--osm-api` (Overpass was down): 79 cells, 3.3 MB, all with the landside flag. They
are listed in `KnownVenue.bundled` with `hasMapboxPlan: false`, so our plan draws. That is
unchecked on a device (see the list below). Rows are in the `venues` seed in `supabase/schema.sql`.
They reach the live table, and so the CDN job, only when someone applies it.
Centre and radius cover every terminal outline and gate (farthest: DEN 1,125 m, SEA 650, MSP 1,780,
IAH 1,019) and every garage within radius + `groundReach`.

Every listed floor holds named places, not just stairs or lifts:

| Airport | Floors (button) | What is on them | Floors only stairs or lifts reach (no button) |
|---|---|---|---|
| DEN | 0–6 | 0: ground-loading gates C68–C71 · 1–3: concourse gates (gates on 1 and 2), shops and food · 4: United Club East · 5–6: Jeppesen Terminal (Great Hall, ticketing, 20 airline counters on 6) | 7 |
| SEA | B1, 0–6 | 0–1: gates, the main food court and shops · 2: lounges, food · 3–4: prayer room, chargers · 5–6: the Central Terminal mezzanine (restaurants, shops, Alaska Lounge) | — |
| MSP | B1, 0, 1, 2 | 1–2: concourse gates (35 and 83), shops, food · B1 and 0: a bar, restrooms, a café | B3, B2, 3, 4, 5 |
| IAH | 1, 2 | 2: gates, most shops and food · 1: Centurion Lounge, a few shops | B1, 1.5, 3–7 |

Open: SEA has 70 and IAH 123 gates with no floor and nothing near them to floor them from. IAH has
no room outlines ("bare floors"). Two duplicates the app merges: SEA's "All Gender Restroom" mapped
twice 1 m apart, and MSP's "Uptop".

### Per-venue changes

| Venue | Gates floored from neighbours | Units named from Overture | Other |
|---|---|---|---|
| ATL | 5 | — | |
| LAX | — | 1: DFS | |
| ORD | 6 (4 inside the inventory's box) | 9: MAC Cosmetics, Vosges Haut Chocolat, Chicago Style Hot Dogs, America's Dog & Burger, Reggio's Pizza Express, Berghoff Cafe, The Great American Bagel Bakery, InMotion, La Tapenade Mediterranean Café | |
| SFO | 13 | — | |
| DFW | 4 | — | |
| BOS | 3 | — | |
| PBI | 4 | — | |
| DEN | 4 | — | new |
| SEA | 3 | 1: Fireworks Gallery | new |
| MSP | 3 | — | new |
| IAH | — | — | new |
| Grand Central | — | 1: Doughnut Plant | B2 confirmed, now checked |
| Staten Island Mall | — | 1: Lobo Loco | |

Everything else is unchanged; `indoor_enrich.py` run twice in a row changes nothing.

### The refresh job (`waypoint-site`, branch `indoor/refresh-job`)

`indoor-plans.yml` / `scripts/build_indoor_plans.py` now builds the CDN cells in the bundle's
format. It asks Overpass the app's query (`fetch_indoor_venues.query`, with the landside, `repeat_on`,
lift and `shop=mall` clauses), trims each answer the bundle's way, and writes `landside: true`.
It then runs both `indoor_enrich.py` passes per venue and publishes through the existing commit and
Pages steps. Cells from the old query count as stale and are rebuilt as the nightly time budget
allows. The three scripts are copied verbatim into `scripts/kova_indoor/`: copy them again when
they change here. Overture answers are cached per venue and release in `_data/overture_places.json`. The file is committed but not served by Pages. Set the workflow's `OVERTURE_RELEASE` once Overture withdraws the pinned release.
Without duckdb, or with S3 down, the job warns and publishes without new names. It doesn't rebuild
this repo's bundle; that is still `fetch_indoor_venues.py --refresh`. Kova web reads only tags the
trimmed cells keep (`name`, `ref`, `level`, `shop`, `amenity`, `aeroway`, `indoor`, `building`,
`highway`).

### Verify on the phone (in addition to section 7)

12. **DEN, SEA, MSP, IAH**: "Browse DEN" and so on appear; our plan draws with the floors above. If
    Mapbox draws its own plan too, set `hasMapboxPlan` to true for that airport. A gate floored from its
    neighbours (SFO, ORD) switches the floor from its directory row.
13. **ORD Terminal 3 / LAX TBIT**: a unit named from Overture ("Berghoff Cafe", "DFS") shows in the
    directory on its floor.

## 9. Indoor experience (2026-11-24, branch `indoor/experience`)

Data through the scripts again, never by hand, and nothing from Apple: Apple Maps was only looked
at. Sources used: OpenStreetMap (its own API: Overpass was at capacity) and Overture Maps Places
under CDLA-Permissive-2.0, Apache-2.0 or CC0 (section 8's rules, unchanged). Airport-published
directories and Wikidata were looked at for floors and give none under a licence that allows
bundling, so they are not used.

### Gate floors from the gate's own ways

Many airports map a gate as a vertex of the indoor corridor or footway it opens onto, or of its
jet bridge, and those ways carry a `level`. The fetch now records those floors on unfloored gates
(`level:ways`, `level:jet_bridge`; `fetch_indoor_venues.record_gate_ways`) and
`indoor_enrich.way_floors` gives the gate the indoor ways' floor when they all agree, no jet bridge
of it disagrees, and the venue already has that floor from OSM's own places (`level:inferred=ways`).
Gates floored this way vote in the neighbour rule as well, but a unanimous vote of OSM's own
gate levels around one overrules its way-floor (ORD's L gates), and only OSM's own levels are
reported as suspects.

Checked against the gates of 12 airports (ORD, SFO, BOS, DEN, SEA, DFW, LAX, ATL, MSP, JFK, EWR,
JAX) whose own `level` is known and whose indoor ways give one: **683 agree, 16 don't**. The 16
are at ORD (8: L and M gates; at L28 the neighbouring gates side with the corridor), BOS (5,
Terminal E), SFO, DEN (C31, already a suspect in section 8) and JFK (1 each): there OSM's gate and
its corridor disagree. Outside ORD and BOS, 425 of 427 agree. Rejected:

- **A jet bridge alone.** At BOS its floor matched the gate's; at JFK Terminal 4, 21 of 22 bridges
  are a floor above the gate, even when every shop within 150 m is on the bridge's floor. That
  ruled out flooring MIA's 124 gates, whose only evidence is their jet bridges (all level 1).
- **A floor nothing else is on.** One DFW gate on a footbridge tagged 2 and one tagged 3 gave the
  terminal two floor buttons for a gate each; the "venue has that floor" check drops them.

Still unfloored, and why: **LGA** (79: the jet bridges and corridors disagree at 38 gates, the rest
have neither), **MIA** (129: jet bridges only), **FLL** (67: gates stand alone), **IAH** (123 of
149: gates stand alone, and the 26 floored ones are too far apart to vote), **TPA** (58 of 60:
bridges a floor above the concourse). **SEA**, **MCO**, **DFW** and **LAX** are now fully or
nearly fully floored.

New suspects (OSM gate tag against every neighbour's, not changed): SNA 22 A,B,C (node 5647854921)
and 1 A,B,C (node 10559411162), both 0 where the neighbours say 1.

### New venues

Probed in OSM on 2026-11-23 (gates with floors, shops with floors, indoor ways), then fetched with
`--osm-api`. Cut: airports with gates only or no indoor data (PHL had no floored places, CLT 3,
STL, MDW, MSY, PIT, HOU, DAL thin), malls without a `shop=mall` outline or with under ~40 floored
stores (The Galleria Houston, Woodfield, Lenox, Water Tower Place, The Grove, Sawgrass Mills,
American Dream, Garden State Plaza, Cherry Creek, Natick, Topanga, Glendale Galleria, UTC, Galleria
Dallas, Fashion Valley, Westfield San Francisco Centre), and stations with no outline (Salesforce
Transit Center, Chicago Union Station, South Station).

- **18 airports**: SAN, IAD, LAS, SLC, DCA, HNL, DTW, BWI, SJC, SNA, SMF, PHX, AUS, BNA, PDX, RDU,
  MCI, CLE. Boxes and radii from their passenger terminal outlines (not cargo, FBOs or hangars).
  Listed with `hasMapboxPlan: false`; where Mapbox does draw a plan (seen at SEA and DEN), the
  runtime check gives it the floor and ours stays off.
- **12 malls**: South Coast Plaza, Tysons Corner Center, Del Amo, Ala Moana, Fashion Show, NorthPark,
  Westfield Valley Fair, Westfield Century City, Prudential Center (with Copley Place), Fashion
  Centre at Pentagon City, Somerset Collection, Bellevue Square.
- **4 stations**: Denver Union Station, Washington Union Station, Los Angeles Union Station, Ogilvie
  Transportation Center (`STATIONS` in the fetch script, kind `station` in the inventory).

All are in `KnownVenue.bundled` and the `venues` seed in `supabase/schema.sql`; the live table
gets them only when someone applies the seed. The bundle is now 741 cells, 31 MB (420, 18 MB
before). Every airport was also refreshed from OSM, so the other numbers move with upstream edits:
JFK's own floored gates went from 15 to 70 (mappers tagged them), SFO gained floors 1.5, 4 and 5
(newly mapped rooms and areas), Terminal 5 at JFK is now mapped on one floor.

### Before and after

Gates "with floor" counts OSM's own and both inferred kinds. Floors are the inventory's (section 2).

| Venue | Kind | Gates (with floor) | Shops + food | Floors |
|---|---|---|---|---|
| JFK | airport | 132 (15) → 132 (91) | 75 → 74 | 0, 1, 2, 3 |
| LGA | airport | 79 (0) → 79 (0) | 20 → 20 | 1, 2, 3, 4 |
| EWR | airport | 80 (4) → 80 (4) | 3 → 3 | 0, 1, 2 |
| MCO | airport | 110 (0) → 110 (110) | 2 → 2 | 2, 3, 6 |
| ATL | airport | 201 (187) → 201 (187) | 27 → 26 | 0, 1 |
| LAX | airport | 118 (10) → 118 (97) | 85 → 83 | 0, 1, 2, 3, 4, 5, 6 |
| ORD | airport | 204 (199) → 204 (203) | 217 → 217 | B2, B1, 0, 1, 2, 3, 4, 5 |
| SFO | airport | 121 (88) → 121 (108) | 144 → 154 | B1, 0, 0.5, 1, 2, 3 → B1, 0, 0.5, 1, 1.5, 2, 3, 4, 5 |
| MIA | airport | 129 (0) → 129 (0) | 71 → 71 | 1, 2 |
| DFW | airport | 151 (24) → 151 (151) | 113 → 110 | 0, 1 |
| BOS | airport | 113 (105) → 113 (109) | 128 → 128 | B1, 0, 1, 2, 3, 4 |
| FLL | airport | 67 (0) → 67 (0) | 0 → 0 | 0, 1 |
| JAX | airport | 20 (2) → 20 (20) | 18 → 18 | 1, 2 |
| PBI | airport | 36 (36) → 36 (36) | 0 → 0 | 0, 1 |
| RSW | airport | 28 (28) → 28 (28) | 43 → 43 | 0, 1 |
| SFB | airport | 16 (0) → 16 (0) | 0 → 0 | — |
| SRQ | airport | 18 (13) → 18 (13) | 10 → 10 | 0, 1 |
| PIE | airport | 12 (12) → 12 (12) | 6 → 6 | 0, 1, 1.5 |
| DAB | airport | 7 (0) → 7 (0) | 0 → 0 | — |
| TPA | airport | 60 (0) → 60 (2) | 9 → 9 | 0, 1, 2, 3, 8 |
| DEN | airport | 177 (176) → 177 (177) | 128 → 128 | 0, 1, 2, 3, 4, 5, 6 |
| SEA | airport | 103 (33) → 103 (100) | 90 → 90 | B1, 0, 1, 2, 3, 4, 5, 6 |
| MSP | airport | 121 (121) → 121 (121) | 38 → 38 | B1, 0, 1, 2 |
| IAH | airport | 149 (26) → 149 (26) | 31 → 31 | 1, 2 |
| SAN *(new)* | airport | 54 (54) | 68 | 0, 1, 2 |
| IAD *(new)* | airport | 146 (131) | 88 | 0, 1, 2 |
| LAS *(new)* | airport | 110 (94) | 47 | B1, 0, 1, 2 |
| SLC *(new)* | airport | 87 (87) | 71 | 1, 3 |
| DCA *(new)* | airport | 59 (33) | 2 | 0, 1, 2 |
| HNL *(new)* | airport | 59 (59) | 33 | 0, 1, 2 |
| DTW *(new)* | airport | 133 (31) | 38 | 1, 2 |
| BWI *(new)* | airport | 77 (18) | 31 | 1, 2 |
| SJC *(new)* | airport | 37 (31) | 26 | 0, 1, 2, 3, 4 |
| SNA *(new)* | airport | 22 (22) | 1 | 0, 1 |
| SMF *(new)* | airport | 34 (30) | 35 | 0, 1, 2 |
| PHX *(new)* | airport | 111 (0) | 24 | 1, 2 |
| AUS *(new)* | airport | 37 (4) | 42 | 1 |
| BNA *(new)* | airport | 51 (40) | 24 | 1, 2 |
| PDX *(new)* | airport | 53 (48) | 26 | 0, 2 |
| RDU *(new)* | airport | 45 (45) | 10 | 1, 2 |
| MCI *(new)* | airport | 40 (35) | 41 | 0, 1, 2 |
| CLE *(new)* | airport | 49 (49) | 0 | 1 |
| Dolphin Mall | mall | — | 194 → 194 | 0, 1 |
| Dadeland Mall | mall | — | 53 → 53 | 0, 1, 2 |
| Brickell City Centre | mall | — | 53 → 53 | 0, 1, 2, 3 |
| International Plaza | mall | — | 40 → 40 | 1, 2 |
| Altamonte Mall | mall | — | 48 → 48 | 0 |
| Aventura Mall | mall | — | 4 → 4 | 0, 1, 2, 3 |
| Mall of America | mall | — | 262 → 262 | B1, 0, 1, 2, 4 |
| King of Prussia | mall | — | 79 → 79 | 0, 1, 2 |
| South Coast Plaza *(new)* | mall | — | 220 | B1, 0, 1, 2, 3 |
| Tysons Corner Center *(new)* | mall | — | 223 | 0, 1, 2, 3 |
| Del Amo Fashion Center *(new)* | mall | — | 97 | B1, 0, 1, 2 |
| Ala Moana Center *(new)* | mall | — | 146 | 0, 1, 2, 3, 4 |
| Fashion Show *(new)* | mall | — | 233 | 0, 1, 2 |
| NorthPark Center *(new)* | mall | — | 194 | 0, 1, 2 |
| Westfield Valley Fair *(new)* | mall | — | 278 | B1, 0, 1, 2 |
| Westfield Century City *(new)* | mall | — | 213 | B1, 0, 1, 2, 4 |
| Prudential Center *(new)* | mall | — | 58 | B2, B1, 0, 1, 2, 3 |
| Fashion Centre at Pentagon City *(new)* | mall | — | 102 | B1, 0, 1, 2 |
| Somerset Collection *(new)* | mall | — | 153 | 0, 1, 2 |
| Bellevue Square *(new)* | mall | — | 209 | B1, 0, 1, 2, 20, 22, 30 |
| Denver Union Station *(new)* | station | — | 33 | B1, 0, 1 |
| Washington Union Station *(new)* | station | — | 17 | B1, 0, 1 |
| Los Angeles Union Station *(new)* | station | — | 9 | B2, B1, 0, 1 |
| Ogilvie Transportation Center *(new)* | station | — | 64 | 0, 1, 2 |
| Grand Central | station | — | 15 → 15 | B2, B1, B0.5, 0, 1 |
| Oculus | mall | — | 26 → 26 | B2, B1, 3 |
| Brookfield Place | mall | — | 14 → 14 | 2 |
| Fulton Center | station | — | 4 → 4 | B2, B1, 0, 2 |
| Penn Station | station | — | 28 → 28 | B2, B1, 0, 1 |
| Moynihan Train Hall | station | — | 19 → 19 | B1, 0, 1 |
| Port Authority | station | — | 6 → 6 | B3, B1, 0, 1, 2 |
| Hudson Yards | mall | — | 15 → 15 | 0, 1, 2, 3, 4, 8 |
| Staten Island Mall | mall | — | 208 → 208 | 0, 1, 2 |
| Roosevelt Field | mall | — | 220 → 220 | B1, 0, 1 |
| Newport Centre | mall | — | 10 → 10 | 0, 1, 2 |
| Jamaica Station | station | — | 1 → 1 | 0 |
| Atlantic Terminal | station | — | 3 → 3 | B2, B1, 0, 1 |
| Macy's Herald Square | mall | — | 1 → 1 | 0 |
| Columbus Circle | mall | — | 34 → 34 | B3, B2, B1, 0, 1, 2, 3, 4 |

**Totals:** 47 → 81 venues; gates 2252 → 3456, with a floor 1079 → 2406; shops and food 2595 → 5454.


### Licences screen

Profile → About → Acknowledgements gains **Map Data Licences**: OpenStreetMap (ODbL notice),
Foursquare Open Source Places via Overture (notice plus the full **Apache-2.0** text), Overture Maps
Places (notice plus the full **CDLA-Permissive-2.0** text) and AllThePlaces (CC0). The texts ship
in `Waypoint/Resources/Licences` (Apache-2.0 as published by apache.org, sha256 `cfc7749b…`), so
they show offline. `DataLicenceTests` checks they are in the bundle.

### Rendering (see INDOOR.md 5 and 5b)

Our plan is now native style layers (`IndoorPlanLayers`) instead of SwiftUI annotations: one source
per venue with every floor in it, the floor a filter, a 0.22 s cross-fade between floors, rooms
tinted by category, labels in three zoom tiers collided by Mapbox, gate tags on a yellow plate.
The floor button also steps by swipe. A camera following the dot now enters and leaves venues
too (it never settles, so the model only heard about it at idle before).

Profiled in the simulator (Time Profiler via `agent-device perf cpu`, Grand Central, 17 s of
pinching, panning and five floor changes): 3.4 s of main-thread samples, of which the app's indoor
code is ~13 ms; the rest is Mapbox rendering and the run loop. No hangs were recorded; the longest
busy run on the main thread was ~54 ms. Frame-rate sampling is only available on a device, so
the frame rate itself is still to be checked on the phone.

### Verify on the phone (in addition to sections 7 and 8)

14. **Grand Central or Mall of America**: zoom in while the map follows you; the plan and floor
    button appear during the pinch, and go when you zoom out. Swipe up on the floor button: the
    next floor cross-fades in, with no stall.
15. **JAX or FLL**: gate tags are yellow plates, readable at a glance; an unfloored gate's plate is
    dark with a yellow edge.
16. **SEA, MCO, DFW**: a gate's directory row switches to its floor (gates newly floored from
    their corridors).
17. **One of the new airports, malls or stations** (Tysons Corner, SAN, Denver Union Station): "Browse …"
    appears and the plan draws, or Mapbox's does where it has one.
18. **Profile → About → Acknowledgements → Map Data Licences**: the Apache-2.0 text is complete.

## 10. More venues (2026-11-24, branch `indoor/more-venues`)

Every remaining large and medium US hub airport whose terminals OSM maps inside (plus BOI, TUS,
TUL, BHM, MHT), the biggest US malls with 20+ named stores on floors inside a `shop=mall` outline,
and five stations whose outline holds shops or services on floors. Fetched with
`fetch_indoor_venues.py --osm-api --no-overture`, then `indoor_enrich.py` with Overture for store
names (12 units named). OSM and Overture only: nothing from Apple Maps is stored.

- **24 airports**: PHL, CLT, MDW, STL, PIT, IND, SJU, CMH, HOU, SDF, ABQ, BOI, TUS, TUL, DAL, BHM,
  MHT, OAK, SAT, MSY, MKE, CVG, ONT, BDL. Listed with `hasMapboxPlan: false`, like section 9's.
  Several are mostly gates and terminal outlines with almost no shops mapped (PHL, TUL, DAL,
  OAK, MSY, BDL, SAT, MKE, CVG), and at MDW, STL, PIT, OAK, SAT, MSY, MKE, CVG and ONT no gate
  has a floor yet. ABQ's and SJU's boxes take in
  an FBO tagged `aeroway=terminal`, so their radii are a little wide.
- **54 malls**, from Westfield Southcenter and Gurnee Mills to Dayton Mall (`MALLS` in the fetch
  script), including Galleria Dallas, now that it has 90+ floored stores.
- **5 stations**: Salesforce Transit Center, Chicago Union Station, South Station, North Station,
  Back Bay Station.

Royal Hawaiian Center and International Market Place sit 260 m apart: both are centred on their
own `shop=mall` outline with radii that keep each outline resolving to its own venue
(`KnownVenueTests`). Their shop counts below are per fetch box, which overlap, so both include
some of the other's (and Waikiki Shopping Plaza's) stores. Back Bay Station's circle (140 m) overlaps
Prudential Center's, so the Dartmouth Street side of Copley Place (about 14%) now resolves to
Back Bay; both venues' own outlines still resolve to themselves. Before applying the seed, check the
live `venues` table for admin-added rows with the same generic short names (Mayfair, Washington
Square, Eastridge, Back Bay): `on conflict (short_name)` overwrites them.

All are in `KnownVenue.bundled` and the `venues` seed. The bundle is now 1,245 cells, 43 MB
(741 cells, 31 MB before); 26 of the new cells hold no elements.

Floors struck through were taken off in section 11 (no named place on them).

| Venue | Kind | Gates (with floor) | Shops + food | Floors |
|---|---|---|---|---|
| PHL | airport | 127 (43) | 0 | 1, 2 |
| CLT | airport | 124 (90) | 8 | 1, 2 |
| MDW | airport | 43 (0) | 32 | 0, 1, 2 |
| STL | airport | 54 (0) | 25 | ~~0~~, 1 |
| PIT | airport | 56 (0) | 18 | 1, 2, 3 |
| IND | airport | 40 (40) | 5 | 0, 1, 2 |
| SJU | airport | 35 (29) | 32 | 2, 3 |
| CMH | airport | 34 (34) | 7 | 1 |
| HOU | airport | 30 (30) | 18 | 1, 2 |
| SDF | airport | 23 (23) | 51 | 0, 1, 2, 3 |
| ABQ | airport | 24 (2) | 21 | ~~B1, 0, 1~~, 2, ~~3~~ |
| BOI | airport | 23 (2) | 10 | 0, 1, 2 |
| TUS | airport | 21 (1) | 14 | 0, 1 |
| TUL | airport | 22 (11) | 0 | 1 |
| DAL | airport | 20 (20) | 1 | 1 |
| BHM | airport | 19 (19) | 15 | 0, 1 |
| MHT | airport | 14 (14) | 15 | 2 |
| OAK | airport | 29 (0) | 0 | ~~0, 1~~ (none) |
| SAT | airport | 28 (0) | 0 | ~~B1, 0, 1, 2~~ (none) |
| MSY | airport | 35 (0) | 1 | 0 |
| MKE | airport | 48 (0) | 0 | 2 |
| CVG | airport | 47 (0) | 0 | ~~0, 1, 2~~ (none) |
| ONT | airport | 27 (0) | 5 | 1 |
| BDL | airport | 22 (22) | 1 | 1 |
| Westfield Southcenter | mall | — | 171 | B1, 0, 1, 2 |
| Gurnee Mills | mall | — | 163 | 0 |
| The Shops at Santa Anita | mall | — | 172 | 0, 1 |
| Easton Town Center | mall | — | 157 | 0, 1, 2, 3 |
| Westfield Galleria at Roseville | mall | — | 138 | 0, 1, 2 |
| Fashion Outlets of Chicago | mall | — | 128 | 0, 1, 2 |
| Twelve Oaks Mall | mall | — | 159 | 0, 1, 2 |
| The Mall at Green Hills | mall | — | 121 | 0, 1 |
| Chandler Fashion Center | mall | — | 118 | 1, 2 |
| Perimeter Mall | mall | — | 115 | 0, 1 |
| Memorial City Mall | mall | — | 115 | 0, 1 |
| Mayfair | mall | — | 111 | B1, 0, 1 |
| Jordan Creek Town Center | mall | — | 113 | 1, 2 |
| Washington Square | mall | — | 134 | 0, 1 |
| Galleria Dallas | mall | — | 104 | 1, 2, 3 |
| Montclair Place | mall | — | 87 | 0, 1 |
| Clackamas Town Center | mall | — | 98 | 0, 1 |
| Rosedale Center | mall | — | 87 | 0, 1 |
| Eastridge | mall | — | 84 | 0, 1 |
| Springfield Town Center | mall | — | 90 | 0, 1, 2 |
| The Mall in Columbia | mall | — | 120 | 0, 1 |
| Short Pump Town Center | mall | — | 96 | 0, 1 |
| City Creek Center | mall | — | 87 | B1, 0, 1, 2, 9 |
| Arden Fair | mall | — | 69 | 0, 1 |
| Ross Park Mall | mall | — | 63 | 0, 1 |
| Stonestown Galleria | mall | — | 56 | B1, 0, 1, 2 |
| Hillsdale Shopping Center | mall | — | 61 | 0, 1 |
| Danbury Fair | mall | — | 57 | 0, 1, 2 |
| Fashion Island | mall | — | 45 | B1, 0, 1 |
| Westfield Plaza Bonita | mall | — | 46 | 0, 1 |
| San Francisco Ferry Building | mall | — | 53 | 0, 1, 2 |
| Westfield Oakridge | mall | — | 37 | 0, 1 |
| Westfield Culver City | mall | — | 38 | 0, 1, 2 |
| Crabtree Valley Mall | mall | — | 38 | 0, 1 |
| Willow Grove Park | mall | — | 37 | 1, 2 |
| Scottsdale Fashion Square | mall | — | 43 | 0, 1, 2 |
| CambridgeSide | mall | — | 32 | 0, 1 |
| Beverly Center | mall | — | 33 | 0, 2, 6, 7 |
| International Market Place | mall | — | 132 | B1, 0, 1, 2, 4 |
| Santa Monica Place | mall | — | 31 | 0, 1, 2 |
| The Forum Shops at Caesars | mall | — | 40 | 0, 2, 3 |
| Providence Place | mall | — | 24 | B2, 1, 2, 3, 4 |
| Walden Galleria | mall | — | 23 | 1, 2 |
| The Shops at Crystals | mall | — | 47 | 0, 1, 2, 3 |
| CoolSprings Galleria | mall | — | 26 | 0, 1 |
| Flatiron Crossing | mall | — | 23 | 0, 1 |
| Royal Hawaiian Center | mall | — | 113 | B1, 0, 1, 2, 3, 4 |
| Coronado Center | mall | — | 129 | 0, 1 |
| Woodland Hills Mall | mall | — | 120 | 0, 1 |
| Park City Center | mall | — | 106 | 0, 1, 2 |
| The Mall at Fairfield Commons | mall | — | 100 | 0, 1 |
| Boise Towne Square | mall | — | 98 | 0, 1, 2 |
| Pheasant Lane Mall | mall | — | 119 | 0, 1 |
| Dayton Mall | mall | — | 95 | 0, 1 |
| Salesforce Transit Center | station | — | 48 | 0, 1, 2, 3, 7 |
| Chicago Union Station | station | — | 19 | B2, B1, 0 |
| South Station | station | — | 9 | B3, B2, ~~B1~~, 0, 1, 2, ~~3~~, 4 |
| North Station | station | — | 19 | B3, ~~B2~~, B1, 0, 1 |
| Back Bay Station | station | — | 13 | B1, 0 (1, 2 were Copley Place's) |

## 11. Floor buttons only for floors with named places (2026-11-24, branch `indoor/prune-floors`)

The rule: a floor gets a floor-picker button only when at least one named place is on it. A floor
that only stairs, lifts or escalators reach, or that holds only unnamed rooms, corridors and walls,
showed a button for an empty plan. `Scripts/indoor_prune.py` (tests in
`Scripts/test_indoor_prune.py`) takes such floors off the bundled cells, and
`fetch_indoor_venues.py` runs it after `indoor_enrich.py` on every refresh, over every venue.
`indoor_inventory.py --check` now fails on any floor a venue, or one of its outlines, lists with
no named place ("... (run indoor_prune.py)"): 69 venues or outlines (132 floors, 81 `--check`
lines) before, 0 after.

- **Where floors are judged: as the app does.** The app's venue is one outline at a time, a
  terminal, station or mall ring with at least 8 things inside, not counting lifts (a mall needs
  3 stores too). Its button lists the floors of what's inside plus the gates on its piers (a gate
  outside every outline, nearest a venue's wall within 150 m) (`IndoorViewModel.venueOutlines`,
  `makeNeighbourhood`, `floorValues`). So an element inside venue outlines keeps only the floors
  every one of them has named places on: the camera may pick any of them (SFO's Boarding Area C
  lies inside Harvey Milk Terminal 1), and each outline is checked on exactly what it lists. The
  cost: such an element no longer draws on the outer outline's floor either (SFO areas
  1340856379–81 on Harvey Milk Terminal 1's 0; at DAL and MSY three lift nodes), though that floor
  keeps its button. With
  no outline under the camera the app offers no floors at all, so an element inside none is
  judged by its inventory venue area instead: a stricter stand-in, matching how the list of known
  bad floors was drawn up, that also catches a floor nothing in the whole venue names.
- **Named place**: a gate (named or not; the app labels it by its `ref`), a restroom (an
  `amenity=toilets`, or a `room=toilets` that is an `indoor` room; an unnamed one is "Restroom"),
  or a shop, amenity, room, area or corridor with a `name` or `ref`, on at most 4 floors (more is a
  shaft). A room or area named only for a way up or down ("Escalator", "Emergency Stairs West")
  counts as stairs. A station, bus station, taxi or rental desk with a `level` is an amenity on
  that floor, as in the app (`isIndoorLandside`).
- **What changes**: rooms, corridors, areas, walls and amenities lose the floors they may not keep
  (`level`/`repeat_on` rewritten, removed floors in `level:pruned`); one left on no floor is
  dropped. Stairs, lifts and shafts list no floor while anything else does, so they stay whole,
  except in a venue that keeps no floor at all, where they'd be all it lists. Gates, outlines,
  ground places and every named place (a named shop or room on more than 4 floors too) are
  untouched; an unnamed station loses its floor but stays, as a ground place. 447 elements dropped (264 stairs,
  73 lifts, 49 rooms, 26 corridors, 17 amenities such as drinking water and binoculars, 12 areas,
  5 walls, 1 shop) and 93 rewritten, in 140 cells. The only named ones are ABQ's four "Escalator"
  areas (three dropped, one cut from 1–2 to 2); no gate, no restroom. Run again, or followed by
  `indoor_enrich.py`, nothing changes.
- **Overlapping areas**: an element inside no outline but two venue areas keeps the floors either
  area keeps, and its floor counts toward an area only when that area keeps it, or neither does.
  Back Bay Station's 1 and 2 came only from two Copley Place corridors (ways 841958341,
  842508170) inside its circle and Prudential Center's box, outside the station's outline (and in
  no outline the app makes a venue), on floors Prudential Center names. They stay, and Back Bay
  lists B1, 0, as the app does for the station's outline.
- **Inventory Floors column**: besides the floors taken off (below) and Back Bay's 1 and 2, it now
  counts named, floored stations as the app does, so ten venues show floors they already had in the
  app: MCO 0, DFW 2, Fashion Centre at Pentagon City B2, Grand Central B4, Oculus B4, Port
  Authority B2, Newport Centre B2, Jamaica Station B3, B2 and 2, Atlantic Terminal B3, Macy's
  Herald Square B1 (subway, PATH, LIRR and people-mover stations).

Taken off, by venue area (the inventory's Floors column), then by outline:

| Venue | Floors taken off | Floors left | On the removed floors |
|---|---|---|---|
| STL | 0 | 1 | one unnamed electronics shop; its gates have no floor |
| ABQ | B1, 0, 1, 3 | 2 | B1–1: "Escalator" areas, stairs and lifts · 3: the top of an unnamed area from 2 |
| OAK | 0, 1 | none | stairs and lifts only; its 29 gates have no floor |
| SAT | B1, 0, 1, 2 | none | stairs and lifts only; its 28 gates have no floor |
| CVG | 0, 1, 2 | none | stairs, a lift and 3 unnamed rooms; its 47 gates have no floor |
| MCO | 3 | 0, 2, 6 | 44 stairs, 19 lifts, one unnamed room (0 is Terminal B's Magical Express desk, listed by the app all along) |
| SFO | 1.5 | B1, 0, 0.5, 1–5 | 7 unnamed rooms, shafts and lifts |
| BOS | B1 | 0–4 | one unnamed corridor, stairs, lifts |
| TPA | 3, 8 | 0, 1, 2 | 3: one unnamed room, stairs, lifts · 8: 4 unnamed corridors, lift shafts |
| SEA | 4 | B1, 0–3, 5, 6 | 3 unnamed charging stations (section 8's "chargers"), stairs, lifts |
| MCI | 0 | 1, 2 | one unnamed room, stairs, lifts |
| Dadeland Mall | 2 | 0, 1 | one unnamed car wash |
| South Coast Plaza | B1 | 0–3 | one unnamed loading dock |
| Washington Union Station | 1 | B1, 0 | 14 unnamed rooms, a corridor, stairs, an unnamed bus station (kept, unfloored) |
| Los Angeles Union Station | B1, 1 | B2, 0 | unnamed rooms and corridors, stairs, lifts |
| South Station | B1, 3 | B3, B2, 0, 1, 2, 4 | an unnamed room or two, stairs, shafts (B3 keeps its platforms, which have refs; B2 the Silver Line Busway) |
| North Station | B2 | B3, B1, 0, 1 | two unnamed rooms tagged `-1;-2`, stairs, a shaft |

Outlines that list a floor with nothing named inside them on it (stairs, lifts, unnamed rooms):
MIA Concourse J 2 · TPA Airside F 3, 4, and an unnamed TPA outline (way 804328899) 2, 3, 8 · MCO
Terminal A B1, 1, 2, 3 (stairs and lifts only), Terminal B 3 · SAT Terminal A B1, 0, 1 and
Terminal B B1–2 · IAH Terminal A B1, 1–3 · MSY Concourse C 0, 1 · TUS main terminal 0 · DAL way
25661629 0, 1 · PHX Gates D11–D18 2 · ABQ Sunport B1, 0, 1, 3 · LAS Terminal 3 1 · SFO Harvey Milk
Terminal 1 B1, Boarding Area C 0, Terminal 2 0, International Terminal Main Hall 0, Terminal 3 B1 and 2, way
221663595 1, 3 · OAK Terminal 2 0, 1 · STL Concourse E 0 · CVG Main Terminal 0–2 · MCI way
1148573810 0 · PHL Terminal D/E Ticketing 0–2, Terminal A West Ticketing 0, 1, 3, Baggage Claim D/E
and A East 0, 1, way 145467699 0, 1 · JFK Terminal 7 0–3 (stairs and lifts only) · EWR Terminal B
1, 2, 2.5, 3 · CLE Main Terminal B1–2 (stairs and lifts only) · ORD Terminal 1 B1, 3, Terminal 2
B1, 3, Terminal 3 2, 3, Concourse B B1, Concourse C B1, 0, Concourse H/K Hall of Flags 0, 2 and
Link 0, relation 9375355 B1 · DTW McNamara Terminal 0–3 (stairs and lifts only), Evans Terminal 1 ·
MKE Main Terminal 0, 1 · MSP Terminal 2 2 · Chicago Union Station B2 · LA Union Station's outline
B1 · Washington Union Station's outline 1 · Jamaica 1, 2 · San Francisco Ferry Building 1 ·
Montgomery Street Station B0.5 and Powell Street Station B1 (in the Salesforce Transit Center's
cells) · an unnamed Copley Place outline (way 840929005) B1, 0.

Outlines that no longer make a venue (fewer than 8 things inside once their stairs and lifts went):
MCO Terminal A, IAH Terminal A, DAL way 25661629, CVG Main Terminal, PHL Terminal D/E Ticketing,
Terminal A West Ticketing, Baggage Claim D/E, Baggage Claim A East and way 145467699, Jamaica, CLE
Main Terminal, DTW McNamara and Evans Terminals, MKE Main Terminal, and Copley's way 840929005.
The camera there picks a neighbouring outline or none (no floors; Apple's places alone). Outlines
still venues but now listing no floor: TPA Airside F, SAT Terminals A and B, MSY Concourse C, PHX
Gates D11–D18, OAK Terminal 2, JFK Terminal 7 and EWR Terminal B. CVG, OAK and SAT stay listed
venues with no indoor floors: their terminal outlines and gates stay (for the outline, Browse and
the gate directory).

Against the list of known bad floors: ABQ B1–1, OAK, SAT and North Station B2, and the outlines
above, are caught by the same rule. Kept, though listed: SEA B1, whose satellite train stations
("A Gates" to "S Gates") stand inside the terminals and are named; ORD B2 and LA Union B2 at venue
level, where the Blue Line's "O'Hare" and the Metro's "Union Station" are named, floored stations
(amenities on B2 to the app), outside every terminal and the station's outline. No outline lists
B2 at either, so the app offers B2 nowhere there: what the list asked for. BOS B1's "Underground Walkway to Satellite
Terminal" is an `indoor=level` outline, which the app doesn't draw.

Checked: no floor is kept only by gates with neither a name nor a ref. Section 8's DEN, MSP and IAH
venue-level floors are unchanged (MSP Terminal 2 loses 2 and IAH Terminal A its floors at outline
level). Not modelled: the app's merging of mall outlines that copy a station's (Fulton Center),
and Apple's places, which never add a floor button.

Still to do outside this repo: copy `indoor_prune.py` into `waypoint-site`'s `scripts/kova_indoor/`
and run it after both `indoor_enrich.py` passes in `build_indoor_plans.py`; until then a CDN cell the
refresh job rebuilds brings these floors back for the app's downloaded cells.

Verify on the phone: DTW McNamara, JFK Terminal 7, CLE: no floor buttons, and Apple's places
still listed. SEA: B1 is offered in the Main Terminal and the satellites. ORD Terminal 1: B1 and 3
are gone. SFO Boarding Area C: no 0.

| South Station | station | — | 9 | B3, B2, B1, 0, 1, 2, 3, 4 |
| North Station | station | — | 19 | B3, B2, B1, 0, 1 |
| Back Bay Station | station | — | 13 | B1, 0, 1, 2 |

## 12. Mall names without waiting for Apple (2026-11-24, branch `indoor/mall-names`)

Build 81 on a device: at Aventura Mall (z17.3) only Macy's was named for the first 12 s, because
every other name came from Apple's search; Hudson Yards showed a grey floor with Fendi and
Louis Vuitton. Sources looked at, and what each could give (nothing from Apple stored):

| Source | Licence | Store outlines | Store floors |
|---|---|---|---|
| OSM (refetched Hudson Yards, Altamonte, Gurnee Mills on 2026-11-24) | ODbL | Aventura: 257 unnamed rooms; Hudson Yards: none | Aventura: 75 named stores have no `level` |
| Overture places (`2026-10-21.0`, section 8's licence allow-list) | CDLA-P-2.0 / Apache-2.0 / CC0 | none (points) | none as a field; some addresses state one ("Upper Level", "2nd Floor") |
| Overture building parts | ODbL (all from OSM) | 3D massing only: 39 parts at Hudson Yards, 3 at Aventura, no shop units | none |
| OSM `indoor=area` | ODbL | none at Hudson Yards | — |
| The Shops at Hudson Yards' directory | Terms: "personal non-commercial purposes", all other rights reserved | — | has "Level N", but can't be used |
| Aventura Mall's directory | no terms published (`/terms-of-use` is a 404); no floors listed | — | — |

### What changed

- **`indoor_enrich.py` pass 4, store points** (malls and stations, not airports): Overture's shops
  and eateries (same licence, status, confidence and category rules as pass 3) become points, only
  on a floor something real states. One source is the **address**, read in the venue's own
  numbering. That numbering is settled by Overture–OSM twins or OSM's own `level:ref` inside the
  venue's circle. Where it isn't settled and the venue has a floor 0, the stated floor must pick
  one of the floors of the units under it. The place must also stand inside the venue's outline or
  a mapped unit, since a circle takes in the buildings next door. "Upper/Lower Level" picks
  between the venue's two lowest floors when the units stacked under the spot are on exactly those
  (Aventura: floor 1 over floor 0), and every higher floor mapped within 50 m (a shape's edge or a
  shop's point) is mapped at the spot as corridor or open area, or between a two-floor venue's two
  floors; never in a building whose `building:levels`, when tagged, isn't 2. Otherwise it says
  nothing, and an address that says both says nothing too. A unit number after the word ("Lower
  Level #2") is not a floor, and "Second Floor" reads like "2nd Floor". An address the units under
  it contradict leaves the place out; the unit rule doesn't overrule it. The other source is **the
  unit** the place stands in, when every other floor mapped within 50 m is mapped at that spot as
  corridor or open area. A venue mapped on one floor counts only if its outline says
  `building:levels=1`; Altamonte (2) and Gurnee Mills (3) don't, so a store over a ground-floor
  unit there could be upstairs and is left out. Everything else is left out, with no guessed
  floors. So is a store OSM already names within 40 m (any floor, any venue) or anywhere in the
  venue on the same floor: Overture's position would put a second label in the wrong spot. Added
  as nodes with a stable negative id, `level:source`, `name:source=overture`, `ref:overture`.
  Place reports call them "Overture store point". `enrich()` widens any run to every venue sharing
  a cell with it. It strips pass 3's names and pass 4's points once, runs passes 1–3 for every
  venue, then pass 4, and writes the points together. A place two venues find goes to the first by
  name; if their numberings floor it differently, it is left out. A subset run (the fetch's)
  therefore writes the same cells as a full run, and a second run changes nothing (both checked).
  One label per name and floor: a chain's second store on a floor is left to Apple. The committed
  cells are this code's output: two full runs over every mall and station (Overture
  `2026-10-21.0`) after the last change changed 0 cells.
- **Pass 3 fix**: Aventura's `shop=mall` outline carries `level=0;1;2`, and was counted as a unit,
  so every spot in the mall looked three floors deep and no unit was ever named. Mall outlines
  and buildings without `indoor` are no longer units: Aventura gains 5 named units (Zumiez,
  Valentino, Mia Jewels, Genuine Pizza, Apple Store), nowhere else. One name went: South
  Station's Auntie Anne's unit now holds a second Overture place (Chick-fil-A), so pass 3's
  one-place-per-unit rule leaves it unnamed.
- **`level:ref` and `building:levels`** are now kept in the cells (for the numbering and the
  one-storey check). Cells pick them up as they are refreshed; Hudson Yards, Altamonte Mall and
  Gurnee Mills were refreshed now. Hudson Yards' numbering is settled by The Shed's `level:ref`
  tags inside the venue's circle (2 and 8, on levels 2 and 8): levels match the signs. This is a
  neighbouring building's tagging, so it's thin evidence. The stores agree with it: OSM has
  Fendi, Louis Vuitton and Kenzo on 1 (Plaza Level, "Level 1" on the signs) and Mercado Little
  Spain on 0.
- **Guessed floors stay off the plan** (`IndoorPlanLayers.content`): an Apple place nothing
  floors (the main-floor fallback, `floorIsGuess`) is in the directory with no floor but no
  longer drawn on the main floor or tinting a unit there. At Hudson Yards these were most of
  floor 1 (Madewell, whose address says "2nd Floor", among them).
- **Names join by unit size** (`IndoorPlanLayers.Tier`): anchors from z15, stores in units of
  400 m² and up (or with no unit, as at Hudson Yards) from 15.9, shopfronts from 16.6, kiosks from
  17.2; restrooms 17, services 18. Only shops and eateries step by size: an airport's checkpoint,
  lounge or baggage hall in a small room still joins at 15.9.
- `-WaypointNoApplePlaces YES` (debug builds): no Apple search, to see what the bundle alone names.

### Before and after

Stores the plan names from the bundle alone (named shops, eateries and tenant rooms with a floor,
every floor), for the 10 largest bundled malls by published leasable area, and Hudson Yards:

| Mall | Before | After | Added from |
|---|---|---|---|
| King of Prussia | 74 | 74 | — |
| Mall of America | 252 | 252 | — |
| Aventura Mall | 8 | 23 | 5 units named, 9 points by unit, 1 by address |
| South Coast Plaza | 216 | 216 | — |
| Del Amo Fashion Center | 92 | 92 | — |
| Roosevelt Field | 218 | 218 | — |
| Tysons Corner Center | 210 | 210 | — |
| Ala Moana Center | 140 | 140 | — |
| Westfield Valley Fair | 272 | 273 | 1 by address |
| Gurnee Mills | 167 | 167 | — (one floor mapped, 3-storey outline) |
| Hudson Yards | 15 | 18 | 3 by address: Madewell 2, PIQ 2, Moschino 1 |

All venues: +32 stores. Others that gained: Boise Towne Square +3, Chandler Fashion Center,
Walden Galleria and Woodland Hills +2, Bellevue Square, Ross Park, Staten Island Mall and
Chicago Union Station +1. The other big malls already name most of their stores from OSM, and
Overture's extra stores there stand over stacked units or unmapped floors.

**What this does not fix.** Aventura still names only 23 of its ~300 stores before Apple
answers: its stores stand over a floor-0 unit and a floor-1 unit, and nothing licensable says
which. Overture has 356 shops and eateries there; 132 stand over units of two floors, 164 over
none. Ways to close it, none done here: map the stores' `level` in OSM (Aventura's 75 named but
unfloored stores are the quickest win); or, at run time, give an Apple place the floor of the
unit it stands in only when no unit of another floor holds the spot. That was tried and taken
back: it left Aventura's upper floor with two names after 15 s, as nearly every pin there
stands over two units. Apple's room and neighbour rules are unchanged, so an Apple place over
stacked units still takes the smallest unit's floor, and at Hudson Yards the nearest store's
within 25 m (H&M, mapped on 3 and 4 in OSM, can show on 2).

**Follow-up in the app (not changed here).** At run time `StatedFloor.floor` still reads an
Apple place's "Upper Level" as 2 and "Lower Level" as 1 in any venue, which the bundle's reading
no longer does. In a mall with three floors that is a guess. (Since #253 "Lower Level" goes by the floors' signs and by what
is below the ground; "Upper Level" is still 2.)

**Before copying these scripts into `waypoint-site`** (its `indoor/refresh-job` branch, not
changed here): its `build_indoor_plans.py` unpacks 3 values from `enrich_cells`, which returned 4
before this branch and 5 now, so a verbatim copy would make every venue's enrichment fail into its
warning. Call `enrich()` per batch instead (it widens to overlapping venues and writes points
together). Calling `enrich_cells` per venue is not safe for points: its points are 8-tuples (the
venue is last), and venues run one at a time can strip each other's. Its Overture cache
key (release and box) also needs a schema version: cached rows have no address column, so no
address-based points would appear until the release changes.

## 12. More mapping (2026-11-24, branch `indoor/more-mapping`)

OSM and Overture only (section 8's licence allow-list); nothing from Apple Maps was looked up or
stored. Airport-published terminal maps were not used: none of the ones checked earlier
(sections 9 and 11) publishes terms that allow bundling.

### Gate floors: two more rules

Pass 2 of `indoor_enrich.py` gains two fallbacks, used only when the strict vote (3 gates within
120 m) says nothing, and both read only OSM's own gate levels. Every rule was tested
leave-one-out against every OSM-floored gate in the 66 bundled airports:

| Rule | Right | Wrong | Used |
|---|---|---|---|
| 2 gates within 200 m, every OSM-floored gate there on one floor | 1,646 | 6 (99.6%) | yes, `level:inferred=gates` |
| A terminal outline (`aeroway=terminal` way) holding 3+ OSM-floored gates, with every OSM-floored gate in every outline over the gate on one floor | 740 | 3 (99.6%) | yes, `level:inferred=outline` |
| The named, floored shops/rooms within 60 m (3+, one floor) | 542 | 34 (94.1%) | no |
| Same, stricter (4+ within 40 m, no other floor within 200 m) | 97 | 4 (96.0%) | no |

The shops rule fails where gates sit a floor below the concourse shops (HOU, MSP, JFK), so it isn't
used. The wrong answers of the used rules are the known suspects (DEN C31, RSW D9, SNA, SFO).

Gates with a floor, all airports: 2,786 → 2,885 (of 4,401). Changed: IAH 26 → 63, PHL 43 → 55,
JFK 91 → 101, AUS 4 → 11, BWI 18 → 22, SFO 108 → 112, PDX 48 → 53, MCI 35 → 40, SMF 30 → 34,
BNA 40 → 43, ATL, BOS, LAS +2, ORD, SJU +1.

**Still zero**: LGA, MIA, FLL, MDW, PIT, MSY, CVG, OAK, SAT, STL, MKE, ONT. No gate there has an
OSM level, so no gate-based rule can start, and the shops rule isn't accurate enough. The fix is
upstream: tag a few gates' `level` in OSM and both rules fill the rest.

### CVG, OAK, SAT

Queried again: at OAK the only named things with a floor are the jet bridges ("Jetway"), at SAT
nothing, at CVG only unnamed rooms and corridors (pruned, section 9's rule). Overture places have no
floor. No licensable source gives these three floors with named places; they stay without floor
buttons.

### Aventura

Refetched from OSM: no upstream edits, the same 23 stores (5 units named, 10 points). Nothing new
is licensable; mapping the 75 named, unfloored stores' `level` in OSM remains the way.

### Stadiums, arenas, convention centres

Roofed stadium and convention-centre outlines (`building=stadium`, or `leisure=stadium` /
`amenity=conference_centre|exhibition_centre` with a `building` tag) are now venue outlines, drawn
like a mall (`IndoorMapParsing.isHall`, `fetch_indoor_venues.is_hall`; the fetch, the app's
Overpass query, the inventory, the prune and pass 4 all read it; `leisure` is kept in the cells).
An open-air `leisure=stadium` (a school's field) is not one, so the app's live query can't turn
one into a "mall" next to a real venue. Probed ~70 stadiums, arenas, convention centres and
remaining big malls. Added (`HALLS`, kind `other`, in `KnownVenue.bundled` and the `venues` seed):

| Venue | Shops + food | Floors |
|---|---|---|
| Capital One Arena | 5 | B3, B2, B1, 0, 1 |

Fetched and dropped: Fenway Park (5 stores on B1–5, but its outline is open-air, with no
`building`), Allegiant Stadium, Lumen Field, U.S. Bank Stadium, Ball Arena and Climate Pledge
Arena (no named place on a floor after the bundle's filter: the probe's counts were seat sections
and suites). Left out: Madison Square Garden, Barclays Center and TD Garden, built over Penn
Station, Atlantic Terminal and North Station. Nothing on floors at SoFi, AT&T, MetLife, Lincoln
Financial, Hard Rock, Superdome, Lucas Oil, NRG, State Farm, Citi Field, Dodger Stadium, T-Mobile
Park. Convention centres: the ones with floored places (Moscone, Seattle, San Diego) have
`building=yes` outlines only. No remaining mall passed section 10's bar. Venues 164 → 165.

**On the next refetch**, existing venues next to a roofed stadium or convention centre gain it as
an outline (the query asks for them everywhere). Diff the existing venues' counts then; none of
the cells refetched here changed another venue's places.

## 13. Rhode Island and Massachusetts (2026-11-25, branch `data/ri-ma`)

Every candidate was probed in Geofabrik's 2026-11-24 RI and MA extracts (Overpass was down)
for elements with a `level`, named places on floors and their outlines. Only venues with real
floors qualify (section 11), so none of these was added:

| Candidate | Elements with `level` | Named places on floors | Verdict |
|---|---|---|---|
| Providence Station | 0 | 0 | No indoor data |
| T.F. Green / PVD | 0 | 0 (21 shops with no floor) | No indoor data |
| RI Convention Center | 2 | 1 | Too little |
| Amica Mutual Pavilion | 0 | 0 | No indoor data |
| Copley Place | 192 | 14 (0: 11, 1: 1, B1: 2) | Already inside Prudential Center's box and circle (410 m), so its cells are bundled and shown there; a separate circle would split the venue |
| Natick Mall | 1 | 1 (35 shops with no floor) | Too little |
| Burlington Mall | 8 | 8, all on `0` of a 2-storey outline | One floor only, under the 20-store bar |
| Square One Mall | 0 | 0 | No indoor data |
| Northshore Mall | 0 | 0 | No indoor data |
| Worcester (ORH) | 0 | 0 | No indoor data |
| Gillette Stadium | 0 | 0 | No stadium outline with floors |

The listed venues were refreshed (`--refresh`, enrich, prune; `indoor_inventory --check`: 165
venues, 0 problems). Changes: Providence Place and North Station gained an outline (1 → 2);
South Station food 7 → 8 (1 unit named from Overture), rooms 17 → 16; BOS rooms 52 → 51; Back Bay
rooms 24 → 23. Prune dropped B1 at BOS, B1 and 3 at South Station, B2 at North Station and B1/0 on
one Prudential outline (no named place). BOS (and, outside RI/MA, SFO, Mall of America and King of Prussia) were listed in the app
but missing from `public.venues`; they are now in `schema.sql`.

## 14. Venues and floors everywhere (2026-12-24, #144)

**Before:** 170 venues, all in the US but none of the big foreign airports or stations; one arena; 39
of ~122,000 mapped elements carried a floor sign (`level:ref`); Moynihan Train Hall and Brookfield
Place listed with places but no outline, so no plan drew; stations and malls in an older pastel look;
and the floor button said "0, 1, 2" where the directory said "Level 1, 2, 3" for the same floors.

**Bar:** an outline that can be a venue with at least 8 things on floors inside it, 20 or so of them
named. Probed on Overpass: the large airports, stations and malls of Europe, Canada and Asia-Pacific,
and ~95 stadiums, arenas and convention centres.

**Floor signs.** `Scripts/indoor_signs.py` copied `level:ref` onto 1,960 elements (repeats across cells
counted) in 68 existing cells: Staten Island Mall's 1F/2F, SLC's and MCI's gate floors, Denver
Union Station's and more. New cells come with
theirs (Metrotown's LL/P1/GL/UL, Berlin's U1/E0/E1).

**Counting.** OpenStreetMap's floor 0 reads 1 in the US, Canada, Japan, Korea and Singapore and stays 0
elsewhere. Seven US airports and Haneda are mapped by the numbers on their signs though they have a
floor 0, and aren't counted up (`VenueFloorSigns.numberedAsSigned`): baggage claim is on 5 and tickets
on 6 at DEN; gates are on 2 at IAD, LAS, DCA, PDX, MSP and SDF; HND's rooms are named "Arrival Area
(2nd Floor)" on 2 and "Departure Area (Check-In 3rd Floor)" on 3. SAN, HNL, SJC, SMF, SNA, TUS and BHM
have gates on 1 and claims on 0, so counting up is right. IND was left out: its data doesn't settle it.

**Airports** (20: ZRH, SIN, FRA, MUC, CPH, AMS, CDG, ORY, LHR, LGW, VIE, BER, DUS, HAM, BCN, MAD, YVR,
HND, HKG, SYD). In the simulator Mapbox drew its own plan at all but Copenhagen, where ours draws
(at Frankfurt, ours fills in where Mapbox has none). The others gain Browse, our directory and its
floors.

**Stations, malls and halls** (35), with the floors the button shows and the places on the plan it
opens on, from OpenStreetMap alone (`WorldVenuePlanTests` prints these):

| Venue | Floors | Places |
|---|---|---|
| Westfield Forum des Halles | B4, B3, B2, B1, 0 | 88 |
| Westfield Les 4 Temps | B2, B1, 0, 1, 2, 3, 4 | 168 |
| Metropolis at Metrotown | LL, P1, GL, UL, OG | 324 |
| CF Pacific Centre | B1, 1 | 18 |
| The Trafford Centre | 0, 1, 3 | 102 |
| Bullring | 0, 1, 2 | 76 |
| Union Station | B2, B1, B0.5, 1, 2 | 64 |
| King's Cross St Pancras | 0, 1 | 76 |
| London Paddington | B2, B1, 0 | 35 |
| London Waterloo | 0, 0.5, 1, 1.5, 2 | 49 |
| London Liverpool Street | B2, B1, 0 | 30 |
| London Bridge | 0, 1 | 33 |
| London Victoria | 0, 1 | 25 |
| Gare du Nord | B1, 0, 1 | 11 |
| Gare de l'Est | B1, 0, 1 | 65 |
| Gare de Lyon | B1, 0, 1, 2 | 67 |
| Gare Montparnasse | B1.5, B1, 0, 1, 2, 3 | 125 |
| Gare Saint-Lazare | B3, B1, 0, 1 | 106 |
| Berlin Hauptbahnhof | B1, 0, 1 | 82 |
| Hamburg Hauptbahnhof | B1, 0, 1 | 87 |
| München Hauptbahnhof | B1, 0 | 10 |
| Frankfurt Hauptbahnhof | B1, 0 | 34 |
| Leipzig Hauptbahnhof | B1, 0, 1, 2 | 135 |
| Köln Hauptbahnhof | 0, 1 | 12 |
| Zürich Hauptbahnhof | B2, B1, 0, 1, 2, 3 | 87 |
| Bern Railway Station | B1, 0, 1 | 26 |
| Basel SBB | 0, 1, 2, 3, 4 | 30 |
| Wien Hauptbahnhof | UG2, B1, 0, 1 | 99 |
| Roma Termini | B1, 0, 1 | 24 |
| Amsterdam Centraal | B1, 0, 1 | 58 |
| Utrecht Centraal | 1 | 41 |
| Stockholm Central | B1, 0, 1, 2 | 41 |
| The O2 | 0, 1 | 112 |
| Little Caesars Arena | 1, 2 | 27 |
| Walter E. Washington Convention Center | B2, B1, 1, 3, 4 | 96 |

**Not added:** Milano Centrale (no outline to draw in); every other stadium and arena probed. Yankee
Stadium, Citi Field, MetLife, Barclays Center and Madison Square Garden have nothing on floors, and
Chase Center, Arthur Ashe, Wembley, Fenway and Tokyo Dome have too little or have it outside the
building. The Port Authority Bus Terminal has no floor of the building itself mapped: its plan is
still the subway station's under it. Penn Station's plan is one floor (B1).

**Publishing:** the app bundles only the New York and Orlando cells, so the new cells reach phones when
`supabase/imports/publish_indoor.py` is run. Until then the app asks Overpass for them. The `venues`
table has no rows for them; the bundled list is enough.

### Venues added for #158 (2026-12-25)

156 venues from OpenStreetMap: 53 airports, 87 malls, 16 stations. `WorldVenuePlanTests` opens every one
and prints the figures below. Left out: Miracle Mile Shops (nothing on floors inside its outline).

**Airports**, gates / places in Browse (`WorldVenuePlanTests`): YYZ 101/115, YUL 62/96, YOW 34/71, MEX 66/102, CUN 61/97, LIM 59/74, GIG 104/143, SDU 25/82, DXB 61/103, AUH 62/80, KWI 31/63, MCT 31/69, BOM 0/13, BLR 25/63, KUL 52/125, CGK 66/138, PVG 111/132, CAN 128/173, CTS 25/57, BNE 46/130, PER 74/118, ADL 49/100, CHC 27/78, WLG 33/77, CPT 10/57, DUR 18/79, CMN 20/60, NCE 30/124, LYS 36/85, TLS 35/84, MRS 39/63, MAN 78/124, BHX 50/120, EDI 28/98, GLA 43/78, BRS 42/76, LCY 15/41, ALC 84/134, AGP 32/67, BGY 25/75, BLQ 24/64, CTA 21/74, OTP 35/105, BEG 31/67, ZAG 14/48, SOF 17/75, KRK 22/63, GDN 20/78, TLL 19/38, BTS 13/44, RNO 23/47, ANC 31/37, OMA 21/39. Browse has all of them
whether or not Mapbox draws a plan. Mumbai's 0 gates in Browse are because OpenStreetMap has its gates
without numbers. KUL covers Terminal 1, not Terminal 2.

**Compared with Apple Maps on a Mac** (read through its floor button on 2026-12-25). Of the 53 airports, Apple
showed a floor button over the main terminal at 7: Toronto (opens L1), Montréal (1F), Dubai (L1), Mumbai (L3),
Bengaluru (L0), Nice (1) and Lyon (1).

| Mall | Apple's floors | Apple opens | Kova opens |
|---|---|---|---|
| Yorkdale | LL, GL, UL, D3 | GL | GL (GL, UL, D3 mapped) |
| The Dubai Mall | LG, L, GF, 1F, 2F, 3F, 4F | GF | GF |
| Siam Paragon | BF, GF, MF, 1F, 2F, 3F, 4F, 4AF, 5F | GF | GF |
| Westfield Centro | EG, 1 OG | EG | EG |
| Riem Arcaden | UG, EG, 1 OG | EG | EG |
| Brent Cross | LM, UM, L3 | LM | LM |
| Menlo Park Mall | FL, SL | FL | FL |
| Rideau Centre | Levels 1 to 4 | L1 | 1 |
| CF Richmond Centre, Meadows, Cumberland, Tysons Galleria | from Level 1 | L1 | 1 |
| Chinook Centre, CF Polo Park | Basement, 1, 2 | L1 | 1 |
| VivoCity | B2 to Level 3 | L1 | 1 |
| Harbour City | G to 4, 6/R | G | G |
| Donau Zentrum, Vélizy 2, Euralille, Arkadia, Wroclavia, Höfe am Brühl | from 0 | 0 | 0 |
| Jewel Changi | B3 to Level 5 | L2 | 1 |
| Westfield Parramatta | Levels 1 to 6 | 2 | 1 |
| Westfield Chermside | Basement to Level 4 | 1 | 0 |

The last three still differ. No rule was found that gives them without breaking the others. Apple showed no
floor button at 58 of the other malls (Mall at Millenia, Kahala, Pearlridge, SouthPark, Mall of the Emirates, Kamppi,
Mall of Berlin, Liverpool ONE and others) or at any of the 16 stations; Kova has their floors.

| Mall | Floors | Opens | Places on the plan |
|---|---|---|---|
| The Mall at Millenia | 1, 2 | 1 | 68 |
| Kahala Mall | B1, 1, 2 | 1 | 73 |
| Pearlridge Center | 1, 2, 3 | 1 | 64 |
| Meadows Mall | 1, 2 | 1 | 56 |
| SouthPark Mall | 1, 2 | 2 | 52 |
| Yorktown Center | 1, 2, 3 | 1 | 50 |
| Fairlane Town Center | 1, 2, 3 | 1 | 44 |
| Pacific Place | 1, 2, 3, 4, 5 | 1 | 12 |
| Palisades Center | 1, 2, 3, 4 | 3 | 22 |
| Menlo Park Mall | FL, SL | FL | 15 |
| Cumberland Mall | 1, 2 | 1 | 21 |
| Tysons Galleria | 1, 2, 3 | 1 | 13 |
| Yorkdale Shopping Centre | GL, UL, D3 | GL | 41 |
| Rideau Centre | 1, 2, 3, 4 | 1 | 189 |
| CF Richmond Centre | 1, 2 | 1 | 168 |
| Chinook Centre | B1, 1, 2 | 1 | 252 |
| Centre Eaton de Montréal | B2, B1, 1, 2 | B1 | 129 |
| CF Polo Park | B1, 1, 2 | 1 | 34 |
| The Amazing Brentwood | B1, 1, 2, 3, 4 | 1 | 47 |
| The Dubai Mall | LG, GF, 1F, 2F | GF | 50 |
| Mall of the Emirates | 0, 1, 2 | 0 | 50 |
| Siam Paragon | BF, GF, MF, 1F, 3F, 5F | GF | 123 |
| Terminal 21 | B1, 0, 1, 2, 4, 5, 6, 7 | 5 | 32 |
| Funan | B2, B1, 1, 2, 3, 4, 5 | B1 | 122 |
| Raffles City | B1, 1, 2, 3, 4 | B1 | 39 |
| Jewel Changi Airport | B2, B1, 1, 2, 3, 4, 5 | 1 | 177 |
| VivoCity | B2, B1, 1, 2, 3, 4 | 1 | 103 |
| The Shoppes at Marina Bay Sands | B2, B1, 1 | 1 | 15 |
| Harbour City | B1, G, 3, 4, 31 | G | 27 |
| Melbourne Central | B1, 0, 1, 2, 3, 4 | B1 | 163 |
| Emporium Melbourne | B1, 0, 1, 2, 4 | 0 | 22 |
| QV Melbourne | UG, 0, 1, 2, 3, 4 | 0 | 53 |
| Chadstone Shopping Centre | B1, 0, 1, 2 | 0 | 43 |
| Westfield Chermside | 0, 1, 2 | 0 | 62 |
| Westfield Parramatta | 1, 2, 3, 4, 5 | 1 | 114 |
| Parque Arauco | B2, B1, 1, 2, 3, 4, 5 | 1 | 51 |
| Costanera Center | B2, B1, 0, 1, 2, 3, 4, 5 | 0 | 14 |
| Westfield Hamburg-Überseequartier | B1, 0, 1, 2, 3, 13 | 0 | 138 |
| Europa Passage | B1, 0, 1, 2, 3 | 0 | 104 |
| Mall of Berlin | B1, 0, 1, 2 | 0 | 160 |
| Alexa | B1, 0, 1, 2, 3 | 0 | 79 |
| MyZeil | B1, 0, 1, 2, 3, 4, 5 | 0 | 80 |
| Höfe am Brühl | B1, 0, 1 | 0 | 86 |
| Westfield Centro | EG, 1 OG | EG | 88 |
| Riem Arcaden | B2, UG, EG, 1 OG, 2, 3 | EG | 136 |
| pep Neuperlach | B1, 0, 1, 2 | 0 | 133 |
| Olympia-Einkaufszentrum | B1, 0, 1 | B1 | 81 |
| Westfield Donau Zentrum | 0, 1, 2, 5 | 0 | 115 |
| Westfield Shopping City Süd | 0, 1, 2 | 0 | 162 |
| Glatt | B1, 0, 1, 2, 3 | 0 | 107 |
| Sihlcity | B1, 0, 1, 2, 3, 4 | 0 | 79 |
| Hoog Catharijne | 0, 1 | 0 | 14 |
| Créteil Soleil | 1, 2, 3 | 1 | 90 |
| Westfield Vélizy 2 | 0, 1, 2 | 0 | 88 |
| Euralille | B1, 0, 1, 2 | 0 | 52 |
| Centro Vasco da Gama | B3, B2, B1, 0, 1, 2 | 0 | 166 |
| MAR Shopping Matosinhos | B1, 0, 1 | 0 | 183 |
| Diagonal Mar | 1, 2, 3 | 2 | 137 |
| La Vaguada | B1, 0, 1, 2 | 0 | 68 |
| Westfield Arkadia | B1, 0, 1, 2 | 0 | 124 |
| Manufaktura | 0, 1 | 0 | 137 |
| Posnania | B1, 0, 1 | 0 | 93 |
| Westfield Wroclavia | B2, B1, 0, 1, 2, 3 | 0 | 161 |
| Magnolia Park | 0, 1 | 0 | 184 |
| Westend | B1, 0, 1 | 0 | 89 |
| Arena Mall | B1, 0, 1, 2 | 0 | 78 |
| Eurovea | B1, 0, 1 | 0 | 27 |
| Mall of Tripla | 1, 2, 3, 4, 4.5, 5, 5.5 | 1 | 102 |
| Kamppi | B2, B1, 1, 2, 3, 4, 5, 6, 7 | 1 | 114 |
| Itis | B2, B1, 1, 2, 3, 4, 5 | 2 | 150 |
| Sello | B1, 1, 2, 3, 4 | 2 | 105 |
| Iso Omena | B3, B2, B1, 1, 1.5, 2, 3, 4 | 2 | 198 |
| REDI | B3, B1, 1, 2, 3, 4, 5, 24 | 3 | 82 |
| Viru Keskus | B1, 1, 2, 3, 4 | 1 | 98 |
| T1 Mall of Tallinn | P, 0, 1, 2A, 3, 4, 5, 6 | 0 | 108 |
| Akropole Rīga | 0, 1, 2 | 0 | 167 |
| Nordstan | B1, 0, 1, 2 | 0 | 116 |
| Field's | 0, 1, 2 | 0 | 37 |
| Manchester Arndale | 0, 1, 2 | 0 | 123 |
| Metrocentre | 0, 1 | 0 | 153 |
| Liverpool ONE | 0, 1, 2 | 0 | 90 |
| Cabot Circus | Ground, 1, 2 | Ground | 90 |
| St David's | 0, 1, 2 | 0 | 87 |
| Buchanan Galleries | 0, 1, 2, 3 | 0 | 76 |
| Westgate Oxford | G, UG, 2 | G | 106 |
| Brent Cross | LM, UM, L3 | LM | 47 |
| Dundrum Town Centre | B2, B1, 0, 1, 2, 3, 4 | 0 | 44 |

| Station | Floors | Opens | Places on the plan |
|---|---|---|---|
| Düsseldorf Hauptbahnhof | 0 | 0 | 14 |
| Mannheim Hauptbahnhof | B1, 0, 1, 2 | B1 | 44 |
| Karlsruhe Hauptbahnhof | B1, 0, 1 | 0 | 22 |
| Erfurt Hauptbahnhof | 0, 1 | 0 | 37 |
| Genève-Cornavin | 0, 1 | 0 | 9 |
| London Euston | 0, 1 | 0 | 26 |
| Manchester Piccadilly | 1, 2 | 1 | 19 |
| Linz Hauptbahnhof | B2, B1, 0 | B1 | 20 |
| Innsbruck Hauptbahnhof | B1, 0 | B1 | 12 |
| Göteborg Centralstation | B1, 0 | 0 | 20 |
| Gare de Rennes | B1, 0, 2, 3 | 2 | 19 |
| Gare de Nantes | 0, 1, 2 | 0 | 12 |
| Gare de Montpellier Saint-Roch | 0, 1 | 1 | 27 |
| Gare de Toulouse-Matabiau | 0, 1 | 0 | 16 |
| Liège-Guillemins | 0, 1, 2 | 1 | 28 |
| Bruxelles-Nord | 1, 2 | 1 | 13 |
