"""Tests for lanes_tile.py (needs osmium, pytest):
python -B -m pytest -p no:cacheprovider supabase/imports/test_lanes_tile.py

Each of these mutations fails at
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

- an age-based takeover of the upload lock, or a lock released while a manifest put or prune
  delete is still under way (a signal mid-request, or a request whose outcome is unknown);
- a second build into one directory deleting the first's staging copies;
- the lock released by a delete (whose retry can take the next run's lock) rather than a
  conditional put of a free body, a retried release taken for a change, or a second signal
  cutting the release short;
- Ctrl-C not deferred like SIGTERM, an interrupt mid-request not keeping the lock, or prune
  deletes sent through a client that retries;
- a build lock inside the directory a failed build removes;
- a failed build into a directory it did not make leaving its files, so the rerun is refused;
- the lock put not deferring signals, or its unknown outcome not keeping the lock;
- `check-r2` not checking that a put's ETag is its body's MD5, or passing when the probe's
  `delete_objects` fails;
- a resumed or rolled-back publish re-putting tiles already there, or not naming for a purge
  the ones it put right over other bytes;
- prune trusting a local clock that is off the bucket's;
- the dry run not counting the live build as retired now;
- a refused build leaving a lock file, or the build lock named from the path as given rather
  than the real path;
- per-run in-flight state carried into the next upload in the same process.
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
"""
import datetime, json, math, os, random, re, shutil, sys

import pytest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lanes_tile as lt  # noqa: E402


@pytest.fixture(autouse=True)
def own_host_id(tmp_path_factory):
    """Each test gets its own machine id file, never the real one under ~/.kova-import. Set and put
    back by hand, not with monkeypatch, so a test's monkeypatch.undo() cannot point it home."""
    real = lt.HOST_ID_FILE
    lt.HOST_ID_FILE = str(tmp_path_factory.mktemp("host") / "lanes-host-id")
    yield
    lt.HOST_ID_FILE = real

# A signalised junction in Orlando at (-81.3790, 28.5400), node 2.
#  way 1  comes in from the south, one-way, and ends at it: the approach
#  way 2  leaves north, two-way, with lanes for the next junction 200 m on
#  way 3  the cross street, no lanes
#  way 4  a footway through the junction with a stray lane tag
#  way 6  no highway tag but a lane tag: Overpass's query returns it, so tiles keep it
#  way 10 a primary that ends 20 m from signal 9 with no node within 8 m of it
# Signal 6 is a kilometre from any tagged way.
OSM = """<?xml version='1.0' encoding='UTF-8'?>
<osm version="0.6">
 <node id="1" lat="28.5380" lon="-81.3790"/>
 <node id="2" lat="28.5400" lon="-81.3790"><tag k="highway" v="traffic_signals"/></node>
 <node id="3" lat="28.5418" lon="-81.3790"/>
 <node id="4" lat="28.5400" lon="-81.3810"/>
 <node id="5" lat="28.5400" lon="-81.3770"/>
 <node id="6" lat="28.5500" lon="-81.3790"><tag k="highway" v="traffic_signals"/></node>
 <node id="7" lat="28.5600" lon="-81.3700"><tag k="highway" v="motorway_junction"/></node>
 <node id="8" lat="28.5602" lon="-81.3700"/>
 <node id="9" lat="28.5300" lon="-81.3900"><tag k="highway" v="traffic_signals"/></node>
 <node id="11" lat="28.5290" lon="-81.3900"/>
 <node id="12" lat="28.52982" lon="-81.3900"/>
 <node id="13" lat="28.6500" lon="-81.3000"/>
 <way id="1"><nd ref="1"/><nd ref="2"/><tag k="highway" v="primary"/><tag k="oneway" v="yes"/>
  <tag k="turn:lanes" v="left|through|through;right"/><tag k="name" v="Orange Ave"/></way>
 <way id="2"><nd ref="2"/><nd ref="3"/><tag k="highway" v="primary"/>
  <tag k="turn:lanes:forward" v="left|through"/><tag k="turn:lanes:backward" v=""/></way>
 <way id="3"><nd ref="4"/><nd ref="2"/><nd ref="5"/><tag k="highway" v="residential"/></way>
 <way id="4"><nd ref="4"/><nd ref="5"/><tag k="highway" v="footway"/><tag k="turn:lanes" v="through"/></way>
 <way id="5"><nd ref="7"/><nd ref="8"/><tag k="highway" v="motorway"/></way>
 <way id="6"><nd ref="1"/><nd ref="4"/><tag k="turn:lanes" v="left"/></way>
 <way id="10"><nd ref="11"/><nd ref="12"/><tag k="highway" v="primary"/><tag k="oneway" v="yes"/>
  <tag k="turn:lanes" v="left|through"/></way>
</osm>
"""
POLY = """orlando
1
  -81.50 28.40
  -81.20 28.40
  -81.20 28.70
  -81.50 28.70
END
END
"""
JUNCTION = (-81.3790, 28.5400)
# The same, plus way 8: it refers to node 99, missing from the extract, so it is skipped rather
# than cut short, and the extract is not taken as complete.
SKIP = OSM.replace('<way id="10">', '<way id="8"><nd ref="13"/><nd ref="99"/><tag k="highway" v="primary"/>'
                   '<tag k="turn:lanes" v="left|right"/></way>\n <way id="10">')


def tile_of(p):
    return int(lt.tx(p[0])), int(lt.ty(p[1]))


def segment_metres(p, a, b):
    k = math.cos(math.radians(p[1])) * lt.M_PER_DEG
    ax, ay, bx, by = (a[0] - p[0]) * k, (a[1] - p[1]) * lt.M_PER_DEG, (b[0] - p[0]) * k, (b[1] - p[1]) * lt.M_PER_DEG
    dx, dy = bx - ax, by - ay
    t = max(0, min(1, -(ax * dx + ay * dy) / max(dx * dx + dy * dy, 1e-12)))
    return math.hypot(ax + t * dx, ay + t * dy)


def line_metres(p, line):
    return min(segment_metres(p, a, b) for a, b in zip(line, line[1:]))


def bearing(a, b):
    la1, la2 = math.radians(a[1]), math.radians(b[1])
    dl = math.radians(b[0] - a[0])
    y = math.sin(dl) * math.cos(la2); x = math.cos(la1) * math.sin(la2) - math.sin(la1) * math.cos(la2) * math.cos(dl)
    return (math.degrees(math.atan2(y, x)) + 360) % 360


def approach_lanes(elements, junction, heading):
    """LaneGuidanceService.approachLanes, line for line, on (tags, [(lon, lat)]) elements."""
    best = None
    for tags, geom in elements:
        if len(geom) < 2: continue
        nearest = min(range(len(geom)), key=lambda i: lt.metres(junction, geom[i]))
        if lt.metres(junction, geom[nearest]) > 8: continue
        ahead, behind = min(nearest + 1, len(geom) - 1), max(nearest - 1, 0)
        if ahead == behind: continue
        way_bearing = bearing(geom[behind], geom[ahead])
        one_way = tags.get("oneway") == "yes"
        if heading is not None:
            raw = abs(heading - way_bearing) % 360
            alignment = 360 - raw if raw > 180 else raw
            if not (alignment < 60 or alignment > 120): continue
            forward = alignment < 60
        elif one_way:
            forward = True
        else:
            continue
        if one_way and not forward: continue
        value = tags.get("turn:lanes:forward" if forward else "turn:lanes:backward")
        if value is None:
            value = tags.get("turn:lanes") if (one_way or "turn:lanes:forward" not in tags) else None
        if not value: continue
        score = lt.metres(junction, geom[-1] if forward else geom[0])
        if score > 25: continue
        if best is None or score < best[0]: best = (score, value)
    return best and best[1]


def fixture(tmp_path, name="orlando", osm=OSM):
    src = tmp_path / f"{name}-latest.osm"
    src.write_text(osm)
    (tmp_path / f"{name}.poly").write_text(POLY)
    return str(src)


NOW = datetime.datetime(2026, 11, 22, 18, 0, tzinfo=datetime.timezone.utc)
STAMP = "2026-11-21T21:20:51Z"


REAL_EXTRACT_INFO = lt.extract_info


@pytest.fixture(autouse=True)
def stamped(monkeypatch):
    """Geofabrik extracts carry their replication timestamp; the XML fixtures cannot. A build of
    several extracts needs one on each, so here every extract is of one moment unless a test
    says otherwise."""
    real = REAL_EXTRACT_INFO
    def info(src, poly):
        i = real(src, poly)
        return {**i, "timestamp": i["timestamp"] or STAMP}
    monkeypatch.setattr(lt, "extract_info", info)


def build(tmp_path, sources, name="out", now=NOW):
    out = tmp_path / name
    lt.build(str(out), sources, now=now)
    return out, json.loads((out / "lanes/v1/manifest.json").read_text())


def read_tile(out, manifest, X, Y):
    return json.loads((out / manifest["tiles"].format(x=X, y=Y)).read_text())


def is_in(runs, X, Y):
    return any(x0 <= X <= x1 for x0, x1 in runs.get(str(Y), runs.get(Y, [])))


# Tags and coordinates

def test_lane_tags_keeps_only_lane_ways_and_their_lane_tags():
    assert lt.lane_tags({"highway": "primary", "name": "x"}) is None
    assert lt.lane_tags({"turn:lanes": ""}) is None
    assert lt.lane_tags({"turn:lanes": "left"}) == {"turn:lanes": "left"}
    assert lt.lane_tags({"highway": "primary", "oneway": "yes", "name": "Main", "turn:lanes:forward": "left|through",
                         "turn:lanes:backward": "", "lanes": "3"}) == {
        "highway": "primary", "oneway": "yes", "turn:lanes:forward": "left|through", "turn:lanes:backward": ""}


def test_coordinates_are_exactly_osms():
    random.seed(1)
    pts = [(random.randint(-1_800_000_000, 1_800_000_000), random.randint(-850_000_000, 850_000_000)) for _ in range(300)]
    assert lt.decode(lt.encode(pts)) == [(x / 1e7, y / 1e7) for x, y in pts]
    assert lt.encode([(-813790000, 285400000), (-813790000, 285418000)]) == [-813790000, 285400000, 0, 18000]


# Which tiles a way goes in

def test_the_junctions_tile_holds_every_way_within_30_m():
    """Fuzzed near tile corners, with ways from a few metres to a few kilometres long."""
    random.seed(7)
    checked = 0
    for _ in range(6000):
        cx, cy = random.randint(0, lt.N - 1), int(lt.ty(random.uniform(24.5, 48.0)))
        j = (lt.tile_lon(cx) + random.uniform(-0.0008, 0.0008), lt.tile_lat(cy) + random.uniform(-0.0008, 0.0008))
        spread = random.choice([0.0012, 0.0012, 0.02])
        start = (j[0] + random.uniform(-spread, spread), j[1] + random.uniform(-spread, spread))
        way = [start]
        for _ in range(random.randint(1, 6)):
            way.append((way[-1][0] + random.uniform(-spread, spread), way[-1][1] + random.uniform(-spread, spread)))
        if line_metres(j, way) > 30: continue
        checked += 1
        assert tile_of(j) in lt.tiles_for(way), (j, way)
    assert checked > 400


@pytest.mark.parametrize("lat", [25.0, 45.0])
@pytest.mark.parametrize("axis", ["x", "y"])
def test_the_reach_across_a_tile_edge_is_30_m_at_any_latitude(lat, axis):
    """A junction 0.5 m inside a tile's west (or north) edge, and a way wholly in the next tile
    29.5 m from it. Lowering the buffer under 30 m, or measuring it in equator metres (28 m at
    45 degrees), loses the way."""
    X, Y = tile_of((-75.0, lat))
    mid_lon, mid_lat = lt.tile_lon(X + 0.5), lt.tile_lat(Y + 0.5)
    m_lon = lt.M_PER_DEG * math.cos(math.radians(mid_lat))
    if axis == "x":
        j = (lt.tile_lon(X) + 0.5 / m_lon, mid_lat)
        way = [(j[0] - 29.5 / m_lon, mid_lat - 0.001), (j[0] - 29.5 / m_lon, mid_lat + 0.001)]
        assert tile_of(way[0]) == (X - 1, Y)
    else:
        j = (mid_lon, lt.tile_lat(Y) - 0.5 / lt.M_PER_DEG)
        way = [(mid_lon - 0.001, j[1] + 29.5 / lt.M_PER_DEG), (mid_lon + 0.001, j[1] + 29.5 / lt.M_PER_DEG)]
        assert tile_of(way[0]) == (X, Y - 1)
    assert tile_of(j) == (X, Y) and 29 < line_metres(j, way) < 30
    assert (X, Y) in lt.tiles_for(way)
    assert (X, Y) not in lt.tiles_for(way, buffer_m=28)


def test_a_long_diagonal_way_goes_in_the_tiles_along_it_not_its_whole_box():
    way = [(-81.40 + i * 0.001, 28.50 + i * 0.001) for i in range(80)]   # about 11 km, 80 nodes
    tiles = lt.tiles_for(way)
    xs = [t[0] for t in tiles]; ys = [t[1] for t in tiles]
    assert len(tiles) < (max(xs) - min(xs) + 1) * (max(ys) - min(ys) + 1) / 2
    for p in way:
        assert tile_of(p) in tiles


def test_across_the_antimeridian():
    y = int(lt.ty(40.0))
    near = lt.tiles_for([(179.99990, 40.0), (179.99995, 40.0)])
    assert (lt.N - 1, y) in near and (0, y) in near
    crossing = lt.tiles_for([(179.9999, 40.0), (-179.9999, 40.0)])     # 17 m, the short way round
    assert {(lt.N - 1, y), (0, y)} <= crossing and len(crossing) <= 6
    assert lt.metres((179.9999, 40.0), (-179.9999, 40.0)) < 20


# The coverage grid

@pytest.mark.parametrize("lat", [24.6, 28.5, 40.7, 42.0, 45.0])
def test_grid_finds_every_point_within_r_as_brute_force_does(lat):
    random.seed(int(lat * 10))
    grid = lt.Grid(25, lat + 0.05)
    pts = [(-81 + random.uniform(-0.01, 0.01), lat + random.uniform(-0.01, 0.01)) for _ in range(1500)]
    for p in pts: grid.add(p)
    for _ in range(300):
        q = (-81 + random.uniform(-0.01, 0.01), lat + random.uniform(-0.01, 0.01))
        assert sorted(p for p, _ in grid.near(q)) == sorted(p for p in pts if lt.metres(p, q) <= 25)
    # Pairs at 24 to 25 m in every direction, the case a per-point cosine missed.
    for _ in range(500):
        a = (-74 + random.uniform(-1, 1), lat)
        ang, d = random.uniform(0, 2 * math.pi), random.uniform(24, 24.99)
        b = (a[0] + d * math.sin(ang) / (lt.M_PER_DEG * math.cos(math.radians(lat))), a[1] + d * math.cos(ang) / lt.M_PER_DEG)
        if lt.metres(a, b) > 25: continue
        g = lt.Grid(25, lat + 0.05); g.add(b)
        assert g.near(a), (a, b)


def test_grid_finds_the_pair_a_reviewer_found_missed():
    g = lt.Grid(25, 28.6)
    g.add((-81.3787777688291, 28.54013723303406))
    assert g.near((-81.37898, 28.54))


# Reading an extract and measuring coverage

def test_scan_reads_lane_ways_and_skips_incomplete_ones(tmp_path):
    assert lt.scan(fixture(tmp_path))[3] == 0
    ways, junctions, roads, skipped = lt.scan(fixture(tmp_path, "skip", SKIP))
    assert sorted(w[0] for w in ways) == [1, 2, 4, 6, 10]
    assert skipped == 1                                     # way 8: node 99 missing
    w1 = next(w for w in ways if w[0] == 1)
    assert w1[1] == {"highway": "primary", "oneway": "yes", "turn:lanes": "left|through|through;right"}
    assert w1[2] == [(-813790000, 285380000), (-813790000, 285400000)]
    assert len(junctions["traffic_signals"]) == 3 and len(junctions["motorway_junction"]) == 1


def test_coverage_counts(tmp_path):
    report = lt.coverage(*lt.scan(fixture(tmp_path))[:3])
    assert report["roads"]["primary"]["ways"] == 3 and report["roads"]["primary"]["ways_with_lanes"] == 3
    assert report["roads"]["residential"] == {"ways": 1, "km": 0, "ways_with_lanes": 0, "km_with_lanes": 0, "pct_km": 0.0}
    assert "footway" not in report["roads"]
    # Signal 2: way 1 ends at it (both counts). Signal 9: way 10 ends 20 m away but no node
    # within 8 m (near_end only). Signal 6: nothing.
    assert report["junctions"]["traffic_signals"] == {"nodes": 3, "near_end": 2, "app_test": 1,
                                                       "pct_near_end": 66.67, "pct_app_test": 33.33}
    assert report["junctions"]["motorway_junction"]["near_end"] == 0
    assert report["tagged_ways"] == 5


@pytest.mark.parametrize("tags,start_at_signal,counts", [
    ({"highway": "primary", "turn:lanes:both_ways": "left"}, False, False),     # not a key the app reads
    ({"highway": "primary", "oneway": "yes", "turn:lanes:backward": "left"}, False, False),  # one-way, backward only
    ({"highway": "footway", "turn:lanes": "left"}, False, True),                # the app does not look at highway
    ({"turn:lanes": "left"}, False, True),                                       # nor need it
    ({"highway": "primary", "oneway": "yes", "turn:lanes": "left"}, True, False),  # one-way leaving the signal
    ({"highway": "primary", "turn:lanes:forward": "left"}, True, False),        # forward lanes end 200 m on
    ({"highway": "primary", "turn:lanes:backward": "left"}, True, True),        # backward lanes end here
    ({"highway": "primary", "turn:lanes": "left"}, True, True),                 # two-way plain value: both ways
    ({"highway": "primary", "turn:lanes:forward": "left", "turn:lanes": "x"}, True, False),  # no fallback with :forward
])
def test_app_test_follows_approachLanes_per_direction(tags, start_at_signal, counts):
    pts = [(-813790000, 285380000), (-813790000, 285400000)]
    if start_at_signal: pts = [(-813790000, 285400000), (-813790000, 285418000)]
    report = lt.coverage([(1, tags, pts)], {"traffic_signals": [JUNCTION], "motorway_junction": []},
                         {c: [0, 0, 0, 0] for c in lt.DRIVABLE})
    assert report["junctions"]["traffic_signals"]["near_end"] == 1
    assert report["junctions"]["traffic_signals"]["app_test"] == (1 if counts else 0)


# Building

def test_build_writes_tiles_the_app_reads_like_overpass(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    tile = read_tile(out, m, X, Y)
    assert tile["x"] == X and tile["y"] == Y
    ids = [w["id"] for w in tile["w"]]
    assert ids == sorted(ids) and {1, 2, 4, 6} <= set(ids)
    elements = [(w["t"], lt.decode(w["g"])) for w in tile["w"]]
    # Every tagged way within 30 m of the junction, as Overpass's `around:30` gives, is here.
    ways, *_ = lt.scan(fixture(tmp_path))
    near = {wid for wid, _, pts in ways if line_metres(JUNCTION, [(x / 1e7, y / 1e7) for x, y in pts]) <= 30}
    assert near <= set(ids)
    # Driving north: way 1's lanes, not way 2's (the road out) nor the cross street's.
    assert approach_lanes(elements, JUNCTION, 0) == "left|through|through;right"
    # Driving south into it: way 2 runs backward and its backward value is empty; nothing.
    assert approach_lanes(elements, JUNCTION, 180) is None
    # No heading: the one-way still counts, the two-way is skipped.
    assert approach_lanes(elements, JUNCTION, None) == "left|through|through;right"


def test_build_writes_the_manifest(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    assert m["format"] == 2 and m["generation"] == "g20261122T180000Z" and m["built"] == "2026-11-22T18:00:00Z"
    assert m["tiles"] == "lanes/v1/g20261122T180000Z/14/{x}/{y}.json"
    assert lt.from_runs(m["populated"]) == lt.local_tiles(str(out), m["generation"]) and m["tile_count"] == len(lt.local_tiles(str(out), m["generation"]))
    src = m["sources"][0]
    assert src["name"] == "orlando" and "timestamp" in src and src["skipped_incomplete_ways"] == 0
    assert len(src["sha256"]) == 64 and len(src["boundary_sha256"]) == 64
    assert is_in(m["covered"], *tile_of(JUNCTION))
    assert (out / "coverage-orlando.json").exists()


def test_an_extract_with_an_incomplete_way_covers_nothing(tmp_path, capsys):
    out, m = build(tmp_path, [fixture(tmp_path, "skip", SKIP)])
    assert m["sources"][0]["skipped_incomplete_ways"] == 1
    assert m["covered"] == {} and m["tile_count"] > 0         # tiles still written, none relied on
    assert "none of its tiles is covered" in capsys.readouterr().out


def test_two_extracts_with_one_name_are_refused(tmp_path):
    a = fixture(tmp_path)
    other = tmp_path / "b"; other.mkdir()
    b = fixture(other)
    with pytest.raises(SystemExit):
        lt.build(str(tmp_path / "out"), [a, b])


def test_tiles_list_ways_by_id_whatever_order_they_come_in(tmp_path):
    pts = [(-813790000, 285380000), (-813790000, 285400000)]
    tiles = lt.build_tiles([(9, {"turn:lanes": "a"}, pts), (3, {"turn:lanes": "b"}, pts), (5, {"turn:lanes": "c"}, pts)])
    lt.write_tiles(tiles, str(tmp_path), "g1")
    X, Y = tile_of(JUNCTION)
    body = json.loads((tmp_path / f"lanes/v1/g1/14/{X}/{Y}.json").read_text())
    assert [w["id"] for w in body["w"]] == [3, 5, 9]


def poly_text(ring, holes=()):
    body = "x\n1\n" + "".join(f"  {lon} {lat}\n" for lon, lat in ring) + "END\n"
    for i, h in enumerate(holes):
        body += f"!h{i}\n" + "".join(f"  {lon} {lat}\n" for lon, lat in h) + "END\n"
    return body + "END\n"


def covered_of(tmp_path, ring, holes=()):
    (tmp_path / "x.poly").write_text(poly_text(ring, holes))
    return lt.covered_tiles(lt.read_poly(str(tmp_path / "x.poly")))


def inside(p, ring):
    c = False
    for a, b in zip(ring, ring[1:] + ring[:1]):
        if (a[1] > p[1]) != (b[1] > p[1]) and p[0] < a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1]):
            c = not c
    return c


def test_every_covered_tile_is_40_m_inside_an_irregular_boundary(tmp_path):
    """Checked independently: each covered tile's centre is inside, and no point of the boundary
    (sampled every few metres) comes within 40 m of the tile's rectangle."""
    ring = [(-81.50, 28.40), (-81.31, 28.43), (-81.22, 28.38), (-81.205, 28.55), (-81.33, 28.52),
            (-81.29, 28.66), (-81.47, 28.69), (-81.44, 28.55)]          # concave, nothing axis-aligned
    covered = lt.from_runs(covered_of(tmp_path, ring))
    assert len(covered) > 30
    dense = []
    for a, b in zip(ring, ring[1:] + ring[:1]):
        n = int(lt.metres(a, b) / 4) + 1
        dense += [(a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n) for i in range(n)]
    for X, Y in covered:
        w, e, n_, s = lt.tile_lon(X), lt.tile_lon(X + 1), lt.tile_lat(Y), lt.tile_lat(Y + 1)
        assert inside((lt.tile_lon(X + 0.5), lt.tile_lat(Y + 0.5)), ring)
        for p in dense:
            q = (min(max(p[0], w), e), min(max(p[1], s), n_))       # nearest point of the rectangle
            assert lt.metres(p, q) >= 40, ((X, Y), p)
    # And it is not merely empty: tiles whose centre is inside but that come too close are left out.
    centre_inside = {(x, y) for x in range(min(c[0] for c in covered) - 3, max(c[0] for c in covered) + 4)
                     for y in range(min(c[1] for c in covered) - 3, max(c[1] for c in covered) + 4)
                     if inside((lt.tile_lon(x + 0.5), lt.tile_lat(y + 0.5)), ring)}
    assert len(centre_inside - covered) > 10


def test_a_tile_wholly_inside_but_within_40_m_is_not_covered(tmp_path):
    X, Y = tile_of(JUNCTION)
    m_lon = lt.M_PER_DEG * math.cos(math.radians(lt.tile_lat(Y + 0.5)))
    west = lt.tile_lon(X) - 20 / m_lon                          # 20 m west of the tile's west edge
    ring = [(west, 28.40), (-81.20, 28.40), (-81.20, 28.70), (west, 28.70)]
    covered = covered_of(tmp_path, ring)
    assert not is_in(covered, X, Y)
    assert is_in(covered, X + 1, Y)
    ring = [(lt.tile_lon(X) - 60 / m_lon, 28.40)] + ring[1:3] + [(lt.tile_lon(X) - 60 / m_lon, 28.70)]
    assert is_in(covered_of(tmp_path, ring), X, Y)              # 60 m: covered


def test_a_holed_boundary_leaves_the_hole_uncovered(tmp_path):
    ring = [(-81.50, 28.40), (-81.20, 28.40), (-81.20, 28.70), (-81.50, 28.70)]
    hole = [(-81.40, 28.50), (-81.30, 28.50), (-81.30, 28.60), (-81.40, 28.60)]
    covered = covered_of(tmp_path, ring, [hole])
    assert not is_in(covered, *tile_of((-81.35, 28.55)))
    assert is_in(covered, *tile_of((-81.45, 28.45)))


def test_a_long_diagonal_boundary_edge_does_not_uncover_its_whole_box(tmp_path):
    """The bug that left Midtown Manhattan out: a tile 5 km in from a long diagonal edge, inside
    the edge's box, is still covered."""
    covered = covered_of(tmp_path, [(-81.50, 28.40), (-81.20, 28.40), (-81.20, 28.70)])
    assert is_in(covered, *tile_of((-81.25, 28.48)))
    assert not is_in(covered, *tile_of((-81.40, 28.60)))       # outside, above the diagonal


def test_a_boundary_across_the_antimeridian_is_refused(tmp_path):
    (tmp_path / "x.poly").write_text(poly_text([(179.9, 51.0), (-179.9, 51.0), (-179.9, 52.0), (179.9, 52.0)]))
    with pytest.raises(SystemExit):
        lt.read_poly(str(tmp_path / "x.poly"))


def test_runs():
    assert lt.to_runs({(1, 5), (2, 5), (3, 5), (7, 5), (4, 6)}) == {5: [(1, 3), (7, 7)], 6: [(4, 4)]}
    a = {5: [(1, 3)], 6: [(10, 12)]}
    b = {5: [(4, 6), (9, 9)], 7: [(0, 0)]}
    assert lt.merge_runs(a, b) == {5: [(1, 6), (9, 9)], 6: [(10, 12)], 7: [(0, 0)]}
    assert lt.merge_runs({}, b) == b and lt.merge_runs(a, {}) == a
    assert lt.merge_runs({5: [(1, 5)]}, {5: [(3, 8)]}) == {5: [(1, 8)]}
    assert lt.from_runs({"5": [[1, 2]]}) == {(1, 5), (2, 5)}


def test_build_refuses_a_used_directory_and_a_missing_boundary(tmp_path):
    out = tmp_path / "out"; out.mkdir(); (out / "old").write_text("x")
    with pytest.raises(SystemExit):
        lt.build(str(out), [fixture(tmp_path)])
    src = tmp_path / "nopoly-latest.osm"; src.write_text(OSM)
    with pytest.raises(SystemExit):
        lt.build(str(tmp_path / "fresh"), [str(src)])
    finder = tmp_path / "finder"; finder.mkdir(); (finder / ".DS_Store").write_text("x")
    lt.build(str(finder), [fixture(tmp_path)], now=NOW)       # a dotfile alone is not a used directory


def test_two_extracts_make_one_build_with_both_boundaries(tmp_path):
    second = OSM.replace('<way id="10">', '<way id="20"><nd ref="1"/><nd ref="4"/><tag k="highway" v="secondary"/>'
                         '<tag k="turn:lanes" v="right"/></way>\n <way id="10">')
    a = fixture(tmp_path, "a")
    b_dir = tmp_path / "b"; b_dir.mkdir()
    (b_dir / "b-latest.osm").write_text(second)
    (b_dir / "b.poly").write_text(poly_text([(-81.10, 28.40), (-80.80, 28.40), (-80.80, 28.70), (-81.10, 28.70)]))
    out, m = build(tmp_path, [a, str(b_dir / "b-latest.osm")])
    X, Y = tile_of(JUNCTION)
    ids = [w["id"] for w in read_tile(out, m, X, Y)["w"]]
    assert ids.count(1) == 1 and 20 in ids
    assert [s["name"] for s in m["sources"]] == ["a", "b"]
    assert is_in(m["covered"], X, Y) and is_in(m["covered"], *tile_of((-80.95, 28.55)))
    assert not is_in(m["covered"], *tile_of((-81.15, 28.55)))  # the gap between the two


@pytest.mark.parametrize("ahead_m,counts", [(24, True), (26, False), (30, False)])
def test_app_test_takes_25_m_as_the_end_of_an_approach(ahead_m, counts):
    """A one-way through the signal node, ending `ahead_m` beyond it: the 8 m node gate passes
    (the signal is a node), so only the 25 m end gate decides."""
    j7 = (-813790000, 285400000)
    pts = [(j7[0], j7[1] - 1000 * 90), j7, (j7[0], j7[1] + round(ahead_m / lt.M_PER_DEG * 1e7))]
    report = lt.coverage([(1, {"oneway": "yes", "turn:lanes": "left"}, pts)],
                         {"traffic_signals": [JUNCTION], "motorway_junction": []}, {c: [0, 0, 0, 0] for c in lt.DRIVABLE})
    assert report["junctions"]["traffic_signals"]["app_test"] == (1 if counts else 0)
    assert report["junctions"]["traffic_signals"]["near_end"] == (1 if counts else 0)


NY_POLY = os.path.join(os.path.dirname(os.path.abspath(__file__)), "testdata", "new-york.poly")


@pytest.fixture(scope="module")
def ny_covered():
    return lt.covered_tiles(lt.read_poly(NY_POLY))


@pytest.mark.parametrize("place,lonlat,expected", [
    ("Midtown", (-73.9855, 40.7580), True),
    ("Staten Island", (-74.15, 40.58), True),
    ("Buffalo", (-78.8784, 42.8864), True),
    ("Battery Park", (-74.0154, 40.7033), False),
    ("Wall Street", (-74.009, 40.706), False),
    ("Washington Heights", (-73.9396, 40.8417), False),
    ("Yonkers", (-73.8988, 40.9312), False),
    ("Port Chester", (-73.6657, 41.0018), False),
    ("Jersey City", (-74.0776, 40.7178), False),
])
def test_the_real_new_york_boundary(place, lonlat, expected, ny_covered):
    """Geofabrik's new-york.poly (2026-11-21), checked in: the places the doc names."""
    assert is_in(ny_covered, *tile_of(lonlat)) == expected, place


# Uploading

def etag(body):
    import hashlib
    return '"%s"' % hashlib.md5(body).hexdigest()


class Missing(Exception):
    response = {"Error": {"Code": "NoSuchKey"}}


class Denied(Exception):
    response = {"Error": {"Code": "AccessDenied"}}


class Taken(Exception):
    response = {"Error": {"Code": "PreconditionFailed"}}


class Body:
    def __init__(self, data): self.data = data
    def read(self): return self.data


class FakeS3:
    def __init__(self, existing=None, fail_put=None, fail_delete=(), read_error=None):
        # key -> (body, last modified)
        self.objects = dict(existing or {}); self.order = []; self.deleted = []; self.headers = {}
        self.fail_put, self.fail_delete, self.read_error = fail_put, set(fail_delete), read_error
        self.clock = NOW
    def get_object(self, Bucket, Key):
        if self.read_error: raise self.read_error
        if Key not in self.objects: raise Missing()
        return {"Body": Body(self.objects[Key][0]), "LastModified": self.objects[Key][1], "ETag": etag(self.objects[Key][0])}
    def dated(self):
        import email.utils           # the bucket's own time, which prune counts two days back on
        return {"HTTPHeaders": {"date": email.utils.format_datetime(self.clock, usegmt=True)}}
    def head_object(self, Bucket, Key):
        if Key not in self.objects:
            e = Missing(); e.response = {**Missing.response, "ResponseMetadata": self.dated()}; raise e
        return {"LastModified": self.objects[Key][1], "ETag": etag(self.objects[Key][0]),
                "ResponseMetadata": self.dated()}
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, IfMatch=None):
        if Key == self.fail_put: raise OSError("network")
        if IfNoneMatch == "*" and Key in self.objects: raise Taken()
        if IfMatch is not None and (Key not in self.objects or etag(self.objects[Key][0]) != IfMatch): raise Taken()
        self.objects[Key] = (Body, self.clock); self.headers[Key] = (ContentType, CacheControl)
        if Key not in (lt.RECORD, lt.LOCK): self.order.append(Key)     # tests follow tiles and the manifest
        return {"ETag": etag(Body)}
    def list_objects_v2(self, Bucket, Prefix, ContinuationToken=None, Delimiter=None):
        keys = sorted(k for k in self.objects if k.startswith(Prefix))
        start = int(ContinuationToken or 0)
        if Delimiter:
            prefixes = sorted({Prefix + k[len(Prefix):].split(Delimiter)[0] + Delimiter
                               for k in keys if Delimiter in k[len(Prefix):]})
            page, more = prefixes[start:start + 2], start + 2 < len(prefixes)
            return {"CommonPrefixes": [{"Prefix": p} for p in page], "IsTruncated": more,
                    **({"NextContinuationToken": str(start + 2)} if more else {})}
        start = int(ContinuationToken or 0)
        page, more = keys[start:start + 2], start + 2 < len(keys)
        return {"Contents": [{"Key": k, "LastModified": self.objects[k][1], "ETag": etag(self.objects[k][0])} for k in page],
                "IsTruncated": more,
                **({"NextContinuationToken": str(start + 2)} if more else {})}
    def delete_objects(self, Bucket, Delete):
        assert len(Delete["Objects"]) <= 1000
        errors = []
        for o in Delete["Objects"]:
            if o["Key"] in self.fail_delete: errors.append({"Key": o["Key"], "Code": "AccessDenied"}); continue
            if o["Key"] != lt.LOCK: self.deleted.append(o["Key"])
            self.objects.pop(o["Key"], None)      # S3 takes a delete of a missing key
        return {"Errors": errors} if errors else {}
    def generations(self):
        return sorted({k.split("/")[2] for k in self.objects if k.startswith("lanes/v1/g")})


def days_ago(n): return NOW - datetime.timedelta(days=n)


def free(s3):
    """The upload lock is free: never taken, or freed (a release puts a free body over it)."""
    if lt.LOCK not in s3.objects: return True
    try: return json.loads(s3.objects[lt.LOCK][0]).get("free") is True
    except ValueError: return False


def but_lock(objects):
    return {k: v for k, v in objects.items() if k != lt.LOCK}


def live_manifest(generation, built, retired=(), sources=("orlando",), **fields):
    return json.dumps({"format": 2, "generation": generation, "built": built, "tiles": f"lanes/v1/{generation}/14/{{x}}/{{y}}.json",
                       "covered": {}, "populated": {}, "tile_count": 0, "retired": list(retired),
                       "sources": [{"name": n, "sha256": "0" * 64} for n in sources], **fields}).encode()


def test_upload_sends_the_generation_then_the_manifest(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    tiles = sorted(m["tiles"].format(x=x, y=y) for x, y in lt.from_runs(m["populated"]))
    assert s3.order[0] == f"lanes/v1/builds/{m['generation']}.json"    # the build's claim on its id first
    assert sorted(s3.order[1:-1]) == tiles and s3.order[-1] == "lanes/v1/manifest.json"
    assert all(s3.headers[k] == ("application/json", "public, max-age=31536000, immutable") for k in tiles)
    assert s3.headers["lanes/v1/manifest.json"] == ("application/json", "public, max-age=3600")
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"] == []
    assert "retired" not in json.loads((out / "lanes/v1/manifest.json").read_text())   # build dir untouched


def test_upload_refuses_a_directory_that_does_not_match_its_manifest(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    (out / m["tiles"].format(x=X, y=Y)).unlink()
    s3 = FakeS3()
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert s3.order == []


def test_upload_ignores_finder_files(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    root = out / f"lanes/v1/{m['generation']}/14"
    (root / ".DS_Store").write_text("x")
    (next(p for p in root.iterdir() if p.is_dir()) / ".DS_Store").write_text("x")
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert s3.order[-1] == "lanes/v1/manifest.json"


def test_a_failed_tile_upload_never_makes_the_build_live(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    s3 = FakeS3(fail_put=m["tiles"].format(x=X, y=Y))
    with pytest.raises(OSError):
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "lanes/v1/manifest.json" not in s3.order and s3.deleted == []


def test_an_unreadable_live_manifest_stops_everything(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3(read_error=Denied())
    with pytest.raises(Denied):
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    s3 = FakeS3({"lanes/v1/manifest.json": (b"<html>oops</html>", days_ago(1))})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "not a manifest" in str(e.value)
    assert s3.order == [] and s3.deleted == []


def test_an_older_build_does_not_replace_a_newer_one_without_rollback(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])                 # built 2026-11-22
    newer = {"lanes/v1/manifest.json": (live_manifest("g20261125T000000Z", "2026-11-25T00:00:00Z"), days_ago(0))}
    s3 = FakeS3(newer)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert "--rollback" in str(e.value) and s3.order == []
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == "g20261122T180000Z"


def test_quick_republishes_keep_every_generation_a_reader_may_hold(tmp_path, capsys):
    """A live for a month; B published; C ten minutes later with --prune. A stopped being live
    ten minutes ago, so it stays. Two days on, prune takes A and B, never C."""
    t = NOW
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261022T000000Z", "2026-10-22T00:00:00Z",
                                                          sources=("orlando", "new-york")), days_ago(31)),
                 "lanes/v1/g20261022T000000Z/14/1/1.json": (b"x", days_ago(31)),
                 "trees/v1/14/1/1.json": (b"x", days_ago(90))})
    b, _ = build(tmp_path, [fixture(tmp_path)], "b", now=t)
    c, _ = build(tmp_path, [fixture(tmp_path)], "c", now=t + datetime.timedelta(minutes=5))
    s3.clock = t
    lt.upload(str(b), prune=False, s3=s3, bucket="b", now=t)
    assert "drops ['new-york']" in capsys.readouterr().out
    s3.clock = t + datetime.timedelta(minutes=10)
    lt.upload(str(c), prune=True, s3=s3, bucket="b", now=s3.clock)
    assert s3.generations() == ["g20261022T000000Z", "g20261122T180000Z", "g20261122T180500Z"]
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert [r["generation"] for r in live["retired"]] == ["g20261022T000000Z", "g20261122T180000Z"]
    # Re-running the live build with --prune two days later uploads nothing and prunes the rest.
    later = t + datetime.timedelta(days=2, hours=1)
    s3.order, s3.clock = [], later
    lt.upload(str(c), prune=True, s3=s3, bucket="b", now=later)
    assert s3.order == []
    assert s3.generations() == ["g20261122T180500Z"] and "trees/v1/14/1/1.json" in s3.objects


def test_a_generation_that_appears_later_is_recorded_then_pruned_two_days_on(tmp_path):
    """Generations that show up after the live one was published (an interrupted upload) are
    recorded as retired by the next prune and deleted by one two days after that, every tile of
    them, across list pages."""
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    stray = {"lanes/v1/g20261001T000000Z/14/1/%d.json" % i: (b"x", days_ago(52)) for i in range(5)}
    s3.objects.update(stray)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)               # already live: prune only
    assert s3.deleted == []
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"] == [
        {"generation": "g20261001T000000Z", "retired": "2026-11-22T18:00:00Z"}]
    s3.clock = NOW + datetime.timedelta(days=2, hours=1)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=s3.clock)
    assert sorted(s3.deleted) == sorted(stray)


def test_prune_reports_failed_deletes_from_any_batch(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3(fail_delete=["lanes/v1/g20261001T000000Z/14/1/0000.json"])
    s3.objects.update({"lanes/v1/g20261001T000000Z/14/1/%04d.json" % i: (b"x", days_ago(52)) for i in range(1001)})
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)               # records it as retired now
    s3.clock = NOW + datetime.timedelta(days=3)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=s3.clock)
    assert "1 deletes failed" in str(e.value) and len(s3.deleted) == 1000


def test_an_extract_with_no_lane_ways_builds_and_uploads(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path, "empty", '<?xml version="1.0"?><osm version="0.6"></osm>')])
    assert m["tile_count"] == 0 and m["populated"] == {} and m["covered"]
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert s3.order == ["lanes/v1/builds/g20261122T180000Z.json", "lanes/v1/manifest.json"]


def test_upload_needs_a_finished_build(tmp_path):
    with pytest.raises(SystemExit):
        lt.upload(str(tmp_path), prune=False, s3=FakeS3(), bucket="b")


def test_main_rejects_unknown_commands_and_missing_arguments():
    for argv in (["x", "uplaod", "out"], ["x", "build", "out"], ["x"]):
        with pytest.raises(SystemExit):
            lt.main(argv)


def bucket_with(live, *gens, extra=()):
    """A bucket whose live manifest is `live` (bytes or None) and with one tile per
    (generation, days since upload); `extra` keys too."""
    objects = {f"lanes/v1/{g}/14/1/1.json": (b"x", days_ago(age)) for g, age in gens}
    if live is not None: objects["lanes/v1/manifest.json"] = (live, days_ago(30))
    for k in extra: objects[k] = (b"x", days_ago(9))
    return FakeS3(objects)


@pytest.mark.parametrize("hours,kept", [(47, True), (49, False)])
def test_prune_keeps_a_retired_generation_two_days_from_retirement(tmp_path, hours, kept):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    retired = (NOW - datetime.timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")
    s3 = bucket_with(live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z",
                                   retired=[{"generation": "g20260901T000000Z", "retired": retired}]),
                     ("g20260901T000000Z", 80), ("g20261001T000000Z", 52))
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert ("g20260901T000000Z" in s3.generations()) == kept
    assert "g20261001T000000Z" in s3.generations()               # replaced just now


def test_a_lost_history_never_lets_prune_take_what_readers_may_hold(tmp_path):
    """The live manifest deleted by hand (or one with no `retired`): every generation in the
    bucket is taken as retired now, so prune keeps them all for two days."""
    out, _ = build(tmp_path, [fixture(tmp_path)])
    for live in (None, live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z")):
        s3 = bucket_with(live, ("g20260901T000000Z", 80), ("g20261001T000000Z", 52))
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
        assert s3.generations() == ["g20260901T000000Z", "g20261001T000000Z", "g20261122T180000Z"]
        retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"]
        assert {r["generation"]: r["retired"] for r in retired} == {
            "g20260901T000000Z": "2026-11-22T18:00:00Z", "g20261001T000000Z": "2026-11-22T18:00:00Z"}


def test_many_quick_publishes_keep_everything_retired_within_two_days(tmp_path):
    """25 publishes half an hour apart: no history cap pushes an early one out early."""
    s3 = bucket_with(None)
    t = NOW
    for i in range(25):
        out, _ = build(tmp_path, [fixture(tmp_path)], f"o{i}", now=t)
        s3.clock = t
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=t)
        t += datetime.timedelta(minutes=30)
    assert len(s3.generations()) == 25
    assert len(json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"]) == 24


def test_a_rollback_retires_the_newer_build_and_prune_keeps_both(tmp_path):
    old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW)
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW + datetime.timedelta(hours=1))
    s3 = bucket_with(None)
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW)
    s3.clock = NOW + datetime.timedelta(hours=1)
    lt.upload(str(new), prune=False, s3=s3, bucket="b", now=NOW + datetime.timedelta(hours=1))
    later = NOW + datetime.timedelta(days=5)
    s3.clock = later
    lt.upload(str(old), prune=True, s3=s3, bucket="b", now=later, rollback=True)
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert live["generation"] == "g20261122T180000Z"
    assert live["retired"] == [{"generation": "g20261122T190000Z", "retired": "2026-11-27T18:00:00Z"}]
    assert s3.generations() == ["g20261122T180000Z", "g20261122T190000Z"]


def test_prune_leaves_the_manifest_and_anything_not_a_generation(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = bucket_with(None, extra=["lanes/v1/geojson-notes.txt", "lanes/v1/gallery/a.json"])
    s3.clock = NOW + datetime.timedelta(days=30)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=s3.clock)
    assert {"lanes/v1/manifest.json", "lanes/v1/geojson-notes.txt", "lanes/v1/gallery/a.json"} <= set(s3.objects)


class NotFound(Exception):
    response = {"Error": {"Code": "404"}}


class NoResponse(Exception):
    response = None


def test_a_404_coded_miss_is_no_manifest_and_an_odd_error_is_raised_as_is(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3(read_error=NotFound())
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert s3.order[-1] == "lanes/v1/manifest.json"
    with pytest.raises(NoResponse):
        lt.upload(str(out), prune=False, s3=FakeS3(read_error=NoResponse()), bucket="b")


GOOD = json.loads(live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z"))


@pytest.mark.parametrize("body", [b"[]", b"null", b'"x"', b"<html>"] + [
    json.dumps({**GOOD, **change}).encode() for change in [
        {"format": 3}, {"format": None}, {"generation": 5}, {"generation": "g1"}, {"tiles": None},
        {"covered": []}, {"populated": None}, {"built": 5}, {"built": "2026-11-22 19:08:55"},
        {"published": "2026-11-22"}, {"retired": None}, {"retired": ["x"]},
        {"retired": [{"generation": "g20260901T000000Z"}]},
        {"retired": [{"generation": "g20260901T000000Z", "retired": ""}]},
        {"retired": [{"generation": "g20260901T000000Z", "retired": "2026-11-20"}]},
        {"retired": [{"generation": "g20261001T000000Z", "retired": "2026-10-02T00:00:00Z"}]},   # itself
        {"sources": ["x"]}, {"sources": [{"name": 3}]}, {"sources": [{"name": "orlando"}]}, {"sources": None},
        {"tiles": "lanes/v1/g20260901T000000Z/14/{x}/{y}.json"}, {"covered": {"1": [[2, 1]]}},
        {"populated": {"x": [[1, 1]]}}, {"populated": {"1": [[True, 1]]}}, {"format": 2.0}, {"format": True},
        {"sources": []}, {"tile_count": 5}, {"tile_count": "0"}]] + [
    json.dumps({k: v for k, v in GOOD.items() if k != drop}).encode() for drop in ("built", "format", "tiles", "covered", "populated", "sources", "tile_count")])
def test_a_malformed_live_manifest_stops_before_writing(tmp_path, body):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = bucket_with(body, ("g20261001T000000Z", 52))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "not a manifest" in str(e.value) or "newer version of this tool" in str(e.value)   # format 3
    assert s3.order == [] and s3.deleted == []


def test_a_manifest_put_back_by_hand_cannot_get_the_build_before_it_pruned(tmp_path):
    """A live five days, then B live. Someone copies A's build manifest (no history) back into the
    bucket and runs `upload A --prune`. B stopped being live just now, so it must stay."""
    a, ma = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    b, _ = build(tmp_path, [fixture(tmp_path)], "b", now=NOW + datetime.timedelta(days=5))
    s3 = bucket_with(None)
    s3.clock = NOW
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=NOW)
    later = NOW + datetime.timedelta(days=5)
    s3.clock = later
    lt.upload(str(b), prune=False, s3=s3, bucket="b", now=later)
    s3.objects["lanes/v1/manifest.json"] = ((a / "lanes/v1/manifest.json").read_bytes(), later)
    lt.upload(str(a), prune=True, s3=s3, bucket="b", now=later + datetime.timedelta(minutes=1))
    assert s3.generations() == ["g20261122T180000Z", "g20261127T180000Z"]
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert live["retired"] == [{"generation": "g20261127T180000Z", "retired": "2026-11-27T18:01:00Z"}]


def test_the_recovery_the_error_message_gives_works(tmp_path):
    good, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = bucket_with(b"[]", ("g20261001T000000Z", 52))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(good), prune=True, s3=s3, bucket="b", now=NOW)
    assert "Delete that key, then upload the last good build directory" in str(e.value)
    del s3.objects["lanes/v1/manifest.json"]
    lt.upload(str(good), prune=True, s3=s3, bucket="b", now=NOW)
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert live["generation"] == "g20261122T180000Z"
    assert live["retired"] == [{"generation": "g20261001T000000Z", "retired": "2026-11-22T18:00:00Z"}]
    assert "g20261001T000000Z" in s3.generations()               # kept two more days


def test_prune_on_its_own_never_takes_the_live_build_or_an_unrecorded_one():
    """Defence in depth, below what upload guarantees: a generation that turns up between the
    history being written and the prune listing (another upload under way) is not in `retired`
    and stays; the live build stays even if a hand-edited `retired` names it."""
    s3 = bucket_with(None, ("g20261001T000000Z", 52), ("g20261101T000000Z", 30), ("g20261102T000000Z", 30))
    live = {"generation": "g20261101T000000Z",
            "retired": [{"generation": "g20261101T000000Z", "retired": "2026-11-02T00:00:00Z"},
                        {"generation": "g20261102T000000Z", "retired": "2026-11-03T00:00:00Z"}]}
    lt.prune_generations(live, s3, "b")
    assert s3.generations() == ["g20261001T000000Z", "g20261101T000000Z"]


def test_every_generation_is_recorded_across_list_pages_oldest_retirement_first(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    carried = [{"generation": "g20261005T000000Z", "retired": "2026-11-01T00:00:00Z"},
               {"generation": "g20261003T000000Z", "retired": "2026-11-10T00:00:00Z"}]
    s3 = bucket_with(live_manifest("g20261004T000000Z", "2026-10-04T00:00:00Z", retired=carried),
                     *[(f"g2026100{i}T000000Z", 50) for i in range(1, 6)])   # 5 generations, 3 list pages
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"]
    assert retired == [{"generation": "g20261005T000000Z", "retired": "2026-11-01T00:00:00Z"},
                       {"generation": "g20261003T000000Z", "retired": "2026-11-10T00:00:00Z"},
                       {"generation": "g20261001T000000Z", "retired": "2026-11-22T18:00:00Z"},
                       {"generation": "g20261002T000000Z", "retired": "2026-11-22T18:00:00Z"},
                       {"generation": "g20261004T000000Z", "retired": "2026-11-22T18:00:00Z"}]


class EagerPool:
    """A pool that runs every put it is handed before raising the first failure: the worst a
    real pool can do when the other puts are fast."""
    def __init__(self, n): pass
    def map(self, fn, items):
        results, first = [], None
        for item in items:
            try: results.append(fn(item))
            except BaseException as e: first = first or e
        if first: raise first
        return iter(results)
    def submit(self, fn, item):
        import concurrent.futures
        f = concurrent.futures.Future()
        try: f.set_result(fn(item))
        except BaseException as e: f.set_exception(e)
        return f
    def shutdown(self, wait=True, cancel_futures=False): pass


@pytest.mark.parametrize("pool", ["threads", "eager"])
def test_a_failed_tile_upload_stops_the_run_within_256_puts(tmp_path, monkeypatch, pool):
    """2,000 tiles, the first one fails: no more than one window of 256 puts is ever run, and the
    manifest is not sent. The eager pool pins the window however fast the stub is."""
    import concurrent.futures, hashlib
    if pool == "eager": monkeypatch.setattr(concurrent.futures, "ThreadPoolExecutor", EagerPool)
    tiles = {(x, y) for x in range(40) for y in range(50)}
    for x, y in tiles:
        d = tmp_path / f"lanes/v1/g1/14/{x}"; d.mkdir(parents=True, exist_ok=True)
        (d / f"{y}.json").write_text("{}")
    s3 = FakeS3(fail_put="lanes/v1/g1/14/0/0.json")
    digest = (hashlib.sha256(b"{}").hexdigest(), hashlib.md5(b"{}").hexdigest())
    with pytest.raises(OSError):
        lt.put_tiles(str(tmp_path), "g1", tiles, s3, "b", {t: digest for t in tiles})
    assert len(s3.order) <= 256


@pytest.mark.parametrize("next_step", ["prune the live build", "publish a newer one"])
def test_an_old_live_manifest_copied_back_cannot_get_a_build_live_since_pruned(tmp_path, next_step):
    """G1, then G3, then back to G1 (G3 retired) and that manifest saved. Three days on G3 goes
    live again for three days. The saved copy is put back: its old time for G3 must not count,
    because G3 was live until the copy went up a minute ago."""
    g1, _ = build(tmp_path, [fixture(tmp_path)], "g1", now=NOW)
    g3, _ = build(tmp_path, [fixture(tmp_path)], "g3", now=NOW + datetime.timedelta(hours=1))
    s3 = bucket_with(None)
    def at(hours):
        s3.clock = NOW + datetime.timedelta(hours=hours); return s3.clock
    lt.upload(str(g1), prune=False, s3=s3, bucket="b", now=at(0))
    lt.upload(str(g3), prune=False, s3=s3, bucket="b", now=at(1))
    lt.upload(str(g1), prune=False, s3=s3, bucket="b", now=at(2), rollback=True)
    saved = s3.objects["lanes/v1/manifest.json"][0]
    lt.upload(str(g3), prune=False, s3=s3, bucket="b", now=at(74))
    s3.objects["lanes/v1/manifest.json"] = (saved, at(146))       # put back by hand
    if next_step == "prune the live build":
        lt.upload(str(g1), prune=True, s3=s3, bucket="b", now=at(146.02))
    else:
        g4, _ = build(tmp_path, [fixture(tmp_path)], "g4", now=NOW + datetime.timedelta(hours=146))
        lt.upload(str(g4), prune=True, s3=s3, bucket="b", now=at(146.02))
    assert "g20261122T190000Z" in s3.generations()                # G3 survives


def test_frequent_prunes_do_not_keep_pushing_retirement_back(tmp_path):
    """Prunes every twelve hours on a live build: the retired one still goes after two days, and
    a normal live manifest is left as it is (only a hand-restored one has its times raised)."""
    old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW)
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW + datetime.timedelta(hours=1))
    s3 = bucket_with(None)
    s3.clock = NOW
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW)
    s3.clock = NOW + datetime.timedelta(hours=1)
    lt.upload(str(new), prune=True, s3=s3, bucket="b", now=s3.clock)
    published = s3.objects["lanes/v1/manifest.json"]
    for h in (13, 25, 37):
        s3.clock = NOW + datetime.timedelta(hours=h)
        lt.upload(str(new), prune=True, s3=s3, bucket="b", now=s3.clock)
        assert s3.objects["lanes/v1/manifest.json"] == published and "g20261122T180000Z" in s3.generations()
    s3.clock = NOW + datetime.timedelta(hours=50)
    lt.upload(str(new), prune=True, s3=s3, bucket="b", now=s3.clock)
    assert s3.generations() == ["g20261122T190000Z"]


def test_a_manifest_put_back_minutes_after_it_was_published_is_still_spotted(tmp_path, capsys):
    """Y, G, then H; H's manifest saved. Y rolled back to; forty minutes after H was published
    the saved H manifest is put back. It is not what upload last put (by ETag), so its old time
    for Y does not count: Y was live a minute ago and must survive."""
    y, _ = build(tmp_path, [fixture(tmp_path)], "y", now=NOW)
    g, _ = build(tmp_path, [fixture(tmp_path)], "g", now=NOW + datetime.timedelta(hours=1))
    h, _ = build(tmp_path, [fixture(tmp_path)], "h", now=NOW + datetime.timedelta(hours=100))
    s3 = bucket_with(None)
    def at(hours):
        s3.clock = NOW + datetime.timedelta(hours=hours); return s3.clock
    lt.upload(str(y), prune=False, s3=s3, bucket="b", now=at(0))
    lt.upload(str(g), prune=False, s3=s3, bucket="b", now=at(1))
    lt.upload(str(h), prune=False, s3=s3, bucket="b", now=at(100))
    saved = s3.objects["lanes/v1/manifest.json"][0]
    lt.upload(str(y), prune=False, s3=s3, bucket="b", now=at(100 + 10 / 60), rollback=True)
    s3.objects["lanes/v1/manifest.json"] = (saved, at(100 + 40 / 60))
    capsys.readouterr()
    lt.upload(str(h), prune=True, s3=s3, bucket="b", now=at(100 + 41 / 60))
    assert "not the one upload last put" in capsys.readouterr().out
    assert "g20261122T180000Z" in s3.generations()


def test_slow_uploads_do_not_hold_off_pruning(tmp_path):
    """Daily builds whose manifest lands two hours after the run starts: times are taken when it
    lands, so retired builds still go two days on."""
    s3 = bucket_with(None)
    for day in range(8):
        start = NOW + datetime.timedelta(days=day)
        out, _ = build(tmp_path, [fixture(tmp_path)], f"d{day}", now=start)
        lands = start + datetime.timedelta(hours=2)
        s3.clock = lands
        lt.upload(str(out), prune=True, s3=s3, bucket="b", clock=lambda: lands)
    # Live, plus those retired within two days (the one retired exactly 48 h ago is kept).
    assert s3.generations() == ["g20261126T180000Z", "g20261127T180000Z", "g20261128T180000Z", "g20261129T180000Z"]
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert live["published"] == "2026-11-29T20:00:00Z"
    assert live["retired"][-1] == {"generation": "g20261128T180000Z", "retired": "2026-11-29T20:00:00Z"}


def test_every_boundary_is_read_before_any_extract_is_scanned(tmp_path):
    a = fixture(tmp_path, "a")
    other = tmp_path / "z"; other.mkdir()
    b = fixture(other, "b")
    (other / "b.poly").write_text(poly_text([(179.9, 51.0), (-179.9, 51.0), (-179.9, 52.0), (179.9, 52.0)]))
    with pytest.raises(SystemExit):
        lt.build(str(tmp_path / "out"), [a, b])
    assert not (tmp_path / "out" / "coverage-a.json").exists()


def test_a_way_with_only_a_directional_lane_key_and_no_highway_is_read(tmp_path):
    osm = OSM.replace('<way id="6"><nd ref="1"/><nd ref="4"/><tag k="turn:lanes" v="left"/></way>',
                      '<way id="6"><nd ref="1"/><nd ref="4"/><tag k="turn:lanes:forward" v="left"/></way>')
    ways = lt.scan(fixture(tmp_path, "fwd", osm))[0]
    assert {w[0]: w[1] for w in ways}[6] == {"turn:lanes:forward": "left"}


@pytest.mark.parametrize("damage", ["leading zero y", "leading zero x", "truncated", "wrong x", "wrong y",
                                    "no ways", "not an object", "null way", "bad geometry", "odd geometry",
                                    "bad tags", "local manifest truncated", "template of another build",
                                    "tile count off"])
def test_upload_refuses_damaged_build_directories(tmp_path, damage):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    path = out / m["tiles"].format(x=X, y=Y)
    tile = json.loads(path.read_text())
    way = tile["w"][0]
    mpath = out / "lanes/v1/manifest.json"
    if damage == "leading zero y": path.rename(path.with_name(f"0{Y}.json"))
    elif damage == "leading zero x": path.parent.rename(path.parent.with_name(f"0{X}"))
    elif damage == "truncated": path.write_text(path.read_text()[:40])
    elif damage == "wrong x": path.write_text(json.dumps({**tile, "x": X + 1}))
    elif damage == "wrong y": path.write_text(json.dumps({**tile, "y": Y + 1}))
    elif damage == "no ways": path.write_text(json.dumps({"x": X, "y": Y}))
    elif damage == "not an object": path.write_text("[]")
    elif damage == "null way": path.write_text(json.dumps({**tile, "w": [None]}))
    elif damage == "bad geometry": path.write_text(json.dumps({**tile, "w": [{**way, "g": [1.5, 2, 3, 4]}]}))
    elif damage == "odd geometry": path.write_text(json.dumps({**tile, "w": [{**way, "g": [1, 2, 3]}]}))
    elif damage == "bad tags": path.write_text(json.dumps({**tile, "w": [{**way, "t": {"turn:lanes": 5}}]}))
    elif damage == "local manifest truncated": mpath.write_text(mpath.read_text()[:30])
    elif damage == "template of another build": mpath.write_text(json.dumps({**m, "tiles": "lanes/v1/g20260101T000000Z/14/{x}/{y}.json"}))
    else: mpath.write_text(json.dumps({**m, "tile_count": m["tile_count"] + 1}))
    s3 = FakeS3()
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert s3.order == []


def test_differing_copies_of_a_border_way_uncover_their_tiles(tmp_path, capsys):
    moved = OSM.replace('<node id="1" lat="28.5380" lon="-81.3790"/>', '<node id="1" lat="28.5381" lon="-81.3790"/>')
    a = fixture(tmp_path, "a")
    other = tmp_path / "z"; other.mkdir()
    b = fixture(other, "b", moved)
    out, m = build(tmp_path, [a, b])
    assert "ways differ between b and an earlier extract" in capsys.readouterr().out
    assert not is_in(m["covered"], *tile_of(JUNCTION))
    assert is_in(m["covered"], *tile_of((-81.30, 28.60)))      # far from the way: still covered
    w1 = next(w for w in read_tile(out, m, *tile_of(JUNCTION))["w"] if w["id"] == 1)
    assert lt.decode(w1["g"])[0] == (-81.379, 28.5381)         # the later extract's copy


def test_a_live_manifest_with_no_upload_record_is_not_trusted(tmp_path, capsys):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    retired = [{"generation": "g20260901T000000Z", "retired": "2026-09-02T00:00:00Z"}]
    s3 = bucket_with(live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z", retired=retired),
                     ("g20260901T000000Z", 80), ("g20261001T000000Z", 52))
    s3.objects["lanes/v1/manifest.json"] = (s3.objects["lanes/v1/manifest.json"][0], days_ago(1))
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "not the one upload last put" in capsys.readouterr().out
    assert "g20260901T000000Z" in s3.generations()               # floored at the put a day ago


class Recorded(FakeS3):
    """Advances its clock by a minute on every tile put, so a run takes real time."""
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
        if "/14/" in Key: self.clock += datetime.timedelta(minutes=1)
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)


def test_times_are_taken_when_the_manifest_goes_up_not_when_the_run_starts(tmp_path):
    old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW)
    new, m = build(tmp_path, [fixture(tmp_path)], "new", now=NOW + datetime.timedelta(hours=1))
    s3 = Recorded()
    lt.upload(str(old), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
    s3.clock = max(s3.clock, NOW + datetime.timedelta(hours=1))      # the new build exists by now
    start = s3.clock
    lt.upload(str(new), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    put = lt.stamp_of(s3.objects["lanes/v1/manifest.json"][1])
    assert put == lt.stamp_of(start + datetime.timedelta(minutes=m["tile_count"]))   # after every tile
    assert live["published"] == put
    assert live["retired"] == [{"generation": "g20261122T180000Z", "retired": put}]


def test_a_byte_identical_put_by_hand_is_still_spotted(tmp_path, capsys):
    """A, B, back to A. By hand: B's manifest put up (B live for days), then the exact bytes
    upload last put put back. Same ETag, but a new LastModified: not trusted, so B survives."""
    a, _ = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    b, _ = build(tmp_path, [fixture(tmp_path)], "b", now=NOW + datetime.timedelta(hours=1))
    s3 = bucket_with(None)
    def at(hours):
        s3.clock = NOW + datetime.timedelta(hours=hours); return s3.clock
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(0))
    lt.upload(str(b), prune=False, s3=s3, bucket="b", now=at(1))
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(2), rollback=True)
    tool_put = s3.objects["lanes/v1/manifest.json"][0]
    s3.objects["lanes/v1/manifest.json"] = (live_manifest("g20261122T190000Z", "2026-11-22T19:00:00Z"), at(3))
    s3.objects["lanes/v1/manifest.json"] = (tool_put, at(100))
    capsys.readouterr()
    lt.upload(str(a), prune=True, s3=s3, bucket="b", now=at(100.1))
    assert "not the one upload last put" in capsys.readouterr().out
    assert "g20261122T190000Z" in s3.generations()


def test_a_failed_record_write_never_leaves_a_stale_record_vouching(tmp_path, capsys):
    """Rollback to A whose final record write fails: the record was cleared first, so a later
    byte-for-byte restore of B's manifest is not trusted, and A survives."""
    a, _ = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    b, _ = build(tmp_path, [fixture(tmp_path)], "b", now=NOW + datetime.timedelta(hours=1))
    s3 = bucket_with(None)
    def at(hours):
        s3.clock = NOW + datetime.timedelta(hours=hours); return s3.clock
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(0))
    lt.upload(str(b), prune=False, s3=s3, bucket="b", now=at(1))
    saved_b = s3.objects["lanes/v1/manifest.json"][0]
    put = s3.put_object
    def flaky(Bucket, Key, Body, ContentType, CacheControl, **kw):
        if Key == lt.RECORD and Body != b"{}": raise OSError("network")
        return put(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3.put_object = flaky
    with pytest.raises(OSError):
        lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(60), rollback=True)
    s3.put_object = put
    assert json.loads(s3.objects[lt.RECORD][0]) == {}
    s3.objects["lanes/v1/manifest.json"] = (saved_b, at(61))
    capsys.readouterr()
    lt.upload(str(b), prune=True, s3=s3, bucket="b", now=at(61.1))
    assert "not the one upload last put" in capsys.readouterr().out
    assert "g20261122T180000Z" in s3.generations()


def test_a_generation_listed_twice_keeps_its_latest_time():
    s3 = bucket_with(None, ("g20260901T000000Z", 80))
    carried = [{"generation": "g20260901T000000Z", "retired": "2026-11-20T00:00:00Z"},
               {"generation": "g20260901T000000Z", "retired": "2026-11-01T00:00:00Z"}]
    assert lt.history("g20261001T000000Z", carried, lt.generations(s3, "b"), NOW) == [
        {"generation": "g20260901T000000Z", "retired": "2026-11-20T00:00:00Z"}]


@pytest.mark.parametrize("edit", ["sources", "a populated tile dropped"])
def test_a_live_manifest_that_disagrees_with_its_build_is_put_right(tmp_path, capsys, edit):
    """The id's claim says the build directory is the live build, so where the live manifest says
    otherwise (put back or edited by hand), the build's own manifest goes up again. A tile
    dropped from `populated` would otherwise read as "no lanes" there."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    if edit == "sources": live["sources"][0]["sha256"] = "0" * 64
    else:
        X, Y = tile_of(JUNCTION)
        live["populated"] = lt.to_runs(lt.from_runs(live["populated"]) - {(X, Y)})
        live["populated"] = {str(y): [list(r) for r in rs] for y, rs in live["populated"].items()}
        live["tile_count"] -= 1
    s3.objects["lanes/v1/manifest.json"] = (json.dumps(live).encode(), NOW)
    capsys.readouterr()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "put the build's back" in capsys.readouterr().out
    now_live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert all(now_live[k] == v for k, v in m.items())


@pytest.mark.parametrize("text", [
    "x\n1\n  -81.5 28.4\n  -81.2 28.4\n  -81.2 28.7\nEND\n!h\n  -81.4 28.5\n  -81.3 28.5\n  -81.3 28.6\n",  # hole cut off
    "x\n1\n  -81.5 28.4\n  -81.2 28.4\n  -81.2 28.7\nEND\n",                                            # no final END
    "x\nEND\n",                                                                                         # no rings
    "x\n1\n  -81.5 28.4\n  -81.2 28.4\nEND\nEND\n",                                                     # two points
    "x\n1\n  -81.5 28.4\n  nonsense\n  -81.2 28.7\nEND\nEND\n"])
def test_a_damaged_boundary_file_is_refused(tmp_path, text):
    (tmp_path / "x.poly").write_text(text)
    with pytest.raises(SystemExit):
        lt.read_poly(str(tmp_path / "x.poly"))


def test_extracts_of_different_moments_are_refused(tmp_path, monkeypatch):
    real = lt.extract_info
    stamps = iter(["2026-11-21T21:20:51Z", "2026-11-14T21:20:51Z"])
    monkeypatch.setattr(lt, "extract_info", lambda src, poly: {**real(src, poly), "timestamp": next(stamps)})
    a = fixture(tmp_path, "a")
    other = tmp_path / "z"; other.mkdir()
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [a, fixture(other, "b")])
    assert "not all of one moment" in str(e.value)
    assert not (tmp_path / "out" / "coverage-a.json").exists()


@pytest.mark.parametrize("key", ["turn:lanes", "turn:lanes:forward", "turn:lanes:backward", "turn:lanes:both_ways"])
def test_every_lane_key_is_read_on_a_way_with_no_highway(tmp_path, key):
    osm = OSM.replace('<way id="6"><nd ref="1"/><nd ref="4"/><tag k="turn:lanes" v="left"/></way>',
                      f'<way id="6"><nd ref="1"/><nd ref="4"/><tag k="{key}" v="left"/></way>')
    ways = lt.scan(fixture(tmp_path, "k", osm))[0]
    assert {w[0]: w[1] for w in ways}[6] == {key: "left"}


@pytest.mark.parametrize("change", ["tags only", "far apart"])
def test_border_conflicts_by_tags_or_far_apart_uncover_around_both_copies(tmp_path, change):
    extra = ('<node id="21" lat="28.4500" lon="-81.4500"/><node id="22" lat="28.4510" lon="-81.4500"/>'
             '<node id="23" lat="28.6200" lon="-81.3000"/><node id="24" lat="28.6210" lon="-81.3000"/>')
    def with_way(nodes, value):
        return OSM.replace("</osm>", extra + f'<way id="30"><nd ref="{nodes[0]}"/><nd ref="{nodes[1]}"/>'
                           f'<tag k="highway" v="primary"/><tag k="turn:lanes" v="{value}"/></way></osm>')
    first = with_way((21, 22), "left|through")
    second = with_way((21, 22), "left|right") if change == "tags only" else with_way((23, 24), "left|through")
    near = [(-81.45, 28.45)] if change == "tags only" else [(-81.45, 28.45), (-81.30, 28.62)]
    a = fixture(tmp_path, "a", first)
    other = tmp_path / "z"; other.mkdir()
    out, m = build(tmp_path, [a, fixture(other, "b", second)])
    for p in near:
        assert not is_in(m["covered"], *tile_of(p)), p
    assert is_in(m["covered"], *tile_of(JUNCTION))                # way 1 agrees: still covered


# Generation identity, tiles of a live build, the times taken

def test_a_different_build_with_a_retired_id_is_refused_before_writing(tmp_path):
    """Two builds the same second (another machine): the second is refused while the first's
    tiles are still in the bucket, retired or not, and the bucket is untouched."""
    a, _ = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    other = tmp_path / "z"; other.mkdir()
    b, _ = build(tmp_path, [fixture(other, "orlando", OSM.replace('v="left|through|through;right"', 'v="left|through"'))],
                 "b", now=NOW)
    c, _ = build(tmp_path, [fixture(tmp_path)], "c", now=NOW + datetime.timedelta(hours=1))
    s3 = bucket_with(None)
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=NOW)
    s3.clock = NOW + datetime.timedelta(hours=1)
    lt.upload(str(c), prune=False, s3=s3, bucket="b", now=NOW + datetime.timedelta(hours=1))
    s3.clock = NOW + datetime.timedelta(hours=2)
    before = dict(s3.objects)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(b), prune=False, s3=s3, bucket="b", now=NOW + datetime.timedelta(hours=2), rollback=True)
    assert "different build with the id g20261122T180000Z" in str(e.value)
    assert but_lock(s3.objects) == but_lock(before)       # the lock is taken and freed: a new revision


def test_the_same_build_resumes_a_partial_upload(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    first = sorted(lt.from_runs(m["populated"]))[0]
    s3 = FakeS3(fail_put=m["tiles"].format(x=first[0], y=first[1]))
    with pytest.raises(OSError):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    s3.fail_put = None
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]


def test_tiles_of_the_id_with_no_build_record_are_refused(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = bucket_with(None, (m["generation"], 0))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "no record of the build" in str(e.value) and s3.order == []


@pytest.mark.parametrize("how", ["deleted by hand", "pruned, then the manifest put back"])
def test_a_live_build_missing_tiles_gets_them_back(tmp_path, capsys, how):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    tiles = [k for k in s3.objects if "/14/" in k]
    gone = tiles[:1] if how == "deleted by hand" else tiles
    for k in gone: del s3.objects[k]
    capsys.readouterr()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert f"put back {len(gone)} missing tiles" in capsys.readouterr().out
    assert all(k in s3.objects for k in tiles)
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "already live with every tile" in capsys.readouterr().out


class SlowList(FakeS3):
    """Listing the bucket's generations takes ten minutes."""
    def list_objects_v2(self, Bucket, Prefix, ContinuationToken=None, Delimiter=None):
        if Delimiter: self.clock += datetime.timedelta(minutes=10)
        return super().list_objects_v2(Bucket, Prefix, ContinuationToken, Delimiter)


@pytest.mark.parametrize("path", ["a new build", "prune of the live build"])
def test_the_retirement_time_is_taken_after_the_bucket_is_listed(tmp_path, path):
    """However slow the listing, the replaced build is recorded as retired no earlier than the
    manifest that replaced it went up."""
    old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW)
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW + datetime.timedelta(hours=1))
    s3 = SlowList()
    lt.upload(str(old), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
    s3.clock = max(s3.clock, NOW + datetime.timedelta(hours=1))      # the new build exists by now
    if path == "prune of the live build":
        lt.upload(str(new), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
        s3.objects["lanes/v1/manifest.json"] = (s3.objects["lanes/v1/manifest.json"][0], s3.clock)  # put back by hand
    lt.upload(str(new), prune=path != "a new build", s3=s3, bucket="b", clock=lambda: s3.clock)
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    put = lt.stamp_of(s3.objects["lanes/v1/manifest.json"][1])
    assert live["published"] == put
    assert live["retired"] == [{"generation": "g20261122T180000Z", "retired": put}]


def test_prune_never_takes_a_build_record():
    s3 = bucket_with(None, ("g20261001T000000Z", 52), ("g20261101T000000Z", 30))
    s3.objects["lanes/v1/builds/g20261001T000000Z.json"] = (b'{"fingerprint": "x"}', days_ago(52))
    live = {"generation": "g20261101T000000Z", "retired": [{"generation": "g20261001T000000Z", "retired": "2026-11-02T00:00:00Z"}]}
    lt.prune_generations(live, s3, "b")
    assert s3.generations() == ["g20261101T000000Z"]
    assert "lanes/v1/builds/g20261001T000000Z.json" in s3.objects


def test_extracts_need_a_timestamp_when_there_are_several(tmp_path, monkeypatch):
    real = lt.extract_info
    monkeypatch.setattr(lt, "extract_info", lambda src, poly: {**real(src, poly), "timestamp": None})
    out, _ = build(tmp_path, [fixture(tmp_path)])                 # one alone: nothing to disagree with
    other = tmp_path / "z"; other.mkdir()
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "two"), [fixture(tmp_path, "a"), fixture(other, "b")])
    assert "not all of one moment" in str(e.value)


@pytest.mark.parametrize("damage", ["format", "no format", "covered not runs", "populated run backwards",
                                    "row not canonical", "run of floats", "source without sha256",
                                    "no sources", "boolean way id"])
def test_upload_refuses_a_build_manifest_or_tile_of_the_wrong_shape(tmp_path, damage):
    out, m = build(tmp_path, [fixture(tmp_path)])
    mpath = out / "lanes/v1/manifest.json"
    X, Y = tile_of(JUNCTION)
    y = next(iter(m["covered"]))
    change = {"format": {"format": 3}, "no format": {"format": None},
              "covered not runs": {"covered": {y: [5]}},
              "populated run backwards": {"populated": {str(Y): [[X, X - 1]]}},
              "row not canonical": {"covered": {"0" + y: m["covered"][y]}},
              "run of floats": {"covered": {y: [[float(a), b] for a, b in m["covered"][y]]}},
              "source without sha256": {"sources": [{"name": "orlando"}]},
              "no sources": {"sources": []}}.get(damage)
    if change: mpath.write_text(json.dumps({**m, **change}))
    else:
        path = out / m["tiles"].format(x=X, y=Y)
        tile = json.loads(path.read_text())
        path.write_text(json.dumps({**tile, "w": [{**tile["w"][0], "id": True}]}))
    s3 = FakeS3()
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert s3.order == []


def test_the_id_is_held_by_the_tiles_themselves_not_just_the_sources(tmp_path):
    """Same extracts, same second, but one tile differs (another version of this tool): refused.
    A byte-identical rebuild of the same moment is the same build and goes through."""
    a, m = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    same, _ = build(tmp_path, [fixture(tmp_path)], "same", now=NOW)
    edited, _ = build(tmp_path, [fixture(tmp_path)], "edited", now=NOW)
    path = edited / m["tiles"].format(x=tile_of(JUNCTION)[0], y=tile_of(JUNCTION)[1])
    tile = json.loads(path.read_text())
    tile["w"][0]["t"]["turn:lanes"] = "through"
    path.write_text(json.dumps(tile, separators=(",", ":")))
    s3 = FakeS3()
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=NOW)
    lt.upload(str(same), prune=False, s3=s3, bucket="b", now=NOW)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(edited), prune=False, s3=s3, bucket="b", now=NOW)
    assert "different build with the id" in str(e.value)


def pruned_a(tmp_path):
    """A live, then B; three days on, a prune takes A's tiles. Returns A's build, its saved live
    manifest, the bucket, and a clock setter."""
    a, ma = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    b, _ = build(tmp_path, [fixture(tmp_path)], "b", now=NOW + datetime.timedelta(hours=1))
    s3 = bucket_with(None)
    def at(hours):
        s3.clock = NOW + datetime.timedelta(hours=hours); return s3.clock
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(0))
    saved = s3.objects["lanes/v1/manifest.json"][0]
    lt.upload(str(b), prune=False, s3=s3, bucket="b", now=at(1))
    lt.upload(str(b), prune=True, s3=s3, bucket="b", now=at(72))
    assert ma["generation"] not in s3.generations()
    return a, ma, saved, s3, at


def test_a_pruned_build_whose_manifest_is_put_back_is_repaired_and_stays_repairable(tmp_path, capsys):
    a, ma, saved, s3, at = pruned_a(tmp_path)
    s3.objects["lanes/v1/manifest.json"] = (saved, at(73))       # A's manifest put back by hand
    capsys.readouterr()
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(73.1))
    assert f"put back {ma['tile_count']} missing tiles" in capsys.readouterr().out
    lt.upload(str(a), prune=True, s3=s3, bucket="b", now=at(73.2))       # and again
    assert "already live with every tile" in capsys.readouterr().out
    assert ma["generation"] in s3.generations()


def test_a_different_build_can_never_take_a_pruned_id(tmp_path):
    """Caches may hold A's tiles for a year, so A's id is never handed to other bytes."""
    a, ma, saved, s3, at = pruned_a(tmp_path)
    other = tmp_path / "z"; other.mkdir()
    a2, _ = build(tmp_path, [fixture(other, "orlando", OSM.replace('v="left|through|through;right"', 'v="left|through"'))],
                  "a2", now=NOW)
    before = dict(s3.objects)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(a2), prune=False, s3=s3, bucket="b", now=at(80), rollback=True)
    assert "different build with the id" in str(e.value) and but_lock(s3.objects) == but_lock(before)
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(81), rollback=True)   # A itself may come back
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == ma["generation"]


class Racing(FakeS3):
    """Another upload claims the id between this one's look and its claim."""
    def get_object(self, Bucket, Key):
        if Key.startswith("lanes/v1/builds/"):
            self.objects[Key] = (b'{"fingerprint": "theirs"}', self.clock)
            raise Missing()
        return super().get_object(Bucket, Key)


def test_of_two_uploads_racing_for_an_id_one_stops_before_writing_a_tile(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = Racing()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "claimed" in str(e.value) and s3.order == []


class SlowSwitch(FakeS3):
    """Clearing the record and putting the manifest take ten minutes each."""
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
        if Key in (lt.RECORD, "lanes/v1/manifest.json") and (Key != lt.RECORD or Body == b"{}"):
            self.clock += datetime.timedelta(minutes=10)
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)


@pytest.mark.parametrize("then", ["nothing", "a newer build published", "the history rewritten"])
@pytest.mark.parametrize("minutes,kept", [(15, True), (21, False)])
def test_a_slow_switch_counts_two_days_from_when_the_manifest_landed(tmp_path, minutes, kept, then):
    """Stamped at 18:00, landed at 18:20: the replaced build stays until two days from 18:20,
    also once a later manifest (a newer build, or the same one rewritten) carries the history."""
    old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
    s3 = SlowSwitch()
    s3.clock = NOW - datetime.timedelta(hours=1)
    lt.upload(str(old), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
    s3.clock = NOW
    lt.upload(str(new), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert live["retired"][0]["retired"] == "2026-11-22T18:00:00Z"
    assert lt.stamp_of(s3.objects["lanes/v1/manifest.json"][1]) == "2026-11-22T18:20:00Z"
    last = new
    s3.clock = NOW + datetime.timedelta(hours=1)
    if then == "a newer build published":
        last, _ = build(tmp_path, [fixture(tmp_path)], "newest", now=s3.clock)
        lt.upload(str(last), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
    elif then == "the history rewritten":
        s3.objects["lanes/v1/g20261122T183000Z/14/1/1.json"] = (b"x", s3.clock)   # an interrupted upload turns up
        lt.upload(str(new), prune=True, s3=s3, bucket="b", clock=lambda: s3.clock)
        assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["published"] > "2026-11-22T18:20:00Z"
    s3.clock = NOW + datetime.timedelta(days=2, minutes=minutes)
    lt.upload(str(last), prune=True, s3=s3, bucket="b", clock=lambda: s3.clock)
    assert ("g20261122T170000Z" in s3.generations()) == kept


def test_the_replication_timestamp_is_read_from_a_real_pbf_header(tmp_path):
    """The autouse fixture stamps the XML fixtures; this reads a real .osm.pbf header."""
    import osmium
    h = osmium.io.Header()
    h.set("osmosis_replication_timestamp", STAMP)
    path = tmp_path / "x-latest.osm.pbf"
    w = osmium.SimpleWriter(str(path), header=h)
    w.add_node(osmium.osm.mutable.Node(id=1, location=(-81.3, 28.5)))
    w.close()
    (tmp_path / "x.poly").write_text(POLY)
    assert REAL_EXTRACT_INFO(str(path), str(tmp_path / "x.poly"))["timestamp"] == STAMP
    plain = tmp_path / "y-latest.osm.pbf"
    w = osmium.SimpleWriter(str(plain)); w.add_node(osmium.osm.mutable.Node(id=1, location=(-81.3, 28.5))); w.close()
    assert REAL_EXTRACT_INFO(str(plain), str(tmp_path / "x.poly"))["timestamp"] is None


def test_a_put_back_that_fails_midway_is_finished_by_a_rerun(tmp_path):
    a, ma, saved, s3, at = pruned_a(tmp_path)
    s3.objects["lanes/v1/manifest.json"] = (saved, at(73))
    tiles = sorted(ma["tiles"].format(x=x, y=y) for x, y in lt.from_runs(ma["populated"]))
    s3.fail_put = tiles[-1]
    with pytest.raises(OSError):
        lt.upload(str(a), prune=False, s3=s3, bucket="b", now=at(73.1))
    s3.fail_put = None
    lt.upload(str(a), prune=True, s3=s3, bucket="b", now=at(73.2))
    assert all(k in s3.objects for k in tiles)


@pytest.mark.parametrize("tile", [{"x": True, "y": 1, "w": []}, {"x": 1, "y": True, "w": []}])
def test_a_boolean_tile_coordinate_is_refused_where_it_equals_the_path(tmp_path, tile):
    d = tmp_path / "lanes/v1/g1/14/1"; d.mkdir(parents=True)
    (d / "1.json").write_text(json.dumps(tile))
    with pytest.raises(SystemExit):
        lt.read_tiles(str(tmp_path), "g1", {(1, 1)})
    (d / "1.json").write_text(json.dumps({"x": 1, "y": 1, "w": []}))
    lt.read_tiles(str(tmp_path), "g1", {(1, 1)})



def test_a_tile_under_a_leading_zero_key_does_not_count_as_there(tmp_path, capsys):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    X, Y = tile_of(JUNCTION)
    key = m["tiles"].format(x=X, y=Y)
    s3.objects[m["tiles"].format(x=X, y=f"0{Y}")] = s3.objects.pop(key)
    capsys.readouterr()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "put back 1 missing tiles" in capsys.readouterr().out and key in s3.objects


def test_a_live_tile_with_other_bytes_is_put_right(tmp_path, capsys):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    key = m["tiles"].format(x=tile_of(JUNCTION)[0], y=tile_of(JUNCTION)[1])
    s3.objects[key] = (b'{"x":0,"y":0,"w":[]}', NOW)
    capsys.readouterr()
    other = next(t for t in sorted(lt.from_runs(m["populated"])) if t != tile_of(JUNCTION))
    del s3.objects[m["tiles"].format(x=other[0], y=other[1])]                 # and one gone outright
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    said = capsys.readouterr().out
    assert "put back 2 missing tiles" in said
    assert f"1 tiles are in the bucket with other bytes and are put right now; purge these from the Cloudflare cache, even if this run fails:\n  {key}\n" in said
    assert s3.objects[key][0] == (out / key).read_bytes()


def test_a_tile_changed_during_the_upload_is_never_sent(tmp_path, monkeypatch):
    """Fingerprinted, claimed, then a tile changes on disk: the changed bytes and the manifest
    never go up. Put back as it was, the same build uploads."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    path = out / m["tiles"].format(x=tile_of(JUNCTION)[0], y=tile_of(JUNCTION)[1])
    good = path.read_bytes()
    changed = good.replace(b"left|through|through;right", b"through")
    real = lt.reserve
    def reserve_then_edit(*a):
        real(*a); path.write_bytes(changed)
    monkeypatch.setattr(lt, "reserve", reserve_then_edit)
    s3 = FakeS3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "changed during the upload" in str(e.value)
    assert "lanes/v1/manifest.json" not in s3.objects and all(v[0] != changed for v in s3.objects.values())
    monkeypatch.setattr(lt, "reserve", real)
    path.write_bytes(good)
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]



@pytest.mark.parametrize("claim", [b"<html>", b'{"fingerprint": null}', b'{"fingerprint": "abc"}'])
def test_a_damaged_claim_is_named_not_taken_for_another_build(tmp_path, claim):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({lt.claim_key(m["generation"]): (claim, NOW)})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "is damaged" in str(e.value) and s3.order == []


@pytest.mark.parametrize("code", ["PreconditionFailed", "412", "ConditionalRequestConflict", "409"])
def test_every_conditional_put_refusal_stops_the_run(tmp_path, code):
    class Refused(Exception):
        response = {"Error": {"Code": code}}
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
            if IfNoneMatch and Key != lt.LOCK: raise Refused()
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = S3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "claimed" in str(e.value) and s3.order == []


def test_upload_names_missing_r2_settings(tmp_path, monkeypatch):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    for k in ("R2_ACCOUNT", "R2_KEY_ID", "R2_SECRET", "R2_BUCKET"): monkeypatch.delenv(k, raising=False)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False)
    assert "R2_ACCOUNT" in str(e.value)


ARABIC = str.maketrans("0123456789", "٠١٢٣٤٥٦٧٨٩")


def test_unicode_digits_never_pass_for_a_tile_coordinate(tmp_path, capsys):
    """Python's \\d and int() take Arabic-Indic digits; the app's keys are ASCII."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    key = m["tiles"].format(x=X, y=Y)
    s3.objects[m["tiles"].format(x=X, y=str(Y).translate(ARABIC))] = s3.objects.pop(key)   # same bytes, other key
    capsys.readouterr()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "put back 1 missing tiles" in capsys.readouterr().out and key in s3.objects
    assert lt.manifest_problem({**m, "covered": {k.translate(ARABIC): v for k, v in m["covered"].items()}})
    path = out / key
    path.rename(path.with_name(f"{str(Y).translate(ARABIC)}.json"))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=FakeS3(), bucket="b", now=NOW)
    assert "does not match its manifest" in str(e.value)


def test_prune_takes_only_keys_inside_a_generation_folder():
    s3 = bucket_with(None, ("g20261001T000000Z", 52), ("g20261101T000000Z", 30),
                     extra=["lanes/v1/g20261001T000000Z", "lanes/v1/g20261001T000000Z/"])
    live = {"generation": "g20261101T000000Z", "retired": [{"generation": "g20261001T000000Z", "retired": "2026-11-02T00:00:00Z"}]}
    lt.prune_generations(live, s3, "b")
    assert "lanes/v1/g20261001T000000Z/14/1/1.json" not in s3.objects
    assert "lanes/v1/g20261001T000000Z" in s3.objects and "lanes/v1/g20261001T000000Z/" in s3.objects


class Ignores(FakeS3):
    """A bucket that accepts If-None-Match: * but ignores it."""
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl)


def test_check_r2_proves_the_conditional_put_and_leaves_nothing(capsys):
    s3 = FakeS3()
    lt.check_r2(s3, "b")
    assert "the lock and the manifest switch are atomic" in capsys.readouterr().out and s3.objects == {}
    s3 = Ignores()
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert "does NOT honour" in str(e.value) and s3.objects == {}


@pytest.mark.parametrize("edit", ["boundary", "covered"])
def test_the_id_is_held_by_the_boundaries_and_coverage_too(tmp_path, edit):
    a, m = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    b, _ = build(tmp_path, [fixture(tmp_path)], "b", now=NOW)
    mpath = b / "lanes/v1/manifest.json"
    if edit == "boundary":
        changed = {**m, "sources": [{**m["sources"][0], "boundary_sha256": "1" * 64}]}
    else:
        y = next(iter(m["covered"]))
        changed = {**m, "covered": {k: v for k, v in m["covered"].items() if k != y}}
    mpath.write_text(json.dumps(changed))
    s3 = FakeS3()
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=NOW)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(b), prune=False, s3=s3, bucket="b", now=NOW)
    assert "different build with the id" in str(e.value)


def test_a_hand_restored_manifest_is_put_again_once_so_the_next_run_trusts_it(tmp_path, capsys):
    """A byte-identical copy put back by hand, no new generations: its times are already at or
    after the floor, but it is still put again, so the record matches and the note stops."""
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    later = NOW + datetime.timedelta(hours=1)
    s3.clock = later
    s3.objects["lanes/v1/manifest.json"] = (s3.objects["lanes/v1/manifest.json"][0], later)
    capsys.readouterr()
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=later)
    assert "not the one upload last put" in capsys.readouterr().out
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=later)
    assert "not the one upload last put" not in capsys.readouterr().out


def test_a_replaced_build_with_no_tiles_is_still_recorded(tmp_path):
    empty, me = build(tmp_path, [fixture(tmp_path, "empty", '<?xml version="1.0"?><osm version="0.6"></osm>')], "e", now=NOW)
    full, _ = build(tmp_path, [fixture(tmp_path)], "f", now=NOW + datetime.timedelta(hours=1))
    s3 = FakeS3()
    lt.upload(str(empty), prune=False, s3=s3, bucket="b", now=NOW)
    assert me["generation"] not in s3.generations()               # no folder at all
    s3.clock = NOW + datetime.timedelta(hours=1)
    lt.upload(str(full), prune=False, s3=s3, bucket="b", now=NOW + datetime.timedelta(hours=1))
    retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"]
    assert retired == [{"generation": me["generation"], "retired": "2026-11-22T19:00:00Z"}]


@pytest.mark.parametrize("files_left", [False, True])
def test_the_damaged_claim_recovery_the_message_gives(tmp_path, files_left):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({lt.claim_key(m["generation"]): (b"<html>", NOW)})
    if files_left: s3.objects[f"lanes/v1/{m['generation']}/14/1/1.json"] = (b"x", NOW)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "rebuild to get a new id" in str(e.value) and "only if no file" in str(e.value)
    del s3.objects[lt.claim_key(m["generation"])]
    if files_left:
        with pytest.raises(SystemExit) as e:
            lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
        assert "no record of the build" in str(e.value)
    else:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
        assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]


def test_copies_of_one_build_that_differ_only_in_description_do_not_reput(tmp_path, capsys):
    a, m = build(tmp_path, [fixture(tmp_path)], "a", now=NOW)
    b, _ = build(tmp_path, [fixture(tmp_path)], "b", now=NOW)
    (b / "lanes/v1/manifest.json").write_text(json.dumps({**m, "sources": [{**m["sources"][0], "file": "renamed.osm.pbf"}]}))
    s3 = FakeS3()
    lt.upload(str(a), prune=False, s3=s3, bucket="b", now=NOW)
    put = s3.objects["lanes/v1/manifest.json"]
    capsys.readouterr()
    lt.upload(str(b), prune=False, s3=s3, bucket="b", now=NOW)
    assert "already live with every tile" in capsys.readouterr().out
    assert s3.objects["lanes/v1/manifest.json"] == put


class StalledSwitch(FakeS3):
    """Once `stall` is set, the manifest put lands two days and an hour after it was stamped."""
    stall = False
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
        if self.stall and Key == "lanes/v1/manifest.json": self.clock += datetime.timedelta(days=2, hours=1)
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)


@pytest.mark.parametrize("path", ["a new build", "prune of the live build"])
def test_a_prune_in_the_same_run_judges_by_when_the_manifest_landed(tmp_path, path):
    """The manifest this run put is stamped at 18:00 but lands two days and an hour later, and
    --prune runs straight after: what it retired (the replaced build, or a generation it found
    in the bucket) counts from the landing, so it is not deleted in the same breath."""
    s3 = StalledSwitch()
    if path == "a new build":
        old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
        s3.clock = NOW - datetime.timedelta(hours=1)
        lt.upload(str(old), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
        out, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
        retired = "g20261122T170000Z"
    else:
        out, _ = build(tmp_path, [fixture(tmp_path)], "out", now=NOW - datetime.timedelta(hours=1))
        s3.clock = NOW - datetime.timedelta(hours=1)
        lt.upload(str(out), prune=False, s3=s3, bucket="b", clock=lambda: s3.clock)
        retired = "g20261001T000000Z"
        s3.objects[f"lanes/v1/{retired}/14/1/1.json"] = (b"x", days_ago(52))   # an interrupted upload turns up
    s3.clock, s3.stall = NOW, True
    lt.upload(str(out), prune=True, s3=s3, bucket="b", clock=lambda: s3.clock)
    live = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert live["published"] == "2026-11-22T18:00:00Z"
    assert lt.stamp_of(s3.objects["lanes/v1/manifest.json"][1]) == "2026-11-24T19:00:00Z"
    assert retired in s3.generations() and s3.deleted == []


def mixed(n):
    """An ASCII first digit, Arabic-Indic after it: int() still reads the number, and a pattern
    that checks only the first digit lets it through."""
    return str(n)[0] + str(n)[1:].translate(ARABIC)


def test_unicode_digits_never_pass_for_a_tile_column_or_row_on_disk(tmp_path):
    """The column directory as well as the row file, and a manifest row: only ASCII names are the
    tiles upload opens, so any other spelling is a file the manifest does not list."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    root = out / f"lanes/v1/{m['generation']}/14"
    X, Y = tile_of(JUNCTION)
    assert (X, Y) in lt.local_tiles(str(out), m["generation"])
    (root / str(X)).rename(root / mixed(X))
    found = lt.local_tiles(str(out), m["generation"])
    assert (X, Y) not in found and (mixed(X), f"{Y}.json") in found
    (root / mixed(X)).rename(root / str(X))
    (root / str(X) / f"{Y}.json").rename(root / str(X) / f"{mixed(Y)}.json")
    found = lt.local_tiles(str(out), m["generation"])
    assert (X, Y) not in found and (str(X), f"{mixed(Y)}.json") in found
    assert not lt.good_runs({mixed(Y): [[X, X]]}) and lt.good_runs({str(Y): [[X, X]]})
    gen = m["generation"]
    s3 = FakeS3({f"lanes/v1/{gen}/14/{X}/{mixed(Y)}.json": (b"x", NOW), f"lanes/v1/{gen}/14/{mixed(X)}/{Y}.json": (b"x", NOW)})
    assert lt.remote_tiles(s3, "b", gen) == {}


class Drops(FakeS3):
    """Takes a second conditional put without an error but keeps the first bytes."""
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
        if Key in self.objects: return {"ETag": etag(Body)}
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)


class RefusesAfterWriting(FakeS3):
    """Refuses a second conditional put, but only after it has written it."""
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
        there = Key in self.objects
        super().put_object(Bucket, Key, Body, ContentType, CacheControl)
        if there and IfNoneMatch == "*": raise Taken()
        return {"ETag": etag(Body)}


class DeniesTheSecond(FakeS3):
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
        if Key in self.objects: raise Denied()
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)


@pytest.mark.parametrize("bucket", [Ignores, Drops, RefusesAfterWriting])
def test_check_r2_trusts_only_a_refusal_that_kept_the_first_bytes(bucket):
    """Each half of the proof on its own: a put taken without a refusal fails it even when the
    first bytes stay, and a refusal fails it when the second bytes landed anyway."""
    s3 = bucket()
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert "does NOT honour" in str(e.value) and s3.objects == {}


def test_check_r2_raises_an_error_that_is_not_a_refusal():
    """Access denied on the second put proves nothing about conditions: it is raised as is."""
    s3 = DeniesTheSecond()
    with pytest.raises(Denied):
        lt.check_r2(s3, "b")
    assert s3.objects == {}


class Interleaved(FakeS3):
    """Runs `hook` once, right after a run's manifest switch is recorded: the moment between this
    run making its build live and its prune."""
    hook = None
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
        r = super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)
        if Key == lt.RECORD and Body != b"{}" and self.hook:
            hook, self.hook = self.hook, None
            hook()
        return r


def three_builds(tmp_path):
    """q live six days ago, replaced by o five days ago; n is the new build."""
    q, mq = build(tmp_path, [fixture(tmp_path)], "q", now=days_ago(6))
    o, _ = build(tmp_path, [fixture(tmp_path)], "o", now=days_ago(5))
    n, _ = build(tmp_path, [fixture(tmp_path)], "n", now=NOW)
    s3 = Interleaved()
    s3.clock = days_ago(6)
    lt.upload(str(q), prune=False, s3=s3, bucket="b", now=days_ago(6))
    q_manifest = s3.objects["lanes/v1/manifest.json"][0]
    s3.clock = days_ago(5)
    lt.upload(str(o), prune=False, s3=s3, bucket="b", now=days_ago(5))
    s3.clock = NOW
    return q, mq, n, s3, q_manifest


def test_a_rollback_racing_a_publish_is_stopped_by_the_lock_so_prune_never_takes_the_live_build(tmp_path):
    """Publishing n with --prune while another run rolls back to q (retired five days ago): were
    the rollback to land between n's switch and its prune, the prune would delete q's tiles with
    q live. The lock refuses the rollback outright."""
    q, mq, n, s3, _ = three_builds(tmp_path)
    refused = []
    def rollback():
        with pytest.raises(SystemExit) as e:
            lt.upload(str(q), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
        refused.append(str(e.value))
    s3.hook = rollback
    lt.upload(str(n), prune=True, s3=s3, bucket="b", now=NOW)
    assert refused and "another upload holds lanes/v1/.lock" in refused[0]
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == "g20261122T180000Z"
    assert free(s3)                                      # released when the run ends
    lt.upload(str(q), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)   # and taken again after
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == mq["generation"]


def test_a_manifest_switched_mid_run_without_the_lock_stops_the_prune(tmp_path):
    """A writer that skips the lock (q's manifest put back by hand) between n's switch and its
    prune: the run sees the live manifest is not n's and prunes nothing, so q's tiles stay."""
    q, mq, n, s3, q_manifest = three_builds(tmp_path)
    def put_back(): s3.objects["lanes/v1/manifest.json"] = (q_manifest, NOW)
    s3.hook = put_back
    with pytest.raises(SystemExit) as e:
        lt.upload(str(n), prune=True, s3=s3, bucket="b", now=NOW)
    assert "changed during this run" in str(e.value) and s3.deleted == []
    assert mq["generation"] in s3.generations() and free(s3)


@pytest.mark.parametrize("code", ["PreconditionFailed", "412", "ConditionalRequestConflict", "409"])
def test_a_held_lock_stops_an_upload_before_it_reads_or_writes(tmp_path, code):
    class Refused(Exception):
        response = {"Error": {"Code": code}}
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
            if Key == lt.LOCK and Key in self.objects: raise Refused()
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)
    out, _ = build(tmp_path, [fixture(tmp_path)])
    held = json.dumps({"token": "theirs", "since": "2026-11-22T17:00:00Z"}).encode()
    s3 = S3({lt.LOCK: (held, NOW)})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "since 2026-11-22T17:00:00Z" in str(e.value) and "token theirs" in str(e.value)
    assert "lanes_tile.py unlock" in str(e.value)
    assert s3.order == [] and s3.objects == {lt.LOCK: (held, NOW)}         # theirs, untouched


def test_the_lock_is_released_when_a_run_fails_and_never_when_it_is_someone_elses(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3(fail_put=m["tiles"].format(x=tile_of(JUNCTION)[0], y=tile_of(JUNCTION)[1]))
    with pytest.raises(OSError):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert free(s3)
    s3 = FakeS3()
    token = lt.new_token()
    lt.take_lock(s3, "b", lambda: NOW, token)
    s3.objects[lt.LOCK] = (json.dumps({"token": "another run's"}).encode(), NOW)   # deleted as stale, retaken
    lt.release_lock(s3, "b", token)
    assert not free(s3)
    s3.objects[lt.LOCK] = (b"<html>", NOW)          # unreadable: not provably this run's, so left
    lt.release_lock(s3, "b", token)
    assert not free(s3)


def test_an_error_taking_the_lock_that_is_not_a_refusal_is_raised(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
            if Key == lt.LOCK: raise Denied()
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)
    with pytest.raises(Denied):
        lt.upload(str(out), prune=False, s3=S3(), bucket="b", now=NOW)


def test_an_extract_refreshed_in_place_mid_build_cannot_mix_snapshots(tmp_path, monkeypatch):
    """A new download written over the extract after it was hashed and before it was scanned:
    the build scans its staged copy, so the manifest's hash is of the bytes scanned, and the
    copies are gone afterwards."""
    import hashlib
    src = fixture(tmp_path)
    real = lt.scan
    def refreshed(path):
        with open(src, "w") as f: f.write('<?xml version="1.0"?><osm version="0.6"></osm>')
        return real(path)
    monkeypatch.setattr(lt, "scan", refreshed)
    out, m = build(tmp_path, [src])
    assert m["sources"][0]["sha256"] == hashlib.sha256(OSM.encode()).hexdigest()
    assert m["sources"][0]["file"] == "orlando-latest.osm" and m["tile_count"] > 0
    assert sorted(os.listdir(out)) == ["coverage-orlando.json", "lanes"]


def test_a_boundary_refreshed_in_place_mid_build_cannot_mix_snapshots(tmp_path, monkeypatch):
    """The boundary rewritten after it was read: its recorded hash is of the copy that was read."""
    import hashlib
    src = fixture(tmp_path)
    real = lt.read_poly
    def refreshed(path, **kw):
        rings = real(path, **kw)
        (tmp_path / "orlando.poly").write_text(POLY.replace("-81.50", "-81.60"))
        return rings
    monkeypatch.setattr(lt, "read_poly", refreshed)
    out, m = build(tmp_path, [src])
    assert m["sources"][0]["boundary_sha256"] == hashlib.sha256(POLY.encode()).hexdigest()


def test_the_staging_copies_are_removed_when_a_build_fails(tmp_path):
    src = fixture(tmp_path)
    (tmp_path / "orlando.poly").write_text("orlando\n1\n  -81.5 28.4\n")       # cut short
    out = tmp_path / "out"
    with pytest.raises(SystemExit):
        lt.build(str(out), [src], now=NOW)
    assert not out.exists()                          # this run made it, so it is gone
    out.mkdir()
    with pytest.raises(SystemExit):
        lt.build(str(out), [src], now=NOW)
    assert os.listdir(out) == []                     # made before: left, empty
    (tmp_path / "orlando.poly").write_text(POLY)
    lt.build(str(out), [src], now=NOW)                                      # the same directory, rerun


def test_an_extract_named_without_latest_names_its_coverage_and_source_plainly(tmp_path):
    import osmium
    path = tmp_path / "plain.osm.pbf"
    w = osmium.SimpleWriter(str(path)); w.add_node(osmium.osm.mutable.Node(id=1, location=(-81.3, 28.5))); w.close()
    (tmp_path / "plain.poly").write_text(POLY)
    out, m = build(tmp_path, [str(path)])
    assert (out / "coverage-plain.json").exists() and m["sources"][0]["name"] == "plain"
    assert m["sources"][0]["file"] == "plain.osm.pbf"


class WriterMidRun(FakeS3):
    """Another writer, outside the lock, puts its own manifest while this run sends its tiles."""
    theirs = b""
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
        if self.theirs and "/14/" in Key:
            self.objects["lanes/v1/manifest.json"], self.theirs = (self.theirs, self.clock), b""
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)


@pytest.mark.parametrize("start", ["a live manifest", "no manifest"])
def test_the_manifest_switch_is_conditional_on_the_manifest_this_run_read(tmp_path, start):
    old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
    s3 = WriterMidRun()
    if start == "a live manifest": lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW)
    theirs = live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z")
    s3.theirs = theirs
    with pytest.raises(SystemExit) as e:
        lt.upload(str(new), prune=True, s3=s3, bucket="b", now=NOW)
    assert "changed since this run read it" in str(e.value)
    assert s3.objects["lanes/v1/manifest.json"][0] == theirs and s3.objects[lt.RECORD][0] == b"{}"
    assert free(s3) and s3.deleted == []


class OverwrittenAtOnce(FakeS3):
    """Another writer's manifest lands straight after this run's put, before its head."""
    def head_object(self, Bucket, Key):
        if Key == "lanes/v1/manifest.json":
            self.objects[Key] = (live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z"), self.clock)
        return super().head_object(Bucket, Key)


def test_a_manifest_overwritten_straight_after_the_put_is_never_recorded(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = OverwrittenAtOnce()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "is not the one just put" in str(e.value) and s3.objects[lt.RECORD][0] == b"{}"


class SwitchedBetweenBatches(FakeS3):
    """The live manifest is put back by hand after prune's first batch of deletes."""
    swap = None
    def delete_objects(self, Bucket, Delete):
        r = super().delete_objects(Bucket, Delete)
        if self.swap and Delete["Objects"][0]["Key"] != lt.LOCK:
            self.objects["lanes/v1/manifest.json"], self.swap = (self.swap, self.clock), None
        return r


def test_prune_checks_the_live_manifest_again_before_every_batch_of_deletes(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)], now=days_ago(5))
    s3 = SwitchedBetweenBatches()
    s3.clock = days_ago(5)
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=days_ago(5))
    s3.objects.update({f"lanes/v1/g20261001T000000Z/14/1/{i}.json": (b"x", days_ago(52)) for i in range(1500)})
    s3.clock = days_ago(4)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=days_ago(4))          # records it as retired
    s3.clock = NOW
    s3.swap = live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z")
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "changed during this run" in str(e.value)
    assert len(s3.deleted) == 1000 and free(s3)


def test_a_dry_run_lists_what_prune_would_delete_and_writes_nothing(tmp_path, capsys):
    q, mq, n, s3, _ = three_builds(tmp_path)
    s3.objects[f"lanes/v1/{mq['generation']}/14/1/2.json"] = (b"x", days_ago(6))
    before = dict(s3.objects)
    capsys.readouterr()
    lt.upload(str(n), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True)
    said = capsys.readouterr().out
    tiles = 1 + len(lt.from_runs(mq["populated"]))
    assert f"would delete {tiles} files of {mq['generation']} (retired 2026-11-17T18:00:00Z)" in said
    assert "dry run: " + f"{tiles} files of 1 generations would be pruned; nothing deleted" in said
    assert "would delete" not in said.split("g20261117T180000Z")[0].splitlines()[-1]   # o, live until now: kept
    assert "would record g20261117T180000Z as retired now (2026-11-22T18:00:00Z)" in said
    assert s3.objects == before and s3.deleted == []
    lt.upload(str(n), prune=True, s3=s3, bucket="b", now=NOW)                # the real run agrees
    assert sorted(set(k.split("/")[2] for k in s3.deleted)) == [mq["generation"]] and len(s3.deleted) == tiles
    with pytest.raises(SystemExit) as e:
        lt.upload(str(n), prune=False, s3=s3, bucket="b", now=NOW, dry_run=True)
    assert "pass both" in str(e.value)
    capsys.readouterr()
    lt.upload(str(n), prune=True, s3=FakeS3(), bucket="b", now=NOW, dry_run=True)
    assert "no live manifest" in capsys.readouterr().out


def test_main_passes_dry_run(monkeypatch):
    seen = {}
    monkeypatch.setattr(lt, "upload", lambda out, prune, **kw: seen.update(out=out, prune=prune, **kw))
    lt.main(["lanes_tile.py", "upload", "d", "--prune", "--dry-run"])
    assert seen == {"out": "d", "prune": True, "rollback": False, "dry_run": True}


def test_build_into_a_file_is_refused_clearly(tmp_path):
    f = tmp_path / "out"
    f.write_text("x")
    with pytest.raises(SystemExit) as e:
        lt.build(str(f), [fixture(tmp_path)], now=NOW)
    assert "is a file" in str(e.value)


def test_an_error_on_the_manifest_put_that_is_not_a_refusal_is_raised(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, **kw):
            if Key == "lanes/v1/manifest.json": raise Denied()
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch, **kw)
    s3 = S3()
    with pytest.raises(Denied):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert free(s3)


# The lock's holder, takeover, release and unlock; signals; retried puts

def held_lock(token="theirs", host="otherhost", pid=4242, since="2026-11-22T10:00:00Z"):
    return json.dumps({"token": token, "since": since, "host": host, "pid": pid}).encode()


def test_the_lock_names_its_host_and_pid(tmp_path):
    s3 = FakeS3()
    lt.take_lock(s3, "b", lambda: NOW, "mine")
    import socket
    body = json.loads(s3.objects[lt.LOCK][0])
    assert body == {"token": "mine", "since": "2026-11-22T18:00:00Z", "host": lt.host_id(), "pid": os.getpid()}
    assert socket.gethostname() not in s3.objects[lt.LOCK][0].decode()      # the bucket is public


def test_a_lock_is_never_taken_over_by_age(tmp_path):
    """Its holder may be a prune paused mid-batch: only unlock frees it, however old."""
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({lt.LOCK: (held_lock(), NOW - datetime.timedelta(days=30))})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "machine otherhost, pid 4242" in str(e.value) and "720.0 hours ago" in str(e.value)
    assert s3.order == [] and s3.objects == {lt.LOCK: (held_lock(), NOW - datetime.timedelta(days=30))}
    with pytest.raises(SystemExit):
        lt.main(["lanes_tile.py", "upload", str(out), "--take-over-after", "1"])


class LandsThenRefused(FakeS3):
    """An SDK retry: the first try of a put to `key` lands but its reply is lost, and the retry
    is refused by its own condition."""
    key = None
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
        r = super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
        if Key == self.key:
            self.key = None
            raise Taken()
        return r


def test_a_retried_lock_put_that_had_landed_is_taken_as_held(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = LandsThenRefused()
    s3.key = lt.LOCK
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "lanes/v1/manifest.json" in s3.objects and free(s3)


def test_a_retried_manifest_put_that_had_landed_is_taken_as_put(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = LandsThenRefused()
    s3.key = "lanes/v1/manifest.json"
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]
    assert json.loads(s3.objects[lt.RECORD][0]) != {}                          # recorded as put


def test_release_is_conditional_on_the_lock_it_read_and_never_raises(capsys):
    class S3(FakeS3):
        def get_object(self, Bucket, Key):
            r = super().get_object(Bucket, Key)
            if Key == lt.LOCK:            # another writer changes it between the read and the free put
                self.objects[Key] = (held_lock("taker"), self.clock)
            return r
    s3 = S3({lt.LOCK: (held_lock("mine"), NOW)})
    lt.release_lock(s3, "b", "mine")
    assert json.loads(s3.objects[lt.LOCK][0])["token"] == "taker"
    assert "changed while this run was releasing it" in capsys.readouterr().err


def test_a_failed_release_does_not_hide_the_runs_own_error(tmp_path, capsys):
    out, m = build(tmp_path, [fixture(tmp_path)])
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == lt.LOCK and b'"free"' in Body: raise Denied()
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3 = S3(fail_put=m["tiles"].format(x=tile_of(JUNCTION)[0], y=tile_of(JUNCTION)[1]))
    with pytest.raises(OSError, match="network"):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "could not release lanes/v1/.lock" in capsys.readouterr().err and not free(s3)


@pytest.mark.parametrize("signum", ["SIGTERM", "SIGHUP"])
def test_a_kill_or_closed_terminal_mid_run_releases_the_lock(tmp_path, signum):
    import signal
    sig = getattr(signal, signum)
    out, _ = build(tmp_path, [fixture(tmp_path)])
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == "lanes/v1/manifest.json": os.kill(os.getpid(), sig)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    before = signal.getsignal(sig)
    s3 = S3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert f"stopped by signal {int(sig)}" in str(e.value)
    assert free(s3) and signal.getsignal(sig) == before


def test_unlock_shows_the_holder_and_frees_only_once_confirmed(capsys):
    s3 = FakeS3({lt.LOCK: (held_lock(), NOW - datetime.timedelta(hours=5))})
    asked = []
    with pytest.raises(SystemExit) as e:
        lt.unlock(s3, "b", confirm=lambda q: asked.append(q) or "yes", now=NOW)
    assert "left as it is" in str(e.value) and not free(s3) and "unlock" in asked[0]
    assert "machine otherhost, pid 4242, token theirs, since 2026-11-22T10:00:00Z, 5.0 hours ago" in capsys.readouterr().out
    lt.unlock(s3, "b", confirm=lambda q: "unlock\n", now=NOW)
    assert free(s3) and "freed lanes/v1/.lock" in capsys.readouterr().out
    lt.unlock(s3, "b", confirm=lambda q: pytest.fail("asked with no lock"), now=NOW)
    assert "nothing to unlock" in capsys.readouterr().out


def test_unlock_leaves_a_lock_taken_since_it_was_shown():
    s3 = FakeS3({lt.LOCK: (held_lock(), NOW - datetime.timedelta(hours=5))})
    def confirm(q):
        s3.objects[lt.LOCK] = (held_lock("a new run"), NOW)
        return "unlock"
    with pytest.raises(SystemExit) as e:
        lt.unlock(s3, "b", confirm=confirm, now=NOW)
    assert "changed since it was shown" in str(e.value)
    assert json.loads(s3.objects[lt.LOCK][0])["token"] == "a new run"


def test_main_runs_unlock_and_rejects_dry_run_without_prune(monkeypatch):
    called = []
    monkeypatch.setattr(lt, "unlock", lambda force: called.append(force))
    lt.main(["lanes_tile.py", "unlock"])
    lt.main(["lanes_tile.py", "unlock", "--force"])
    assert called == [False, True]
    with pytest.raises(SystemExit) as e:
        lt.main(["lanes_tile.py", "upload", "d", "--dry-run"])
    assert e.value.code == 2


# check-r2's If-Match checks

class IgnoresIfMatch(FakeS3):
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, IfMatch=None):
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch)


class RefusesEveryIfMatch(FakeS3):
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, IfMatch=None):
        if IfMatch: raise Taken()
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch)


@pytest.mark.parametrize("bucket, named", [
    (IgnoresIfMatch, "If-Match on put, with a wrong ETag"),
    (RefusesEveryIfMatch, "If-Match on put, with the right ETag"),
])
def test_check_r2_proves_if_match_on_put(bucket, named):
    s3 = bucket()
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert "does NOT honour" in str(e.value) and named in str(e.value) and s3.objects == {}
    assert "If-None-Match" not in str(e.value)        # only the checks that failed are named


# The dry run refuses what the real run would

def test_a_dry_run_refuses_an_older_build_and_another_builds_id(tmp_path):
    old, m_old = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
    new, m = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
    s3 = FakeS3()
    lt.upload(str(new), prune=False, s3=s3, bucket="b", now=NOW)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(old), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True)
    assert "pass --rollback" in str(e.value)
    lt.upload(str(old), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True, rollback=True)
    assert lt.claim_key(m_old["generation"]) not in s3.objects                  # a dry run claims nothing
    elsewhere = tmp_path / "z"; elsewhere.mkdir()
    other, _ = build(tmp_path, [fixture(elsewhere, "orlando", OSM.replace('v="left|through|through;right"', 'v="left|through"'))],
                     "other", now=NOW)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(other), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True)
    assert "different build with the id" in str(e.value)


# Staging: torn copies, leftovers, free space, cleanup

def test_a_source_that_changes_while_it_is_copied_is_refused(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    real = shutil.copyfile
    def still_downloading(a, b):
        r = real(a, b)
        if a == src:
            with open(src, "a") as f: f.write("<!-- more -->")
        return r
    monkeypatch.setattr(lt.shutil, "copyfile", still_downloading)
    out = tmp_path / "out"
    with pytest.raises(SystemExit) as e:
        lt.build(str(out), [src], now=NOW)
    assert "changed while it was being copied" in str(e.value) and not out.exists()


def test_a_source_replaced_by_a_rename_during_the_copy_is_refused(tmp_path, monkeypatch):
    """Same size, same bytes even, but a new file (another inode) put in its place."""
    src = fixture(tmp_path)
    real = shutil.copyfile
    def replaced(a, b):
        r = real(a, b)
        if a == src:
            tmp = src + ".new"; real(src, tmp); os.replace(tmp, src)
        return r
    monkeypatch.setattr(lt.shutil, "copyfile", replaced)
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [src], now=NOW)
    assert "changed while it was being copied" in str(e.value)


def test_a_killed_builds_staging_copies_are_removed(tmp_path):
    src = fixture(tmp_path)
    out = tmp_path / "out"
    (out / ".lanes-staging").mkdir(parents=True)
    (out / ".lanes-staging" / "orlando-latest.osm").write_text("left by a killed build")
    (out / ".staging-photos").mkdir()                                  # someone else's dotfolder
    (out / ".staging-photos" / "a.jpg").write_text("theirs")
    lt.build(str(out), [src], now=NOW)
    assert not (out / ".lanes-staging").exists() and (out / ".staging-photos" / "a.jpg").read_text() == "theirs"


def test_too_little_free_space_stops_before_copying(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    monkeypatch.setattr(lt.shutil, "disk_usage", lambda p: shutil._ntuple_diskusage(10**12, 10**12 - 1000, 1000))
    out = tmp_path / "out"
    with pytest.raises(SystemExit) as e:
        lt.build(str(out), [src], now=NOW)
    assert "not enough free space" in str(e.value) and "0.0 GB free" in str(e.value) and not out.exists()


def test_a_failed_cleanup_is_reported_without_hiding_the_builds_error(tmp_path, monkeypatch, capsys):
    src = fixture(tmp_path)
    (tmp_path / "orlando.poly").write_text("orlando\n1\n  -81.5 28.4\n")       # the build's own error
    def stuck(path, *a, **kw): raise PermissionError(13, "Permission denied", path)
    monkeypatch.setattr(lt.shutil, "rmtree", stuck)
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [src], now=NOW)
    assert "not enough" not in str(e.value) and "changed while" not in str(e.value)
    err = capsys.readouterr().err
    assert "could not clean up" in err and ".lanes-staging" in err and "Permission denied" in err



# Requests that must land before the lock goes: the manifest put and the prune deletes

def prune_ready(tmp_path, s3):
    """A live build, and an old generation retired long enough ago to be pruned."""
    out, _ = build(tmp_path, [fixture(tmp_path)], now=days_ago(5))      # built before it is uploaded
    s3.clock = days_ago(5)
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=days_ago(5))
    s3.objects["lanes/v1/g20261001T000000Z/14/1/1.json"] = (b"x", days_ago(52))
    s3.clock = days_ago(4)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=days_ago(4))   # records it as retired
    s3.clock = NOW
    return out


@pytest.mark.parametrize("during", ["delete", "manifest"])
def test_a_signal_during_a_delete_or_the_switch_waits_for_it_to_return(tmp_path, during):
    """SIGTERM while a prune delete or the manifest put is under way: the request finishes (here
    the batch is deleted, the manifest put and recorded) before the run stops and lets the lock go,
    so no later run can find a request of this one still landing."""
    import signal
    class S3(FakeS3):
        armed = False
        def delete_objects(self, Bucket, Delete):
            if self.armed and during == "delete": os.kill(os.getpid(), signal.SIGTERM)
            return super().delete_objects(Bucket, Delete)
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if self.armed and during == "manifest" and Key == "lanes/v1/manifest.json":
                os.kill(os.getpid(), signal.SIGTERM)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3 = S3()
    if during == "delete":
        out = prune_ready(tmp_path, s3)
    else:
        out, _ = build(tmp_path, [fixture(tmp_path)])
    s3.armed = True
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "stopped by signal" in str(e.value) and free(s3)
    if during == "delete":
        assert s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"]
    else:
        assert "lanes/v1/manifest.json" in s3.objects
        record = json.loads(s3.objects[lt.RECORD][0])          # the signal waited for the record too
        assert record["etag"] == etag(s3.objects["lanes/v1/manifest.json"][0])


@pytest.mark.parametrize("during", ["delete", "manifest"])
def test_a_request_of_unknown_outcome_keeps_the_lock(tmp_path, capsys, during):
    """A prune delete or the manifest put that times out may still land: the lock stays, so a
    rollback cannot go live under a delete still on its way."""
    class S3(FakeS3):
        armed = False
        def delete_objects(self, Bucket, Delete):
            if self.armed and during == "delete": raise OSError("read timeout")
            return super().delete_objects(Bucket, Delete)
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if self.armed and during == "manifest" and Key == "lanes/v1/manifest.json": raise OSError("read timeout")
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3 = S3()
    if during == "delete":
        out = prune_ready(tmp_path, s3)
    else:
        out, _ = build(tmp_path, [fixture(tmp_path)])
    s3.armed = True
    with pytest.raises(OSError, match="read timeout"):
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    err = capsys.readouterr().err
    assert not free(s3) and "is kept" in err and "read timeout" in err and "unlock" in err
    s3.armed = False
    with pytest.raises(SystemExit) as e:                       # the next run is held off
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "another upload holds" in str(e.value)


def test_a_refused_switch_is_a_known_outcome_and_releases_the_lock(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z"), days_ago(52))})
    real = s3.put_object
    def theirs_first(Bucket, Key, Body, ContentType, CacheControl, **kw):
        if Key == "lanes/v1/manifest.json":
            s3.objects[Key] = (live_manifest("g20261002T000000Z", "2026-10-02T00:00:00Z"), NOW)
        return real(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3.put_object = theirs_first
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "changed since this run read it" in str(e.value) and free(s3)


def test_unlock_refuses_while_the_holder_runs_on_this_machine(capsys):
    import socket
    s3 = FakeS3({lt.LOCK: (held_lock(host=lt.host_id(), pid=os.getpid()), NOW)})
    with pytest.raises(SystemExit) as e:
        lt.unlock(s3, "b", confirm=lambda q: pytest.fail("asked while it runs"), now=NOW)
    assert f"process {os.getpid()} on this machine is still running" in str(e.value) and not free(s3)
    gone = 2 ** 22 + 12345
    while lt.alive(gone): gone += 1
    s3.objects[lt.LOCK] = (held_lock(host=lt.host_id(), pid=gone), NOW)
    lt.unlock(s3, "b", confirm=lambda q: "unlock", now=NOW)
    assert free(s3)


# One build per directory

def test_a_second_build_into_the_same_directory_is_refused_and_leaves_the_first_alone(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    out = tmp_path / "out"
    seen = {}
    real = lt._build
    def second_starts(out_, stage, *a):
        with pytest.raises(SystemExit) as e:
            lt.build(str(out), [src], now=NOW)
        seen["refusal"] = str(e.value)
        seen["stage there"] = os.path.isdir(stage)
        return real(out_, stage, *a)
    monkeypatch.setattr(lt, "_build", second_starts)
    lt.build(str(out), [src], now=NOW)
    assert "another build is writing into" in seen["refusal"] and seen["stage there"]
    assert sorted(os.listdir(out)) == ["coverage-orlando.json", "lanes"]       # lock file gone too


@pytest.mark.parametrize("error, known", [
    (Denied(), True), (Taken(), True), (OSError("connection reset"), False),
    (type("E", (Exception,), {"response": {"Error": {"Code": "InternalError"}, "ResponseMetadata": {"HTTPStatusCode": 500}}})(), False),
    (type("E", (Exception,), {"response": {"Error": {"Code": "SlowDown"}}})(), True),      # turned away, not carried out
])
def test_only_a_4xx_answer_is_a_known_outcome(error, known):
    assert lt.answered(error) is known



def test_a_probe_that_cannot_be_deleted_fails_the_check_since_prune_deletes_that_way(capsys):
    s3 = FakeS3()
    s3.delete_objects = lambda Bucket, Delete: {"Errors": [{"Key": Delete["Objects"][0]["Key"], "Code": "AccessDenied"}]}
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert "delete_objects (AccessDenied: how prune deletes)" in str(e.value)
    assert "could not delete the probe" in capsys.readouterr().err


def test_a_second_signal_during_the_release_does_not_cut_it_short(tmp_path):
    import signal
    out, _ = build(tmp_path, [fixture(tmp_path)])
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == "lanes/v1/manifest.json": os.kill(os.getpid(), signal.SIGTERM)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
        def get_object(self, Bucket, Key):
            if Key == lt.LOCK and "lanes/v1/manifest.json" in self.objects:
                os.kill(os.getpid(), signal.SIGHUP)                # the terminal closes mid-release
            return super().get_object(Bucket, Key)
    before = signal.getsignal(signal.SIGHUP)
    s3 = S3()
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert free(s3) and signal.getsignal(signal.SIGHUP) == before


def test_an_interrupt_during_the_release_is_reported_then_raised(capsys):
    s3 = FakeS3({lt.LOCK: (held_lock("mine"), NOW)})
    def ctrl_c(**kw): raise KeyboardInterrupt()
    s3.put_object = ctrl_c
    with pytest.raises(KeyboardInterrupt):
        lt.release_lock(s3, "b", "mine")
    assert "could not release" in capsys.readouterr().err


def test_unlock_with_no_terminal_leaves_the_lock():
    s3 = FakeS3({lt.LOCK: (held_lock(), NOW)})
    def no_tty(q): raise EOFError()
    with pytest.raises(SystemExit) as e:
        lt.unlock(s3, "b", confirm=no_tty, now=NOW)
    assert "left as it is" in str(e.value) and not free(s3)


def test_a_failed_build_into_a_directory_it_did_not_make_removes_what_it_wrote(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    out = tmp_path / "out"
    out.mkdir()
    (out / ".keep").write_text("the user's")
    def fails(*a): raise RuntimeError("disk full")
    monkeypatch.setattr(lt, "build_tiles", fails)
    with pytest.raises(RuntimeError):
        lt.build(str(out), [src], now=NOW)
    assert os.listdir(out) == [".keep"]                     # coverage file gone, dotfiles kept
    monkeypatch.undo()
    lt.build(str(out), [src], now=NOW)                      # the rerun is not refused


def test_a_missing_extract_is_named():
    with pytest.raises(SystemExit) as e:
        lt.build("unused", ["nowhere/florida-latest.osm.pbf"], now=NOW)
    assert "no extract nowhere/florida-latest.osm.pbf" in str(e.value)


@pytest.mark.parametrize("file, name", [
    ("new-york-latest.osm.pbf", "new-york"), ("new-york.osm.pbf", "new-york"),
    ("x-latestish.osm.pbf", "x-latestish"), ("a-latest-b-latest.osm.pbf", "a-latest-b"),
])
def test_only_a_trailing_latest_is_dropped_from_an_extract_name(file, name):
    assert lt.extract_name(f"dir/{file}") == name


def test_runs_that_overlap_are_refused_and_a_huge_count_is_never_listed():
    assert not lt.good_runs({"5": [[1, 4], [3, 6]]}) and not lt.good_runs({"5": [[1, 2], [3, 6]]})
    assert not lt.good_runs({"5": [[5, 6], [1, 2]]}) and lt.good_runs({"5": [[1, 2], [4, 6]]})
    every = {str(y): [[0, lt.N - 1]] for y in range(lt.N)}
    assert lt.run_count(every) == lt.N * lt.N


# The lock is a key that stays: held and free by conditional puts, never deleted

def test_the_lock_is_freed_by_a_conditional_put_and_taken_again_from_free(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    freed = json.loads(s3.objects[lt.LOCK][0])
    assert freed["free"] is True and freed["by"] and freed["nonce"]
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    again = json.loads(s3.objects[lt.LOCK][0])
    assert again["free"] is True and again["nonce"] != freed["nonce"]      # every transition a new revision


def test_a_lost_reply_to_the_release_never_frees_the_next_runs_lock():
    """The free put lands, its reply is lost, and before the SDK's retry another run takes the
    lock. The retry is refused (the ETag moved on); the lock stays the other run's."""
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            r = super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
            if Key == lt.LOCK and b'"free"' in Body and not getattr(self, "done", False):
                self.done = True
                lt.take_lock(self, "b", lambda: NOW, "next run")   # the next run, between the tries
                return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)   # the retry
            return r
    s3 = S3()
    lt.take_lock(s3, "b", lambda: NOW, "mine")
    lt.release_lock(s3, "b", "mine", lambda: NOW)
    assert json.loads(s3.objects[lt.LOCK][0])["token"] == "next run"


def test_a_retried_release_that_had_landed_counts_as_freed(capsys):
    s3 = LandsThenRefused()
    lt.take_lock(s3, "b", lambda: NOW, "mine")
    s3.key = lt.LOCK
    lt.release_lock(s3, "b", "mine", lambda: NOW)
    assert free(s3) and "changed" not in capsys.readouterr().err


def test_check_r2_needs_no_conditional_delete(capsys):
    class NoDeleteConditions(FakeS3):
        def delete_object(self, Bucket, Key, IfMatch=None): raise AssertionError("never called")
    lt.check_r2(NoDeleteConditions(), "b")
    assert "atomic" in capsys.readouterr().out


# Ctrl-C, and requests that may land late

def test_ctrl_c_during_a_prune_delete_waits_for_it_like_any_signal(tmp_path):
    import signal
    class S3(FakeS3):
        armed = False
        def delete_objects(self, Bucket, Delete):
            if self.armed: os.kill(os.getpid(), signal.SIGINT)
            return super().delete_objects(Bucket, Delete)
    s3 = S3()
    out = prune_ready(tmp_path, s3)
    s3.armed = True
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert f"stopped by signal {int(signal.SIGINT)}" in str(e.value)
    assert s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"] and free(s3)


def test_an_interrupt_that_gets_through_a_request_keeps_the_lock(tmp_path, capsys):
    class S3(FakeS3):
        armed = False
        def delete_objects(self, Bucket, Delete):
            if self.armed: raise KeyboardInterrupt()
            return super().delete_objects(Bucket, Delete)
    s3 = S3()
    out = prune_ready(tmp_path, s3)
    s3.armed = True
    with pytest.raises(KeyboardInterrupt):
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert not free(s3) and "is kept" in capsys.readouterr().err


def test_prune_deletes_go_through_the_single_attempt_client(tmp_path):
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    calls = []
    class Once:
        def delete_objects(self, **kw):
            calls.append(kw)
            return s3.delete_objects(**kw)
        def __getattr__(self, name): return getattr(s3, name)
    s3.lanes_single_attempt = Once()
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert len(calls) == 1 and s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"]


def test_connect_makes_a_single_attempt_client_for_the_deletes(monkeypatch):
    boto3 = pytest.importorskip("boto3")
    for k in ("R2_ACCOUNT", "R2_KEY_ID", "R2_SECRET", "R2_BUCKET"): monkeypatch.setenv(k, "x")
    s3, bucket = lt.connect()                                    # builds clients; sends nothing
    assert s3.meta.config.retries["total_max_attempts"] == 9
    assert s3.lanes_single_attempt.meta.config.retries["total_max_attempts"] == 1     # no retry at all


# The build lock survives a failed build removing its directory

def test_a_failed_build_removing_its_directory_still_holds_off_a_second_one(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    out = tmp_path / "out"
    seen = {}
    def fails_after_removing(out_, stage, *a):
        shutil.rmtree(out_)                                     # as its cleanup would
        with pytest.raises(SystemExit) as e:
            lt.build(str(out), [src], now=NOW)
        seen["refusal"] = str(e.value)
        raise RuntimeError("scan failed")
    monkeypatch.setattr(lt, "_build", fails_after_removing)
    with pytest.raises(RuntimeError):
        lt.build(str(out), [src], now=NOW)
    assert "another build is writing into" in seen["refusal"]
    assert (tmp_path / ".out.build-lock").exists() and not out.exists()
    monkeypatch.undo()
    lt.build(str(out), [src], now=NOW)                          # and free again once it ended



def test_unlock_force_frees_a_lock_whose_pid_a_restart_gave_to_another_program(capsys):
    import socket
    s3 = FakeS3({lt.LOCK: (held_lock(host=lt.host_id(), pid=os.getpid()), NOW)})
    with pytest.raises(SystemExit) as e:
        lt.unlock(s3, "b", confirm=lambda q: "unlock", now=NOW)
    assert "unlock --force" in str(e.value) and "python" in str(e.value).lower() and not free(s3)
    lt.unlock(s3, "b", confirm=lambda q: "unlock", now=NOW, force=True)
    assert free(s3) and "taking it for another program" in capsys.readouterr().out


def test_a_signal_during_a_put_recovered_from_still_stops_the_run(tmp_path):
    """SIGTERM during the manifest put, whose reply is lost and whose retry is refused: the run
    recovers (the manifest is its own) and then stops, before any prune."""
    import signal
    class S3(LandsThenRefused):
        armed = False
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if self.armed and Key == "lanes/v1/manifest.json": os.kill(os.getpid(), signal.SIGTERM)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3 = S3()
    out = prune_ready(tmp_path, s3)
    s3.objects["lanes/v1/manifest.json"] = (live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z"), days_ago(5))
    s3.key, s3.armed = "lanes/v1/manifest.json", True
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "stopped by signal" in str(e.value) and s3.deleted == [] and free(s3)


def test_a_retired_entry_that_is_not_a_generation_id_is_refused():
    raw = live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z",
                        retired=[{"generation": "../manifest.json", "retired": "2026-11-02T00:00:00Z"}])
    with pytest.raises(SystemExit) as e:
        lt.check_live(raw)
    assert "not a well-formed manifest" in str(e.value) or "bad retired" in str(e.value)


def test_a_damaged_boundary_is_named_by_the_file_given_not_its_staged_copy(tmp_path):
    src = fixture(tmp_path)
    (tmp_path / "orlando.poly").write_text("orlando\n1\n  -81.5 28.4\n")
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [src], now=NOW)
    assert str(tmp_path / "orlando.poly") in str(e.value) and ".staging-" not in str(e.value)


def test_connect_refuses_a_boto3_older_than_1_36(monkeypatch):
    boto3 = pytest.importorskip("boto3")
    for k in ("R2_ACCOUNT", "R2_KEY_ID", "R2_SECRET", "R2_BUCKET"): monkeypatch.setenv(k, "x")
    monkeypatch.setattr(boto3, "__version__", "1.35.99")
    with pytest.raises(SystemExit) as e:
        lt.connect()
    assert "1.36" in str(e.value)


# Round 3: a killed build, deferred-signal notice, check-r2 on ETags, a lock taken and freed in between

def test_a_build_stopped_by_kill_cleans_up_like_a_failed_one(tmp_path, monkeypatch):
    import signal
    src = fixture(tmp_path)
    out = tmp_path / "out"
    real = lt.build_tiles
    def killed(ways):
        os.kill(os.getpid(), signal.SIGTERM)
        return real(ways)
    monkeypatch.setattr(lt, "build_tiles", killed)
    before = signal.getsignal(signal.SIGTERM)
    with pytest.raises(SystemExit) as e:
        lt.build(str(out), [src], now=NOW)
    assert "stopped by signal" in str(e.value) and not out.exists() and signal.getsignal(signal.SIGTERM) == before


@pytest.mark.parametrize("out", [".", "..", "/"])
def test_build_refuses_a_path_with_no_name_of_its_own(out):
    with pytest.raises(SystemExit) as e:
        lt.build(out, [__file__], now=NOW)
    assert "named new directory" in str(e.value)


def test_a_deferred_signal_says_it_is_waiting(tmp_path, capsys):
    import signal
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == "lanes/v1/manifest.json": os.kill(os.getpid(), signal.SIGTERM)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    out, _ = build(tmp_path, [fixture(tmp_path)])
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=S3(), bucket="b", now=NOW)
    assert "stopping once the request under way returns" in capsys.readouterr().err


def test_connect_sets_timeouts(monkeypatch):
    pytest.importorskip("boto3")
    for k in ("R2_ACCOUNT", "R2_KEY_ID", "R2_SECRET", "R2_BUCKET"): monkeypatch.setenv(k, "x")
    s3, _ = lt.connect()
    assert s3.meta.config.connect_timeout == 10 and s3.meta.config.read_timeout == 30
    once = s3.lanes_single_attempt.meta.config
    assert once.connect_timeout == 10 and once.read_timeout == 120       # a batch of 1000 deletes, no retry


class OtherGetEtag(FakeS3):
    def get_object(self, Bucket, Key):
        got = super().get_object(Bucket, Key)
        return {**got, "ETag": "W/" + got["ETag"]}


class OtherGetTime(FakeS3):
    def get_object(self, Bucket, Key):
        return {**super().get_object(Bucket, Key), "LastModified": NOW + datetime.timedelta(seconds=3)}


@pytest.mark.parametrize("bucket, named", [(OtherGetEtag, "one ETag from put, head and get"),
                                           (OtherGetTime, "one LastModified from head and get")])
def test_check_r2_needs_one_etag_and_one_time_however_asked(bucket, named):
    s3 = bucket()
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert named in str(e.value) and s3.objects == {}


def test_a_lock_taken_and_freed_between_the_read_and_the_put_is_taken_on_a_second_try():
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == lt.LOCK and b'"mine"' in Body and not getattr(self, "raced", False):
                self.raced = True
                lt.take_lock(self, "b", lambda: NOW, "quick")          # another run, in and out
                lt.release_lock(self, "b", "quick", lambda: NOW)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3 = S3()
    lt.take_lock(s3, "b", lambda: NOW, "mine")
    assert json.loads(s3.objects[lt.LOCK][0])["token"] == "mine"



# Round 3 (Fable)

def test_a_signal_during_the_lock_put_waits_for_it_and_frees_the_lock(tmp_path):
    import signal
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == lt.LOCK and b'"free"' not in Body: os.kill(os.getpid(), signal.SIGTERM)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = S3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "stopped by signal" in str(e.value) and free(s3) and s3.order == []


def test_a_lock_put_of_unknown_outcome_is_reported(tmp_path, capsys):
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == lt.LOCK and b'"free"' not in Body:
                super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)   # lands, but no reply
                raise OSError("read timeout")
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = S3()
    with pytest.raises(OSError):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    err = capsys.readouterr().err
    assert "lanes/v1/.lock (OSError('read timeout'))" in err and "unlock" in err and not free(s3)


def test_check_r2_needs_a_single_puts_etag_to_be_its_md5():
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
            return {"ETag": '"sha-' + Body.hex() + '"'}
        def head_object(self, Bucket, Key):
            h = super().head_object(Bucket, Key); h["ETag"] = '"sha-' + self.objects[Key][0].hex() + '"'; return h
        def get_object(self, Bucket, Key):
            g = super().get_object(Bucket, Key); g["ETag"] = '"sha-' + self.objects[Key][0].hex() + '"'; return g
    real = FakeS3.put_object
    s3 = S3()
    def by_own_etag(Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=None, IfMatch=None):
        if IfMatch is not None:
            if Key not in s3.objects or '"sha-' + s3.objects[Key][0].hex() + '"' != IfMatch: raise Taken()
            return S3.put_object(s3, Bucket, Key, Body, ContentType, CacheControl)
        return S3.put_object(s3, Bucket, Key, Body, ContentType, CacheControl, IfNoneMatch=IfNoneMatch)
    s3.put_object = by_own_etag
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert "the ETag of a single put is its body's MD5" in str(e.value) and s3.objects == {}


def test_a_rollback_names_a_tile_that_was_there_with_other_bytes(tmp_path, capsys):
    old, mo = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
    s3 = FakeS3()
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW)
    lt.upload(str(new), prune=False, s3=s3, bucket="b", now=NOW)
    X, Y = tile_of(JUNCTION)
    key = f"lanes/v1/{mo['generation']}/14/{X}/{Y}.json"
    s3.objects[key] = (b'{"altered": true}', NOW)
    capsys.readouterr()
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
    said = capsys.readouterr().out
    assert "tiles already there" in said and f"purge these from the Cloudflare cache, even if this run fails:\n  {key}" in said
    assert json.loads(s3.objects[key][0]) != {"altered": True}


def test_prune_refuses_a_clock_far_from_the_buckets(tmp_path):
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    real = s3.head_object
    def dated(Bucket, Key):
        h = real(Bucket, Key)
        h["ResponseMetadata"] = {"HTTPHeaders": {"date": "Fri, 20 Nov 2026 18:00:00 GMT"}}   # two days behind NOW
        return h
    s3.head_object = dated
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "+48.0 hours off the bucket's; prune refused" in str(e.value) and s3.deleted == []
    def close(Bucket, Key):
        h = real(Bucket, Key)
        h["ResponseMetadata"] = {"HTTPHeaders": {"date": "Sun, 22 Nov 2026 18:01:00 GMT"}}
        return h
    s3.head_object = close
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"]


def test_a_dry_run_lists_a_live_build_with_no_tiles_as_retired_now(tmp_path, capsys):
    empty, me = build(tmp_path, [fixture(tmp_path, "empty", '<?xml version="1.0"?><osm version="0.6"></osm>')], "e",
                      now=NOW - datetime.timedelta(hours=1))
    full, _ = build(tmp_path, [fixture(tmp_path)], "f", now=NOW)
    s3 = FakeS3()
    lt.upload(str(empty), prune=False, s3=s3, bucket="b", now=NOW)
    capsys.readouterr()
    lt.upload(str(full), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True)
    assert f"would record {me['generation']} as retired now" in capsys.readouterr().out


def test_a_refused_build_leaves_no_lock_file(tmp_path):
    out = tmp_path / "out"; out.mkdir(); (out / "x").write_text("used")
    with pytest.raises(SystemExit):
        lt.build(str(out), [fixture(tmp_path)], now=NOW)
    assert not (tmp_path / ".out.build-lock").exists()


def test_one_build_lock_however_the_directory_is_reached(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    real = tmp_path / "real"; real.mkdir()
    link = tmp_path / "link"; link.symlink_to(real)
    seen = {}
    orig = lt._build
    def second_by_the_link(out_, stage, *a):
        with pytest.raises(SystemExit) as e:
            lt.build(str(link), [src], now=NOW)
        seen["refusal"] = str(e.value)
        return orig(out_, stage, *a)
    monkeypatch.setattr(lt, "_build", second_by_the_link)
    lt.build(str(real), [src], now=NOW)
    assert "another build is writing into" in seen["refusal"]


def test_a_pbf_named_without_osm_is_named_plainly():
    assert lt.extract_name("d/florida.pbf") == "florida" and lt.extract_name("d/florida-latest.osm.pbf") == "florida"


def test_connect_refuses_an_old_botocore_too(monkeypatch):
    pytest.importorskip("boto3")
    import botocore
    for k in ("R2_ACCOUNT", "R2_KEY_ID", "R2_SECRET", "R2_BUCKET"): monkeypatch.setenv(k, "x")
    monkeypatch.setattr(botocore, "__version__", "1.35.0")
    with pytest.raises(SystemExit) as e:
        lt.connect()
    assert "botocore 1.35.0" in str(e.value)



# Round 4 (Sol)

def test_staging_cleanup_touches_only_the_build_directory_itself(tmp_path):
    """An output path with glob characters: `build*` must not reach build-other's staging copy,
    nor `b[u]ild` reach `build`'s; and a symlink named like a staging dir is not followed."""
    for name, other in (("build*", "build-other"), ("b[u]ild", "build")):
        root = tmp_path / name.strip("*[]")
        root.mkdir()
        active = root / other / ".lanes-staging"
        active.mkdir(parents=True)
        (active / "copy.osm").write_text("theirs")
        target = root / "elsewhere"
        target.mkdir()
        (target / "keep").write_text("x")
        out = root / name
        out.mkdir()
        (out / ".lanes-staging").mkdir()
        lt.build(str(out), [fixture(root)], now=NOW)
        assert (active / "copy.osm").read_text() == "theirs"
        assert not (out / ".lanes-staging").exists()
        linked = root / (name.strip("*[]") + "-linked")
        linked.mkdir()
        (linked / ".lanes-staging").symlink_to(target)               # never followed: refused
        with pytest.raises(SystemExit) as e:
            lt.build(str(linked), [fixture(root)], now=NOW)
        assert "not the build's own staging folder" in str(e.value) and (target / "keep").exists()


class FailsAfterTheFirstTile(FakeS3):
    """The tile puts fail after one lands (a dropped connection part way)."""
    puts = 0
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
        if "/14/" in Key:
            self.puts += 1
            if self.puts > 1: raise OSError("network")
        return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)


@pytest.mark.parametrize("path", ["repair of the live build", "rollback"])
def test_a_purge_notice_is_given_before_a_failed_run_puts_the_tile_right(tmp_path, capsys, monkeypatch, path):
    """Both tiles in the bucket differ; the run fails after putting one right. That one would
    look right to a rerun, so the notice must already have named it, and the rerun does not
    name it again."""
    monkeypatch.setattr(lt, "WINDOW", 1)
    old, mo = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
    s3 = FailsAfterTheFirstTile()
    s3.puts = -10**6
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW)
    if path == "rollback": lt.upload(str(new), prune=False, s3=s3, bucket="b", now=NOW)
    keys = sorted(mo["tiles"].format(x=x, y=y) for x, y in lt.from_runs(mo["populated"]))
    assert len(keys) == 2
    for k in keys: s3.objects[k] = (b'{"altered": true}', NOW)
    s3.puts = 0
    capsys.readouterr()
    with pytest.raises(OSError):
        lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW, rollback=path == "rollback")
    said = capsys.readouterr().out
    assert all(f"  {k}\n" in said for k in keys)
    assert sum(s3.objects[k][0] != b'{"altered": true}' for k in keys) == 1    # one put right, then the failure
    s3.puts = -10**6
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW, rollback=path == "rollback")
    again = capsys.readouterr().out
    assert sum(f"  {k}\n" in again for k in keys) == 1                        # only the one still wrong


def test_a_nested_upload_does_not_reset_the_outer_runs_signal_state(tmp_path):
    """A signal comes while the outer run's manifest put is under way, and during that put a
    second upload in the same process (refused by the lock) starts and ends. The outer run must
    still stop for the signal once its put returns, and keep or release the lock by its own
    state."""
    import signal
    q, mq, n, s3, _ = three_builds(tmp_path)
    inner = []
    class S3(type(s3)):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == "lanes/v1/manifest.json" and not inner:
                os.kill(os.getpid(), signal.SIGTERM)                       # deferred: the put is under way
                with pytest.raises(SystemExit) as e:
                    lt.upload(str(q), prune=False, s3=self, bucket="b", now=NOW, rollback=True)
                inner.append(str(e.value))
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3.__class__ = S3
    with pytest.raises(SystemExit) as e:
        lt.upload(str(n), prune=True, s3=s3, bucket="b", now=NOW)
    assert "another upload holds" in inner[0]
    assert "stopped by signal" in str(e.value) and s3.deleted == []        # stopped before the prune
    assert free(s3) and lt.RUNS == []


def test_a_dry_run_refuses_a_clock_far_from_the_buckets(tmp_path, capsys):
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    real = s3.head_object
    def dated(Bucket, Key):
        h = real(Bucket, Key)
        h["ResponseMetadata"] = {"HTTPHeaders": {"date": "Fri, 20 Nov 2026 18:00:00 GMT"}}
        return h
    s3.head_object = dated
    capsys.readouterr()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True)
    assert "prune refused" in str(e.value) and "would delete" not in capsys.readouterr().out



# Round 4 (Fable)

def test_a_signal_during_a_lock_put_retried_by_the_sdk_still_stops_the_run(tmp_path):
    """The lock put lands, its reply is lost, the retry is refused, and a SIGTERM came meanwhile:
    the run finds the lock its own, then stops before reading or writing anything else."""
    import signal
    class S3(LandsThenRefused):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == lt.LOCK and b'"free"' not in Body: os.kill(os.getpid(), signal.SIGTERM)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = S3()
    s3.key = lt.LOCK
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "stopped by signal" in str(e.value) and s3.order == [] and free(s3)


def test_a_lock_taken_and_freed_twice_over_stops_with_a_plain_message():
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == lt.LOCK and b'"mine"' in Body:
                lt.take_lock(self, "b", lambda: NOW, "quick")          # in and out, before each try
                lt.release_lock(self, "b", "quick", lambda: NOW)
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3 = S3()
    with pytest.raises(SystemExit) as e:
        lt.take_lock(s3, "b", lambda: NOW, "mine")
    assert "taken and freed repeatedly just now" in str(e.value) and free(s3)


def test_a_second_signal_during_a_failed_builds_cleanup_does_not_cut_it_short(tmp_path, monkeypatch):
    import signal
    src = fixture(tmp_path)
    out = tmp_path / "out"
    def fails(*a): raise RuntimeError("scan failed")
    monkeypatch.setattr(lt, "build_tiles", fails)
    real = shutil.rmtree
    def interrupted(path, *a, **kw):
        os.kill(os.getpid(), signal.SIGTERM)                   # a kill while it cleans up
        return real(path, *a, **kw)
    monkeypatch.setattr(lt.shutil, "rmtree", interrupted)
    before = signal.getsignal(signal.SIGTERM)
    with pytest.raises(RuntimeError, match="scan failed"):
        lt.build(str(out), [src], now=NOW)
    assert not out.exists() and signal.getsignal(signal.SIGTERM) == before


def test_prune_checks_the_clock_before_it_writes_anything(tmp_path):
    """A clock two days fast is refused when the lock is taken, before a tile or the manifest."""
    old, _ = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
    s3 = FakeS3()
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW)
    before = but_lock(s3.objects)
    real = s3.head_object
    def dated(Bucket, Key):
        h = real(Bucket, Key)
        h["ResponseMetadata"] = {"HTTPHeaders": {"date": "Fri, 20 Nov 2026 18:00:00 GMT"}}
        return h
    s3.head_object = dated
    with pytest.raises(SystemExit) as e:
        lt.upload(str(new), prune=True, s3=s3, bucket="b", now=NOW)
    assert "prune refused" in str(e.value) and but_lock(s3.objects) == before and free(s3)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(new), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True)
    assert "prune refused" in str(e.value)
    with pytest.raises(SystemExit) as e:                                    # without prune, the build's own stamp
        lt.upload(str(new), prune=False, s3=s3, bucket="b", now=NOW)
    assert "fast clock" in str(e.value)


def test_the_clock_is_checked_from_a_404_and_a_missing_date_is_said(capsys):
    class NoManifest(FakeS3):
        def head_object(self, Bucket, Key):
            e = Missing()
            e.response = {"Error": {"Code": "NoSuchKey"},
                          "ResponseMetadata": {"HTTPHeaders": {"date": "Fri, 20 Nov 2026 18:00:00 GMT"}}}
            raise e
    with pytest.raises(SystemExit) as e:
        lt.check_clock(NoManifest(), "b", NOW)
    assert "+48.0 hours off" in str(e.value)
    class NoDate(FakeS3):
        def head_object(self, Bucket, Key):
            h = super().head_object(Bucket, Key); h.pop("ResponseMetadata"); return h
    lt.check_clock(NoDate({"lanes/v1/manifest.json": (b"{}", NOW)}), "b", NOW)
    assert "sent no Date" in capsys.readouterr().err


def test_a_dangling_symlink_is_refused_as_a_build_directory(tmp_path):
    link = tmp_path / "out"
    link.symlink_to(tmp_path / "gone")
    with pytest.raises(SystemExit) as e:
        lt.build(str(link), [fixture(tmp_path)], now=NOW)
    assert "symlink to nothing" in str(e.value)


def test_check_r2_fails_a_bucket_that_sends_no_last_modified():
    class NoTime(FakeS3):
        def head_object(self, Bucket, Key):
            h = super().head_object(Bucket, Key); h.pop("LastModified"); return h
    s3 = NoTime()
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert "one LastModified from head and get" in str(e.value) and s3.objects == {}


def test_check_r2_says_everything_it_proved(capsys):
    lt.check_r2(FakeS3(), "b")
    said = capsys.readouterr().out
    assert "If-None-Match and If-Match on put" in said and "MD5 ETags" in said and "delete_objects" in said



# Round 4 (Opus)

class Throttled(Exception):
    def __init__(self, wait="2"):
        self.response = {"Error": {"Code": "SlowDown"},
                         "ResponseMetadata": {"HTTPStatusCode": 503, "HTTPHeaders": {"retry-after": wait}}}


def test_a_throttled_batch_of_deletes_is_sent_again_after_the_wait_asked_for(tmp_path, monkeypatch, capsys):
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    waits, real = [], s3.delete_objects
    turns = iter([Throttled("3"), Throttled("200")])
    def slow(Bucket, Delete):
        e = next(turns, None)
        if e: raise e
        return real(Bucket=Bucket, Delete=Delete)
    s3.delete_objects = slow
    monkeypatch.setattr(lt, "pause", waits.append)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert waits == [3.0, 60.0] and s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"] and free(s3)
    assert "asked to slow down" in capsys.readouterr().out


def test_deletes_throttled_six_times_stop_the_run_and_release_the_lock(tmp_path, monkeypatch):
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    def always(Bucket, Delete): raise Throttled()
    s3.delete_objects = always
    monkeypatch.setattr(lt, "pause", lambda s: None)
    with pytest.raises(Throttled):
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert free(s3)                       # turned away every time: nothing can still land


def test_a_503_on_a_prune_delete_keeps_the_lock(tmp_path, capsys):
    class Unavailable(Exception):
        response = {"Error": {"Code": "ServiceUnavailable"}, "ResponseMetadata": {"HTTPStatusCode": 503}}
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    def down(Bucket, Delete): raise Unavailable()
    s3.delete_objects = down
    with pytest.raises(Unavailable):
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert not free(s3) and "is kept" in capsys.readouterr().err


def test_staging_and_directory_cleanup_are_tried_each_on_its_own(tmp_path, monkeypatch, capsys):
    src = fixture(tmp_path)
    out = tmp_path / "out"
    def fails(*a): raise RuntimeError("scan failed")
    monkeypatch.setattr(lt, "build_tiles", fails)
    real = shutil.rmtree
    def stuck_stage(path, *a, **kw):
        if ".lanes-staging" in str(path): raise PermissionError(13, "Permission denied", str(path))
        return real(path, *a, **kw)
    monkeypatch.setattr(lt.shutil, "rmtree", stuck_stage)
    with pytest.raises(RuntimeError):
        lt.build(str(out), [src], now=NOW)
    assert ".lanes-staging" in capsys.readouterr().err
    assert not (out / "coverage-orlando.json").exists()         # the rest was still cleaned up


def test_check_r2_needs_a_date_on_replies():
    class NoDate(FakeS3):
        def head_object(self, Bucket, Key):
            h = super().head_object(Bucket, Key); h.pop("ResponseMetadata", None); return h
    s3 = NoDate()
    with pytest.raises(SystemExit) as e:
        lt.check_r2(s3, "b")
    assert "a Date header on replies" in str(e.value) and s3.objects == {}


def test_a_dry_run_says_which_retirement_times_move_up_to_the_floor(tmp_path, capsys):
    """A manifest put back by hand: times in it are not trusted before it was put, and the dry run
    says which move up, as the real run would record them."""
    q, mq, n, s3, q_manifest = three_builds(tmp_path)
    hand = live_manifest("g20261117T180000Z", "2026-11-17T18:00:00Z",
                         retired=[{"generation": mq["generation"], "retired": "2026-11-10T00:00:00Z"}])
    s3.objects["lanes/v1/manifest.json"] = (hand, NOW - datetime.timedelta(hours=2))   # put back by hand
    capsys.readouterr()
    lt.upload(str(n), prune=True, s3=s3, bucket="b", now=NOW, dry_run=True)
    said = capsys.readouterr().out
    assert (f"would move {mq['generation']}'s retirement from 2026-11-10T00:00:00Z up to 2026-11-22T16:00:00Z"
            in said)



# Round 5 (Sol): single-attempt switch and lock, prune on the bucket's clock, retried deletes recheck, no huge sets

def test_the_lock_put_and_the_manifest_switch_go_through_the_single_attempt_client(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    once_keys = []
    class Once:
        def put_object(self, **kw):
            once_keys.append(kw["Key"])
            return s3.put_object(**kw)
        def __getattr__(self, name): return getattr(s3, name)
    s3.lanes_single_attempt = Once()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert once_keys == [lt.LOCK, "lanes/v1/manifest.json"]       # the free put of the release may retry


def test_a_local_clock_that_jumps_between_switch_and_prune_takes_nothing_just_retired(tmp_path):
    """The run starts with the right time; by the prune, this machine's clock reads three days
    on, the bucket's has not moved. The build just replaced stays."""
    old, mo = build(tmp_path, [fixture(tmp_path)], "old", now=NOW - datetime.timedelta(hours=1))
    new, _ = build(tmp_path, [fixture(tmp_path)], "new", now=NOW)
    s3 = FakeS3()
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW)
    reads = iter([NOW] * 3)
    clock = lambda: next(reads, NOW + datetime.timedelta(days=3))
    lt.upload(str(new), prune=True, s3=s3, bucket="b", clock=clock)
    assert mo["generation"] in s3.generations() and s3.deleted == []


def test_prune_deletes_nothing_when_the_bucket_sends_no_date(capsys):
    class NoDate(FakeS3):
        def head_object(self, Bucket, Key):
            h = super().head_object(Bucket, Key); h.pop("ResponseMetadata"); return h
    s3 = NoDate({"lanes/v1/manifest.json": (b"{}", NOW), "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52))})
    live = {"generation": "g20261101T000000Z", "retired": [{"generation": "g20261001T000000Z", "retired": "2026-10-02T00:00:00Z"}]}
    lt.prune_generations(live, s3, "b")
    assert s3.deleted == [] and "prune skipped: the bucket sent no Date" in capsys.readouterr().out


def test_a_throttled_delete_checks_the_live_manifest_again_before_it_is_resent(tmp_path, monkeypatch):
    """While prune waits out a SlowDown, the manifest is put back by hand: the resend never goes."""
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    real = s3.delete_objects
    turned = []
    def slow(Bucket, Delete):
        if not turned:
            turned.append(1)
            raise Throttled("2")
        return real(Bucket=Bucket, Delete=Delete)
    s3.delete_objects = slow
    def meanwhile(seconds):
        s3.objects["lanes/v1/manifest.json"] = (live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z"), NOW)
    monkeypatch.setattr(lt, "pause", meanwhile)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "changed during this run" in str(e.value) and s3.deleted == []


def test_a_build_manifest_naming_every_tile_is_refused_without_listing_them(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    every = {str(y): [[0, lt.N - 1]] for y in range(lt.N)}
    (out / "lanes/v1/manifest.json").write_text(json.dumps({**m, "populated": every, "tile_count": lt.N * lt.N}))
    real = lt.from_runs
    def never(runs):
        if len(runs) > 1000: raise AssertionError("listed every tile")
        return real(runs)
    import unittest.mock
    with unittest.mock.patch.object(lt, "from_runs", never):
        with pytest.raises(SystemExit) as e:
            lt.upload(str(out), prune=False, s3=FakeS3(), bucket="b", now=NOW)
    assert "does not match its manifest" in str(e.value)



# Round 5 (Opus, Fable)

def test_a_run_that_never_reached_the_lock_put_says_nothing_about_a_lock(tmp_path, capsys):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    class Down(FakeS3):
        def get_object(self, Bucket, Key): raise ConnectionError("no route to host")
    s3 = Down({lt.LOCK: (held_lock("another run"), NOW)})
    with pytest.raises(ConnectionError):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    err = capsys.readouterr().err
    assert "release" not in err and "unlock" not in err


def test_a_connection_that_never_opened_is_a_definite_outcome():
    for name in ("EndpointConnectionError", "ParamValidationError"):
        assert lt.answered(type(name, (Exception,), {})())
    assert not lt.answered(type("ReadTimeoutError", (Exception,), {})())


def test_signal_handlers_are_put_back_even_when_the_run_stops_at_once(tmp_path):
    import signal
    out, _ = build(tmp_path, [fixture(tmp_path)])
    before = signal.getsignal(signal.SIGTERM)
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=FakeS3({lt.LOCK: (held_lock(), NOW)}), bucket="b", now=NOW)
    assert signal.getsignal(signal.SIGTERM) == before


def test_the_clock_is_read_after_the_buckets_reply():
    s3 = FakeS3({"lanes/v1/manifest.json": (b"{}", NOW)})
    real = s3.head_object
    order = []
    def head(Bucket, Key):
        order.append("reply"); return real(Bucket, Key)
    s3.head_object = head
    lt.check_clock(s3, "b", lambda: order.append("clock") or NOW)
    assert order == ["reply", "clock"]


def test_a_stop_while_the_handlers_go_in_still_puts_back_the_ones_already_in(tmp_path, monkeypatch):
    """A signal can come between installing one handler and the next: the ones already in are
    put back, because they go in inside the try that restores them."""
    import signal
    out, _ = build(tmp_path, [fixture(tmp_path)])
    real = signal.signal
    before = signal.getsignal(signal.SIGTERM)
    installed = []
    def interrupted(n, h):
        if callable(h) and h not in (signal.SIG_IGN, signal.SIG_DFL) and getattr(h, "__name__", "") == "stop":
            installed.append(n)
            if len(installed) == 2: raise SystemExit("stopped while the handlers go in")
        return real(n, h)
    monkeypatch.setattr(signal, "signal", interrupted)
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=FakeS3(), bucket="b", now=NOW)
    monkeypatch.undo()
    assert signal.getsignal(signal.SIGTERM) == before



# Round 6 (Sol)

def test_an_input_inside_the_build_directory_is_refused_before_anything_is_cleared(tmp_path):
    out = tmp_path / "out"
    inputs = out / ".staging-inputs"; inputs.mkdir(parents=True)
    src = fixture(inputs)
    with pytest.raises(SystemExit) as e:
        lt.build(str(out), [src], now=NOW)
    assert "inside the build directory" in str(e.value)
    assert os.path.exists(src) and (inputs / "orlando.poly").exists()


def test_a_failed_build_leaves_files_another_process_put_there(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    out = tmp_path / "out"; out.mkdir()
    def fails(*a):
        (out / "notes.txt").write_text("someone else's")         # put there while the build ran
        raise RuntimeError("scan failed")
    monkeypatch.setattr(lt, "build_tiles", fails)
    with pytest.raises(RuntimeError):
        lt.build(str(out), [src], now=NOW)
    assert sorted(os.listdir(out)) == ["notes.txt"]


def test_a_signal_during_a_throttled_switch_stops_before_the_resend(tmp_path, monkeypatch):
    """Ctrl-C while the manifest put is turned away: nothing landed, so the run stops there
    instead of resending and making the build live after it was asked to stop."""
    import signal
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    real = s3.put_object
    def slow(Bucket, Key, Body, ContentType, CacheControl, **kw):
        if Key == "lanes/v1/manifest.json":
            os.kill(os.getpid(), signal.SIGINT)
            raise Throttled("1")
        return real(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3.put_object = slow
    monkeypatch.setattr(lt, "pause", lambda s: pytest.fail("resent after a signal"))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "stopped by signal" in str(e.value) and "lanes/v1/manifest.json" not in s3.objects and free(s3)



# Round 6 (Opus)

def test_the_machine_id_is_random_kept_and_not_the_host_name():
    import socket
    first = lt.host_id()
    assert re.fullmatch(r"[0-9a-f]{12}", first) and lt.host_id() == first
    assert socket.gethostname() not in first and open(lt.HOST_ID_FILE).read().strip() == first


def test_a_build_stamped_after_the_buckets_time_is_refused(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)], now=NOW + datetime.timedelta(days=30))
    s3 = FakeS3()                                            # the bucket says NOW
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW + datetime.timedelta(days=30))
    assert "fast clock" in str(e.value) and "720.0 hours" in str(e.value) and s3.order == [] and free(s3)


def test_a_connect_timeout_is_a_definite_outcome():
    assert lt.answered(type("ConnectTimeoutError", (Exception,), {})())


def test_a_stray_file_where_a_column_belongs_is_not_listed(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    (out / f"lanes/v1/{m['generation']}/14/stray.json").write_text("{}")
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=FakeS3(), bucket="b", now=NOW)
    assert "1 files on disk it does not list" in str(e.value)



# Round 6 (Fable)

def test_a_manifest_from_a_newer_version_is_left_alone_not_called_broken(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    newer = json.dumps({**json.loads(live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z")), "format": 3}).encode()
    s3 = FakeS3({"lanes/v1/manifest.json": (newer, days_ago(1))})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "newer version of this tool" in str(e.value) and "Delete" not in str(e.value)
    assert s3.objects["lanes/v1/manifest.json"][0] == newer


def test_a_fresh_single_attempt_client_is_made_before_the_switch_and_before_prune(tmp_path):
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    made = []
    def make():
        made.append(1)
        return s3
    s3.lanes_new_single_attempt = make
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert len(made) == 1                      # already live: no switch; one batch of deletes
    old, _ = build(tmp_path, [fixture(tmp_path)], "older", now=days_ago(10))
    made.clear()
    lt.upload(str(old), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
    assert len(made) == 1                      # the switch


def test_a_5xx_with_any_code_is_an_unknown_outcome():
    bad_gateway = type("E", (Exception,), {"response": {"Error": {"Code": "BadGateway"},
                                                        "ResponseMetadata": {"HTTPStatusCode": 502}}})()
    assert not lt.answered(bad_gateway)


def test_a_hand_restored_manifest_is_put_again_without_prune(tmp_path, capsys):
    """Repair without --prune still re-puts a manifest put back by hand (its floor), so the
    record matches and the next run trusts it."""
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    s3.objects["lanes/v1/manifest.json"] = (s3.objects["lanes/v1/manifest.json"][0], NOW + datetime.timedelta(minutes=5))
    s3.clock = NOW + datetime.timedelta(minutes=10)
    s3.order = []
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=s3.clock)
    assert s3.order == ["lanes/v1/manifest.json"]
    capsys.readouterr()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=s3.clock)
    assert "not the one upload last put" not in capsys.readouterr().out


def test_a_clock_behind_the_bucket_is_refused_too():
    s3 = FakeS3({"lanes/v1/manifest.json": (b"{}", NOW)})
    with pytest.raises(SystemExit) as e:
        lt.check_clock(s3, "b", NOW - datetime.timedelta(hours=3))
    assert "-3.0 hours off" in str(e.value)


def test_a_refused_release_does_not_take_someone_elses_free_body_for_its_own(capsys):
    class S3(FakeS3):
        def put_object(self, Bucket, Key, Body, ContentType, CacheControl, **kw):
            if Key == lt.LOCK and b'"free"' in Body and b'"mine"' in Body:
                self.objects[Key] = (json.dumps({"free": True, "by": "unlock-other", "at": "x", "nonce": "n"}).encode(), NOW)
                raise Taken()
            return super().put_object(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3 = S3({lt.LOCK: (held_lock("mine"), NOW)})
    _, etag, _ = lt.read_lock(s3, "b")
    assert lt.free_lock(s3, "b", etag, "mine", lambda: NOW) is False


def test_check_r2_puts_once_through_the_single_attempt_client():
    s3 = FakeS3()
    used = []
    class Once:
        def put_object(self, **kw):
            used.append(kw.get("IfMatch")); return s3.put_object(**kw)
        def __getattr__(self, name): return getattr(s3, name)
    s3.lanes_single_attempt = Once()
    lt.check_r2(s3, "b")
    assert len(used) == 1 and used[0]


def test_a_signal_as_the_run_ends_cannot_skip_the_release(tmp_path, monkeypatch):
    """A signal landing at the very start of the cleanup, before the handlers are set to ignore:
    it only marks the run as stopping, and the lock is still released."""
    import signal
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    real = signal.signal
    fired = []
    def ignoring(n, h):
        if h is signal.SIG_IGN and not fired:
            fired.append(1)
            current = signal.getsignal(n)
            if callable(current): current(n, None)         # the signal arrives right now
        return real(n, h)
    monkeypatch.setattr(signal, "signal", ignoring)
    try: lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    except SystemExit: pass
    monkeypatch.undo()
    assert fired and free(s3)



# Round 7 (Sol)

def test_a_failed_build_in_a_directory_it_made_leaves_files_put_there_meanwhile(tmp_path, monkeypatch):
    src = fixture(tmp_path)
    out = tmp_path / "out"                                  # does not exist: the build makes it
    def fails(*a):
        (out / "notes.txt").write_text("someone else's")
        raise RuntimeError("scan failed")
    monkeypatch.setattr(lt, "build_tiles", fails)
    with pytest.raises(RuntimeError):
        lt.build(str(out), [src], now=NOW)
    assert sorted(os.listdir(out)) == ["notes.txt"]


def test_a_build_whose_generation_is_not_its_built_time_is_refused(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    (out / "lanes/v1/manifest.json").write_text(json.dumps({**m, "built": "2026-11-01T00:00:00Z"}))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=FakeS3(), bucket="b", now=NOW)
    assert "is not its built time" in str(e.value)


def test_a_dry_run_refuses_a_future_build_as_the_real_run_does(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)], now=NOW + datetime.timedelta(days=5))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=FakeS3(), bucket="b", now=NOW, dry_run=True)
    assert "fast clock" in str(e.value)


def test_a_boundary_with_a_ring_after_its_final_end_is_refused(tmp_path):
    poly = POLY.rstrip() + "\n2\n  -81.40 28.50\n  -81.39 28.50\n  -81.39 28.51\nEND\nEND\n"
    (tmp_path / "x.poly").write_text(POLY.rstrip() + "\n!hole\n  -81.40 28.50\n  -81.39 28.50\n  -81.39 28.51\nEND\n")
    with pytest.raises(SystemExit) as e:
        lt.read_poly(str(tmp_path / "x.poly"))
    assert "text after its final END" in str(e.value)


def test_two_first_runs_agree_on_the_machine_id():
    import unittest.mock
    assert lt.HOST_ID_FILE != os.path.expanduser("~/.kova-import/lanes-host-id")   # the fixture's own file
    real_link = os.link
    def racing(src, dst):
        with open(dst, "w") as f: f.write("aaaaaaaaaaaa\n")      # the other first run won
        return real_link(src, dst)
    with unittest.mock.patch.object(lt.os, "link", racing):    # scoped: the fixture's patch stays
        assert lt.host_id() == "aaaaaaaaaaaa"
    assert lt.host_id() == "aaaaaaaaaaaa"


# Round 7 (Opus, Fable)

def test_a_signal_during_the_throttle_wait_of_the_switch_stops_before_the_resend(tmp_path, monkeypatch):
    import signal
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    real = s3.put_object
    sent = []
    def slow(Bucket, Key, Body, ContentType, CacheControl, **kw):
        if Key == "lanes/v1/manifest.json":
            sent.append(1)
            raise Throttled("30")
        return real(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3.put_object = slow
    monkeypatch.setattr(lt, "pause", lambda s: os.kill(os.getpid(), signal.SIGINT))   # Ctrl-C mid-wait
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "stopped by signal" in str(e.value) and sent == [1] and free(s3)


def test_a_per_key_5xx_on_a_prune_delete_keeps_the_lock(tmp_path, capsys):
    s3 = FakeS3()
    out = prune_ready(tmp_path, s3)
    real = s3.delete_objects
    def partly(Bucket, Delete):
        return {"Errors": [{"Key": Delete["Objects"][0]["Key"], "Code": "InternalError"}]}
    s3.delete_objects = partly
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "deletes failed" in str(e.value) and not free(s3)
    assert "failed on its side" in capsys.readouterr().err


def test_showing_the_lock_creates_no_machine_id_and_a_damaged_one_stops(capsys):
    s3 = FakeS3({lt.LOCK: (held_lock(), NOW)})
    with pytest.raises(SystemExit):
        lt.unlock(s3, "b", confirm=lambda q: "no", now=NOW)
    assert not os.path.exists(lt.HOST_ID_FILE)
    with open(lt.HOST_ID_FILE, "w") as f: f.write("not an id\n")
    with pytest.raises(SystemExit) as e:
        lt.host_id()
    assert "is damaged" in str(e.value) and open(lt.HOST_ID_FILE).read() == "not an id\n"


@pytest.mark.parametrize("pid", [True, 0, -1, "123"])
def test_unlock_ignores_a_pid_that_is_not_a_process(pid):
    s3 = FakeS3({lt.LOCK: (held_lock(host=lt.host_id(), pid=pid), NOW)})
    lt.unlock(s3, "b", confirm=lambda q: "unlock", now=NOW)
    assert free(s3)


def test_a_build_refused_for_its_inputs_leaves_nothing_behind(tmp_path):
    src = tmp_path / "solo-latest.osm"; src.write_text(OSM)          # no solo.poly beside it
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "new" / "out"), [str(src)], now=NOW)
    assert "no boundary file" in str(e.value) and not (tmp_path / "new").exists()


@pytest.mark.parametrize("point", ["nan nan", "inf 28.5", "-81.4 95", "200 28.5"])
def test_a_boundary_point_that_is_not_a_place_is_refused(tmp_path, point):
    (tmp_path / "x.poly").write_text(f"x\n1\n  -81.5 28.4\n  {point}\n  -81.3 28.6\nEND\nEND\n")
    with pytest.raises(SystemExit) as e:
        lt.read_poly(str(tmp_path / "x.poly"))
    assert "not a coordinate pair" in str(e.value)


def test_a_bucket_error_reaches_the_operator_as_one_line(monkeypatch):
    E = type("ClientError", (Exception,), {"__module__": "botocore.exceptions"})
    def denied(*a, **kw): raise E("An error occurred (AccessDenied) when calling the GetObject operation")
    monkeypatch.setattr(lt, "unlock", denied)
    with pytest.raises(SystemExit) as e:
        lt.main(["lanes_tile.py", "unlock"])
    assert str(e.value).startswith("the bucket call failed: An error occurred (AccessDenied)")
    monkeypatch.setattr(lt, "unlock", lambda force: (_ for _ in ()).throw(KeyError("ours")))
    with pytest.raises(KeyError):                                 # anything else is a bug: shown in full
        lt.main(["lanes_tile.py", "unlock"])


def test_a_second_signal_while_tile_puts_wind_down_is_ignored(tmp_path, monkeypatch):
    """The first signal stops the tile puts; a second one while the pool waits for the puts in
    flight is ignored, so the lock is released only once they are all done."""
    import signal, threading, time
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    real = s3.put_object
    events, first = [], threading.Event()
    def slow_tiles(Bucket, Key, Body, ContentType, CacheControl, **kw):
        if "/14/" in Key:
            if not first.is_set():
                first.set(); os.kill(os.getpid(), signal.SIGTERM)    # the first signal
            time.sleep(0.3)
            r = real(Bucket, Key, Body, ContentType, CacheControl, **kw)
            events.append("tile done"); return r
        if Key == lt.LOCK and b'"free"' in Body: events.append("lock freed")
        return real(Bucket, Key, Body, ContentType, CacheControl, **kw)
    s3.put_object = slow_tiles
    import concurrent.futures
    orig = concurrent.futures.wait
    def wait(fs, *a, **kw):
        os.kill(os.getpid(), signal.SIGTERM)                       # a second one, while it waits for them
        return orig(fs, *a, **kw)
    monkeypatch.setattr(concurrent.futures, "wait", wait)
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    time.sleep(1.0)                                                # any put still in flight finishes now
    assert "lock freed" in events and events[-1] == "lock freed"   # none finished after the release
