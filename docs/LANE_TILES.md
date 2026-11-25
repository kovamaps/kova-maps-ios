# Lane tiles: OpenStreetMap turn:lanes as static map tiles

Lane arrows come from Mapbox first. For a named turn, OpenStreetMap is the fallback, which the
app fetches today from the free Overpass server, one request per junction
(`LaneGuidanceService.fetch`). The lane tiles hold the same data for whole states as plain
files, so one download answers every junction in a 2 km square, with no shared server to time
out. They are built by `supabase/imports/lanes_tile.py`.

Status (2026-11-24): **live** for New York, Florida and New Jersey, built from Geofabrik's
2026-11-23 extracts (generation `g20261124T042215Z-688fd4`, 139,816 tagged ways in 10,073 tiles,
23.0 MB; `fresh_until` 2027-01-07). New Jersey adds 19,680 tagged ways and 7,179 covered tiles;
its boundary with New York through the Hudson and the harbour is still a strip of uncovered tiles
(a tile is covered only inside one extract's boundary), so Overpass answers there.
**Built, not yet published** (2026-11-25, branch `data/ri-ma`): generation
`g20261125T042530Z-7c6906` from Geofabrik's 2026-11-24 extracts adds Rhode Island and
Massachusetts: 148,732 tagged ways in 11,340 tiles (24.8 MB, `fresh_until` 2027-01-08).
Rhode Island: 1,365 tagged ways, 1,386 covered tiles; Massachusetts: 7,511 and 16,350. Motorway
exits passing the app's checks: RI 86%, MA 61%; signals 20% and 25%. Upload needs the R2
credentials (`R2_ACCOUNT`, `R2_BUCKET`, `R2_KEY_ID`, `R2_SECRET`); it must go up before
2027-01-01 (upload refuses a build with under 7 days of trust left).
The iOS reader uses published tiles for usable lane rows and falls back to Overpass when
a tile has no usable row. Tile-derived answers stay out of the persisted junction cache. The
figures and examples below come from the earlier NY and FL build (2026-11-22, not published).

## Where they live

| Key | What | Cache |
|---|---|---|
| `lanes/v1/manifest.json` | The live generation: what was built, which tiles are covered, which have a file | 1 hour |
| `lanes/v1/<generation>/14/<x>/<y>.json` | One zoom-14 Web Mercator tile, the same grid as `trees/v1` and `buildings/v1` | 1 year, immutable |

Everything is in the R2 bucket, served at `https://tiles.kovamaps.com/`.

A generation's tiles never change once uploaded. A rebuild is a new generation, and the
manifest switching over is what makes it live. A reader holding an older manifest keeps reading
that manifest's own tiles, which stay up for at least two days after they stop being live (see
`--prune`). So a manifest used within the rules below never points at tiles from another build.

## Reading: the manifest decides

Rules for a reader:
1. **Format:** use the manifest only when `format` is 2. For any other value, or a manifest that
   fails to load, treat every tile as not covered and ask Overpass. A change that old readers
   could misread moves to `lanes/v2/` instead.
2. **Freshness:** after `fresh_until` (45 days after the oldest extract), treat every tile as not
   covered. Every answer taken from the tiles is stored for no longer than its manifest's
   `fresh_until`, rather than the usual 30 days. That includes a lane value (even one `parse`
   draws nothing from), a covered tile with no file, and a tile whose ways give `approachLanes`
   nothing.
3. **Age:** fetch the manifest again at least every hour, and never use one more than a day
   old. A recipe that does not depend on what URLSession's cache does:
   - **Request:** make the request with `.reloadIgnoringLocalCacheData`. Send your own
     `If-None-Match` with the ETag you hold, so an unchanged manifest costs a 304.
   - **On a 200 or a 304:** both validate the manifest you hold (a 304 means it is still the
     live one). Record its validation time as the device's clock when the response arrived,
     minus the response's `Age` header (0 if absent).
   - **"More than a day old":** measured on the device's clock against that recorded time, so
     both ends use one clock.
   - **No response:** a request that fails validates nothing, and the earlier time stands.

   Prune keeps a replaced generation's tiles for two days after it stops being live, so this
   leaves at least a day to spare. A device clock that is wrong can only make the reader hold a
   manifest too long, and then meet tile failures (rule 4), or drop it too soon. Neither ever
   gives a false "no lanes".
4. **A tile that fails:** a fetch that fails, returns 404, does not parse, or whose `x` and `y`
   are not the tile asked for (a captive portal's page, say) is a failure. Fetch the manifest
   again, then retry. If it still fails, ask Overpass. A failure is never stored as "no lanes".
5. **Stored answers belong to their generation.** Keep the generation and its `fresh_until` with
   every answer stored from the tiles. When a new manifest names another generation, drop those
   answers, so a refresh that adds lanes is seen at once. While no manifest can be fetched
   (offline), stored answers stay usable up to their `fresh_until` (rule 2). Only tiles not yet
   fetched wait for a manifest.

Readers ignore keys they do not know. An uploaded manifest also carries `retired` (see
`upload`), which readers do not need.

```json
{"format":2,"generation":"g20261123T005328Z-f973af","built":"2026-11-23T00:53:28Z","fresh_until":"2027-01-05T21:20:51Z",
 "tiles":"lanes/v1/g20261123T005328Z-f973af/14/{x}/{y}.json","tile_count":8039,"content_sha256":"01f2f5bb…",
 "sources":[{"name":"new-york","file":"new-york-latest.osm.pbf","timestamp":"2026-11-21T21:20:51Z",
             "sha256":"a528…","md5_checked":true,"boundary_sha256":"7e32…",
             "header_box":[-79.82402,40.439216,-71.660801,45.07133],
             "tagged_ways":33637,
             "skipped_incomplete_ways":0,"covered_tiles":44322}, …],
 "covered":{"6156":[[4825,4895]], …},
 "populated":{…}}
```

`covered` and `populated` list tiles row by row (`y`) as runs of `x`, both ends included. The
tile a junction is in, at zoom 14 (n = 2¹⁴):
`x = floor((lon + 180) / 360 · n)`, and
`y = floor((1 − asinh(tan(lat)) / π) / 2 · n)`, with `lat` in radians inside `tan` and clamped
to ±85.0511° first. This is the usual Web Mercator tile, as `tx` and `ty` in the script
compute it.

| In `covered` | In `populated` | Meaning |
|---|---|---|
| yes | yes | Fetch `tiles` with `{x}`, `{y}` filled in, and use its ways. A fetch that fails or returns 404 is a failure (rule 4) |
| yes | no | No tagged way within 30 m of any junction in this tile. A real "no OSM lanes" answer, with no download needed. The app can store it as it stores an empty Overpass answer, up to `fresh_until` (rule 2) |
| no | either | This build says nothing about the tile. Ask Overpass as today |

A tile is **covered** when it lies wholly inside the boundary of a built extract, with 40 m to
spare all round. Holes in the boundary (`!` sections of the `.poly` file) are left out. This
rests on how Geofabrik cuts extracts. Geofabrik's
[technical notes](https://download.geofabrik.de/technical.html) say the `.poly` files "reflect
the exact clipping boundary that we use", and that "the Osmium extract function that we use
keeps ways … that cross an extract border complete". So a way with a node inside the boundary
is in the extract, whole.

One case can leave a way out: a way with a single segment that clips the tip of a boundary
corner pointing outward (a convex corner), with both of its nodes outside. A junction in a
covered tile is at least 40 m inside and the app's query reaches 30 m, so such a segment needs
to come only 10 m inside. At a right-angled corner, a segment of about 53 m does that. Overpass
would return that way and the tile would not. **It cannot change the lanes the app picks,
though.** `approachLanes` only takes a way with a node within 8 m of the junction, and that node
is at least 32 m inside the boundary, so any way it could pick is in the extract, whole.

Some extracts are not trusted to say "no lanes" anywhere, so none of their tiles is covered.
Their tiles are still written, and the app asks Overpass there. There were none in this build.
- An extract with a tagged way that has a node missing. That way is skipped rather than cut
  short, and it could run anywhere.
- An extract with no box in its header.
- An extract without Geofabrik's published `.md5` beside it to check it against.
- An extract with no tagged ways at all.

Where two extracts disagree about a shared way, the tiles within 40 m of either copy are not
covered either (see the build notes).

These checks catch a wrong, damaged or swapped extract. What they rest on is the file being
Geofabrik's own, as its md5 shows, and the boundary being the one Geofabrik clipped it with. An
extract cut down by hand, published with a matching md5 of its own, would not be caught. Build
only from files downloaded from Geofabrik.

**Tiles on a boundary are never covered, even with both sides built.** A tile is covered only
when it lies wholly inside one extract's boundary. These tiles fall back to Overpass. Geofabrik's
New York boundary follows the state line through the Hudson and the harbour, so this includes
some busy places. In this build, 71 tiles have a file but are not covered.

| Covered | On the boundary, not covered | Not built |
|---|---|---|
| Midtown Manhattan, Staten Island, Buffalo, Orlando, Miami, Pensacola, Key West | Battery Park and Wall Street, Washington Heights at the George Washington Bridge, Yonkers, Port Chester | Jersey City, Atlanta, Mobile |

## Tile format

The tile 4824/6157, Midtown Manhattan, holds this way among others:

```json
{"x":4824,"y":6157,"w":[ …,
  {"id":5671181,"t":{"highway":"secondary","oneway":"yes","turn:lanes":"||right"},
   "g":[-739859694,407515125,-954,416,-2022,883,-1320,576]}, … ]}
```

| Field | Meaning |
|---|---|
| `x`, `y` | The tile |
| `w` | The tagged ways, sorted by `id` |
| `w[].id` | OSM way id |
| `w[].t` | The way's `turn:lanes*` tags, plus `highway` and `oneway`, exactly as OSM writes them. At least one `turn:lanes*` value is not empty. `highway` is absent if the way has none; Overpass returns such ways too |
| `w[].g` | The whole way, every node in order, in OSM's own unit of 1e-7 degrees. The first pair is absolute (longitude, latitude). Each later pair is the change from the one before: keep a running sum and divide by 10⁷. The example above decodes to four nodes, starting at (−73.9859694, 40.7515125) |

**Coordinates are exact.** They are the values OSM stores for that version of the way, so
`approachLanes`' 8 m and 25 m tests come out the same as on Overpass's answer for the same
data. (The claim throughout is about the lanes `approachLanes` picks, not about matching
Overpass's raw answer way for way.)

**Ways are never cut at the tile edge.** `approachLanes` decides whether a way is the road into
a junction by which end of it is nearest, so a way cut at the edge would seem to end there.

## Reading a tile in place of Overpass

1. Take the tile the junction is in. A way is written into every tile within 40 m of one of its
   segments (each segment's box, padded, so a tile can also hold ways a little farther off). So
   that tile holds every tagged way of the build within 30 m of the junction. That is what the
   app's query asks for: `way(around:30,…)[~"^turn:lanes"~"."]; out geom 12;`. The guarantee
   that matters is narrower and holds even at a boundary (see the corner case above): every way
   `approachLanes` could pick, one with a node within 8 m, is there.
2. Decode each entry to an Overpass element (`tags` = `t`, `geometry` = decoded `g`). Pass all of
   them to `LaneGuidanceService.approachLanes` unchanged.

There are three differences from Overpass's raw answer.

- **A tile holds far more than 30 m worth of ways:** 16.9 per tile on average, 8 in the median
  tile, 257 at most. `approachLanes` discards every way without a node within 8 m of the
  junction.
- **Overpass returns at most 12 ways (`out geom 12`); a tile has no cap.** At a junction with
  more than 12 tagged ways nearby, Overpass can leave out a way. The tile cannot. If that way
  passes `approachLanes`' checks and ends closer to the junction than the others, it changes the
  pick: to the approach `approachLanes` would choose with all the data. On a tie, the first way
  wins, in id order in both.
- **Some ways are not read:** a way with no `highway` tag whose only lane keys are outside
  `turn:lanes`, `:forward`, `:backward` and `:both_ways`, for example `turn:lanes:bus`.
  Overpass would return it, but `approachLanes` reads only the first three keys, so its answer
  is the same.

**When the full-data pick gives no arrows.** If the way the uncapped tile adds wins and its
lanes have no arrow for the turn, `parse` shows no strip, where the capped Overpass answer
might have shown one from a farther way. This is accepted: the closer way is the approach by the
app's own rule, and arrows from a farther way would be a guess. The app stores the picked value
as it does any other: `parse` draws nothing from it each time, and it lives no longer than
`fresh_until` (rules 2 and 5). It needs more than 12 tagged ways within 30 m of one junction,
which is rare.

## Size

| | |
|---|---|
| Tagged ways | 120,119 (NY 33,637, FL 86,482; none shared, as the states do not touch) |
| Tiles (files) | 8,039 |
| Total | 19.6 MB raw; 5.6 MB with each file gzipped separately at level 6 (Python's `gzip`, measured locally) |
| Median tile | 1.1 KB |
| Largest tile | 41 KB |
| Manifest | 50 KB raw, 12 KB gzipped |

Whether Cloudflare compresses these on the wire is not yet checked, since nothing is uploaded.

## Coverage (what OSM has)

The build writes these counts to `coverage-<state>.json` next to the tiles.

**Roads.** The share of each class's length on ways with any `turn:lanes*` tag. A way counts
in full even when only one direction is tagged. Lanes are tagged on the short stretch before a
junction, so this share is low even where junctions are well covered.

**Junctions.** Traffic signal nodes (`highway=traffic_signals`) and motorway exit nodes
(`highway=motorway_junction`), with two counts per node:

- `near_end`: either end of a tagged way is within 25 m.
- `app_test`: `approachLanes`' checks on the way itself, short of the heading. One of its nodes
  is within 8 m, and there is a direction for which:
  - the app reads a lane value (`:forward` or `:backward`, falling back to `turn:lanes` by the
    same rules; a one-way only forwards);
  - that direction's end node is within 25 m.

  Road class is not checked, because the app does not check it. Distances are flat-earth
  metres, within centimetres of MapKit's at these ranges.

Both counts are proxies, not bounds on how often arrows appear, and they can be off either
way:

- **Too high:**
  - No heading is checked, so the way may be the far side of the junction for the direction
    actually driven.
  - A divided junction has 2–4 signal nodes and counts several times.
  - Signalled pedestrian crossings count too.
- **Too low:**
  - Signals mapped at the stop line, more than 25 m before the junction node, can count as a
    miss where the app, measuring from the maneuver point, would show arrows.
  - Turns at neither a signal nor an exit are not counted at all.

| | New York | Florida |
|---|---|---|
| Traffic signal nodes | 37,479 | 39,032 |
| … `near_end` | 16,218 (43%) | 23,586 (60%) |
| … `app_test` | 11,627 (31%) | 17,067 (44%) |
| Motorway exit nodes | 3,528 | 2,789 |
| … `near_end` | 2,524 (72%) | 2,316 (83%) |
| … `app_test` | 2,466 (70%) | 2,201 (79%) |
| Major roads (motorway to tertiary, with links), km tagged | 2,360 of 75,441 km (3.1%) | 6,689 of 84,241 km (7.9%) |
| All drivable roads, km tagged | 2,480 of 297,428 km (0.8%) | 7,007 of 409,312 km (1.7%) |

Share of km tagged, by class (the trunk, secondary and tertiary links are in the JSON):

| Class | NY | FL |
|---|---|---|
| motorway | 7.3% | 13.3% |
| motorway_link | 5.3% | 13.9% |
| trunk | 5.1% | 8.8% |
| primary | 4.6% | 12.3% |
| primary_link | 8.3% | 31.6% |
| secondary | 4.2% | 8.0% |
| tertiary | 0.7% | 3.0% |
| unclassified | 0.2% | 1.1% |
| residential | 0.04% | 0.07% |

What the numbers show:

- Motorway exits are the best-covered kind of junction: 70% (NY) and 79% (FL) pass the app's
  checks.
- Signal nodes come next: 31% and 44%.
- Residential streets have almost nothing.
- Florida's share of km tagged is 1.7 to 4.2 times New York's in every major class.

## Building and publishing

```sh
pip install osmium boto3        # boto3 recent enough to send If-Match / If-None-Match on put_object
G=https://download.geofabrik.de/north-america/us
for s in new-york florida new-jersey rhode-island massachusetts; do curl -fLO $G/$s/$s-latest.osm.pbf -fLO $G/$s/$s-latest.osm.pbf.md5 -fLO $G/$s/$s.poly; done
python supabase/imports/lanes_tile.py build out new-york-latest.osm.pbf florida-latest.osm.pbf new-jersey-latest.osm.pbf \
    rhode-island-latest.osm.pbf massachusetts-latest.osm.pbf
rm *-latest.osm.pbf* *.poly                                 # upload reads only out/
set -a; . ~/.kova-import/r2.env; set +a
python supabase/imports/lanes_tile.py upload out --prune
```

The download URLs are the ones Geofabrik's index lists; the older
`north-america/us/<state>-latest.osm.pbf` path redirects to them. `-latest` redirects to a dated
file (`<state>-YYMMDD.osm.pbf`). While Geofabrik is publishing a new day, that file can be a 404
for a while. Either wait, or take the previous day's file and its own `.md5` and save them under
the `-latest` names: the build checks the md5 value, not the file name in it. Geofabrik does not
publish dated boundaries, so do this only when the `.poly` you have is the one that file was cut
with. Check that its sha256 equals `boundary_sha256` in the live (or last) manifest. The
build this doc describes was made that way: the boundary hashes were unchanged.

**`build`**
- **Output directory:** writes only into a new directory, or one holding nothing but dotfiles.
  A refresh is a fresh build, so a way deleted or untagged since last time is not carried over.
- **Input files:** each extract must be named `<state>-latest.osm.pbf` (a lower-case state
  name), with its Geofabrik boundary `<state>.poly` and Geofabrik's `<state>-latest.osm.pbf.md5`
  beside it. Any other name, or two extracts with one state name, are refused.
- **Checks before scanning:**
  - the extract must carry a replication timestamp, since `fresh_until` rests on it;
  - the extract must match the md5 Geofabrik publishes beside it. A mismatch is refused; with
    no `.md5` file, the extract covers nothing;
  - the boundary must lie inside the box in the extract's header, to 0.001° (about 100 m), so a
    wrong extract, or one cropped at its edge, under the right name is caught. Geofabrik's
    boundaries sit inside their extracts' boxes to within a few millionths of a degree (checked
    for NY and FL). A box cannot show that nothing was cut from the middle; the md5 does;
  - the boundary file is parsed strictly. These are all refused: a file cut short, a line that
    is not exactly two numbers (longitude, latitude) in range, a ring of under three points, no
    outer ring, and a crossing of the antimeridian.
- **Extracts that cover nothing:** an extract is not trusted to say "no lanes" anywhere when
  any of these holds. Its tiles are still written.
  - it has a tagged way with a node missing (skipped rather than cut short; see above);
  - it has no box in its header;
  - it has no published md5 to check it against;
  - it has no tagged ways at all, which is what a damaged or cropped file looks like.
- **A way in two extracts** (it crosses a boundary): extracts are read oldest first, and the
  newer extract decides.
  - A way it has with lane tags replaces the older copy.
  - A way it has without them, or cut short, drops the older copy.
  - A way it does not have at all drops the older copy, when the older copy has a node inside
    the newer extract's boundary. Geofabrik would have included the way, so it has been
    deleted, split under new ids, or stopped being a road.
  - When the older copy is replaced or dropped, every tile within 40 m of either copy is not
    covered: neither can be trusted to be the copy that earned a tile its coverage.
  - Between extracts of one date, the one listed later wins.
- **The generation id** is the build time, to the second, plus a random part, so two builds
  never share one.
- **The manifest records a `content_sha256`** over every tile's key and bytes and over every
  other field of the manifest (`covered`, `populated`, `tiles`, `fresh_until`, the sources, and
  so on), so none can be changed without upload noticing. It also
  records each source's `header_box` and whether its md5 was checked. Each source's
  `covered_tiles` is counted after any uncovering.
- **Time and memory:** about 3 minutes per state on an idle machine. Peak memory was 1.5 to 3.2 GB
  for the two states together, depending on the Python build.

**Always build every state that is live.** A state left out of a refresh stops being covered,
and the app goes back to Overpass there. `upload` prints a note when that happens.

**`upload`** runs these steps in order, and stops before sending anything if any of the first
three fails:
1. **The build is the one that was made.** The tile files on disk must be exactly the manifest's
   `populated` list, ignoring dotfiles such as `.DS_Store` and stray folders. Each file is read
   once. Those bytes, with every other manifest field, must match `content_sha256`, and those
   same bytes are what is sent.
2. **Read the live manifest**, with its ETag and the bucket's time (its `Date` header).
   - If the object is not one of this tool's manifests, stop. That means format 2, a
     generation id, a list of named sources, and well-formed `retired` entries. A read error
     other than "not found" stops too, so a network failure is never taken for "no live
     build".
   - If this build is already live, send nothing (pruning can still run).
   - Otherwise the build must have at least 7 days of trust left before `fresh_until`.
   - A generation that has been retired never goes live again: prune may already be deleting
     its tiles. To go back to older data, build it again, which makes a new generation.
   - Going back needs `--rollback`. That means a live build newer than this one, or this build
     holding older data for any state than the live one does.
3. **Not much smaller than the live build.**
   - **The guard:** a state with under 80% of its live tagged ways, or a build with under 80% of
     the live tile count (all states together), stops the upload. A damaged or wrong extract
     would otherwise mark its whole state covered and empty, which the app would read as "no
     lanes" everywhere. `--allow-shrink` overrides this when the drop is real.
   - **Its limits:** it is a guard against gross loss only. A loss confined to a small area stays
     above 80%, and a first upload has nothing to compare with. That is what the md5 check is
     for.
   - **Notes, not stops:** a state whose boundary file changed since the live build, and a state
     that covers no tiles in this build, each get a note.
4. **Send every tile** under the build's generation, 32 at a time.
   - Each put is create-only (`If-None-Match: *`), so a tile, once up, is never overwritten.
   - A tile already there is fine only if its bytes are this build's, as on a retry after a
     failed upload. Other bytes mean two builds share a generation id: the upload stops, and
     nothing is switched.
   - After the first failure, no queued tile is sent, and the manifest is not sent.
5. **Swap the manifest.**
   - **The put is conditional:** `If-Match` the ETag read in step 2, or `If-None-Match: *` when
     there was none. If it fails that condition, the live manifest is read again. If it names
     this build, a retried put met its own earlier success, and the command carries on. If it
     names another build, another publisher switched it meanwhile: nothing is replaced, and the
     command says so and stops. This build's tiles are then up but not live.
   - **The `retired` list:** the manifest carries every earlier generation, never trimmed, so a
     retired one can never be taken for new. Each entry records when it stopped being live,
     and by which clock (`"clock"` is required).
     - **By the bucket's clock:** once every tile is up, the live manifest is read again. If it
       has changed, the swap stops as a lost race. Its `Date`, seconds before the swap, is the
       stamp. If that read gives no `Date`, the latest tile put's is used, then step 2's.
       A skewed clock on the publishing machine cannot shorten the two days.
     - **After the swap:** if the swap's own `Date` is more than five minutes after the stamp
       (the publisher stalled, say a laptop asleep), the stamp is moved to the swap's time, by
       a second conditional put.
     - **By the local clock:** used only when the bucket gave no time, and marked so. Prune never
       goes by such a stamp; it lists those generations to delete by hand two days after their
       swap.

Run one publisher at a time. The conditional swap and the check before pruning catch a second
one, but they do not queue it. One race remains if two run at once: a second publisher's switch
landing between prune's last check and its deletes. Since a retired generation can never go
live again, that can only remove tiles of a generation that is not live. At worst a reader
holding a just-replaced manifest gets failures (rule 4), never a false "no lanes".

**`--prune`** then deletes the tiles of generations that the `retired` list says stopped being
live more than two days ago, and nothing else. Both the stamp and "now" must be the bucket's
time; with no bucket time, prune does nothing and says so.
- **What is never deleted:**
  - the live generation, even if a hand-edited `retired` list names it;
  - the manifest;
  - any generation the list does not know, such as one that never went live, or one that was
    live before a manifest was lost. These are counted and named, to delete by hand once sure.
- **What makes it stop:**
  - there was no live manifest before this upload, so it cannot tell which generation readers
    may hold; it does nothing and says so;
  - the live manifest, read again just before deleting, is no longer the one this run made
    live.
- **Why readers are safe:** a reader following rule 3 holds a manifest at most a day old, so the
  tiles it names are still there. A reader that breaks the rule gets failures (rule 4), never a
  false "no lanes".
- **Errors and scope:** failed deletes are listed and the command exits with an error. Nothing
  outside `lanes/v1/g…` is touched.
- **Left for a person:** generations stamped by the local clock are listed as well, to delete by
  hand.

**On the first upload, check three things:**
1. **The conditional put works.** Put a scratch key, then put it again with a wrong `If-Match`;
   R2 should answer 412. A boto3 too old to send the header fails loudly instead. Cloudflare
   documents `If-Match` and `If-None-Match` on `PutObject` among R2's
   [S3 API features](https://developers.cloudflare.com/r2/api/s3/api/).
2. **The manifest's cache.** `tiles.kovamaps.com` should serve the manifest with `max-age=3600`,
   with no Cloudflare cache rule overriding it. A long edge TTL would hold an old manifest:
   readers would stay safe by rules 2 to 4, but refreshes would not reach them.
3. **Tiles at the edge.** Cloudflare does not edge-cache `.json` by default, so without a cache
   rule for `lanes/v1/g*` (like any for `trees/v1`), every tile fetch is an R2 read, whatever
   its one-year `Cache-Control`. Clients cache them either way.

**Refresh at least monthly.** A build stops being trusted 45 days after its oldest extract
(`fresh_until`), and `upload` refuses one with under 7 days left. A "no lanes" answer is only as
current as `sources[].timestamp`.

## Tests

`python -m pytest supabase/imports/test_lanes_tile.py` runs 138 tests. Each of these mutations
fails at least one of them:
- **Reach:**
  - the buffer under 30 m, or measured in equator metres;
  - no antimeridian handling, in `tiles_for` or in the coverage grid.
- **`covered`:**
  - no edge exclusion;
  - no margin, at the outer ring or at holes;
  - holes read even-odd;
  - a broken `merge_runs`;
  - coverage from the last extract only;
  - coverage kept despite a skipped way, an empty extract, or no header box;
  - coverage kept around a shared way the extracts disagree on (uncovering only the old copy, or
    only the new), or an older way kept that the newer extract no longer has;
  - the missing-way rule applied by bounding box alone, or to every way, or with holes ignored,
    which would drop a neighbouring state's ways;
  - coverage taken away and then ignored.
- **Boundary files:**
  - a file cut short;
  - a two-point ring;
  - a trailing field;
  - a coordinate out of range;
  - the header-box check removed or loosened to 0.1°.
- **Reading extracts:**
  - an extract that does not match its published md5 accepted, or one with no md5 still
    covering tiles;
  - an undated or unpadded timestamp accepted;
  - extracts merged in the order given rather than oldest first;
  - a way the newer extract no longer tags kept;
  - `turn:lanes:both_ways` dropped from the prefilter;
  - one-node ways kept;
  - two extracts with one name;
  - `fresh_until` taken from the newest extract;
  - no random part in the generation id.
- **`app_test`:**
  - no 8 m gate;
  - falling back to `turn:lanes` where the app does not.
- **Upload:**
  - no inventory check, or no content check, or a content check that leaves out any manifest
    field;
  - tile puts that are not create-only, or a tile with other bytes accepted;
  - the stamp not taken from the read just before the swap, or not corrected after a stall;
  - `clock` not required on a `retired` entry, or local-clock generations reported as unknown;
  - extract names not enforced;
  - any of the live-manifest checks (format, generation id, sources, `retired` entries) removed;
  - per-source covered counts taken before uncovering, or no note on a state covering nothing;
  - no freshness gate;
  - a retired generation allowed back;
  - reading a stray folder as a tile column;
  - any error reading the live manifest taken as "none";
  - no rollback guard, for builds or for older data;
  - no shrink guard, for ways or tiles, or the threshold back at 50%;
  - no note on a changed boundary;
  - no `If-None-Match` on a first publish, or no condition at all;
  - swap errors swallowed, or `ConditionalRequestConflict` not treated as a lost race;
  - a 412 always taken for a lost race, without looking whether this build went live;
  - not recording the replaced generation;
  - the publisher's clock instead of the bucket's: for the stamp, for prune's cutoff, or for
    the freshness gate;
  - the stamp taken from the live manifest read rather than the tiles, or from a tile put other
    than the latest;
  - a local-clock stamp marked as the bucket's;
  - a failed tile not stopping the queue (the stop flag and the cancel together; each alone
    covers for the other).
- **Prune:**
  - by upload date instead of retirement date;
  - with no bucket time, or by a local-clock stamp;
  - generations it has no record of;
  - the live generation;
  - without a live manifest;
  - without reading the manifest again before deleting;
  - only the first list page or the first 1,000 deletes;
  - ignoring failed deletes.

Three guards are not pinned by a test:
- **The 0.01° latitude margin in `tiles_for`.** It adds about 7 mm at 45°.
- **Prune's `lanes/v1/g` prefix.** Widening it is harmless, because prune deletes only keys whose
  folder is a generation id, which the manifest's key is not.
- **The re-read just before the swap,** as a check for a lost race. The conditional swap catches
  the same race, so removing either alone is covered by the other. The read is still what
  dates the stamp, and that use is pinned.

The tests cover:
- the 30 m promise (fuzzed, and pinned at 25° and 45° on both axes);
- exact coordinates;
- the coverage grid against brute force, and across the antimeridian;
- `app_test`, direction by direction;
- a Python copy of `approachLanes` run on a built tile;
- `covered`:
  - on an irregular concave boundary, checked independently against 40 m;
  - on holed boundaries, including stray and overlapping holes and the margin around a hole;
  - on diagonal and damaged boundaries;
- builds:
  - two-extract: agreeing; disagreeing; a way moved far; a way deleted, no longer a road, or cut
    short in the newer extract; a neighbour's way outside the newer boundary or in a hole of it,
    kept, in either order;
  - empty, undated, boxless, cropped, md5-less, md5-mismatched, misnamed and incomplete-way;
- upload, against a stub:
  - inventory and content check, including a tile swapped after the check and an edited
    `covered`, `fresh_until`, `tiles` or sources;
  - create-only tiles, a colliding tile, and a retry after a failed tile;
  - live manifests that are not this tool's;
  - freshness gate, order and cache headers;
  - conditional swap, lost races on first and later publishes, and a retried swap that had
    already landed;
  - failures;
  - rollback, re-upload and retired generations;
  - the 80% shrink boundary;
  - the bucket's clock, the stamp from the read just before the swap, and a stall corrected
    after it;
  - the retirement record and pruning.

## Licence

The data is OpenStreetMap, © OpenStreetMap contributors, under the ODbL. The app's attribution
screen already credits OSM for lane guidance (`Views/Support/Attribution.swift`).
