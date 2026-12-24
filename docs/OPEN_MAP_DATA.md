# Kova open map data expansion

Baseline from Mapbox commit 4562e8fa, using Scripts/indoor_inventory.py. The repository contains 1,249 source cells and 83 bundled cells. The fetch, enrichment, pruning and bundle scripts feed IndoorMapService and IndoorViewModel. Mapbox airport rendering and runtime Apple and Google lookups are separate from our redistributable dataset. Never extract from those services.

| Airport | Cells | Gate records | With a floor, including existing inferences | Levels present |
|---|---:|---:|---:|---|
| JFK | 20 | 132 | 101 | 0–3 |
| LGA | 18 | 79 | 0 | 1–4 |
| EWR | 16 | 80 | 4 | 0–2 |

## Delivery order

1. **JFK, LGA and EWR.** Extend the OSM importer and offline decoder for verified terminal, gate, security and baggage features. Retain source IDs, geometry and explicit levels. Distinguish uncertainty from reported floors. Check the arrival and gate selection behavior on PR #60. Compare counts before and after and test decoding, filtering, deduplication and bundled copies.
2. **NYC shopping venues.** Start with Columbus Circle, Oculus and Hudson Yards (28, 25 and 12 existing shop records). Audit adjoining cells as in PR #70. Add floor-tagged units, named stores and vertical connections only where mapped. Verify the floor selector and store directory agree. Brookfield Place has zero shop records in the inventory and needs a source check before claiming coverage.
3. **Places.** The current indoor tag filter omits opening hours, phone, website and wheelchair information. Preserve validated public business metadata alongside category, index local places for search and expose details without replacing better existing data. Keep unknown accessibility unknown. Test missing or invalid fields, identity, stale records and offline behavior.

## Data policy

- [OpenStreetMap contributors](https://www.openstreetmap.org/copyright) supply geometry and tagged features under [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/). Keep visible attribution, source IDs, extraction date, reproducible processing and share-alike terms for the derived database.
- [Overture Places](https://docs.overturemaps.org/attribution/) can supplement names, categories and contact data. Pin a release, retain source lineage and check provider-specific terms, including CDLA Permissive 2.0, Apache 2.0 and CC0. Include required notices. Do not infer a store floor from latitude and longitude alone.
- No redistributable official JFK, LGA or EWR indoor archive was verified in this survey. Skip airport diagrams, mall directories and IMDF archives without explicit compatible reuse terms. Evaluate government feeds dataset by dataset. Never copy or trace Apple or Google data.
- Ship each phase as a separate Mapbox feature PR with provenance and a gap report. No production writes, migrations or deployment.

## Phase 1 audit, 2026-12-14 UTC

© [OpenStreetMap contributors](https://www.openstreetmap.org/copyright). The derived indoor database in IndoorCells and its bundled copies are offered under [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/), including share-alike. The in-app indoor credits and About notice apply. No third-party basemaps or diagrams were used.

One [BBBike New York extract](https://download.bbbike.org/osm/bbbike/NewYork/NewYork.osm.pbf) downloaded December 14 UTC, listed by BBBike as updated December 12, 2026 at 16:57:54 UTC. SHA-256 was `d128278787dc1de8f9abfad52d2768b3051c610d1239236b9059a5c18e7ae7f1`. This URL rolls forward. The source-cell diff from 4562e8fa to 999c5b3b preserves the imported subset, including OSM element types, IDs and bridge node references.

| Airport | Outlines before → after | Other amenities | Gate records | Explicit gate floors | Added jet bridges | Gate nodes on bridges |
|---|---:|---:|---:|---:|---:|---:|
| JFK | 9 → 10 | 21 → 23 | 132 → 132 | 70 → 70 | 144 | 121 |
| LGA | 9 → 9 | 1 → 3 | 79 → 79 | 0 → 0 | 79 | 79 |
| EWR | 10 → 10 | 0 → 1 | 80 → 80 | 4 → 4 | 119 | 27 |

The first four metrics use the original inventory boxes. The last two include adjoining portions of the same cells at JFK T4, LGA C and EWR A. These wider areas contain 137, 80 and 101 existing gate records. The extract confirmed 127, 80 and 101 of those IDs respectively. Ten older JFK records remain unconfirmed. No new gate IDs were found. A bridge connection requires a shared OSM node ID. Private bridge geometry supplies no public route, floor button or gate floor. The 31 previously inferred JFK levels remain tagged in the source. Swift uses reported gate levels for floor selection, including explicit repeat_on values.

- JFK adds [Terminal 6](https://www.openstreetmap.org/way/1556624971) as an outline only. Its operating status is unverified. The existing [surveyed checkpoint line](https://www.openstreetmap.org/way/1198447252) now retains the description identifying it on level 2. [Indoor pet relief](https://www.openstreetmap.org/node/11009135680) is on level 0.
- LGA adds [two](https://www.openstreetmap.org/node/11059571364) [indoor relief areas](https://www.openstreetmap.org/node/11059585994) on level 1. Gate floors remain unknown.
- EWR adds the [baggage claim point](https://www.openstreetmap.org/node/6991087100) on level 0. No carousel numbers were supplied.
- No additional explicit checkpoint or baggage claim features were verified. Levels in the inventory remain unchanged. Existing multipolygons, legacy records and gate inferences are preserved. A gate record does not establish current flight operations.

### Reproduction

Starting at the baseline with these scripts, install osmium 4.4.0 in a virtual environment and run the following against the pinned extract. The overlay accepts complete ways and points, rounds coordinates to six decimals and merges by OSM type and ID. It leaves existing geometry in place and adds passenger-service tags. Only the affected offline cells need copying.

```sh
python3 Scripts/nyc_airports.py /path/to/NewYork.osm.pbf
python3 Scripts/indoor_inventory.py
python3 Scripts/indoor_inventory.py --check
```

Commit the source cells before generating the UTC build date. Use the core bundle plan to copy differing files and write the empty index, then run `python3 -m unittest discover -s Scripts -p 'test_indoor*.py'`. The build date must follow the latest IndoorCells commit, including after integrating another data branch.

## Speed and red-light cameras, 2026-12-24 (#139)

`Scripts/speed_cameras.py` builds the cameras that ship in the app. Nothing comes from Apple, Google, Waze or Mapbox.

| File | Source | Cameras |
|---|---|---:|
| `Waypoint/Resources/SpeedCameras.bin` | © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright): `highway=speed_camera` nodes and the devices of `type=enforcement` relations. The file is a derived database, offered under [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/) | 70,368 (63,272 speed, 3,735 red light, 2,577 average speed, 784 both) |
| `Waypoint/Resources/NYCEnforcementCameras.json` | NYC Open Data: [Parking Violations](https://data.cityofnewyork.us/d/pvqr-7yc4) (codes 36 and 7) and the [Centerline](https://data.cityofnewyork.us/d/inkn-q76z), with OpenStreetMap's streets (ODbL 1.0) where the Centerline lacks one | 3,120 sites (2,235 speed, 885 red light) |
| `Waypoint/Resources/CityEnforcementCameras.json` (#148, #150) | The cities' and states' own lists: [Chicago speed](https://data.cityofchicago.org/d/4i42-qv3h) and [red light](https://data.cityofchicago.org/d/thvf-6diy) (city terms of use), [Washington DC](https://opendata.dc.gov) (CC BY 4.0), [Toronto](https://open.toronto.ca), [Ottawa](https://open.ottawa.ca), [York Region](https://insights-york.opendata.arcgis.com), [Edmonton](https://data.edmonton.ca/d/7fnd-72gr), [Calgary](https://data.calgary.ca/d/dv2f-necx) (each one's open licence), [Québec](https://www.donneesquebec.ca) (CC BY 4.0), [Baltimore](https://data.baltimorecity.gov), [Arlington](https://data.arlingtonva.us), [Tacoma](https://data.tacoma.gov) (their open data portals), [Canberra](https://www.data.act.gov.au/d/426s-vdu4) and [New South Wales](https://opendata.transport.nsw.gov.au/data/dataset/fixed-speed-cameras) (CC BY 4.0), [Hong Kong](https://data.gov.hk) (DATA.GOV.HK terms) | 2,160 (Chicago 626, Toronto 295, Washington 283, Hong Kong 222, Baltimore 205, New South Wales 126, Ottawa 86, Edmonton 69, Calgary 57, York Region 55, Arlington 54, Canberra 30, Québec 30, Tacoma 22) |
| `Waypoint/Resources/CountryEnforcementCameras.bin` (#150) | Two national police lists: [South Korea](https://www.data.go.kr/data/15028200/standard.do) (no limits on reuse) and [Taiwan](https://data.gov.tw/license) (Open Government Data License 1.0). In the first file's format, 649 KB | 32,431 (South Korea 30,533, Taiwan 1,898) |

- **New York City** publishes no list of its cameras, and OSM has 82. Every ticket a camera issues names its site, so sites come from the tickets: only counts per site are downloaded, never a ticket, plate or person. A site needs 20 tickets and a recent one.
- **Placement** is the named corner, not the pole. Against the 82 cameras OSM maps there, the median distance is about 50 m and most are within 160 m.
- **Total:** 108,079 records in the four files. That is not 108,079 devices: Chicago's list has a row for each way a camera watches, and some cameras are in both OpenStreetMap and a city's list. The app shows those once.
- **City lists** give positions, so nothing is looked up. Toronto's speed cameras are left out (illegal in Ontario since November 2025), Edmonton's and Calgary's watch only the light (Alberta, April 2025), and Canberra's mobile vans and Québec's mobile radars are not at a place. South Korea's bus-lane and parking cameras are left out. The direction is the one the text names ("ne/b", "SEB", "EASTBOUND", "nord-est"), never an address's quadrant; Toronto and York Region name none, and Canberra only six of its 30, so the rest warn all round.
- **Left out by law:** 15,140 OSM cameras in countries where warning drivers is illegal, read from `CameraWarningRegion.swift`, so the file never holds them.
- The live lookups (OSM around the car, and Kova's `cameras_in_box` feed) still run on a drive and add to these.

### Gaps

- 21 NYC sites are left out (57 before #150): their ticket names streets that meet nowhere, meet twice, or aren't a street ("Aviator Sports Comp"). A name is tried in the Centerline, then in OpenStreetMap, then in the boroughs next door, and is read by likeness only where a single corner fits. The last try takes corners up to 175 m short of meeting, so those pins can be a block off.
- **Direction (#152):** every NYC site names the traffic it watches, and every one shipped has that direction. Where the corner lies on the other carriageway, or the street leans more than 60° from the ticket's word, the direction is that of the street's own lines within 40 m. Five sites whose street doesn't run the way the ticket says are left out rather than warned about all round.
- Victoria's and British Columbia's published camera lists have no coordinates, so neither is used. OSM has cameras in both.
- **Misplaced rows:** the national lists are typed in by hand, and 283 of South Korea's 44,933 rows and 8 of Taiwan's 1,909 lie far from the rest of their district or from the neighbouring kilometre posts of their freeway (National Freeway 1's km 279 was in central Taipei). They are left out. A smaller mistake can't be told.
- South Korea's list has no direction, so its cameras warn both ways.
- OSM coverage is only as good as its mappers. A camera mapped solely as a relation with no device has no position and is left out.
- The files are as old as the last build. Rebuild them before a release.

### Reproduction

```sh
python3 Scripts/speed_cameras.py --inputs DIR --fetch    # DIR is an empty directory outside the repo
python3 Scripts/speed_cameras.py --inputs DIR --cities   # only New York and the other cities, when Overpass is down
cd Scripts && python3 -m unittest test_speed_cameras
```

## NYC airports sync, 2026-12-22 (#129)

Phase 1 only ever added to JFK, LGA and EWR. `Scripts/nyc_airport_sync.py` brings the same cells in step with one dated OpenStreetMap snapshot: it adds, refreshes and retires. © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright), [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/), as above. Nothing comes from Mapbox, Apple, Google or an airport diagram.

| Airport | Overpass data as of (UTC) | SHA-256 of the reply |
|---|---|---|
| JFK | 2026-12-22 21:59:33 | `0564ed0b10e8d8fd36868d58f75986d8e407d065d23592e49a3473f7e17d3d82` |
| LGA | 2026-12-22 22:01:34 | `1e768b9f7801c1bbad6010eace6646349e468f7b3993d2b1e904438e98133644` |
| EWR | 2026-12-22 22:00:36 | `0c8703c5e8f9756adfd81a892ab83897c3bdb4472434f309152b14c6426240dd` |

Counts are unique elements in the cells the airport's box touches, adjoining portions included.

| Airport | Gates before → after | With a floor OSM reports | Inferred floors | Jet bridges | Places with no floor, new | Of those: food / shops / restrooms | Terminal bus stops, new |
|---|---:|---:|---:|---:|---:|---:|---:|
| JFK | 137 → 127 | 75 | 31 | 144 | 109 | 40 / 46 / 12 | 0 |
| LGA | 80 → 80 | 0 | 0 | 79 | 82 | 31 / 23 / 18 | 3 |
| EWR | 101 → 101 | 25 | 0 | 119 | 165 | 74 / 65 / 15 | 3 |

- **Places with no floor.** Most eateries, shops and restrooms in these terminals are mapped as points with no `level`, and the importer dropped them. One that is public, and stands inside the outline of a terminal in use, is kept as `within:terminal=<the outline's name>`. No floor is guessed for it. The app lists it in the airport's directory under its terminal, without a level, and never draws it on a floor.
- **JFK Terminal 7 is retired.** OSM deleted its ten gates, walkways, pick-up curbs, AirTrain stop and the Blue Parking lot, and its building is now `building=disused`. `nyc_airport_sync.py retired DIR` asks the OSM API what became of every element dropped (49 at JFK, none at LGA or EWR): each was deleted or no longer carries the tags we use.
- **JFK Terminal 4's outline** is now [relation 22764807](https://www.openstreetmap.org/relation/22764807) in place of way 284907688, and the Terminal 1, 5/6 and 8 AirTrain stops are the station buildings.
- **Transit.** AirTrain and rail stations carry their `network`. A terminal's own bus stops carry the routes OSM lists (`route_ref`). LGA's Terminal B stop and Newark's three list none.
- `indoor_prune.py` then drops 47 stairs and lifts at Newark's Terminal B: they would have given the floor button floors with no named place on them.

### Gaps

- OSM has one security checkpoint at JFK, none at LGA or EWR, and one baggage claim at EWR alone. The checkpoints and carousels on the map come from Mapbox's floor plans, drawn live and never copied here.
- No LGA gate has a floor in OSM. The directory shows no level for them.
- Terminals 4 and 5 at JFK have most places on mapped floors already (hence only 9 and 7 with none). The New Terminal 1 has no interior mapped.
- A record says someone mapped a place, not that it is open today.

### Reproduction

```sh
python3 Scripts/nyc_airport_sync.py fetch DIR            # one Overpass reply per airport; a mirror over 2 days behind is refused
python3 Scripts/nyc_airport_sync.py sync DIR --dry-run
python3 Scripts/nyc_airport_sync.py retired DIR          # before syncing: what became of the elements it drops
python3 Scripts/nyc_airport_sync.py sync DIR
python3 Scripts/indoor_prune.py
python3 Scripts/indoor_inventory.py --check
git commit IndoorCells                                   # the bundle's date is this commit's
python3 Scripts/indoor_bundle_core.py
```

The sync refuses an incomplete Overpass reply, and one that would retire more than a third of an airport. An element that moved is put in the cells it reaches now and taken out of the ones it left.

A general `fetch_indoor_venues.py` refresh of these cells drops the `within:terminal` places and bus stops: run the sync after it. The cells here ship in the app's bundle; publishing them to the CDN (`publish_indoor.py`) is a separate, production step and has not been run.
