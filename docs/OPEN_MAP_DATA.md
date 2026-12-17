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
