"""Tests for lanes_tile.py.  python -m pytest supabase/imports/test_lanes_tile.py (needs osmium, pytest)."""
import datetime, hashlib, json, math, os, random, re, sys, time

import pytest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lanes_tile as lt  # noqa: E402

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


def fixture(tmp_path, name="orlando", osm=OSM, md5=True):
    src = tmp_path / f"{name}-latest.osm"
    src.write_text(osm)
    (tmp_path / f"{name}.poly").write_text(POLY)
    if md5: write_md5(src)
    return str(src)


def write_md5(src):
    """Geofabrik's format: "<md5>  <file name>"."""
    src = __import__("pathlib").Path(src)
    (src.parent / (src.name + ".md5")).write_text(f"{hashlib.md5(src.read_bytes()).hexdigest()}  {src.name}\n")


NOW = datetime.datetime(2026, 11, 22, 18, 0, tzinfo=datetime.timezone.utc)
STAMPED = "2026-11-21T21:20:51Z"
# XML fixtures carry no replication timestamp; each is given one here, by file name, unless a
# test sets it (None for "undated").
STAMPS = {}
# Nor a header box, unless the XML has <bounds>; a wide one stands in, unless a test sets it.
BOXES = {}
WIDE = (-90.0, 20.0, -70.0, 45.0)


@pytest.fixture(autouse=True)
def stamped_extracts(monkeypatch):
    real = lt.header_info
    def fake(path):
        stamp, box = real(path)
        name = os.path.basename(path)
        return STAMPS.get(name, stamp or STAMPED), BOXES.get(name, box or WIDE)
    monkeypatch.setattr(lt, "header_info", fake)
    STAMPS.clear(); BOXES.clear()
    yield
    STAMPS.clear(); BOXES.clear()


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
    assert lt.scan(fixture(tmp_path))[3] == []
    ways, junctions, roads, skipped = lt.scan(fixture(tmp_path, "skip", SKIP))
    assert sorted(w[0] for w in ways) == [1, 2, 4, 6, 10]
    assert skipped == [[(-81.3, 28.65)]]                    # way 8: node 99 missing, node 13 known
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
    ({"highway": "primary", "turn:lanes:forward": "left", "turn:lanes": "through"}, True, False),  # no fallback
    ({"highway": "primary", "turn:lanes": "left"}, True, True),                 # two-way plain value: both ways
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
    assert m["format"] == 2 and re.fullmatch(r"g20261122T180000Z-[0-9a-f]{6}", m["generation"])
    assert m["built"] == "2026-11-22T18:00:00Z" and m["fresh_until"] == "2027-01-05T21:20:51Z"
    assert m["tiles"] == f"lanes/v1/{m['generation']}/14/{{x}}/{{y}}.json"
    assert len(m["content_sha256"]) == 64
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
    write_md5(b_dir / "b-latest.osm")
    (b_dir / "b.poly").write_text(poly_text([(-81.10, 28.40), (-80.80, 28.40), (-80.80, 28.70), (-81.10, 28.70)]))
    out, m = build(tmp_path, [a, str(b_dir / "b-latest.osm")])
    X, Y = tile_of(JUNCTION)
    ids = [w["id"] for w in read_tile(out, m, X, Y)["w"]]
    assert ids.count(1) == 1 and 20 in ids
    assert [s["name"] for s in m["sources"]] == ["a", "b"]
    assert is_in(m["covered"], X, Y) and is_in(m["covered"], *tile_of((-80.95, 28.55)))
    assert not is_in(m["covered"], *tile_of((-81.15, 28.55)))  # the gap between the two


def test_an_extract_with_no_lane_ways_builds_and_uploads_but_covers_nothing(tmp_path, capsys):
    """No tagged way at all is what a damaged or cropped extract looks like: it is not trusted to
    say "no lanes" anywhere."""
    out, m = build(tmp_path, [fixture(tmp_path, "empty", '<?xml version="1.0"?><osm version="0.6"></osm>')])
    assert m["tile_count"] == 0 and m["populated"] == {} and m["covered"] == {}
    assert "no tagged ways; none of its tiles is covered" in capsys.readouterr().out
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert s3.order == ["lanes/v1/manifest.json"]


# Uploading

class Missing(Exception):
    response = {"Error": {"Code": "NoSuchKey"}}


class Conflict(Exception):
    response = {"Error": {"Code": "PreconditionFailed"}}


class Body:
    def __init__(self, data): self.data = data
    def read(self): return self.data


def http_date(t):
    return t.strftime("%a, %d %b %Y %H:%M:%S GMT")


class FakeS3:
    """An R2 stand-in. Its responses carry the bucket's time as a Date header: `get_date` for
    reads, `put_date` for writes (NOW unless set; None for no header)."""
    def __init__(self, existing=None, fail_put=None, fail_delete=(), get_date=NOW, put_date=NOW):
        # key -> (body, last modified)
        self.objects = dict(existing or {}); self.order = []; self.deleted = []; self.headers = {}
        self.fail_put, self.fail_delete = fail_put, set(fail_delete); self.conditions = {}
        self.get_date, self.put_date = get_date, put_date
    def dated(self, r, when):
        if when: r["ResponseMetadata"] = {"HTTPHeaders": {"date": http_date(when)}}
        return r
    def etag(self, Key):
        return '"' + hashlib.md5(self.objects[Key][0]).hexdigest() + '"'
    def get_object(self, Bucket, Key):
        if Key not in self.objects: raise Missing()
        return self.dated({"Body": Body(self.objects[Key][0]), "ETag": self.etag(Key)}, self.get_date)
    def put_object(self, Bucket, Key, Body, ContentType, CacheControl, IfMatch=None, IfNoneMatch=None):
        if Key == self.fail_put: raise OSError("network")
        if (IfNoneMatch == "*" and Key in self.objects) or (IfMatch and (Key not in self.objects or self.etag(Key) != IfMatch)):
            raise Conflict()
        self.conditions[Key] = (IfMatch, IfNoneMatch)
        self.objects[Key] = (Body, NOW); self.order.append(Key); self.headers[Key] = (ContentType, CacheControl)
        return self.dated({"ETag": self.etag(Key)}, self.put_date)
    def list_objects_v2(self, Bucket, Prefix, ContinuationToken=None):
        keys = sorted(k for k in self.objects if k.startswith(Prefix))
        start = int(ContinuationToken or 0)
        page, more = keys[start:start + 2], start + 2 < len(keys)
        return {"Contents": [{"Key": k, "LastModified": self.objects[k][1]} for k in page], "IsTruncated": more,
                **({"NextContinuationToken": str(start + 2)} if more else {})}
    def delete_objects(self, Bucket, Delete):
        errors = []
        for o in Delete["Objects"]:
            if o["Key"] in self.fail_delete: errors.append({"Key": o["Key"], "Code": "AccessDenied"}); continue
            self.deleted.append(o["Key"]); self.objects.pop(o["Key"])
        return {"Errors": errors} if errors else {}


def days_ago(n): return NOW - datetime.timedelta(days=n)


def test_upload_sends_the_generation_then_the_manifest(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b")
    tiles = sorted(m["tiles"].format(x=x, y=y) for x, y in lt.from_runs(m["populated"]))
    assert sorted(s3.order[:-1]) == tiles and s3.order[-1] == "lanes/v1/manifest.json"
    assert all(s3.headers[k] == ("application/json", "public, max-age=31536000, immutable") for k in tiles)
    assert s3.headers["lanes/v1/manifest.json"] == ("application/json", "public, max-age=3600")


def test_upload_refuses_a_directory_that_does_not_match_its_manifest(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    (out / m["tiles"].format(x=X, y=Y)).unlink()
    s3 = FakeS3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert "1 tiles missing" in str(e.value) and s3.order == []


def test_upload_ignores_finder_files(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    root = out / f"lanes/v1/{m['generation']}/14"
    (root / ".DS_Store").write_text("x")
    (next(p for p in root.iterdir() if p.is_dir()) / ".DS_Store").write_text("x")
    (root / "copy").mkdir(); (root / "copy" / "1.json").write_text("{}")   # a stray folder is not a column
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b")
    assert s3.order[-1] == "lanes/v1/manifest.json"


def test_a_failed_tile_upload_never_makes_the_build_live(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    s3 = FakeS3(fail_put=m["tiles"].format(x=X, y=Y))
    with pytest.raises(OSError):
        lt.upload(str(out), prune=True, s3=s3, bucket="b")
    assert "lanes/v1/manifest.json" not in s3.order and s3.deleted == []


def old_bucket(live_generation="g20261101T000000Z"):
    manifest = json.dumps({"format": 2, "generation": live_generation, "sources": [{"name": "orlando"}, {"name": "new-york"}],
                           "retired": [{"generation": "g20261001T000000Z", "retired": "2026-11-01T00:00:00Z", "clock": "bucket"}]}).encode()
    return {
        "lanes/v1/manifest.json": (manifest, days_ago(21)),
        "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52)),   # retired long ago
        "lanes/v1/g20261101T000000Z/14/1/1.json": (b"x", days_ago(21)),   # live until this upload
        "lanes/v1/g20261121T000000Z/14/1/1.json": (b"x", days_ago(1)),    # someone's build a day ago, never live
        "trees/v1/14/1/1.json": (b"x", days_ago(90)),                     # another layer
    }


def test_prune_removes_only_generations_no_reader_can_hold(tmp_path, capsys):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3(old_bucket())
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == []
    assert "drops ['new-york']" in capsys.readouterr().out
    s3 = FakeS3(old_bucket())
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"]
    assert "lanes/v1/g20261101T000000Z/14/1/1.json" in s3.objects   # the one just replaced
    assert "lanes/v1/g20261121T000000Z/14/1/1.json" in s3.objects   # under two days old
    assert "trees/v1/14/1/1.json" in s3.objects


def test_prune_reports_failed_deletes(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3(old_bucket(), fail_delete=["lanes/v1/g20261001T000000Z/14/1/1.json"])
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "1 deletes failed" in str(e.value)


def live_manifest(generation, built, retired=(), sources=("orlando",)):
    return json.dumps({"format": 2, "generation": generation, "built": built, "sources": [{"name": n} for n in sources],
                       "retired": [{"generation": g, "retired": t, "clock": "bucket"} for g, t in retired]}).encode()


def test_upload_records_when_the_replaced_generation_stopped_being_live(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z",
                                                          [("g20261001T000000Z", "2026-11-01T00:00:00Z")]), days_ago(21))})
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    sent = json.loads(s3.objects["lanes/v1/manifest.json"][0])
    assert sent["generation"] == m["generation"]
    assert sent["retired"] == [{"generation": "g20261001T000000Z", "retired": "2026-11-01T00:00:00Z", "clock": "bucket"},
                               {"generation": "g20261101T000000Z", "retired": "2026-11-22T18:00:00Z", "clock": "bucket"}]


def test_prune_goes_by_when_a_generation_was_retired_not_when_it_was_uploaded(tmp_path):
    """A generation uploaded weeks ago but live until yesterday may still be in a reader's cache."""
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({
        "lanes/v1/manifest.json": (live_manifest("g20261120T000000Z", "2026-11-20T00:00:00Z", [
            ("g20261001T000000Z", (NOW - datetime.timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")),
            ("g20260901T000000Z", (NOW - datetime.timedelta(days=3)).strftime("%Y-%m-%dT%H:%M:%SZ"))]), days_ago(2)),
        "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52)),   # retired a day ago: kept
        "lanes/v1/g20260901T000000Z/14/1/1.json": (b"x", days_ago(80)),   # retired three days ago: goes
        "lanes/v1/g20261120T000000Z/14/1/1.json": (b"x", days_ago(2)),    # replaced by this upload: kept
    })
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == ["lanes/v1/g20260901T000000Z/14/1/1.json"]


def test_an_older_build_does_not_replace_a_newer_live_one_without_rollback(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    newer = {"lanes/v1/manifest.json": (live_manifest("g20261130T000000Z", "2026-11-30T00:00:00Z"), NOW)}
    s3 = FakeS3(dict(newer))
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "--rollback" in str(e.value) and s3.order == []
    s3 = FakeS3(dict(newer))
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]


def test_uploading_the_live_build_again_sends_nothing(tmp_path, capsys):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    sent = len(s3.order)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert len(s3.order) == sent and "already live" in capsys.readouterr().out


def test_a_live_object_that_is_not_a_manifest_stops_the_upload(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    for body in (b"<html>", b'{"hello": 1}'):
        s3 = FakeS3({"lanes/v1/manifest.json": (body, NOW)})
        with pytest.raises(SystemExit):
            lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
        assert s3.order == []


# Boundaries with holes

SQUARE = [(-81.50, 28.40), (-81.20, 28.40), (-81.20, 28.70), (-81.50, 28.70)]


def test_a_hole_outside_the_outer_ring_is_not_covered(tmp_path):
    """Even-odd would read a hole lying outside every outer ring as inside."""
    stray = [(-81.10, 28.50), (-81.00, 28.50), (-81.00, 28.60), (-81.10, 28.60)]
    covered = covered_of(tmp_path, SQUARE, [stray])
    assert not is_in(covered, *tile_of((-81.05, 28.55)))
    assert is_in(covered, *tile_of((-81.35, 28.55)))


def test_overlapping_holes_stay_holes(tmp_path):
    """Even-odd would read where two holes overlap as inside again."""
    a = [(-81.42, 28.48), (-81.32, 28.48), (-81.32, 28.62), (-81.42, 28.62)]
    b = [(-81.38, 28.48), (-81.28, 28.48), (-81.28, 28.62), (-81.38, 28.62)]
    covered = covered_of(tmp_path, SQUARE, [a, b])
    assert not is_in(covered, *tile_of((-81.35, 28.55)))      # in both holes
    assert not is_in(covered, *tile_of((-81.40, 28.55)))      # in one
    assert is_in(covered, *tile_of((-81.46, 28.45)))


def test_a_boundary_with_no_outer_ring_is_refused(tmp_path):
    (tmp_path / "x.poly").write_text("x\n!h\n  -81.5 28.4\n  -81.2 28.4\n  -81.2 28.7\nEND\nEND\n")
    with pytest.raises(SystemExit):
        lt.read_poly(str(tmp_path / "x.poly"))


# Reading extracts: what goes in

PAIR = """<?xml version='1.0' encoding='UTF-8'?>
<osm version="0.6">
 <node id="1" lat="28.5380" lon="-81.3790"/>
 <node id="2" lat="28.5400" lon="-81.3790"/>
 <node id="3" lat="28.5410" lon="-81.3790"/>
 <way id="1"><nd ref="1"/><nd ref="2"/><tag k="highway" v="primary"/><tag k="turn:lanes" v="TAGS"/></way>
 <way id="2"><nd ref="2"/><nd ref="3"/><tag k="turn:lanes:both_ways" v="left"/></way>
 <way id="3"><nd ref="3"/><tag k="highway" v="primary"/><tag k="turn:lanes" v="left"/></way>
</osm>
"""


def test_a_way_in_two_extracts_is_written_from_the_later_one(tmp_path):
    a = fixture(tmp_path, "a", PAIR.replace("TAGS", "left|through"))
    b = fixture(tmp_path, "b", PAIR.replace("TAGS", "left|left|through"))
    out, m = build(tmp_path, [a, b])
    X, Y = tile_of(JUNCTION)
    ways = {w["id"]: w for w in read_tile(out, m, X, Y)["w"]}
    assert ways[1]["t"]["turn:lanes"] == "left|left|through"


def test_scan_reads_a_both_ways_only_way_without_highway_and_drops_one_node_ways(tmp_path):
    ways, *_ = lt.scan(fixture(tmp_path, "p", PAIR.replace("TAGS", "left")))
    by_id = {w[0]: w for w in ways}
    assert by_id[2][1] == {"turn:lanes:both_ways": "left"}     # Overpass returns it, so tiles keep it
    assert 3 not in by_id                                    # one node: no line to tell in from out


def test_fresh_until_is_45_days_after_the_oldest_extract(tmp_path):
    a, b = fixture(tmp_path, "a"), fixture(tmp_path, "b", PAIR.replace("TAGS", "left"))
    STAMPS.update({"a-latest.osm": "2026-11-20T00:00:00Z", "b-latest.osm": "2026-10-10T00:00:00Z"})
    _, m = build(tmp_path, [a, b])
    assert m["fresh_until"] == "2026-11-24T00:00:00Z"                   # from b, the older
    STAMPS.update({"a-latest.osm": "2026-10-10T00:00:00Z", "b-latest.osm": "2026-11-20T00:00:00Z"})
    _, m = build(tmp_path, [a, b], name="swapped")
    assert m["fresh_until"] == "2026-11-24T00:00:00Z"                   # order does not matter


def test_an_undated_or_oddly_dated_extract_is_refused_before_scanning(tmp_path, monkeypatch):
    monkeypatch.setattr(lt, "scan", lambda path: pytest.fail("scanned before checking the header"))
    for stamp in (None, "21 Nov 2026"):
        STAMPS["orlando-latest.osm"] = stamp
        with pytest.raises(SystemExit):
            lt.build(str(tmp_path / f"out{stamp is None}"), [fixture(tmp_path)], now=NOW)


def test_an_extract_whose_box_does_not_hold_its_boundary_is_refused(tmp_path):
    wrong = OSM.replace('<osm version="0.6">', '<osm version="0.6">\n <bounds minlat="40.4" minlon="-74.3" maxlat="41.0" maxlon="-73.6"/>')
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [fixture(tmp_path, "orlando", wrong)], now=NOW)
    assert "wrong extract" in str(e.value)
    right = OSM.replace('<osm version="0.6">', '<osm version="0.6">\n <bounds minlat="28.3" minlon="-81.6" maxlat="28.8" maxlon="-81.1"/>')
    build(tmp_path, [fixture(tmp_path, "orlando", right)], name="ok")


def test_two_builds_in_one_second_are_different_generations(tmp_path):
    _, a = build(tmp_path, [fixture(tmp_path)], name="one")
    _, b = build(tmp_path, [fixture(tmp_path)], name="two")
    assert a["generation"] != b["generation"] and a["built"] == b["built"]


def test_a_way_in_two_extracts_comes_from_the_newer_whatever_the_order(tmp_path):
    a = fixture(tmp_path, "a", PAIR.replace("TAGS", "new"))
    b = fixture(tmp_path, "b", PAIR.replace("TAGS", "old"))
    STAMPS.update({"a-latest.osm": "2026-11-21T00:00:00Z", "b-latest.osm": "2026-11-01T00:00:00Z"})
    out, m = build(tmp_path, [a, b])
    X, Y = tile_of(JUNCTION)
    assert {w["id"]: w for w in read_tile(out, m, X, Y)["w"]}[1]["t"]["turn:lanes"] == "new"


# Upload safety

def test_prune_never_deletes_the_live_generation_or_the_manifest(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    gen = m["generation"]
    existing = {"lanes/v1/manifest.json": (live_manifest(gen, m["built"]), days_ago(30))}
    for x, y in lt.from_runs(m["populated"]):
        existing[m["tiles"].format(x=x, y=y)] = (b"x", days_ago(30))  # live for a month
    s3 = FakeS3(existing)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == [] and "lanes/v1/manifest.json" in s3.objects


def test_an_unreadable_live_manifest_stops_the_upload(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    class Flaky(FakeS3):
        def get_object(self, Bucket, Key):
            raise OSError("connection reset")
    s3 = Flaky()
    with pytest.raises(OSError):
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.order == []


def test_error_code_survives_an_exception_without_a_response():
    class E(Exception): response = None
    assert lt.error_code(E()) is None and lt.error_code(ValueError()) is None
    assert lt.error_code(Missing()) == "NoSuchKey"


def test_without_a_live_manifest_upload_does_not_prune(tmp_path, capsys):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52))})
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == [] and "not pruning" in capsys.readouterr().out


def test_prune_follows_every_list_page_and_deletes_in_batches(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    old = {f"lanes/v1/g20261001T000000Z/14/{i}/1.json": (b"x", days_ago(52)) for i in range(2301)}
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z",
                                                          [("g20261001T000000Z", "2026-11-01T00:00:00Z")]), days_ago(21)),
                 **old})
    batches = []
    real = s3.delete_objects
    def counted(Bucket, Delete):
        batches.append(len(Delete["Objects"])); return real(Bucket, Delete)
    s3.delete_objects = counted
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert sorted(s3.deleted) == sorted(old) and max(batches) <= 1000 and len(batches) == 3


def test_a_retired_generation_never_goes_live_again(tmp_path):
    """Prune may already be deleting a retired generation's tiles; going back means a rebuild,
    which is a new generation."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261130T000000Z", "2026-11-30T00:00:00Z",
                                                          [(m["generation"], "2026-11-30T00:00:00Z")]), NOW)})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
    assert "build it again" in str(e.value) and s3.order == []
    again, m2 = build(tmp_path, [fixture(tmp_path)], name="again")
    lt.upload(str(again), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m2["generation"]


def test_the_retired_list_keeps_every_generation(tmp_path):
    """No cap: a generation that fell off the list could be taken for a new one and go live
    again while prune deletes it."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    old = [(f"g202601{d:02d}T000000Z", f"2026-01-{d:02d}T00:00:00Z") for d in range(1, 31)]
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z", old), days_ago(21))})
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"]
    assert [r["generation"] for r in retired] == [g for g, _ in old] + ["g20261101T000000Z"]


def test_a_much_smaller_build_needs_allow_shrink(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    big = json.dumps({"format": 2, "generation": "g20261101T000000Z", "built": "2026-11-01T00:00:00Z", "tile_count": m["tile_count"],
                      "sources": [{"name": "orlando", "tagged_ways": 100}]}).encode()
    s3 = FakeS3({"lanes/v1/manifest.json": (big, days_ago(21))})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "--allow-shrink" in str(e.value) and s3.order == []
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW, allow_shrink=True)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]
    fewer = json.dumps({"format": 2, "generation": "g20261101T000000Z", "built": "2026-11-01T00:00:00Z",
                        "tile_count": m["tile_count"] * 3, "sources": [{"name": "orlando", "tagged_ways": 5}]}).encode()
    s3 = FakeS3({"lanes/v1/manifest.json": (fewer, days_ago(21))})
    with pytest.raises(SystemExit):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)


def test_a_tile_near_a_hole_is_not_covered(tmp_path):
    """The 40 m margin applies at a hole's edge too: a tile whose centre is outside the hole but
    which comes within 40 m of it is not covered; one 60 m clear is."""
    X, Y = tile_of(JUNCTION)
    m_lon = lt.M_PER_DEG * math.cos(math.radians(lt.tile_lat(Y + 0.5)))
    def hole_east_of(metres_clear):
        e = lt.tile_lon(X) - metres_clear / m_lon                       # hole ends this far west of the tile
        return [(e - 0.02, 28.50), (e, 28.50), (e, 28.60), (e - 0.02, 28.60)]
    assert not is_in(covered_of(tmp_path, SQUARE, [hole_east_of(20)]), X, Y)
    assert is_in(covered_of(tmp_path, SQUARE, [hole_east_of(60)]), X, Y)


@pytest.mark.parametrize("text", [
    "x\n1\n  -81.5 28.4\n  -81.2 28.4\n  -81.2 28.7\nEND\n!h\n  -81.4 28.5\n  -81.3 28.5\n",   # cut inside a hole
    "x\n1\n  -81.5 28.4\n  -81.2 28.4\n  -81.2 28.7\nEND\n",                                    # no final END
    "x\n1\n  -81.5 28.4\n  -81.2 nope\n  -81.2 28.7\nEND\nEND\n",                               # a bad line
    "x\n1\n  -81.5 28.4\n  -81.2 28.4\nEND\nEND\n",                                               # two points
])
def test_a_damaged_boundary_is_refused(tmp_path, text):
    (tmp_path / "x.poly").write_text(text)
    with pytest.raises(SystemExit):
        lt.read_poly(str(tmp_path / "x.poly"))


def test_grid_finds_a_neighbour_across_the_antimeridian():
    g = lt.Grid(25, 40.1)
    g.add((179.99995, 40.0), "end")
    assert [it for _, it in g.near((-179.99995, 40.0))] == ["end"]
    g = lt.Grid(25, 40.1)
    g.add((-179.99995, 40.0), "end")
    assert [it for _, it in g.near((179.99995, 40.0))] == ["end"]


def test_upload_refuses_tiles_changed_since_the_build(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    (out / m["tiles"].format(x=X, y=Y)).write_text(json.dumps({"x": X, "y": Y, "w": []}))
    s3 = FakeS3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "changed since they were built" in str(e.value) and s3.order == []


def test_upload_refuses_a_build_near_the_end_of_its_trust(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    late = datetime.datetime(2027, 1, 1, tzinfo=datetime.timezone.utc)   # four days before fresh_until
    s3 = FakeS3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=late)
    assert "rebuild from current extracts" in str(e.value) and s3.order == []


def test_older_data_than_the_live_build_needs_rollback(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    newer_data = json.dumps({"format": 2, "generation": "g20261101T000000Z", "built": "2026-11-01T00:00:00Z",
                             "sources": [{"name": "orlando", "timestamp": "2026-11-21T23:00:00Z"}]}).encode()
    s3 = FakeS3({"lanes/v1/manifest.json": (newer_data, days_ago(21))})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "older data" in str(e.value) and s3.order == []
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW, rollback=True)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]


def test_the_manifest_swap_is_conditional_on_what_was_read(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert s3.conditions["lanes/v1/manifest.json"] == (None, "*")       # first publish: only if none
    out2, m2 = build(tmp_path, [fixture(tmp_path)], name="next", now=NOW + datetime.timedelta(hours=1))
    etag = s3.etag("lanes/v1/manifest.json")
    lt.upload(str(out2), prune=False, s3=s3, bucket="b", now=NOW + datetime.timedelta(hours=1))
    assert s3.conditions["lanes/v1/manifest.json"] == (etag, None)


def test_a_publisher_who_lost_a_race_switches_nothing(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    first = live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z")
    s3 = FakeS3({"lanes/v1/manifest.json": (first, days_ago(21))})
    real = s3.put_object
    def racing(**kw):
        # Someone else makes their build live while this one's tiles are going up.
        if kw["Key"].endswith(".json") and kw["Key"] != "lanes/v1/manifest.json" and "raced" not in s3.__dict__:
            s3.raced = True
            s3.objects["lanes/v1/manifest.json"] = (live_manifest("g20261122T170000Z", "2026-11-22T17:00:00Z"), NOW)
        return real(**kw)
    s3.put_object = racing
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "changed during this upload" in str(e.value)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == "g20261122T170000Z"
    assert s3.deleted == []


def test_prune_stops_if_the_live_manifest_changes_before_deleting(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3(old_bucket())
    real = s3.list_objects_v2
    def listing(**kw):
        # Someone rolls back between this run's switch and its deletes.
        s3.objects["lanes/v1/manifest.json"] = (live_manifest("g20261001T000000Z", "2026-10-01T00:00:00Z"), NOW)
        return real(**kw)
    s3.list_objects_v2 = listing
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert "nothing deleted" in str(e.value) and s3.deleted == []


def test_prune_never_deletes_the_live_generation_even_if_listed_as_retired(tmp_path):
    """A hand-edited or old manifest may list the live generation in `retired` too."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    gen = m["generation"]
    existing = {"lanes/v1/manifest.json": (live_manifest(gen, m["built"], [(gen, "2026-10-01T00:00:00Z")]), days_ago(30))}
    for x, y in lt.from_runs(m["populated"]):
        existing[m["tiles"].format(x=x, y=y)] = (b"x", days_ago(30))
    s3 = FakeS3(existing)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == []


def test_prune_leaves_generations_it_has_no_record_of(tmp_path, capsys):
    """A generation that never went live, or one live before a manifest was lost, is not known
    to be out of every reader's hands, so it stays, however old its tiles."""
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z"), days_ago(21)),
                 "lanes/v1/g20260101T000000Z-abcdef/14/1/1.json": (b"x", days_ago(300))})
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == [] and "no manifest records as retired" in capsys.readouterr().out


class Ticking(FakeS3):
    """Every request moves the bucket's clock on a minute; `log` records (kind, key, time)."""
    def __init__(self, *a, **kw):
        super().__init__(*a, **kw); self.t = 0; self.log = []; self.lock = __import__("threading").Lock()
    def tick(self, kind, key):
        with self.lock:
            self.t += 1; at = NOW + datetime.timedelta(minutes=self.t); self.log.append((kind, key, at))
            return at
    def get_object(self, Bucket, Key):
        self.get_date = self.tick("get", Key)
        return super().get_object(Bucket=Bucket, Key=Key)
    def put_object(self, **kw):
        self.put_date = self.tick("put", kw["Key"])
        return super().put_object(**kw)


def test_retirement_is_stamped_just_before_the_swap(tmp_path):
    """The stamp is the bucket's time from a read made after every tile is up, right before the
    manifest is swapped."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = Ticking({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z"), days_ago(21))})
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"][-1]
    swap = max(i for i, (k, key, _) in enumerate(s3.log) if k == "put" and key == "lanes/v1/manifest.json")
    read_before = s3.log[swap - 1]
    tile_puts = [i for i, (k, key, _) in enumerate(s3.log) if k == "put" and key != "lanes/v1/manifest.json"]
    assert read_before[:2] == ("get", "lanes/v1/manifest.json") and tile_puts and max(tile_puts) < swap - 1
    assert retired == {"generation": "g20261101T000000Z", "retired": read_before[2].strftime("%Y-%m-%dT%H:%M:%SZ"),
                       "clock": "bucket"}


def test_a_long_stall_before_the_swap_moves_the_stamp_to_the_swap(tmp_path):
    """Stalled for three days between the last read and the swap: the stamp is corrected to the
    swap's own time, so the replaced generation still gets its two days."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z"), days_ago(21))})
    real = s3.put_object
    late = NOW + datetime.timedelta(days=3)
    def put(**kw):
        if kw["Key"] == "lanes/v1/manifest.json": s3.put_date = late
        return real(**kw)
    s3.put_object = put
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"][-1]
    assert retired["retired"] == late.strftime("%Y-%m-%dT%H:%M:%SZ")
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]


def test_the_stamp_is_the_latest_time_any_tile_put_reported(tmp_path):
    """Puts finish in any order; here the first reports the latest time."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    # Reads carry no Date here, so the tiles' latest time is what the stamp falls back on.
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z"), days_ago(21))},
                get_date=None)
    real, puts = s3.put_object, []
    def put(**kw):
        puts.append(kw["Key"])
        s3.put_date = NOW + datetime.timedelta(minutes=100 - len(puts))
        return real(**kw)
    s3.put_object = put
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"][-1]
    assert retired["retired"] == (NOW + datetime.timedelta(minutes=99)).strftime("%Y-%m-%dT%H:%M:%SZ")


def test_a_changed_boundary_is_pointed_out(tmp_path, capsys):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    live = json.dumps({"format": 2, "generation": "g20261101T000000Z", "built": "2026-11-01T00:00:00Z",
                       "sources": [{"name": "orlando", "boundary_sha256": "0" * 64}]}).encode()
    lt.upload(str(out), prune=False, s3=FakeS3({"lanes/v1/manifest.json": (live, days_ago(21))}), bucket="b", now=NOW)
    assert "boundary of ['orlando'] changed" in capsys.readouterr().out


def test_a_failed_tile_stops_the_rest(tmp_path):
    """After the failing put, only puts already past their check (one per worker, 32) may still
    reach the bucket; the rest of the queue sends nothing."""
    import threading
    ways = [(i, {"turn:lanes": "left"}, [(-813000000 - i * 300000, 285000000), (-813000000 - i * 300000, 285010000)])
            for i in range(200)]
    out = tmp_path / "many"
    gen = "g20261122T180000Z-000000"
    sizes = lt.write_tiles(lt.build_tiles(ways), str(out), gen)
    first = sorted(sizes)[0]
    s3 = FakeS3(fail_put=f"lanes/v1/{gen}/14/{first[0]}/{first[1]}.json")
    real, failed, after = s3.put_object, threading.Event(), []
    def put(**kw):
        if kw["Key"] == s3.fail_put:
            failed.set()
        else:
            after.append(failed.is_set())
            time.sleep(0.005)
        return real(**kw)
    s3.put_object = put
    with pytest.raises(OSError):
        lt.publish_tiles(lt.read_tiles(str(out), gen, set(sizes)), gen, s3, "b")
    assert failed.is_set() and sum(after) <= 32 and len(s3.order) < len(sizes) - 100


# Round 5: thresholds, races, provenance

def shrink_live(m, ways, tiles):
    return json.dumps({"format": 2, "generation": "g20261101T000000Z", "built": "2026-11-01T00:00:00Z", "tile_count": tiles,
                       "sources": [{"name": "orlando", "tagged_ways": ways}]}).encode()


def test_the_shrink_guard_is_at_80_percent_for_ways_and_tiles(tmp_path):
    """Kept share just over 80% passes and just under fails, for a state's ways and for the
    build's tiles (the fixture has 5 ways: 5/6 is 83%, 5/7 is 71%)."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    n, t = m["sources"][0]["tagged_ways"], m["tile_count"]
    def passes(ways, tiles):
        s3 = FakeS3({"lanes/v1/manifest.json": (shrink_live(m, ways, tiles), days_ago(21))})
        try:
            lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
            return True
        except SystemExit:
            return False
    over = lambda k: max(L for L in range(k, 4 * k + 1) if k / L >= 0.8)      # largest live count kept at 80%+
    assert passes(over(n), t) and not passes(over(n) + 1, t)
    assert passes(n, over(t)) and not passes(n, over(t) + 1)
    assert n / (over(n) + 1) > 0.5 and t / (over(t) + 1) > 0.5                 # so 50% would let these through


def test_the_allow_shrink_help_gives_the_real_threshold(capsys):
    with pytest.raises(SystemExit):
        lt.main(["x", "upload", "--help"])
    assert f"{round(lt.SHRINK * 100)} percent" in capsys.readouterr().out and lt.SHRINK == 0.8


def test_two_first_publishers_end_with_one_live_and_one_clean_exit(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    real = s3.put_object
    other = live_manifest("g20261122T170000Z-aaaaaa", "2026-11-22T17:00:00Z")
    def racing(**kw):
        if kw["Key"] != "lanes/v1/manifest.json" and "lanes/v1/manifest.json" not in s3.objects:
            s3.objects["lanes/v1/manifest.json"] = (other, NOW)            # the other publisher wins
        return real(**kw)
    s3.put_object = racing
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "nothing switched" in str(e.value)
    assert s3.objects["lanes/v1/manifest.json"][0] == other


@pytest.mark.parametrize("code,stops", [("PreconditionFailed", True), ("412", True),
                                        ("ConditionalRequestConflict", True), ("InternalError", False)])
def test_how_a_failed_manifest_swap_ends(tmp_path, code, stops):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3()
    real = s3.put_object
    class Failed(Exception):
        response = {"Error": {"Code": code}}
    def failing(**kw):
        if kw["Key"] == "lanes/v1/manifest.json": raise Failed()
        return real(**kw)
    s3.put_object = failing
    with pytest.raises(SystemExit if stops else Failed):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)


LONG = """<?xml version='1.0' encoding='UTF-8'?>
<osm version="0.6">
 <node id="1" lat="28.5380" lon="-81.3790"/>
 <node id="2" lat="28.5400" lon="-81.3790"/>
 <node id="3" lat="28.5500" lon="-81.3790"/>
 <way id="1">NODES<tag k="highway" v="primary"/><tag k="oneway" v="yes"/>TAG</way>
</osm>
"""


def test_extracts_that_disagree_about_a_shared_way_cover_neither_copys_tiles(tmp_path):
    old = fixture(tmp_path, "a", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", '<tag k="turn:lanes" v="left|through"/>'))
    new = fixture(tmp_path, "b", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/><nd ref="3"/>').replace("TAG", '<tag k="turn:lanes" v="left|through"/>'))
    STAMPS.update({"a-latest.osm": "2026-11-01T00:00:00Z", "b-latest.osm": "2026-11-21T00:00:00Z"})
    out, m = build(tmp_path, [new, old])                                     # order given does not matter
    X, Y = tile_of(JUNCTION)
    assert {w["id"]: w for w in read_tile(out, m, X, Y)["w"]}[1]["g"][-2:] != [0, 0]
    assert len(lt.decode({w["id"]: w for w in read_tile(out, m, X, Y)["w"]}[1]["g"])) == 3   # the newer copy
    assert not is_in(m["covered"], X, Y)                                      # but not trusted here
    assert is_in(m["covered"], *tile_of((-81.45, 28.45)))                     # elsewhere still covered


def test_a_way_the_newer_extract_no_longer_tags_is_dropped_and_uncovered(tmp_path):
    tagged = fixture(tmp_path, "a", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", '<tag k="turn:lanes" v="left"/>'))
    plain = fixture(tmp_path, "b", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", ""))
    STAMPS.update({"a-latest.osm": "2026-11-01T00:00:00Z", "b-latest.osm": "2026-11-21T00:00:00Z"})
    out, m = build(tmp_path, [tagged, plain])
    assert m["tile_count"] == 0 and not is_in(m["covered"], *tile_of(JUNCTION))


def test_an_extract_without_a_header_box_covers_nothing(tmp_path, capsys):
    BOXES["orlando-latest.osm"] = None
    _, m = build(tmp_path, [fixture(tmp_path)])
    assert m["covered"] == {} and m["tile_count"] > 0
    assert "no box in its header" in capsys.readouterr().out


def test_a_cropped_extract_is_refused(tmp_path):
    BOXES["orlando-latest.osm"] = (-81.5, 28.4, -81.2, 28.69)               # 1 km short of the boundary
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [fixture(tmp_path)], now=NOW)
    assert "wrong extract" in str(e.value)
    BOXES["orlando-latest.osm"] = (-81.5, 28.4, -81.2, 28.7)                # exact: fine
    build(tmp_path, [fixture(tmp_path)], name="exact")


@pytest.mark.parametrize("line", ["  -81.2 28.4 0", "  -81.2 95", "  nan 28.4", "  -181 28.4"])
def test_a_boundary_coordinate_line_must_be_two_numbers_in_range(tmp_path, line):
    (tmp_path / "x.poly").write_text(f"x\n1\n  -81.5 28.4\n{line}\n  -81.2 28.7\nEND\nEND\n")
    with pytest.raises(SystemExit):
        lt.read_poly(str(tmp_path / "x.poly"))


def test_an_unpadded_timestamp_is_refused(tmp_path):
    STAMPS["orlando-latest.osm"] = "2026-1-5T00:00:00Z"
    with pytest.raises(SystemExit):
        lt.build(str(tmp_path / "out"), [fixture(tmp_path)], now=NOW)


def test_upload_sends_the_bytes_it_checked(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    key = m["tiles"].format(x=X, y=Y)
    original = (out / key).read_bytes()
    s3 = FakeS3()
    real = s3.get_object
    def swap_then_read(**kw):
        # A sync replaces a tile after the check and before the tiles go up.
        (out / key).write_text(json.dumps({"x": X, "y": Y, "w": []}))
        return real(**kw)
    s3.get_object = swap_then_read
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert s3.objects[key][0] == original


def test_times_come_from_the_buckets_clock(tmp_path):
    """Writes and reads carry different bucket times, both days off the publisher's clock: the
    retirement stamp takes the last tile put's, the prune cutoff the last read's."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    put_at = datetime.datetime(2026, 11, 25, 18, 0, tzinfo=datetime.timezone.utc)
    get_at = datetime.datetime(2026, 11, 26, 0, 0, tzinfo=datetime.timezone.utc)
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z", [
                    ("g20261001T000000Z", "2026-11-23T20:00:00Z")]), days_ago(21)),
                 "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52))}, get_date=get_at, put_date=put_at)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    retired = json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"]
    assert retired[-1] == {"generation": "g20261101T000000Z", "retired": "2026-11-26T00:00:00Z", "clock": "bucket"}
    # Retired 11-23 20:00. Cutoff by the read's time (11-26 00:00) is 11-24 00:00: deleted. By the
    # write's (11-25 18:00) it would be 11-23 18:00, and by the publisher's (11-22 18:00) 11-20.
    assert s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"]


def test_without_a_bucket_time_nothing_is_pruned_and_the_stamp_is_marked_local(tmp_path, capsys):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z", [
                    ("g20261001T000000Z", "2026-11-01T00:00:00Z")]), days_ago(21)),
                 "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52))}, get_date=None, put_date=None)
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == [] and "bucket gave no time" in capsys.readouterr().out
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["retired"][-1]["clock"] == "local"


def test_a_local_clock_stamp_is_never_pruned_by(tmp_path, capsys):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    live = json.dumps({"format": 2, "generation": "g20261101T000000Z", "built": "2026-11-01T00:00:00Z",
                       "sources": [{"name": "orlando"}],
                       "retired": [{"generation": "g20261001T000000Z", "retired": "2026-10-01T00:00:00Z", "clock": "local"}]}).encode()
    s3 = FakeS3({"lanes/v1/manifest.json": (live, days_ago(21)), "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52))})
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert s3.deleted == []
    said = capsys.readouterr().out
    assert "stamped by the local clock" in said and "no manifest records as retired" not in said


def test_the_freshness_gate_goes_by_the_buckets_clock(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    late = datetime.datetime(2027, 1, 1, tzinfo=datetime.timezone.utc)      # four days before fresh_until
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z"), days_ago(21))},
                get_date=late)
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)      # local clock says plenty left
    assert "rebuild from current extracts" in str(e.value)


def test_a_first_publish_takes_the_buckets_time_from_the_404(tmp_path):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    class DatedMissing(Exception):
        response = {"Error": {"Code": "NoSuchKey"}, "ResponseMetadata": {"HTTPHeaders": {"date": "Fri, 01 Jan 2027 00:00:00 GMT"}}}
    s3 = FakeS3()
    def get_object(**kw): raise DatedMissing()
    s3.get_object = get_object
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "rebuild from current extracts" in str(e.value)


def test_the_live_build_can_be_pruned_in_its_last_week(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z", [
                    ("g20261001T000000Z", "2026-11-01T00:00:00Z")]), days_ago(21)),
                 "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52))})
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    late = datetime.datetime(2027, 1, 1, tzinfo=datetime.timezone.utc)
    s3.get_date = s3.put_date = late
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=late)             # already live: no freshness stop
    assert s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"]          # and prune ran


# Round 6: provenance, stale shared ways, manifest integrity

def test_an_extract_that_does_not_match_its_published_md5_is_refused(tmp_path):
    src = fixture(tmp_path)
    (tmp_path / "orlando-latest.osm.md5").write_text("0" * 32 + "  orlando-latest.osm\n")
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [src], now=NOW)
    assert "published md5" in str(e.value)


def test_an_extract_without_its_published_md5_covers_nothing(tmp_path, capsys):
    _, m = build(tmp_path, [fixture(tmp_path, md5=False)])
    assert m["covered"] == {} and m["tile_count"] > 0 and m["sources"][0]["md5_checked"] is False
    assert "no published md5" in capsys.readouterr().out


def test_upload_refuses_a_changed_covered_list(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    path = out / "lanes/v1/manifest.json"
    edited = json.loads(path.read_text())
    edited["covered"]["1"] = [[1, 5]]                                   # a region with no tiles, now "no lanes"
    path.write_text(json.dumps(edited))
    s3 = FakeS3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "changed since they were built" in str(e.value) and s3.order == []


@pytest.mark.parametrize("live", [
    {"generation": "g20261101T000000Z", "sources": []},                                     # no format
    {"format": 2, "generation": "hello", "sources": []},                                    # not a generation id
    {"format": 2, "generation": "g20261101T000000Z"},                                       # no sources
    {"format": 2, "generation": "g20261101T000000Z", "sources": [], "retired": [{"generation": "g1"}]},  # bad entry
    {"format": 2, "generation": "g20261101T000000Z", "sources": [],
     "retired": [{"generation": "g1", "retired": "yesterday"}]},
    {"format": 2, "generation": "g20261101T000000Z", "sources": [],
     "retired": [{"generation": "g1", "retired": "2026-11-01T00:00:00Z"}]},                  # no clock
])
def test_a_live_manifest_that_is_not_one_of_ours_stops_the_upload(tmp_path, live):
    out, _ = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (json.dumps(live).encode(), NOW)})
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "not a manifest" in str(e.value) and s3.order == []


def test_a_retried_swap_that_had_already_landed_is_not_a_lost_race(tmp_path, capsys):
    """The first put lands but its response is lost; the retry's If-Match then fails."""
    out, m = build(tmp_path, [fixture(tmp_path)])
    s3 = FakeS3({"lanes/v1/manifest.json": (live_manifest("g20261101T000000Z", "2026-11-01T00:00:00Z", [
                    ("g20261001T000000Z", "2026-11-01T00:00:00Z")]), days_ago(21)),
                 "lanes/v1/g20261001T000000Z/14/1/1.json": (b"x", days_ago(52))})
    real = s3.put_object
    def landed_then_412(**kw):
        r = real(**kw)
        if kw["Key"] == "lanes/v1/manifest.json": raise Conflict()
        return r
    s3.put_object = landed_then_412
    lt.upload(str(out), prune=True, s3=s3, bucket="b", now=NOW)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]
    assert f"{m['generation']} live" in capsys.readouterr().out
    assert s3.deleted == ["lanes/v1/g20261001T000000Z/14/1/1.json"]   # and prune went on


@pytest.mark.parametrize("newer", [
    LONG.replace("NODES", "").replace('<tag k="highway" v="primary"/><tag k="oneway" v="yes"/>TAG', "").replace(
        '<way id="1"></way>', ""),                                                         # way deleted
    LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace(
        '<tag k="highway" v="primary"/><tag k="oneway" v="yes"/>TAG', '<tag k="name" v="x"/>'),  # no longer a road
    LONG.replace("NODES", '<nd ref="1"/><nd ref="99"/>').replace("TAG", '<tag k="turn:lanes" v="left"/>'),  # cut short
])
def test_an_older_way_the_newer_extract_does_not_have_is_dropped_and_uncovered(tmp_path, newer):
    older = fixture(tmp_path, "a", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", '<tag k="turn:lanes" v="left"/>'))
    newer = fixture(tmp_path, "b", newer)
    STAMPS.update({"a-latest.osm": "2026-11-01T00:00:00Z", "b-latest.osm": "2026-11-21T00:00:00Z"})
    out, m = build(tmp_path, [older, newer])
    assert m["tile_count"] == 0 and not is_in(m["covered"], *tile_of(JUNCTION))


def test_per_source_covered_counts_are_taken_after_uncovering(tmp_path):
    old = fixture(tmp_path, "a", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", '<tag k="turn:lanes" v="left"/>'))
    new = fixture(tmp_path, "b", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/><nd ref="3"/>').replace("TAG", '<tag k="turn:lanes" v="left"/>'))
    STAMPS.update({"a-latest.osm": "2026-11-01T00:00:00Z", "b-latest.osm": "2026-11-21T00:00:00Z"})
    _, m = build(tmp_path, [old, new])
    total = len(lt.from_runs(m["covered"]))
    assert [x["covered_tiles"] for x in m["sources"]] == [total, total]     # one boundary, minus the conflict


def test_upload_notes_a_state_that_covers_nothing(tmp_path, capsys):
    out, _ = build(tmp_path, [fixture(tmp_path, md5=False)])
    lt.upload(str(out), prune=False, s3=FakeS3(), bucket="b", now=NOW)
    assert "['orlando'] cover no tiles" in capsys.readouterr().out


# Round 7: neighbouring boundaries, moved copies, create-only tiles, the whole manifest bound

def extract_in(tmp_path, name, osm, ring, holes=()):
    d = tmp_path / name; d.mkdir()
    (d / f"{name}-latest.osm").write_text(osm)
    write_md5(d / f"{name}-latest.osm")
    (d / f"{name}.poly").write_text(poly_text(ring, holes))
    return str(d / f"{name}-latest.osm")


EAST = [(-81.10, 28.40), (-80.80, 28.40), (-80.80, 28.70), (-81.10, 28.70)]
EMPTYISH = LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", "").replace('<way id="1">', '<way id="7">')


@pytest.mark.parametrize("older_first", [True, False])
def test_a_neighbours_way_outside_the_newer_boundary_is_kept(tmp_path, older_first):
    """NY and FL, or any two states: the newer extract not having a way that lies wholly outside
    its own boundary says nothing about that way."""
    older = extract_in(tmp_path, "a", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", '<tag k="turn:lanes" v="left"/>'), SQUARE)
    newer = extract_in(tmp_path, "b", EMPTYISH, EAST)
    STAMPS.update({"a-latest.osm": "2026-11-01T00:00:00Z", "b-latest.osm": "2026-11-21T00:00:00Z"})
    out, m = build(tmp_path, [older, newer] if older_first else [newer, older])
    X, Y = tile_of(JUNCTION)
    assert [w["id"] for w in read_tile(out, m, X, Y)["w"]] == [1]
    assert is_in(m["covered"], X, Y)
    assert {x["name"]: x["covered_tiles"] for x in m["sources"]}["a"] > 0


def test_a_way_in_a_hole_of_the_newer_boundary_is_kept(tmp_path):
    """Inside the newer boundary's box but in a hole of it: not the newer extract's to have."""
    big = [(-81.60, 28.30), (-80.80, 28.30), (-80.80, 28.80), (-81.60, 28.80)]
    hole = [(-81.42, 28.50), (-81.34, 28.50), (-81.34, 28.58), (-81.42, 28.58)]          # around the way
    older = extract_in(tmp_path, "a", LONG.replace("NODES", '<nd ref="1"/><nd ref="2"/>').replace("TAG", '<tag k="turn:lanes" v="left"/>'), SQUARE)
    newer = extract_in(tmp_path, "b", EMPTYISH, big, [hole])
    STAMPS.update({"a-latest.osm": "2026-11-01T00:00:00Z", "b-latest.osm": "2026-11-21T00:00:00Z"})
    out, m = build(tmp_path, [older, newer])
    X, Y = tile_of(JUNCTION)
    assert [w["id"] for w in read_tile(out, m, X, Y)["w"]] == [1]


MOVED = """<?xml version='1.0' encoding='UTF-8'?>
<osm version="0.6">
 <node id="1" lat="LAT1" lon="LON"/>
 <node id="2" lat="LAT2" lon="LON"/>
 <way id="1"><nd ref="1"/><nd ref="2"/><tag k="highway" v="primary"/><tag k="turn:lanes" v="left"/></way>
</osm>
"""


def test_when_a_shared_way_moves_both_its_old_and_new_tiles_are_uncovered(tmp_path):
    old = fixture(tmp_path, "a", MOVED.replace("LAT1", "28.5380").replace("LAT2", "28.5400").replace("LON", "-81.3790"))
    new = fixture(tmp_path, "b", MOVED.replace("LAT1", "28.6380").replace("LAT2", "28.6400").replace("LON", "-81.3000"))
    STAMPS.update({"a-latest.osm": "2026-11-01T00:00:00Z", "b-latest.osm": "2026-11-21T00:00:00Z"})
    _, m = build(tmp_path, [old, new])
    assert not is_in(m["covered"], *tile_of(JUNCTION))                       # where the old copy was
    assert not is_in(m["covered"], *tile_of((-81.3000, 28.6400)))            # where the new one is
    assert is_in(m["covered"], *tile_of((-81.45, 28.45)))                    # elsewhere, still covered


def test_tiles_are_create_only(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    bodies = lt.read_tiles(str(out), m["generation"], lt.from_runs(m["populated"]))
    key = sorted(bodies)[0]
    s3 = FakeS3({key: (b"{}", NOW)})                                         # another build's tile there
    with pytest.raises(RuntimeError) as e:
        lt.publish_tiles(bodies, m["generation"], s3, "b")
    assert "other bytes" in str(e.value) and s3.objects[key][0] == b"{}"
    s3 = FakeS3({key: (bodies[key], NOW)})                                   # this build's, from a retry
    lt.publish_tiles(bodies, m["generation"], s3, "b")
    assert all(s3.conditions[k] == (None, "*") for k in bodies if k != key)


def test_an_upload_retried_after_a_failed_tile_completes(tmp_path):
    out, m = build(tmp_path, [fixture(tmp_path)])
    X, Y = tile_of(JUNCTION)
    s3 = FakeS3(fail_put=m["tiles"].format(x=X, y=Y))
    with pytest.raises(OSError):
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    s3.fail_put = None
    lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert json.loads(s3.objects["lanes/v1/manifest.json"][0])["generation"] == m["generation"]


@pytest.mark.parametrize("field,value", [("fresh_until", "2030-01-01T00:00:00Z"),
                                         ("tiles", "lanes/v1/g20261001T000000Z/14/{x}/{y}.json"),
                                         ("sources", [])])
def test_upload_refuses_any_edited_manifest_field(tmp_path, field, value):
    out, m = build(tmp_path, [fixture(tmp_path)])
    path = out / "lanes/v1/manifest.json"
    edited = json.loads(path.read_text()); edited[field] = value
    path.write_text(json.dumps(edited))
    s3 = FakeS3()
    with pytest.raises(SystemExit) as e:
        lt.upload(str(out), prune=False, s3=s3, bucket="b", now=NOW)
    assert "changed since they were built" in str(e.value) and s3.order == []


def test_an_extract_not_named_as_geofabrik_names_it_is_refused(tmp_path):
    src = tmp_path / "orlando.osm.pbf"; src.write_text(OSM)
    with pytest.raises(SystemExit) as e:
        lt.build(str(tmp_path / "out"), [str(src)], now=NOW)
    assert "<state>-latest.osm.pbf" in str(e.value)


def test_upload_needs_a_finished_build(tmp_path):
    with pytest.raises(SystemExit):
        lt.upload(str(tmp_path), prune=False, s3=FakeS3(), bucket="b")


def test_main_rejects_unknown_commands_and_missing_arguments():
    for argv in (["x", "uplaod", "out"], ["x", "build", "out"], ["x"]):
        with pytest.raises(SystemExit):
            lt.main(argv)
