# Transit data outside New York: contract for iOS, Android and web

New York's subway and buses ship inside the iOS app from the MTA's own data. Everywhere else
comes from two tables in Supabase, readable with the anon key (no sign-in, no RPC).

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
  Asked for when the camera is within 250 km; stations drawn within 60 km, names within 30 km.
- Bus stops: 0.02-degree squares, `mode=eq.bus`, only when the camera is within 1.8 km.
- At most 24 stations and 14 to 20 bus stops are drawn, nearest the map centre first.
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
- Tapping a stop does nothing yet.
- Bus routes are not drawn as lines.
- Feeds are snapshots; re-run every few months.
