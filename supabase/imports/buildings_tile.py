"""Cuts fetched buildings into one small file per zoom-14 map tile and puts them on R2.

    python buildings_tile.py in.parquet out_dir            # write buildings/v1/14/<x>/<y>.json under out_dir
    set -a; . ~/.kova-import/r2.env; set +a
    python buildings_tile.py in.parquet out_dir upload     # and upload them

Each file: {"x":..,"y":..,"b":[[h, x0,y0, x1,y1, ...], ...]}. A building is its height in
metres (0 when not known) followed by its outer ring as whole numbers 0...4095 across the tile,
west to east and north to south, without the closing point. A building goes in the tile its
centre is in, whole, so none is cut at an edge or drawn twice. Rings are simplified to about a
metre; anything under 12 square metres (sheds, noise) is dropped.

A tile already written under out_dir by an earlier run (a neighbouring box) is added to, not
replaced, so a tile on the seam between two boxes keeps both halves. Use one out_dir per state
load and run the upload last."""
import json, math, os, sys
import duckdb
src, out = sys.argv[1], sys.argv[2]
upload = len(sys.argv) > 3 and sys.argv[3] == "upload"
Z = 14; N = 1 << Z
def tx(lon): return (lon + 180) / 360 * N
def ty(lat): return (1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * N
c = duckdb.connect(); c.execute("install spatial; load spatial;")
rows = c.execute(f"""
  select ST_AsText(ST_ExteriorRing(g)) as ring,
         coalesce(height, num_floors * 3.2, 0) as h, (xmin + xmax) / 2 as cx, (ymin + ymax) / 2 as cy
  from (select ST_SimplifyPreserveTopology(wkb, 0.00001) as g, height, num_floors, xmin, xmax, ymin, ymax
        from '{src}' where (xmax - xmin) * 111320 * cos(radians(ymin)) * (ymax - ymin) * 110540 > 12)
  where ST_GeometryType(g) = 'POLYGON'
""")
tiles = {}; count = 0
while True:
    batch = rows.fetchmany(50_000)
    if not batch: break
    for ring, h, cx, cy in batch:
        if not ring: continue
        X, Y = int(tx(cx)), int(ty(cy))
        pts = [p.split() for p in ring[ring.index("(") + 1:ring.rindex(")")].split(",")]
        flat = [int(round(min(max(h, 0), 250)))]
        for lon, lat in pts[:-1]:
            flat += [int(round((tx(float(lon)) - X) * 4096)), int(round((ty(float(lat)) - Y) * 4096))]
        if len(flat) >= 7:
            tiles.setdefault((X, Y), []).append(flat); count += 1
print(f"{count} buildings in {len(tiles)} tiles", flush=True)
total = 0
for (X, Y), b in tiles.items():
    d = f"{out}/buildings/v1/14/{X}"; os.makedirs(d, exist_ok=True)
    path = f"{d}/{Y}.json"
    if os.path.exists(path):
        seen = {tuple(r) for r in b}
        b = b + [r for r in json.load(open(path))["b"] if tuple(r) not in seen]
    body = json.dumps({"x": X, "y": Y, "b": b}, separators=(",", ":"))
    total += len(body)
    open(f"{d}/{Y}.json", "w").write(body)
print(f"{total / 1e6:.1f} MB written", flush=True)
if upload:
    import boto3, time
    from botocore.config import Config
    from concurrent.futures import ThreadPoolExecutor
    s3 = boto3.client("s3", endpoint_url=f"https://{os.environ['R2_ACCOUNT']}.r2.cloudflarestorage.com",
                      aws_access_key_id=os.environ["R2_KEY_ID"], aws_secret_access_key=os.environ["R2_SECRET"],
                      region_name="auto", config=Config(max_pool_connections=32, retries={"max_attempts": 8, "mode": "adaptive"}))
    bucket = os.environ["R2_BUCKET"]; keys = list(tiles); t0 = time.time()
    def put(k):
        X, Y = k
        s3.put_object(Bucket=bucket, Key=f"buildings/v1/14/{X}/{Y}.json", Body=open(f"{out}/buildings/v1/14/{X}/{Y}.json", "rb").read(),
                      ContentType="application/json", CacheControl="public, max-age=604800")
    with ThreadPoolExecutor(32) as pool:
        for i, _ in enumerate(pool.map(put, keys), 1):
            if i % 5000 == 0: print(f"uploaded {i} of {len(keys)}, {time.time() - t0:.0f}s", flush=True)
    print(f"uploaded {len(keys)} tiles in {time.time() - t0:.0f}s", flush=True)
