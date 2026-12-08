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

One publisher at a time per prefix: a run first creates `indoor/v1/.publish.lock` with a
conditional put (If-None-Match: *), so a second run fails at once instead of interleaving its
uploads and manifest with the first one's. The lock is removed when the run ends. A run killed
mid-way leaves it behind; it is never broken automatically (two runs could both decide it is
stale): pass `--break-lock` once you know no other run is going.

R2_ACCOUNT, R2_BUCKET, R2_KEY_ID and R2_SECRET come from the environment."""
import hashlib, json, os, pathlib, re, socket, sys, time, uuid
from concurrent.futures import ThreadPoolExecutor

SRC = pathlib.Path(__file__).resolve().parent.parent.parent / "IndoorCells"
PREFIX = "indoor/v1/"

CELL_KEY = re.compile(r"indoor_(-?\d+)_(-?\d+)\.json")

def has_elements(body):
    return bool(json.loads(body).get("elements"))

def manifest(published):
    """index.json from what is on R2: {"row_column": has elements} for each published cell key."""
    cells = {}
    for name, non_empty in published.items():
        m = CELL_KEY.fullmatch(name)
        if m: cells[f"{m.group(1)}_{m.group(2)}"] = non_empty
    return json.dumps({"version": 1, "cells": cells}, separators=(",", ":"), sort_keys=True)

LOCK = PREFIX + ".publish.lock"

class Locked(Exception):
    """Another publisher holds the prefix."""

def acquire_lock(s3, bucket, owner):
    """Creates the lock object, only if none exists; raises Locked when one does."""
    from botocore.exceptions import ClientError
    body = json.dumps({"owner": owner, "host": socket.gethostname(), "at": time.time()}).encode()
    try:
        s3.put_object(Bucket=bucket, Key=LOCK, Body=body, ContentType="application/json", IfNoneMatch="*")
    except ClientError as e:
        code = e.response.get("Error", {}).get("Code", "")
        status = e.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
        if status in (409, 412) or code in ("PreconditionFailed", "ConditionalRequestConflict"):
            try: held = s3.get_object(Bucket=bucket, Key=LOCK)["Body"].read().decode()
            except ClientError: held = "?"
            raise Locked(f"{LOCK} is held ({held}); rerun with --break-lock if that run is gone") from e
        raise

def release_lock(s3, bucket, owner):
    """Removes the lock if it is still this run's."""
    from botocore.exceptions import ClientError
    try: held = json.loads(s3.get_object(Bucket=bucket, Key=LOCK)["Body"].read())
    except ClientError: return
    if held.get("owner") == owner: s3.delete_object(Bucket=bucket, Key=LOCK)

def main():
    import boto3
    from botocore.config import Config
    s3 = boto3.client("s3", endpoint_url=f"https://{os.environ['R2_ACCOUNT']}.r2.cloudflarestorage.com",
                      aws_access_key_id=os.environ["R2_KEY_ID"], aws_secret_access_key=os.environ["R2_SECRET"],
                      region_name="auto", config=Config(max_pool_connections=32, retries={"max_attempts": 8, "mode": "adaptive"}))
    bucket = os.environ["R2_BUCKET"]
    if "--break-lock" in sys.argv: s3.delete_object(Bucket=bucket, Key=LOCK)
    owner = uuid.uuid4().hex
    try: acquire_lock(s3, bucket, owner)
    except Locked as e: sys.exit(str(e))
    try: publish(s3, bucket)
    finally: release_lock(s3, bucket, owner)

def publish(s3, bucket):
    # Listed under the lock, so no other run changes the bucket between this and the manifest.
    # Always listed: the manifest covers cells kept on R2 that this checkout no longer has.
    have = {}
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=PREFIX):
        for o in page.get("Contents", []): have[o["Key"]] = o["ETag"].strip('"')
    upload_all = "--all" in sys.argv
    files = sorted(SRC.glob("indoor_*.json"))

    def put(path):
        # Read once: the bytes uploaded (or found already there) are the ones the manifest describes.
        body = path.read_bytes()
        key = PREFIX + path.name
        if upload_all or have.get(key) != hashlib.md5(body).hexdigest():
            s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="application/json",
                          CacheControl="public, max-age=86400")
            return path.name, has_elements(body), len(body)
        return path.name, has_elements(body), 0

    with ThreadPoolExecutor(32) as pool: results = list(pool.map(put, files))
    published = {name: non_empty for name, non_empty, _ in results}
    sent = [size for _, _, size in results if size]
    print(f"{len(files)} cells, {len(sent)} uploaded ({sum(sent) / 1e6:.1f} MB)", flush=True)
    # Cells on R2 but not in this checkout (nothing is deleted): read from R2 itself.
    for key in sorted(have):
        name = key.removeprefix(PREFIX)
        if CELL_KEY.fullmatch(name) and name not in published:
            published[name] = has_elements(s3.get_object(Bucket=bucket, Key=key)["Body"].read())
    # After the cells, so the list never names one that isn't there yet.
    s3.put_object(Bucket=bucket, Key=PREFIX + "index.json", Body=manifest(published).encode(),
                  ContentType="application/json", CacheControl="public, max-age=3600")
    print(f"index.json uploaded ({len(published)} cells)", flush=True)

if __name__ == "__main__":
    main()
