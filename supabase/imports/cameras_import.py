#!/usr/bin/env python3
"""Enforcement cameras from official agency data, published into public.enforcement_cameras.

Usage: cameras_import.py SOURCE [--upload [--allow-shrink]] [--stale-ok] [--refresh-placements]
  SOURCE is a key of SOURCES; without --upload, the rows are printed as JSON. --upload publishes
  as a session's temporary importer role (enforcement_cameras.sql). A run that would lose more than 10% of a source's rows is refused
  without --allow-shrink. Text-list sources are placed from the committed camera_placements.json
  only; --refresh-placements asks Overpass again for every entry and rewrites it.
  --upload reads KOVA_IMPORT_DSN (no password in it), KOVA_IMPORT_PASSWORD and KOVA_IMPORT_TOKEN
  from the environment; none of them reaches a command line.
Only agency-published camera positions are used; nothing is inferred from tickets or guessed.
travel_bearing is the direction of the traffic the camera enforces (the app points the beam
back at it).
"""
import datetime
import json
import os
import re
import sys
import urllib.parse
import urllib.request

BOUND = {"N": 0, "NE": 45, "E": 90, "SE": 135, "S": 180, "SW": 225, "W": 270, "NW": 315}


def get(url, params):
    with urllib.request.urlopen(url + "?" + urllib.parse.urlencode(params), timeout=60) as r:
        return json.load(r)


DC_URL = "https://maps2.dcgis.dc.gov/dcgis/rest/services/DCGIS_DATA/Public_Safety_WebMercator/MapServer/47"


def dc_eligible(a):
    """Whether a DDOT feed record is a camera the app alerts for: an enforcement type it shows,
    CAMERA_STATUS "Live" (issuing tickets; "Warning" sites only send warning notices, and
    "Configuration" and "Test" ones are not running), and not DEVICE_MOBILITY "Portable" (moved
    between sites). DDOT fills DEVICE_MOBILITY only on its newer records (Fixed or Portable since
    2023); a blank (None or a non-breaking space) records nothing, and no site code mixes a blank
    with Fixed or Portable. Every red-light and stop-sign record is blank, so a blank is read as a
    fixed installation, which those are."""
    mobility = (a.get("DEVICE_MOBILITY") or "").replace("\xa0", " ").strip()
    return (a.get("ENFORCEMENT_TYPE") in DC_KINDS and a.get("CAMERA_STATUS") == "Live"
            and mobility != "Portable" and bool(a.get("CAMERA_LATITUDE")) and bool(a.get("CAMERA_LONGITUDE")))


DC_KINDS = {"Speed": "speed", "Red Light": "red_light", "Stop Sign": "stop_sign"}


def dc():
    """DC DDOT Automated Safety Cameras (CC BY 4.0), filtered by dc_eligible."""
    for f in arcgis(DC_URL, "ACTIVE_STATUS='Active'"):
        a = f["attributes"]
        if not dc_eligible(a):
            continue
        kind = DC_KINDS[a["ENFORCEMENT_TYPE"]]
        desc = (a.get("LOCATION_DESCRIPTION") or "").strip()
        m = re.search(r"\b(NE|NW|SE|SW|N|S|E|W)\s*/\s*B\b", desc, re.I)
        mph = a.get("SPEED_LIMIT")
        yield {"id": f"dc:{a['OBJECTID']}", "source": "dc_ddot", "kind": kind,
               "lat": a["CAMERA_LATITUDE"], "lon": a["CAMERA_LONGITUDE"],
               "travel_bearing": BOUND[m.group(1).upper()] if m else None,
               "mph": int(mph) if kind == "speed" and mph else None, "name": nice(desc)}


def nice(text):
    """A place name in title case that keeps ordinals ("45th"), compass quadrants ("NE") and
    approach codes ("NB", "S/B") as they are written."""
    t = (text or "").strip().title()
    t = re.sub(r"\b(\d+)(St|Nd|Rd|Th)\b", lambda m: m.group(1) + m.group(2).lower(), t)
    t = re.sub(r"\b(Ne|Nw|Se|Sw|Nb|Sb|Eb|Wb)\b", lambda m: m.group(1).upper(), t)
    t = re.sub(r"\b([NSEW])/B\b", lambda m: m.group(1).upper() + "/B", t, flags=re.I)
    return t or None


WORD = {"NORTH": "N", "SOUTH": "S", "EAST": "E", "WEST": "W", "NORTHEAST": "NE", "NORTHWEST": "NW",
        "SOUTHEAST": "SE", "SOUTHWEST": "SW"}


class ImportFailed(RuntimeError):
    """The source could not be read completely; nothing may be replaced."""


def travel_bearing(*texts):
    """The one direction of travel a camera's text names (NB, N/B, Northbound, North Bound, or a
    field that is only "N" or "South"; "E B St" is a street, not EB), or None when it names none or
    several (a camera watching both ways is drawn as a disc).
    """
    return _bearing(texts)


def _bearing(texts):
    """See travel_bearing."""
    found = set()
    for text in texts:
        t = (text or "").upper().strip()
        bare = t.strip("() ")
        if bare in BOUND:
            found.add(bare)
        for m in re.finditer(r"\b(NE|NW|SE|SW|N|S|E|W)(?:\s*/\s*)?B\b", t):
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
    """Every feature of an ArcGIS layer, in WGS84, paged. The layer's object ids are fetched
    first; the import fails on an error payload, or unless the pages bring back exactly that set
    of ids, each once (a page skipped, repeated or shifted by an edit mid-pull)."""
    ids = checked(get(url + "/query", {"where": where, "returnIdsOnly": "true", "f": "json"}), url)
    field, expected = ids.get("objectIdFieldName"), ids.get("objectIds")
    if not field or not isinstance(expected, list):
        raise ImportFailed(f"{url}: no object ids")
    features, offset = [], 0
    while True:
        page = checked(get(url + "/query", {"where": where, "outFields": "*", "outSR": 4326, "f": "json",
                                            "resultOffset": offset, "resultRecordCount": 1000}), url)
        got = page.get("features", [])
        features += got
        if not page.get("exceededTransferLimit") or not got:
            break
        offset += len(got)
    got_ids = [f.get("attributes", {}).get(field) for f in features]
    if len(got_ids) != len(set(got_ids)) or set(got_ids) != set(expected):
        raise ImportFailed(f"{url}: got {len(got_ids)} features ({len(set(got_ids))} ids), "
                           f"layer has {len(expected)} ids")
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
                   "name": nice(name(a))}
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
                   "mph": None, "name": nice(name(a))}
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
    disk = "|".join(key)
    cached = None if REFRESH else _read_cache(_cache_path("overpass.json")).get(disk)
    if isinstance(cached, dict) and "result" in cached and (
            cached["result"]["point"] or time.time() - cached["at"] < NEGATIVE_TTL):
        hit = dict(cached["result"], point=tuple(cached["result"]["point"]) if cached["result"]["point"] else None)
        OVERPASS_CACHE[key] = hit
        return hit
    query = f"""[out:json][timeout:60];
way[highway][name~"{street_pattern(a)}",i]({bbox})->.wa; node(w.wa)->.na;
way[highway][name~"{street_pattern(b)}",i]({bbox})->.wb; node(w.wb)->.nb;
node.na.nb->.x; .x out; way.wa(bn.x); out geom;"""
    deadline = time.monotonic() + budget
    elements = None
    for attempt in range(2 * len(OVERPASS)):
        remaining = deadline - time.monotonic()
        if remaining <= 5:
            break
        endpoint = OVERPASS[attempt % len(OVERPASS)]
        try:
            req = urllib.request.Request(endpoint, urllib.parse.urlencode({"data": query}).encode(),
                                         {"User-Agent": "kova-camera-import/1.0"})
            with urllib.request.urlopen(req, timeout=min(90, remaining)) as r:
                elements = overpass_elements(json.load(r))
            break
        except Exception as e:  # HTTP 429/504, timeouts: logged apart from "no match"
            print(f"  overpass error ({endpoint.split('/')[2]}): {a} & {b}: {e}", file=sys.stderr)
            time.sleep(min(3 * (attempt + 1), max(0, deadline - time.monotonic())))
    if elements is None:
        raise OverpassError(f"Overpass failed for {a} & {b}")
    point, reason = crossing([e for e in elements if e["type"] == "node"])
    OVERPASS_CACHE[key] = result = {"point": point, "reason": reason,
                                    "ways": [e for e in elements if e["type"] == "way"]}
    cache_put(_cache_path("overpass.json"), disk, {"at": time.time(), "result": result})
    return result


def overpass_elements(body):
    """The elements of a complete Overpass answer. A remark (runtime error, timeout, out of
    memory) means the answer may be partial, so it raises and is retried, never read as "no
    crossing"."""
    if not isinstance(body, dict) or not isinstance(body.get("elements"), list):
        raise OverpassError("Overpass answer without elements")
    if body.get("remark"):
        raise OverpassError(f"Overpass partial answer: {body['remark'][:200]}")
    return body["elements"]


# The servers the app itself uses, tried in turn.
OVERPASS = ["https://overpass-api.de/api/interpreter", "https://overpass.kumi.systems/api/interpreter",
            "https://overpass.private.coffee/api/interpreter", "https://maps.mail.ru/osm/tools/overpass/api/interpreter"]
OVERPASS_CACHE = {}


def in_bbox(lat, lon, bbox):
    s, w, n, e = (float(x) for x in bbox.split(","))
    return s <= lat <= n and w <= lon <= e


def _cache_path(name):
    base = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    return os.path.join(base, "kova-camera-import", name)


NEGATIVE_TTL = 30 * 86400  # an answer that placed nothing is asked again after 30 days


def cache_entry(v):
    """A cache value as {"at", "hits"}; an old bare list has no date, so its misses are stale."""
    if isinstance(v, list):
        return {"at": 0, "hits": v}
    return v if isinstance(v, dict) and isinstance(v.get("hits"), list) else None


def _read_cache(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def cache_put(path, key, value):
    """Adds one entry under an exclusive lock, merged into what is on disk now (another run may
    have written since this one read), and swapped in atomically."""
    import fcntl
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        cache = _read_cache(path)
        cache[key] = value
        tmp = f"{path}.{os.getpid()}.tmp"
        with open(tmp, "w") as f:
            json.dump(cache, f)
        os.replace(tmp, path)


def unique_slug(entry, seen):
    slug = re.sub(r"[^a-z0-9]+", "-", entry.lower()).strip("-")
    seen[slug] = seen.get(slug, 0) + 1
    return slug if seen[slug] == 1 else f"{slug}-{seen[slug]}"


BOUNDS = {}    # source -> s,w,n,e where its cameras can be (filled below)
SKIPPED = {}   # source -> entries of a text list that could not be placed


PLACEMENTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "camera_placements.json")
REFRESH = "--refresh-placements" in sys.argv


def place(entry, bbox):
    """(point, bearing, why) for one list entry "A & B" / "A at B", from Overpass. The point is
    where OSM's two named roads meet (None with why when they do not, or meet more than once); a
    direction named in the entry is kept only when it runs along road A there."""
    bearing = travel_bearing(entry)
    clean = re.sub(r"\b(NB|SB|EB|WB|[NSEW]/B|(North|South|East|West) ?bound)\b", "", entry, flags=re.I)
    clean = re.sub(r"\s+at\s+", " & ", re.sub(r"\s+", " ", clean).strip())
    if " & " not in clean:
        raise ImportFailed(f"{entry!r} is not a crossing; only crossings are placed")
    a, b = (x.strip() for x in clean.split(" & ", 1))
    hit = overpass_intersection(a, b, bbox)
    if not hit["point"]:
        return None, None, f"{hit['reason']} crossing"
    if not in_bbox(hit["point"][0], hit["point"][1], bbox):
        return None, None, f"crossing at {hit['point']} outside the source's bounds"
    if bearing is not None:
        axis = road_axis(hit["ways"], hit["point"])
        if axis is None or not fits_axis(bearing, axis):
            print(f"  direction of {entry} does not fit the road (axis {axis}), kept without direction",
                  file=sys.stderr)
            bearing = None
    return hit["point"], bearing, None


def listed(source, kind, bbox, entries, allowed_missing=(), mph=None):
    """Cameras an agency lists only as crossings ("Street A & Street B", "Dir A at B").
    Their places come from camera_placements.json, committed with the code, so an import never
    depends on that day's OSM or Overpass: a normal run asks nothing and writes nothing, and fails
    when an entry has no committed placement. --refresh-placements places every entry again with
    place() (lookups made earlier in the same run are reused, older cached answers are not) and
    rewrites the file. Either way the run fails when an entry outside allowed_missing is not
    placed, and when an entry in allowed_missing is placed after all."""
    BOUNDS[source] = bbox
    unknown = set(allowed_missing) - set(entries)
    assert not unknown, f"{source}: allowed_missing not in the list: {unknown}"

    def run():
        saved = _read_cache(PLACEMENTS).get(source, {})
        if not REFRESH:
            absent = [e for e in entries if e not in saved]
            if absent:
                raise ImportFailed(f"{source}: no committed placement for {absent}; "
                                   "run with --refresh-placements and commit camera_placements.json")
        placed, seen, missing = {}, {}, []
        for entry in entries:
            if not REFRESH:
                spot = saved[entry]
            else:
                point, bearing, why = place(entry, bbox)
                spot = {"lat": point[0], "lon": point[1], "bearing": bearing} if point else None
                if why:
                    print(f"  {source}: {why} for {entry}", file=sys.stderr)
            if spot is not None and not in_bbox(spot["lat"], spot["lon"], bbox):
                print(f"  {source}: placement of {entry} is outside the bounds, not placed", file=sys.stderr)
                spot = None
            placed[entry] = spot
            slug = unique_slug(entry, seen)
            if spot is None:
                missing.append(entry)
                continue
            yield {"id": f"{source}:{slug}", "source": source, "kind": kind, "lat": spot["lat"],
                   "lon": spot["lon"], "travel_bearing": spot["bearing"], "mph": mph, "name": entry}
        SKIPPED[source] = missing
        if REFRESH:
            save_placements(source, placed)   # written even when the check below fails, for review
        if set(missing) != set(allowed_missing):
            raise ImportFailed(f"{source}: not placed {sorted(set(missing) - set(allowed_missing))}, "
                               f"placed though listed missing {sorted(set(allowed_missing) - set(missing))}")
    return run


def save_placements(source, placed):
    import fcntl
    with open(PLACEMENTS + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        allp = _read_cache(PLACEMENTS)
        allp[source] = placed
        tmp = PLACEMENTS + f".{os.getpid()}.tmp"
        with open(tmp, "w") as f:
            json.dump(allp, f, indent=1, sort_keys=True)
            f.write("\n")
        os.replace(tmp, PLACEMENTS)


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
    "dc_ddot": dc,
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
    # Baltimore's portable speed units are not loaded: they move between sites, like CTDOT's.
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
        lambda a: a["SPD_Camera_Name"] or (a["School_Name"] if a.get("School_Name") not in (None, "NA") else None),
        texts=("SPD_Camera_Name",), keep=lambda a: not seattle_deactivated(a)),
    # Bellevue WA is not loaded: its ArcGIS item forbids commercial reuse without the city's
    # written permission.
    # City of New Orleans red-light cameras. Its speed cameras are left out: under the 2025 state
    # law the city switched off speed cameras outside school zones on 1 Aug 2025, and its
    # school-zone cameras have been off since April 2025 (nola.gov, checked Nov 2026).
    "la_new_orleans": layer("la_new_orleans",
        "https://services.arcgis.com/VhMjCzR3cIjEkh7L/arcgis/rest/services/Traffic_Safety_Cameras_for_Orleans_Parish/FeatureServer/0",
        mapped("la_new_orleans", "FUNCTION_", {"Red Light Camera": "red_light", "Speed Camera": None,
                                               "School Zone Speed Camera": None}),
        lambda a: a["CAMLOC"], texts=("DIR",), mph=lambda a: a.get("CSL")),
    # City of Boulder CO red-light cameras, once their citation date has passed (before it they
    # only warn or are not yet installed).
    "co_boulder": layer("co_boulder",
        "https://services.arcgis.com/ePKBjXrBZ2vEEgWd/arcgis/rest/services/Red_Light_Cameras_PUBLIC_VIEW/FeatureServer/0",
        "red_light", lambda a: a["Location"], texts=("Location",), keep=lambda a: citing(a.get("CITATIONDATE"))),
    # Hamden CT is not loaded: its layer has one school-zone site (Benham Ave) that no town or
    # state notice shows as operating (the approved sites are Whitney Ave, Circular Ave and Woodin
    # St, checked Nov 2026). Revisit when the town publishes its live sites.
    # Montgomery County MD is not loaded. Its speed list is now corridors of blocks that "may
    # include both directions" (ATEU Speed Camera Locations, rev. 17 Nov 2026), not camera
    # positions, and its red-light layer is a 2024 snapshot in a staff member's own ArcGIS
    # account with no licence.
    # CTDOT work-zone speed cameras are not loaded: CTDOT publishes only approximate points that
    # move with the work zone.
    # Philadelphia Parking Authority red-light cameras: the 38 locations on
    # philapark.org/red-light-cameras (checked 28 Nov 2026; the 34 of the Red Light Report 2024
    # plus Front St, 20th St, Kelly Drive and 58th & Baltimore), placed where OSM's two named roads meet (Overpass).
    # Street names as the PPA writes them (Gray Ferry corrected to Grays Ferry, Lindbergh Avenue to
    # Lindbergh Boulevard). One point per intersection; the report gives no approaches.
    "pa_philadelphia_redlight": listed("pa_philadelphia_redlight", "red_light",
        "39.86,-75.29,40.14,-74.95", [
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
        "North Front Street & West Hunting Park Avenue",
        "North 20th Street & John F. Kennedy Boulevard",
        "Kelly Drive & Eakins Oval",
        "South 58th Street & Baltimore Avenue",
    ], allowed_missing=[
        # The camera is on the Boulevard's service road ("Roosevelt Boulevard Svc" to the PPA),
        # which OSM names differently.
        "North Mascher Street & Roosevelt Boulevard",
    ]),
    # Providence RI is not loaded: its school-zone speed cameras are portable units that move
    # between the listed sites.
    # Tampa Police "Stop On Red Tampa" red-light cameras: the 52 approaches listed on tampa.gov
    # (updated 21 May 2024), each placed where OSM's two named roads meet (Overpass), with the
    # approach the city names as travel_bearing where it runs along that road in OSM (Dale Mabry's
    # "Eastbound"/"Westbound" entries do not, so they keep no direction).
    "fl_tampa": listed("fl_tampa", "red_light", "27.82,-82.65,28.17,-82.25", [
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
    ], allowed_missing=[
        # OSM has no single crossing of these names (a grade-separated or renamed junction).
        "Eastbound E. Adamo Drive at S. 50th Street", "Northbound S. 50th Street at E. Adamo Drive",
        "Southbound S. 50th Street at E. Adamo Drive",
        "Eastbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Northbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Southbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Westbound W. Gandy Boulevard at S. Westshore Boulevard",
        "Eastbound W. Gandy Boulevard at S. Westshore Boulevard",
        "Northbound S. Westshore Boulevard at W. Gandy Boulevard",
        "Southbound N. Westshore Boulevard at W. Kennedy Boulevard",
        "Eastbound W. Kennedy Boulevard at N. Westshore Boulevard",
        "Westbound W. Kennedy Boulevard at N. Westshore Boulevard",
    ]),
    # DelDOT red-light cameras (see deldot()). The KMZ dates from 2017, but every one of its 46
    # intersections is on the program's current location list (checked Nov 2026). Not in it, and
    # not loaded yet: the 15 intersections and the new approaches at 3 others announced on
    # 27 Mar 2026 (news.delaware.gov), which DelDOT lists only by name.
    "de_deldot": deldot,
    # Fairfax County VA is not loaded: its only machine-readable list is a Google My Maps layer,
    # whose terms give no clear permission to reuse the data.
    # Richmond VA is not loaded: it lists school-zone blocks ("N block of Street"), not camera
    # positions, and a house-number geocode is often 25-110 m off the road.
    # Miami Beach Police red-light cameras: the 10 intersections and directions of travel on
    # miamibeachfl.gov/yourmbpd/services/camera-enforcement-violations (2025), placed where OSM's
    # two named roads meet (Overpass).
    "fl_miami_beach": listed("fl_miami_beach", "red_light", "25.76,-80.16,25.88,-80.11", [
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

def seattle_deactivated(a, today=None):
    """Whether a Seattle camera is inside one of its Deactivation_Period_N (M/D/YYYY) windows;
    a window with no end is still open."""
    today = today or datetime.date.today()
    for n in (1, 2):
        begin, end = a.get(f"Deactivation_Period_{n}_Begin"), a.get(f"Deactivation_Period_{n}_End")
        if not begin:
            continue
        b = datetime.datetime.strptime(begin.strip(), "%m/%d/%Y").date()
        e = datetime.datetime.strptime(end.strip(), "%m/%d/%Y").date() if end else None
        if b <= today and (e is None or today <= e):
            return True
    return False


def citing(epoch_ms, now=None):
    """Whether an ArcGIS date (epoch ms) has passed."""
    import time
    return epoch_ms is not None and epoch_ms / 1000 <= (now or time.time())


# Where each source's cameras can be (s,w,n,e); text-list sources add their own bbox. A row
# outside, or with a coordinate that is not a finite number, is quarantined (reported, left out).
BOUNDS.update({
    "dc_ddot": "38.79,-77.12,39.0,-76.90",
    "il_chicago_speed": "41.64,-87.95,42.03,-87.52", "il_chicago_redlight": "41.64,-87.95,42.03,-87.52",
    "va_arlington": "38.82,-77.18,38.94,-77.03",
    "md_baltimore_speed": "39.19,-76.72,39.38,-76.52", "md_baltimore_redlight": "39.19,-76.72,39.38,-76.52",
    "fl_lakeland": "27.9,-82.1,28.2,-81.8", "fl_osceola": "27.6,-81.7,28.5,-80.85",
    "wa_seattle": "47.48,-122.46,47.74,-122.22", "la_new_orleans": "29.86,-90.15,30.2,-89.6",
    "co_boulder": "39.95,-105.32,40.1,-105.17",
    "de_deldot": "38.44,-75.8,39.85,-75.04",
})

# Each source: where it comes from, the publisher's own date for what it publishes ("live" for a
# service queried at import time) and the date it was last checked against the publisher. An
# import is refused when the check is more than CHECK_DAYS old, and warns when a snapshot is more
# than SNAPSHOT_DAYS old.
SOURCE_INFO = {
    "dc_ddot": ("maps2.dcgis.dc.gov DCGIS_DATA/Public_Safety_WebMercator/MapServer/47", "live", "2026-11-28"),
    "il_chicago_speed": ("data.cityofchicago.org/resource/4i42-qv3h", "live", "2026-11-28"),
    "il_chicago_redlight": ("data.cityofchicago.org/resource/thvf-6diy", "live", "2026-11-28"),
    "va_arlington": ("arlgis.arlingtonva.us od_DES_Signal_PhotoSpeed_Cameras_pnt", "live", "2026-11-28"),
    "md_baltimore_speed": ("Baltimore DOT ATVES_Speed_Cameras_Fixed", "live", "2026-11-28"),
    "md_baltimore_redlight": ("Baltimore DOT Baltimore_ATVES_Red_Light_Camera", "live", "2026-11-28"),
    "fl_lakeland": ("City of Lakeland Red_Light_Cameras_and_Direction_WFL1", "live", "2026-11-28"),
    "fl_osceola": ("Osceola County School_Speed_Camera_Locations", "live", "2026-11-28"),
    "wa_seattle": ("SDOT Automatic_Traffic_Safety_Cameras_(ATSC)_view", "live", "2026-11-28"),
    "la_new_orleans": ("City of New Orleans Traffic_Safety_Cameras_for_Orleans_Parish", "live", "2026-11-28"),
    "co_boulder": ("City of Boulder Red_Light_Cameras_PUBLIC_VIEW", "live", "2026-11-28"),
    "de_deldot": ("deldot.gov/Programs/red_light/pdfs/ERLSP_Location.kmz", "2017-01-01", "2026-11-28"),
    "pa_philadelphia_redlight": ("philapark.org/red-light-cameras", "2026-11-28", "2026-11-28"),
    "fl_tampa": ("tampa.gov/police/info/stop-on-red-tampa", "2024-05-21", "2026-11-28"),
    "fl_miami_beach": ("miamibeachfl.gov/yourmbpd/services/camera-enforcement-violations", "2025-01-01",
                       "2026-11-27"),
}
CHECK_DAYS = 120
SNAPSHOT_DAYS = 365


def review_due(source, today=None):
    """Whether the source's last check against its publisher is more than CHECK_DAYS old."""
    today = today or datetime.date.today()
    return (today - datetime.date.fromisoformat(SOURCE_INFO[source][2])).days > CHECK_DAYS


def snapshot_stale(source, today=None):
    """Whether the publisher's own date is more than SNAPSHOT_DAYS old (a live service never is)."""
    today = today or datetime.date.today()
    as_of = SOURCE_INFO[source][1]
    return as_of != "live" and (today - datetime.date.fromisoformat(as_of)).days > SNAPSHOT_DAYS


def canonical_source(rows):
    """The one source the rows carry (dc's rows are dc_ddot whatever the CLI key); a batch that
    mixes sources is refused."""
    found = {r.get("source") for r in rows}
    if len(found) != 1 or None in found:
        raise ImportFailed(f"rows carry sources {sorted(map(str, found))}; nothing replaced")
    return found.pop()


def in_bounds(source, rows):
    """The rows whose coordinates are finite and inside the source's BOUNDS; the rest reported."""
    import math
    if source not in BOUNDS:
        raise ImportFailed(f"{source}: no bounds recorded; nothing replaced")
    kept = []
    for r in rows:
        lat, lon = r.get("lat"), r.get("lon")
        ok = all(isinstance(v, (int, float)) and math.isfinite(v) for v in (lat, lon)) \
            and in_bbox(lat, lon, BOUNDS[source])
        if ok:
            kept.append(r)
        else:
            print(f"  {source}: {r.get('id')} at {lat},{lon} is outside its bounds, quarantined",
                  file=sys.stderr)
    return kept


def collapse(rows):
    """One row per (kind, point, direction): identical duplicates (most often two directionless
    rows for the two approaches of one spot) become one alert. Rows at one point with different
    confirmed directions are distinct approaches and are all kept."""
    seen, out = {}, []
    for r in rows:
        key = (r["kind"], round(r["lat"], 6), round(r["lon"], 6), r["travel_bearing"])
        if key in seen:
            kept = seen[key]
            if kept["mph"] != r["mph"]:
                print(f"  {r['source']}: {kept['id']} and {r['id']} give {kept['mph']} and {r['mph']} mph; "
                      "limit left unknown", file=sys.stderr)
                kept["mph"] = None
            print(f"  {r['source']}: {r['id']} duplicates {kept['id']}, merged", file=sys.stderr)
            continue
        seen[key] = r = dict(r)
        out.append(r)
    return out


def shrink_refused(live, new, allow=False):
    """Whether replacing `live` rows with `new` loses more than 10% of the source."""
    return not allow and live > 0 and new < live * 0.9


def prepared(rows):
    """Rows ready to publish: one canonical source, inside bounds, duplicates merged, no repeats."""
    source = canonical_source(rows)
    check_rows(source, rows)               # repeated ids are an error even where rows would merge
    rows = collapse(in_bounds(source, rows))
    check_rows(source, rows)
    return source, rows


def check_rows(source, rows):
    """Refuses an empty pull or one with repeated ids, before anything is sent."""
    if not rows:
        raise ImportFailed(f"{source}: no rows; nothing replaced")
    seen, dupes = set(), set()
    for r in rows:
        (dupes if r["id"] in seen else seen).add(r["id"])
    if dupes:
        raise ImportFailed(f"{source}: repeated ids {sorted(dupes)[:5]}; nothing replaced")


def psql(sql):
    """Runs SQL on stdin as the temporary importer role and returns the last output line. The
    password reaches psql as PGPASSWORD and the token as KOVA_IMPORT_TOKEN, both in the
    environment: argv carries only a DSN without a password. Statements bind the token as
    query parameter $1 (\\getenv, then \\bind), so it is never spliced into SQL text."""
    import subprocess
    dsn = os.environ["KOVA_IMPORT_DSN"]
    if "password" in dsn.lower():
        raise ImportFailed("KOVA_IMPORT_DSN must not hold the password; put it in KOVA_IMPORT_PASSWORD")
    env = dict(os.environ, PGPASSWORD=os.environ["KOVA_IMPORT_PASSWORD"], PGCONNECT_TIMEOUT="15")
    out = subprocess.run(["psql", dsn, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1"],
                         input="\\getenv token KOVA_IMPORT_TOKEN\n" + sql, env=env,
                         capture_output=True, text=True, timeout=300)
    if out.returncode:
        raise ImportFailed(out.stderr.strip()[-500:])
    return out.stdout.strip().splitlines()[-1]


def call(fn, *args):
    """A kova_import function call with the token bound as $1: literal SQL arguments follow it."""
    return f"select kova_import.{fn}($1, {', '.join(args)}) \\bind :token \\g\n"


def _literal(rows):
    body = json.dumps(rows)
    tag = "rows"
    while f"${tag}$" in body:
        tag += "x"
    return f"${tag}${body}${tag}$::jsonb"


def upload(rows, allow_shrink=False, run=psql, attempts=3):
    """Publishes rows through kova_import (see enforcement_cameras.sql) as the temporary importer
    role. Every batch is staged under one import id (a retried batch is a no-op), then publish
    swaps the staged rows in for the live source in one locked transaction, after checking the
    staged count, the bounds and the shrink guard. A failed run leaves the table as it was."""
    import uuid
    source, rows = prepared(rows)
    live = int(run(call("live_count", f"'{source}'")))
    if shrink_refused(live, len(rows), allow_shrink):
        raise ImportFailed(f"{source}: {len(rows)} rows would replace {live}; pass --allow-shrink")
    imp = uuid.uuid4()

    def retried(sql):
        for i in range(attempts):
            try:
                return run(sql)
            except ImportFailed:
                if i == attempts - 1:
                    raise

    for i in range(0, len(rows), 500):
        retried(call("stage", f"'{imp}'", f"'{source}'", _literal(rows[i:i + 500])))
    total = int(retried(call("publish", f"'{imp}'", f"'{source}'", str(len(rows)),
                             "true" if allow_shrink else "false")))
    if total != len(rows):
        raise ImportFailed(f"{source}: published {total} rows, expected {len(rows)}")
    return source, total


def main(argv):
    key = argv[1]
    if review_due(key) and "--stale-ok" not in argv:
        raise SystemExit(f"{key}: last checked {SOURCE_INFO[key][2]} against {SOURCE_INFO[key][0]}; "
                         "check it again and update SOURCE_INFO, then import")
    if snapshot_stale(key):
        print(f"  {key}: the publisher's list dates from {SOURCE_INFO[key][1]}", file=sys.stderr)
    source, rows = prepared(list(SOURCES[key]()))
    print(f"{source}: {len(rows)} cameras, {sum(r['travel_bearing'] is not None for r in rows)} with direction"
          + (f", {len(SKIPPED[key])} listed entries not placed" if SKIPPED.get(key) else ""), file=sys.stderr)
    if "--upload" in argv:
        print("uploaded %s %d" % upload(rows, "--allow-shrink" in argv), file=sys.stderr)
    else:
        json.dump(rows, sys.stdout, indent=1)


if __name__ == "__main__":
    main(sys.argv)
