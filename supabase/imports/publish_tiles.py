"""Publishes the tree tiles as plain files on Cloudflare R2, where the app reads them first.

    set -a; . ~/.kova-import/r2.env; set +a
    python3 supabase/imports/publish_tiles.py [since]      # since: an ISO time; only rows updated after it
    X_FROM=4190 X_TO=4930 python3 ...                      # only these tile columns (all 16,384 otherwise)

Run from the repo root (reads Secrets.xcconfig for the project URL). Needs `pip install boto3`.

Each row of public.tree_cover_tiles becomes trees/v1/14/<x>/<y>.json in the bucket, the same
JSON the table's REST endpoint gives for one row, served at https://tiles.kovamaps.com/. A tile
with no file has no trees. Reads the table with the public key, a page at a time in (x, y)
order, and prints the newest `updated_at` it saw, to pass as `since` next time.

R2_ACCOUNT, R2_BUCKET, R2_KEY_ID and R2_SECRET come from the environment: an R2 API token
scoped to writing objects in this one bucket."""
import json, os, re, sys, time, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor
import boto3
from botocore.config import Config

PAGE = 400

def main():
    cfg = open("Secrets.xcconfig").read()
    def val(k): return re.search(rf"^{k}\s*=\s*(.+)$", cfg, re.M).group(1).strip().replace("/$()/", "//")
    base, key = val("SUPABASE_URL"), val("SUPABASE_ANON_KEY")
    if not base.startswith("http"): base = "https://" + base.split("//")[-1]
    since = sys.argv[1] if len(sys.argv) > 1 else None
    s3 = boto3.client("s3", endpoint_url=f"https://{os.environ['R2_ACCOUNT']}.r2.cloudflarestorage.com",
                      aws_access_key_id=os.environ["R2_KEY_ID"], aws_secret_access_key=os.environ["R2_SECRET"],
                      region_name="auto", config=Config(max_pool_connections=32, retries={"max_attempts": 8, "mode": "adaptive"}))
    bucket = os.environ["R2_BUCKET"]

    def page(x, after_y):
        # One column of tiles at a time, by the primary key: a keyset over (x, y) with an `or`
        # ran the table's statement timeout once it was a few thousand rows in.
        q = f"select=x,y,mask,trees,heights,updated_at&x=eq.{x}&y=gt.{after_y}&order=y&limit={PAGE}"
        if since: q += "&updated_at=gt." + urllib.parse.quote(since)
        for attempt in range(8):
            try:
                req = urllib.request.Request(f"{base.rstrip('/')}/rest/v1/tree_cover_tiles?{q}",
                                             headers={"apikey": key, "Authorization": f"Bearer {key}"})
                return json.loads(urllib.request.urlopen(req, timeout=120).read())
            except Exception:
                if attempt == 7: raise
                time.sleep(3 + attempt * 5)

    def put(row):
        body = {"x": row["x"], "y": row["y"], "mask": row["mask"]}
        if row.get("trees"): body["trees"] = row["trees"]; body["heights"] = row["heights"]
        s3.put_object(Bucket=bucket, Key=f"trees/v1/14/{row['x']}/{row['y']}.json",
                      Body=json.dumps(body, separators=(",", ":")).encode(), ContentType="application/json",
                      CacheControl="public, max-age=604800")

    x0, x1 = int(os.environ.get("X_FROM", 0)), int(os.environ.get("X_TO", 16383))
    total, newest, t = 0, since or "", time.time()
    with ThreadPoolExecutor(32) as pool:
        for x in range(x0, x1 + 1):
            after_y = -1
            while True:
                rows = page(x, after_y)
                if not rows: break
                list(pool.map(put, rows))
                total += len(rows); after_y = rows[-1]["y"]
                newest = max([newest] + [r["updated_at"] for r in rows])
                if len(rows) < PAGE: break
            if x % 20 == 0: print(f"x {x}: {total} tiles, {time.time() - t:.0f}s", flush=True)
    print(f"done: {total} tiles in {time.time() - t:.0f}s; newest updated_at {newest}", flush=True)

if __name__ == "__main__":
    main()
