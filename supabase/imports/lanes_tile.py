"""Cuts OpenStreetMap's lane markings (turn:lanes) into one small file per zoom-14 map tile.

    python lanes_tile.py build out new-york-latest.osm.pbf florida-latest.osm.pbf
    set -a; . ~/.kova-import/r2.env; set +a
    python lanes_tile.py upload out [--prune]

Needs `pip install osmium` (and boto3 to upload). Each extract is a Geofabrik state extract with
its boundary file beside it (florida-latest.osm.pbf and florida.poly). docs/LANE_TILES.md is the
contract for the app; in short:

The app asks Overpass, per junction, for the ways within 30 m that carry a turn:lanes tag, with
their geometry (LaneGuidanceService.fetch). A tile holds that for a whole tile, so one download
answers every junction in it:

    {"x":..,"y":..,"w":[{"id":123,"t":{"highway":"primary","turn:lanes:forward":"left|through"},
                         "g":[lon0,lat0, dlon1,dlat1, ...]}, ...]}

`t` is the way's turn:lanes* tags plus `highway` and `oneway`, as OSM writes them. `g` is its
whole line, every node, in OSM's own units of 1e-7 degrees: the first node absolute, each later
one as the change from the one before, so nothing is rounded. A line is never cut at the tile
edge: which end is nearest the junction is what says whether it is the road in or the road out.
A way goes in every tile within 40 m of any of its segments, so the tile a junction is in holds
every tagged way within 30 m of it.

Each build is a generation: its tiles live under lanes/v1/<generation>/14/ and never change.
lanes/v1/manifest.json names the live generation, the tiles its extracts cover in full
(`covered`) and the tiles that have a file (`populated`). Covered and not populated means no
tagged ways; not covered means this build says nothing. `build` writes into an empty directory
only; `upload` checks the directory against its manifest, claims the generation id in the
bucket for good (a different build under the same id is refused), sends the tiles and then the manifest
(which records, from the bucket, when each other generation stopped being live), and with
--prune deletes generations retired over two days ago.

Coverage, written to out/coverage-<extract>.json: drivable roads and how much carries lanes,
by class; and traffic signal and motorway exit nodes near a tagged way's end (see the doc)."""
import argparse, bisect, datetime, hashlib, json, math, os, re, shutil, sys, tempfile

Z = 14
N = 1 << Z
BUFFER_M = 40          # a way goes in every tile within this of it (the app's query is 30 m)
APPROACH_M = 25        # the app takes a way as the approach when its end is this close
NODE_M = 8             # ... and one of its nodes is this close
EARTH_M = 40_075_016.686
M_PER_DEG = 111_320
NUMBER = r"(0|[1-9][0-9]*)"   # a tile coordinate as a path or key spells it: ASCII digits, no leading zeros
WINDOW = 256          # tile puts in flight before a failure is looked for
KEEP_DAYS = 2          # prune keeps a generation this long after it stops being live (manifest max-age is 1 h)
GENERATION = re.compile(r"g[0-9]{8}T[0-9]{6}Z")
STAMP = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")   # compared as text, so the form must be exact
DRIVABLE = ["motorway", "trunk", "primary", "secondary", "tertiary", "unclassified", "residential",
            "motorway_link", "trunk_link", "primary_link", "secondary_link", "tertiary_link",
            "living_street", "service"]
MAJOR = {"motorway", "trunk", "primary", "secondary", "tertiary",
         "motorway_link", "trunk_link", "primary_link", "secondary_link", "tertiary_link"}
# The scan's prefilter (osmium filters by exact key). A way with none of these and no highway
# tag is not read; approachLanes reads only the first three keys, so its answer cannot change.
LANE_KEYS = ["turn:lanes", "turn:lanes:forward", "turn:lanes:backward", "turn:lanes:both_ways"]


def tx(lon): return (lon + 180) / 360 * N
def ty(lat):
    lat = max(min(lat, 85.0511), -85.0511)
    return (1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * N
def tile_lon(x): return x / N * 360 - 180
def tile_lat(y): return math.degrees(math.atan(math.sinh(math.pi * (1 - 2 * y / N))))


def metres(a, b):
    """Flat-earth metres between (lon, lat) points; within centimetres of MapKit's distance at
    junction distances."""
    dlon = (a[0] - b[0] + 180) % 360 - 180
    k = math.cos(math.radians((a[1] + b[1]) / 2))
    return math.hypot(dlon * M_PER_DEG * k, (a[1] - b[1]) * M_PER_DEG)


def lane_tags(tags):
    """The tags a tile keeps for a way, or None when it has no non-empty turn:lanes* tag.
    No highway tag is needed: the app's Overpass query does not ask for one either."""
    if not any(k.startswith("turn:lanes") and v for k, v in tags.items()):
        return None
    return {k: v for k, v in tags.items() if k.startswith("turn:lanes") or k in ("highway", "oneway")}


def tiles_for(coords, buffer_m=BUFFER_M):
    """Every zoom-14 tile within buffer_m of any segment of the line (each segment's box,
    padded), so a long diagonal way does not fill the tiles of its whole bounding box. A single
    point is a segment of length zero."""
    out = set()
    if len(coords) == 1: coords = [coords[0], coords[0]]
    for a, b in zip(coords, coords[1:]):
        # A segment across the antimeridian is the short way round, not the long one.
        blon = a[0] + ((b[0] - a[0] + 180) % 360 - 180)
        south, north = min(a[1], b[1]), max(a[1], b[1])
        # Tile units per metre where tiles are narrowest in metres (the pole side of the box).
        k = math.cos(math.radians(min(max(abs(south), abs(north)) + 0.01, 85)))
        pad = buffer_m / (EARTH_M * k / N)
        x0, x1 = math.floor(tx(min(a[0], blon)) - pad), math.floor(tx(max(a[0], blon)) + pad)
        y0, y1 = max(math.floor(ty(north) - pad), 0), min(math.floor(ty(south) + pad), N - 1)
        for x in range(x0, x1 + 1):
            for y in range(y0, y1 + 1):
                out.add((x % N, y))      # across the antimeridian, x wraps
    return out


def encode(points7):
    """[(lon7, lat7), ...] in 1e-7 degrees -> [lon0, lat0, dlon1, dlat1, ...]."""
    g, px, py = [], 0, 0
    for x, y in points7:
        g += [x - px, y - py]; px, py = x, y
    return g


def decode(g):
    """A tile's `g` back to (lon, lat) floats, exactly OSM's coordinates."""
    out, x, y = [], 0, 0
    for i in range(0, len(g), 2):
        x += g[i]; y += g[i + 1]
        out.append((x / 1e7, y / 1e7))
    return out


class Grid:
    """Points bucketed for "anything within r metres" checks. Cells are fixed steps of degrees,
    wide enough in longitude at max_abs_lat that two points within r are never more than one
    cell apart, so searching the 3 x 3 cells around a point is complete."""
    def __init__(self, r, max_abs_lat):
        self.r = r
        self.dy = r / M_PER_DEG
        self.dx = r / (M_PER_DEG * math.cos(math.radians(min(max_abs_lat + 0.01, 89))))
        self.cells = {}
    def key(self, p):
        return math.floor(p[0] / self.dx), math.floor(p[1] / self.dy)
    def add(self, p, item=None):
        self.cells.setdefault(self.key(p), []).append((p, item))
    def near(self, p):
        """(point, item) pairs within r metres of p."""
        kx, ky = self.key(p)
        return [(q, it) for dx in (-1, 0, 1) for dy in (-1, 0, 1)
                for q, it in self.cells.get((kx + dx, ky + dy), ()) if metres(p, q) <= self.r]


def scan(path):
    """One pass over an extract: the tagged ways, the junction nodes, road counts, and how many
    tagged ways were skipped for a missing node (a cut-short way would fake an approach end, so
    it is left out, and build then takes the extract as incomplete)."""
    import osmium
    ways, junctions = [], {"traffic_signals": [], "motorway_junction": []}
    roads = {c: [0, 0.0, 0, 0.0] for c in DRIVABLE}   # ways, km, ways with lanes, km with lanes
    skipped = [0]

    class H(osmium.SimpleHandler):
        def node(self, n):
            kind = n.tags.get("highway")
            if kind in junctions and n.location.valid():
                junctions[kind].append((n.location.lon, n.location.lat))
        def way(self, w):
            tags = dict(w.tags)
            kept = lane_tags(tags)
            if not all(n.location.valid() for n in w.nodes):
                if kept: skipped[0] += 1
                return
            if len(w.nodes) < 2: return
            pts = [(n.location.x, n.location.y) for n in w.nodes]
            cls = tags.get("highway")
            if cls in roads:
                coords = [(x / 1e7, y / 1e7) for x, y in pts]
                km = sum(metres(a, b) for a, b in zip(coords, coords[1:])) / 1000
                r = roads[cls]; r[0] += 1; r[1] += km
                if kept: r[2] += 1; r[3] += km
            if kept: ways.append((w.id, kept, pts))

    H().apply_file(path, locations=True, idx="sparse_mem_array",
                   filters=[osmium.filter.KeyFilter("highway", *LANE_KEYS)])
    return ways, junctions, roads, skipped[0]


def readable(tags):
    """The (direction, lane value) pairs approachLanes can take off this way, whatever the
    heading: forward reads the last node as the way's end, backward the first."""
    one_way = tags.get("oneway") == "yes"
    def value(forward):
        v = tags.get("turn:lanes:forward" if forward else "turn:lanes:backward")
        if v is None and (one_way or "turn:lanes:forward" not in tags): v = tags.get("turn:lanes")
        return v
    out = [(True, value(True))]
    if not one_way: out.append((False, value(False)))
    return [(d, v) for d, v in out if v]


def coverage(ways, junctions, roads):
    """Road length tagged, by class; and for traffic signal and motorway exit nodes, two counts:
    `near_end` (either end of a tagged way within 25 m) and `app_test` (approachLanes' checks on
    the way, short of the heading: a node within 8 m, and a lane value it reads for a direction
    whose end is within 25 m). A signal node is not a junction: see the doc."""
    ends = Grid(APPROACH_M, max([abs(p[1]) / 1e7 for _, _, pts in ways for p in (pts[0], pts[-1])]
                                + [abs(p[1]) for ps in junctions.values() for p in ps] + [0]))
    for i, (_, _, pts) in enumerate(ways):
        for p in (pts[0], pts[-1]):
            ends.add((p[0] / 1e7, p[1] / 1e7), i)
    out = {"roads": {}, "junctions": {}}
    def row(r):
        return {"ways": r[0], "km": round(r[1]), "ways_with_lanes": r[2], "km_with_lanes": round(r[3]),
                "pct_km": round(100 * r[3] / r[1], 2) if r[1] else 0.0}
    for c in DRIVABLE: out["roads"][c] = row(roads[c])
    out["roads"]["major"] = row([sum(roads[c][i] for c in MAJOR) for i in range(4)])
    out["roads"]["all_drivable"] = row([sum(roads[c][i] for c in DRIVABLE) for i in range(4)])
    def passes(p, i):
        _, tags, pts = ways[i]
        coords = [(x / 1e7, y / 1e7) for x, y in pts]
        if min(metres(p, q) for q in coords) > NODE_M: return False
        return any(metres(p, coords[-1] if forward else coords[0]) <= APPROACH_M for forward, _ in readable(tags))
    for kind, points in junctions.items():
        near = strict = 0
        for p in points:
            hits = {i for _, i in ends.near(p)}
            if hits: near += 1
            if any(passes(p, i) for i in hits): strict += 1
        n = len(points)
        out["junctions"][kind] = {"nodes": n, "near_end": near, "app_test": strict,
                                  "pct_near_end": round(100 * near / n, 2) if n else 0.0,
                                  "pct_app_test": round(100 * strict / n, 2) if n else 0.0}
    out["tagged_ways"] = len(ways)
    return out


def read_poly(path):
    """A Geofabrik .poly file as a list of rings of (lon, lat); holes are rings too (even-odd)."""
    rings, ring = [], None
    with open(path) as f:
        lines = [l.strip() for l in f if l.strip()]
    ended = False
    try:
        for line in lines[1:]:
            if ring is None:
                if line == "END": ended = True; break
                ring = []
            elif line == "END":
                rings.append(ring); ring = None
            else:
                lon, lat = map(float, line.split()[:2]); ring.append((lon, lat))
    except ValueError:
        sys.exit(f"{path} has a line that is not a coordinate pair")
    # A file cut short would drop a hole (or the tail of a ring) and so call tiles covered that are
    # not: it has to end as Geofabrik's do, with END after the last ring.
    if not ended or ring is not None: sys.exit(f"{path} is cut short (no final END)")
    if not rings or any(len(r) < 3 for r in rings): sys.exit(f"{path} has no boundary, or a ring under three points")
    for r in rings:
        if any(abs(a[0] - b[0]) > 180 for a, b in zip(r, r[1:] + r[:1])):
            sys.exit(f"{path} crosses the antimeridian, which covered_tiles does not handle")
    return rings


def densify(line, step=0.001):
    """The line with points every `step` degrees (about 100 m), so each segment's padded box,
    which tiles_for marks, hugs the line: a long diagonal boundary edge would otherwise mark
    every tile in its whole box, Manhattan included."""
    out = [line[0]]
    for a, b in zip(line, line[1:]):
        n = max(1, math.ceil(max(abs(b[0] - a[0]), abs(b[1] - a[1])) / step))
        out += [(a[0] + (b[0] - a[0]) * i / n, a[1] + (b[1] - a[1]) * i / n) for i in range(1, n + 1)]
    return out


def covered_tiles(rings, buffer_m=BUFFER_M):
    """Tiles that lie, with buffer_m around them, wholly inside the boundary: every way within
    30 m of a junction in one of them is in the extract, so a tile there with no file means no
    lanes. Returns {y: [(x0, x1), ...]} with inclusive runs."""
    edge = set()
    for r in rings:
        edge |= tiles_for(densify(r + r[:1]), buffer_m)
    segs = [(a, b) for r in rings for a, b in zip(r, r[1:] + r[:1])]
    lats = [p[1] for r in rings for p in r]; lons = [p[0] for r in rings for p in r]
    xs = range(math.floor(tx(min(lons))), math.floor(tx(max(lons))) + 1)
    keep = set()
    for y in range(math.floor(ty(max(lats))), math.floor(ty(min(lats))) + 1):
        lat = tile_lat(y + 0.5)
        # Where this row's centre line crosses the boundary; inside between odd and even.
        cross = sorted(a[0] + (lat - a[1]) * (b[0] - a[0]) / (b[1] - a[1])
                       for a, b in segs if (a[1] > lat) != (b[1] > lat))
        for x in xs:
            if (x, y) not in edge and bisect.bisect(cross, tile_lon(x + 0.5)) % 2 == 1:
                keep.add((x, y))
    return to_runs(keep)


def to_runs(tiles):
    """A set of (x, y) as {y: [(x0, x1), ...]}, inclusive runs."""
    rows = {}
    for x, y in tiles: rows.setdefault(y, []).append(x)
    out = {}
    for y, xs in rows.items():
        xs.sort(); runs = [[xs[0], xs[0]]]
        for x in xs[1:]:
            if x == runs[-1][1] + 1: runs[-1][1] = x
            else: runs.append([x, x])
        out[y] = [tuple(r) for r in runs]
    return out


def from_runs(runs):
    return {(x, int(y)) for y, rs in runs.items() for x0, x1 in rs for x in range(x0, x1 + 1)}


def merge_runs(a, b):
    return to_runs(from_runs(a) | from_runs(b))


def build_tiles(ways):
    tiles = {}
    for wid, tags, pts in ways:
        g = encode(pts)
        for key in tiles_for([(x / 1e7, y / 1e7) for x, y in pts]):
            tiles.setdefault(key, []).append({"id": wid, "t": tags, "g": g})
    return tiles


def write_tiles(tiles, out, generation):
    sizes = {}
    os.makedirs(f"{out}/lanes/v1/{generation}/14", exist_ok=True)
    for (X, Y), ws in tiles.items():
        d = f"{out}/lanes/v1/{generation}/14/{X}"; os.makedirs(d, exist_ok=True)
        body = json.dumps({"x": X, "y": Y, "w": sorted(ws, key=lambda w: w["id"])}, separators=(",", ":"), sort_keys=True)
        with open(f"{d}/{Y}.json", "w") as f: f.write(body)
        sizes[(X, Y)] = len(body)
    return sizes


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""): h.update(chunk)
    return h.hexdigest()


def extract_info(path, poly):
    import osmium
    reader = osmium.io.Reader(path, osmium.osm.osm_entity_bits.NOTHING)
    try: stamp = reader.header().get("osmosis_replication_timestamp")
    finally: reader.close()
    return {"file": os.path.basename(path), "timestamp": stamp or None, "sha256": sha256(path),
            "boundary_sha256": sha256(poly)}


def visible(path):
    return [f for f in os.listdir(path) if not f.startswith(".")]


def extract_name(src):
    """"new-york" for new-york-latest.osm.pbf, and for new-york.osm.pbf too."""
    return os.path.basename(src).split("-latest")[0].removesuffix(".osm.pbf")


def build(out, sources, now=None):
    if os.path.exists(out) and not os.path.isdir(out):
        sys.exit(f"{out} is a file, not a directory: build into a new directory")
    if os.path.exists(out) and visible(out):
        sys.exit(f"{out} is not empty: build into a new directory, so nothing from an old build survives")
    names = [extract_name(s) for s in sources]
    if len(set(names)) != len(names):
        sys.exit(f"two extracts share a name ({names}): each needs its own coverage file and boundary")
    polys = []
    for src in sources:
        poly = os.path.join(os.path.dirname(src), extract_name(src) + ".poly")
        if not os.path.exists(poly):
            sys.exit(f"no boundary file {poly}: get it from Geofabrik beside the extract")
        polys.append(poly)
    os.makedirs(out, exist_ok=True)
    stage = tempfile.mkdtemp(prefix=".staging-", dir=out)   # a dotfile: ignored by upload and by a rerun's check
    try:
        _build(out, stage, sources, names, polys, now)
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def stage_copy(src, stage):
    """A read-only copy of src in the staging directory, under its own name (osmium reads the
    format from it). Everything after reads only the copy, so an extract or boundary refreshed in
    place mid-build (a new download over the old file) cannot mix two snapshots: the hash and
    timestamp in the manifest are of the bytes scanned."""
    dst = os.path.join(stage, os.path.basename(src))
    shutil.copyfile(src, dst)
    os.chmod(dst, 0o444)
    return dst


def _build(out, stage, sources, names, polys, now):
    sources = [stage_copy(s, stage) for s in sources]
    polys = [stage_copy(p, stage) for p in polys]
    rings = [read_poly(p) for p in polys]     # every boundary checked before minutes of scanning
    infos = [extract_info(src, poly) for src, poly in zip(sources, polys)]
    stamps = [i["timestamp"] for i in infos]
    if len(sources) > 1 and (None in stamps or len(set(stamps)) > 1):
        # Extracts of one moment agree on every way they share. Of different moments, a border way
        # can differ or have lost its lanes in one of them, and nothing here could tell which; an
        # extract with no replication timestamp could be of any moment.
        sys.exit(f"the extracts are not all of one moment ({stamps}): download Geofabrik extracts, "
                 f"which carry their replication timestamp, on the same day")
    now = now or datetime.datetime.now(datetime.timezone.utc)
    generation = "g" + now.strftime("%Y%m%dT%H%M%SZ")
    ways, covered, uncover, manifest = {}, {}, set(), {"format": 2, "generation": generation, "sources": []}
    for src, name, ring, info in zip(sources, names, rings, infos):
        found, junctions, roads, skipped = scan(src)
        report = coverage(found, junctions, roads)
        report["skipped_incomplete_ways"] = skipped
        with open(f"{out}/coverage-{name}.json", "w") as f: json.dump(report, f, indent=1)
        print(name, json.dumps(report["junctions"]), f"{len(found)} tagged ways, {skipped} skipped", flush=True)
        # A way in two extracts (it crosses a border) should be the same way. If the copies
        # differ (extracts of different dates), the later one is written, and no tile near either
        # copy is called covered: a junction there may have lost its approach.
        conflicts = 0
        for w in found:
            old = ways.get(w[0])
            if old and old[1:] != w[1:]:
                conflicts += 1
                uncover |= tiles_for([(x / 1e7, y / 1e7) for x, y in old[2]]) | tiles_for([(x / 1e7, y / 1e7) for x, y in w[2]])
            ways[w[0]] = w
        if conflicts: print(f"warning: {conflicts} ways differ between {name} and an earlier extract; their tiles are not covered", flush=True)
        # A tagged way with a node missing could run anywhere inside the boundary, so an extract
        # with any is not taken as complete: its tiles are written but none is called covered.
        mine = covered_tiles(ring) if not skipped else {}
        if skipped: print(f"warning: {name} has {skipped} incomplete tagged ways; none of its tiles is covered", flush=True)
        covered = merge_runs(covered, mine)
        manifest["sources"].append({"name": name, **info, "tagged_ways": len(found),
                                    "skipped_incomplete_ways": skipped,
                                    "covered_tiles": len(from_runs(mine))})
    sizes = write_tiles(build_tiles(ways.values()), out, generation)
    covered = to_runs(from_runs(covered) - uncover)
    manifest["built"] = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    manifest["tiles"] = template(generation)
    manifest["tile_count"] = len(sizes)
    manifest["covered"] = {str(y): [list(r) for r in runs] for y, runs in sorted(covered.items())}
    manifest["populated"] = {str(y): [list(r) for r in runs] for y, runs in sorted(to_runs(set(sizes)).items())}
    with open(f"{out}/lanes/v1/manifest.json", "w") as f: json.dump(manifest, f, separators=(",", ":"))
    s = sorted(sizes.values())
    print(f"{generation}: {len(ways)} ways in {len(s)} tiles, {sum(s) / 1e6:.1f} MB, median {s[len(s) // 2] / 1e3:.1f} KB, "
          f"largest {s[-1] / 1e3:.1f} KB" if s else f"{generation}: no tiles", flush=True)


def local_tiles(out, generation):
    """(x, y) of every tile file on disk for this generation; dotfiles (.DS_Store) ignored."""
    root = f"{out}/lanes/v1/{generation}/14"
    if not os.path.isdir(root): return set()
    found = set()
    for x in visible(root):
        if not os.path.isdir(f"{root}/{x}"): continue
        for f in visible(f"{root}/{x}"):
            # Only the names upload will open (no leading zeros); anything else is "not listed".
            found.add((int(x), int(f[:-5])) if re.fullmatch(NUMBER, x) and re.fullmatch(NUMBER + r"\.json", f)
                      else (x, f))
    return found


def error_code(e):
    return ((getattr(e, "response", None) or {}).get("Error") or {}).get("Code")


def good_runs(runs):
    """{"y": [[x0, x1], ...]} with canonical row numbers, whole-number tile columns, x0 <= x1."""
    return isinstance(runs, dict) and all(
        isinstance(y, str) and re.fullmatch(NUMBER, y) and int(y) < N and isinstance(rs, list)
        and all(isinstance(r, list) and len(r) == 2 and all(type(v) is int for v in r) and 0 <= r[0] <= r[1] < N
                for r in rs)
        for y, rs in runs.items())


def good_sources(sources):
    return isinstance(sources, list) and all(
        isinstance(x, dict) and isinstance(x.get("name"), str)
        and isinstance(x.get("sha256"), str) and re.fullmatch(r"[0-9a-f]{64}", x["sha256"]) for x in sources)


def template(gen):
    return f"lanes/v1/{gen}/14/{{x}}/{{y}}.json"


def manifest_problem(m):
    """Why m is not a whole build manifest, or None. The build directory's and the live one are
    checked by this same test."""
    if not isinstance(m, dict): return "not an object"
    if type(m.get("format")) is not int or m["format"] != 2: return f"format {m.get('format')!r}, this tool writes 2"
    gen = m.get("generation")
    if not (isinstance(gen, str) and GENERATION.fullmatch(gen)): return "bad generation"
    if not (isinstance(m.get("built"), str) and STAMP.fullmatch(m["built"])): return "bad built"
    if m.get("tiles") != template(gen): return "tiles is not its generation's"
    for k in ("covered", "populated"):
        if not good_runs(m.get(k)): return f"bad {k}"
    if not (good_sources(m.get("sources")) and m["sources"]): return "bad sources list"
    if not (type(m.get("tile_count")) is int and m["tile_count"] == len(from_runs(m["populated"]))):
        return "tile_count is not the number of populated tiles"
    return None


def check_live(raw):
    """The live manifest, parsed and checked for the fields upload and prune rely on; None when
    there is none. Anything else stops the run before it writes anything."""
    if raw is None: return None
    try:
        live = json.loads(raw)
        problem = manifest_problem(live)
        if problem: raise ValueError(problem)
        if "published" in live and not (isinstance(live["published"], str) and STAMP.fullmatch(live["published"])):
            raise ValueError("bad published")
        retired = live.get("retired", [])
        if not isinstance(retired, list) or not all(
                isinstance(r, dict) and isinstance(r.get("generation"), str) and isinstance(r.get("retired"), str)
                and STAMP.fullmatch(r["retired"]) and r["generation"] != live["generation"] for r in retired):
            raise ValueError("bad retired list")
        return live
    except ValueError as e:
        sys.exit(f"the live lanes/v1/manifest.json is not a manifest ({e}). Delete that key, then upload the last "
                 f"good build directory: upload rebuilds the history from the bucket, so a later --prune stays safe.")


def generations(s3, bucket):
    """The generation folders in the bucket."""
    found, token = set(), None
    while True:
        kw = {"Bucket": bucket, "Prefix": "lanes/v1/", "Delimiter": "/"}
        if token: kw["ContinuationToken"] = token
        page = s3.list_objects_v2(**kw)
        for cp in page.get("CommonPrefixes", []):
            g = cp["Prefix"].split("/")[2]
            if GENERATION.fullmatch(g): found.add(g)
        if not page.get("IsTruncated"): break
        token = page["NextContinuationToken"]
    return found


def stamp_of(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


def history(live_gen, carried, gens, now, also=(), floor=None):
    """`retired` for a manifest whose generation is live_gen and that goes up at `now`: every
    other generation in `gens` (the bucket's, listed before `now` was taken), with when it
    stopped being live. That is the time `carried` records, or now for one it does not know, so a
    generation readers may hold is never pruned early, however the history was lost. Generations
    in `also` (the build being replaced, which may have no tiles and so no folder) stop being
    live now: never in `carried`, since a live manifest that lists its own generation is refused,
    so they get now like any generation it does not know. `floor`, set when the live manifest
    was put back by hand, is when it went up: its times may predate builds that were live since,
    so none counts as earlier."""
    stamp = stamp_of(now)
    known = {}
    for r in carried:     # a generation listed twice (a hand edit) keeps its latest time
        known[r["generation"]] = max(known.get(r["generation"], ""), r["retired"], floor or "")
    return sorted(({"generation": g, "retired": known.get(g, stamp)}
                   for g in set(gens) | set(also) if g != live_gen),
                  key=lambda r: (r["retired"], r["generation"]))


def manifest_body(manifest, now):
    return json.dumps({**manifest, "published": stamp_of(now)}, separators=(",", ":")).encode()


def with_history(manifest, carried, s3, bucket, clock, also=(), floor=None):
    """The manifest's body with its `retired` completed from the bucket. The time is taken after
    the listing, as late as it can be before the put, so however slow the listing, no generation
    is recorded as retired earlier than it was."""
    gens = generations(s3, bucket)
    t = clock()
    retired = history(manifest["generation"], carried, gens, t, also, floor)
    return retired, manifest_body({**manifest, "retired": retired}, t)


def landed(live, switched):
    """live's `retired`, with each time stamped as that manifest was written (equal to its
    `published`) counted from `switched`, when it actually landed (its LastModified): the put
    can land minutes after the stamp. Prune judges by this, and every manifest that takes over
    the history carries it, so the correction outlives the manifest that needed it."""
    return [{**r, "retired": max(r["retired"], switched)} if switched and r["retired"] == live.get("published") else r
            for r in live.get("retired", [])]


def published_as(body):
    return json.loads(body)


RECORD = "lanes/v1/.published"   # which put of the manifest upload last made, to spot one put back by hand


def put_manifest(s3, bucket, body, state):
    """Clears the record, puts the manifest, then records that put: its ETag and its server
    LastModified, so even a byte-identical put by hand (a new LastModified) is told apart. The
    record is cleared first and the run stops if that fails, so a stale record can never vouch
    for a manifest; a crash after the put leaves it cleared, which reads as put back by hand,
    the safe side.

    The put is conditional on the manifest this run read (If-Match its ETag, or If-None-Match
    when there was none), so a writer that skipped the lock is never overwritten unseen; and the
    manifest's head must then show the ETag the put returned, or the run stops before recording
    it. state["etag"] follows the manifest this run last read or put."""
    s3.put_object(Bucket=bucket, Key=RECORD, Body=b"{}", ContentType="application/json", CacheControl="no-store")
    cond = {"IfMatch": state["etag"]} if state["etag"] else {"IfNoneMatch": "*"}
    try:
        put = s3.put_object(Bucket=bucket, Key="lanes/v1/manifest.json", Body=body, ContentType="application/json",
                            CacheControl="public, max-age=3600", **cond)
    except Exception as e:
        if error_code(e) not in REFUSED: raise
        sys.exit("the live manifest changed since this run read it (a writer outside upload's lock); this build "
                 "was not made live. Check what is live, then run upload again.")
    h = s3.head_object(Bucket=bucket, Key="lanes/v1/manifest.json")
    if h["ETag"] != put["ETag"]:
        sys.exit(f"the manifest in the bucket (ETag {h['ETag']}) is not the one just put ({put['ETag']}): another "
                 f"writer put one straight after. Its put is not recorded; check what is live, then run upload again.")
    state["etag"] = h["ETag"]
    modified = stamp_of(h["LastModified"].astimezone(datetime.timezone.utc))
    s3.put_object(Bucket=bucket, Key=RECORD, ContentType="application/json", CacheControl="no-store",
                  Body=json.dumps({"etag": h["ETag"], "modified": modified}).encode())
    return modified


def read_object(s3, bucket, key):
    """(body, response) or (None, None) when the key does not exist; other errors are raised."""
    try:
        got = s3.get_object(Bucket=bucket, Key=key)
        return got["Body"].read(), got
    except Exception as e:
        if error_code(e) not in ("NoSuchKey", "404"): raise
        return None, None


def good_way(w):
    if not isinstance(w, dict): return False
    g = w.get("g")
    return (type(w.get("id")) is int and isinstance(w.get("t"), dict)
            and all(isinstance(k, str) and isinstance(v, str) for k, v in w["t"].items())
            and isinstance(g, list) and len(g) >= 4 and len(g) % 2 == 0
            and all(isinstance(n, int) and not isinstance(n, bool) for n in g))


def read_tiles(out, gen, on_disk):
    """Reads every tile file once: checks that it parses, names the tile its path names, and
    holds well-formed ways, and takes its (sha256, md5) from those same bytes. Every later put of
    the tile is held to that digest, so what was checked is what goes up."""
    digests = {}
    for x, y in sorted(on_disk):
        try:
            with open(f"{out}/lanes/v1/{gen}/14/{x}/{y}.json", "rb") as f: data = f.read()
            t = json.loads(data)
            if not isinstance(t, dict) or type(t.get("x")) is not int or type(t.get("y")) is not int \
                    or t["x"] != x or t["y"] != y: raise ValueError("wrong tile")
            if not isinstance(t.get("w"), list) or not all(good_way(w) for w in t["w"]): raise ValueError("bad ways")
        except (OSError, ValueError) as e:
            sys.exit(f"{out}: tile {x}/{y} is damaged ({e}). Rebuild rather than upload this.")
        digests[(x, y)] = (hashlib.sha256(data).hexdigest(), hashlib.md5(data).hexdigest())
    return digests


def check_local(out, manifest):
    """The build directory's manifest agrees with itself; returns its generation."""
    problem = manifest_problem(manifest)
    if problem:
        sys.exit(f"{out}/lanes/v1/manifest.json is not a whole build manifest ({problem}). Rebuild rather than upload this.")
    return manifest["generation"]


def identity(manifest):
    """What a reader or the fingerprint depends on in a manifest: the rest (source file names,
    way counts) is description."""
    return {**{k: manifest.get(k) for k in ("format", "generation", "built", "tiles", "tile_count", "covered", "populated")},
            "sources": [[x.get("sha256"), x.get("boundary_sha256")] for x in manifest.get("sources", [])]}


def fingerprint(manifest, digests):
    """What makes a build this build, whatever its id: its extracts and boundaries, its coverage,
    and every tile's bytes."""
    h = hashlib.sha256(json.dumps([identity(manifest)["sources"], manifest["covered"], manifest["populated"]],
                                  sort_keys=True).encode())
    for (x, y), (sha, _) in sorted(digests.items()):
        h.update(f"{x}/{y}:".encode() + bytes.fromhex(sha))
    return h.hexdigest()


def claim_key(gen):
    """Where the fingerprint of the build that holds an id lives. Outside the generation's folder,
    so prune never takes it: an id, once used, belongs to that build for good, and no other build
    can ever serve different bytes under a tile key some cache may still hold."""
    return f"lanes/v1/builds/{gen}.json"


REFUSED = ("PreconditionFailed", "412", "ConditionalRequestConflict", "409")   # a conditional put that lost


def reserve(s3, bucket, gen, fp):
    """Writes the claim only if there is none (a conditional put), so of two uploads racing for
    one unused id, one gets it and the other stops before writing a tile."""
    try:
        s3.put_object(Bucket=bucket, Key=claim_key(gen), Body=json.dumps({"fingerprint": fp}).encode(),
                      ContentType="application/json", CacheControl="no-store", IfNoneMatch="*")
    except Exception as e:
        if error_code(e) not in REFUSED: raise
        sys.exit(f"another upload claimed {gen} first; run again to see whether it is this build")


def remote_tiles(s3, bucket, gen):
    """{(x, y): ETag} for every tile of the generation in the bucket, under the exact key the app
    asks for (ASCII digits, no leading zeros): a key spelt any other way does not count."""
    found, token = {}, None
    while True:
        kw = {"Bucket": bucket, "Prefix": f"lanes/v1/{gen}/14/"}
        if token: kw["ContinuationToken"] = token
        page = s3.list_objects_v2(**kw)
        for o in page.get("Contents", []):
            m = re.fullmatch(rf"lanes/v1/{gen}/14/{NUMBER}/{NUMBER}\.json", o["Key"])
            if m: found[(int(m[1]), int(m[2]))] = o.get("ETag", "").strip('"')
        if not page.get("IsTruncated"): break
        token = page["NextContinuationToken"]
    return found


def connect():
    need = [k for k in ("R2_ACCOUNT", "R2_KEY_ID", "R2_SECRET", "R2_BUCKET") if not os.environ.get(k)]
    if need: sys.exit(f"set {', '.join(need)} (see ~/.kova-import/r2.env) before uploading")
    import boto3
    from botocore.config import Config
    # Checksums only where S3 requires them: boto3 1.36 began sending new default integrity
    # headers, which R2 did not accept at first.
    s3 = boto3.client("s3", endpoint_url=f"https://{os.environ['R2_ACCOUNT']}.r2.cloudflarestorage.com",
                      aws_access_key_id=os.environ["R2_KEY_ID"], aws_secret_access_key=os.environ["R2_SECRET"],
                      region_name="auto", config=Config(max_pool_connections=32, retries={"max_attempts": 8, "mode": "adaptive"},
                                                        request_checksum_calculation="when_required",
                                                        response_checksum_validation="when_required"))
    return s3, os.environ["R2_BUCKET"]


def read_build(out):
    """The build directory, checked whole: its manifest, its generation, its tiles and their
    digests, and its fingerprint. Stops on anything amiss, before the bucket is touched."""
    try:
        with open(f"{out}/lanes/v1/manifest.json") as f: manifest = json.load(f)
    except FileNotFoundError:
        sys.exit(f"{out} has no finished build (lanes/v1/manifest.json)")
    except ValueError:
        sys.exit(f"{out}/lanes/v1/manifest.json does not parse. Rebuild rather than upload this.")
    gen = check_local(out, manifest)
    on_disk, listed = local_tiles(out, gen), from_runs(manifest["populated"])
    if on_disk != listed:
        sys.exit(f"{out} does not match its manifest: {len(listed - on_disk)} tiles missing, "
                 f"{len(on_disk - listed)} not listed. Rebuild rather than upload this.")
    digests = read_tiles(out, gen, on_disk)
    return manifest, gen, digests, fingerprint(manifest, digests)


def as_landed(manifest, switched):
    """The manifest as prune and the next manifest must read it: its `retired` times stamped as it
    was written count from when it landed (see landed)."""
    return {**manifest, "retired": landed(manifest, switched)}


def read_live(s3, bucket):
    """(live manifest or None, floor, its ETag or None). The floor is set when the live manifest is not the very
    put upload last made (by ETag and LastModified): put back by hand, its `retired` times may
    predate builds that were live since, so none counts as earlier than its put."""
    raw, got = read_object(s3, bucket, "lanes/v1/manifest.json")
    live = check_live(raw)
    if not live: return None, None, (got or {}).get("ETag")
    modified = stamp_of(got["LastModified"].astimezone(datetime.timezone.utc))
    record, _ = read_object(s3, bucket, RECORD)
    try: last = json.loads(record) if record else {}
    except ValueError: last = {}
    floor = None
    if not isinstance(last, dict) or last.get("etag") is None or last.get("etag") != got.get("ETag") \
            or last.get("modified") != modified:
        floor = modified
        print("note: the live manifest is not the one upload last put; its history is not trusted", flush=True)
    return as_landed(live, modified), floor, got.get("ETag")


def resolve_claim(s3, bucket, gen, fp):
    """A generation id is a build time to the second, so two builds can share one. The bucket
    keeps, for good, the fingerprint of the build that first claimed it; any other build is
    refused before it writes a byte, whether the id is live, retired, pruned, or a partial upload.
    An unused id is claimed here."""
    claim, _ = read_object(s3, bucket, claim_key(gen))
    if claim is not None:
        try: theirs = json.loads(claim).get("fingerprint")
        except (ValueError, AttributeError): theirs = None
        if not (isinstance(theirs, str) and re.fullmatch(r"[0-9a-f]{64}", theirs)):
            sys.exit(f"the claim {claim_key(gen)} is damaged, so which build holds {gen} is unknown: rebuild to get "
                     f"a new id. (Deleting the claim lets this build take the id only if no file of {gen} is left in "
                     f"the bucket; with files there, upload refuses the id as unrecorded.)")
        if theirs != fp:
            sys.exit(f"the bucket already holds a different build with the id {gen}; rebuild to get a new id")
    elif gen in generations(s3, bucket):
        sys.exit(f"the bucket holds files of {gen} with no record of the build that wrote them; rebuild to get a new id")
    else:
        reserve(s3, bucket, gen, fp)


def repair_live(out, manifest, gen, digests, live, floor, prune, s3, bucket, clock, state):
    """This build holds the id (the claim says so) and is live. Puts back any tile that is not
    there under its exact key with this build's bytes (a single-part put's ETag is its MD5), and
    the build's manifest if the live one says otherwise (put back or edited by hand). With prune,
    or a manifest put back by hand, it completes the history and puts the manifest again if that
    changed it, so the record matches and the next run trusts it. Returns the live manifest."""
    remote = remote_tiles(s3, bucket, gen)
    missing = {t for t in digests if remote.get(t) != digests[t][1]}
    if missing:
        put_tiles(out, gen, missing, s3, bucket, digests)
        print(f"{gen} is live; put back {len(missing)} missing tiles", flush=True)
        wrong = sorted(t for t in missing if t in remote)
        if wrong:
            # Tiles are cached for a year as immutable: the bytes served before are still out there.
            print(f"{len(wrong)} of them were there with other bytes; purge these from the Cloudflare cache:", flush=True)
            for x, y in wrong: print(f"  lanes/v1/{gen}/14/{x}/{y}.json", flush=True)
    differs = identity(live) != identity(manifest)
    if not missing and not differs:
        print(f"{gen} is already live with every tile; nothing to upload", flush=True)
    if differs or prune or floor:
        retired, body = with_history(manifest if differs else live, live["retired"], s3, bucket, clock, floor=floor)
        if differs or retired != live["retired"] or floor:
            live = as_landed(published_as(body), put_manifest(s3, bucket, body, state))
            print(("the live manifest did not match the build; put the build's back" if differs else
                   f"recorded {len(retired)} earlier generations in the live manifest"), flush=True)
    return live


def publish_new(out, manifest, gen, digests, live, floor, s3, bucket, clock, state):
    """Every tile, then the manifest that makes this build live; its times (`published`, and when
    the build it replaces stopped being live) are taken as it goes up. Returns the live manifest."""
    import time
    t0 = time.time()
    dropped = {x["name"] for x in (live or {}).get("sources", [])} - {x["name"] for x in manifest["sources"]}
    if dropped: print(f"note: this build drops {sorted(dropped)}; the app will ask Overpass there", flush=True)
    put_tiles(out, gen, digests, s3, bucket, digests)
    _, body = with_history(manifest, live["retired"] if live else [], s3, bucket, clock,
                           also=[live["generation"]] if live else [], floor=floor)
    live = as_landed(published_as(body), put_manifest(s3, bucket, body, state))
    print(f"{gen} live: {len(digests)} tiles and the manifest in {time.time() - t0:.0f}s", flush=True)
    return live


LOCK = "lanes/v1/.lock"   # held by the one upload allowed to touch the bucket at a time


def take_lock(s3, bucket, clock):
    """Claims the bucket for this run with a conditional put, so no two uploads ever interleave:
    a rollback racing a publish could otherwise leave the other run's prune judging by a history
    that no longer says which build is live, and delete the live build's tiles. Returns this
    run's token."""
    import uuid
    token = uuid.uuid4().hex
    try:
        s3.put_object(Bucket=bucket, Key=LOCK, Body=json.dumps({"token": token, "since": stamp_of(clock())}).encode(),
                      ContentType="application/json", CacheControl="no-store", IfNoneMatch="*")
    except Exception as e:
        if error_code(e) not in REFUSED: raise
        held, _ = read_object(s3, bucket, LOCK)
        try: since = json.loads(held).get("since")
        except (TypeError, ValueError, AttributeError): since = None
        sys.exit(f"another upload holds {LOCK} (since {since or 'an unknown time'}). Wait for it. If none is "
                 f"running (a run killed mid-way), delete that key and run again.")
    return token


def release_lock(s3, bucket, token):
    """Deletes the lock only if it is still this run's (someone may have deleted a lock they took
    for stale and another run taken it since)."""
    held, _ = read_object(s3, bucket, LOCK)
    try: ours = held is not None and json.loads(held).get("token") == token
    except (ValueError, AttributeError): ours = False
    if ours: s3.delete_objects(Bucket=bucket, Delete={"Objects": [{"Key": LOCK}]})


def still_live(s3, bucket, etag):
    """Stops a prune if the live manifest is no longer the one this run read or put (by ETag):
    a writer that skipped the lock (a manifest put back by hand mid-run) changed what is live,
    and this run's history no longer says what readers hold. Checked before every batch of
    deletes."""
    try: now = s3.head_object(Bucket=bucket, Key="lanes/v1/manifest.json").get("ETag")
    except Exception as e:
        if error_code(e) not in ("NoSuchKey", "404", "NotFound"): raise
        now = None
    if now != etag:
        sys.exit("the live manifest changed during this run (a writer outside upload's lock); nothing more pruned. "
                 "Check what is live, then run upload again on that build.")


def prune_dry_run(gen, s3, bucket, clock):
    """What `upload --prune` of this build would delete, were it run now: the live manifest's
    history completed from the bucket in memory, with the live build retired now unless it is
    this one. Reads only: no lock, tile, manifest or record is written."""
    live, floor, _ = read_live(s3, bucket)
    t = clock()
    gens = generations(s3, bucket)
    if live is None:
        print(f"no live manifest: a prune would record all {len(gens)} generations as retired now and delete nothing", flush=True)
        return
    retired = history(gen, live["retired"], gens, t, floor=floor)   # the live build, if not this one, gets now
    prune_generations({"generation": gen, "retired": retired}, s3, bucket, t, dry_run=True)


def upload(out, prune, s3=None, bucket=None, now=None, rollback=False, clock=None, dry_run=False):
    """Every tile of the build, then the manifest that makes it live, then with prune the
    generations retired over KEEP_DAYS ago. The build directory is never written to. Times are
    taken from `clock` when the manifest actually goes up."""
    clock = clock or ((lambda: now) if now else (lambda: datetime.datetime.now(datetime.timezone.utc)))
    manifest, gen, digests, fp = read_build(out)
    if s3 is None: s3, bucket = connect()
    if dry_run:
        if not prune: sys.exit("--dry-run lists what --prune would delete: pass both")
        return prune_dry_run(gen, s3, bucket, clock)
    token = take_lock(s3, bucket, clock)
    try:
        locked_upload(out, prune, s3, bucket, rollback, clock, manifest, gen, digests, fp)
    finally:
        release_lock(s3, bucket, token)


def locked_upload(out, prune, s3, bucket, rollback, clock, manifest, gen, digests, fp):
    live, floor, etag = read_live(s3, bucket)
    state = {"etag": etag}
    # Generation ids are build times, so they sort by age.
    if live and live["generation"] > gen and not rollback:
        sys.exit(f"the live build ({live['generation']}) is newer than {gen}; pass --rollback to go back to it")
    resolve_claim(s3, bucket, gen, fp)
    if live and live["generation"] == gen:
        live = repair_live(out, manifest, gen, digests, live, floor, prune, s3, bucket, clock, state)
    else:
        live = publish_new(out, manifest, gen, digests, live, floor, s3, bucket, clock, state)
    if prune:
        prune_generations(live, s3, bucket, clock(), expect=state["etag"])


def put_tiles(out, gen, tiles, s3, bucket, digests):
    """Puts the tiles on 32 threads, WINDOW at a time: the first failure is raised, and stops the
    run within its window. Each is put only if its bytes are still the ones checked and
    fingerprinted, so what goes up is what the claim names."""
    import time
    from concurrent.futures import ThreadPoolExecutor
    t0 = time.time()
    def put(xy):
        key = f"lanes/v1/{gen}/14/{xy[0]}/{xy[1]}.json"
        with open(f"{out}/{key}", "rb") as f: data = f.read()
        if hashlib.sha256(data).hexdigest() != digests[xy][0]:
            raise SystemExit(f"{out}: tile {xy[0]}/{xy[1]} changed during the upload, and the manifest was not sent. "
                             f"Put the build directory back as it was (or rebuild) and run again.")
        s3.put_object(Bucket=bucket, Key=key, Body=data, ContentType="application/json",
                      CacheControl="public, max-age=31536000, immutable")
    keys = sorted(tiles)
    pool = ThreadPoolExecutor(32)
    try:
        for start in range(0, len(keys), WINDOW):
            list(pool.map(put, keys[start:start + WINDOW]))
            done = min(start + WINDOW, len(keys))
            if done // 5000 > start // 5000: print(f"uploaded {done} of {len(keys)}, {time.time() - t0:.0f}s", flush=True)
    finally:
        pool.shutdown(wait=True, cancel_futures=True)


def prune_generations(live, s3, bucket, now, expect=None, dry_run=False):
    """Deletes the tiles of generations retired more than KEEP_DAYS ago: only keys inside a
    generation's folder (lanes/v1/<generation>/...), never a key that merely starts with its name.
    `live` has just been completed from the bucket and its times corrected to when it landed (see
    landed), so a generation missing from its `retired` appeared since (an upload under way or
    interrupted): it is left for the next prune to record and age."""
    stamp = stamp_of(now - datetime.timedelta(days=KEEP_DAYS))
    retired = {r["generation"]: r["retired"] for r in live.get("retired", [])}
    stale, token = [], None
    while True:
        kw = {"Bucket": bucket, "Prefix": "lanes/v1/g"}
        if token: kw["ContinuationToken"] = token
        page = s3.list_objects_v2(**kw)
        for o in page.get("Contents", []):
            parts = o["Key"].split("/", 3)
            if len(parts) < 4 or not parts[3]: continue
            g = parts[2]
            if GENERATION.fullmatch(g) and g != live["generation"] and g in retired and retired[g] < stamp:
                stale.append(o["Key"])
        if not page.get("IsTruncated"): break
        token = page["NextContinuationToken"]
    if dry_run:
        by_gen = {}
        for k in stale: by_gen[k.split("/")[2]] = by_gen.get(k.split("/")[2], 0) + 1
        for g, n in sorted(by_gen.items()):
            print(f"would delete {n} files of {g} (retired {retired[g]})", flush=True)
        print(f"dry run: {len(stale)} files of {len(by_gen)} generations would be pruned; nothing deleted", flush=True)
        return
    failed = []
    for i in range(0, len(stale), 1000):
        if expect is not None: still_live(s3, bucket, expect)
        r = s3.delete_objects(Bucket=bucket, Delete={"Objects": [{"Key": k} for k in stale[i:i + 1000]]})
        failed += r.get("Errors", [])
    print(f"pruned {len(stale) - len(failed)} tiles of old generations", flush=True)
    if failed:
        sys.exit(f"{len(failed)} deletes failed, first: {failed[0].get('Key')} {failed[0].get('Code')}")


def check_r2(s3=None, bucket=None):
    """Proves the bucket refuses a second conditional put, which the claim relies on: writes a
    throwaway key with If-None-Match: *, tries again with other bytes, expects the refusal and the
    first bytes kept, and deletes the key."""
    import uuid
    if s3 is None: s3, bucket = connect()
    key = f"lanes/v1/.probe-{uuid.uuid4().hex}"
    put = lambda body: s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="text/plain",
                                     CacheControl="no-store", IfNoneMatch="*")
    try:
        put(b"first")
        try:
            put(b"second")
            ok = False
        except Exception as e:
            if error_code(e) not in REFUSED: raise
            ok = True
        kept = read_object(s3, bucket, key)[0] == b"first"
    finally:
        s3.delete_objects(Bucket=bucket, Delete={"Objects": [{"Key": key}]})
    if not (ok and kept):
        sys.exit("the bucket does NOT honour If-None-Match: * on put; two uploads racing for one id would not be "
                 "stopped. Upload from one machine at a time.")
    print("the bucket refuses a second conditional put: claims are atomic", flush=True)


def main(argv):
    p = argparse.ArgumentParser(description="OSM turn:lanes as zoom-14 tiles (see docs/LANE_TILES.md)")
    sub = p.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="tile one or more state extracts into a new, empty directory")
    b.add_argument("out"); b.add_argument("extracts", nargs="+", help="<state>-latest.osm.pbf, with <state>.poly beside it")
    u = sub.add_parser("upload", help="upload a finished build to R2 and make it live")
    u.add_argument("out"); u.add_argument("--prune", action="store_true",
                                          help=f"delete generations retired over {KEEP_DAYS} days ago")
    u.add_argument("--rollback", action="store_true", help="allow replacing a newer live build with this older one")
    u.add_argument("--dry-run", action="store_true",
                   help="with --prune: list the generations the prune would delete, and write nothing")
    sub.add_parser("check-r2", help="check that the R2 bucket refuses a second conditional put (run once per bucket)")
    a = p.parse_args(argv[1:])
    if a.cmd == "build": build(a.out, a.extracts)
    elif a.cmd == "check-r2": check_r2()
    else: upload(a.out, a.prune, rollback=a.rollback, dry_run=a.dry_run)


if __name__ == "__main__":
    main(sys.argv)
