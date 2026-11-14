"""Where the trees are, for the 3D map: one small bitmap per zoom-14 map tile.

    python3 supabase/imports/tree_cover.py fetch  WORK_DIR <west> <south> <east> <north>   # roads, buildings, water, once
    KOVA_IMPORT_TOKEN=... python3 supabase/imports/tree_cover.py load WORK_DIR <west> <south> <east> <north>
    python3 supabase/imports/tree_cover.py preview WORK_DIR <lon> <lat> out.png  # one tile block, to look at

Run from the repo root (reads Secrets.xcconfig for the project URL).
Needs `pip install duckdb rasterio numpy` (and pillow for `preview`).

Mapbox draws a 3D tree only where OpenStreetMap has a single mapped tree, which in Florida is
almost nowhere: a hammock, a pine flatwood or a leafy subdivision is a flat green field. The
European Space Agency's WorldCover map (10 m, read from satellite images) marks every patch of
tree cover on Earth, so the app can stand trees up wherever there really are some.

What a tile holds: 256 x 256 cells (about 8.5 m each in Florida), row 0 at the north edge, one
bit per cell, most significant bit first: 1 = trees here. A cell is trees when WorldCover says
"tree cover" or "mangroves" AND it is clear of every road, railway, building and mapped water
(Overture Maps), so a tree never stands in a street, pokes through a roof or grows out of a
lake: roads are cleared about 8 m either side (16 m for main roads), buildings by their
bounding box plus one cell, and lakes, ponds, rivers and the sea by their outline plus 10 m.
The bitmap is raw-deflated and base64-encoded into public.tree_cover_tiles.mask; tiles with no
trees have no row. `load` widens its box to whole blocks of 48 x 48 tiles.

Rows go in through public.tmp_import_tree_cover, a token-guarded function that exists only
while importing:

    create function public.tmp_import_tree_cover(p_token text, p_rows jsonb) returns integer
    language plpgsql security definer set search_path = public, extensions as $$
    declare n integer; begin
      if encode(digest(p_token, 'sha256'), 'hex') <> '<sha256 of the token>' then raise exception 'not allowed'; end if;
      insert into public.tree_cover_tiles (x, y, mask)
      select (r->>'x')::int, (r->>'y')::int, r->>'m' from jsonb_array_elements(p_rows) r
      on conflict (x, y) do update set mask = excluded.mask, updated_at = now();
      get diagnostics n = row_count; return n; end $$;
    grant execute on function public.tmp_import_tree_cover(text, jsonb) to anon;

Drop it when done. Data: ESA WorldCover 2021 v200 (CC BY 4.0, "© ESA WorldCover project 2021 /
Contains modified Copernicus Sentinel data") and Overture Maps Foundation (ODbL / CDLA)."""
import base64, json, math, os, re, struct, sys, time, urllib.request, zlib
import numpy as np

Z, CELLS, BLOCK = 14, 256, 48
N = 1 << Z
RES = 1 / 12000                      # WorldCover pixel, degrees
RELEASE = os.environ.get("OVERTURE_RELEASE", "2026-10-21.0")
MAJOR = ("motorway", "trunk", "primary", "secondary")
SKIP = ("footway", "path", "steps", "pedestrian", "cycleway", "bridleway", "sidewalk", "crosswalk", "track")
TREES = (10, 95)                     # WorldCover classes: tree cover, mangroves

def lon_of(x): return x / N * 360 - 180
def lat_of(y): return math.degrees(math.atan(math.sinh(math.pi * (1 - 2 * y / N))))
def tx(lon): return int((lon + 180) / 360 * N)
def ty(lat): return int((1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * N)

def fetch(work):
    import duckdb
    db = duckdb.connect(f"{work}/ground.duckdb")
    db.execute("install httpfs; load httpfs; install spatial; load spatial; set s3_region='us-west-2';"
               f"set memory_limit='3GB'; set temp_directory='{work}/ducktmp'; set preserve_insertion_order=false;")
    src = f"s3://overturemaps-us-west-2/release/{RELEASE}/theme="
    west, south, east, north = map(float, sys.argv[3:7])
    box = f"bbox.xmin > {west} and bbox.xmax < {east} and bbox.ymin > {south} and bbox.ymax < {north}"
    db.execute(f"""create or replace table buildings as
        select bbox.xmin::float x0, bbox.ymin::float y0, bbox.xmax::float x1, bbox.ymax::float y1
        from read_parquet('{src}buildings/type=building/*') where {box}""")
    db.execute(f"""create or replace table roads as
        select bbox.xmin::float x0, bbox.ymin::float y0, bbox.xmax::float x1, bbox.ymax::float y1,
               coalesce(class, '') in {MAJOR} or subtype = 'rail' major, ST_AsWKB(geometry)::blob g
        from read_parquet('{src}transportation/type=segment/*')
        where {box} and subtype in ('road', 'rail') and (class is null or class not in {SKIP})""")
    wbox = f"bbox.xmax > {west} and bbox.xmin < {east} and bbox.ymax > {south} and bbox.ymin < {north}"
    db.execute(f"""create or replace table water as
        select bbox.xmin::float x0, bbox.ymin::float y0, bbox.xmax::float x1, bbox.ymax::float y1, ST_AsGeoJSON(geometry) g
        from read_parquet('{src}base/type=water/*')
        where {wbox} and ST_GeometryType(geometry) in ('POLYGON', 'MULTIPOLYGON') and bbox.xmax - bbox.xmin < 3""")
    print(db.execute("select (select count(*) from buildings), (select count(*) from roads), (select count(*) from water)").fetchone())

_open = {}
def worldcover(west, south, east, north):
    """Tree pixels for a box, row 0 at `north`, as a bool array on WorldCover's own grid."""
    import rasterio
    from rasterio.windows import Window
    c0, c1 = round((west + 180) / RES), round((east + 180) / RES)
    r0, r1 = round((90 - north) / RES), round((90 - south) / RES)
    out = np.zeros((r1 - r0, c1 - c0), dtype=bool)
    for la in range(int(math.floor(south / 3)) * 3, int(math.floor(north / 3)) * 3 + 3, 3):
        for lo in range(int(math.floor(west / 3)) * 3, int(math.floor(east / 3)) * 3 + 3, 3):
            name = f"{'N' if la >= 0 else 'S'}{abs(la):02d}{'E' if lo >= 0 else 'W'}{abs(lo):03d}"
            if name not in _open:
                url = f"/vsicurl/https://esa-worldcover.s3.eu-central-1.amazonaws.com/v200/2021/map/ESA_WorldCover_10m_2021_v200_{name}_Map.tif"
                try: _open[name] = rasterio.open(url)
                except Exception: _open[name] = None           # open sea: no file
            ds = _open[name]
            if ds is None: continue
            fc0, fr0 = round((lo + 180) / RES), round((90 - (la + 3)) / RES)   # file's corner on the world grid
            a0, a1 = max(c0, fc0), min(c1, fc0 + 36000)
            b0, b1 = max(r0, fr0), min(r1, fr0 + 36000)
            if a0 >= a1 or b0 >= b1: continue
            for attempt in range(5):
                try:
                    part = ds.read(1, window=Window(a0 - fc0, b0 - fr0, a1 - a0, b1 - b0)); break
                except Exception:
                    if attempt == 4: raise
                    time.sleep(5 + attempt * 10)
            out[b0 - r0:b1 - r0, a0 - c0:a1 - c0] = np.isin(part, TREES)
    return out

def spread(mask, n):
    """Grows every set pixel by n pixels in all eight directions."""
    for _ in range(n):
        grown = mask.copy()
        grown[1:, :] |= mask[:-1, :]; grown[:-1, :] |= mask[1:, :]
        grown[:, 1:] |= mask[:, :-1]; grown[:, :-1] |= mask[:, 1:]
        grown[1:, 1:] |= mask[:-1, :-1]; grown[:-1, :-1] |= mask[1:, 1:]
        grown[1:, :-1] |= mask[:-1, 1:]; grown[:-1, 1:] |= mask[1:, :-1]
        mask = grown
    return mask

def lines(blob):
    """The coordinate arrays of a WKB LineString or MultiLineString."""
    def one(off):
        order = "<" if blob[off] == 1 else ">"
        kind, = struct.unpack_from(order + "I", blob, off + 1)
        if kind % 1000 == 2:
            n, = struct.unpack_from(order + "I", blob, off + 5)
            return [np.frombuffer(blob, dtype=order + "f8", count=n * 2, offset=off + 9).reshape(n, 2)], off + 9 + n * 16
        if kind % 1000 == 5:
            n, = struct.unpack_from(order + "I", blob, off + 5)
            got, off = [], off + 9
            for _ in range(n):
                part, off = one(off); got += part
            return got, off
        return [], len(blob)
    return one(0)[0]

def block_tiles(db, bx, by):
    """Yields (x, y, mask bytes) for the tiles with trees in block (bx, by)."""
    x0, y0 = bx * BLOCK, by * BLOCK
    west, east = lon_of(x0), lon_of(x0 + BLOCK)
    north, south = lat_of(y0), lat_of(y0 + BLOCK)
    pad = 4 * RES
    gw, gn = math.floor((west - pad + 180) / RES) * RES - 180, 90 - math.floor((90 - north - pad) / RES) * RES
    ge, gs = gw + math.ceil((east - west + 2 * pad) / RES) * RES, gn - math.ceil((north - south + 2 * pad) / RES) * RES
    trees = worldcover(gw, gs, ge, gn)
    if not trees.any(): return
    rows, cols = trees.shape
    box = f"x1 > {gw} and x0 < {ge} and y1 > {gs} and y0 < {gn}"

    minor, major = np.zeros_like(trees), np.zeros_like(trees)
    cur = db.execute(f"select major, g from roads where {box}")
    while True:
        got = cur.fetchmany(50000)
        if not got: break
        for is_major, blob in got:
            for pts in lines(bytes(blob)):
                if len(pts) < 2: continue
                seg = np.diff(pts, axis=0)
                steps = np.maximum(np.ceil(np.hypot(seg[:, 0], seg[:, 1]) / (RES * 0.6)).astype(int), 1)
                idx = np.repeat(np.arange(len(seg)), steps)
                frac = np.concatenate([np.arange(s) / s for s in steps])
                p = pts[idx] + seg[idx] * frac[:, None]
                c = ((p[:, 0] - gw) / RES).astype(int); r = ((gn - p[:, 1]) / RES).astype(int)
                ok = (c >= 0) & (c < cols) & (r >= 0) & (r < rows)
                (major if is_major else minor)[r[ok], c[ok]] = True
    blocked = spread(minor, 1) | spread(major, 2)
    b = db.execute(f"select x0, y0, x1, y1 from buildings where {box}").fetchnumpy()
    if len(b["x0"]):
        c0 = np.clip(((b["x0"] - gw) / RES).astype(int) - 1, 0, cols); c1 = np.clip(((b["x1"] - gw) / RES).astype(int) + 2, 0, cols)
        r0 = np.clip(((gn - b["y1"]) / RES).astype(int) - 1, 0, rows); r1 = np.clip(((gn - b["y0"]) / RES).astype(int) + 2, 0, rows)
        for i in range(len(c0)): blocked[r0[i]:r1[i], c0[i]:c1[i]] = True
    water = [json.loads(g) for g, in db.execute(f"select g from water where {box}").fetchall()]
    if water:
        from rasterio.features import rasterize
        from rasterio.transform import from_origin
        # One pixel wider than mapped: the base map's shoreline is never quite this one.
        blocked |= spread(rasterize(water, out_shape=trees.shape, transform=from_origin(gw, gn, RES, RES), dtype="uint8").astype(bool), 1)
    trees &= ~blocked

    span = BLOCK * CELLS
    lon = lon_of(x0 + (np.arange(span) + 0.5) / CELLS)
    yy = y0 + (np.arange(span) + 0.5) / CELLS
    lat = np.degrees(np.arctan(np.sinh(np.pi * (1 - 2 * yy / N))))
    ci = np.clip(((lon - gw) / RES).astype(int), 0, cols - 1)
    ri = np.clip(((gn - lat) / RES).astype(int), 0, rows - 1)
    cells = trees[np.ix_(ri, ci)]
    for j in range(BLOCK):
        for i in range(BLOCK):
            tile = cells[j * CELLS:(j + 1) * CELLS, i * CELLS:(i + 1) * CELLS]
            if tile.any(): yield x0 + i, y0 + j, np.packbits(tile).tobytes()

def pack(bits):
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    return base64.b64encode(c.compress(bits) + c.flush()).decode()

def load(work):
    import duckdb
    cfg = open("Secrets.xcconfig").read()
    def val(k): return re.search(rf"^{k}\s*=\s*(.+)$", cfg, re.M).group(1).strip().replace("/$()/", "//")
    base, key = val("SUPABASE_URL"), val("SUPABASE_ANON_KEY")
    if not base.startswith("http"): base = "https://" + base.split("//")[-1]
    token = os.environ["KOVA_IMPORT_TOKEN"]
    west, south, east, north = map(float, sys.argv[3:7])
    db = duckdb.connect(f"{work}/ground.duckdb", read_only=True)
    done_path = f"{work}/done.txt"
    done = set(open(done_path).read().split()) if os.path.exists(done_path) else set()

    def post(batch):
        body = json.dumps({"p_token": token, "p_rows": batch}, separators=(",", ":")).encode()
        for attempt in range(6):
            try:
                req = urllib.request.Request(f"{base.rstrip('/')}/rest/v1/rpc/tmp_import_tree_cover", data=body,
                    headers={"Content-Type": "application/json", "apikey": key, "Authorization": f"Bearer {key}"})
                return int(urllib.request.urlopen(req, timeout=180).read())
            except Exception:
                if attempt == 5: raise
                time.sleep(4 + attempt * 5)

    total = size = 0
    for by in range(ty(north) // BLOCK, ty(south) // BLOCK + 1):
        for bx in range(tx(west) // BLOCK, tx(east) // BLOCK + 1):
            name = f"{bx},{by}"
            if name in done: continue
            t, batch, sent, bytes_ = time.time(), [], 0, 0
            for x, y, bits in block_tiles(db, bx, by):
                m = pack(bits); bytes_ += len(m)
                batch.append({"x": x, "y": y, "m": m})
                if len(batch) >= 300: sent += post(batch); batch = []
            if batch: sent += post(batch)
            total += sent; size += bytes_
            open(done_path, "a").write(name + "\n")
            print(f"block {name}: {sent} tiles, {bytes_ // 1024} KB, {time.time() - t:.0f}s (total {total} tiles, {size // 1048576} MB)", flush=True)

def preview(work):
    import duckdb
    from PIL import Image
    lon, lat, out = float(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
    db = duckdb.connect(f"{work}/ground.duckdb", read_only=True)
    x, y = tx(lon), ty(lat)
    for tx_, ty_, bits in block_tiles(db, x // BLOCK, y // BLOCK):
        if (tx_, ty_) == (x, y):
            tile = np.unpackbits(np.frombuffer(bits, dtype=np.uint8)).reshape(CELLS, CELLS)
            Image.fromarray((tile * 255).astype(np.uint8)).resize((768, 768), Image.NEAREST).save(out)
            print(f"tile {x},{y}: {int(tile.sum())} tree cells, {len(pack(bits))} bytes packed")
            return
    print("no trees in that tile")

if __name__ == "__main__":
    {"fetch": fetch, "load": load, "preview": preview}[sys.argv[1]](sys.argv[2])
