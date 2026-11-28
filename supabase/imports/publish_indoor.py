"""Publishes every indoor cell in IndoorCells/ to Cloudflare R2, where the app reads them.

    set -a; . ~/.kova-import/r2.env; set +a
    python3 supabase/imports/publish_indoor.py            # upload every cell whose bytes changed
    python3 supabase/imports/publish_indoor.py --all      # upload every cell

Each IndoorCells/indoor_<row>_<column>.json becomes indoor/v1/indoor_<row>_<column>.json in the
bucket, served at https://tiles.kovamaps.com/indoor/v1/ (IndoorMapService.r2PlansBaseURL). Empty
cells are uploaded too: an empty answer means "we checked, nothing here". Nothing is deleted, so
older builds keep finding what they read. Last, `indoor/v1/index.json` lists every cell on R2
("row_column" → whether it has anything in it): the app reads it about once a day and never asks
R2 about a cell missing from it. Needs `pip install boto3`.

R2_ACCOUNT, R2_BUCKET, R2_KEY_ID and R2_SECRET come from the environment."""
import hashlib, json, os, pathlib, sys
from concurrent.futures import ThreadPoolExecutor

SRC = pathlib.Path(__file__).resolve().parent.parent.parent / "IndoorCells"
PREFIX = "indoor/v1/"

def manifest(files):
    """index.json: every cell's "row_column" and whether it has any elements."""
    cells = {}
    for path in files:
        row, col = path.stem.removeprefix("indoor_").split("_")
        cells[f"{row}_{col}"] = bool(json.loads(path.read_text()).get("elements"))
    return json.dumps({"version": 1, "cells": cells}, separators=(",", ":"), sort_keys=True)

def main():
    import boto3
    from botocore.config import Config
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
    # After the cells, so the list never names one that isn't there yet.
    s3.put_object(Bucket=bucket, Key=PREFIX + "index.json", Body=manifest(files).encode(),
                  ContentType="application/json", CacheControl="public, max-age=3600")
    print("index.json uploaded", flush=True)

if __name__ == "__main__":
    main()
