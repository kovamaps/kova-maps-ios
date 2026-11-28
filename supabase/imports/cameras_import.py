#!/usr/bin/env python3
"""Enforcement cameras from official open data, as SQL upserts for public.enforcement_cameras.

Usage: cameras_import.py SOURCE [--upload]   (SOURCE: a key of SOURCES; without --upload, rows as JSON)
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
    data = checked(get(url, {"where": "ACTIVE_STATUS='Active'", "outFields": "*", "returnGeometry": "false",
                     "f": "json", "resultRecordCount": 5000}), url)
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


class ImportFailed(RuntimeError):
    """The source could not be read completely; nothing may be replaced."""


def travel_bearing(*texts):
    """The one direction of travel a camera's text names (NB, N/B, Northbound, North Bound, or a
    field that is only "N" or "South"), or None when it names none or several (a camera watching
    both ways is drawn as a disc)."""
    found = set()
    for text in texts:
        t = (text or "").upper().strip()
        bare = t.strip("() ")
        if bare in BOUND:
            found.add(bare)
        for m in re.finditer(r"\b(NE|NW|SE|SW|N|S|E|W)\s*/?\s*B\b", t):
            found.add(m.group(1))
        for m in re.finditer(r"\b(NORTH|SOUTH|EAST|WEST)(EAST|WEST)?\s*(BOUND)?\b", t):
            word = m.group(1) + (m.group(2) or "")
            if m.group(3) or bare == word:
                found.add(WORD[word])
    return BOUND[found.pop()] if len(found) == 1 else None


def checked(page, what):
    """An ArcGIS/REST response, refused when it is an error payload."""
    if not isinstance(page, dict) or "error" in page:
        raise ImportFailed(f"{what}: {page.get('error') if isinstance(page, dict) else page}")
    return page


def arcgis(url, where="1=1"):
    """Every feature of an ArcGIS layer, in WGS84, paged. Fails on an error payload or when the
    pages do not add up to the layer's own count."""
    expected = checked(get(url + "/query", {"where": where, "returnCountOnly": "true", "f": "json"}),
                       url)["count"]
    features, offset = [], 0
    while True:
        page = checked(get(url + "/query", {"where": where, "outFields": "*", "outSR": 4326, "f": "json",
                                            "resultOffset": offset, "resultRecordCount": 1000}), url)
        got = page.get("features", [])
        features += got
        if not page.get("exceededTransferLimit") or not got:
            break
        offset += len(got)
    if len(features) != expected:
        raise ImportFailed(f"{url}: got {len(features)} features, layer reports {expected}")
    return features


def mapped(source, field, table):
    """A kind looked up from a field's code; unknown codes are reported once and left out."""
    unknown = set()

    def kind(a):
        code = a.get(field)
        if code not in table and code not in unknown:
            unknown.add(code)
            print(f"  {source}: unknown {field} {code!r}, left out", file=sys.stderr)
        return table.get(code)
    return kind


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
            if ident is None:
                ident = f"{round(g['y'], 5)},{round(g['x'], 5)}"
            try:
                limit = int(float(limit)) if limit not in (None, "") else None
            except ValueError:
                limit = None
            yield {"id": f"{source}:{ident}", "source": source,
                   "kind": k, "lat": round(g["y"], 6), "lon": round(g["x"], 6),
                   "travel_bearing": travel_bearing(*(a.get(t) for t in texts)),
                   "mph": limit if k == "speed" and limit else None,
                   "name": (name(a) or "").strip().title() or None}
    return run


def socrata(source, url, kind, name, ident):
    """A Socrata dataset with latitude/longitude and first/second_approach columns. Fails when the
    rows fetched do not match the dataset's own count."""
    def run():
        with urllib.request.urlopen(url + "?$select=count(*)", timeout=60) as r:
            expected = int(next(iter(json.load(r)[0].values())))
        with urllib.request.urlopen(url + "?$limit=50000", timeout=60) as r:
            rows = json.load(r)
        if not isinstance(rows, list) or len(rows) != expected:
            raise ImportFailed(f"{url}: got {len(rows)} rows, dataset reports {expected}")
        for a in rows:
            if not a.get("latitude") or not a.get("longitude"):
                continue
            yield {"id": f"{source}:{ident(a)}", "source": source, "kind": kind,
                   "lat": float(a["latitude"]), "lon": float(a["longitude"]),
                   "travel_bearing": travel_bearing(a.get("first_approach"), a.get("second_approach"),
                                                    a.get("third_approach")),
                   "mph": None, "name": (name(a) or "").strip().title() or None}
    return run


ABBR = {"street": "St", "avenue": "Ave", "boulevard": "Blvd", "road": "Rd", "drive": "Dr",
        "parkway": "Pkwy", "lane": "Ln", "highway": "Hwy", "turnpike": "Tpke", "place": "Pl",
        "court": "Ct", "square": "Sq", "terrace": "Ter", "circle": "Cir"}
SHORT = {v.lower(): k for k, v in ABBR.items()}
PREFIX = {"n": "North", "s": "South", "e": "East", "w": "West"}


def _split_prefix(name):
    """(N/S/E/W or None, the rest) of a street name: "S. Dale Mabry Highway" -> ("S", ...)."""
    words = name.strip().split()
    if len(words) > 1:
        m = re.fullmatch(r"(north|south|east|west|n|s|e|w)\.?", words[0], re.I)
        if m:
            return m.group(1)[0].upper(), words[1:]
    return None, words


def street_pattern(name):
    """An OSM name regex (POSIX ERE, matched case-insensitively) for a street as an agency writes
    it. A stated N/S/E/W prefix is kept (N. 30th Street never matches South 30th Street); with no
    prefix any prefix is allowed. Each suffix word may be spelled out or abbreviated, anywhere in
    the name, and periods are optional."""
    prefix, words = _split_prefix(name)
    out = []
    for w in words:
        bare = w.rstrip(".").lower()
        full = bare if bare in ABBR else SHORT.get(bare)
        if full:
            out.append(f"({full.title()}|{ABBR[full]})[.]?")
        else:
            out.append(re.sub(r"[^A-Za-z0-9'.-]", "", w).replace(".", "[.]?"))
    head = f"({PREFIX[prefix.lower()]}|{prefix}[.]?) " if prefix else "((North|South|East|West|[NSEW][.]?) )?"
    return "^" + head + " ".join(out) + "$"


class OverpassError(ImportFailed):
    pass


def _meters(a, b):
    import math
    return math.hypot(a[0] - b[0], (a[1] - b[1]) * math.cos(math.radians(a[0]))) * 111000


def clusters(nodes, radius=150):
    """Shared nodes grouped into crossings: nodes within radius metres of a group's first node join
    it. A dual carriageway gives one group of several nodes; two places give two groups."""
    groups = []
    for n in nodes:
        p = (n["lat"], n["lon"])
        for g in groups:
            if _meters(g[0], p) < radius:
                g.append(p)
                break
        else:
            groups.append([p])
    return groups


def crossing(nodes):
    """(point, reason): the mean of the shared nodes when they form exactly one crossing, else
    (None, "none" | "ambiguous")."""
    groups = clusters(nodes)
    if not groups:
        return None, "none"
    if len(groups) > 1:
        return None, "ambiguous"
    g = groups[0]
    return (round(sum(p[0] for p in g) / len(g), 6), round(sum(p[1] for p in g) / len(g), 6)), None


def road_axis(ways, point, within=80):
    """The bearing (0-180) of the segment of these OSM ways (out geom) nearest the point, or None."""
    import math
    best = None
    for w in ways:
        geo = w.get("geometry") or []
        for p, q in zip(geo, geo[1:]):
            mid = ((p["lat"] + q["lat"]) / 2, (p["lon"] + q["lon"]) / 2)
            d = min(_meters(point, (p["lat"], p["lon"])), _meters(point, (q["lat"], q["lon"])), _meters(point, mid))
            if d < within and (best is None or d < best[0]):
                dy = q["lat"] - p["lat"]
                dx = (q["lon"] - p["lon"]) * math.cos(math.radians(p["lat"]))
                best = (d, math.degrees(math.atan2(dx, dy)) % 180)
    return best[1] if best else None


def fits_axis(bearing, axis, tolerance=45):
    """Whether a direction of travel runs along a road whose axis is given (0-180)."""
    diff = abs((bearing - axis) % 180)
    return min(diff, 180 - diff) <= tolerance


def overpass_intersection(a, b, bbox, budget=240):
    """Where OSM roads named a and b meet inside bbox (s,w,n,e), as {"point", "reason", "ways"}:
    the point is None with reason "none" when they share no node and "ambiguous" when the shared
    nodes form more than one crossing. "ways" are road a's ways through the crossing, with
    geometry. Raises OverpassError when every server fails or the budget (seconds) runs out, so
    a partial pull never reaches the table."""
    import time
    key = (a.lower(), b.lower(), bbox)
    if key in OVERPASS_CACHE:
        return OVERPASS_CACHE[key]
    query = f"""[out:json][timeout:60];
way[highway][name~"{street_pattern(a)}",i]({bbox})->.wa; node(w.wa)->.na;
way[highway][name~"{street_pattern(b)}",i]({bbox})->.wb; node(w.wb)->.nb;
node.na.nb->.x; .x out; way.wa(bn.x); out geom;"""
    deadline = time.monotonic() + budget
    elements = None
    for attempt in range(6):
        remaining = deadline - time.monotonic()
        if remaining <= 5:
            break
        endpoint = OVERPASS[attempt % len(OVERPASS)]
        try:
            req = urllib.request.Request(endpoint, urllib.parse.urlencode({"data": query}).encode(),
                                         {"User-Agent": "kova-camera-import/1.0"})
            with urllib.request.urlopen(req, timeout=min(90, remaining)) as r:
                elements = json.load(r)["elements"]
            break
        except Exception as e:  # HTTP 429/504, timeouts: logged apart from "no match"
            print(f"  overpass error ({endpoint.split('/')[2]}): {a} & {b}: {e}", file=sys.stderr)
            time.sleep(min(3 * (attempt + 1), max(0, deadline - time.monotonic())))
    if elements is None:
        raise OverpassError(f"Overpass failed for {a} & {b}")
    point, reason = crossing([e for e in elements if e["type"] == "node"])
    OVERPASS_CACHE[key] = result = {"point": point, "reason": reason,
                                    "ways": [e for e in elements if e["type"] == "way"]}
    return result


OVERPASS = ["https://overpass-api.de/api/interpreter", "https://maps.mail.ru/osm/tools/overpass/api/interpreter"]
OVERPASS_CACHE = {}


def norm_street(s):
    """A street name compared loosely: lower case, no periods, suffixes and N/S/E/W abbreviated."""
    words = re.sub(r"[.,]", "", (s or "").lower()).split()
    out = []
    for i, w in enumerate(words):
        if w in ABBR:
            w = ABBR[w].lower()
        elif w in ("north", "south", "east", "west"):
            w = w[0]
        out.append(w)
    return " ".join(out)


def in_bbox(lat, lon, bbox):
    s, w, n, e = (float(x) for x in bbox.split(","))
    return s <= lat <= n and w <= lon <= e


def geocode_ok(hit, number, street, city, bbox):
    """Whether a Nominatim hit is the address asked for: same house number, same street (after
    norm_street), same locality and inside the source's bbox."""
    a = hit.get("address", {})
    if number not in {x.strip() for x in re.split(r"[;,]", a.get("house_number", ""))}:
        return False
    if norm_street(a.get("road")) != norm_street(street):
        return False
    town = city.split(",")[0].strip().lower()
    places = {(a.get(k) or "").lower() for k in ("city", "town", "village", "municipality", "hamlet")}
    if town not in places:
        return False
    return in_bbox(float(hit["lat"]), float(hit["lon"]), bbox)


def _cache_path():
    import os
    base = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    return os.path.join(base, "kova-camera-import", "nominatim.json")


def nominatim_address(address, city, bbox):
    """A street address placed by OpenStreetMap's Nominatim geocoder, only on a hit that passes
    geocode_ok. Searches are bounded to the bbox, one a second and cached on disk across runs,
    per Nominatim's usage policy."""
    import os
    import time
    m = re.fullmatch(r"(\d+)\s+(.+)", address.strip())
    if not m:
        return None
    path = _cache_path()
    try:
        with open(path) as f:
            cache = json.load(f)
    except (OSError, ValueError):
        cache = {}
    s, w, n, e = bbox.split(",")
    key = f"{address}|{city}|{bbox}"
    if key not in cache:
        time.sleep(1.1)
        req = urllib.request.Request("https://nominatim.openstreetmap.org/search?" + urllib.parse.urlencode(
            {"q": f"{address}, {city}", "format": "jsonv2", "addressdetails": 1, "limit": 5,
             "countrycodes": "us", "viewbox": f"{w},{n},{e},{s}", "bounded": 1}),
            headers={"User-Agent": "kova-camera-import/1.0"})
        with urllib.request.urlopen(req, timeout=60) as r:
            cache[key] = json.load(r)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.{os.getpid()}.tmp"
        with open(tmp, "w") as f:
            json.dump(cache, f)
        os.replace(tmp, path)
    for hit in cache[key]:
        if geocode_ok(hit, m.group(1), m.group(2), city, bbox):
            return round(float(hit["lat"]), 6), round(float(hit["lon"]), 6)
    return None


def unique_slug(entry, seen):
    slug = re.sub(r"[^a-z0-9]+", "-", entry.lower()).strip("-")
    seen[slug] = seen.get(slug, 0) + 1
    return slug if seen[slug] == 1 else f"{slug}-{seen[slug]}"


def listed(source, kind, bbox, city, entries, mph=None, blocks=False):
    """Cameras an agency lists only as text. An entry "Street A & Street B" (or "A at B") is placed
    where OSM's two named roads meet (Overpass); any other entry is a street address placed by
    Nominatim. A direction in the entry (SB, Northbound) becomes travel_bearing, but only when it
    runs along road A at the crossing in OSM; otherwise it is dropped. With blocks, entries are
    "N block of Street" and are named as approximate. Entries that cannot be placed confidently
    are reported and left out; a failed Overpass server fails the whole source."""
    def run():
        seen = {}
        for entry in entries:
            bearing = travel_bearing(entry)
            clean = re.sub(r"\b(NB|SB|EB|WB|[NSEW]/B|(North|South|East|West) ?bound)\b", "", entry, flags=re.I)
            clean = re.sub(r"\s+", " ", clean).strip()
            clean = re.sub(r"\s+at\s+", " & ", clean)
            if " & " in clean:
                a, b = (x.strip() for x in clean.split(" & ", 1))
                hit = overpass_intersection(a, b, bbox)
                point = hit["point"]
                if not point:
                    print(f"  {source}: {hit['reason']} crossing for {entry}", file=sys.stderr)
                    continue
                if bearing is not None:
                    axis = road_axis(hit["ways"], point)
                    if axis is None or not fits_axis(bearing, axis):
                        print(f"  {source}: direction of {entry} does not fit the road (axis {axis}), "
                              "kept without direction", file=sys.stderr)
                        bearing = None
            else:
                point = nominatim_address(clean, city, bbox)
                if not point:
                    print(f"  {source}: no confident address match for {entry}", file=sys.stderr)
                    continue
            name = f"{entry} block (approximate)" if blocks else entry
            yield {"id": f"{source}:{unique_slug(entry, seen)}", "source": source, "kind": kind,
                   "lat": point[0], "lon": point[1], "travel_bearing": bearing, "mph": mph, "name": name}
    return run


def kml_points(data):
    """(name, description, lat, lon) of every Point placemark in KML bytes (or a KMZ), parsed with
    the document's own namespace."""
    import io
    import xml.etree.ElementTree as ET
    import zipfile
    if data[:2] == b"PK":
        z = zipfile.ZipFile(io.BytesIO(data))
        data = z.read(next(n for n in z.namelist() if n.endswith(".kml")))
    root = ET.fromstring(data)
    ns = root.tag[1:].split("}")[0] if root.tag.startswith("{") else ""
    k = (lambda t: f"{{{ns}}}{t}") if ns else (lambda t: t)
    for pm in root.iter(k("Placemark")):
        coords = pm.find(f"{k('Point')}/{k('coordinates')}")
        if coords is None or not (coords.text or "").strip():
            continue
        lon, lat = (float(x) for x in coords.text.strip().split(",")[:2])
        yield ((pm.findtext(k("name")) or "").strip(), (pm.findtext(k("description")) or "").strip(),
               round(lat, 6), round(lon, 6))


def kml_placemarks(url):
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 (kova-camera-import)"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return list(kml_points(r.read()))


def deldot_approaches(desc):
    """(place, sorted monitored bounds) from a DelDOT placemark description such as
    "Route 13 &amp; Route 72<br>Monitored: NBT, NBL, SBT" (NBT and NBL are both NB)."""
    import html
    desc = html.unescape(desc)
    place, _, rest = re.sub(r"<br\s*/?>", "<br>", desc, flags=re.I).partition("<br>")
    monitored = re.search(r"Monitored:\s*([^<]*)", rest)
    bounds = sorted({m[:2] for m in re.findall(r"\b(NB|SB|EB|WB)[TLR]?\b", monitored.group(1))}) \
        if monitored else []
    return place.strip(), bounds


def deldot():
    """DelDOT Electronic Red Light Safety Program: its KMZ of monitored intersections and approaches
    (deldot.gov/Programs/red_light). One row per monitored direction at DelDOT's point for the
    intersection."""
    url = "https://deldot.gov/Programs/red_light/pdfs/ERLSP_Location.kmz"
    for name, desc, lat, lon in kml_placemarks(url):
        place, bounds = deldot_approaches(desc)
        for b in bounds or [None]:
            yield {"id": f"de_deldot:{name.split('_')[0]}:{b or 'all'}", "source": "de_deldot",
                   "kind": "red_light", "lat": lat, "lon": lon,
                   "travel_bearing": BOUND[b[0]] if b else None, "mph": None, "name": place}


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
        texts=("Direction",), mph=lambda a: a.get("BeaconSpeedLimit") or a.get("NonSchoolSpeedLimit"),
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
    # Seattle SDOT Automatic Traffic Safety Cameras (active view): red-light, school-zone and
    # full-time speed, transit-lane cameras. Block-the-box cameras have no kind and are left out.
    "wa_seattle": layer("wa_seattle",
        "https://services.arcgis.com/ZOyb2t4B0UYuYNYH/arcgis/rest/services/Automatic_Traffic_Safety_Cameras_(ATSC)_view/FeatureServer/0",
        lambda a: {"Red Light": "red_light", "Fixed School Zone": "speed", "Full-Time Speed": "speed",
                   "Transit Lane": "bus_lane"}.get(a.get("Camera_Type")),
        lambda a: a["SPD_Camera_Name"], texts=("SPD_Camera_Name",)),
    # Bellevue WA Transportation speed safety cameras (only those issuing citations).
    "wa_bellevue": layer("wa_bellevue",
        "https://services1.arcgis.com/EYzEZbDhXZjURPbP/arcgis/rest/services/Speed_Safety_Cameras/FeatureServer/0",
        "speed", lambda a: a["ClosestIntersection"], mph=lambda a: a.get("SpeedLimit"),
        keep=lambda a: a.get("OperationalStatus") == "Issuing Citations"),
    # City of New Orleans traffic safety cameras (red-light, school-zone and other speed).
    "la_new_orleans": layer("la_new_orleans",
        "https://services.arcgis.com/VhMjCzR3cIjEkh7L/arcgis/rest/services/Traffic_Safety_Cameras_for_Orleans_Parish/FeatureServer/0",
        mapped("la_new_orleans", "FUNCTION_", {"Red Light Camera": "red_light", "Speed Camera": "speed",
                                               "School Zone Speed Camera": "speed"}),
        lambda a: a["CAMLOC"], texts=("DIR",), mph=lambda a: a.get("CSL")),
    # City of Boulder CO red-light cameras.
    "co_boulder": layer("co_boulder",
        "https://services.arcgis.com/ePKBjXrBZ2vEEgWd/arcgis/rest/services/Red_Light_Cameras_PUBLIC_VIEW/FeatureServer/0",
        "red_light", lambda a: a["Location"], texts=("Location",)),
    # Town of Hamden CT automated traffic enforcement safety devices (town GIS). The layer has no
    # camera type, so only sites the town names as a school zone (certainly speed) are kept.
    "ct_hamden": layer("ct_hamden",
        "https://services7.arcgis.com/5UWZI2tAQt1CsRiC/arcgis/rest/services/Automated_Traffic_Enforcement_Safety_Devices_(ATESD)/FeatureServer/0",
        "speed", lambda a: a["Location"], keep=lambda a: "school zone" in (a.get("Location") or "").lower()),
    # Montgomery County MD Police Department speed cameras (active sites) and red-light cameras
    # (not deactivated), from the department's own ArcGIS layers.
    "md_montgomery_speed": layer("md_montgomery_speed",
        "https://services2.arcgis.com/gEFt9c3jUfWMXCEP/arcgis/rest/services/SpeedCameras_2024/FeatureServer/1",
        "speed", lambda a: f"{a.get('Block') or ''} {a['Street_Name']}", texts=("Street_Name",),
        mph=lambda a: a.get("Speed_limit"), keep=lambda a: a.get("ActiveYN") == "Active"),
    "md_montgomery_redlight": layer("md_montgomery_redlight",
        "https://services2.arcgis.com/gEFt9c3jUfWMXCEP/arcgis/rest/services/RedLightCameras_2024/FeatureServer/0",
        "red_light", lambda a: a["LocationsDescription"], texts=("LocationsDescription",),
        keep=lambda a: not a.get("DeactivationDate")),
    # CTDOT work-zone speed cameras are not loaded: CTDOT publishes only approximate points that
    # move with the work zone.
    # Philadelphia Parking Authority red-light cameras: the 34 enforced intersections in the PPA's
    # Red Light Report 2024 (philapark.org), placed where OSM's two named roads meet (Overpass).
    # Street names as the PPA writes them (Gray Ferry corrected to Grays Ferry, Lindbergh Avenue to
    # Lindbergh Boulevard). One point per intersection; the report gives no approaches.
    "pa_philadelphia_redlight": listed("pa_philadelphia_redlight", "red_light",
        "39.86,-75.29,40.14,-74.95", "Philadelphia, PA", [
        "Grant Avenue & Roosevelt Boulevard",
        "Red Lion Road & Roosevelt Boulevard",
        "Cottman Avenue & Roosevelt Boulevard",
        "South Broad Street & Oregon Avenue",
        "South 34th Street & Grays Ferry Avenue",
        "North Mascher Street & Roosevelt Boulevard",
        "Levick Street & Roosevelt Boulevard",
        "Rhawn Street & Roosevelt Boulevard",
        "Welsh Road & Roosevelt Boulevard",
        "Southampton Road & Roosevelt Boulevard",
        "North 9th Street & Roosevelt Boulevard",
        "North Broad Street & Hunting Park Avenue",
        "South 58th Street & Walnut Street",
        "South Broad Street & South Penn Square",
        "North Broad Street & John F. Kennedy Boulevard",
        "Rising Sun Avenue & Adams Avenue",
        "Castor Avenue & Aramingo Avenue",
        "York Street & Aramingo Avenue",
        "Henry Avenue & Walnut Lane",
        "North Broad Street & Vine Street",
        "Island Avenue & Lindbergh Boulevard",
        "Grant Avenue & Academy Road",
        "Bustleton Avenue & Byberry Road",
        "Knights Road & Woodhaven Road",
        "Byberry Road & Worthington Road",
        "Ogontz Avenue & Stenton Avenue",
        "Island Avenue & Bartram Avenue",
        "North 2nd Street & Erie Avenue",
        "South 26th Street & Penrose Avenue",
        "Belmont Avenue & Parkside Avenue",
        "Rising Sun Avenue & Levick Street",
        "South 70th Street & Lindbergh Boulevard",
        "North 31st Street & Spring Garden Street",
        "North 52nd Street & Lancaster Avenue",
    ]),
    # Providence RI school-zone speed cameras (portable units): the 19 current locations in the
    # city's 26 Aug 2025 notice (providenceri.gov). Intersections placed where OSM's two named roads
    # meet (Overpass), street addresses by Nominatim; "across from N" is placed at N.
    "ri_providence": listed("ri_providence", "speed", "41.77,-71.48,41.87,-71.37", "Providence, RI", [
        "Union Avenue & Waverly Street", "156 Reservoir Ave", "500 Hope St",
        "Hartford Avenue & Longo Street", "Prairie Avenue & Ocean Street", "Eaton Street & Roslyn Avenue",
        "812 Douglas Ave", "961 Eddy St", "Dexter Street & Daboll Street", "93 Cranston St",
        "187 Douglas Ave", "179 Thurbers Ave", "Blackstone Boulevard SB & University Avenue",
        "331 Hope St", "Bridgham Street & Fales Street", "Branch Avenue & Burleigh Street",
        "417 Charles St", "301 Butler Ave", "114 Olney St",
    ]),
    # Tampa Police "Stop On Red Tampa" red-light cameras: the 52 approaches listed on tampa.gov
    # (updated 21 May 2024), each placed where OSM's two named roads meet (Overpass), with the
    # approach the city names as travel_bearing where it runs along that road in OSM (Dale Mabry's
    # "Eastbound"/"Westbound" entries do not, so they keep no direction).
    "fl_tampa": listed("fl_tampa", "red_light", "27.82,-82.65,28.17,-82.25", "Tampa, FL", [
        "Eastbound E. Fowler Avenue at N. Nebraska Avenue",
        "Westbound E. Busch Boulevard at N. Nebraska Avenue",
        "Southbound N. Nebraska Avenue at E. Busch Boulevard",
        "Northbound N. Nebraska Avenue at E. Fowler Avenue",
        "Westbound E. Hillsborough Avenue at N. Nebraska Avenue",
        "Northbound N. Nebraska Avenue at E. Hillsborough Avenue",
        "Eastbound E. Hillsborough Avenue at N. 40th Street",
        "Westbound E. Hillsborough Avenue at N. 40th Street",
        "Northbound N. 40th Street at E. Hillsborough Avenue",
        "Eastbound E. Hillsborough Avenue at N. 22nd Street",
        "Westbound E. Hillsborough Avenue at N. 22nd Street",
        "Eastbound W. Waters Avenue at N. Florida Avenue",
        "Southbound N. Florida Avenue at E. Waters Avenue",
        "Northbound N. Florida Avenue at E. Waters Avenue",
        "Southbound N. Florida Avenue at E. Busch Boulevard",
        "Eastbound E. Busch Boulevard at N. Florida Avenue",
        "Westbound E. Busch Boulevard at N. Florida Avenue",
        "Westbound W. Waters Avenue at N. Armenia Avenue",
        "Southbound N. Armenia Avenue at W. Waters Avenue",
        "Eastbound W. Waters Avenue at N. Armenia Avenue",
        "Northbound N. Armenia Avenue at W. Hillsborough Avenue",
        "Southbound N. Himes Avenue at W. Hillsborough Avenue",
        "Northbound N. Lois Avenue at W. Hillsborough Avenue",
        "Eastbound E. Adamo Drive at S. 50th Street",
        "Northbound S. 50th Street at E. Adamo Drive",
        "Southbound S. 50th Street at E. Adamo Drive",
        "Eastbound W. Kennedy Boulevard at N. Ashley Drive",
        "Eastbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Northbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Southbound S. Dale Mabry Highway at W. Gandy Boulevard",
        "Eastbound W. Gandy Boulevard at S. Dale Mabry Highway",
        "Eastbound N. Dale Mabry Highway at W. Columbus Drive",
        "Westbound N. Dale Mabry Highway at W. Columbus Drive",
        "Southbound S. Manhattan Avenue at W. Gandy Boulevard",
        "Eastbound W. Gandy Boulevard at S. Manhattan Avenue",
        "Westbound W. Gandy Boulevard at S. Manhattan Avenue",
        "Westbound W. Gandy Boulevard at S. Westshore Boulevard",
        "Eastbound W. Gandy Boulevard at S. Westshore Boulevard",
        "Northbound S. Westshore Boulevard at W. Gandy Boulevard",
        "Eastbound E. Busch Boulevard at N. Nebraska Avenue",
        "Northbound S. Dale Mabry Highway at W. Gandy Boulevard",
        "Southbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Eastbound E. Fowler Avenue at N. 30th Street",
        "Westbound E. Fowler Avenue at N. 30th Street",
        "Northbound N. 30th Street at E. Fowler Avenue",
        "Southbound N. 30th Street at E. Fowler Avenue",
        "Northbound S. Howard Avenue at W. Kennedy Boulevard",
        "Eastbound W. Kennedy Boulevard at S. Howard Avenue",
        "Westbound E. Hillsborough Avenue at N. Florida Avenue",
        "Southbound N. Westshore Boulevard at W. Kennedy Boulevard",
        "Eastbound W. Kennedy Boulevard at N. Westshore Boulevard",
        "Westbound W. Kennedy Boulevard at N. Westshore Boulevard",
    ]),
    # DelDOT red-light cameras (see deldot()). The KMZ dates from 2017, but every one of its 46
    # intersections is on the program's current location list (checked Nov 2026); the 15 sites
    # added in 2026 are not in it and are not loaded.
    "de_deldot": deldot,
    # Fairfax County VA is not loaded: its only machine-readable list is a Google My Maps layer,
    # whose terms give no clear permission to reuse the data.
    # Richmond VA school-zone safety (speed) cameras: the 13 school-zone blocks on
    # rva.gov/police/safety-camera-program (2026; two cameras per zone, one point here). Each
    # "N block of Street" is placed by Nominatim at house number N, kept only on a house match.
    "va_richmond": listed("va_richmond", "speed", "37.45,-77.6,37.62,-77.38", "Richmond, VA", blocks=True, entries=[
        "7900 Forest Hill Avenue", "1600 Laburnum Avenue", "6300 Jahnke Road", "4400 Cary Street Road",
        "4500 Grove Avenue", "3800 Chamberlayne Avenue", "1000 Mosby Street", "3400 Semmes Avenue",
        "4000 Midlothian Turnpike", "6300 Hull Street Road", "3100 Midlothian Turnpike",
        "3400 Hopkins Road", "1300 Malvern Avenue",
    ]),
    # Miami Beach Police red-light cameras: the 10 intersections and directions of travel on
    # miamibeachfl.gov/yourmbpd/services/camera-enforcement-violations (2025), placed where OSM's
    # two named roads meet (Overpass).
    "fl_miami_beach": listed("fl_miami_beach", "red_light", "25.76,-80.16,25.88,-80.11", "Miami Beach, FL", [
        "17th Street & Washington Ave Eastbound",
        "Indian Creek Dr & Abbott Ave Southbound",
        "Alton Rd & Chase Ave Northbound",
        "Indian Creek Dr & 63rd Street Southbound",
        "Prairie Ave & 41st Street Northbound",
        "Indian Creek Dr & 71st Street Northbound",
        "23rd Street & Prairie Ave Westbound",
        "17th Street & Alton Rd Westbound",
        "Dade Blvd & Washington Ave Eastbound",
        "Washington Ave & 17th Street Southbound",
    ]),
}

def check_rows(source, rows):
    """Refuses an empty pull or one with repeated ids, before anything is sent."""
    if not rows:
        raise ImportFailed(f"{source}: no rows; nothing replaced")
    seen, dupes = set(), set()
    for r in rows:
        (dupes if r["id"] in seen else seen).add(r["id"])
    if dupes:
        raise ImportFailed(f"{source}: repeated ids {sorted(dupes)[:5]}; nothing replaced")


def upload(source, rows):
    """Through the temporary token-guarded tmp_import_cameras function (KOVA_IMPORT_TOKEN,
    SUPABASE_URL, SUPABASE_ANON_KEY from the environment). An empty non-replacing call clears the
    source's staged rows, each batch is staged, and the final batch (p_replace) swaps the whole
    staged source in for the live one in one transaction, so a failed run leaves the table as it was."""
    import os
    check_rows(source, rows)
    url = os.environ["SUPABASE_URL"].rstrip("/") + "/rest/v1/rpc/tmp_import_cameras"
    key = os.environ["SUPABASE_ANON_KEY"]

    def call(batch, replace):
        body = json.dumps({"p_token": os.environ["KOVA_IMPORT_TOKEN"], "p_source": source,
                           "p_rows": batch, "p_replace": replace}).encode()
        req = urllib.request.Request(url, body, {"apikey": key, "Authorization": "Bearer " + key,
                                                 "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=120) as r:
            return json.load(r)

    batches = [rows[i:i + 1000] for i in range(0, len(rows), 1000)]
    call([], False)
    for i, batch in enumerate(batches):
        total = call(batch, i == len(batches) - 1)
    if total != len(rows):
        raise ImportFailed(f"{source}: replaced with {total} rows, expected {len(rows)}")
    return total


if __name__ == "__main__":
    source = sys.argv[1]
    rows = list(SOURCES[source]())
    check_rows(source, rows)
    print(f"{source}: {len(rows)} cameras, {sum(r['travel_bearing'] is not None for r in rows)} with direction",
          file=sys.stderr)
    if "--upload" in sys.argv:
        print(f"uploaded {upload(source, rows)}", file=sys.stderr)
    else:
        json.dump(rows, sys.stdout, indent=1)
