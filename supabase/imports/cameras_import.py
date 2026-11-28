#!/usr/bin/env python3
"""Enforcement cameras from official open data, as SQL upserts for public.enforcement_cameras.

Usage: cameras_import.py SOURCE > out.sql   (SOURCE: dc)
Only agency-published camera positions are used; nothing is inferred from tickets or guessed.
travel_bearing is the direction of the traffic the camera enforces (the app points the beam
back at it).
"""
import json
import re
import sys
import urllib.parse
import urllib.request

BOUND = {"N": 0, "NE": 45, "E": 90, "SE": 135, "S": 180, "SW": 225, "W": 270, "NW": 315}


def get(url, params):
    with urllib.request.urlopen(url + "?" + urllib.parse.urlencode(params), timeout=60) as r:
        return json.load(r)


def q(v):
    if v is None:
        return "null"
    if isinstance(v, (int, float)):
        return repr(v)
    return "'" + str(v).replace("'", "''") + "'"


def dc():
    """DC DDOT Automated Safety Cameras (CC BY 4.0): speed, red-light and stop-sign cameras."""
    url = "https://maps2.dcgis.dc.gov/dcgis/rest/services/DCGIS_DATA/Public_Safety_WebMercator/MapServer/47/query"
    kinds = {"Speed": "speed", "Red Light": "red_light", "Stop Sign": "stop_sign"}
    data = get(url, {"where": "ACTIVE_STATUS='Active'", "outFields": "*", "returnGeometry": "false",
                     "f": "json", "resultRecordCount": 5000})
    for f in data["features"]:
        a = f["attributes"]
        kind = kinds.get(a.get("ENFORCEMENT_TYPE"))
        if not kind or a.get("CAMERA_STATUS") not in ("Live", "Warning"):
            continue
        if not a.get("CAMERA_LATITUDE") or not a.get("CAMERA_LONGITUDE"):
            continue
        desc = (a.get("LOCATION_DESCRIPTION") or "").strip()
        m = re.search(r"\b(NE|NW|SE|SW|N|S|E|W)\s*/\s*B\b", desc, re.I)
        mph = a.get("SPEED_LIMIT")
        yield {"id": f"dc:{a['OBJECTID']}", "source": "dc_ddot", "kind": kind,
               "lat": a["CAMERA_LATITUDE"], "lon": a["CAMERA_LONGITUDE"],
               "travel_bearing": BOUND[m.group(1).upper()] if m else None,
               "mph": int(mph) if kind == "speed" and mph else None, "name": desc.title() or None}


SOURCES = {"dc": dc}

def upload(source, rows):
    """Through the temporary token-guarded tmp_import_cameras function (KOVA_IMPORT_TOKEN,
    SUPABASE_URL, SUPABASE_ANON_KEY from the environment). Replaces the source's rows."""
    import os
    url = os.environ["SUPABASE_URL"].rstrip("/") + "/rest/v1/rpc/tmp_import_cameras"
    key = os.environ["SUPABASE_ANON_KEY"]
    total = 0
    for i in range(0, len(rows), 1000):
        body = json.dumps({"p_token": os.environ["KOVA_IMPORT_TOKEN"], "p_source": rows[0]["source"],
                           "p_rows": rows[i:i + 1000], "p_replace": i == 0}).encode()
        req = urllib.request.Request(url, body, {"apikey": key, "Authorization": "Bearer " + key,
                                                 "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=120) as r:
            total += json.load(r)
    return total


if __name__ == "__main__":
    source = sys.argv[1]
    rows = list(SOURCES[source]())
    print(f"{source}: {len(rows)} cameras, {sum(r['travel_bearing'] is not None for r in rows)} with direction",
          file=sys.stderr)
    if "--upload" in sys.argv:
        print(f"uploaded {upload(source, rows)}", file=sys.stderr)
    else:
        json.dump(rows, sys.stdout, indent=1)
