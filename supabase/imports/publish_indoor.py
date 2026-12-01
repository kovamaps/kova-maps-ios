"""Publishes every indoor cell in IndoorCells/ to Cloudflare R2, where the app reads them.

    set -a; . ~/.kova-import/r2.env; set +a
    python3 supabase/imports/publish_indoor.py            # upload every cell whose bytes changed
    python3 supabase/imports/publish_indoor.py --all      # upload every cell

Each IndoorCells/indoor_<row>_<column>.json becomes indoor/v1/indoor_<row>_<column>.json in the
bucket, served at https://tiles.kovamaps.com/indoor/v1/ (IndoorMapService.r2PlansBaseURL). Empty
cells are uploaded too: an empty answer means "we checked, nothing here". Nothing is deleted, so
older builds keep finding what they read. Last, `indoor/v1/index.json` lists every cell on R2
("row_column" → whether it has anything in it): the app reads it about once a day and never asks
R2 about a cell missing from it (it asks the nightly Pages build instead).

Two runs at once (two checkouts, or a run and a retry) can't leave the list out of step with R2:
the list is built from a listing of R2 taken after this run's uploads, and written only if
index.json is still the one read just before that listing (a conditional PUT, If-Match, or
If-None-Match when there is none yet). If another run wrote it meanwhile, this one lists R2 again
and rebuilds, so whichever run writes last describes every cell either uploaded. A cell whose bytes
on R2 this run doesn't know (another run's upload) is read back from R2 to see whether it is empty,
and remembered under the ETag of the bytes read, not the listing's.
Just before that write, every cell the list will call empty is checked again (HEAD): one
replaced meanwhile (a publish still uploading, or one that stopped partway) makes the run list
again, so the list never calls a cell empty that no longer is.
Needs boto3 with botocore 1.36 or later (If-Match on PutObject).

R2_ACCOUNT, R2_BUCKET, R2_KEY_ID and R2_SECRET come from the environment."""
import hashlib, json, os, pathlib, re, sys, time, uuid
from concurrent.futures import ThreadPoolExecutor

SRC = pathlib.Path(__file__).resolve().parent.parent.parent / "IndoorCells"
PREFIX = "indoor/v1/"
INDEX = PREFIX + "index.json"
ATTEMPTS = 5
# Between attempts (another publish still uploading): 2, 4, 8, 16 s. Tests replace it.
sleep = time.sleep

CELL_KEY = re.compile(r"indoor_(-?\d+)_(-?\d+)\.json")

def has_elements(body):
    """Whether a cell has anything in it; None for a partial Overpass answer (a `remark`: it ran
    out of time or memory), which the app refuses and which mustn't be published or listed."""
    info = cell_info(body)
    return None if info is None else info[0]

def cell_info(body):
    """(has elements, answers the airport query) for a cell; None for a partial answer."""
    cell = json.loads(body)
    if cell.get("remark"): return None
    return bool(cell.get("elements")), bool(cell.get("landside"))

def manifest(published, revision=None):
    """index.json from what is on R2: {"row_column": has elements} for each published cell key,
    given {name: (has elements, landside)}. `indoorOnly` names the empty cells built without the
    airport query: the app draws them empty but still asks Overpass for an airport's surroundings
    there. `rev` is new on every write, so the ETag changes even when the cells don't: a run that
    wrote the same list in between (restoring what another run read) still makes this If-Match fail."""
    cells, indoor_only = {}, []
    for name, (non_empty, landside) in published.items():
        m = CELL_KEY.fullmatch(name)
        if not m: continue
        key = f"{m.group(1)}_{m.group(2)}"
        cells[key] = non_empty
        if not non_empty and not landside: indoor_only.append(key)
    return json.dumps({"version": 1, "rev": revision or uuid.uuid4().hex, "cells": cells, "indoorOnly": sorted(indoor_only)},
                      separators=(",", ":"), sort_keys=True)

def list_cells(s3, bucket):
    """{key: etag} of every object under PREFIX."""
    have = {}
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=PREFIX):
        for o in page.get("Contents", []): have[o["Key"]] = o["ETag"].strip('"')
    return have

def index_etag(s3, bucket):
    """index.json's ETag, or None when there is none yet."""
    try:
        return s3.head_object(Bucket=bucket, Key=INDEX)["ETag"].strip('"')
    except s3.exceptions.ClientError as error:
        if error.response.get("Error", {}).get("Code") in ("404", "NoSuchKey", "NotFound"): return None
        raise

def is_conflict(error):
    response = getattr(error, "response", None) or {}
    code = str(response.get("Error", {}).get("Code", ""))
    status = response.get("ResponseMetadata", {}).get("HTTPStatusCode")
    return code in ("PreconditionFailed", "412", "ConditionalRequestConflict", "409") or status in (409, 412)

def empties_changed(s3, bucket, have, published):
    """Whether any cell `published` calls empty no longer has the ETag listed in `have`."""
    for name, (non_empty, _) in published.items():
        if non_empty: continue
        try:
            etag = s3.head_object(Bucket=bucket, Key=PREFIX + name)["ETag"].strip('"')
        except s3.exceptions.ClientError as error:
            # Gone since the listing: list again. Anything else (no access, R2 failing) is raised.
            if error.response.get("Error", {}).get("Code") in ("404", "NoSuchKey", "NotFound"): return True
            raise
        if etag != have.get(PREFIX + name): return True
    return False

LOCK = PREFIX + ".publish.lock"
LOCK_STALE = 3600   # a lock older than this was left by a run that died: taken over

def acquire_lock(s3, bucket, now=None):
    """One publish at a time: uploads and the index write happen under a lock object created with
    If-None-Match, so no other run can upload a cell between this run's empty-cell checks and its
    index write (which could otherwise list a cell another run just filled as empty). A lock older
    than LOCK_STALE is taken over with If-Match on its ETag. Returns the lock's token."""
    import datetime
    token = uuid.uuid4().hex
    body = json.dumps({"token": token}).encode()
    try:
        s3.put_object(Bucket=bucket, Key=LOCK, Body=body, IfNoneMatch="*")
        return token
    except Exception as error:
        if not is_conflict(error): raise
    # A retried PUT whose first try landed (its response lost) conflicts with this run's own lock.
    if lock_token(s3, bucket) == token: return token
    try:
        head = s3.head_object(Bucket=bucket, Key=LOCK)
    except s3.exceptions.ClientError as error:
        if error.response.get("Error", {}).get("Code") not in ("404", "NoSuchKey", "NotFound"): raise
        raise SystemExit("the publish lock changed hands just now; run this again")
    now = now or datetime.datetime.now(datetime.timezone.utc)
    age = (now - head["LastModified"]).total_seconds()
    if age < LOCK_STALE:
        raise SystemExit(f"another publish holds the lock ({int(age)} s old); run this again when it is done")
    try:
        s3.put_object(Bucket=bucket, Key=LOCK, Body=body, IfMatch=head["ETag"])
    except Exception as error:
        if not is_conflict(error): raise
        if lock_token(s3, bucket) == token: return token   # landed; its response was lost
        raise SystemExit("another publish took the stale lock first; run this again when it is done")
    print(f"took over a stale publish lock ({int(age)} s old)", flush=True)
    return token

def lock_token(s3, bucket):
    """The token in the lock object, or None when there is none (or it can't be read)."""
    try:
        return json.loads(s3.get_object(Bucket=bucket, Key=LOCK)["Body"].read()).get("token")
    except Exception:
        return None

def release_lock(s3, bucket, token):
    """Deletes the lock if it is still this run's (a run that outlived LOCK_STALE may have lost it)."""
    for _ in range(2):
        try:
            held = json.loads(s3.get_object(Bucket=bucket, Key=LOCK)["Body"].read()).get("token")
        except s3.exceptions.ClientError as error:
            if error.response.get("Error", {}).get("Code") in ("404", "NoSuchKey", "NotFound"): return
            continue
        except Exception:
            continue
        if held == token: s3.delete_object(Bucket=bucket, Key=LOCK)
        return
    print(f"warning: couldn't release the publish lock; if no publish is running, delete {LOCK} "
          f"(it is taken over after {LOCK_STALE // 60} minutes anyway)", flush=True)

def write_index(s3, bucket, known):
    """Writes index.json from R2 as it is now; retries when another run wrote it meanwhile.
    `known`: {etag: cell_info} for bytes this run has read. Returns the number of cells listed."""
    empties_moved = False
    for attempt in range(1, ATTEMPTS + 1):
        expected = index_etag(s3, bucket)
        have = list_cells(s3, bucket)
        published = {}
        for key, etag in sorted(have.items()):
            name = key.removeprefix(PREFIX)
            if not CELL_KEY.fullmatch(name): continue
            if etag in known:
                # A partial copy on R2 (another run's) is left out: the app asks Pages instead.
                if known[etag] is not None: published[name] = known[etag]
                continue
            # Read back under the GET's own ETag: another run may have replaced the cell since the
            # listing, and these bytes then aren't the listed ETag's.
            got = s3.get_object(Bucket=bucket, Key=key)
            info = cell_info(got["Body"].read())
            known[got["ETag"].strip('"')] = info
            if info is not None: published[name] = info
        # The ETag quoted, as HTTP sends it (and as S3 and R2 return it).
        # The cells the list calls empty still hold the bytes listed: another run's upload since
        # (finished or not) is listed again rather than marked empty from old bytes.
        empties_moved = empties_changed(s3, bucket, have, published)
        if empties_moved:
            print(f"cells changed during the listing (another publish); listing again ({attempt}/{ATTEMPTS})", flush=True)
            if attempt < ATTEMPTS: sleep(2 ** attempt)
            continue
        condition = {"IfMatch": f'"{expected}"'} if expected else {"IfNoneMatch": "*"}
        try:
            s3.put_object(Bucket=bucket, Key=INDEX, Body=manifest(published).encode(),
                          ContentType="application/json", CacheControl="public, max-age=3600", **condition)
            return len(published)
        except Exception as error:  # botocore's ClientError; a fake's in tests
            if not is_conflict(error): raise
            print(f"index.json changed during the listing (another publish); listing again ({attempt}/{ATTEMPTS})", flush=True)
            if attempt < ATTEMPTS: sleep(2 ** attempt)
    if empties_moved:
        raise SystemExit("cells kept changing on R2 after the listing (another publish uploading?); run this again when it is done")
    raise SystemExit("index.json kept changing: another publish is running; run this again when it is done")

def main():
    import boto3, botocore
    from botocore.config import Config
    if tuple(int(p) for p in botocore.__version__.split(".")[:2]) < (1, 36):
        raise SystemExit(f"botocore {botocore.__version__} has no If-Match on PutObject (1.36+): pip install -U boto3")
    s3 = boto3.client("s3", endpoint_url=f"https://{os.environ['R2_ACCOUNT']}.r2.cloudflarestorage.com",
                      aws_access_key_id=os.environ["R2_KEY_ID"], aws_secret_access_key=os.environ["R2_SECRET"],
                      region_name="auto", config=Config(max_pool_connections=32, retries={"max_attempts": 8, "mode": "adaptive"},
                                    # botocore 1.36 adds CRC32 checksums to every upload by default,
                                    # which R2 has rejected: only when an operation requires them.
                                    request_checksum_calculation="when_required",
                                    response_checksum_validation="when_required"))
    bucket = os.environ["R2_BUCKET"]
    publish(s3, bucket, "--all" in sys.argv)

def publish(s3, bucket, upload_all=False):
    """Uploads every changed cell and writes the index, under the publish lock."""
    # Each file read once: what's classified is exactly what's uploaded.
    cells = [(path.name, path.read_bytes()) for path in sorted(SRC.glob("indoor_*.json"))]
    infos = {name: cell_info(body) for name, body in cells}
    partial = [name for name, info in infos.items() if info is None]
    if partial:
        raise SystemExit(f"{len(partial)} cells are partial Overpass answers (a remark), nothing uploaded; "
                         f"fetch them again: {', '.join(partial[:10])}")
    token = acquire_lock(s3, bucket)
    try:
        have = list_cells(s3, bucket)

        def put(cell):
            name, body = cell
            key, etag = PREFIX + name, hashlib.md5(body).hexdigest()
            sent = 0
            if upload_all or have.get(key) != etag:
                s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="application/json",
                              CacheControl="public, max-age=86400")
                sent = len(body)
            return etag, infos[name], sent

        with ThreadPoolExecutor(32) as pool: results = list(pool.map(put, cells))
        sent = [size for _, _, size in results if size]
        print(f"{len(cells)} cells, {len(sent)} uploaded ({sum(sent) / 1e6:.1f} MB)", flush=True)
        # A run that outlived LOCK_STALE may have lost the lock to another, now uploading: its list
        # would be stale, so it isn't written.
        held = lock_token(s3, bucket)
        if held is None: held = lock_token(s3, bucket)   # one unreadable GET isn't a lost lock
        if held != token:
            raise SystemExit("lost the publish lock to another run (this one took over an hour); its index is left to that run")
        # After the cells, so the list never names one that isn't there yet.
        count = write_index(s3, bucket, {etag: info for etag, info, _ in results})
        print(f"index.json uploaded ({count} cells)", flush=True)
        return count
    finally:
        release_lock(s3, bucket, token)

if __name__ == "__main__":
    main()
