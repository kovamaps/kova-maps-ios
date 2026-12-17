# NYC mall floors, phase 2

© [OpenStreetMap contributors](https://www.openstreetmap.org/copyright). The derived database in IndoorCells and the bundled copies are available under [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/), including share-alike. The indoor controls credit contributors and About lists the database licence.

The [BBBike New York extract](https://download.bbbike.org/osm/bbbike/NewYork/NewYork.osm.pbf) was downloaded 2026-12-14 UTC with Last-Modified 2026-12-12 16:57:54 UTC and SHA-256
`d128278787dc1de8f9abfad52d2768b3051c610d1239236b9059a5c18e7ae7f1`.
The URL changes over time. The diff from 4562e8fa to 987b5b3e preserves the subset with OSM element types and IDs. No traced plans, proprietary map data or external directories were used.

## Coverage

Counts deduplicate by OSM type and ID across cells. Shop records include named repair kiosks. Explicit means a mapped level or repeat_on without level:source or level:inferred. Food counts are separate. No new floors were inferred.

| Area | Explicit shops before → after | Inferred shops before → after | Food before → after | Stairs and lifts before → after |
|---|---:|---:|---:|---:|
| Columbus Circle | 28 → 28 | 0 → 0 | 6 → 6 | 17 → 17 |
| Oculus | 25 → 25 | 0 → 0 | 1 → 1 | 9 → 9 |
| Hudson Yards | 9 → 9 | 3 → 3 | 6 → 6 | 1 → 1 |
| Brookfield Place | 0 → 0 | 0 → 0 | 14 → 14 | 0 → 0 |
| Atlantic Terminal | 1 → 1 | 0 → 0 | 2 → 2 | 50 → 51 |
| Staten Island Mall | 172 → 175 | 0 → 0 | 33 → 33 | 12 → 12 |
| City Point | 0 → 9 | 0 → 0 | 0 → 4 | 0 → 0 |
| Queens Place | 0 → 3 | 0 → 0 | 0 → 0 | 0 → 0 |

The first five rows use the existing inventory radii, which can include neighboring buildings and transit. Staten Island uses the new four-cell mall box for both snapshots. City Point and Queens Place use point containment in their respective outlines. These are mapped records, without verification of current occupancy. Brookfield's nearby food points do not establish a mall plan. Hudson Yards retains three earlier address-based levels.

- [City Point](https://www.openstreetmap.org/way/1144377891) has 13 named points on levels −1, 0, 1 and 3, including [House of Wax](https://www.openstreetmap.org/node/6680633193) on 3. [Queens Place](https://www.openstreetmap.org/way/280494570) has DSW, Macy’s and Target on −1, 0 and 2. Both have building outlines and no mapped unit polygons or connecting stairs inside. The selector skips gaps. Queens Place qualifies below the normal eight-feature threshold only with named shops on three distinct single levels. Nearby Queens Center had just one qualifying food point inside its outline.
- Staten Island's west and north boundaries cross ways 246241924, 246241940 and 246242250. The old cell margin already held the units. Three additional cells cover the footprint from adjoining camera positions. Repair nodes 9057614848, 9057614903 and 9057614915 are tagged indoor=yes, craft=electronics_repair and level=0. The two Shatter Case points are over 40 m apart.
- [Atlantic Terminal elevator EL301](https://www.openstreetmap.org/way/510502320) spans −1 and 0. Existing steps retain conveying tags in the Columbus Circle, lower Manhattan, Hudson Yards and Staten Island cells. These include transit escalators. They supply neither additional floor buttons nor routing guarantees.

## Reproduction

Use the phase scripts with IndoorCells at 4562e8fa in a clean checkout. Install osmium 4.4.0 in a virtual environment and verify the extract checksum. The importer resolves member ways, rounds coordinates to six decimals and fills five new cells with the regular indoor and landside filters. It preserves existing records and reuses overlapping copies, adding mapped lifts, repair points and conveying tags.

```sh
python3 Scripts/nyc_malls.py /path/to/NewYork.osm.pbf
python3 Scripts/indoor_inventory.py --check
git add IndoorCells
git commit -m 'Import NYC mall cells'
python3 Scripts/indoor_bundle_core.py
python3 -m unittest discover -s Scripts -p 'test_indoor*.py'
```

The generated empty-cell index uses the last source commit's UTC date. Regenerate after combining branches that change IndoorCells. Run NYCMallTests in WaypointTests for the Swift decoder, venue outlines, floor selector and directory.
