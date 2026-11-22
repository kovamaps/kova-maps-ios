# Indoor maps: how iOS does it, for porting

A porting spec for Android and web. It describes what the iOS (Mapbox) app does today, file by
file, with the numbers that matter. Where something is a guess or untested, it says so.

## 1. Two renderers, one set of controls

| What | Where it applies | Data | iOS code |
|---|---|---|---|
| Mapbox airport floor plans | Airports in Mapbox's indoor tileset (JFK, LGA, EWR, MCO, ATL, LAX, ORD, DFW, MIA, TPA, LHR seen so far; no FLL, BOS, SFO) | Vector tileset `mapbox://mapbox.indoor-v3` | `Models/MapboxIndoor.swift`, `Views/Map/MapboxIndoorLayers.swift` |
| Our own floor plan | Stations, malls, anything not an airport | OpenStreetMap indoor tagging, as "cell" JSON | `Services/IndoorMapService.swift`, `Models/IndoorMap.swift`, `ViewModels/IndoorViewModel.swift`, `Views/Map/IndoorMapLayers.swift` |

Rule that picks between them (`IndoorViewModel.drawsOwnFloorPlan`): our own plan draws only when
a venue is showing and the listed venue under the camera is not an airport. Airports always use
Mapbox's plan. Both feed the same floor button, Browse button and directory.

## 2. Venue directory (`KnownVenue`, `VenueDirectory`)

A venue is `name`, `shortName` (button text, "JFK"), `center`, `radius` in metres, and `kind`
(`airport`, `station`, `mall`, `other`).

- Bundled list: `KnownVenue.bundled` (26 venues: New York, MCO, and ATL, LAX, ORD, MIA, DFW,
  SFO and BOS; SFO and BOS carry `hasMapboxPlan: false`, so our plan may draw there). On
  2026-11-22 the simulator showed Mapbox *does* now have SFO's and BOS's plans (section 1's
  list is out of date), so a runtime rule now decides: when a building Mapbox is drawing a
  floor of (one of `visibleFloorIDs`) has its centre inside our selected outline or within 60 m
  of its wall (`IndoorViewModel.mapboxDrawsPlan`; Mapbox structures named "parking" don't count,
a report taken more than 1 km from the camera's centre counts as none, a Mapbox reply that
arrives after a later read started is dropped, and the decision is redone when Mapbox's chosen
floor changes), ours does not draw; it draws only where Mapbox has
  nothing for that building. An empty report (Mapbox has no building in the loaded tiles, or its
  tiles failed) lets ours draw; before the first report since the camera came close, ours waits at any airport, so neither
  JFK nor SFO flashes our plan while Mapbox's loads. (`usesMapboxPlan` no longer decides
  drawing.) The floor button follows the plan that's drawn: ours when ours draws, else Mapbox's.
- A table row can't shrink a bundled airport: when the row's centre is within 500 m of the
  bundled one, the bundled centre and the larger radius are kept (`VenueDirectory.merged`). Airport radii reach
  every terminal outline and gate in the bundled cells (`BundledAirportCoverageTests`).
- Live list: Supabase table `venues`, read with the public anon key, signed out:
  `GET {SUPABASE_URL}/rest/v1/venues?select=short_name,name,latitude,longitude,radius_m,kind&enabled=eq.true`
  with headers `apikey` and `Authorization: Bearer <anon key>`.
- Merge: remote rows replace bundled ones with the same `short_name`; other bundled rows stay.
- Timing: the last downloaded copy is used at launch, then the table is fetched once per launch
  and cached to disk (`venues.json`).
- Lookup: `KnownVenue.at(coordinate)` returns the venue whose centre is within its radius,
  preferring the smallest radius when several match.
- The listed venue only counts while the camera is within 1,400 m (`maxCameraDistance`).

## 3. Airport detection without a list

Mapbox names its buildings with the airport code first ("MCO Terminal C", "ATL Concourse D").
`KnownVenue.airport(fromStructureName:center:)` takes the first word; if it is exactly three
uppercase letters it becomes a venue named "`XXX` Airport", short name `XXX`, radius 2,500 m,
kind `airport`. This is used only when the directory has no entry at the camera centre, so any
airport Mapbox maps inside gets a floor button, Browse and a directory.

## 4. Mapbox airport plans

Source layers used from `mapbox.indoor-v3`:

- `indoor_structure`: building outline, drawn under every floor.
- `indoor_floorplan`: rooms and concourses. Filtered by `floor_id`. Styled by `class`
  (corridor, post_security, pre_security, travel, inaccessible, parking, vacant, security,
  retail, restaurants, services, venue_services, ticketing) and `shape_type` (area, carousel,
  gate, others).
- `indoor_label`: named places. Has `name`, `class`, `type`, `shape_type`, `floor_id`. Shown
  when `shape_type` is poi, occupant, room or carousel, the class is not a corridor/vacant
  kind, and the name is not empty. Lifts, stairs and escalators keep a dot but no name.
- `indoor_floor_metadata`: one feature per floor: `id`, `name` ("1"), `description`
  ("Gates Level"), `structure_ids`, `z_index`, `is_default`, `connected_floor_ids`,
  `conflicted_floor_ids`. The three list fields are `;`-separated strings.
- `indoor_structure_metadata`: one per building: `id`, `name`, `center_lat`, `center_lon`.

How it is read: on every map idle, at zoom 14 or closer, query the loaded source features of
the two metadata layers and de-duplicate by `id`. Below zoom 14, report nothing (no tiles).

Which floors draw (`MapboxIndoor.visibleFloorIDs`):

1. No floor chosen: every floor with `is_default`.
2. A floor chosen: that floor, plus its `connected_floor_ids`, plus the default floors of any
   building those do not cover and that are not in their `conflicted_floor_ids`.

Which building the floor button is for: the structure whose centre is nearest the camera centre
within 700 m, ignoring structures with "parking" in the name unless nothing else is near.
The chosen floor is remembered per building, so panning to the next terminal and back keeps it.

Floor button value: the floor's `name` if it parses as a number, otherwise its `z_index`.

Tapping an indoor label opens the normal place card using the label's own coordinate and name.

## 5. Our own plan: cells

The world is cut into cells of 0.006 degrees (about 660 m):
`row = floor(latitude / 0.006)`, `column = floor(longitude / 0.006)`.

Where a cell comes from, in order:

1. Memory.
2. Disk cache, if younger than 14 days.
3. Bundled in the app: `Resources/IndoorVenues/indoor_<row>_<column>.json`.
4. CDN: `https://kovamaps.com/indoor/indoor_<row>_<column>.json` (10 s timeout). Built nightly
   by the `indoor-plans.yml` job in the `waypoint-site` repo for every venue in the table.
5. Public Overpass servers, as a last resort (they time out under load).

The centre cell may hit the network; its eight neighbours load from memory, disk or bundle only.
A failed load is not cached, and is retried up to 3 times with a growing pause.

### Cell JSON format

A cell file is a raw Overpass API response (`out body geom`: `tags` alone drops relation members, so multipolygon terminals had no outline):

```json
{ "elements": [
  { "type": "way", "id": 123, "tags": { "indoor": "room", "level": "1", "name": "Hudson News" },
    "geometry": [ { "lat": 40.75, "lon": -73.97 }, ... ] },
  { "type": "node", "id": 456, "lat": 40.75, "lon": -73.97,
    "tags": { "amenity": "cafe", "level": "0", "name": "Starbucks" } },
  { "type": "relation", "id": 789, "tags": { "aeroway": "terminal", "name": "Terminal 4" },
    "members": [ { "role": "outer", "geometry": [ ... ] } ] }
] }
```

The Overpass query, over the cell's box widened by 0.002 degrees on each side:

```
way[indoor]; nwr[level][shop]; nwr[level][amenity]; nwr[repeat_on][shop]; nwr[repeat_on][amenity];
way[highway=steps][level]; node[highway=elevator][level]; nwr[aeroway=gate];
way|rel[aeroway=terminal]; way|rel[building=train_station]; way|rel[building=transportation];
nwr[amenity~"^(parking|car_rental|taxi|bus_station)$"]; nwr[aeroway=passenger_pickup];
nwr[railway=station]; nwr[public_transport=station]
```

The query text lives in three places that must stay in step: `IndoorMapService.overpassQuery`,
`query()` in the script (`BundledAirportCoverageTests` checks these two against each other), and
the nightly `indoor-plans.yml` job in the `waypoint-site` repo, which builds the CDN cells and
**still runs the old query** (no landside, `repeat_on` or lift clauses) until it is updated there.
The app asks Overpass for the last two lines (landside) only when the camera is at an airport,
so a downtown cell doesn't download every parking lot it will never show. "At an airport" is
decided when the cell starts loading: an unlisted airport recognised later from Mapbox's tiles
keeps the cells it already loaded without landside (and its CDN cells lack it anyway), so it
has no ground labels at first. When the camera then counts as at an airport, a cell already
loaded without landside (indoor-only, or a CDN copy from the old query with no landside
features) is fetched again from Overpass with it, keeping the indoor plan on screen meanwhile;
after two failed attempts the cell is left as it is for the session. The upgrade is merged with the
copy on hand at the JSON level (`IndoorMapService.mergeElements`: Overpass's elements win by
type and id, elements only the old copy had are kept), and that merged cell is both what's drawn
and what's saved as the cell's `_L` copy, in one write. On the next launch a fresh `_L` copy is
used on its own (it is complete); otherwise a fresh plain copy, otherwise the bundle's. Completeness is by
provenance only: a stray parking deck in an indoor-only answer doesn't count. Answers with a
`remark` are rejected from the CDN, from disk and in the bundle script; a cell whose OSM-API
relation fetch failed is bundled without the `landside` flag. Recognising an airport from Mapbox's tiles (`airportHint`) starts
this at once, without waiting for the camera to move. Stored cells (memory, disk, bundle) are
applied before any network wait.

Landside completeness: a cell answers the airport query when it was built or saved from it,
even if it holds no garage or station. Bundled cells built by the script carry a top-level
`"landside": true`; cells the app saves from a landside Overpass query are stored as
`IndoorMaps/<row>_<col>_L.json` (preferred over the plain copy); CDN cells count when they carry
the key. Only incomplete cells at an airport are upgraded. A CDN copy is shown at once and
upgraded on the next attempt; stored cells (the camera's and its eight neighbours) are applied
before any network wait. An Overpass answer with a `remark` (timed out, partial) is discarded.

Cache: the disk cache of cells (`Caches/IndoorMaps`) is cleared once per build number, so an
update that rebuilds an airport's cells isn't hidden by a two-week-old copy fetched with the old
query.

`Scripts/imdf_to_indoor.py` converts Apple IMDF archives into this same format, and
`Scripts/fetch_indoor_venues.py` builds the bundled cells. For airports the script makes one
Overpass request over the whole terminal area and cuts it into cells locally (a cell keeps every
element whose bounds touch the cell widened by 0.002 degrees). Bundled cells keep only the tags
the app reads (`KEEP_TAGS`), drop clutter amenities (waste baskets, benches, clocks…) and unnamed
surface lots, and round coordinates to 6 decimals. The app reads both the trimmed and the raw
form, so a CDN cell may be either.

### Turning elements into features (`IndoorMapParsing`)

- `footprint`: closed way or relation tagged `aeroway=terminal`, `building=train_station` or
  `building=transportation`, with no `indoor` tag. Relation outer ways are stitched into rings.
- `gate`: `aeroway=gate`. Its label is the sign's text: `name` without a leading "Gate "
  ("Gate B22" → "B22"), or `ref` when the name is longer than 8 characters or missing; a bare
  number keeps the word ("Gate 7"). A gate with no floor keeps no floor, and its tag shows on
  every floor of our own plan rather than on none.
- `stairs`: `highway=steps` or `elevator` ways. A `highway=elevator` node with a floor is an
  `amenity` with subtype `elevator`.
- `shop`: closed way with `shop`. `amenity`: closed way with `amenity` and a `level`,
  `repeat_on` or `indoor` tag. Points need a floor (`level` or `repeat_on`) except gates.
- Clutter amenities (`IndoorMapParsing.noiseAmenities`: waste baskets, recycling, benches,
  clocks, vending machines, parking entrances…) are dropped.
- `landside`: outside a terminal. `amenity=parking` (subtype `parking_garage` when
  `parking=multi-storey`, else `parking`), `amenity=car_rental`, `amenity=taxi`,
  `aeroway=passenger_pickup` (`pickup`), `amenity=bus_station`, `railway=station` /
  `public_transport=station` (`rail_station`, or `bus_station` for `station=bus`). A curb
  mapped as a line counts. `access=private|no|permit` is dropped.
- The same places with a floor (`level`/`repeat_on`), other than car parks, are inside: SRQ's
  rental desks, DFW's Skylink stops, the Blue Line under O'Hare. They become an `amenity` on
  that floor with the landside subtype, so they sit on the plan and in the directory, not
  among the ground places.
- A closed way that is both a station building and `railway=station` gives an outline
  (`footprint`) and a ground place (id negated).
- Relations: any multipolygon whose tags make a drawable kind (terminal, station, garage,
  room, shop, amenity) becomes one feature per stitched outer ring; inner rings are not cut out.
- Names: a station named only by a number reads "Station 2"; unnamed toilets ("Restroom") and
  lift nodes ("Elevator") get a generic name so they reach the directory. Lifts don't count
  towards a venue's 8 features or its default floor.
- Floors on every feature are `level` plus `repeat_on`.
- `indoor=room|corridor|area` (closed), `indoor=wall`, `indoor=yes` treated as a room.
- Levels: the `level` tag is free text. "1", "-1", "0;1", "1-3" and "0.5" are all valid; a
  range expands to every whole floor in it. Ground floor is 0.

### Choosing the venue (`IndoorViewModel.selectVenue`)

Among footprints with at least 4 points and at least 8 features inside them, take the one
containing the camera centre, else the nearest within `min(600, max(220, cameraDistance * 0.45))`
metres; ties go to the smaller building. Only features inside that footprint are used.
Default floor: the level with the most content, areas counting double; ties go to the floor
nearest ground.

### Airport places

Directory categories, in order: Gates, Food & Drink, Shops, Lounges, Rides & Attractions,
Check-in, Security, Baggage Claim, Restrooms, Information, Trains & Transit, Taxis, Pick-up &
Rental Cars, Parking, Services, Other. Tags first (`amenity=lounge`, `room=security_check`,
`room=check-in_counter`, `room=toilets`). Security, baggage claim, check-in and lounges are
rarely tagged, so **at airports only** they are also read from names
(`IndoorPOI.airportService(named:)`: "TSA Checkpoint", "Baggage Claim 5", "Delta Sky Club"), and
a food place named as a lounge ("Air France Lounge", tagged `restaurant` at JFK) is a lounge.
Apple's Parking / CarRental / Taxi categories become Parking and Taxis… only at airports; on a
street or in a mall they stay a Services dot. A mapped OSM twin's specific category (lounge,
security…) outranks Apple's. Named indoor rooms and areas with a floor become places when they
fall in one of these categories.

Gates: a gate mapped with no floor shows on every floor of our own plan as an outlined tag
(dashed yellow border, no fill) so it doesn't claim the floor; gates with a floor are solid.
A point standing on a terminal's outline (within 1.5 m; BOS's A13–A22 sit exactly on the wall)
counts as inside it.

Ground places (`IndoorViewModel.groundPlaces`): every `landside` feature in the loaded cells
with a name (unnamed taxi ranks, pick-up points and rental counters are called "Taxi",
"Pick-up", "Rental Cars"; unnamed lots are skipped), one per name within 150 m, labelled at the
point, on the middle of a curb line, or inside the outline. One per name *and kind* within 150 m
(SFO's "Garage A" car park and AirTrain stop both stay). Unnamed garages are "Parking Garage" only within 250 m of a terminal outline
(further out they are as likely a hotel's, and are skipped). The directory keeps one row per
name and kind.
Train and bus stations with a floor tag are placed by geometry: outside every terminal outline
they are ground places too (O'Hare's Blue Line, `level=-2`); inside one they stay on that
terminal's plan. Stations count whatever they are drawn as (BOS's "Airport Station" is an
`indoor=yes` room), and "inside a terminal" means an `aeroway=terminal` outline, not a station or
transport hall. The directory at an airport also lists every gate in the loaded cells, not just
the selected terminal's, so "Browse JFK" from Terminal 4 finds Terminal 5's gates. A gate name
seen twice within 150 m is one gate; further apart they are different gates and both are
listed with their terminal ("Gate 1 · Terminal 7", "Gate 1 · Terminal 8"). The directory
has one row per physical gate: the terminal's own gate rows (OSM, or Apple's twin) give way to
the canonical row for the same name within 150 m; an Apple gate with no mapped twin stays
(`IndoorViewModel.directoryRows`). Gates drawn outside a terminal's outline whose nearest building (`owner`, counting only outlines with
enough inside them to be a venue) is the selected terminal (piers: ORD B22 is 55 m out) are part of its plan and floor list. Our own plan's gate
tags use the same one-per-gate rows,
and rows are republished when a gate's floors or label change under the same id. A directory
tap works out the building the place is in (`IndoorViewModel.owner`: the smallest outline
containing it, else the outline whose wall is nearest within 150 m, for piers and gates drawn
on the wall). It switches floor at once when that is the showing building; otherwise the floor
is queued for 15 s and applied only when that building becomes the venue (with no outline to
go by: when the camera lands on the place). A gate in Concourse B 60 m from the main
terminal's wall is Concourse B's.
Footprints carry subtype `terminal` (`aeroway=terminal`) or `station` (station or transport
buildings).
Lots whose names mark them as not for travellers (impound, staff, contractor, closed, cargo,
driver staging…) are skipped. They are drawn, thinned like other labels, whenever the camera centre is
within an airport's radius plus 700 m (`IndoorViewModel.groundReach`: EWR's rail station is
1.9 km from its centre, ATL's Park-Ride Lot C 2.1 km) (with or without a floor plan; not during directions or
navigation, not on the Transit or Satellite maps, and only when the airport has ground places
at all). The style's own place labels stay on: the hotels and gas stations around an airport
matter more than the odd parking label shown twice. They are appended to the airport's directory (unless the directory already has
the same name in the same category).

Known gaps: consolidated rental-car centres and economy lots outside the terminal boxes (JFK
Federal Circle, SFO, MIA, DFW, ORD, LAX rental centres) are not in the bundle, so rental cars
are thin. Tapping a directory row at a Mapbox airport flies to the place but does not change
Mapbox's floor (there is no verified mapping from OSM levels to Mapbox floor ids). The Florida
airports, malls and NYC stations were not rebuilt in this pass, so they lack landside and the
newer filtering until the script is re-run for them.

### Places and labels

Places come from OpenStreetMap (with floors) merged with Apple's place search (better names, no
floors; iOS only, `AppleIndoorPlacesService`). An Apple place takes the floor of an OSM place
with the same name within 60 m, else the smallest room containing it, else the nearest place
within 25 m, else the venue's main floor. Android and web have no Apple search; use the OSM
places alone or a Google Places nearby search in its place.

Labels are thinned by a grid about one label wide (`declutter`): one named place per grid
square, the rest shown as dots; gates always show. Services, restrooms and info points appear
only under about 320 m camera distance.

## 6. Arrival behaviour (`Models/VenueArrival.swift`)

When the person's own location (not the camera) is inside a venue:

- The venue is the listed one at their coordinate, else a detected airport building whose
  centre is within 600 m.
- The map flies to them at 420 m camera distance and turns on follow mode.
- This happens once per visit. Leaving the venue resets it.
- It does not happen while the person has moved the map, has a place selected, or is in
  directions or navigation, or when the fix is worse than 250 m accuracy. It is still owed
  once the map is free again.
- A vague fix never ends a visit.

Floor following: when the phone reports a floor (iOS `CLLocation.floor.level`, 0 at ground) and
the map is following the person, the floor button moves to that floor. It moves again only when
the reported floor changes, so a floor chosen by hand stays. Mapping: for Mapbox airports,
device floor `n >= 0` selects button value `n + 1` and basements select `n`; for our own plans
the value is `n` (OSM ground is 0). Android has no floor from the fused provider in most venues,
and the web has none; treat floor following as optional there.

## 7. Controls

- Floor button: shown when the building on screen has more than one floor. Mapbox's floors take
  priority over our own. Labels read "B1" below ground, otherwise the number. Listed highest
  floor first.
- Browse button ("Browse JFK"): shown when a listed or detected venue is under the camera, the
  map is not navigating, and at least 300 pt of map is visible. Opens the directory.
- Directory: every place in the venue, grouped by category; tapping one switches to its floor
  and flies to it at 220 m.
- 3D buildings are flattened while either plan is showing.

## 7a. Florida (added 2026-11-11)

The `venues` table gained 32 Florida rows: airports FLL, JAX, PBI, RSW, SFB, SRQ (centred on
the terminals, not the airfield), malls and outlets, and rail and bus stations. MCO, MIA and
TPA were already listed and are the only Florida airports with Mapbox floor plans. The new
airports and all malls have no floor plan: they get the arrival zoom, the Browse button and a
directory with no floors. Malls can never draw our own plan today, because only terminal and
station buildings count as a venue footprint (section 5).

### Florida airports with our own plan (added 2026-11-12)

FLL, JAX, PBI, RSW, SRQ, PIE, SFB and DAB have no Mapbox floor plans, so they draw our
OpenStreetMap plan. The rule: an airport keeps our plan off only when its `venues.sources`
includes `mapbox` (`KnownVenue.usesMapboxPlan`); a row that lists only `osm` draws ours. A
venue with no `sources` at all (bundled list, airports found from Mapbox's tiles) is treated
as Mapbox's, as before. Their cells are bundled in `Waypoint/Resources/IndoorVenues`, fetched
with `Scripts/fetch_indoor_venues.py --osm-api`, which reads OpenStreetMap's own API and
reshapes it to the Overpass format when the Overpass servers are down.

## 8. Known gaps

- A directory row shows no floor when none can be worked out (it used to say "Floor not
  mapped"). Floors come from, in order: an OpenStreetMap twin, the address's own words
  (`StatedFloor`), the room around the place, a neighbour within 25 m, the venue's main floor.
  Listed venues with no outline (malls) use the same chain over the mapped places inside
  their search square (`looseFeatures`), though no plan is drawn for them.
- The directory at airports is OpenStreetMap plus Apple search, not Mapbox's own labels, so it
  can disagree with what the floor plan shows.
- Arrival and floor following are verified only in the simulator at MCO, launching already
  inside. Walking in with the app open, and the floor mapping at any real airport, are untested
  on a device. The `n + 1` mapping is an assumption.
- Airport detection depends on Mapbox's naming. A building not named with a three-letter code
  first gets floor plans but no Browse button unless it is in the `venues` table.
- Metadata comes from loaded tiles only, so a terminal off screen has no floors until it is
  panned to.
- Overpass fallback is slow and unreliable; the CDN job does not yet cover every venue.
- No indoor routing: directions stop at the building.

## 9. Stability note

Android and web read this code. Treat these as a contract and change them only with a note
here: the cell size and file naming, the cell JSON format, the `venues` table columns, the
`mapbox.indoor-v3` layer and property names, and the venue rules in sections 2 to 4.
