"""County or city street speed limits, fetched on this machine and handed to the database a page at a time.

    KOVA_IMPORT_TOKEN=... python3 -I supabase/imports/arcgis_speed_pages.py <source> <COUNTY> <layer url> <oid field> <speed field> <name field> [where]

For layers whose server the database cannot reach itself (a TLS handshake it fails, a firewall):
the same rows imports.arcgis_speeds would load (see local_speed_limits.sql), through
public.tmp_import_fl_page, a token-guarded wrapper round imports.load_page that exists only while
importing. Run from the repo root (reads Secrets.xcconfig). Safe to re-run: rows are upserted.
`where` defaults to "<speed> >= 5 AND <speed> <= 90"; give one for a text speed field."""
import json, os, re, sys, time, urllib.parse, urllib.request
source, county, url, oid, speed, name = sys.argv[1:7]
where = sys.argv[7] if len(sys.argv) > 7 else f"{speed}>=5 AND {speed}<=90"
cfg = open("Secrets.xcconfig").read()
def val(k): return re.search(rf"^{k}\s*=\s*(.+)$", cfg, re.M).group(1).strip().replace("/$()/", "//")
base, key = val("SUPABASE_URL"), val("SUPABASE_ANON_KEY")
if not base.startswith("http"): base = "https://" + base.split("//")[-1]
token = os.environ["KOVA_IMPORT_TOKEN"]

def get(u, data=None, headers={}):
    for attempt in range(6):
        try:
            return urllib.request.urlopen(urllib.request.Request(u, data=data, headers={"User-Agent": "kova-import", **headers}), timeout=180).read()
        except Exception:
            if attempt == 5: raise
            time.sleep(4 + attempt * 5)

off, rows = 0, 0
while True:
    q = urllib.parse.urlencode({"where": where, "outFields": f"{oid},{speed},{name}", "outSR": 4326, "geometryPrecision": 5,
        "maxAllowableOffset": 0.00003, "orderByFields": oid, "resultRecordCount": 2000, "resultOffset": off, "f": "json"})
    body = json.loads(get(f"{url}/query?{q}"))
    if "error" in body: raise RuntimeError(body["error"])
    feats = body.get("features", [])
    if not feats: break
    post = json.dumps({"p_token": token, "p_source": source, "p_county": county, "p_oid": oid, "p_speed": speed, "p_name": name,
                       "body": {"features": feats}}, separators=(",", ":")).encode()
    get(f"{base.rstrip('/')}/rest/v1/rpc/tmp_import_fl_page", post,
        {"Content-Type": "application/json", "apikey": key, "Authorization": f"Bearer {key}"})
    off += len(feats); rows += len(feats)
    print(f"  {source}: {rows} rows", flush=True)
print(f"{source}: {rows} rows fetched")
