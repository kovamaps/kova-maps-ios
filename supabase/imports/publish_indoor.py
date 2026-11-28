"""Publishes every indoor cell in IndoorCells/ to Cloudflare R2, where the app reads them.

    set -a; . ~/.kova-import/r2.env; set +a
    python3 supabase/imports/publish_indoor.py            # upload every cell whose bytes changed
    python3 supabase/imports/publish_indoor.py --all      # upload every cell

Each IndoorCells/indoor_<row>_<column>.json becomes indoor/v1/indoor_<row>_<column>.json in the
bucket, served at https://tiles.kovamaps.com/indoor/v1/ (IndoorMapService.r2PlansBaseURL). Empty
cells are uploaded too: an empty answer means "we checked, nothing here". Nothing is deleted, so
older builds keep finding what they read. Needs `pip install boto3`.

R2_ACCOUNT, R2_BUCKET, R2_KEY_ID and R2_SECRET come from the environment."""
import hashlib, os, pathlib, sys
from concurrent.futures import ThreadPoolExecutor
import boto3
from botocore.config import Config

SRC = pathlib.Path(__file__).resolve().parent.parent.parent / "IndoorCells"
PREFIX = "indoor/v1/"

def main():
    s3 = boto3.client("s3", endpoint_url=f"https://{os.environ['R2_ACCOUNT']}.r2.cloudflarestorage.com",
                      aws_access_key_id=os.environ["R2_KEY_ID"], aws_secret_access_key=os.environ["R2_SECRET"],
                      region_name="auto", config=Config(max_pool_connections=32, retries={"max_attempts": 8, "mode": "adaptive"}))
    bucket = os.environ["R2_BUCKET"]
    have = {}
    if "--all" not in sys.argv:
        for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=PREFIX):
            for o in page.get("Contents", []): have[o["Key"]] = o["ETag"].strip('"')
    files = sorted(SRC.glob("indoor_*.json"))

    def put(path):
        body = path.read_bytes()
        key = PREFIX + path.name
        if have.get(key) == hashlib.md5(body).hexdigest(): return 0
        s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="application/json",
                      CacheControl="public, max-age=86400")
        return len(body)

    with ThreadPoolExecutor(32) as pool: sizes = list(pool.map(put, files))
    sent = [s for s in sizes if s]
    print(f"{len(files)} cells, {len(sent)} uploaded ({sum(sent) / 1e6:.1f} MB)", flush=True)

if __name__ == "__main__":
    main()
