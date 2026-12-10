"""Single trees for the 3D map, where they really stand and how tall they are.

    python3 supabase/imports/tree_cover.py fetch WORK_DIR <west> <south> <east> <north>     # roads, buildings, water, once
    KOVA_IMPORT_TOKEN=... python3 supabase/imports/tree_peaks.py load WORK_DIR <west> <south> <east> <north>
    python3 supabase/imports/tree_peaks.py preview WORK_DIR <lon> <lat> out.png    # one tile, to look at

Run from the repo root (reads Secrets.xcconfig for the project URL).
Needs `pip install duckdb rasterio numpy` (and pillow for `preview`).

tree_cover.py marks where tree cover is, 10 m at a time, which misses the single tree in a yard
and knows nothing of height. Meta and the World Resources Institute publish a canopy height map
of the world at about 1 m (read from Maxar images by a model trained on lidar): every crown is a
small hill in it. This script finds the top of each hill and keeps it as one tree.

The height map comes as one 65,536 px GeoTIFF per zoom-9 map tile, in web mercator, so a
zoom-14 tile is exactly 2,048 px of it. For each zoom-14 tile two things are stored beside the
old `mask`:

  trees    512 x 512 cells (4 px, about 4.2 m in Florida), row 0 at the north edge, one bit per
           cell, most significant bit first: 1 = the top of a crown is in this cell.
  heights  64 x 64 bytes, one per 8 x 8 cells: the tallest tree there, in metres.

Both raw-deflated and base64-encoded. A crown top is a pixel at least 3 m up that is the
highest of the 7 x 7 around it (after a 3 x 3 smoothing). Tops on a road (the cell it runs
through and the next one; two for main roads and railways), inside a building's bounding box or
on mapped water (plus one cell) are dropped, as in tree_cover.py. In woods, where the app could
never draw every tree, at most six are kept per height sample, picked evenly; a street or a
yard has fewer than that and keeps them all.

The app draws from `trees` when a tile has it and falls back to `mask` when not. A tile whose
trees are all new gets an empty `mask`.

Rows go in through public.tmp_import_tree_peaks, a token-guarded function that exists only
while importing:

    create function public.tmp_import_tree_peaks(p_token text, p_rows jsonb) returns integer
    language plpgsql security definer set search_path = public, extensions as $$
    declare n integer; begin
      if encode(digest(p_token, 'sha256'), 'hex') <> '<sha256 of the token>' then raise exception 'not allowed'; end if;
      insert into public.tree_cover_tiles (x, y, mask, trees, heights)
      select (r->>'x')::int, (r->>'y')::int, '', r->>'t', r->>'h' from jsonb_array_elements(p_rows) r
      on conflict (x, y) do update set trees = excluded.trees, heights = excluded.heights, updated_at = now();
      get diagnostics n = row_count; return n; end $$;
    grant execute on function public.tmp_import_tree_peaks(text, jsonb) to anon;

Drop it when done. Data: Meta and World Resources Institute, High Resolution Canopy Height Maps
(CC BY 4.0), and Overture Maps Foundation (ODbL / CDLA)."""
import base64, json, math, os, re, subprocess, sys, time, urllib.request, zlib
import numpy as np
from tree_cover import lines, spread, MAJOR

Z, FILE_Z = 14, 9
N = 1 << Z
PER = 1 << (Z - FILE_Z)              # zoom-14 tiles across one file: 32
PX = 2048                            # height-map pixels across one zoom-14 tile
SUB, SUBS = 4, 512                   # pixels per cell, cells across a tile
HGRID = 64                           # height samples across a tile
BAND = 4                             # tiles processed at once, each way
HALO = 8
MIN_HEIGHT, WINDOW = 3, 7
CROWDED = 6                          # most trees kept per height sample (about 34 m square)
SOURCE = "https://dataforgood-fb-data.s3.amazonaws.com/forests/v1/alsgedi_global_v6_float/chm"

def tx(lon): return int((lon + 180) / 360 * N)
def ty(lat): return int((1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * N)
def lon_of(x): return x / N * 360 - 180
def lat_of(y): return math.degrees(math.atan(math.sinh(math.pi * (1 - 2 * y / N))))

def quadkey(fx, fy):
    return "".join(str(((fx >> i) & 1) + 2 * ((fy >> i) & 1)) for i in range(FILE_Z - 1, -1, -1))

def shifted(a, n, axis):
    """`a` moved by n along an axis, the gap filled with zeros."""
    out = np.zeros_like(a)
    if n == 0: out[...] = a
    elif axis == 0:
        if n > 0: out[n:, :] = a[:-n, :]
        else: out[:n, :] = a[-n:, :]
    else:
        if n > 0: out[:, n:] = a[:, :-n]
        else: out[:, :n] = a[:, -n:]
    return out

def box(a, k, combine):
    """A k x k sliding sum or maximum, one axis at a time."""
    for axis in (0, 1):
        out = a.copy()
        for d in range(1, k // 2 + 1):
            out = combine(out, shifted(a, d, axis)); out = combine(out, shifted(a, -d, axis))
        a = out
    return a

def crown_tops(h, col0, row0):
    """Heights at the top of each crown, zero elsewhere. `col0`, `row0` place the array on the
    world's pixel grid, so the tie-break below gives the same answer wherever the array is cut."""
    smooth = box(h.astype(np.uint16), 3, np.add) * 16           # at most 255 * 9 * 16
    yy, xx = np.ogrid[row0:row0 + h.shape[0], col0:col0 + h.shape[1]]
    # A flat-topped crown is one tree: the pattern picks a single pixel of the plateau.
    smooth += ((xx * 7 + yy * 13) % 16).astype(np.uint16)
    top = (smooth >= box(smooth, WINDOW, np.maximum)) & (h >= MIN_HEIGHT)
    return np.where(top, h, 0).astype(np.uint8)

def blocked_cells(db, x0, y0, tiles):
    """Cells no tree may stand in, for `tiles` x `tiles` zoom-14 tiles from (x0, y0)."""
    size = tiles * SUBS
    scale = N * SUBS
    west, east, north, south = lon_of(x0), lon_of(x0 + tiles), lat_of(y0), lat_of(y0 + tiles)
    where = f"x1 > {west} and x0 < {east} and y1 > {south} and y0 < {north}"
    def col(lon): return (np.asarray(lon, dtype=np.float64) + 180) / 360 * scale - x0 * SUBS
    def row(lat):
        lat = np.radians(np.clip(np.asarray(lat, dtype=np.float64), -85, 85))
        return (1 - np.arcsinh(np.tan(lat)) / np.pi) / 2 * scale - y0 * SUBS

    minor, major = np.zeros((size, size), dtype=bool), np.zeros((size, size), dtype=bool)
    cur = db.execute(f"select major, g from roads where {where}")
    while True:
        got = cur.fetchmany(50000)
        if not got: break
        for is_major, blob in got:
            for pts in lines(bytes(blob)):
                if len(pts) < 2: continue
                p = np.stack([col(pts[:, 0]), row(pts[:, 1])], axis=1)
                seg = np.diff(p, axis=0)
                steps = np.maximum(np.ceil(np.hypot(seg[:, 0], seg[:, 1]) / 0.6).astype(int), 1)
                idx = np.repeat(np.arange(len(seg)), steps)
                frac = np.concatenate([np.arange(s) / s for s in steps])
                q = p[idx] + seg[idx] * frac[:, None]
                c, r = np.floor(q[:, 0]).astype(int), np.floor(q[:, 1]).astype(int)
                ok = (c >= 0) & (c < size) & (r >= 0) & (r < size)
                (major if is_major else minor)[r[ok], c[ok]] = True
    blocked = spread(minor, 1) | spread(major, 2)
    b = db.execute(f"select x0, y0, x1, y1 from buildings where {where}").fetchnumpy()
    if len(b["x0"]):
        c0 = np.clip(np.floor(col(b["x0"])).astype(int), 0, size); c1 = np.clip(np.floor(col(b["x1"])).astype(int) + 1, 0, size)
        r0 = np.clip(np.floor(row(b["y1"])).astype(int), 0, size); r1 = np.clip(np.floor(row(b["y0"])).astype(int) + 1, 0, size)
        for i in range(len(c0)): blocked[r0[i]:r1[i], c0[i]:c1[i]] = True
    water = [json.loads(g) for g, in db.execute(f"select g from water where {where}").fetchall()]
    if water:
        from rasterio.features import rasterize
        from rasterio.transform import Affine
        # Lon/lat to cells is not linear in latitude, but over a few tiles it is within a cell.
        t = Affine((east - west) / size, 0, west, 0, (south - north) / size, north)
        blocked |= spread(rasterize(water, out_shape=(size, size), transform=t, dtype="uint8").astype(bool), 1)
    return blocked

def pack(raw):
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    return base64.b64encode(c.compress(raw) + c.flush()).decode()

_rows = {}
def rows(ds, b0, b1):
    """Rows b0..<b1 of the file at full width, kept until another range is asked for: the file
    is stored a whole row at a time, so reading a window costs as much as reading its rows."""
    if (ds.name, b0, b1) not in _rows:
        from rasterio.windows import Window
        _rows.clear()
        _rows[(ds.name, b0, b1)] = ds.read(1, window=Window(0, b0, PER * PX, b1 - b0))
    return _rows[(ds.name, b0, b1)]

def band_tiles(ds, db, fx, fy, bi, bj, want=None):
    """Yields (x, y, cells 512 x 512 bool, heights 64 x 64 uint8) for the tiles with trees in
    band (bi, bj) of file (fx, fy). `want` limits it to some tiles."""
    c0, r0 = bi * BAND * PX, bj * BAND * PX
    span = BAND * PX
    a0, a1 = max(c0 - HALO, 0), min(c0 + span + HALO, PER * PX)
    b0, b1 = max(r0 - HALO, 0), min(r0 + span + HALO, PER * PX)
    h = rows(ds, b0, b1)[:, a0:a1]
    if h.max() < MIN_HEIGHT: return
    h = np.where(h == 255, 0, h)                                # no data
    tops = crown_tops(h, fx * PER * PX + a0, fy * PER * PX + b0)[r0 - b0:r0 - b0 + span, c0 - a0:c0 - a0 + span]
    cells = tops.reshape(span // SUB, SUB, span // SUB, SUB).max(axis=(1, 3))
    if not cells.any(): return
    x0, y0 = fx * PER + bi * BAND, fy * PER + bj * BAND
    cells[blocked_cells(db, x0, y0, BAND)] = 0
    step = SUBS // HGRID
    # Thin the woods: score every tree by a steady scramble of where it is, and keep each
    # sample's best few.
    yy, xx = np.ogrid[y0 * SUBS:(y0 + BAND) * SUBS, x0 * SUBS:(x0 + BAND) * SUBS]
    score = ((xx.astype(np.uint64) * 73856093) ^ (yy.astype(np.uint64) * 19349663)) * 2654435761 >> 16 & 0xFFFF
    score = np.where(cells > 0, score.astype(np.int32) + 1, 0)
    n = BAND * HGRID
    per = score.reshape(n, step, n, step).transpose(0, 2, 1, 3).reshape(n, n, step * step)
    cut = np.partition(per, step * step - CROWDED, axis=2)[:, :, step * step - CROWDED]
    cells[score < np.repeat(np.repeat(cut, step, axis=0), step, axis=1)] = 0
    for j in range(BAND):
        for i in range(BAND):
            if want is not None and (x0 + i, y0 + j) not in want: continue
            tile = cells[j * SUBS:(j + 1) * SUBS, i * SUBS:(i + 1) * SUBS]
            if not tile.any(): continue
            yield x0 + i, y0 + j, tile > 0, tile.reshape(HGRID, step, HGRID, step).max(axis=(1, 3))

def download(work, key):
    """The height map for one zoom-9 tile, or None over open sea, where there is no file."""
    path = f"{work}/chm-{key}.tif"
    if os.path.exists(path): return path
    for attempt in range(5):
        code = subprocess.run(["curl", "-sS", "-f", "-o", path + ".part", "-w", "%{http_code}", f"{SOURCE}/{key}.tif"],
                              capture_output=True, text=True)
        if code.stdout.strip() in ("403", "404"):
            if os.path.exists(path + ".part"): os.remove(path + ".part")
            return None
        if code.returncode == 0:
            os.rename(path + ".part", path); return path
        time.sleep(10 + attempt * 20)
    raise RuntimeError(f"could not download {key}: {code.stderr}")

def load(work):
    import duckdb, rasterio
    cfg = open("Secrets.xcconfig").read()
    def val(k): return re.search(rf"^{k}\s*=\s*(.+)$", cfg, re.M).group(1).strip().replace("/$()/", "//")
    base, key = val("SUPABASE_URL"), val("SUPABASE_ANON_KEY")
    if not base.startswith("http"): base = "https://" + base.split("//")[-1]
    token = os.environ["KOVA_IMPORT_TOKEN"]
    west, south, east, north = map(float, sys.argv[3:7])
    db = duckdb.connect(f"{work}/ground.duckdb", read_only=True)
    done_path = f"{work}/peaks-done.txt"
    done = set(open(done_path).read().split()) if os.path.exists(done_path) else set()

    def post(batch):
        body = json.dumps({"p_token": token, "p_rows": batch}, separators=(",", ":")).encode()
        for attempt in range(6):
            try:
                req = urllib.request.Request(f"{base.rstrip('/')}/rest/v1/rpc/tmp_import_tree_peaks", data=body,
                    headers={"Content-Type": "application/json", "apikey": key, "Authorization": f"Bearer {key}"})
                return int(urllib.request.urlopen(req, timeout=180).read())
            except Exception:
                if attempt == 5: raise
                time.sleep(4 + attempt * 5)

    total = size = 0
    for fy in range(ty(north) // PER, ty(south) // PER + 1):
        for fx in range(tx(west) // PER, tx(east) // PER + 1):
            name = quadkey(fx, fy)
            if name in done: continue
            t = time.time()
            path = download(work, name)
            sent = bytes_ = 0
            if path:
                batch = []
                with rasterio.open(path) as ds:
                    for bj in range(PER // BAND):
                        for bi in range(PER // BAND):
                            for x, y, cells, heights in band_tiles(ds, db, fx, fy, bi, bj):
                                row = {"x": x, "y": y, "t": pack(np.packbits(cells).tobytes()), "h": pack(heights.tobytes())}
                                bytes_ += len(row["t"]) + len(row["h"])
                                batch.append(row)
                                if len(batch) >= 100: sent += post(batch); batch = []
                if batch: sent += post(batch)
                os.remove(path)
            total += sent; size += bytes_
            open(done_path, "a").write(name + "\n")
            print(f"file {name}: {sent} tiles, {bytes_ // 1024} KB, {time.time() - t:.0f}s (total {total} tiles, {size // 1048576} MB)", flush=True)

def preview(work):
    import duckdb, rasterio
    from PIL import Image
    lon, lat, out = float(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
    db = duckdb.connect(f"{work}/ground.duckdb", read_only=True)
    x, y = tx(lon), ty(lat)
    fx, fy = x // PER, y // PER
    url = f"/vsicurl/{SOURCE}/{quadkey(fx, fy)}.tif"
    with rasterio.open(url) as ds:
        for tx_, ty_, cells, heights in band_tiles(ds, db, fx, fy, (x % PER) // BAND, (y % PER) // BAND, want={(x, y)}):
            Image.fromarray((cells * 255).astype(np.uint8)).resize((1024, 1024), Image.NEAREST).save(out)
            print(f"tile {x},{y}: {int(cells.sum())} trees, tallest {int(heights.max())} m, "
                  f"{len(pack(np.packbits(cells).tobytes()))} + {len(pack(heights.tobytes()))} bytes packed")
            return
    print("no trees in that tile")

if __name__ == "__main__":
    {"load": load, "preview": preview}[sys.argv[1]](sys.argv[2])
