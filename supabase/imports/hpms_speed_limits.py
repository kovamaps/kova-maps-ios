"""Main-road posted speed limits for any US state, from the federal highway inventory (FHWA HPMS).

    KOVA_IMPORT_TOKEN=... python3 -I supabase/imports/hpms_speed_limits.py FL NY GA ...

Run from the repo root (reads Secrets.xcconfig for the project URL). Fetches each state's layer on
this machine, joins the short pieces of one road with one limit into longer lines (about a tenth
of the rows), and hands them to public.tmp_import_region_page, a token-guarded function that
exists only while importing (definition in local_speed_limits.sql). Rows land as source
'fhwa-hpms', region = the state, authoritative = false. Safe to re-run: rows are upserted.
Afterwards cluster and analyze the table, as local_speed_limits.sql says."""
import json, sys, time, urllib.request, urllib.parse, re, os
cfg = open("Secrets.xcconfig").read()
def val(k):
    return re.search(rf"^{k}\s*=\s*(.+)$", cfg, re.M).group(1).strip().replace("/$()/", "//")
base, key = val("SUPABASE_URL"), val("SUPABASE_ANON_KEY")
if not base.startswith("http"): base = "https://" + base.split("//")[-1]
token = os.environ["KOVA_IMPORT_TOKEN"]
YEAR = os.environ.get("HPMS_YEAR", "2025")

def get(u, data=None, headers={}):
    for attempt in range(6):
        try:
            req = urllib.request.Request(u, data=data, headers={"User-Agent": "kova-import", **headers})
            return urllib.request.urlopen(req, timeout=180).read()
        except Exception as e:
            if attempt == 5: raise
            time.sleep(4 + attempt * 5)

SIGN = {2: "I-", 3: "US-", 4: "SR "}
def road(a):
    n = (a.get("route_name") or "").strip()
    if n: return n
    num = a.get("route_number")
    if num: return SIGN.get(a.get("route_signing"), "Route ") + str(num)
    return ""

def load(st):
    url = f"https://geo.dot.gov/server/rest/services/Hosted/HPMS_FULL_{st}_{YEAR}/FeatureServer/0"
    where = "speed_limit>=5 AND speed_limit<=90"
    merged, cur, off, raw, seen = [], None, 0, 0, set()
    def flush():
        nonlocal cur
        if cur: merged.append(cur)
        cur = None
    while True:
        q = urllib.parse.urlencode({"where": where, "outFields": "objectid,speed_limit,route_name,route_number,route_signing,route_id,begin_point",
            "outSR": 4326, "geometryPrecision": 5, "maxAllowableOffset": 0.00003, "orderByFields": "route_id,begin_point,objectid",
            "resultRecordCount": 2000, "resultOffset": off, "f": "json"})
        body = json.loads(get(f"{url}/query?{q}"))
        if "error" in body: raise RuntimeError(f"{st}: {body['error']}")
        feats = body.get("features", [])
        if not feats: break
        off += len(feats)
        for f in feats:
            a = f["attributes"]
            for path in (f.get("geometry") or {}).get("paths", []):
                if len(path) < 2: continue
                raw += 1
                k = (a.get("route_id"), a.get("speed_limit"))
                if cur and cur["k"] == k and cur["path"][-1] == path[0] and len(cur["path"]) + len(path) <= 40 \
                        and abs(path[-1][0] - cur["path"][0][0]) < 0.02 and abs(path[-1][1] - cur["path"][0][1]) < 0.02:
                    cur["path"].extend(path[1:])
                else:
                    flush()
                    oid = str(a["objectid"])
                    while oid in seen: oid += "b"
                    seen.add(oid)
                    cur = {"k": k, "id": oid, "mph": a["speed_limit"], "road": road(a), "path": list(path)}
    flush()
    total = 0
    for i in range(0, len(merged), 1500):
        feats = [{"attributes": {"o": m["id"], "s": m["mph"], "n": m["road"]}, "geometry": {"paths": [m["path"]]}} for m in merged[i:i + 1500]]
        payload = json.dumps({"p_token": token, "p_region": st, "p_source": "fhwa-hpms", "p_county": None, "p_oid": "o",
                              "p_speed": "s", "p_name": "n", "body": {"features": feats}}).encode()
        total += json.loads(get(f"{base}/rest/v1/rpc/tmp_import_region_page", payload,
                                {"apikey": key, "Authorization": f"Bearer {key}", "Content-Type": "application/json"}))
    print(f"{st} raw={raw} merged={len(merged)} stored={total}", flush=True)

for st in sys.argv[1:]:
    try:
        load(st)
    except Exception as e:
        print(f"{st} FAILED {e}", flush=True)
print("DONE", flush=True)
