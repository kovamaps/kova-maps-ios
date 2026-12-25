# The Transit map

| Where | Lines and stations | From |
|---|---|---|
| Cities in `Scripts/transit_cities.json` | Every line in the operator's colour, side by side in a shared corridor; stations with line badges; entrances. In the app, so it works offline | `TransitAtlas.bin`: OpenStreetMap, and for New York the operators' own feeds |
| The rest of Florida, and any agency added to our tables | Lines, stations, bus stops with routes | Supabase (below) |
| Everywhere else | Rails, ferries, stations and entrances by kind, without line colours | Mapbox's street tiles |

Bus stops carry their routes in the five boroughs (MTA, in the app) and where our tables have them; elsewhere they are plain, from the tiles. While stops are drawn, VoiceOver reads the nearest 14 to 20 with a known name: "Broadway & W 42 St bus stop, M7, M20".

Bus routes are drawn in the atlas's cities, from `BusAtlas.bin`: each street with a bus on it is one dashed teal line under the rail lines, with the routes on it on a square plate ("M1 · M2 · M3 +5").

`TransitMapModel` picks the source for the camera, `MapboxTransitLayers` draws it as native layers, and `TransitBadge` draws the badges when the map first asks for one. A tap on a station opens its place card.

| Zoom | Appears |
|---|---|
| 7.5 | Lines |
| 11 | Station beads |
| 12.4 to 12.8 | Badges, then names. Neighbourhood names make way for them |
| 13 | Bus routes, their numbers from 13.6 |
| 13.5 | Tram stops |
| 15.4 | Entrances (blue: elevator, ramp or marked step-free) |
| 16 | Bus stops, with names from 16.8 |

## The atlas (Scripts/transit_atlas.py)

```sh
python3 Scripts/transit_atlas_fetch.py DIR     # resumes; run again until nothing is missing
python3 Scripts/transit_atlas.py DIR           # writes Waypoint/Resources/TransitAtlas.bin
cd Scripts && python3 -m unittest test_transit_atlas
```

- **New York:** the subway, Staten Island Railway, LIRR, Metro-North, PATH and NYC Ferry come from their GTFS feeds, colours included. Subway stations are the MTA's list with daytime service (data.ny.gov `39hk-dx4f`), entrances its list of those (`i9wp-a4ja`), without the ones only for leaving. NJ Transit, AirTrain and the other ferries are OpenStreetMap's, NJ Transit in the colours of its own GTFS.
- **Elsewhere:** OpenStreetMap route relations (subway, light rail, monorail, tram, train, ferry), in their `colour` tag. One without wears what its operator is known by (`KNOWN` in the script): the `route_color` of its own timetable feed first, else the colour Wikipedia or Wikidata records for the line or the company. One nobody has given a colour gets a plain one by kind. Long-distance and regional express trains (`service` in OpenStreetMap) and tourist railways are left out. A metro or railway whose two directions run in separate tunnels is one line.
- **One line per colour.** Parallel tracks and variants are merged, and each stretch says how many line widths to the side it is drawn (`side`). The LIRR and NJ Transit become one line where four or more branches run together.
- **Boxes.** A line stops at its city's box. Where two boxes overlap, the city listed first has the ground.
- **What is in it (December 24, 2026):** 156 cities, 34,657 stations, 36,200 entrances, 2.3 MB. Track with a colour of its own: metro 97%, light rail 98%, trams 81%, trains 88%, ferries 27% (77% and 16% before #148). Most ferry operators publish no line colour, and theirs stay plain: Waxholmsbolaget, CGN and the Zürichsee boats, and the sea ferries of Hong Kong, Marseille, Athens and Copenhagen. Metros mostly without one: Medellín, Seville, about half of Ho Chi Minh City.
- To add a city, add its box to `transit_cities.json` and run both scripts.
- **Colours between builds.** `Scripts/transit_recolour.py DIR --fetch` lays the plain lines over OpenStreetMap's routes, read from Postpass (a small download beside Overpass's), and recolours them by the same rules. Checked against full rebuilds of London, San Francisco and Washington: trains came within a point of London and San Francisco, but five points high in Washington (86% against 81%), and two companies newly known on one track were drawn as one until #150: where OpenStreetMap has another company's route beside a line, its colour is now added and the corridor laid out side by side again (116 km, most of it in Sapporo, London, Rome and Naples). A company's house colour beside its own coloured lines is not. The shares above are the recoloured file's.

## Bus routes (Scripts/bus_atlas.py)

```sh
python3 Scripts/bus_atlas.py DIR --fetch       # resumes; writes Waypoint/Resources/BusAtlas.bin
cd Scripts && python3 -m unittest test_bus_atlas test_transit_recolour
```

OpenStreetMap's bus and trolleybus relations in the atlas's 156 cities, read from Postpass: 7.3 MB (14.3 MB before #150), each city unpacked only while the map is over it and closer than 15 km. Coaches, school, night-only and rail-replacement services are left out. A route OpenStreetMap doesn't have isn't drawn.

The file is `KTB2`: an index, then each city as xz. A city's streets are put end to end, so most need no starting point and share the last one's routes, and points are steps on a 2 m grid (no point moves more than 1.6 m). On a Mac, unpacking New York went from 82 to 46 ms and London from 73 to 39 ms. `bus_atlas.py` writes it and `BusCity` reads it; one test fixture is shared by both suites.

© OpenStreetMap contributors, ODbL 1.0; the atlas is offered under the same licence. Nothing in it comes from Apple, Google or Mapbox.

# Transit tables: contract for iOS, Android and web

Agencies outside the atlas come from two tables in Supabase, readable with the anon key (no
sign-in, no RPC).

## Tables (supabase/schema.sql)

`transit_stops`: `agency`, `region`, `agency_name`, `stop_id`, `name`, `latitude`, `longitude`,
`mode` (rail, metro, tram, ferry, bus: the heaviest service calling there), `routes` (JSON
array of route short names, shortest first, at most 12). Unique on `(agency, stop_id)`.

`transit_lines`: `agency`, `region`, `agency_name`, `line_id`, `name`, `long_name`, `color`
("RRGGBB" or null), `mode` (never bus), `path` (`[[longitude, latitude], ...]`, WGS84),
`south`, `west`, `north`, `east`. A route has up to three rows, busiest shape first
(`line_id` ends `:0`, `:1`, `:2`). Unique on `(agency, line_id)`.

`id` and `updated_at` change on every import. Key on the unique pairs if you cache.

## How iOS reads them (Models/TransitNetwork.swift, Services/TransitDirectory.swift)

- Only while the Transit map is on and nothing else (a route, a place card, a category) is up,
  and only outside the New York box.
- Stations and lines: one-degree squares. Stops with `mode=neq.bus` whose latitude and
  longitude fall in the square (limit 1000), and lines whose box overlaps it (limit 200).
  Asked for when the camera is within 250 km.
- Bus stops: 0.02-degree squares, `mode=eq.bus`, only when the camera is within 1.8 km.
- Platforms of one name within 260 m are drawn as one station. Bus stops draw from zoom 16.
- Not where the atlas has a city: only the tables' bus stops are used there.
- Lines use the agency's colour, else a colour by mode.

## Filling them (Scripts/import_gtfs.py, supabase/imports/transit.sql)

1. Add a line to `FEEDS` in the script (agency key, region, name, GTFS zip URL).
2. `python3 Scripts/import_gtfs.py build OUT_DIR`. Use repeatable `--agency KEY` options to
   build selected feeds into a fresh directory. A failed feed gives a nonzero exit status.
3. Copy `OUT_DIR/*.json` into the waypoint-site repo's `transit/` folder and update its
   `index.json`; they are then served at `https://kovamaps.com/transit/<agency>.json`.
4. Run `supabase/imports/transit.sql` in the Supabase SQL editor. The database downloads the
   files itself and replaces each agency's rows.

## What is in it (2026-11-11)

Florida: 23 agencies, 37,341 stops (159 rail, metro, tram or ferry), 32 line shapes. SunRail,
LYNX, HART, PSTA, Miami-Dade Transit, Tri-Rail, Brightline, Broward, Palm Tran, JTA, Miami
Beach, Votran, LeeTran, Manatee, StarMetro, Gainesville RTS, ECAT, Key West, Space Coast,
SunTran, Sunshine Bus, LakeXpress, Collier. GoPasco's feed had no served stops and is not in.

## Boston and Chicago import candidates (2026-11-22)

The official MBTA and CTA feeds build with the existing table schema. These local outputs
have been checked for unique IDs, service modes and geographic bounds.

| Area | Agency | Stop records | Non-bus shapes |
|---|---|---:|---:|
| Boston | MBTA | 7,618 | 85 |
| Chicago | CTA | 10,937 | 23 |

Chicago suburban bus and commuter rail require separate feeds. The counts include platforms
and bus stops, and the shapes are display geometry. The two agency imports are pending deployment.

## Known gaps

- No timetables or live arrivals: stops and lines only. Trip planning still comes from Google.
- Tapping a bus stop or an entrance does nothing yet.
- Bus routes are drawn only in the atlas's cities, and a tap on one does nothing.
- Feeds are snapshots; re-run every few months.
