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

Each build is a generation (its time and a random part): its tiles live under
lanes/v1/<generation>/14/ and never change.
lanes/v1/manifest.json names the live generation, the tiles its extracts cover in full
(`covered`) and the tiles that have a file (`populated`). Covered and not populated means no
tagged ways; not covered means this build says nothing. The manifest's `fresh_until` is when
readers stop trusting the build.

`build` writes into an empty directory only, and checks each extract's timestamp, header box
and boundary file before scanning. `upload` checks the directory against its manifest (files
and bytes), refuses a build near `fresh_until`, older than the live one, or much smaller, then
sends the tiles and swaps the manifest only if the live one is still the one it read. The
manifest records when each earlier generation stopped being live, and --prune deletes only
generations it records as retired over two days ago.

Coverage, written to out/coverage-<extract>.json: drivable roads and how much carries lanes,
by class; and traffic signal and motorway exit nodes near a tagged way's end (see the doc)."""
import argparse, bisect, datetime, hashlib, json, math, os, re, secrets, sys

Z = 14
N = 1 << Z
BUFFER_M = 40          # a way goes in every tile within this of it (the app's query is 30 m)
APPROACH_M = 25        # the app takes a way as the approach when its end is this close
NODE_M = 8             # ... and one of its nodes is this close
EARTH_M = 40_075_016.686
M_PER_DEG = 111_320
KEEP_DAYS = 2          # prune keeps a generation this long after it stops being live (manifest max-age is 1 h)
FRESH_DAYS = 45        # readers stop trusting a build this long after its oldest extract
SHRINK = 0.8           # upload stops when a state keeps under this share of its live ways or tiles
MIN_FRESH_DAYS = 7     # upload refuses a build with less trust left than this
GENERATION = re.compile(r"g\d{8}T\d{6}Z-[0-9a-f]{6}")
STAMP = "%Y-%m-%dT%H:%M:%SZ"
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
        # Near the antimeridian, a copy on the other side, so a neighbour across it is found.
        if abs(p[0]) > 179:
            q = (p[0] - 360 if p[0] > 0 else p[0] + 360, p[1])
            self.cells.setdefault(self.key(q), []).append((q, item))
    def near(self, p):
        """(point, item) pairs within r metres of p."""
        kx, ky = self.key(p)
        return [(q, it) for dx in (-1, 0, 1) for dy in (-1, 0, 1)
                for q, it in self.cells.get((kx + dx, ky + dy), ()) if metres(p, q) <= self.r]


def scan(path, seen=None):
    """One pass over an extract: the tagged ways, the junction nodes, road counts, and the
    tagged ways skipped for missing nodes, as the nodes they do have (a cut-short way would fake
    an approach end, so it is left out and the tiles around it are not called covered)."""
    import osmium
    ways, junctions = [], {"traffic_signals": [], "motorway_junction": []}
    roads = {c: [0, 0.0, 0, 0.0] for c in DRIVABLE}   # ways, km, ways with lanes, km with lanes
    skipped = []

    class H(osmium.SimpleHandler):
        # `seen`, when given, gets the id of every way read (tagged or not), so a newer extract
        # can override an older one's copy of a way it no longer tags.
        def node(self, n):
            kind = n.tags.get("highway")
            if kind in junctions and n.location.valid():
                junctions[kind].append((n.location.lon, n.location.lat))
        def way(self, w):
            if seen is not None: seen.add(w.id)
            tags = dict(w.tags)
            kept = lane_tags(tags)
            if not all(n.location.valid() for n in w.nodes):
                if kept: skipped.append([(n.lon, n.lat) for n in w.nodes if n.location.valid()])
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
    return ways, junctions, roads, skipped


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
    """A Geofabrik .poly file as [(ring, is_hole), ...], each ring a list of (lon, lat). A section
    whose name starts with "!" is a hole: a point is inside when it is in an outer ring and in no
    hole, whatever the rings' nesting or overlap."""
    rings, ring, hole, done = [], None, False, False
    with open(path) as f:
        lines = [l.strip() for l in f if l.strip()]
    for line in lines[1:]:
        if done:
            sys.exit(f"{path} has lines after its final END")
        if ring is None:
            if line == "END": done = True; continue
            ring, hole = [], line.startswith("!")
        elif line == "END":
            if len(ring) < 3: sys.exit(f"{path} has a ring of under three points")
            rings.append((ring, hole)); ring = None
        else:
            parts = line.split()
            try:
                if len(parts) != 2: raise ValueError
                lon, lat = float(parts[0]), float(parts[1])
                if not (math.isfinite(lon) and math.isfinite(lat) and -180 <= lon <= 180 and -90 <= lat <= 90):
                    raise ValueError
            except ValueError:
                sys.exit(f"{path}: not a coordinate line (two numbers, longitude then latitude): {line!r}")
            ring.append((lon, lat))
    if not done:
        sys.exit(f"{path} is cut short (no final END): a lost hole would read as covered")
    for r, _ in rings:
        if any(abs(a[0] - b[0]) > 180 for a, b in zip(r, r[1:] + r[:1])):
            sys.exit(f"{path} crosses the antimeridian, which covered_tiles does not handle")
    if not any(not h for _, h in rings):
        sys.exit(f"{path} has no outer ring")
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
    for r, _ in rings:
        edge |= tiles_for(densify(r + r[:1]), buffer_m)
    outer = [r for r, h in rings if not h]
    lats = [p[1] for r in outer for p in r]; lons = [p[0] for r in outer for p in r]
    xs = range(math.floor(tx(min(lons))), math.floor(tx(max(lons))) + 1)
    keep = set()
    for y in range(math.floor(ty(max(lats))), math.floor(ty(min(lats))) + 1):
        lat = tile_lat(y + 0.5)
        # Where this row's centre line crosses each ring; inside a ring between odd and even.
        cross = [(sorted(a[0] + (lat - a[1]) * (b[0] - a[0]) / (b[1] - a[1])
                         for a, b in zip(r, r[1:] + r[:1]) if (a[1] > lat) != (b[1] > lat)), h) for r, h in rings]
        for x in xs:
            if (x, y) in edge: continue
            lon = tile_lon(x + 0.5)
            within = [(bisect.bisect(c, lon) % 2 == 1, h) for c, h in cross]
            if any(i for i, h in within if not h) and not any(i for i, h in within if h):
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


def lane_coords(way):
    return [(x / 1e7, y / 1e7) for x, y in way[2]]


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
        body = json.dumps({"x": X, "y": Y, "w": sorted(ws, key=lambda w: w["id"])}, separators=(",", ":"))
        with open(f"{d}/{Y}.json", "w") as f: f.write(body)
        sizes[(X, Y)] = len(body)
    return sizes


def sha256(path):
    return digests(path)[0]


def digests(path):
    """(sha256, md5) of a file, in one read."""
    h, m = hashlib.sha256(), hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""): h.update(chunk); m.update(chunk)
    return h.hexdigest(), m.hexdigest()


def published_md5(path):
    """The md5 Geofabrik publishes beside the extract (`<file>.md5`, "<md5>  <name>"), or None."""
    try:
        with open(path + ".md5") as f:
            word = f.read().split()
    except FileNotFoundError:
        return None
    if not word or not re.fullmatch(r"[0-9a-f]{32}", word[0]):
        sys.exit(f"{path}.md5 is not an md5 file")
    return word[0]


def header_info(path):
    """The extract's replication timestamp (or None) and its header box (w, s, e, n) or None."""
    import osmium
    reader = osmium.io.Reader(path, osmium.osm.osm_entity_bits.NOTHING)
    try:
        header = reader.header()
        stamp = header.get("osmosis_replication_timestamp") or None
        box = header.box()
        box = (box.bottom_left.lon, box.bottom_left.lat, box.top_right.lon, box.top_right.lat) if box.valid() else None
    finally:
        reader.close()
    return stamp, box


def extract_info(path, poly):
    """What the manifest records about one extract, read before any scanning. Its replication
    timestamp is required (the data's age is what `fresh_until` rests on), and the boundary must
    lie inside the extract's own box, so a wrong extract under the right name is caught."""
    stamp, box = header_info(path)
    if stamp is None:
        sys.exit(f"{path} has no replication timestamp, so how old its data is is unknown")
    if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", stamp):
        sys.exit(f"{path}: replication timestamp {stamp!r} is not {STAMP}")
    try:
        datetime.datetime.strptime(stamp, STAMP)
    except ValueError:
        sys.exit(f"{path}: replication timestamp {stamp!r} is not {STAMP}")
    rings = read_poly(poly)
    if box:
        pts = [p for r, h in rings if not h for p in r]
        w, s_, e, n = min(p[0] for p in pts), min(p[1] for p in pts), max(p[0] for p in pts), max(p[1] for p in pts)
        # Geofabrik's boundary sits inside the data's box to within a few millionths of a degree.
        slack = 0.001
        if w < box[0] - slack or s_ < box[1] - slack or e > box[2] + slack or n > box[3] + slack:
            sys.exit(f"{poly} reaches outside {os.path.basename(path)}'s own box {box}: wrong extract or boundary?")
    # The file is the one Geofabrik published: its md5 matches the one they post beside it. A
    # header box alone cannot show that nothing was cut out of the middle.
    sha, md5 = digests(path)
    posted = published_md5(path)
    if posted and posted != md5:
        sys.exit(f"{path} does not match its published md5 ({posted}): damaged or not Geofabrik's file")
    return {"file": os.path.basename(path), "timestamp": stamp, "sha256": sha, "md5_checked": posted is not None,
            "boundary_sha256": sha256(poly), "header_box": list(box) if box else None}, rings


def read_tiles(out, generation, tiles):
    """{key: bytes} for the given tiles, read once: upload checks and sends these same bytes."""
    found = {}
    for x, y in sorted(tiles):
        key = f"lanes/v1/{generation}/14/{x}/{y}.json"
        with open(f"{out}/{key}", "rb") as f: found[key] = f.read()
    return found


def content_digest(bodies, manifest):
    """One sha256 over every tile's key and bytes, in key order, and every field of the manifest
    but `content_sha256` itself and `retired` (which upload adds): nothing a reader relies on
    (`covered`, `populated`, `tiles`, `fresh_until`, the sources) can change unnoticed."""
    h = hashlib.sha256()
    for key in sorted(bodies):
        h.update(key.encode() + b"\0" + bodies[key] + b"\0")
    meta = {k: v for k, v in manifest.items() if k not in ("content_sha256", "retired")}
    h.update(json.dumps(meta, sort_keys=True, separators=(",", ":")).encode())
    return h.hexdigest()


def inside_rings(p, rings):
    """Whether (lon, lat) is in an outer ring and in no hole."""
    def odd(r):
        c = False
        for a, b in zip(r, r[1:] + r[:1]):
            if (a[1] > p[1]) != (b[1] > p[1]) and p[0] < a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1]):
                c = not c
        return c
    return any(odd(r) for r, h in rings if not h) and not any(odd(r) for r, h in rings if h)


def visible(path):
    return [f for f in os.listdir(path) if not f.startswith(".")]


def build(out, sources, now=None):
    if os.path.exists(out) and visible(out):
        sys.exit(f"{out} is not empty: build into a new directory, so nothing from an old build survives")
    names = []
    for src in sources:
        named = re.fullmatch(r"([a-z0-9][a-z0-9-]*)-latest\.osm(\.pbf)?", os.path.basename(src))
        if not named:
            sys.exit(f"{src}: extracts are named <state>-latest.osm.pbf, as Geofabrik names them")
        names.append(named.group(1))
    if len(set(names)) != len(names):
        sys.exit(f"two extracts share a name ({names}): each needs its own coverage file and boundary")
    polys = []
    for src, name in zip(sources, names):
        poly = os.path.join(os.path.dirname(src), name + ".poly")
        if not os.path.exists(poly):
            sys.exit(f"no boundary file {poly}: get it from Geofabrik beside <state>-latest.osm.pbf")
        polys.append(poly)
    # Every extract's header and boundary are checked before the long scans start.
    infos = [extract_info(src, poly) for src, poly in zip(sources, polys)]
    now = now or datetime.datetime.now(datetime.timezone.utc)
    # The time, to the second, and a random part: two builds in one second still differ.
    generation = "g" + now.strftime("%Y%m%dT%H%M%SZ") + "-" + secrets.token_hex(3)
    os.makedirs(out, exist_ok=True)
    ways, covered, uncover, manifest = {}, {}, set(), {"format": 2, "generation": generation, "sources": []}
    # Oldest extract first, so a newer one's copy of a shared way (a way crossing a boundary)
    # replaces the older one's; extracts of one date keep the order given.
    order = sorted(range(len(sources)), key=lambda i: infos[i][0]["timestamp"])
    for i in order:
        src, name, (info, rings) = sources[i], names[i], infos[i]
        seen = set()
        found, junctions, roads, skipped = scan(src, seen)
        report = coverage(found, junctions, roads)
        report["skipped_incomplete_ways"] = len(skipped)
        with open(f"{out}/coverage-{name}.json", "w") as f: json.dump(report, f, indent=1)
        print(name, json.dumps(report["junctions"]), f"{len(found)} tagged ways, {len(skipped)} skipped", flush=True)
        # Where two extracts disagree about a shared way, neither copy can be trusted to be the
        # one that earned a tile its coverage, so the tiles around both are not covered.
        mine_ids = {w[0] for w in found}
        for w in found:
            old = ways.get(w[0])
            if old and old != w:
                uncover |= tiles_for(lane_coords(old)) | tiles_for(lane_coords(w))
            ways[w[0]] = w
        for wid in (seen - mine_ids) & ways.keys():
            uncover |= tiles_for(lane_coords(ways.pop(wid)))     # untagged in the newer extract
        # A way from an older extract with a node inside this one's boundary should be in this
        # one too, whole. If it is not here at all (deleted, split under new ids, or no longer a
        # road), the older copy is stale: dropped, and its tiles not covered.
        outer = [p for r, h in rings if not h for p in r]
        w0, s0, e0, n0 = min(p[0] for p in outer), min(p[1] for p in outer), max(p[0] for p in outer), max(p[1] for p in outer)
        for wid in [wid for wid in ways if wid not in seen]:
            pts = lane_coords(ways[wid])
            if any(w0 <= x <= e0 and s0 <= y <= n0 and inside_rings((x, y), rings) for x, y in pts):
                uncover |= tiles_for(lane_coords(ways.pop(wid)))
        # Not taken as complete, so no tile is covered: a tagged way with a node missing (it
        # could run anywhere), no box in the header to check the boundary against, or no tagged
        # way at all (a damaged or cropped extract looks like that).
        why = ("incomplete tagged ways" if skipped else "no box in its header" if not info["header_box"]
               else "no published md5 beside it" if not info["md5_checked"]
               else "no tagged ways" if not found else None)
        mine = covered_tiles(rings) if not why else {}
        if why: print(f"warning: {name} has {why}; none of its tiles is covered", flush=True)
        covered = merge_runs(covered, mine)
        manifest["sources"].append({"name": name, **info, "tagged_ways": len(found),
                                    "skipped_incomplete_ways": len(skipped), "_mine": from_runs(mine)})
    final = from_runs(covered) - uncover
    covered = to_runs(final)
    for src_info in manifest["sources"]:
        src_info["covered_tiles"] = len(src_info.pop("_mine") & final)     # after any uncovering
    sizes = write_tiles(build_tiles(ways.values()), out, generation)
    manifest["built"] = now.strftime(STAMP)
    # The data is as old as its oldest extract; a build is only trusted for FRESH_DAYS after it.
    oldest = min(s["timestamp"] for s in manifest["sources"])
    manifest["fresh_until"] = (datetime.datetime.strptime(oldest, STAMP) + datetime.timedelta(days=FRESH_DAYS)).strftime(STAMP)
    manifest["tiles"] = f"lanes/v1/{generation}/14/{{x}}/{{y}}.json"
    manifest["tile_count"] = len(sizes)
    manifest["covered"] = {str(y): [list(r) for r in runs] for y, runs in sorted(covered.items())}
    manifest["populated"] = {str(y): [list(r) for r in runs] for y, runs in sorted(to_runs(set(sizes)).items())}
    manifest["content_sha256"] = content_digest(read_tiles(out, generation, sizes), manifest)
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
        if not (os.path.isdir(f"{root}/{x}") and x.isdigit()): continue
        for f in visible(f"{root}/{x}"):
            if re.fullmatch(r"\d+\.json", f): found.add((int(x), int(f[:-5])))
    return found


def error_code(e):
    return ((getattr(e, "response", None) or {}).get("Error") or {}).get("Code")


def upload(out, prune, s3=None, bucket=None, now=None, rollback=False, allow_shrink=False):
    """Checks the build, sends every tile, then swaps the manifest that makes it live, and with
    prune deletes generations retired over KEEP_DAYS ago. Times come from the bucket's own
    clock (the Date of its responses), so a skewed laptop clock cannot shorten the two days;
    `now` (a time, or a function giving one) stands in when a response has no Date, as in tests."""
    fallback = now if callable(now) else (lambda: now) if now else (lambda: datetime.datetime.now(datetime.timezone.utc))
    try:
        with open(f"{out}/lanes/v1/manifest.json") as f: manifest = json.load(f)
    except FileNotFoundError:
        sys.exit(f"{out} has no finished build (lanes/v1/manifest.json)")
    gen = manifest["generation"]
    # 1. The build on disk is the build that was made: the same files and the same bytes, read
    # once here and sent as read.
    on_disk, listed = local_tiles(out, gen), from_runs(manifest["populated"])
    if on_disk != listed:
        sys.exit(f"{out} does not match its manifest: {len(listed - on_disk)} tiles missing, "
                 f"{len(on_disk - listed)} not listed. Rebuild rather than upload this.")
    bodies = read_tiles(out, gen, on_disk)
    if content_digest(bodies, manifest) != manifest.get("content_sha256"):
        sys.exit(f"{out}'s tiles or manifest have changed since they were built. Rebuild rather than upload this.")
    if s3 is None:
        import boto3
        from botocore.config import Config
        s3 = boto3.client("s3", endpoint_url=f"https://{os.environ['R2_ACCOUNT']}.r2.cloudflarestorage.com",
                          aws_access_key_id=os.environ["R2_KEY_ID"], aws_secret_access_key=os.environ["R2_SECRET"],
                          region_name="auto", config=Config(max_pool_connections=32, retries={"max_attempts": 8, "mode": "adaptive"}))
        bucket = os.environ["R2_BUCKET"]
    # 2. What is live now, and its version, so the swap below only replaces exactly that.
    live, etag, said = read_live(s3, bucket)
    clock = lambda: said or fallback()
    had_live = live is not None
    if live and live["generation"] == gen:
        print(f"{gen} is already live; nothing to upload", flush=True)
    else:
        left = datetime.datetime.strptime(manifest["fresh_until"], STAMP).replace(tzinfo=datetime.timezone.utc) - clock()
        if left < datetime.timedelta(days=MIN_FRESH_DAYS):
            sys.exit(f"this build is trusted until {manifest['fresh_until']}, under {MIN_FRESH_DAYS} days away: "
                     "rebuild from current extracts")
        # A generation once retired never goes live again: prune may already be deleting it.
        if any(r["generation"] == gen for r in (live or {}).get("retired", [])):
            sys.exit(f"{gen} was live before and has been retired, so its tiles may be pruned. To go back to "
                     "that data, build it again (a new generation) and upload that with --rollback")
        if live and not rollback: check_older(live, manifest)
        # 3. Not much smaller than what it replaces.
        if live and not allow_shrink: check_shrink(live, manifest)
        dropped = {s["name"] for s in (live or {}).get("sources", [])} - {s["name"] for s in manifest["sources"]}
        if dropped: print(f"note: this build drops {sorted(dropped)}; the app will ask Overpass there", flush=True)
        moved = [s["name"] for s in manifest["sources"] for t in (live or {}).get("sources", [])
                 if s["name"] == t["name"] and t.get("boundary_sha256") not in (None, s["boundary_sha256"])]
        if moved: print(f"note: the boundary of {moved} changed since the live build; check it is the right one", flush=True)
        blank = [x["name"] for x in manifest["sources"] if not x.get("covered_tiles")]
        if blank: print(f"note: {blank} cover no tiles in this build; the app will ask Overpass there", flush=True)
        # 4. The tiles, under their own generation, where nothing reads them yet.
        tiles_at = publish_tiles(bodies, gen, s3, bucket)
        # 5. The manifest, swapped only if the live one is still the one read in step 2. The
        # replaced generation is stamped retired by the bucket's clock, read again just before
        # the swap, and corrected after it if the swap's own Date is later. Without a bucket time
        # the stamp is the local clock and marked so, and prune never goes by it. Every entry is
        # kept, so a retired generation can never be taken for a new one.
        again, again_etag, again_at = read_live(s3, bucket)
        if (again or {}).get("generation") != (live or {}).get("generation") or (live and again_etag != etag):
            if again and again["generation"] == gen:
                again_at = None                                  # ours already: a retry, handled below
            else:
                sys.exit("the live manifest changed during this upload (another publisher?): nothing switched; "
                         f"{gen}'s tiles are up but not live. Check what is live, then upload again")
        bucket_at = again_at or tiles_at or said
        retired = list((live or {}).get("retired", []))
        def with_stamp(at, clock):
            entries = retired + ([{"generation": live["generation"], "retired": at.strftime(STAMP), "clock": clock}] if live else [])
            return dict(manifest, retired=entries)
        body = with_stamp(bucket_at or fallback(), "bucket" if bucket_at else "local")
        cond = {"IfMatch": etag} if had_live else {"IfNoneMatch": "*"}
        try:
            sent = s3.put_object(Bucket=bucket, Key="lanes/v1/manifest.json", Body=json.dumps(body, separators=(",", ":")).encode(),
                                 ContentType="application/json", CacheControl="public, max-age=3600", **cond)
            swapped_at = server_time(sent)
            # Stalled between that read and the swap: the generation stopped being live later than
            # stamped, so the stamp moves to the swap's own time.
            if live and swapped_at and bucket_at and swapped_at - bucket_at > datetime.timedelta(minutes=5):
                body = with_stamp(swapped_at, "bucket")
                try:
                    s3.put_object(Bucket=bucket, Key="lanes/v1/manifest.json", Body=json.dumps(body, separators=(",", ":")).encode(),
                                  ContentType="application/json", CacheControl="public, max-age=3600", IfMatch=sent.get("ETag"))
                except Exception as e:
                    if error_code(e) not in ("PreconditionFailed", "412", "ConditionalRequestConflict"): raise
                    print("note: could not correct the retirement stamp (the manifest changed); prune by hand", flush=True)
        except Exception as e:
            if error_code(e) not in ("PreconditionFailed", "412", "ConditionalRequestConflict"): raise
            # A retried put can meet its own earlier success: look before calling it a lost race.
            now_live, _, _ = read_live(s3, bucket)
            if not (now_live and now_live["generation"] == gen):
                sys.exit("the live manifest changed during this upload (another publisher?): nothing switched; "
                         f"{gen}'s tiles are up but not live. Check what is live, then upload again")
            body = now_live
        print(f"{gen} live", flush=True)
        live = body
    if prune:
        if not had_live:
            # Without the manifest that was live, nothing says which generation readers are on.
            print("not pruning: there was no live manifest before this upload, so the generation "
                  "readers may still hold is unknown; prune on the next upload", flush=True)
            return
        prune_generations(live, s3, bucket)


def server_time(response):
    """The bucket's clock, from a response's Date header, or None."""
    try:
        date = response["ResponseMetadata"]["HTTPHeaders"]["date"]
    except (KeyError, TypeError):
        return None
    from email.utils import parsedate_to_datetime
    try:
        return parsedate_to_datetime(date).astimezone(datetime.timezone.utc)
    except (TypeError, ValueError):
        return None


def read_live(s3, bucket):
    """The live manifest, its ETag and the bucket's time, or None for the first two when there is
    none. Any other failure to read it raises: an error is not the same as no live build."""
    try:
        got = s3.get_object(Bucket=bucket, Key="lanes/v1/manifest.json")
    except Exception as e:
        if error_code(e) not in ("NoSuchKey", "404"): raise
        return None, None, server_time(getattr(e, "response", None))
    try:
        live = json.loads(got["Body"].read())
        check_manifest(live)
    except (ValueError, AttributeError, TypeError) as e:
        sys.exit(f"the live lanes/v1/manifest.json is not a manifest ({e}); fix or remove it by hand first")
    return live, got.get("ETag"), server_time(got)


def check_manifest(m):
    """Raises ValueError unless m looks like a manifest this tool wrote: format 2, a generation
    id, a list of named sources, and well-formed `retired` entries."""
    if not isinstance(m, dict) or m.get("format") != 2: raise ValueError("not format 2")
    if not isinstance(m.get("generation"), str) or not re.fullmatch(r"g\d{8}T\d{6}Z(-[0-9a-f]{6})?", m["generation"]):
        raise ValueError("no generation id")
    if not isinstance(m.get("sources"), list) or not all(isinstance(x, dict) and isinstance(x.get("name"), str) for x in m["sources"]):
        raise ValueError("no sources")
    for r in m.get("retired", []):
        if not (isinstance(r, dict) and isinstance(r.get("generation"), str) and isinstance(r.get("retired"), str)
                and re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", r["retired"]) and r.get("clock") in ("bucket", "local")):
            raise ValueError(f"bad retired entry {r!r}")


def check_older(live, manifest):
    """Going back needs --rollback: to an older build, or to older data for any state."""
    if live.get("built", "") > manifest["built"]:
        sys.exit(f"the live build ({live['generation']}) is newer than {manifest['generation']}; pass --rollback to go back to it")
    was = {s["name"]: s.get("timestamp") for s in live.get("sources", [])}
    older = [f"{s['name']} {s['timestamp']} < {was[s['name']]}" for s in manifest["sources"]
             if isinstance(was.get(s["name"]), str) and s["timestamp"] < was[s["name"]]]
    if older:
        sys.exit(f"this build has older data than the live one ({'; '.join(older)}); pass --rollback if that is meant")


def check_shrink(live, manifest):
    """Stops an upload where a state keeps under 80% of its live ways, or the build under 80% of
    the live tile count: a damaged or wrong extract under the right name still marks its whole
    state covered, which the app would read as "no lanes" everywhere."""
    was = {s["name"]: s.get("tagged_ways") for s in live.get("sources", [])}
    shrunk = [f"{s['name']} {was[s['name']]} -> {s['tagged_ways']} ways" for s in manifest["sources"]
              if isinstance(was.get(s["name"]), int) and s["tagged_ways"] < SHRINK * was[s["name"]]]
    if isinstance(live.get("tile_count"), int) and manifest["tile_count"] < SHRINK * live["tile_count"]:
        shrunk.append(f"tiles {live['tile_count']} -> {manifest['tile_count']}")
    if shrunk:
        sys.exit(f"this build is much smaller than the live one ({'; '.join(shrunk)}); "
                 "check the extracts, or pass --allow-shrink if that is right")


def publish_tiles(bodies, gen, s3, bucket):
    """Every tile's bytes, 32 at a time; the first failure stops the rest and raises. Returns the
    latest bucket time any put reported (its Date header), or None."""
    import threading, time
    from concurrent.futures import ThreadPoolExecutor, as_completed
    t0, stop = time.time(), threading.Event()
    def put(key):
        # Once one put has failed, the ones still queued send nothing.
        if stop.is_set(): return None
        try:
            try:
                # Create-only: a tile, once up, is never overwritten.
                return s3.put_object(Bucket=bucket, Key=key, Body=bodies[key], ContentType="application/json",
                                     CacheControl="public, max-age=31536000, immutable", IfNoneMatch="*")
            except Exception as e:
                if error_code(e) not in ("PreconditionFailed", "412", "ConditionalRequestConflict"): raise
                # Already there: fine only if it is this very tile (a retry of this build).
                got = s3.get_object(Bucket=bucket, Key=key)
                if got["Body"].read() != bodies[key]:
                    raise RuntimeError(f"{key} is already in the bucket with other bytes: two builds share "
                                       f"generation {gen}? Nothing switched; rebuild") from e
                return got
        except BaseException:
            stop.set()
            raise
    pool, latest = ThreadPoolExecutor(32), None
    try:
        for i, done in enumerate(as_completed([pool.submit(put, k) for k in sorted(bodies)]), 1):
            at = server_time(done.result())
            if at and (latest is None or at > latest): latest = at
            if i % 5000 == 0: print(f"uploaded {i} of {len(bodies)}, {time.time() - t0:.0f}s", flush=True)
    except BaseException:
        pool.shutdown(wait=True, cancel_futures=True)
        raise
    pool.shutdown()
    print(f"uploaded {len(bodies)} tiles of {gen} in {time.time() - t0:.0f}s", flush=True)
    return latest


def prune_generations(live, s3, bucket):
    """Deletes the tiles of generations the `retired` list says stopped being live over
    KEEP_DAYS ago. A generation it does not know (one that never went live, or one from before a
    manifest was lost) is never deleted, only counted. The live manifest is read again just
    before deleting, and nothing is deleted if it is no longer the one this run made live."""
    _, _, said = read_live(s3, bucket)                    # for the bucket's clock
    if not said:
        print("not pruning: the bucket gave no time (Date header), and the local clock is not "
              "trusted for this", flush=True)
        return
    stamp = (said - datetime.timedelta(days=KEEP_DAYS)).strftime(STAMP)
    # Only stamps taken by the bucket's clock count; a local-clock stamp could be early.
    retired = {r["generation"]: r["retired"] for r in live.get("retired", []) if r.get("clock") == "bucket"}
    local = {r["generation"] for r in live.get("retired", []) if r.get("clock") != "bucket"}
    stale, unknown, token = [], set(), None
    while True:
        kw = {"Bucket": bucket, "Prefix": "lanes/v1/g"}
        if token: kw["ContinuationToken"] = token
        page = s3.list_objects_v2(**kw)
        for o in page.get("Contents", []):
            g = o["Key"].split("/")[2]
            if not GENERATION.fullmatch(g) and not re.fullmatch(r"g\d{8}T\d{6}Z", g): continue
            if g == live["generation"]: continue
            if g in retired:
                if retired[g] < stamp: stale.append(o["Key"])
            elif g not in local:
                unknown.add(g)
        if not page.get("IsTruncated"): break
        token = page["NextContinuationToken"]
    if unknown:
        print(f"left {len(unknown)} generations no manifest records as retired (failed uploads?): "
              f"{sorted(unknown)[:5]}; delete them by hand once sure no reader holds them", flush=True)
    if local:
        print(f"left {len(local)} retired generations stamped by the local clock: {sorted(local)[:5]}; "
              "delete them by hand two days after their swap", flush=True)
    now_live, _, _ = read_live(s3, bucket)
    if not now_live or now_live["generation"] != live["generation"]:
        sys.exit("the live manifest changed before pruning (another publisher?); nothing deleted")
    failed = []
    for i in range(0, len(stale), 1000):
        r = s3.delete_objects(Bucket=bucket, Delete={"Objects": [{"Key": k} for k in stale[i:i + 1000]]})
        failed += r.get("Errors", [])
    print(f"pruned {len(stale) - len(failed)} tiles of old generations", flush=True)
    if failed:
        sys.exit(f"{len(failed)} deletes failed, first: {failed[0].get('Key')} {failed[0].get('Code')}")


def main(argv):
    p = argparse.ArgumentParser(description="OSM turn:lanes as zoom-14 tiles (see docs/LANE_TILES.md)")
    sub = p.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build", help="tile one or more state extracts into a new, empty directory")
    b.add_argument("out"); b.add_argument("extracts", nargs="+", help="<state>-latest.osm.pbf, with <state>.poly beside it")
    u = sub.add_parser("upload", help="upload a finished build to R2 and make it live")
    u.add_argument("out"); u.add_argument("--prune", action="store_true",
                                          help=f"delete generations retired over {KEEP_DAYS} days ago")
    u.add_argument("--rollback", action="store_true", help="allow replacing a newer live build with this older one")
    u.add_argument("--allow-shrink", action="store_true",
                   help=f"allow a state to keep under {round(SHRINK * 100)} percent of its live ways, or the build "
                        f"under {round(SHRINK * 100)} percent of the live tile count")
    a = p.parse_args(argv[1:])
    if a.cmd == "build": build(a.out, a.extracts)
    else: upload(a.out, a.prune, rollback=a.rollback, allow_shrink=a.allow_shrink)


if __name__ == "__main__":
    main(sys.argv)
