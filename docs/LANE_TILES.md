# Lane tiles: OpenStreetMap turn:lanes as static map tiles

Lane arrows come from Mapbox first. For a named turn, OpenStreetMap is the fallback, which the
app fetches today from the free Overpass server, one request per junction
(`LaneGuidanceService.fetch`). The lane tiles hold the same data for whole states as plain
files, so one download answers every junction in a 2 km square, with no shared server to time
out. They are built by `supabase/imports/lanes_tile.py`.

Status (2026-11-22): built for New York and Florida from Geofabrik's 2026-11-21 extracts
(generation `g20261122T190855Z`) and checked. **Not uploaded, and the app does not read them
yet.** Every figure and example below comes from that build. Neither the build directory nor
the extracts were kept, and Geofabrik's `-latest` files move on daily, so the figures are a
record of that build: a rebuild gets a new generation id and slightly different numbers.

## Where they live

| Key | What | Cache |
|---|---|---|
| `lanes/v1/manifest.json` | The live generation: what was built, which tiles are covered, which have a file | 1 hour |
| `lanes/v1/<generation>/14/<x>/<y>.json` | One zoom-14 Web Mercator tile, the same grid as `trees/v1` and `buildings/v1` | 1 year, immutable |
| `lanes/v1/builds/<generation>.json` | The fingerprint of the build that holds this id, kept for good (see "Generation ids" below). Not for readers | none |
| `lanes/v1/.published` | Which manifest put `upload` made last (see below). Not for readers | none |

Everything is in the R2 bucket, served at `https://tiles.kovamaps.com/`.

A generation's tiles never change once uploaded. A rebuild is a new generation, and the
manifest switching over is what makes it live. A reader holding an older manifest keeps reading
that manifest's own tiles.

The bucket is the record of history. Whenever `upload` makes a build live, and again before any
`--prune`, it lists every generation in the bucket and writes into the live manifest when each
other one stopped being live. That is the time already recorded, or now for one the manifest
does not know. A generation can be unknown because the manifest was deleted or put back by hand,
or because a later upload was interrupted.

A manifest put back by hand can carry stale times. It may be a saved copy of an earlier live
manifest, whose times predate builds that were live since. So `upload` keeps a record,
`lanes/v1/.published`, of the one put it made last, and writes it in three steps:

1. Clear the record. If that fails, the run stops before the manifest changes.
2. Put the manifest.
3. Read the manifest's ETag and server `LastModified` back, and write them to the record.

A live manifest that does not match the record on both counts was put back by hand. Even a
byte-identical put gets a new `LastModified`. None of its times then counts as earlier than
when it went up. There is no time window to this check. A failure after step 1 leaves the
record cleared, which also reads as put back. That only delays pruning.

All times are taken when the manifest goes up, after the tiles, not when the run starts:
`published`, and the moment the replaced build stops being live. The bucket is listed first and
the time taken after, so however slow the listing, the stamp precedes the put only by the
moment it takes to clear the record and send the manifest. Even that gap is closed: a time
equal to the manifest's own `published` was stamped as that manifest went up, so it counts
from the manifest's `LastModified`, when the switch actually landed. Prune judges by the
corrected time, and every later manifest that takes over the history (a newer build, or the
same one rewritten) carries the corrected time, so the correction is never lost. A slow upload neither
shortens the two days nor looks like a hand restore.

`--prune` keeps a generation for two days from its recorded time, however soon another build
follows. So a cached manifest never points at tiles from another build, or at deleted ones.
This holds as long as:

- no cache along the way keeps the manifest for more than two days (it is sent with
  `max-age=3600`);
- every writer goes through `upload`. Each run first takes a bucket-wide lock,
  `lanes/v1/.lock`, with a conditional put (`If-None-Match: *`), and holds it until it ends,
  failed or not, including when it is stopped by `SIGTERM` or `SIGHUP` (a `kill`, a closed
  terminal), which end the run through its cleanup. The lock names its holder: host, pid, token
  and time. A second upload that finds it taken stops before reading or writing anything, and
  says who holds it and how long ago it was taken. The lock is let go only once no request of
  the run can still land after it: a signal that comes while the manifest put or a batch of
  prune deletes is under way takes effect when that request returns, and if one of those fails
  with its outcome unknown (no answer, a timeout, a 5xx: the bucket may have carried it out, or
  may yet), the run keeps the lock and says so. A 4xx answer (a refusal, access denied) is a
  definite outcome and the lock is released as usual. Without it, a rollback landing between another run's
  switch and its prune would leave that prune judging by a history in which the build now live
  was retired days ago, and it would delete the live build's tiles. A run killed mid-way (power,
  `kill -9`) leaves the lock behind. Once you are sure no upload is running, run
  `lanes_tile.py unlock`: it shows the holder and age, refuses while the holder's pid is still
  running on this machine, and deletes the lock only after you type `unlock`, and only if it is
  still the lock it showed (`If-Match` on its ETag). Run it only once the holder has stopped,
  and a few minutes after, so none of its requests can still land. A lock is never taken over
  for being old: an old lock can belong to a run still going (a prune paused mid-batch, a
  laptop asleep), and a run that took it over and rolled back would have its live build deleted
  by that prune when it resumed. A run releases the
  lock only while it still holds its own token, deleting it with `If-Match` on the ETag it just
  read, so it never deletes one taken since. If the release itself fails it says so
  (the lock is left behind) without hiding the run's own error. An SDK retry of a put that had
  in fact landed is refused by its own condition: for the lock, a held token equal to this run's
  is taken as held; for the manifest, a manifest whose ETag is this body's MD5 is taken as put. Against a writer that skips the lock (a manifest
  put back by hand mid-run) the run follows the manifest's ETag. It switches the manifest only
  if it is still the one the run read (`If-Match` on that ETag, or `If-None-Match: *` when
  there was none). It stops if a `head_object` straight after the put shows any ETag but the
  put's own. It checks the ETag again before every batch of prune deletes and stops, deleting
  nothing more, if it changed;
- R2 returns the same ETag and `LastModified` from `head_object` and `get_object`. This is
  checked only against the test stub so far. If it fails, every run reads the manifest as put
  back, prints a note, and pruning is held off: safe, but visible;
- `LastModified` is compared to the second. A byte-identical copy put back by hand within the
  same second as `upload`'s own put would pass as `upload`'s. Nobody does that by accident.

## Reading: the manifest decides

```json
{"format":2,"generation":"g20261122T190855Z","built":"2026-11-22T19:08:55Z","retired":[…],
 "tiles":"lanes/v1/g20261122T190855Z/14/{x}/{y}.json","tile_count":8039,
 "sources":[{"name":"new-york","file":"new-york-latest.osm.pbf","timestamp":"2026-11-21T21:20:51Z",
             "sha256":"a528…","boundary_sha256":"7e32…","tagged_ways":33637,
             "skipped_incomplete_ways":0,"covered_tiles":44322}, …],
 "covered":{"6156":[[4825,4895]], …},
 "populated":{…}}
```

| Field | Meaning |
|---|---|
| `format` | `2`. **A reader that does not know the format asks Overpass and stores nothing** |
| `generation` | This build's id, `g` plus its UTC build time |
| `built` | When it was built, UTC |
| `tiles` | The key pattern for this generation's tiles; fill in `{x}` and `{y}` |
| `tile_count` | How many tiles have a file |
| `sources[]` | Per extract: `name`, `file`, its `timestamp` (Geofabrik's replication time), `sha256`, `boundary_sha256` (the `.poly` used), `tagged_ways`, `skipped_incomplete_ways`, `covered_tiles` |
| `covered` | Tiles this build answers for, row by row (`y`) as runs of `x`, both ends included |
| `populated` | Tiles that have a file, in the same form |
| `retired[]` | `{generation, retired}` for every other generation in the bucket, oldest first. `upload` writes it into the copy it sends; the build directory's own manifest never has it |
| `published` | When `upload` put this manifest, UTC. Also absent from the build directory's copy |

`upload` refuses a live manifest that lacks any of `format` (2), `generation`, `built`,
`tiles`, `covered`, `populated` or `sources`. It also refuses:
- a `tiles` pattern that is not its own generation's;
- `covered` or `populated` that are not rows of `[x0, x1]` integer runs (`x0 <= x1`, canonical
  row numbers, inside the zoom-14 grid);
- a source without a `name` and a hex `sha256`;
- a malformed `published` or `retired`, and a `retired` list that names the manifest's own
  generation.

A generation listed twice in `retired` keeps its latest time.

**A reader that cannot get the manifest asks Overpass and stores nothing.** It should not go on
using a manifest it fetched more than a day ago. For the tile a junction is in:

| In `covered` | In `populated` | Meaning |
|---|---|---|
| yes | yes | Fetch `tiles` with `{x}`, `{y}` filled in, and use its ways. If the fetch fails or returns 404, that is a failure: retry or ask Overpass, and never store it as "no lanes" |
| yes | no | No tagged way within 30 m of any junction in this tile. A real "no OSM lanes" answer, with no download needed. The app can store it as it stores an empty Overpass answer |
| no | either | This build says nothing about the tile. Ask Overpass as today |

A tile is **covered** when it lies wholly inside the boundary of a built extract, with 40 m to
spare all round. This rests on how Geofabrik cuts extracts: a way with any node inside the
boundary is in the extract, whole. The case that breaks the promise is a way with both of its
nodes outside the boundary whose segment cuts across a concave corner. If it comes about 10 m
inside the boundary (the 40 m margin less the 30 m reach), it can lie within 30 m of a junction
in a covered tile without being in the extract. That needs a single long segment at a sharp
bend or a narrow part of the boundary (a bridge over a river border, say), so it is rare, but
the margin does not rule it out. Such a tile then wrongly says "no lanes", and nothing reports
it today: **a known gap.** If it shows up, widen the margin along water borders.

An extract with any tagged way skipped for a missing node covers nothing at all. Such a way
could run anywhere inside the boundary, so the extract is not taken as complete. Its tiles are
still written. There were none in this build.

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
data.

**Ways are never cut at the tile edge.** `approachLanes` decides whether a way is the road into
a junction by which end of it is nearest, so a way cut at the edge would seem to end there.

## Reading a tile in place of Overpass

1. Take the tile the junction is in. A way is written into every tile that comes within 40 m of
   one of its segments, so that tile holds every tagged way within 30 m of the junction. That
   is what the app's query asks for: `way(around:30,…)[~"^turn:lanes"~"."]; out geom 12;`.
2. Decode each entry to an Overpass element (`tags` = `t`, `geometry` = decoded `g`). Pass all of
   them to `LaneGuidanceService.approachLanes` unchanged.

There are three differences from Overpass. The first and third never change which lanes
`approachLanes` picks. The second can, on purpose: the tile gives `approachLanes` every
candidate, uncapped.

- **A tile holds far more than 30 m worth of ways:** 16.9 per tile on average, 8 in the median
  tile, 257 at most. `approachLanes` discards every way without a node within 8 m of the
  junction.
- **Overpass returns at most 12 ways (`out geom 12`), in id order; a tile has no cap.** At a
  junction with more than 12 tagged ways nearby, Overpass can drop the approach. It can also
  drop a better one: a way ranked 13th by id whose end is closer than the best of the first 12.
  The tile keeps both, so `approachLanes` picks what it would from the full set.
- **Some ways are not read:** a way with no `highway` tag whose only lane keys are outside
  `turn:lanes`, `:forward`, `:backward` and `:both_ways`, for example `turn:lanes:bus`.
  Overpass would return it, but `approachLanes` reads only the first three keys, so it can
  never be the answer. It could take one of Overpass's 12 places, which the tile has no need
  for.

## Size

| | |
|---|---|
| Tagged ways | 120,119 (NY 33,637, FL 86,482; none shared, as the states do not touch) |
| Tiles (files) | 8,039 |
| Total | 19.6 MB raw; 5.6 MB with each file gzipped separately at level 6 (Python's `gzip`, measured locally) |
| Median tile | 1.1 KB |
| Largest tile | 41 KB |
| Manifest | 50 KB raw, 11 KB gzipped |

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
- Florida's share of km tagged is 1.7 to 4.3 times New York's in every major class.

## Building and publishing

```sh
pip install osmium 'boto3>=1.36'   # see "The R2 client" below
G=https://download.geofabrik.de/north-america/us
for s in new-york florida; do curl -LO $G/$s/$s-latest.osm.pbf -LO $G/$s/$s.poly; done
python supabase/imports/lanes_tile.py build out new-york-latest.osm.pbf florida-latest.osm.pbf
rm *-latest.osm.pbf *.poly                                  # upload reads only out/
set -a; . ~/.kova-import/r2.env; set +a
python supabase/imports/lanes_tile.py upload out --prune
```

**`build`**
- Writes only into a new directory, or one holding nothing but dotfiles (a path that is a file
  is refused by name). One build at a time per directory: a build holds an exclusive lock on
  `<dir>/.build-lock` (`flock`) from before it clears leftovers until it ends, and a second
  build started on the same directory stops at once, touching nothing. A refresh is a fresh
  build, so a way deleted or untagged since last time is not carried over.
- **Reads only read-only copies.** Every extract and boundary is first copied into a hidden
  `.staging-*` directory inside the build directory, and everything after (the boundary
  checks, the hashes and timestamps in the manifest, the scan) reads only those copies. So a
  new download written over an extract or boundary mid-build cannot make the manifest describe
  one snapshot while the tiles come from another. The copies are deleted when the build ends,
  failed or not, as are the copies a killed build left (`.staging-*` found at the start). Before
  copying, the build checks for room for the copies plus 2 GB for the tiles, and stops with the
  sizes if there is not (about 1 GB of copies for New York and Florida). A source whose size,
  mtime or inode changes while it is copied (a download still writing it) is refused. A build
  that fails removes the build directory if it made it, so a rerun into it is not refused; a
  cleanup that fails is reported, not hidden.
- An extract is named by its file name less `-latest` and `.osm.pbf` (`new-york-latest.osm.pbf`
  and `new-york.osm.pbf` are both `new-york`). That name is the source's `name` in the
  manifest, its `coverage-<name>.json`, and its boundary `<name>.poly`.
- Each extract needs its Geofabrik boundary (`<state>.poly`) beside it. Every boundary is read
  before any extract is scanned. A boundary is refused if it:
  - is cut short (no final `END`, or a hole without its `END`);
  - is empty;
  - has a ring under three points or a line that is not a coordinate pair;
  - crosses the antimeridian.
- **Extracts of different moments are refused.** With more than one extract, every one must
  carry a replication timestamp (Geofabrik's `.osm.pbf` files do) and all must be the same, so
  download them on the same day. An extract with none could be of any moment, so it is refused
  in a multi-extract build. A build of one extract needs no timestamp. Copies of a border way
  from the same moment agree. Across dates one could differ, or have lost its lanes, and nothing
  could tell which is right.
- A way in two extracts (it crosses a boundary) is written once, from the extract listed later.
  If the copies still differ in tags or geometry, `build` warns, and no tile within 40 m of
  either copy is covered.
- The generation id is the time to the second just before scanning starts, after every
  boundary is read and every extract hashed (see "Generation ids" below).
- A tagged way with a node missing from its extract is skipped rather than cut short. That
  extract then covers no tiles, and `build` prints a warning. The count is in the manifest and
  the coverage file.
- Two extracts with the same state name are refused.
- About 3 minutes and 1.5 GB of memory per state.

**Always build every state that is live.** A state left out of a refresh stops being covered,
and the app goes back to Overpass there. `upload` prints a note when that happens.

**Generation ids.** A generation id is a build time to the second, so two different builds
(on two machines, or by two versions of this tool) can share one. The first `upload` of a
generation claims it, before any tile, by writing `lanes/v1/builds/<generation>.json`. It
holds a fingerprint: a SHA-256 over the extracts' and boundaries' hashes, `covered`,
`populated`, and every tile's bytes. Every later `upload` of that id compares fingerprints
before it writes anything:
- the same fingerprint is the same build. It may resume an interrupted upload, roll back to
  the build, or put back missing tiles;
- a different fingerprint is refused, whether the id is live, retired, pruned or a partial
  upload. Rebuild to get a new id;
- tiles under the id with no claim are refused too, since nothing says which build wrote them;
- a claim that does not hold a fingerprint (edited or cut short by hand) is reported as
  damaged, not as another build. Delete it only once you are sure which build wrote that id's
  tiles; otherwise rebuild to get a new id.

The claim is written with `If-None-Match: *`, so of two uploads racing for an unused id one
gets it and the other stops before writing a tile. (R2 supports conditional puts; this has
been checked against the test stub only.) Claims sit outside the generation folders and are
never pruned, a few hundred bytes each. An id, once used, belongs to its build for good: tiles
are cached for a year, so no other build may ever serve different bytes under the same keys.

**The R2 client.** `upload` and `check-r2` read `R2_ACCOUNT`, `R2_KEY_ID`, `R2_SECRET` and
`R2_BUCKET` from the environment. The client sends request checksums, and checks response
ones, only where S3 requires them (`request_checksum_calculation` and
`response_checksum_validation` set to `when_required`). boto3 1.36 began sending new default
integrity headers on every put, which R2 did not accept at first. **boto3 1.36 is the
minimum:** the two checksum settings came in with it (an older boto3 fails when connecting,
before anything is read), and it has `put_object`'s `IfNoneMatch` and `IfMatch` (conditional
writes), which the claim, the lock and the manifest switch rely on.

**Before the first real upload**, against a scratch R2 bucket (`R2_BUCKET` names the bucket):
1. Run `check-r2` once. On a throwaway key under `lanes/v1/` it checks that: a second put
   with `If-None-Match: *` is refused with a precondition error and the first bytes are still
   there (the claim and the lock); a put with `If-Match` on a wrong ETag is refused and the
   bytes kept, and one on the right ETag lands (the manifest switch); and a delete with
   `If-Match` on a wrong ETag is refused and one on the right ETag deletes (releasing the lock
   and `unlock`). Then it deletes the
   key, pass or fail. A bucket that fails any of these, including by refusing a put after
   writing it, fails as a whole and names each failed check: uploads would not be kept apart,
   so upload from one machine at a time. Any other error (access denied, a
   network error) is shown as is and proves nothing either way. Run it again on the real bucket
   before its first upload.
2. Upload a build, upload it again (it should report every tile there), then upload with
   `--prune`.

That checks what the tests can only check against a stub: that R2 refuses a second
conditional claim, and returns the same ETag and `LastModified` from `head_object` and
`get_object`.

**`upload`**
Before anything else it takes the bucket lock (see above), and it releases it when the run
ends.
1. Checks the build directory before sending anything, and stops on any difference:
   - the manifest is whole: `format` 2, its `tiles` pattern names its own generation,
     `covered` and `populated` are well-formed runs, there is at least one source and each has
     a `name` and `sha256`, and `tile_count` matches `populated`;
   - the tile files are exactly `populated`, under the names it will upload (`<x>/<y>.json`, no
     leading zeros, dotfiles such as `.DS_Store` ignored);
   - each file parses, names its own tile, and holds well-formed ways: an integer `id` (not a
     boolean), string tags, and an even-length integer `g` of at least two points.
2. Reads the live manifest, then checks the generation id against the bucket as above, and
   claims it if it is unused:
   - if it can't be read (access denied, a network error), it stops before writing anything
     and shows the error. The manifest may be fine: fix the credentials or the network and run
     again. **Never delete the manifest for a read error;**
   - if it was read but is not a well-formed manifest, it stops before writing anything, and
     says so. Only then, delete `lanes/v1/manifest.json` and upload the last good build
     directory. The history is rebuilt from the bucket, so even `--prune` is safe on that run;
   - if the live build is this one (and the claim says the build directory is that build), it
     lists that generation's tiles in the bucket and puts back any that are missing. A tile
     counts as there only under its exact key (`<x>/<y>.json`, no leading zeros) and with this
     build's bytes, by its ETag (the MD5 of a single-part put; checked against the stub only).
     **A tile that was there with other bytes has been served under a key that is cached for a
     year** (`immutable`), so putting it right in the bucket is not enough: `upload` names each
     such key, and they must be purged from Cloudflare's cache (Caching > Configuration > Custom
     Purge, by URL). A device that
     already fetched one keeps it until its own cache lets go (no app reads tiles yet). If the
     live
     manifest says anything other than the build's own manifest (put back or edited by hand: a
     tile dropped from `populated`, say), it puts the build's manifest up again, with the history
     completed. That is the recovery when a manifest is put back by hand after its tiles were
     pruned, or tiles were deleted: run `upload` on that build's directory. It can be run again
     safely. If no build directory with the right fingerprint survives, delete the manifest
     key and upload a new build instead. With `--prune`, it also completes the live manifest's
     history from the bucket, and puts the manifest again if that changed it.
     So a manifest copied back by hand, whether a build directory's or a saved live one,
     cannot make prune take a build that was live before the copy went up. Deleting the key and
     uploading is still the cleaner way to recover;
   - if the live build is newer (by generation id, which is its build time), it refuses unless
     `--rollback` is given. This is checked before the id is claimed.
3. Sends every tile under the build's generation.
4. Sends the manifest last, with `retired` and `published` filled in as it goes up, through
   the three record steps above. The put is conditional on the manifest the run read (see
   above). If the bucket refuses it, the run stops without making the build live, its tiles
   stay up, and the record stays cleared, so the next run treats the live manifest as put back.
   If a tile fails to upload, the queue stops, the manifest is not
   sent, and the live build is untouched. Puts go in windows of 256, so a failure stops the run
   within its window.

Every tile put, in a new upload or a repair, first checks the file's bytes against the digest
taken when the build was fingerprinted. If a tile changed on disk during the upload, that tile
is not sent, the run stops, and the manifest is not sent: what goes up is always what the claim
names. Put the build directory back as it was (or rebuild, which gets a new id) and run again.

Rolling back (`--rollback`) to a generation that has already been pruned uploads its tiles
again under the same keys. Whether Cloudflare's edge cached the 404s those keys returned in the
meantime has not been checked. Rebuilding is the safer way back.

**`--prune`** then deletes the tiles of generations that are not live and whose `retired` time
is more than two days old. A generation missing from `retired` is never deleted. It can only be
missing if it appeared between the history being written and the listing, for example from
another upload under way. The next upload or prune records it and ages it from then. So an
interrupted upload is cleaned up two days after it is first recorded.

`upload <dir> --prune --dry-run` lists what that prune would delete, each generation with its
file count and recorded retirement, and writes nothing: no lock, tile, manifest or record. It
refuses what the real run would refuse before writing (a newer live build without `--rollback`,
an id held by another build). It completes the live manifest's history in memory as the real
run would, and lists the generations that run would only record as retired now. If the build is not
the live one, the live build counts as retired now, which no prune takes for two days. The
real run can still differ if the bucket changes in between.

Failed deletes are listed and the command exits with an error. Only keys under a generation
folder (`lanes/v1/gYYYYMMDDTHHMMSSZ/`) are ever deleted: never the manifest, the claims, or
anything else under `lanes/v1/`.

Geofabrik's US extracts are under `north-america/us/<state>/`. The older
`north-america/us/<state>-latest.osm.pbf` path now redirects to a 404.

## Tests

`python -B -m pytest -p no:cacheprovider supabase/imports/test_lanes_tile.py` runs 237 tests,
leaving no cache files in the repo. `supabase/imports/testdata/new-york.poly` is Geofabrik's
New York boundary as of 2026-11-21, the one this build used. Each of these mutations fails at
least one test:
- the reach buffer under 30 m;
- the buffer measured in equator metres;
- no edge exclusion, or no margin, in `covered`;
- a broken `merge_runs`;
- coverage from the last extract only;
- no 8 m gate;
- no inventory check;
- ignoring failed deletes;
- an approach end other than 25 m;
- the `turn:lanes` fallback applied with `:forward` present;
- an extract with skipped ways still covering tiles;
- a keep window other than two days;
- the rolled-back generation left in `retired`;
- `retired` built from the old manifest alone instead of the bucket's generations;
- treating a `404` error code as a failure;
- no shape check on the live manifest;
- pruning keys that are not generation tiles;
- ignoring delete errors from an earlier batch, or listing only the first page;
- swallowing a failed read of the live manifest;
- pruning by upload time instead of retirement, or pruning the live build;
- not completing the history before a prune when the build is already live;
- deleting a generation missing from `retired`;
- writing `retired` back into the build directory;
- no shape check on `sources`, `built`, or the form of a `retired` time (compared as text);
- `retired` not oldest first;
- trusting the times in a manifest put back by hand, or never spotting one;
- matching on ETag alone, which misses a byte-identical put by hand;
- not clearing the record before the switch;
- treating every manifest as put back, which would keep pushing retirement later on every
  prune;
- taking times when the run starts rather than when the manifest goes up (the test's clock
  moves on with every tile);
- a generation listed twice keeping its earlier time;
- reading boundaries only after scanning, or accepting one cut short, empty, or with a short
  ring;
- allowing extracts of different moments;
- dropping any of the four lane keys from the scan's prefilter;
- skipping any of the tile-file checks (canonical `x` and `y` names, a tile's own `x` and `y`,
  each way's id, tags and geometry);
- skipping the build manifest's own checks (its `tiles` pattern and `tile_count`);
- comparing border copies on geometry only, or uncovering around one copy only;
- not repairing a live manifest that disagrees with its build (sources, or a tile dropped from
  `populated`);
- making `built` optional in the live manifest;
- accepting a `retired` list that names its own generation, an unknown `format`, or a manifest
  without `covered` and `populated`;
- reading only the first page of the generation list;
- no rollback guard;
- not refusing a different build under an id already used (retired, pruned, or a partial
  upload), or under an id whose tiles have no claim;
- an unconditional claim write, or none, so a racing upload is not stopped;
- keeping claims inside the generation folders, where prune would free the id;
- checking the rollback guard only after claiming the id;
- counting a retirement from its stamp rather than from when the manifest landed (the test's
  record clear and manifest put take ten minutes each);
- a fingerprint that leaves out the tiles' bytes;
- not putting back the tiles of a live build that are missing from the bucket;
- taking the retirement time before listing the bucket (the test's listing takes ten minutes);
- allowing a multi-extract build where an extract has no timestamp;
- reading the wrong header key for the timestamp (a test writes a real `.osm.pbf` header);
- accepting a boolean `x` or `y` in a tile file;
- carrying a manifest's uncorrected retirement times into the next one (a newer build, or a
  history rewrite), or prune ignoring the correction;
- counting a remote tile under a leading-zero key, or one with other bytes, as there;
- counting a tile key, a tile file or directory, or a manifest row spelt with non-ASCII digits
  (Arabic-Indic, say, even after an ASCII first digit) as a tile coordinate;
- not naming the tiles put right over other bytes for a cache purge, or naming ones that were
  simply missing;
- dropping the correction of a manifest's times to when it landed right after this run's put,
  in a new build or a repair of the live one, so a `--prune` in the same run judges by the
  stamp (the test's manifest put lands two days and an hour after it was stamped);
- forgetting the replaced build when it had no tiles, so no folder lists it;
- pruning a key that only starts with a generation's name rather than lying inside its folder;
- re-putting a live manifest that differs from the build's only in description (file names,
  way counts);
- no bucket lock, an unconditional one, taking any error on it for "held", never releasing it,
  or releasing one that is not this run's, so a rollback racing a publish lets the publish's
  prune delete the build the rollback made live;
- pruning without first checking the live manifest still names this run's build;
- reading an extract or boundary in place rather than from a staged copy, so one refreshed
  mid-build mixes two snapshots, or leaving the copies behind;
- naming an extract's coverage file and source after its file name with `.osm.pbf` left on;
- an unconditional manifest switch, taking any error on it for a refusal, not comparing the
  head's ETag with the put's, or not following the new ETag after the put;
- prune not checking the manifest's ETag before every batch of deletes;
- a `--dry-run` that deletes, or runs without `--prune`;
- building into a path that is a file without a clear error;
- `check-r2` passing a bucket that takes the second conditional put without a refusal (whether
  or not it keeps the first bytes), or one that refuses it after writing it, or taking any other
  error (access denied) as a refusal;
- putting a tile without checking its bytes against the fingerprint;
- a tile put failure not stopping the run within its window;
- accepting a boolean way id;
- skipping any of the shared manifest checks, on the build directory's or the live manifest: an
  integer `format` of 2, the `tiles` pattern, runs, at least one source with a `sha256`, and
  `tile_count` against `populated`;
- allowing duplicate extract names;
- unsorted ways in a tile;
- no antimeridian handling.

The tests cover:
- the 30 m promise (fuzzed, and pinned at 25° and 45° on both axes);
- exact coordinates;
- the coverage grid against brute force;
- `app_test`, direction by direction;
- a Python copy of `approachLanes` run on a built tile;
- `covered` on an irregular concave boundary, checked independently against 40 m, and on holed
  and diagonal boundaries;
- the real New York boundary, for every place named above;
- two-extract and empty builds, conflicting border copies, and damaged boundary files;
- the upload against a stub: the inventory, order, cache headers, failures, rollback, pruning
  through quick successive publishes and through prunes every twelve hours, a manifest lost or
  put back by hand (a build directory's, a saved live one, or a byte-identical one), a failed
  record write, damaged build directories, the recovery the error message gives, two builds
  sharing an id (one after the other, after a prune, or racing), a resumed upload, a live build
  missing tiles, a real prune followed by its manifest put back and two uploads (and a put-back
  that fails midway, finished by a rerun), a tile under a leading-zero key or with other bytes,
  a tile changed on disk mid-upload, a live manifest that disagrees with its build, a slow
  manifest switch (then a newer build, or a history rewrite), a damaged claim, every
  conditional-put refusal code, missing R2 settings, a manifest put landing two days after its
  stamp with a prune in the same run, and `check-r2` against buckets that honour the condition,
  ignore it, drop the second put silently, refuse it after writing it, or deny it; a rollback
  racing a publish (refused by the lock), a manifest switched mid-run by a writer without the
  lock, a held, stale or unreadable lock, a manifest put by another writer mid-run (with or
  without a manifest at the start), straight after this run's put, or between two batches of
  prune deletes, a prune dry run checked against the real prune, and an extract or boundary
  rewritten mid-build.

## Licence

The data is OpenStreetMap, © OpenStreetMap contributors, under the ODbL. The app's attribution
screen already credits OSM for lane guidance (`Views/Support/Attribution.swift`).
