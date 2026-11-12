# Speed limits in our database: contract for iOS, Android and web

Table `public.speed_limit_segments` (supabase/schema.sql), readable with the anon key.

| Column | Meaning |
|---|---|
| `region` | State code, `FL` so far |
| `source`, `source_id` | Where the row came from; unique together. Key on these if you cache (`id` and `updated_at` change on re-import) |
| `mph` | Posted limit in miles per hour, 5 to 90 |
| `road`, `county` | Names as the source gives them; may be null |
| `path` | `[[longitude, latitude], ...]`, WGS84, 5 decimals, one open line |
| `south`, `west`, `north`, `east` | The path's bounding box |
| `authoritative` | `true` for the state's own record of the posted limit; `false` for county and city street layers, which are a routing estimate of it |

## Reading it

Use the function, not the table, for anything map- or route-sized:

`POST /rest/v1/rpc/speed_limits_in_box` with JSON
`{"p_south":..,"p_west":..,"p_north":..,"p_east":..,"p_max":6000}` and the usual `apikey` and
`Authorization: Bearer` headers. It returns one JSON array of
`{"mph", "path", "authoritative"}` for every road whose box overlaps yours, authoritative rows
first, capped at `p_max` (8,000 at most). A reply with exactly `p_max` entries is a prefix:
ask for a smaller box.

A plain table read still works but stops at 1,000 rows, and a 2 km square of Miami holds
about 900 roads.

## How iOS uses it (Services/SpeedLimitService.swift)

- Only inside the Florida box (`ServiceRegion.isWithinFlorida`).
- Along a route: the bounding box of each batch of four 0.01-degree tiles, padded 0.002.
- With no route: a 0.0006-degree box around the car; nearest road within 40 m, an
  authoritative one preferred.
- Authoritative rows outrank OpenStreetMap; the others rank with it. Route-specific Mapbox
  limits are a separate source.

## What is in it (2026-11-11): 242,735 roads, 117 MB

| `source` | Rows | Authoritative | From |
|---|---|---|---|
| `fdot-maxspeed` | 15,803 | yes | Florida DOT, state roads in all 67 counties |
| `orlando-streets` | 61,104 | no | City of Orlando street layer (Orange County) |
| `seminole-streets` | 28,517 | no | Seminole County streets |
| `tampa-centerline` | 20,847 | no | City of Tampa road centreline |
| `miamidade-streets` | 116,464 | no | Miami-Dade County street network |

Imports: supabase/imports/fdot_speed_limits.sql and supabase/imports/local_speed_limits.sql.

## Keeping it fast

App requests are cut off by the database after 3 seconds. The table is kept physically ordered
by place (`cluster ... using speed_limit_segments_overlap`), so a city square is a few dozen
disk pages rather than one page per road. Measured 2026-11-11 after ordering, on squares never
asked for before: a 4 km square of Tampa (about 2,600 roads, 259 KB) in 1.2 s, Miami Beach
1.1 s, Kendall 1.1 s, Sanford 0.9 s; a single-point lookup 0.7 s. Before ordering, a cold
Orlando square timed out once and then took 3.7 s. **Re-run the cluster step after every
import** (it is at the bottom of supabase/imports/local_speed_limits.sql); new rows are not
kept in order automatically.

## Known gaps

- No county layer found yet for Osceola (Kissimmee) or an official one for Jacksonville.
  Hillsborough County outside Tampa only publishes an estimated speed, so it is left out.
- County values are what the county's own street file says, mostly the 25 or 30 mph default
  for residential streets. They were not checked against signs.
- Snapshots: re-run the imports every few months.
- The free database tier allows 500 MB; the whole database is at 139 MB.
