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


WORD = {"NORTH": "N", "SOUTH": "S", "EAST": "E", "WEST": "W", "NORTHEAST": "NE", "NORTHWEST": "NW",
        "SOUTHEAST": "SE", "SOUTHWEST": "SW"}


def travel_bearing(*texts):
    """The one direction of travel a camera's text names (NB, N/B, Northbound, "South"), or None
    when it names none or several (a camera watching both ways is drawn as a disc)."""
    found = set()
    for text in texts:
        t = (text or "").upper()
        for m in re.finditer(r"\b(NE|NW|SE|SW|N|S|E|W)\s*/?\s*B\b", t):
            found.add(m.group(1))
        for m in re.finditer(r"\b(NORTH|SOUTH|EAST|WEST)(EAST|WEST)?(BOUND)?\b", t):
            word = m.group(1) + (m.group(2) or "")
            if m.group(3) or t.strip() == word:
                found.add(WORD[word])
    return BOUND[found.pop()] if len(found) == 1 else None


def arcgis(url, where="1=1"):
    """Every feature of an ArcGIS layer, in WGS84, paged."""
    offset = 0
    while True:
        page = get(url + "/query", {"where": where, "outFields": "*", "outSR": 4326, "f": "json",
                                    "resultOffset": offset, "resultRecordCount": 1000})
        features = page.get("features", [])
        yield from features
        if not page.get("exceededTransferLimit") or not features:
            return
        offset += len(features)


def layer(source, url, kind, name, texts=(), mph=None, where="1=1", keep=lambda a: True):
    def run():
        for f in arcgis(url, where):
            a, g = f["attributes"], f.get("geometry") or {}
            if not g.get("x") or not g.get("y") or not keep(a):
                continue
            k = kind(a) if callable(kind) else kind
            if not k:
                continue
            limit = mph(a) if mph else None
            ident = a.get("OBJECTID", a.get("FID", a.get("ObjectId")))
            bearing = travel_bearing(*(a.get(t) for t in texts))
            if ident is None:
                ident = f"{k}@{round(g['y'], 5)},{round(g['x'], 5)}@{bearing}"
            try:
                # Posted limits are whole mph; a fractional value is rounded to the nearest.
                limit = int(round(float(limit))) if limit not in (None, "") else None
            except ValueError:
                limit = None
            yield {"id": f"{source}:{ident}", "source": source,
                   "kind": k, "lat": round(g["y"], 6), "lon": round(g["x"], 6),
                   "travel_bearing": bearing,
                   "mph": limit if k == "speed" and limit else None,
                   "name": (name(a) or "").strip().title() or None}
    return run


def socrata(source, url, kind, name, ident):
    """A Socrata dataset with latitude/longitude and first/second_approach columns."""
    def run():
        with urllib.request.urlopen(url + "?$limit=50000", timeout=60) as r:
            rows = json.load(r)
        for a in rows:
            if not a.get("latitude") or not a.get("longitude"):
                continue
            yield {"id": f"{source}:{ident(a)}", "source": source, "kind": kind,
                   "lat": float(a["latitude"]), "lon": float(a["longitude"]),
                   "travel_bearing": travel_bearing(a.get("first_approach"), a.get("second_approach"),
                                                    a.get("third_approach")),
                   "mph": None, "name": (name(a) or "").strip().title() or None}
    return run


BALTIMORE = "https://services3.arcgis.com/ZTvQ9NuONePFYofE/ArcGIS/rest/services"
SOURCES = {
    "dc": dc,
    # Chicago DOT speed and red-light cameras (city data portal).
    "il_chicago_speed": socrata("il_chicago_speed", "https://data.cityofchicago.org/resource/4i42-qv3h.json",
        "speed", lambda a: a.get("address"), lambda a: a.get("location_id") or a.get("id")),
    "il_chicago_redlight": socrata("il_chicago_redlight", "https://data.cityofchicago.org/resource/thvf-6diy.json",
        "red_light", lambda a: f"{a.get('intersection')} {a.get('first_approach') or ''}",
        lambda a: f"{a.get('intersection')}|{a.get('first_approach')}"),
    # Arlington County VA school-zone speed cameras (county DES open data).
    "va_arlington": layer("va_arlington",
        "https://arlgis.arlingtonva.us/arcgis/rest/services/Open_Data/od_DES_Signal_PhotoSpeed_Cameras_pnt/FeatureServer/0",
        "speed", lambda a: f"{int(a['AddressNumber'] or 0) or ''} {a['Street']} {a['Direction'] or ''}",
        # No limit: the camera enforces the 20 mph beacon limit only while the beacon flashes and
        # 30 otherwise, and one number would be wrong half the day.
        texts=("Direction",),
        keep=lambda a: a.get("Active") == "Yes" and not a.get("Retired")),
    # Baltimore City DOT ATVES: fixed and portable speed sites and red-light cameras.
    "md_baltimore_speed": layer("md_baltimore_speed", BALTIMORE + "/ATVES_Speed_Cameras_Fixed/FeatureServer/3",
        "speed", lambda a: a["Location"], texts=("Location",)),
    "md_baltimore_portable": layer("md_baltimore_portable", BALTIMORE + "/ATVES_Speed_Cameras_Portable/FeatureServer/1",
        "speed", lambda a: a["Location"], texts=("Location",)),
    "md_baltimore_redlight": layer("md_baltimore_redlight", BALTIMORE + "/Baltimore_ATVES_Red_Light_Camera/FeatureServer/0",
        "red_light", lambda a: a["Location"], texts=("Location",)),
    # Lakeland FL red-light cameras (city GIS).
    "fl_lakeland": layer("fl_lakeland",
        "https://services1.arcgis.com/mcbQY5xNGGGM1vBX/arcgis/rest/services/Red_Light_Cameras_and_Direction_WFL1/FeatureServer/7",
        "red_light", lambda a: f"{a['StrInt1']} @ {a['StrInt2']}", texts=("Direction",)),
    # Osceola County FL school-zone speed cameras.
    "fl_osceola": layer("fl_osceola",
        "https://services6.arcgis.com/9zKHLCgIwu2HFA5O/arcgis/rest/services/School_Speed_Camera_Locations___Sheet1/FeatureServer/0",
        "speed", lambda a: a["SCHOOL"], texts=("SCHOOL",)),
}

def upload(source, rows):
    """Through the temporary token-guarded tmp_import_cameras function (KOVA_IMPORT_TOKEN,
    SUPABASE_URL, SUPABASE_ANON_KEY from the environment). Replaces the source's rows."""
    import os
    url = os.environ["SUPABASE_URL"].rstrip("/") + "/rest/v1/rpc/tmp_import_cameras"
    key = os.environ["SUPABASE_ANON_KEY"]
    total = 0
    ids = [r["id"] for r in rows]
    if len(ids) != len(set(ids)):
        raise SystemExit(f"{source}: duplicate ids; nothing replaced")
    if not rows:
        raise SystemExit(f"{source}: no rows; nothing replaced")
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
