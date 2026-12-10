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
| `lanes/v1/builds/<generation>.json` | The fingerprint of the build that holds this id, kept for good (see "Generation ids" below). Not for readers | none |
| `lanes/v1/.published` | Which manifest put `upload` made last (see below). Not for readers | none |
| `lanes/v1/.lock` | The upload lock, held or free (see below). Not for readers | none |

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
same one rewritten) carries the corrected time, so the correction is never lost. A slow upload
neither shortens the two days nor looks like a hand restore.

`--prune` keeps a generation for two days from its recorded time, however soon another build
follows. So a cached manifest never points at tiles from another build, or at deleted ones.
This holds as long as:

- no cache along the way keeps the manifest for more than two days (it is sent with
  `max-age=3600`);
- every writer goes through `upload`. Each run first takes a bucket-wide lock,
  `lanes/v1/.lock`, and holds it until it ends, failed or not. Without it, a rollback landing
  between another run's switch and its prune would leave that prune judging by a history in
  which the build now live was retired days ago, and it would delete the live build's tiles.
  - **Held and free, never deleted.** The key, once made, stays. Taking the lock puts a held
    body over a free one, or makes the key, on condition that it is still what the run read
    (`If-Match` on its ETag, or `If-None-Match: *`). Releasing puts a free body over the run's
    own held one, again with `If-Match`. A held body names the machine
    by a random id made once and kept in `~/.kova-import/lanes-host-id` (not the host name,
    which macOS can change mid-run and the public bucket would show), and the pid, token and
    time. Every body carries a token and a time, so every change is a new ETag. The lock
    therefore changes only through conditional puts, which `check-r2` proves, and never through
    a delete: a delete's SDK retry could remove the next run's lock. If a put is refused and the
    lock turns out to hold this run's own body, the put is taken as done: for the release, which
    may be retried, that is a retry of a put that had landed; for taking the lock, which is not
    retried, it is belt and braces. A free body someone else put is never taken for this run's.
  - **A second upload** that finds the lock held stops before reading or writing anything, and
    says who holds it and how long ago it was taken.
  - **Stopping.** `SIGTERM`, `SIGHUP` and `SIGINT` (a `kill`, a closed terminal, Ctrl-C) end
    the run through its cleanup, which releases the lock. A signal that has to wait for a
    request says so. Requests time out after 10 s to connect and 30 s to read (120 s for the
    lock put, the manifest switch and a batch of prune deletes, which have no retry). Signals
    are ignored while the lock is released, so a second one cannot cut the release short. If
    the release fails, the run says so (the lock stays held) without hiding its own error. A
    run that stopped before its lock put (the bucket unreachable, say) says nothing about the
    lock: it never had it.
  - **No request may land after the lock is let go.** A signal that comes while the lock put,
    the manifest switch or a batch of prune deletes is under way takes effect when that request
    returns. For the switch, that means once the manifest is put, checked by `head_object` and
    recorded, so a stopped run never leaves a manifest it put but did not record. If one of
    those requests ends with its outcome unknown (no answer, a timeout, a 5xx, an interrupt
    that got through: the bucket may have carried it out, or may yet), the run keeps the lock
    and says so. A 4xx answer (a refusal, access denied) is definite. So is a request turned
    away to slow down (`SlowDown`, HTTP 429): nothing was carried out. So is one that never
    left (no connection could be made, a connect that timed out, or the SDK refused its
    parameters).
  - **One attempt each.** The lock put, the manifest switch and each batch of prune deletes
    go through a client with no SDK retries: a retry that ended in an answer (a 403, a 412)
    would hide a first attempt still on its way, and the run would let the lock go while it
    lands. A fresh such client is made just before the switch and before the first batch of
    deletes, since the first may have sat idle through the whole tile upload. One turned away
    to slow down is sent again after the `Retry-After` it asks for (1 to
    60 s, 5 s if none), up to six attempts in all, and for deletes the live manifest is checked
    again before each. Any other 5xx keeps the lock held: free it with `unlock` once you have
    checked what is live. So does a batch whose reply lists some keys as failed on the bucket's
    side (`InternalError`, `ServiceUnavailable`), since those deletes may still happen.
  - **Tile puts wind down before the lock goes.** A signal stops new tile puts; the ones already
    running finish (a second signal is ignored meanwhile) before the run releases the lock.
  - **A run killed outright** (power, `kill -9`) leaves the lock held. Once you are sure no
    upload is running, run `lanes_tile.py unlock`. It shows the holder and age (reading this
    machine's id without making one; a damaged id file stops it rather than being replaced, and a
    pid that is not a positive number counts as no process), refuses while
    the holder's pid is still running on this machine, and frees the lock only after you type
    `unlock`, and only if it is still the lock it showed (`If-Match` on its ETag). Run it only
    once the holder has stopped, and a few minutes after, so none of its requests can still
    land. When the pid it names runs another program (a restart gave the pid away), it shows
    that process's command; `unlock --force` then frees the lock after the same typed `unlock`.
  - **Never taken over for being old.** An old lock can belong to a run still going (a prune
    paused mid-batch, a laptop asleep). A run that took it over and rolled back would have its
    live build deleted by that prune when it resumed.
  - **A signal during the lock put** waits for the put to return, as for the manifest put.
    If the put's outcome is unknown (it timed out, but may still land), the run keeps the lock
    rather than leave one that a late put could take silently, and says to run `unlock` once
    it is gone.
  - **A writer that skips the lock** (a manifest put back by hand mid-run): the run follows
    the manifest's ETag. It switches the manifest only if it is still the one the run read
    (`If-Match` on that ETag, or `If-None-Match: *` when there was none). It stops if a
    `head_object` straight after the put shows any ETag but the put's own. It checks the ETag
    again before every batch of prune deletes and stops, deleting nothing more, if it changed;
- R2 returns the same ETag from `put_object`, `head_object` and `get_object`, and the same
  `LastModified` from the last two. `check-r2` checks this. If put and head disagreed, every
  upload would make its build live and then stop at the check after the switch ("another writer
  put one straight after"), leaving it unrecorded; if head and get disagreed, every run would
  read the manifest as put back and hold pruning off. Safe, but loud;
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
`tiles`, `covered`, `populated`, `tile_count` or `sources`. A later `format` was written by a
newer version of this tool and is left alone, with a note to update. It also refuses:
- a `tiles` pattern that is not its own generation's;
- `covered` or `populated` that are not rows of `[x0, x1]` integer runs (`x0 <= x1`, canonical
  row numbers, inside the zoom-14 grid);
- a source without a `name` and a hex `sha256`;
- a `tile_count` that is not the number of tiles in `populated`;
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
{"w":[ …,
  {"g":[-739859694,407515125,-954,416,-2022,883,-1320,576],"id":5671181,
   "t":{"highway":"secondary","oneway":"yes","turn:lanes":"||right"}}, … ],"x":4824,"y":6157}
```

Keys are sorted, so a tile's bytes depend only on what it holds.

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
out=lanes-$(date -u +%Y%m%dT%H%M%SZ)       # a new directory for every refresh
python supabase/imports/lanes_tile.py build $out new-york-latest.osm.pbf florida-latest.osm.pbf &&
  rm new-york-latest.osm.pbf florida-latest.osm.pbf new-york.poly florida.poly &&
  (set -a; . ~/.kova-import/r2.env; set +a; python supabase/imports/lanes_tile.py upload $out --prune)
```

Each step runs only if the one before succeeded, so a failed build never removes the downloads
or uploads an older build left in the directory.

**`build`**
- Writes only into a new directory, or one holding nothing but dotfiles (a path that is a file
  is refused by name, and so are `.` and `..`). A file or a used directory is refused before
  anything is created. One build at a time per directory: a build holds an exclusive `flock`
  on a file beside the directory, `.<dir>.build-lock`, named from the directory's real path (so
  a symlink to it locks the same file), from before it checks the directory again until it
  ends, and a second build started on the same directory stops at once, touching nothing. The
  lock file is never removed, so it stays one file even when a failed build removes the
  directory. A refresh is a fresh
  build, so a way deleted or untagged since last time is not carried over.
- **Reads only read-only copies.** Every extract and boundary is first copied into a hidden
  `.lanes-staging` folder inside the build directory, and everything after (the boundary
  checks, the hashes and timestamps in the manifest, the scan) reads only those copies. So a
  new download written over an extract or boundary mid-build cannot make the manifest describe
  one snapshot while the tiles come from another. The copies are deleted when the build ends,
  failed or not, as are the copies a killed build left in that folder (by its exact name: no
  other dotfolder is touched, and a `.lanes-staging` that is a link or a file is refused). Before
  copying, the build checks for room for the copies plus 2 GB for the tiles, and stops with the
  sizes if there is not (about 1 GB of copies for New York and Florida). A source whose size,
  mtime or inode changes while it is copied (a download still writing it) is refused. A build
  that fails, or is stopped (Ctrl-C, `kill`, a closed terminal), removes just what it writes
  (its `coverage-*.json`, `lanes/` and staging folder, never a file anything else put there
  meanwhile), then the build directory itself if it made it and nothing else is in it, so a
  rerun into it is not refused. An extract or
  boundary inside the build directory is refused before anything is cleared. Signals are
  ignored during that cleanup, and a cleanup that fails is reported, not hidden. A missing
  extract is named, and a build directory that is a symlink to nothing is refused.
- An extract is named by its file name less `.pbf`, `.osm` and `-latest`, in that order
  (`new-york-latest.osm.pbf`, `new-york.osm.pbf` and `new-york.pbf` are all `new-york`). That
  name is the source's `name` in the manifest, its `coverage-<name>.json`, and its boundary
  `<name>.poly`.
- Each extract needs its Geofabrik boundary (`<state>.poly`) beside it. Every boundary is read
  before any extract is scanned. A boundary is refused if it:
  - is cut short (no final `END`, or a hole without its `END`);
  - has anything after its final `END` (a ring there would be left out, and its tiles called
    covered);
  - is empty;
  - has a ring under three points, a line that is not a coordinate pair, or a point that is not
    a place (not a finite number, or outside -180..180 and -90..90);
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
before anything is read; `upload` checks both boto3 and botocore, where the features
live), and it has `put_object`'s `IfNoneMatch` and `IfMatch` (conditional
writes), which the claim, the lock and the manifest switch rely on.

**Before the first real upload**, against a scratch R2 bucket (`R2_BUCKET` names the bucket):
1. Run `check-r2` once. On a throwaway key under `lanes/v1/` it checks that: a second put
   with `If-None-Match: *` is refused with a precondition error and the first bytes are still
   there (the claim and the lock); a put with `If-Match` on a wrong ETag is refused and the
   bytes kept, and one on the right ETag lands (the manifest switch, and the lock going from
   held to free and back); that put, head and get give one ETag, and head and get one
   `LastModified`; that replies carry a `Date` (prune's check of this machine's clock); and
   that a single put's ETag is the MD5 of its body (how upload tells a tile already there, and
   recognises its own manifest put). Then it deletes the key with
   `delete_objects`, pass or fail. That is how prune deletes, so a delete that fails, or leaves
   the key there, fails the check too. No conditional delete is needed anywhere. A bucket that
   fails any check, including by refusing a put after writing it, fails as a whole and names
   each failed check: uploads would not be
   kept apart, so upload from one machine at a time. Any other error (access denied, a network
   error) is shown as is and proves nothing either way. Run it again on the real bucket before
   its first upload.
   **Run on 2026-11-29 against a scratch R2 bucket (boto3 1.44): passed.** R2 refused a second
   `If-None-Match: *` put and an `If-Match` put on a wrong ETag (412, bytes kept), took one on
   the right ETag, gave a single put's MD5 as its ETag with the same ETag from put, head and
   get and the same `LastModified` from head and get, sent a `Date` (on a 404 too), and
   `delete_objects` deleted. Outside `check-r2`: R2 also honours `If-Match` on `delete_object`
   (wrong ETag refused with 412, right one deleted), though nothing here relies on it, and an
   `If-Match` put on a missing key is refused with 412. `SlowDown`/429 was not provoked.
2. Upload a build, upload it again (it should report every tile there), then upload with
   `--prune`.

That checks what the tests can only check against a stub: R2's conditional puts, its ETags
and `LastModified`, and a whole upload, repair and prune.

**`upload`**
Before anything else it takes the bucket lock (see above), and it releases it when the run
ends. It then refuses a build stamped more than five minutes after the bucket's own time (the
`Date` of a reply): one built on a machine with a fast clock would have an id that sorts after
every correct build for as long as the gap lasts.
1. Checks the build directory before sending anything, and stops on any difference:
   - the manifest is whole: `format` 2, its generation is its `built` time, its `tiles` pattern
     names its own generation, `covered` and `populated` are well-formed runs, there is at
     least one source and each has a `name` and `sha256`, and `tile_count` matches `populated`;
   - the tile files are exactly `populated`, under the names it will upload (`<x>/<y>.json`, no
     leading zeros, dotfiles such as `.DS_Store` ignored);
   - each file parses, names its own tile, and holds well-formed ways: an integer `id` (not a
     boolean), string tags, and an even-length integer `g` of at least two points.
2. Reads the live manifest, then checks the generation id against the bucket as above, and
   claims it if it is unused:
   - if it can't be read (access denied, a network error), it stops before writing anything
     and shows the error. The manifest may be fine: fix the credentials or the network and run
     again. **Never delete the manifest for a read error;**
   - if it is a later `format` than 2, it was written by a newer version of this tool: it stops
     and says to update, and the manifest must be left as it is;
   - if it was read but is not a well-formed manifest, it stops before writing anything, and
     says so. Only then, delete `lanes/v1/manifest.json` and upload the last good build
     directory. The history is rebuilt from the bucket, so even `--prune` is safe on that run;
   - if the live build is this one (and the claim says the build directory is that build), it
     lists that generation's tiles in the bucket and puts back any that are missing. A tile
     counts as there only under its exact key (`<x>/<y>.json`, no leading zeros) and with this
     build's bytes, by its ETag (the MD5 of a single-part put, which `check-r2` checks).
     **A tile that was there with other bytes has been served under a key that is cached for a
     year** (`immutable`), so putting it right in the bucket is not enough: `upload` names each
     such key, and they must be purged from Cloudflare's cache (Caching > Configuration > Custom
     Purge, by URL). The keys are named before any is put right, so a run that fails part way
     has already named them all (a rerun would find them right and could not). A publish of a
     build whose tiles are partly there (a resumed upload, a rollback) does the same. A device
     that already fetched one keeps it until its own cache lets go (no app reads tiles yet). If
     the live manifest says anything other than the build's own manifest (put back or edited by
     hand: a tile dropped from `populated`, say), it puts the build's manifest up again, with
     the history completed. That is the recovery when a manifest is put back by hand after its
     tiles were pruned, or tiles were deleted: run `upload` on that build's directory. It can be
     run again safely. If no build directory with the right fingerprint survives, delete the
     manifest key and upload a new build instead. With `--prune`, it also completes the live
     manifest's history from the bucket, and puts the manifest again if that changed it.
     So a manifest copied back by hand, whether a build directory's or a saved live one,
     cannot make prune take a build that was live before the copy went up. Deleting the key and
     uploading is still the cleaner way to recover;
   - if the live build is newer (by generation id, which is its build time), it refuses unless
     `--rollback` is given. This is checked before the id is claimed.
3. Sends every tile under the build's generation that is not already there with this build's
   bytes (a resumed upload, or a rollback to a build that was live before, finds most of them
   there). A tile that was there with other bytes is put right and named for a cache purge,
   as in a repair.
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
is more than two days old. "Two days" is counted back from the bucket's own time, read from
the `Date` of a reply at the moment of the prune, not from this machine's clock, so a local
clock that jumps during the run cannot bring the cutoff forward. A bucket that sends no `Date`
gets no prune at all. A run with `--prune` (and a dry run) also compares this machine's clock
with the bucket's straight after taking the lock, before writing anything, and refuses if they
differ by more than five minutes, since times it stamps (a build retired now) come from this
machine. It reads the `Date` from an error reply too (no manifest yet). A generation missing
from `retired` is never deleted. It can only be missing if it appeared between the history
being written and the listing, for example from another upload under way. The next upload or
prune records it and ages it from then. So an
interrupted upload is cleaned up two days after it is first recorded.

`upload <dir> --prune --dry-run` lists what that prune would delete, each generation with its
file count and recorded retirement, and writes nothing: no lock, tile, manifest or record. It
refuses what the real run would refuse before writing (a newer live build without `--rollback`,
an id held by another build). It completes the live manifest's history in memory as the real
run would, and lists the generations that run would only record as retired now, and those
whose retirement it would move up to the floor (a live manifest put back by hand: no time in it
counts as earlier than its put). If the build is not the live one, the live build counts as
retired now, which no prune takes for two days. The real run can still differ if the bucket
changes in between.

Failed deletes are listed and the command exits with an error. Only keys under a generation
folder (`lanes/v1/gYYYYMMDDTHHMMSSZ/`) are ever deleted: never the manifest, the claims, or
anything else under `lanes/v1/`.

Geofabrik's US extracts are under `north-america/us/<state>/`. The older
`north-america/us/<state>-latest.osm.pbf` path now redirects to a 404.

## Tests

`python -B -m pytest -p no:cacheprovider supabase/imports/test_lanes_tile.py` runs the tests,
leaving no cache files in the repo. `supabase/imports/testdata/new-york.poly` is Geofabrik's
New York boundary as of 2026-11-21, the one this build used. What the tests cover, and the
mutations each known to fail at least one of them, are listed at the top of the test file.

## Licence

The data is OpenStreetMap, © OpenStreetMap contributors, under the ODbL. The app's attribution
screen already credits OSM for lane guidance (`Views/Support/Attribution.swift`).
