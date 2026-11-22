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

- Bundled list: `KnownVenue.bundled` (19 venues, New York plus MCO).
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
way[indoor]; way[level][shop]; way[level][amenity]; way[highway=steps][level];
way[aeroway=gate]; node[shop][level]; node[amenity][level]; node[aeroway=gate];
way|rel[aeroway=terminal]; way|rel[building=train_station]; way|rel[building=transportation]
```

`Scripts/imdf_to_indoor.py` converts Apple IMDF archives into this same format, and
`Scripts/fetch_indoor_venues.py` builds the bundled cells.

### Turning elements into features (`IndoorMapParsing`)

- `footprint`: closed way or relation tagged `aeroway=terminal`, `building=train_station` or
  `building=transportation`, with no `indoor` tag. Relation outer ways are stitched into rings.
- `gate`: `aeroway=gate`. `stairs`: `highway=steps` or `elevator`.
- `shop`: closed way with `shop`. `amenity`: closed way with `amenity` and a `level` or `indoor` tag.
- `indoor=room|corridor|area` (closed), `indoor=wall`, `indoor=yes` treated as a room.
- Levels: the `level` tag is free text. "1", "-1", "0;1", "1-3" and "0.5" are all valid; a
  range expands to every whole floor in it. Ground floor is 0.

### Choosing the venue (`IndoorViewModel.selectVenue`)

Among footprints with at least 4 points and at least 8 features inside them, take the one
containing the camera centre, else the nearest within `min(600, max(220, cameraDistance * 0.45))`
metres; ties go to the smaller building. Only features inside that footprint are used.
Default floor: the level with the most content, areas counting double; ties go to the floor
nearest ground.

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
