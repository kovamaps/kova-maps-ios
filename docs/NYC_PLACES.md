# Offline NYC places

[© OpenStreetMap contributors](https://www.openstreetmap.org/copyright). The derived database [NYCPlaces-full.sqlite](../data/NYCPlaces-full.sqlite), and the copy the app ships without the per-place source records, [NYCPlaces.sqlite](../Waypoint/NYCPlaces.sqlite), are available under [ODbL 1.0](https://opendatacommons.org/licenses/odbl/1-0/), including attribution and share-alike. Each original row's source is its OSM type and ID, for example [node/6680633193](https://www.openstreetmap.org/node/6680633193). The offline search list and local cards link to the copyright notice. Settings → About → Acknowledgements → OpenStreetMap names NYCPlaces.sqlite as a derivative database (ODbL 4.3) and offers the bundled file itself through the share sheet (ODbL 4.6).

[BBBike New York](https://download.bbbike.org/osm/bbbike/NewYork/NewYork.osm.pbf) was downloaded December 14, 2026 UTC, listed as updated December 12 at 16:57:54 UTC. The rolling URL changes. Keep the matching snapshot for regeneration. SHA-256 is `d128278787dc1de8f9abfad52d2768b3051c610d1239236b9059a5c18e7ae7f1`. The listed update date is stored as `PRAGMA user_version` (`20261212`), and the card's attribution line ("© OpenStreetMap contributors · ODbL · Dec 2026") reads its month and year from there.

## OSM baseline

All 43,119 distinct source IDs have a name and one of 74 categories. Counts are mapped records, including possible separate representations of one business.

| Borough | Places | Hours | Phone | Website | Wheelchair |
| --- | ---: | ---: | ---: | ---: | ---: |
| Brooklyn | 12,817 | 6,477 | 7,560 | 5,099 | 1,563 |
| Manhattan | 15,508 | 7,800 | 8,318 | 8,144 | 2,678 |
| Queens | 10,225 | 3,195 | 4,026 | 2,631 | 853 |
| Staten Island | 2,909 | 391 | 484 | 527 | 119 |
| The Bronx | 1,660 | 404 | 493 | 520 | 77 |
| Total | 43,119 | 18,267 | 20,881 | 16,921 | 5,290 |

There are 30 malls and 17 terminals. JFK vicinity has 163 records (40.634–40.657 N, 73.765–73.798 W), LaGuardia 93 (40.765–40.782 N, 73.855–73.890 W). These boxes may include neighbors. Try JFK, LGA, Queens Place, Westfield World Trade Center or House of Wax. Newark falls outside NYC.

Only named, allowlisted nodes, closed ways and mall multipolygon relations qualify. Representative points use OSM borough boundaries from relations 8398124, 9691750, 9691819, 9691916 and 9691948. The OSM pass omits addresses, levels and private contact lookups. Public phone tags are normalized to North American numbers. Website checks cover HTTP(S) syntax and DNS-style hosts, without visiting sites or verifying ownership. Hours are verbatim OSM schedules. No current open status is calculated. Wheelchair values include yes (4,078), limited (502), no (689), designated (21) and unknown (37,829). Listings and contacts can be stale or incorrect.

The read-only SQLite FTS5 index runs on an actor after typing pauses. It searches token prefixes across name, category, borough and airport code, ranks exact names and codes then borough and proximity, and reads up to 24 candidates for six results. Coincident same-name/category copies are suppressed. Online completions remain first and separate because their coordinates are unavailable before resolution. Local selections carry their own snapshot into details. Saved places and recents retain the existing coordinate-based reopening behavior. Category browse remains online.

## Overture and Foursquare

Kova filtered and combined [Overture Maps Places](https://docs.overturemaps.org/attribution/) release 2026-11-18.0 with the OSM snapshot. Copyright 2026 Foursquare Labs, Inc. All rights reserved. Overture transformed Foursquare OS Places to its schema. Kova selected public-facing categories, normalized names for matching, mapped categories, rounded coordinates, validated contacts and filled missing values. See the [Foursquare notice](../Waypoint/Resources/Licences/Foursquare-NOTICE.txt) from [Foursquare](https://opensource.foursquare.com/places-notice-txt/), [Apache 2.0](../Waypoint/Resources/Licences/Apache-2.0.txt) for Foursquare, CC0 1.0 for AllThePlaces and [CDLA Permissive 2.0](../Waypoint/Resources/Licences/CDLA-Permissive-2.0.txt) for the other Overture contributors below. The combined database ships under ODbL. The app includes the notices in its data licences screen.

The [direct Foursquare dataset](https://huggingface.co/datasets/foursquare/fsq-os-places) advertised automatic gating. An anonymous range request for release/dt=2026-11-17/places/parquet/places_000099.parquet returned HTTP 401 requiring authentication and access. The [former S3 bucket](https://fsq-os-places-us-east-1.s3.amazonaws.com/?list-type=2) listed only LICENSE.txt and NOTICE.txt. No direct feed was imported. Foursquare rows below are a disjoint subset of Overture identified by the root dataset and upstream ID.

DuckDB scanned the public Parquet files with a bounding box, followed by exact borough containment. Only open records with confidence at least 0.8, a supported category, an identifiable root and recognized licenses qualify. Exclude explicit private or closed names and unsupported property overrides. Status, coordinates and public access can still be wrong. No address, email or social profiles are shipped.

Process descending confidence then GERS ID. Within 80 m, require a unique candidate with the same normalized name and either the same phone or the same category within 30 m. Conflicting phones and ambiguous nearby names are skipped. Distinct spellings and misplaced pins can leave duplicates. Existing values always win. Overture has no hours field in this release.

The app never reads the source records, so they are only in the full database (44 MB); the app's copy (21 MB) drops the `contributions` table and holds the same places. In the full database, places.source is the stable OSM ID or overture/ plus GERS ID. Join contributions.place_id to places.source. Each contribution stores GERS, root dataset, upstream ID, version, license, original category and comma-separated fields supplied. Empty fields mean a match with no changes. Other populated fields on OSM rows come from that OSM object. Borough is derived from the selected point and OSM boundaries. snapshots records the OSM SHA-256 and Overture release. Metadata for confidence and status is used only for filtering.


## Combined coverage

| Index | Places | Hours | Phone | Website | Any of the three |
| --- | ---: | ---: | ---: | ---: | ---: |
| OSM baseline | 43,119 | 18,267 | 20,881 | 16,921 | 27,507 |
| Combined | 103,243 | 18,267 | 76,968 | 65,060 | 85,166 |

Matches count source records linked to existing places, including earlier additions. Filled counts matches contributing at least one missing contact. Phone and website columns count fills only. The last two columns restrict matches and fills to the original 43,119 rows. Foursquare's source version is 2026-04-14.

| Overture contributor | Added | Matched | Filled | Phone | Website | OSM matches | OSM filled |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| AllThePlaces | 431 | 44 | 10 | 0 | 10 | 40 | 10 |
| Birdeye | 3 | 0 | 0 | 0 | 0 | 0 | 0 |
| BrightQuery | 14,323 | 1,224 | 456 | 277 | 319 | 1,203 | 456 |
| DAC | 117 | 99 | 18 | 16 | 17 | 99 | 18 |
| Foursquare | 8,577 | 454 | 218 | 119 | 176 | 448 | 218 |
| Microsoft | 6,856 | 491 | 229 | 129 | 197 | 484 | 228 |
| OpenTravel | 12 | 2 | 0 | 0 | 0 | 2 | 0 |
| PinMeTo | 4 | 1 | 1 | 0 | 1 | 1 | 1 |
| RenderSEO | 4 | 1 | 0 | 0 | 0 | 1 | 0 |
| Uberall | 147 | 2 | 1 | 1 | 0 | 2 | 1 |
| meta | 29,650 | 8,188 | 3,119 | 2,057 | 2,322 | 8,153 | 3,113 |
| Total | 60,124 | 10,506 | 4,052 | 2,599 | 3,042 | 10,433 | 4,045 |

## Follow-up

Only mall multipolygon relations are imported. Parks, museums and other venues mapped as multipolygon relations (for example large parks split into several outer ways) are missing and should be added in a later rebuild.

## Rebuild

From the repository root with Python 3.9 and SQLite with FTS5, run in a virtual environment.

```sh
python -m pip install osmium==4.4.0 shapely==2.0.7 duckdb==1.4.5
python Scripts/nyc_places.py /path/to/NewYork.osm.pbf
python Scripts/conflate_places.py /path/to/NewYork.osm.pbf
python -m unittest discover -s Scripts -p 'test_*places.py'
sqlite3 data/NYCPlaces-full.sqlite 'PRAGMA integrity_check; PRAGMA user_version; SELECT borough,count(*),count(hours),count(phone),count(website),count(chair) FROM places GROUP BY borough;'
```

Run both passes in order. They write the full database, and the second then writes the app's copy (`python Scripts/conflate_places.py --app-copy` redoes just that). Commit both files. The second pass reads S3 anonymously with DuckDB httpfs. An optional second argument accepts a local Parquet extract of the same release and bounding box with the original columns except geometry. Keep a copy because older releases expire. To reuse the merger, pass City the prepared area polygons, OSM snapshot digest and bounding box, and provide a fresh v1 index. Contact validation assumes North American numbers.

Generate the Xcode project with XcodeGen and run NYCPlacesTests in WaypointTests. The index ships as an app resource and needs no server or migration.
