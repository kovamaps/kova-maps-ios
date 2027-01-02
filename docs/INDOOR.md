# Indoor maps: how iOS does it, for porting

A porting spec for Android and web. It describes what the iOS (Mapbox) app does today, file by
file, with the numbers that matter. Where something is a guess or untested, it says so.

## 1. Two renderers, one set of controls

| What | Where it applies | Data | iOS code |
|---|---|---|---|
| Mapbox airport floor plans | Airports in Mapbox's indoor tileset (JFK, LGA, EWR, MCO, ATL, LAX, ORD, DFW, MIA, TPA, LHR seen so far; no FLL, BOS, SFO) | Vector tileset `mapbox://mapbox.indoor-v3` | `Models/MapboxIndoor.swift`, `Views/Map/MapboxIndoorLayers.swift` |
| Our own floor plan | Stations, malls with a `shop=mall` outline, anything not an airport | OpenStreetMap indoor tagging, as "cell" JSON | `Services/IndoorMapService.swift`, `Models/IndoorMap.swift`, `ViewModels/IndoorViewModel.swift`, `Views/Map/IndoorPlanLayers.swift` |

Rule that picks between them (`IndoorViewModel.drawsOwnFloorPlan`): our own plan draws only when
a venue is showing and the listed venue under the camera is not an airport. Airports always use
Mapbox's plan. Both feed the same floor button, Browse button and directory.

## 2. Venue directory (`KnownVenue`, `VenueDirectory`)

A venue is `name`, `shortName` (button text, "JFK"), `center`, `radius` in metres, and `kind`
(`airport`, `station`, `mall`, `other`).

- Bundled list: `KnownVenue.bundled` (26 venues: New York, MCO, and ATL, LAX, ORD, MIA, DFW,
  SFO and BOS; SFO and BOS carry `hasMapboxPlan: false`, so our plan may draw there). On
  2026-11-22 the simulator showed Mapbox *does* now have SFO's and BOS's plans (section 1's
  list is out of date), so a runtime rule now decides: each building Mapbox is drawing a
  floor of (one of `visibleFloorIDs`) is given to one of our terminal or station outlines in the
  loaded cells (`IndoorViewModel.outline(coveredByStructureAt:among:)`): those whose convex hull
  holds its centre or is within 60 m of it qualify (the hull, not the outline: JFK Terminal 4 is
  concave and its centre is 89–108 m outside its own walls), and of those a terminal beats a
  station, an outline whose walls hold the centre beats one whose hull only does, then the nearest
  hull, then the smaller building. A terminal mapped in parts (LGA's Terminal B headhouse and
  its two concourses, touching outlines) is one Mapbox building with one centre, which goes to
  one part only, so the map is also asked directly: at idle and whenever the venue or Mapbox's
  floor changes, `queryRenderedFeatures` on Mapbox's floor-plan layer at up to six points inside
  the venue (`IndoorViewModel.probePoints`: its label point and points a fifth of the way in from
  its corners, kept only inside it; when fewer than three survive, as at LGA's very concave
  Terminal C, the middles of the widest spans across it along five parallels, `scanlinePoints`;
  `MapboxIndoorProbe`). A room drawn at any of them means Mapbox
  draws the venue. Only a definite answer replaces the last one (`mapboxRendersInVenue`): a probe
  with no point on screen or a failed query leaves it, and so does a change of Mapbox's floors
  until the new floors are asked, so a venue Mapbox was seen drawing never has ours flash over it.
  Answers are dropped unless they are about the venue, points and Mapbox floors of now
  (`mapboxFloorsChanged(to:)`), and the surface drops any answer from before the latest request
  (`IndoorProbeGeneration`, bumped when the request changes, not when its delayed query starts). When either says so (that outline is our selected venue, or a probe hit)
  (`IndoorViewModel.mapboxDrawsPlan`; Mapbox structures named "parking" don't count,
a report taken more than 1 km from the camera's centre counts as none, a Mapbox reply that
arrives after a later read started is dropped, and the decision is redone when Mapbox's chosen
floor changes), ours does not draw; it draws only where Mapbox has
  nothing for that building. An empty report (Mapbox has no building in the loaded tiles; the map
  only reads at idle, once its tiles have loaded) lets ours draw; a failed read makes coverage
  unknown again (`onIndoorReadFailed` clears the report), so at an airport ours waits until the
  next successful read, retried once after a second since a still map has no next idle; before the first report since the camera came close, ours waits at any airport, so neither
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
  when `shape_type` is poi, occupant, room, carousel or area (a checkpoint, a baggage claim hall),
  the class is not a corridor/vacant/`navigation` kind or a security exit, and the name is not empty (restrooms, lifts, stairs and escalators need no name: they draw
  as a badge, and a tap on an unnamed one opens "Restroom", "Elevator" and so on).
- `indoor_floor_metadata`: one feature per floor: `id`, `name` ("1"), `description`
  ("Gates Level"), `structure_ids`, `z_index`, `is_default`, `connected_floor_ids`,
  `conflicted_floor_ids`. The three list fields are `;`-separated strings.
- `indoor_structure_metadata`: one per building: `id`, `name`, `center_lat`, `center_lon`.

How places and floors draw (`MapboxIndoorLayers`): the plan fades in over zoom 15.6 to 16.4, as
our own does, and gates come in with it as black-on-yellow plates that win every collision.
Places are badges with our own plan's glyphs. What a place is comes from `class`, `type` and name
together (`MapboxIndoorLayers.Kind`; the class alone calls check-in desks, lounges, baggage offices
and hotels all "travel"), and that decides its badge, colours and tier. One symbol layer per tier:
wayfinding (checkpoints, check-in, baggage claim, trains, shuttles, taxis) from 15.9, food, shops
and lounges from 16.3, restrooms from 16.8, other named places from 17.2, lifts and stairs from
17.5. The "Look Inside" label fades out over 15.9 to 16.4, as the plan comes in.
Restrooms, lifts and stairs are a badge with no name. A place whose badge has no room keeps a
small dot. A floor change cross-fades between two sets of plan layers over 0.22 s
(`MapboxIndoorPhase`), but only when a building swaps one of its floors for another: a building
arriving with its tiles joins the set showing. The venue probe asks both sets and counts only
rooms whose `floor_id` is one of the floors it asked about.

How it is read: on every map idle, at zoom 14 or closer, query the loaded source features of
the two metadata layers and de-duplicate by `id`. Below zoom 14, report nothing (no tiles).

Which floors draw (`MapboxIndoor.visibleFloorIDs`):

1. No floor chosen: every floor with `is_default`, except that a building with a floor described
   as its gates' ("Gates Level") opens there, as Apple Maps does (`MapboxIndoor.openingAtGates`).
   Mapbox's own default at JFK, LaGuardia and Newark is baggage claim or the street entrance.
   "Gates Level" comes before "Check-In & Gates Level", and "Baggage Claim & Gates Level" last
   (LaGuardia Terminal B has no other); arrival gates do not count. Of two alike, the upper opens
   (JFK Terminal 4's third floor).
2. A floor chosen: that floor, plus its `connected_floor_ids`, plus the default floors of any
   building those do not cover and that are not in their `conflicted_floor_ids`.

Which building the floor button is for: the structure whose centre is nearest the camera centre
within 700 m, ignoring structures with "parking" in the name unless nothing else is near.
The chosen floor is remembered per building, so panning to the next terminal and back keeps it.

Floor button value (`MapboxIndoor.levels(of:)`): the floor's `name` if it parses as a number. A
floor named otherwise ("M", where the gates are at Newark's Terminals B and C; "3A" at LaGuardia's
B) shows its name, and takes a value between its neighbours' (2.5): its `z_index` when that lies
between them. Never the bare `z_index`: Newark's "M" is 2, floor 2's number, and was unreachable.

A directory row's floor: OpenStreetMap's level is a first guess only (Terminal 4's upstairs gates
are level 1 there and floor 3 in Mapbox; most of Newark's and LaGuardia's have none). Once the tiles
at the row have loaded, the `indoor_label` features with the row's name are asked for, and the
nearest within 60 m says the building and floor (`MapboxIndoorPlaceQuery`, `placeFound`). With the
name as near on two floors (stacked restrooms) the row's own level stands.

Tapping an indoor label opens the normal place card using the label's own coordinate and name.
The camera keeps its zoom, turn and tilt and slides the place into the map its card leaves,
above it or beside it on a wide window (`MapViewModel.centre(showing:camera:bottom:left:)`); so does a tap on our own plan. A place
that is part of the building (`SearchResult.isFacility`: restroom, gate, lift, checkpoint, check-in,
baggage claim, ATM) gets a card with no Google or Apple lookup and no Look Around, and isn't kept in Recents.

In 3D the terminal blocks fade out over zoom 15.9 to 16.6, leaving the floor plan and the chosen
floor's low room walls.

## 5. Our own plan: cells

At JFK, LGA and EWR the cells also carry places with no mapped floor, marked
`within:terminal=<terminal outline's name>` and with no `level`, and terminal bus stops
(`highway=bus_stop`, routes in `route_ref`); stations carry `network`
(`Scripts/nyc_airport_sync.py`, `docs/OPEN_MAP_DATA.md`). A `within:terminal` place belongs in the
directory only: never draw it on a floor, and never count it when picking a building or its floors.

The world is cut into cells of 0.006 degrees (about 660 m):
`row = floor(latitude / 0.006)`, `column = floor(longitude / 0.006)`.

Where a cell comes from, in order:

1. Memory.
2. The cell's saved snapshot (`Caches/IndoorMaps/<row>_<column>.snapshot`), if current: one file
   per cell, a metadata line (`{"v":1,"landside":…,"expires":…,"build":…,"provisional":…}`) then
   the Overpass JSON, written atomically, so a relaunch reads exactly what was last drawn. A
   snapshot from another build is stale. `provisional` marks a stand-in (Pages' copy of an R2 cell, or
   Overpass's raw answer while the CDN was down), so after a relaunch an upgrade of it still owes
   the CDN's copy. A temporary Pages copy keeps the airport surroundings from the Overpass copy
   it replaces. If the temporary copy is dropped, the app restores the displaced Overpass copy.
   Airport surroundings also carry over when a CDN plan replaces a stand-in. An Overpass
   stand-in for a cell neither CDN has (and R2's list doesn't name) becomes final without asking
   Overpass again, for the rest of 14 days from when it was fetched; neighbours do the same. The
   metadata line also records `fetched`, when the plan was fetched (kept through a landside
   upgrade of a built base, which adds surroundings, not a fresher plan; an upgrade of a raw base
   takes Overpass's plan and starts afresh; snapshots without it use the file's date, which for
   a stand-in upgraded before `fetched` existed may make it look younger, once). A raw Overpass stand-in whose plan is 14 days old is never made final as it is: with
   the CDN still out of reach it is refreshed from Overpass, and if that fails too it stays and
   Overpass is asked again after 15 minutes, not every minute. A list that arrives while a cell is
   asked and says it's empty is the answer: the cell is drawn empty. Files from before snapshots
   (`<row>_<column>[_L].json`) are read only as a stale fallback: the `_L` copy when it is at
   least as new as the plain one, else the plain copy with what only the `_L` copy had (its
   garages and stations) added. Both are deleted once the cell's snapshot is written.
3. Bundled in the app: `Resources/IndoorVenues/indoor_<row>_<column>.json`, the core only
   (New York metro and MCO, picked by `Scripts/indoor_bundle_core.py`). Cells the build found
   empty are not files: they are listed in `Resources/IndoorEmptyCells.json`
   (`{"built": "YYYY-MM-DD", "cells": ["row_column", "row_column/i", ...]}`). A plain entry
   answers as an empty airport-query cell; `/i` means only the indoor query was asked (outside
   the core), so at an airport Overpass is still asked for the surroundings.
4. A stale snapshot (past its 14 days, or saved by another build). It is drawn, offline too,
   while a fresh copy is fetched; each failed refresh is one round of requests, after which the
   copy stays and is tried again after 60 s (or after the 10-minute cooldown when neither CDN
   has it).
5. R2: `https://tiles.kovamaps.com/indoor/v1/indoor_<row>_<column>.json`, every cell in
   `IndoorCells/`, published by `supabase/imports/publish_indoor.py` (uploads only changed files,
   never deletes). A 404 means R2 doesn't carry the cell (not asked again for 10 minutes); Pages
   is asked next.
6. Pages: `https://kovamaps.com/indoor/indoor_<row>_<column>.json`, built nightly by the
   `indoor-plans.yml` job in the `waypoint-site` repo for every venue in the `venues` table, with
   the app's query (landside included) and the same `indoor_enrich.py` and `indoor_prune.py` as
   `IndoorCells/` (`indoor-audit.md` sections 11 and 12). It carries venues R2 doesn't (844 cells
   on 2026-11-28, 370 of them non-empty). Builds up to 4 read only this one; keep it.
   - For a cell R2 doesn't carry (not in R2's list, or R2's 404) Pages' copy is final: saved
     fresh, as R2's would be, and marked as Pages' (`pages` in the snapshot). Once R2's list names
     the cell (published since), it is fetched again, once per list (R2's edge may 404 for a
     while), and R2's copy replaces it, rather than the Pages copy being kept for its 14 days. A
     404 there too means no CDN has the cell (not asked again for 6 h), and Overpass is asked.
   - A built plan from R2 isn't swapped for Pages' when R2 answers 404 for a cell its list still names, until the plan is 14
     days old. After that Pages' copy is taken if its `Last-Modified` is later than the plan's download (#255).
   - For a cell R2 carries, Pages is a hedge, asked 1.5 s after R2, or at once if R2 fails or has
     been slow in the last minute. Its copy is drawn straight away but is a stand-in: if R2 answers
     within the deadline, R2's copy replaces it in memory and on disk; if R2 says 404, the copy is
     final after all; if R2 doesn't answer, it is saved already stale and marked provisional (a
     landside upgrade of it too), so R2 is asked again after 60 s and on the next launch. While a
     stand-in, the cell doesn't count as loaded: other callers join its operation. A stand-in
     never replaces a real stale copy already on screen. One whose operation was abandoned (drawn,
     never saved) is asked again by the next load of the cell, a neighbour load included.
7. Public Overpass servers, as a last resort (they time out under load). When neither CDN
   answered (rather than both saying 404), Overpass's raw answer never replaces a built copy or a
   saved stand-in already on screen (a failed refresh: the copy stays, retried after 60 s, and
   Overpass isn't asked again; an older raw Overpass copy is refreshed from Overpass), a Pages
   stand-in left on screen is saved as one instead of Overpass being asked, a cell R2's list says
   is empty is drawn empty, and any other Overpass answer is saved as a stand-in (stale, the CDN
   asked again after 60 s and next launch) rather than as a final 14-day copy: with no list on
   hand yet, the cell may well be on R2. A cell R2's list names that both CDNs still answer 404
   for (R2's edge lags its list) is the same, asked again once the 404 is 10 minutes old (a
   built copy or stand-in on screen waits as long). A cell R2's list says is empty is drawn
   empty without asking either CDN.

R2 and Pages share one 6 s deadline on a monotonic clock that cancels both requests (a
trickling response can't outlast it). If both fail, Overpass is asked at once. A neighbour takes
one of the three neighbour slots for its whole CDN work (R2, then its Pages hedge, one request at
a time), and its deadline starts once it has it. A neighbour doesn't hold its slot for a slow R2:
once Pages answers it takes the stand-in, and while R2 has been slow (failed, or beaten by the
hedge, in the last minute) it asks Pages alone. So with R2 down, eight neighbours are drawn from
Pages in about one hedge delay, not one wave of three per 6 s deadline. An R2 answer (a copy or a
404) clears the slow mark only when its request started after the mark was set, so answers that
overlap a failure leave the same mark whatever order they land in. When the camera settles on a
neighbour still queued for a slot, it goes ahead at once (over the limit). A neighbour's CDN
back-off doesn't apply to the camera's own cell: its full load asks the CDN itself. A cell R2's
list has as empty is recorded as an empty copy, not started again on every settle.

**Airport upgrade.** A cell drawn without the airport's surroundings gets them from Overpass
(the landside query) once the camera is at an airport. A built cell (R2's, Pages', the bundle's:
they carry a `generator`) keeps every element it has, pruned and enriched as built, and gains
only the landside elements (parking, rental cars, taxis, bus and rail stations, pick-up) it
lacks, so raw OSM never puts back floors and stairs `indoor_prune.py` removed or drops
`indoor_enrich.py`'s names and store points. An unbuilt base (an Overpass answer) takes
Overpass's elements over its own. The upgrade is only as current as its base: it keeps the
base's expiry, any retry owed and its stand-in mark; only a bundled or index base starts a fresh
14 days. A failed upgrade isn't tried again for 60 s (the indoor plan stays drawn); two failed
upgrades leave the cell indoor-only for the session; a pan away (a cancelled upgrade) isn't a
failure.

**Manifest.** `publish_indoor.py` uploads `indoor/v1/index.json` last
(`{"version": 1, "rev": "…", "cells": {"row_column": hasElements}, "indoorOnly": ["row_column"]}`),
built from what is on R2 (including
cells kept there that the checkout no longer has). The app reads it from disk, fetches it about
once a day in the background (not while indoor maps are switched off remotely), and never asks R2
about a cell missing from it; an empty cell is not
fetched as a neighbour. `indoorOnly` names the empty cells built without the airport query: drawn
empty, but an airport load there still asks Overpass for the surroundings (the others count as
answering it). Another version is ignored. Past its 24 hours (a refresh failed or is
still running) it says nothing: every cell is asked, and it never confirms an empty-cell check.
When a refresh answers a cell around the camera differently, that cell is loaded again at once
(its back-offs cleared). An answer is recorded as checked against the list its load started
under, not one that arrived while it was in flight. A cell
drawn empty (the index's answer, or an empty download) that the current manifest lists as having
something is fetched at once, once per manifest (R2's edge may still serve the old empty copy for
its day of `max-age`), instead of after the rest of its 30 or 14 days. Without a manifest, each
cell is asked and 404s are remembered for 10 minutes.

Two publishes at once can't leave the list out of step with R2: `publish_indoor.py` builds it
from a listing of R2 taken after its uploads and writes it with a conditional PUT (If-Match on
the `index.json` it read just before listing, If-None-Match when there was none; the ETag sent quoted). `rev` is new on every write, so a
publish that wrote the same list in between still changes the ETag. If another
publish wrote it meanwhile, it lists again (up to 5 times, then stops with a message). Cells whose
bytes it doesn't know (another run's) are read back to see if they're empty, and remembered under
the ETag the read returned (the cell may have changed since the listing). A partial cell (an
Overpass `remark`) stops the publish before any upload, and one already on R2 is left out of the
list. Tests:
`python3 -m unittest discover -s supabase/imports -p test_publish_indoor.py`.
The 2026-11-29 smoke test with botocore 1.44 verified first and repeat publishes against a
scratch R2 bucket. R2 rejected conflicting conditional writes with HTTP 412, and a partial cell
stopped the publish before any upload.

**Empty-cell recheck.** An indexed empty cell is drawn empty at once, then checked against R2
(R2, then Pages only if R2 doesn't carry the cell) 30 days after the later of its last check (`Caches/IndoorMapsChecked/row_column`, kept
apart from the saved cells) and the index's `built` date, so a fresh install doesn't ask about
every cell. Checked on every visit, not just the first. A hit with elements replaces the index
answer (keeping its landside flag); a 404 or empty copy records the check; a failure or a
cancelled request leaves it due (retried after 60 s).

**One operation per cell.** Every fetch of a cell (camera, neighbour, recheck) runs as one shared
operation registered before anything suspends; endpoint requests only return data, and the
operation saves and draws its winner once, so memory and disk always match. Only the cell's
registered, uncancelled operation lands anything: one abandoned (the camera moved on) or shut
down never saves over its replacement, and its stand-in, if drawn, is left for the next operation
to replace. Waiting is cancellable; an operation nobody waits for any more is cancelled after a
1 s grace and leaves the registry, so a drag back and forth over a cell edge, or a pan onto a
neighbour still loading, rejoins the download instead of starting another. Cancelled work is never
counted as a failure. `shutdown` cancels and waits for every operation, registered or winding
down, and nothing starts after it.
Settling again in the same cell re-checks it (a copy gone stale, a recheck come due), joining any
operation already running.

`IndoorCells/` (repo root) is the source of truth for every built cell: `fetch_indoor_venues.py`,
`indoor_enrich.py` and `indoor_prune.py` write there, then `indoor_bundle_core.py` refreshes the
bundled core. The test target bundles all of `IndoorCells/`, and `IndoorMapService.bundledURL`
looks in test bundles too, so venue tests cover every cell. After rebuilding cells, publish:
`set -a; . ~/.kova-import/r2.env; set +a; ~/.kova-import/venv/bin/python supabase/imports/publish_indoor.py`.

The centre cell may hit the network, Overpass included. Its eight neighbours load from memory,
disk or bundle, then from the CDN only (never Overpass), at most 3 requests at a time across the
whole service; neighbour work nothing waits for any more (the camera moved on) is cancelled.
Each cell is drawn as it lands, in one coalesced redraw that is dropped if the camera has moved
to another cell, so a ready neighbour shows while the centre is still loading.
A failed load is not cached. With nothing drawn, the cell isn't asked again until a growing
back-off ends (2 s, 5 s, 20 s, then 60 s; a neighbour's CDN failure holds back the CDN only, and the
camera's own load then goes straight to Overpass), however often the camera moves: a drag sends a
camera every 0.3 s, and `load` answers at once meanwhile. With a copy drawn, a failed refresh is
retried after 60 s. Settling again in the same cell also refreshes neighbours gone stale while the
centre is current.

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
way|rel[shop=mall];
nwr[amenity~"^(parking|car_rental|taxi|bus_station)$"]; nwr[aeroway=passenger_pickup];
nwr[railway=station]; nwr[public_transport=station]
```

The query text lives in three places that must stay in step: `IndoorMapService.overpassQuery`,
`query()` in the script (`BundledAirportCoverageTests` checks these two against each other), and
the nightly `indoor-plans.yml` job in the `waypoint-site` repo, which builds the CDN cells. On
`main` it **still runs the old query** (no landside, `repeat_on`, lift or `shop=mall` clauses).
Its `indoor/refresh-job` branch runs this script's own `query()` and trimming, from a verbatim copy
in `scripts/kova_indoor/`. The `shop=mall` clause (added 2026-11-23) only adds outlines; a cell without it
still works, its mall simply has no plan (as before).
The app asks Overpass for the last two lines (landside) only when the camera is at an airport,
so a downtown cell doesn't download every parking lot it will never show. "At an airport" is
decided when the cell starts loading: an unlisted airport recognised later from Mapbox's tiles
keeps the cells it already loaded without landside (and its CDN cells lack it anyway), so it
has no ground labels at first. When the camera then counts as at an airport, a cell already
loaded without landside (indoor-only, or a CDN copy from the old query with no landside
features) is fetched again from Overpass with it, keeping the indoor plan on screen meanwhile;
after two failed attempts the cell is left as it is for the session. Loads of one cell at the same time share one task that
fetches and writes the cache (`IndoorMapService.fetchAndRemember`), so whoever joins sees the
result; one wanting the airport's surroundings that joins an indoor-only load goes on to ask for
them. Each cell still owed its surroundings records what it was drawn from (`sources`: the file,
or the answer itself when saving failed: any cell may later turn out to be at an airport), and its upgrade
merges into exactly that. The upgrade is merged with the
copy on hand at the JSON level (`IndoorMapService.mergeElements`: Overpass's elements win by
type and id, elements only the old copy had are kept), and that merged cell is both what's drawn
and what's saved as the cell's `_L` copy, in one write. On the next launch a fresh `_L` copy is
used on its own (it is complete); otherwise the bundle's when it answers the airport query and the
saved plain copy doesn't (offline, an indoor-only download must not hide bundled garages and
stations); otherwise a fresh plain copy, otherwise the bundle's. The base an upgrade is merged
into is the CDN answer the cell was drawn from, held in memory only for a cell loaded at an airport
without its surroundings and only until its upgrade (in case saving it failed); otherwise the
saved plain copy whatever its age, else the bundle's. Completeness is by
provenance only: a stray parking deck in an indoor-only answer doesn't count. Answers with a
`remark` are rejected from the CDN, from disk and in the bundle script; a cell whose OSM-API
relation fetch failed is bundled without the `landside` flag. Recognising an airport from Mapbox's tiles (`airportHint`) starts
this at once, without waiting for the camera to move. Stored cells (memory, disk, bundle) are
applied before any network wait.

Landside completeness: a cell answers the airport query when it was built or saved from it,
even if it holds no garage or station. Bundled cells built by the script carry a top-level
`"landside": true`; cells the app saves from a landside Overpass query are stored as
`IndoorMaps/<row>_<col>_L.json` (preferred over the plain copy); CDN cells count when they carry
the key. The script writes the flag only when it rebuilds a cell with the airport query, so cells
it built for malls and stations lack it; every bundled cell within an airport's radius plus
`groundReach` carries it (`testEveryCellNearAnAirportAnswersTheAirportQuery`). Only incomplete
cells at an airport are upgraded. A CDN copy is shown at once and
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

`Scripts/indoor_enrich.py` then adds data that OSM leaves out, marked with tags a port may read
or ignore. A gate with no `level` first gets the floor of the indoor corridors, footways, rooms
or areas it is a vertex of, when they all agree and no jet bridge of it says otherwise
(`level:inferred=ways`; the fetch records the facts as `level:ways` and `level:jet_bridge`,
since trimmed cells keep no node lists), unless the gates around it unanimously say otherwise in
their own tags. Failing that, it gets the one its neighbouring gates agree on
(`level:inferred=gates`). An unnamed shop unit already on a floor gets a name from Overture Maps
Places (`name:source=overture`, `ref:overture=<GERS id>`, and `overture:added=<key>` when it also
got the `shop`/`amenity` key named there). Both are plain OSM-style tags, so a parser needs no change.

### Turning elements into features (`IndoorMapParsing`)

- `footprint`: closed way or relation tagged `aeroway=terminal`, `building=train_station`,
  `building=transportation` or `shop=mall`, with no `indoor` tag. Relation outer ways are stitched
  into rings. Subtype `terminal`, `station` or `mall` (`IndoorMapParsing.isVenueOutline`). A
  `shop=mall` drawn as a point is dropped (it is neither a store nor an outline).
- Private places: a shop or amenity with `access=private|no|permit` (a tower's staff café on the
  64th floor of 1 WTC, above Brookfield Place) is dropped, unless it carries `indoor` (its room
  still has walls to draw) (`IndoorMapParsing.isPrivatePlace`).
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
  range expands to every whole floor in it, and may be written high to low ("-1--2"). Commas are
  read per `;` part: "0,1;0;1" is floors 0 and 1 (it used to give a phantom floor 0.1 at O'Hare),
  and only "x,5" is a decimal comma. Ground floor is 0.

### Choosing the venue (`IndoorViewModel.selectVenue`)

Among footprints with at least 4 points and at least 8 features inside them, take the one
containing the camera centre, else the nearest within `min(600, max(220, cameraDistance * 0.45))`
metres; ties go to the smaller building. Only features inside that footprint are used.
Floors listed on the floor button (`IndoorViewModel.floorValues`): the floors something other
than stairs, lifts and shafts is on. A feature on more than 4 floors is a shaft or core (O'Hare
has rooms tagged `-1-11`), and stairs and lifts reach decks with nothing else on them; a floor
only they reach would be an empty plan. When nothing else has a floor, theirs are listed.
Default floor: the listed floor with the most content, areas counting double; ties go to the
floor nearest ground.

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
terminal's wall is Concourse B's. Where Mapbox draws the plan, the same tap also picks Mapbox's
floor (`MapboxIndoorViewModel.focus`): in the place's Mapbox building, graded by
`IndoorViewModel.mapboxBuildingTest` — `.exact` when the building's centre is assigned to the
outline the place belongs to (a pier gate far from its terminal's centre is still that
terminal's, and so is the same building mapped again under the same name within 400 m, as JFK's
Terminal 5 is and Terminal 8's two rings are (`Neighbourhood.sameBuilding`)), `.part` when it is
assigned to an outline touching that one or one step further (`IndoorViewModel.parts`: LGA's
Eastern Concourse touches only its bridge, which touches the headhouse) and not named for another
terminal ("Terminal 1" is never a part of "Terminal 7": LAX's and ORD's terminals form one chain of
touching outlines) — or with no outline to go by the building whose centre is nearest within 700 m. An
exact building settles the request. A part is taken only with its centre within 500 m of the
place and once the camera is within 120 m of it, so the floor on screen isn't switched on a guess
before the flight; its floor is chosen once, and the request stays open for its 15 s, so the place's own building, loading later (even after the camera has
arrived), overrides it and the part gets back the floor it showed before (unless changed by hand
meanwhile); a new tap, a floor picked by hand on the floor button (`pickedLevel`; the device's floor
follower doesn't count), or leaving the place after arriving ends the wait.
Which outlines touch which is worked out with the neighbourhood (boxes first), off the main
actor. A Mapbox building's centre also covers, for drawing, the outlines that are the same building as
the one it goes to (`mapboxCoveredOutlines`). The floor chosen is the one whose button
number (`MapboxIndoor.levels(of:)`) equals one of the place's floors; if the building's floors
aren't loaded yet the request waits up to 15 s (a neighbouring building's arriving first doesn't
use it up), and if no floor matches the building is left as it is (OSM levels and Mapbox floor
names are matched by number only; there is no verified mapping between them). The building
found is anchored to the place: while the camera is within 120 m of it, that building's floors
are the ones drawn and on the floor button, even where another building's centre is nearer (a
gate at the end of a long pier); the anchor is let go once the camera has arrived (within 50 m,
where the flight lands) and left the 120 m, after 15 s if it never comes within 50 m, or at the
next tap. Only one part is
chosen per tap (another part loading nearer doesn't take over), and arrival and departure are
settled before a waiting tap is tried on each report. The tapped row is marked on the map
(`DirectoryPickMarker`: its name on a plate over a pin) until the camera, after its flight, moves
more than 400 m from it, so a gate mapped without a floor (JFK's B30) is still found on arrival.
While airport ground places draw, the style's own transit labels are off
(`hidesStyleTransitLabels`), so each stop is named once, by us (JFK's Terminal 4 AirTrain stop was
printed twice, ours over the style's). At an airport-wide zoom no indoor place or gate draws (section 4's
tiers): every terminal's carousels and restrooms were a speckle there. Mapbox's indoor names sit on
whichever side of their badge has room (`textVariableAnchor`). A tap settles only once the row's floor is in its
building's loaded floors (they can arrive over two reports); a part chain stops at any outline
named for another terminal before stepping through it. A terminal named without a number ("Tom Bradley
International Terminal") takes no numbered terminal as a part; a concourse or bridge may reach
its numbered terminal. Same-building merging by name needs a name that says which terminal
("Terminal 8"); two outlines both called "Concourse" don't merge, and apart (not touching) only
the same kind of building merges (EWR's "Terminal A" AirTrain station isn't Terminal A). Leaving a row after arriving
gives a part back the floor it had. The directory's pick isn't also drawn as its own badge or gate
tag in our plan. The pick's marker goes when tapped, when another place is picked, when directions
or a trip start, or when the camera pans 400 m away or zooms out past the floor plans; Mapbox's
indoor places are removed below their tier's zoom (not only faded) so a hidden one can't take a tap.

Camera settles: what doesn't depend on the camera (every feature once, the outlines that can be a
venue, every terminal and station outline with its convex hull, each venue's pier gates, the gate
rows and the ground places) is worked out on
`IndoorMapService`'s actor, off the main thread, as an `IndoorViewModel.Neighbourhood`, once per
set of cells and their contents (`IndoorMapService.neighbourhood`). A settle in the same cells
only picks the venue and its floor; which outline each Mapbox building is gets worked out when the
report or the outlines (compared by shape, since an upgrade can redraw one under the same id)
change; the plan and its places are republished only
when the venue or the cells change. The plan's gate tags are the neighbourhood's gate rows that
stand for one of the venue's mapped gates, so a gate is named the same on the plan and in the
directory.

Ground place labels: beside its terminal (inside it or within 250 m), a place whose name starts
with that terminal's name is labelled on the map without it ("Pick-Up B" for "Terminal 4 Pick-Up
B"; `IndoorPOI.label`, `IndoorViewModel.shortLabel`); the directory keeps the full name. Names
are corrected in the bundle script where OSM misspells them (`NAME_FIXES`: JFK's "Terminl 8").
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
are thin. MCO was rebuilt with the other ten; the other Florida airports' cells (FLL, PBI, RSW,
JAX, none of them listed airports), malls and NYC stations were not, so they lack the landside
flag and the newer filtering until the script is re-run for them. Two Terminal 1 curbs both
labelled "Pick-Up B" beside their own terminals are one name to the repeat thinning: within 0.6 ×
the camera distance the second is a dot.

### Places and labels

Places come from OpenStreetMap (with floors) merged with Apple's place search (better names, no
floors; iOS only, `AppleIndoorPlacesService`). An Apple place takes the floor of the nearest OSM
place with the same name within 60 m (`IndoorViewModel.mappedTwin`), else the floor its address states, else the smallest room
containing it, else the nearest place within 25 m, else the venue's main floor
(`IndoorViewModel.resolvedFloors`, which says which of these it was: `FloorSource`). Android and
web have no Apple search; use the OSM places alone or a Google Places nearby search in its place.

- Guessed floors: a place floored only by the main-floor fallback in a venue with more than one
  floor is marked `floorIsGuess`. It is left off the plan (since 2026-11-24: a name on the wrong
  floor sends people up the wrong escalator; Hudson Yards drew every Apple store on floor 1) and
  doesn't tint a unit; the directory lists it with no floor, and picking it doesn't switch floors
  (ours or Mapbox's).
- Floor names: one name per floor, in the floor button, its banner, the directory and a place's card.
  In order: the building's mapped signs (`level:ref`, `IndoorFloorNames`; two signs that count alike
  name the rest), our short table of signs and purposes (`VenueFloorSigns`: the Oculus's C1 and C2,
  Grand Central's "Dining Concourse"), then the number. OpenStreetMap's floor 0 reads 1 in the US,
  Canada, Japan, Korea, Singapore, Finland and Estonia, and 0 elsewhere (`VenueFloorSigns.groundIsOne`), unless the
  venue's own addresses say otherwise (`StatedFloor.calibratedOffset`).
- A listing whose address states a floor is only matched to a mapped store on that floor once the numbering is known
  (`FloorNumbering`): from a sign (`1F`, `L3` and `Piso 1` are numbers), from the venue's own addresses, or from a check of
  the venue. How the country counts isn't enough alone. "Lower Level" is the floor signed LL, else the one below the ground,
  else the ground floor (#253).
- One look for every venue, the airports' (Apple Maps' colours, #137): units and corridors in two
  greys, only restrooms and checkpoints tinted, and the badges saying what a place is.
- Bundled store points: malls and stations also carry Overture shops and eateries as points on a
  floor something real states (`indoor_enrich.py` pass 4, tags `level:source=address|unit`), so
  their names draw with the plan instead of waiting for Apple's search. They are ordinary floored
  shop nodes to the app; an Apple place of the same name takes their floor as its twin.
- Not in the venue: an Apple place whose address states a floor more than one above the venue's
  top mapped floor is an office in the tower above (over the Oculus, whose plan stops at 3) and is dropped
  (`IndoorViewModel.isAboveVenue`).
- Duplicates: OSM places with the same name on the same floors within 15 m are one place
  (`IndoorViewModel.deduplicated`; DFW's "Texas Rodeo Bar" is mapped twice 3 m apart).
- Apple's search answers at most about 50 places. An answer of 45 or more was cut short, so its
  circle is searched again as four overlapping quarters (centres half a radius out on the
  diagonals, 0.75 of the radius each), up to 16 extra searches per venue
  (`AppleIndoorPlacesService.refinedCentres`; the Oculus's first circles all came back full).
- Directory search matches every word of the query against the place's name, its category and
  its kind ("coffee" finds a café, "gate b22" the gate labelled "B22"; `IndoorPOI.matches`).

Our plan is drawn with native style layers (`IndoorPlanLayers`), not view annotations. Every
floor of the venue goes into one GeoJSON source, built once per change of the venue's shapes or
places (`IndoorViewModel.planContent`); each feature carries its floors as a string (`",0,1,"`,
or `"*"` for every floor: the venue outline and a gate with no floor; other shapes and places
with no floor are left off) and the floor shown is a layer
filter (`["in", ",1,", ["get", "floors"]]`). So a floor change uploads nothing. Two sets of
fill and outline layers take turns (`IndoorPlanLayers.Phase`): the floor left fades out as the
new one fades in (0.22 s opacity transitions). Units are plain grey and corridors near
white, parted by thin pale walls, with only restrooms (purple) and checkpoints (rose) tinted; the footprint has a
heavier edge. Light and dark palettes are `IndoorPlanPalette`.

Places are one symbol layer per zoom tier, so Mapbox places and collides them on the GPU:
anchors (a store in a unit of 1,800 m² or more) from zoom 15, then what people come for by the
size of their own unit: 400 m² and up, or no unit of its own, from 15.9; shopfronts (60–400 m²)
from 16.6; kiosks from 17.2 (only shops and eateries step by size; a checkpoint or lounge in a
small room joins at 15.9). Restrooms and information join from 17, services and lifts from 18
(`IndoorPlanLayers.Tier`). Within a layer
`symbol-sort-key` places prominent places before the rest and a known floor before a guessed one;
gate tags are their own layer, placed first. A room, corridor or place with no floor is left off
the plan (only the outline and unfloored gates show on every floor). A name that doesn't fit leaves its icon (`text-optional`); an icon that doesn't
fit takes its name with it. Gate tags are their own layer: black bold text on a yellow plate
stretched around it (`icon-text-fit`), or a dark plate with a yellow edge for a gate whose floor
isn't mapped (shown on every floor). The directory's pick is filtered out of both, as its marker
names it. Malls with no plan and the places around an airport use the same layers with every
place on every floor.

The floor button opens the floors as a column; a swipe up or down on the closed button steps one
floor, and VoiceOver's adjustable action does the same. The label rolls to the new floor, and an
open column closes after 5 s unused.

## 5b. Entering and leaving a venue

The model hears the camera at every settle and, because a camera following the dot never
settles, also from the live camera (`MapboxMapSurface.onLiveCamera` →
`IndoorViewModel.cameraMoving`), at most every 0.3 s and at once when the camera crosses
`maxCameraDistance` (1,400 m) in either direction. Zooming in over a venue brings its plan and
floor button up while the pinch is still going, and zooming out takes them away.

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

- Floor button: shown when the building on screen has more than one floor and the plan is visibly
  drawn (`IndoorViewModel.isPlanShown`, for Mapbox's plans as for ours). Zooming out past the plan
  takes it away, with its open list. The banner over the open list adds the floor's purpose where
  Mapbox gives one ("Level 4 · Gates Level"). Mapbox's floors take
  priority over our own. Labels read "B1" below ground, otherwise the number. Listed highest
  floor first.
- Browse button ("Browse JFK"): shown when a listed or detected venue is under the camera, the
  map is not navigating, and at least 300 pt of map is visible. Opens the directory.
- Directory: every place in the venue, grouped by category; tapping one switches to its floor
  and flies to it at 220 m. At a listed or detected airport it covers the
  whole airport, the terminal on screen first: every cell on hand within the venue's radius plus
  700 m (`IndoorMapService.airportNeighbourhood`, never the network), since the camera's own nine
  cells reach only about 600 m. Two mapped shops of one name are one only within 15 m; an Apple row
  stands for the nearest mapped one within 60 m. A stop, curb or car park named for a terminal
  ("Terminal C Bus Stop", "Terminals 5 6") is listed under it (`IndoorPOI.serves`). A row's second line is its terminal,
  or what a stop is on ("AirTrain JFK", "M60 SBS, Q70 SBS"). Kinds narrow it by a row of chips and
  terminals by a menu; search takes a terminal too ("coffee t4", "coffee terminal 4").
- 3D buildings are flattened while either plan is showing.

## 7a. Florida (added 2026-11-11)

The `venues` table gained 32 Florida rows: airports FLL, JAX, PBI, RSW, SFB, SRQ (centred on
the terminals, not the airfield), malls and outlets, and rail and bus stations. MCO, MIA and
TPA were already listed and are the only Florida airports with Mapbox floor plans. The new
airports and all malls have no floor plan: they get the arrival zoom, the Browse button and a
directory with no floors. Since 2026-11-23 a mall whose `shop=mall` outline is mapped (and holds
at least 8 features) is a venue like a terminal: it draws our plan, with its floors on the floor
button and its stores on their floors. A mall without the outline keeps the directory-only
behaviour (`looseFeatures`).

### Florida airports with our own plan (added 2026-11-12)

FLL, JAX, PBI, RSW, SRQ, PIE, SFB and DAB have no Mapbox floor plans, so they draw our
OpenStreetMap plan. The rule: an airport keeps our plan off only when its `venues.sources`
includes `mapbox` (`KnownVenue.usesMapboxPlan`); a row that lists only `osm` draws ours. A
venue with no `sources` at all (bundled list, airports found from Mapbox's tiles) is treated
as Mapbox's, as before. Their cells are bundled in `Waypoint/Resources/IndoorVenues`, fetched
with `Scripts/fetch_indoor_venues.py --osm-api`, which reads OpenStreetMap's own API and
reshapes it to the Overpass format when the Overpass servers are down.

### World venues (added 2026-12-24, #150)

35 more airports, 47 more stations and 42 more malls, from OpenStreetMap, plus Sydney's domestic
terminals. They were picked by counting named places on floors, Japan's stations first; one with
fewer than 15 and no gates, or with no building outline, was left out (Sapporo, Leeds, Stuttgart,
Shinagawa, Hamburg-Altona). As with every venue outside New York and Orlando, the plans load from
the CDN once `supabase/imports/publish_indoor.py` has published the cells.

- **`--postpass`** reads [Postpass](https://github.com/woodpeck/postpass-ops), Geofabrik's public
  database of OpenStreetMap, instead of Overpass. Checked on four venues fetched from both the same
  day: the same elements and tags. A venue takes seconds, where Overpass was refusing or timing out.
- **`name:en`** (cell format, additive): kept beside a `name` that isn't written in Latin letters.
  The app shows it when the phone's language is written in Latin letters
  (`OverpassIndoorResponse.Element`), as Apple Maps does. Android and web can do the same; one that
  ignores it shows the local name, as before.

### More world venues (added 2026-12-25, #158)

53 more airports, 87 more malls and 16 more stations, from OpenStreetMap (156 venues, 665 cells).
What they and Apple Maps show is in [indoor-audit.md](indoor-audit.md), "Venues added for #158".

- **The venue list was missing most world venues.** A venue needs cells *and* a `KnownVenue` row: the
  row gives Browse its name, the "Look Inside" label and, at an airport, the whole directory. The 135
  venues of #148 and #150 had cells only. `Waypoint/Models/WorldVenues.swift` lists them and the new ones;
  `Scripts/test_venue_list.py` fails for an area in the fetch script with no row, for two rows of one
  short name, and for a row that reaches a bigger neighbour's middle (the smallest venue wins).
- **Opening floor** (`IndoorViewModel.openingLevel`): a mall whose fullest floor is above the street opens on
  its lowest floor from 0 up, when that has at least a quarter as much mapped. Stations, airports and
  malls that are mostly underground still open on the fullest floor.
- **Signs** (`VenueFloorSigns.venues`): Yorkdale, Menlo Park Mall, The Dubai Mall, Siam Paragon, Westfield
  Centro, Riem Arcaden and Brent Cross use Apple's names for their floors.
- **An airport's Browse says the map's floor** (`MapboxIndoorViewModel.floorTitles`, #154): where Mapbox draws the
  plan, a row takes the floor of the label of its name within 60 m; the rest of its terminal's rows on the same mapped
  floor follow when at least three matches agree (four in five). Where the terminal is numbered differently
  and a row can't be told, it says no floor.
- **Vacant units** (`OverpassIndoorResponse.Element.isVacant`): `shop=vacant` and rooms named "Empty", "Vacant" or
  "Leerstand" are drawn without a name and aren't listed.
- **Closed terminals** (`CLOSED` in the fetch script): Lima's old terminal is left out.

## 8. Known gaps

- Shops in Japan's stations are mapped mostly as points, and the halls between them hardly at all,
  so Tokyo and Osaka are labels on a plain floor. Shinjuku and Shibuya draw only the buildings that
  have an outline.
- "Browse" names the nearest listed venue, so at Birmingham New Street it says Bullring.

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

## Manhattan subway stations

Data © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright), licensed under the [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/). Retrieved 2026-12-11 through the OSM map API. These links show representative indoor areas for each level. The cells also contain nearby features within the normal query margin.

| Station | Cell | OSM levels | Station area ways |
| --- | --- | --- | --- |
| Canal Street | 6786_-12334 | [−1](https://www.openstreetmap.org/way/905665582), [−2](https://www.openstreetmap.org/way/905665587), [−3](https://www.openstreetmap.org/way/905665583) | 905665582–905665588 |
| Delancey Street–Essex Street | 6786_-12332 | [−1](https://www.openstreetmap.org/way/514021982), [−2](https://www.openstreetmap.org/way/514021979) | 514021979, 514021982 |
| Lexington Avenue–59th Street | 6793_-12328 | [−1](https://www.openstreetmap.org/way/907507584), [−2](https://www.openstreetmap.org/way/907507587), [−4](https://www.openstreetmap.org/way/907507583) | 907507583–907507587 |

The four crossing Lexington Avenue platforms (907507583–907507586) reach about 30 m into the west cell `6793_-12329`. `6793_-12328` already carries them whole, so the west cell is not bundled: a built cell is final for the app, and a partial extract there would hide the rest of that cell (5th Avenue–59th Street and its shops) from R2 and Overpass.

OpenStreetMap has no station building outline (`building=train_station` or `building=transportation`) for Canal Street or Lexington Avenue–59th Street, only platforms and stop areas. Both are listed in `KNOWN_GAPS` in `Scripts/indoor_inventory.py`, so `--check` doesn't fail on them; they show as a directory without a station outline until one is mapped. Delancey Street–Essex Street has one (way 812691071).

These are partial station areas. Level numbers follow the source, including the gap at Lexington Avenue. The 200 m inventory radius is a lookup setting. It does not describe the station boundary. No transfer paths or accessible routes were inferred.

To refresh from current OSM data, run the existing importer with Overture enrichment disabled. It rounds coordinates to six decimal places, prunes unnamed floors and copies core cells into the app bundle.

```sh
python3 Scripts/fetch_indoor_venues.py --refresh --osm-api --no-overture \
  'Canal Street' 'Delancey Street–Essex Street' 'Lexington Avenue–59th Street'
```
