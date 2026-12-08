#!/usr/bin/env python3
"""Enforcement cameras from official agency data, published into public.enforcement_cameras.

Usage: cameras_import.py SOURCE [--plan [--allow-removed=DIGEST] | --upload --allow-removed=DIGEST] [--stale-ok]
       cameras_import.py SOURCE --refresh-placements   (text-list sources; rewrites the file only)
       cameras_import.py --status   (each source's check and list age; REVIEW past 120 days)
       cameras_import.py --scram-verifier < password-file   (for camera_import_session.sql)
  SOURCE is a key of SOURCES; without --upload, the rows are printed as JSON. --upload needs
  KOVA_IMPORT_DSN and KOVA_IMPORT_TOKEN for a session's temporary importer role
  (camera_import_session.sql); --plan reads the live rows and prints each camera an upload would
  add, remove, change materially (a kept id moved over 10 m, turned over 10 degrees, of another
  kind or limit), rename or nudge (move or turn below those thresholds), with its values, under a
  digest of all of them, and runs the database's preflight (read-only calls; nothing is staged
  or published). --upload needs --allow-removed=DIGEST, the digest the plan printed (the flag's
  name is historical: it approves every line, nudged ones included): it binds the cameras' values
  as the plan showed them, so a correction made in the table after the plan, or a camera drifting
  a few metres a run, stops the upload instead of being overwritten unseen. The database itself
  requires it when the added, removed, changed and renamed cameras together exceed 10% of a
  source's live rows, when the nudged ones alone do, on a source's first import, or when the run
  removes a camera the publisher still lists without a point. Text-list sources are placed only from the
  committed camera_placements.json; --refresh-placements asks Overpass afresh for every entry
  and rewrites it. KOVA_CAMERA_SOURCE_CACHE=<dir> keeps each download for reuse in dry runs (not uploads).
Only agency-published camera positions are used; nothing is inferred from tickets or guessed.
travel_bearing is the direction of the traffic the camera enforces (the app points the beam
back at it).
"""
import collections
import contextlib
import datetime
import json
import os
import re
import sys
import urllib.parse
import urllib.request

BOUND = {"N": 0, "NE": 45, "E": 90, "SE": 135, "S": 180, "SW": 225, "W": 270, "NW": 315}


def get(url, params):
    """JSON from url?params. With KOVA_CAMERA_SOURCE_CACHE set to a directory (dry runs and
    development only; --upload refuses it), each answer is kept there and reused, so a source is
    downloaded once."""
    full = url + "?" + urllib.parse.urlencode(params)
    return json.loads(fetch(full))


def fetch(full, headers=None):
    """The bytes at a URL, through KOVA_CAMERA_SOURCE_CACHE when it is set (see get)."""
    import hashlib
    cache = os.environ.get("KOVA_CAMERA_SOURCE_CACHE")
    path = os.path.join(cache, hashlib.sha256(full.encode()).hexdigest()) if cache else None
    if path and os.path.exists(path):
        with open(path, "rb") as f:
            return f.read()
    req = urllib.request.Request(full, headers=headers or {"User-Agent": "kova-camera-import/1.0"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = r.read()
    if path:
        os.makedirs(cache, exist_ok=True)
        with open(path + ".tmp", "wb") as f:
            f.write(data)
        os.replace(path + ".tmp", path)
    return data


def dc():
    """DC DDOT Automated Safety Cameras (CC BY 4.0): fixed speed, red-light and stop-sign cameras
    that are live. Left out: portable units and speed cameras not marked fixed (see dc_fixed);
    sites only warning, in configuration or in test; and the other enforcement types
    (Clear Lane, School Bus, Truck Restriction), most of them bus-mounted or not a driver alert."""
    url = "https://maps2.dcgis.dc.gov/dcgis/rest/services/DCGIS_DATA/Public_Safety_WebMercator/MapServer/47"
    kinds = {"Speed": "speed", "Red Light": "red_light", "Stop Sign": "stop_sign"}
    UNPLACED["dc_ddot"] = set()
    blank = lambda v: not str(v or "").strip()
    for f in arcgis(url, "1=1"):                  # every row: one blanked to nothing is still seen
        a = f["attributes"]
        if any(blank(a.get(k)) for k in ("ACTIVE_STATUS", "ENFORCEMENT_TYPE", "CAMERA_STATUS",
                                          "CAMERA_LATITUDE", "CAMERA_LONGITUDE")):
            # DDOT still lists it, with fields blanked: if it is live here, it is not removed unseen.
            # (A field set to another value, such as Warning or Portable, is a deliberate removal.)
            UNPLACED["dc_ddot"].add(f"dc:{a['OBJECTID']}")
            continue
        kind = kinds.get(a.get("ENFORCEMENT_TYPE"))
        if a.get("ACTIVE_STATUS") != "Active" or not kind or a.get("CAMERA_STATUS") != "Live" \
                or not dc_fixed(a, kind):
            continue
        desc = (a.get("LOCATION_DESCRIPTION") or "").strip()
        mph = a.get("SPEED_LIMIT")
        # Ids are DDOT's OBJECTIDs. If DDOT republishes the layer they all change at once, and the
        # upload reports every row removed and added; if it reuses an id for another camera, the
        # upload reports it changed (moved, turned or re-kinded). Either way, past 10% of the live
        # rows the upload needs --allow-removed with the digest --plan printed.
        yield {"id": f"dc:{a['OBJECTID']}", "source": "dc_ddot", "kind": kind,
               "lat": a["CAMERA_LATITUDE"], "lon": a["CAMERA_LONGITUDE"],
               "travel_bearing": travel_bearing(desc),     # "N/B and S/B" is both ways: unknown
               "mph": dc_limit(mph) if kind == "speed" else None, "name": nice(desc)}


def dc_limit(value):
    """DC's SPEED_LIMIT as an int, or None when it is empty or not a number ("25 MPH" gives 25)."""
    m = re.fullmatch(r"\s*(\d+)(?:\.0+)?\s*(?:mph)?\s*", str(value or ""), re.I)
    return int(m.group(1)) if m and plausible_limit(int(m.group(1))) else None


def plausible_limit(mph):
    """A posted limit a camera could enforce: a whole number of mph from 5 to 85 (publish checks the
    same, and allows one only on speed and average-speed cameras)."""
    return isinstance(mph, int) and not isinstance(mph, bool) and 5 <= mph <= 85


# DEVICE_MOBILITY is "Fixed" for 50 live speed cameras, "Portable" for 22 and blank for 131, and
# DDOT's metadata does not say what blank means. Blank is treated as fixed (owner's call,
# 2026-11-30); set this False to load only speed cameras marked Fixed. Red-light and stop-sign cameras are mounted at the junction
# they watch, so they load whatever the field says unless it says Portable.
DC_BLANK_MOBILITY_IS_FIXED = True


def dc_fixed(a, kind):
    """Whether a DC camera counts as fixed (the field has stray spaces, even a no-break one)."""
    mobility = (a.get("DEVICE_MOBILITY") or "").strip().lower()
    if mobility == "portable":
        return False
    return kind != "speed" or mobility == "fixed" or (DC_BLANK_MOBILITY_IS_FIXED and not mobility)


def nice(text):
    """A place name in title case that keeps ordinals ("45th"), compass quadrants ("NE"),
    approach codes ("NB", "S/B"), road prefixes ("US", "SR", "MLK") and "Mc" names as written."""
    t = (text or "").strip().title()
    t = re.sub(r"\b(\d+)(St|Nd|Rd|Th)\b", lambda m: m.group(1) + m.group(2).lower(), t)
    t = re.sub(r"\b(Ne|Nw|Se|Sw|Nb|Sb|Eb|Wb|Us|Sr|Cr|Mlk|Jfk)\b", lambda m: m.group(1).upper(), t)
    t = re.sub(r"\b([NSEW])/B\b", lambda m: m.group(1).upper() + "/B", t, flags=re.I)
    t = re.sub(r"\bMc([a-z])", lambda m: "Mc" + m.group(1).upper(), t)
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
    """Every feature of an ArcGIS layer, in WGS84, paged in object-id order. Fails on an error
    payload, and unless the pages hold exactly the layer's own object ids, each once (a page
    that repeats one feature and drops another is refused, not just a short count)."""
    ids = checked(get(url + "/query", {"where": where, "returnIdsOnly": "true", "f": "json"}), url)
    oid = ids.get("objectIdFieldName")
    expected = ids.get("objectIds") or []
    if not oid:
        raise ImportFailed(f"{url}: no object id field")
    features, offset = [], 0
    while True:
        page = checked(get(url + "/query", {"where": where, "outFields": "*", "outSR": 4326, "f": "json",
                                            "orderByFields": oid, "resultOffset": offset,
                                            "resultRecordCount": 1000}), url)
        got = page.get("features", [])
        features += got
        if not page.get("exceededTransferLimit") or not got:
            break
        offset += len(got)
    got_ids = [f.get("attributes", {}).get(oid) for f in features]
    if len(got_ids) != len(expected) or set(got_ids) != set(expected):
        raise ImportFailed(f"{url}: got {len(got_ids)} features ({len(set(got_ids))} distinct ids), "
                           f"layer reports {len(expected)}")
    return Features(features, oid)


class Features(list):
    """An ArcGIS layer's features, with the name of its object-id field."""
    def __init__(self, features, oid):
        super().__init__(features)
        self.oid = oid


def mapped(source, field, table):
    """A kind looked up from a field's code; unknown codes are reported once and left out."""
    unknown = set()

    def kind(a):
        code = a.get(field)
        kind.unknown = code not in table      # a code mapped to None on purpose is not unknown
        if kind.unknown and code not in unknown:
            unknown.add(code)
            print(f"  {source}: unknown {field} {code!r}, left out", file=sys.stderr)
        return table.get(code)
    kind.unknown = False
    return kind


def squash(text):
    """Text compared without case, spacing or punctuation ("Vineyard Drive/ Fortune Drive" =
    "Vineyard Drive/Fortune Drive")."""
    return re.sub(r"[^a-z0-9]", "", (text or "").lower())


def layer(source, url, kind, name, texts=(), mph=None, where="1=1", keep=lambda a: True, notes=None,
          held_back=None, held_key=None):
    """Rows of an ArcGIS point layer, id'd by the layer's object-id field. A feature without a
    point is reported and left out. With `notes` (the texts already acted on, see Ottawa), the
    import fails on such a row whose text is not among them, since publishers use them for
    notices like "this camera has been deactivated", and fails when an acknowledged note is
    gone (its camera may be back). `held_back` maps held_key(attributes) to why the camera is
    left out; each must match exactly one row, or the import fails, so a renamed row cannot slip
    back in and a removed one is noticed. Notes are compared squashed (see squash); keys exactly as held_key returns them, so
    a source that wants loose key matching squashes in its held_key."""
    def run():
        notes_seen, held = set(), {k: 0 for k in (held_back or {})}
        UNPLACED[source] = set()
        feats = arcgis(url, where)
        oid = getattr(feats, "oid", None)
        for f in feats:
            a, g = f["attributes"], f.get("geometry") or {}
            if not g.get("x") or not g.get("y"):
                if notes is not None:
                    text = squash(name(a))
                    if text not in {squash(n) for n in notes}:
                        raise ImportFailed(f"{source}: a row without a point says {name(a)!r}; read it, act "
                                           "on it and add it to the source's notes")
                    notes_seen.add(text)
                print(f"  {source}: {a.get(oid) if oid else ''} has no point, left out", file=sys.stderr)
                ident = a.get(oid) if oid else a.get("OBJECTID", a.get("FID", a.get("ObjectId")))
                if ident is not None:          # the same id a row with a point would get
                    UNPLACED[source].add(f"{source}:{ident}")
                continue
            if held_back and held_key(a) in held:
                held[held_key(a)] += 1
                continue
            k = kind(a) if callable(kind) else kind
            ident = a.get(oid) if oid else a.get("OBJECTID", a.get("FID", a.get("ObjectId")))
            if ident is None:
                ident = f"{k}@{round(g['y'], 5)},{round(g['x'], 5)}"   # kind too: two id-less rows at one spot stay apart
            if not k:                    # before keep: a row of a kind left out is never checked
                if getattr(kind, "unknown", False):   # still listed, under a code we do not know
                    UNPLACED[source].add(f"{source}:{ident}")
                continue
            if not keep(a):
                continue
            limit = mph(a) if mph else None
            try:
                limit = float(limit) if limit not in (None, "") else None
                limit = int(limit) if limit is not None and limit == limit and abs(limit) < 1e6 \
                    and limit == int(limit) else None                        # 25.9: unknown, not 25
                limit = limit if plausible_limit(limit) else None           # "1e20", "-5", "999": unknown
            except (ValueError, OverflowError):      # "abc", or "inf" 
                limit = None
            yield {"id": f"{source}:{ident}", "source": source,
                   "kind": k, "lat": round(g["y"], 6), "lon": round(g["x"], 6),
                   "travel_bearing": travel_bearing(*(a.get(t) for t in texts)),
                   "mph": limit if k == "speed" and limit else None,
                   "name": nice(name(a))}
        if notes is not None and notes_seen != {squash(n) for n in notes}:
            raise ImportFailed(f"{source}: acknowledged notes no longer in the layer; check whether the "
                               "cameras they switched off are back")
        wrong = {k: n for k, n in held.items() if n != 1}
        if wrong:
            raise ImportFailed(f"{source}: held-back entries matching other than one row: {wrong}")
    return run


def socrata(source, url, kind, name, ident, texts=("first_approach", "second_approach", "third_approach"),
            keep=lambda a: True):
    """A Socrata dataset with latitude/longitude and first/second_approach columns. Fails unless
    the rows fetched are the dataset's own count of distinct rows (Socrata's :id), each once."""
    def run():
        counted = get(url, {"$select": "count(*)"})
        if not isinstance(counted, list) or not counted:
            raise ImportFailed(f"{url}: {counted}")
        expected = int(next(iter(counted[0].values())))
        rows = get(url, {"$select": "*,:id", "$order": ":id", "$limit": 50000})
        if not isinstance(rows, list):
            raise ImportFailed(f"{url}: {rows}")
        distinct = {a.get(":id") for a in rows} - {None}
        if len(rows) != expected or len(distinct) != expected:
            raise ImportFailed(f"{url}: got {len(rows)} rows ({len(distinct)} distinct), dataset reports {expected}")
        UNPLACED[source] = set()
        for a in rows:
            if not a.get("latitude") or not a.get("longitude"):
                # Listed with no point today: not removed unseen, even if the fields keep() reads
                # were blanked with it.
                UNPLACED[source].add(f"{source}:{ident(a)}")
                continue
            if not keep(a):
                continue
            yield {"id": f"{source}:{ident(a)}", "source": source, "kind": kind,
                   "lat": float(a["latitude"]), "lon": float(a["longitude"]),
                   "travel_bearing": travel_bearing(*(a.get(t) for t in texts)),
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
    if key in OVERPASS_CACHE:      # this run only; nothing is cached on disk
        return OVERPASS_CACHE[key]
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


def _read_json(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def unique_slug(entry, seen):
    slug = re.sub(r"[^a-z0-9]+", "-", entry.lower()).strip("-")
    seen[slug] = seen.get(slug, 0) + 1
    return slug if seen[slug] == 1 else f"{slug}-{seen[slug]}"


BOUNDS = {}    # source -> s,w,n,e where its cameras can be (filled below)
SKIPPED = {}   # source -> entries of a text list that could not be placed
UNPLACED = {}  # source -> ids of layer rows listed without a point in the latest download


PLACEMENTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "camera_placements.json")
REFRESH = "--refresh-placements" in sys.argv


def place(entry, bbox):
    """(point, bearing, why) for one list entry "A & B" / "A at B", from Overpass. The point is
    where OSM's two named roads meet (None with why when they do not, or meet more than once); a
    direction named in the entry is kept only when it runs along road A there."""
    bearing = travel_bearing(entry)
    clean = re.sub(TRAVEL_WORDS, "", entry, flags=re.I)
    clean = re.sub(r"\s+at\s+", " & ", re.sub(r"\s+", " ", clean).strip())
    if " & " not in clean:
        raise ImportFailed(f"{entry!r} is not a crossing; only crossings are placed")
    a, b = (x.strip() for x in clean.split(" & ", 1))
    hit = overpass_intersection(a, b, bbox)
    if not hit["point"]:
        return None, None, f"{hit['reason']} crossing"
    if bearing is not None:
        axis = road_axis(hit["ways"], hit["point"])
        if axis is None or not fits_axis(bearing, axis):
            print(f"  direction of {entry} does not fit the road (axis {axis}), kept without direction",
                  file=sys.stderr)
            bearing = None
    return hit["point"], bearing, None


def listed(source, kind, bbox, entries, allowed_missing=(), mph=None, fixed=None):
    """Cameras an agency lists only as crossings ("Street A & Street B", "Dir A at B"). Each is
    placed with place() under --refresh-placements, which asks Overpass afresh for every entry
    (nothing cached on disk) and commits the result to camera_placements.json; every other run
    reads only that file and never contacts Overpass, failing on an entry it does not hold.
    fixed maps an entry to {"lat", "lon", "why"} where OSM's names cannot place it (the point is
    read from named OSM nodes; "why" says which and why the names miss). Its direction is the
    one the entry names unless it gives "bearing". Fixed entries live here, not in the file. A refresh is written only when it places
    exactly the entries outside allowed_missing (so the list is kept true and no surprise miss is
    committed); otherwise it fails and prints what it found."""
    BOUNDS[source] = bbox
    fixed = fixed or {}
    unknown = (set(allowed_missing) | set(fixed)) - set(entries)
    assert not unknown, f"{source}: allowed_missing or fixed not in the list: {unknown}"
    assert not set(allowed_missing) & set(fixed), f"{source}: an entry both fixed and missing"
    assert all(f.get("why") for f in fixed.values()), f"{source}: a fixed entry without why"

    def run():
        saved = _read_json(PLACEMENTS).get(source, {})
        placed, seen, missing, rows = {}, {}, [], []
        for entry in entries:
            if entry in fixed:
                f = fixed[entry]
                spot = {"lat": f["lat"], "lon": f["lon"],
                        "bearing": f["bearing"] if "bearing" in f else travel_bearing(entry)}
            elif REFRESH:
                point, bearing, why = place(entry, bbox)
                spot = {"lat": point[0], "lon": point[1], "bearing": bearing} if point else None
                if why:
                    print(f"  {source}: {why} for {entry}", file=sys.stderr)
            elif entry in saved:
                spot = saved[entry]
            else:
                raise ImportFailed(f"{source}: {entry!r} has no committed placement; run --refresh-placements")
            if entry not in fixed:
                placed[entry] = spot
            slug = unique_slug(entry, seen)
            if spot is None:
                missing.append(entry)
                UNPLACED.setdefault(source, set()).add(f"{source}:{slug}")   # listed, not placed
                continue
            rows.append({"id": f"{source}:{slug}", "source": source, "kind": kind, "lat": spot["lat"],
                         "lon": spot["lon"], "travel_bearing": spot["bearing"], "mph": mph,
                         "name": entry if spot["bearing"] is not None else without_travel(entry)})
        SKIPPED[source] = missing
        outside = [r["name"] for r in rows if not in_bbox(r["lat"], r["lon"], bbox)]
        if outside:
            raise ImportFailed(f"{source}: placed outside its bounds {outside}; "
                               "camera_placements.json left as it was")
        if set(missing) != set(allowed_missing):
            print(json.dumps(placed, indent=1), file=sys.stderr)
            raise ImportFailed(f"{source}: not placed {sorted(set(missing) - set(allowed_missing))}, "
                               f"placed though listed missing {sorted(set(allowed_missing) - set(missing))}; "
                               "camera_placements.json left as it was")
        if placed != saved:
            if not REFRESH:
                raise ImportFailed(f"{source}: camera_placements.json is out of date with the list; "
                                   "run --refresh-placements")
            save_placements(source, placed)
        yield from rows
    return run


TRAVEL_WORDS = r"\b(NB|SB|EB|WB|[NSEW]/B|(North|South|East|West) ?bound)\b"


def without_travel(entry):
    """An entry's name without the direction of travel it names, for a row kept without one (a
    direction that does not run along the road is not shown as the camera's)."""
    return re.sub(r"\s+", " ", re.sub(TRAVEL_WORDS, "", entry, flags=re.I)).strip()


def save_placements(source, placed):
    import fcntl
    with open(PLACEMENTS + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        allp = _read_json(PLACEMENTS)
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
            yield ((pm.findtext(k("name")) or "").strip(), (pm.findtext(k("description")) or "").strip(),
                   None, None)                    # listed without a point: the caller decides
            continue
        lon, lat = (float(x) for x in coords.text.strip().split(",")[:2])
        yield ((pm.findtext(k("name")) or "").strip(), (pm.findtext(k("description")) or "").strip(),
               round(lat, 6), round(lon, 6))


def kml_placemarks(url):
    """The placemarks of a KML/KMZ download. A page that is not KML (a site serving its HTML
    error or landing page with status 200) fails as such, not as a parse error."""
    data = fetch(url, {"User-Agent": "Mozilla/5.0 (kova-camera-import)"})
    head = data[:512].lstrip().lower()
    if not (data[:2] == b"PK" or head.startswith(b"<?xml") or head.startswith(b"<kml")):
        raise ImportFailed(f"{url}: not a KML or KMZ file (starts {data[:60]!r}); the page may have moved")
    try:
        return list(kml_points(data))
    except Exception as e:
        raise ImportFailed(f"{url}: unreadable KML: {e}") from e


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


def deldot_fully_read(desc):
    """Whether a DelDOT description's approach list is read in full: after "Monitored:", only
    approach codes, commas and spaces up to the end of the text (markup around an entry, or an
    unknown code, means an approach may have been missed)."""
    import html
    desc = re.sub(r"<br\s*/?>", "<br>", html.unescape(desc), flags=re.I)
    _, _, rest = desc.partition("<br>")
    m = re.search(r"Monitored:(.*)$", rest, re.S)
    code = r"\s*(NB|SB|EB|WB)[TLR]?\s*"         # codes separated by commas ("EBSB" is not two codes)
    return bool(m) and re.fullmatch(rf"{code}(,{code})*,?\s*", m.group(1)) is not None


def deldot():
    """DelDOT Electronic Red Light Safety Program: its KMZ of monitored intersections and approaches
    (deldot.gov/Programs/red_light). One row per monitored direction at DelDOT's point for the
    intersection."""
    url = "https://deldot.gov/Programs/red_light/pdfs/ERLSP_Location.kmz"
    UNPLACED["de_deldot"] = set()
    for name, desc, lat, lon in kml_placemarks(url):
        place, bounds = deldot_approaches(desc)
        if not bounds or not deldot_fully_read(desc):   # approaches not all read: none dropped unseen
            UNPLACED["de_deldot"].add(f"de_deldot:{name.split('_')[0]}:*")
        for b in bounds or [None]:
            if lat is None:                   # every live approach of the site, whatever the text says
                UNPLACED["de_deldot"].add(f"de_deldot:{name.split('_')[0]}:*")
                continue
            yield {"id": f"de_deldot:{name.split('_')[0]}:{b or 'all'}", "source": "de_deldot",
                   "kind": "red_light", "lat": lat, "lon": lon,
                   "travel_bearing": BOUND[b[0]] if b else None, "mph": None, "name": place}


def seattle_deactivated(a, today=None):
    """Whether a Seattle camera is inside one of its Deactivation_Period_N (M/D/YYYY) windows;
    a window with no end is still open. Empty, "NA" and "N/A" mean no date; any other text that
    is not a date fails the import rather than guessing."""
    today = today or datetime.date.today()

    def day(text):
        t = (text or "").strip()
        if t.upper() in ("", "NA", "N/A"):
            return None
        try:
            return datetime.datetime.strptime(t, "%m/%d/%Y").date()
        except ValueError:
            raise ImportFailed(f"wa_seattle: deactivation date {text!r} is not M/D/YYYY") from None

    for n in (1, 2):
        b, e = day(a.get(f"Deactivation_Period_{n}_Begin")), day(a.get(f"Deactivation_Period_{n}_End"))
        if b and b <= today and (e is None or today <= e):
            return True
    return False


def seattle_named(a):
    """A Seattle camera's place: its SPD camera name, else its school's. The seven Full-Time
    Speed cameras added in 2025 (SEAF123-129) have neither, nor a direction, and SDOT's layer
    gives no way to confirm which corridor each watches, so they are held back until it does."""
    school = (a.get("School_Name") or "").strip()
    return (a.get("SPD_Camera_Name") or "").strip() or (school if school.upper() not in ("NA", "N/A") else None)


def seattle_keep(a):
    """A Seattle camera outside its deactivation windows. The seven held back by Site_ID are
    left out before this; any other camera without a name fails the import for review."""
    if not seattle_named(a):
        raise ImportFailed(f"wa_seattle: {a.get('Site_ID')} ({a.get('Camera_Type')}) has no name; "
                           "confirm it on SDOT's map, then hold it back or name it")
    return not seattle_deactivated(a)


def citing(epoch_ms, now=None):
    """Whether an ArcGIS date (epoch ms) has passed."""
    import time
    return epoch_ms is not None and epoch_ms / 1000 <= (now or time.time())


# Four Tampa junctions whose OSM names differ from the city's, each a single at-grade crossing in
# OSM (checked 28 Nov 2026), placed at the mean of the crossing's shared nodes.
_DM = {"lat": 27.94481, "lon": -82.505696, "why": "OSM: Dale Mabry Highway is unprefixed at the junction "
       "(N. Dale Mabry Highway north of it); nodes 2057042416/17/25/26 with West Kennedy Boulevard"}
_GW = {"lat": 27.893433, "lon": -82.526826, "why": "OSM spells it South West Shore Boulevard; nodes "
       "97783934, 2056918631 with West Gandy Boulevard"}
_KW = {"lat": 27.944845, "lon": -82.524243, "why": "OSM spells it North/South West Shore Boulevard; nodes "
       "1603574121, 2140060214, 2900086795/96 with West Kennedy Boulevard"}
_A50 = {"lat": 27.952119, "lon": -82.401703, "why": "OSM names it Adamo Drive, without East; nodes "
        "1603574151/52/61/62 with North/South 50th Street"}
TAMPA_FIXED = {
    # Dale Mabry runs north-south here, so its "Eastbound" approach keeps no direction.
    "Eastbound S. Dale Mabry Highway at W. Kennedy Boulevard": dict(_DM, bearing=None),
    "Northbound S. Dale Mabry Highway at W. Kennedy Boulevard": _DM,
    "Southbound S. Dale Mabry Highway at W. Kennedy Boulevard": _DM,
    "Westbound W. Gandy Boulevard at S. Westshore Boulevard": _GW,
    "Eastbound W. Gandy Boulevard at S. Westshore Boulevard": _GW,
    "Northbound S. Westshore Boulevard at W. Gandy Boulevard": _GW,
    "Southbound N. Westshore Boulevard at W. Kennedy Boulevard": _KW,
    "Eastbound W. Kennedy Boulevard at N. Westshore Boulevard": _KW,
    "Westbound W. Kennedy Boulevard at N. Westshore Boulevard": _KW,
    "Eastbound E. Adamo Drive at S. 50th Street": _A50,
    "Northbound S. 50th Street at E. Adamo Drive": _A50,
    "Southbound S. 50th Street at E. Adamo Drive": _A50,
}


# Ottawa's notes (rows without a point) and the cameras they switch off, as (location, facing).
OTTAWA_NOTES = {
    "*Please note that the southbound camera at the Greenbank Road and Berrigan Drive/Wessex Road "
    "intersection has been deactivated since 2023.",
    "*Please note that the camera at the Jeanne D'Arc Boulevard and Vineyard Drive/ Fortune Drive "
    "intersection has been deactivated since 2024.",
}
OTTAWA_OFF = {
    (squash("Greenbank Road and Berrigan Drive/Wessex Road"), squash("Southbound")):
        "deactivated since 2023 (city note)",
    (squash("Jeanne D'Arc Boulevard and Vineyard Drive/Fortune Drive"), squash("Northbound")):
        "deactivated since 2024 (city note; its only camera)",
}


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
        # No limit: the camera enforces the 20 mph beacon limit only while the beacon flashes and
        # 30 otherwise, and one number would be wrong half the day.
        texts=("Direction",),
        keep=lambda a: a.get("Active") == "Yes" and not a.get("Retired")),
    # Baltimore City DOT ATVES: fixed speed sites and red-light cameras.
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
    # full-time speed, transit-lane cameras. Block-the-box cameras (intersection-clearance) are no
    # driver alert the app has a kind for; they are left out without a warning.
    "wa_seattle": layer("wa_seattle",
        "https://services.arcgis.com/ZOyb2t4B0UYuYNYH/arcgis/rest/services/Automatic_Traffic_Safety_Cameras_(ATSC)_view/FeatureServer/0",
        mapped("wa_seattle", "Camera_Type", {"Red Light": "red_light", "Fixed School Zone": "speed",
                                             "Full-Time Speed": "speed", "Transit Lane": "bus_lane",
                                             "Block-the-Box": None}),
        seattle_named, texts=("SPD_Camera_Name",), keep=seattle_keep,
        held_back={f"SEAF{n}": "Full-Time Speed, no name or direction" for n in range(123, 130)},
        held_key=lambda a: (a.get("Site_ID") or "").strip()),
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
    # "Eastbound"/"Westbound" entries do not, so they keep no direction). Four junctions OSM names
    # differently are placed from their OSM nodes (TAMPA_FIXED).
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
    ], fixed=TAMPA_FIXED),
    # DelDOT red-light cameras (see deldot()). The KMZ dates from 2017, but every one of its 46
    # intersections is on the program's current location list (checked Nov 2026). Not in it, and
    # not loaded yet: the 15 intersections and the new approaches at 3 others announced on
    # 27 Mar 2026 (news.delaware.gov), which DelDOT lists only by name.
    "de_deldot": deldot,
    # Fairfax County VA is not loaded: its only machine-readable list is a Google My Maps layer,
    # whose terms give no clear permission to reuse the data.
    # Richmond VA is not loaded: it lists school-zone blocks ("N block of Street"), not camera
    # positions, and a house-number geocode is often 25-110 m off the road.
    # Canada. Ontario banned municipal speed cameras in November 2025, so only red-light cameras
    # are loaded there (Toronto's and Ottawa's speed-camera layers still list the old sites).
    # Limits are in km/h in Canada and the table's are mph, so none is stored.
    # City of Toronto red-light cameras (Open Government Licence - Toronto), once activated.
    # ADDITIONAL_INFO names the watched approach where there is one ("WB LAKE SHORE BLVD").
    "on_toronto": layer("on_toronto",
        "https://services3.arcgis.com/b9WvedVPoizGfvfD/arcgis/rest/services/COTGEO_RED_LIGHT_CAMERA/FeatureServer/0",
        "red_light", lambda a: a["NAME"], texts=("ADDITIONAL_INFO",), keep=lambda a: citing(a.get("ACTIVATION_DATE"))),
    # City of Ottawa red-light cameras (Open Government Licence - City of Ottawa v2.0).
    # CAMERA_FACING is the direction of travel watched (it matches the one-way streets: Kent NB,
    # Lyon SB, Slater EB, O'Connor SB; and the city's own "southbound camera" note). Rows without
    # a point are notes; the two below say a camera is switched off, so those are held back.
    "on_ottawa": layer("on_ottawa",
        "https://services.arcgis.com/G6F8XLCl5KtAlZ2G/arcgis/rest/services/Red_Light_Camera_Locations/FeatureServer/0",
        "red_light", lambda a: a["location_desc"], texts=("CAMERA_FACING",),
        notes=OTTAWA_NOTES, held_back=OTTAWA_OFF,
        held_key=lambda a: (squash(a.get("location_desc")), squash(a.get("CAMERA_FACING")))),
    # York Region red-light cameras (York Region Open Data Licence), active ones.
    "on_york": layer("on_york", "https://ww8.yorkmaps.ca/arcgis/rest/services/OpenData/Traffic/MapServer/1",
        "red_light", lambda a: a["LOCATIONDESC"], where="LIFECYCLESTATUS='Active'"),
    # Region of Peel red-light cameras in Brampton and Mississauga (Peel Open Data Licence v1.0).
    "on_peel": layer("on_peel",
        "https://services6.arcgis.com/ONZht79c8QWuX759/arcgis/rest/services/Red_Light_Cameras/FeatureServer/0",
        "red_light", lambda a: a["NAME"]),
    # City of Edmonton intersection safety devices (Open Government Licence - Edmonton), once
    # activated: red_light, with the approach the city names. They no longer ticket speed on a
    # green light (Alberta ended speed-on-green enforcement on 1 April 2025), so no limit is kept.
    "ab_edmonton": socrata("ab_edmonton", "https://data.edmonton.ca/resource/7fnd-72gr.json", "red_light",
        lambda a: f"{a.get('approach') or ''} {a.get('cross_street') or ''}".strip(), lambda a: a["site_id"],
        texts=("travel_direction",),
        keep=lambda a: (a.get("activation_date") or "9")[:10] <= datetime.date.today().isoformat()),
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
    "on_toronto": "43.58,-79.64,43.86,-79.11", "on_ottawa": "44.96,-76.36,45.54,-75.24",
    "on_york": "43.75,-79.72,44.42,-79.15", "on_peel": "43.47,-80.05,44.0,-79.53",
    "ab_edmonton": "53.39,-113.72,53.72,-113.27",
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
    "on_toronto": ("City of Toronto COTGEO_RED_LIGHT_CAMERA (open.toronto.ca red-light-cameras)", "live", "2026-11-28"),
    "on_ottawa": ("City of Ottawa Red_Light_Camera_Locations", "live", "2026-11-28"),
    "on_york": ("York Region yorkmaps OpenData/Traffic/MapServer/1", "live", "2026-11-28"),
    "on_peel": ("Region of Peel Red_Light_Cameras", "live", "2026-11-28"),
    "ab_edmonton": ("data.edmonton.ca/resource/7fnd-72gr", "live", "2026-11-28"),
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
            if r.get("id"):                   # listed, but no usable point today: not removed unseen
                UNPLACED.setdefault(source, set()).add(r["id"])
    return kept


NEAR_METERS = 30        # same kind and direction of travel, and the same streets named
NEAR_UNDIRECTED = 50    # the same, neither with a direction (drawn as discs, one alert)
SAME_SPOT = 2           # same kind and direction, unless the names give different addresses
_NOT_STREET = {"and", "at", "of", "blk", "block", "the", "nb", "sb", "eb", "wb", "northbound",
               "southbound", "eastbound", "westbound", "bound", "&", "@", "/"}


SUFFIXES = set(ABBR)   # street, avenue, ...: not enough on their own to say two names agree


_COMPASS = {"n": "n", "s": "s", "e": "e", "w": "w", "north": "n", "south": "s", "east": "e", "west": "w",
            "ne": "ne", "nw": "nw", "se": "se", "sw": "sw"}


def place_words(name):
    """(house number or None, compass qualifiers, street words) of a place name. Street words are
    lower case, each suffix joined to the word before it and spelled one way ("Main St" -> "main
    street"), without directions of travel or connectors ("E St" stays "e street", a street, so "N Ave"
    is not taken for North Ave); a compass qualifier is kept with the
    street it qualifies, as "w|broad street" ("W Broad St") or "k street|nw" ("K St NW"). A number
    that starts the name (unless a suffix follows it: "170 Street") or comes before "Blk" is the
    house number; other numbers are street names. Directions of travel ("NB", "Eastbound", "N/B")
    are not qualifiers. The qualifiers are also returned as one set."""
    text = re.sub(r"\b(ne|nw|se|sw|n|s|e|w)\s*/\s*b\b", " ", (name or "").lower())   # "N/B": travel
    tokens = [SHORT.get(t, t) for t in re.findall(r"[a-z0-9']+|[&@/]", text)]   # connectors kept
    house = None
    if len(tokens) > 1 and tokens[0].isdigit() and tokens[1] not in SUFFIXES:
        house, tokens = tokens[0], tokens[1:]
    compass, words, prev, pending = set(), [], None, None
    for i, w in enumerate(tokens):
        nxt = tokens[i + 1] if i + 1 < len(tokens) else None
        if w.isdigit() and nxt in ("blk", "block"):
            house = house or w
            continue
        if w in _COMPASS and nxt not in SUFFIXES and (len(w) <= 2 or (nxt and nxt not in _NOT_STREET)):
            q = _COMPASS[w]
            compass.add(q)
            before = tokens[i - 1] if i else None
            if words and before is not None and before not in _NOT_STREET and before not in _COMPASS:
                words[-1] = f"{words[-1]}|{q}"  # "K St NW": qualifies the street before it
            elif nxt and nxt not in _NOT_STREET:
                pending = q                      # "W Broad St": qualifies the street after it
            continue
        if w in _NOT_STREET or (len(w) == 1 and nxt not in SUFFIXES and not (
                i and tokens[i - 1] in _NUMBERED)):       # keep "Route 1", "Avenue A", "Exit 4"
            prev = None
            continue
        if w in SUFFIXES and prev is not None:
            words[-1] = words[-1].replace(prev, f"{prev} {w}", 1) if "|" in words[-1] else f"{prev} {w}"
            prev = None
            continue
        words.append(f"{pending}|{w}" if pending else w)
        prev, pending = w, None
    return house, compass, collections.Counter(words)


_NUMBERED = {"route", "rt", "rte", "highway", "hwy", "avenue", "exit", "us", "sr", "i", "county", "cr"}


def _split(word):
    """(qualifiers, street) of a place word: "w|broad street" -> ({"w"}, "broad street")."""
    parts = word.split("|")
    street = next((p for p in parts if p not in _COMPASS.values()), word)
    return {p for p in parts if p in _COMPASS.values()}, street


def _edits(a, b):
    """Levenshtein distance."""
    row = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        prev, row[0] = row[0], i
        for j, cb in enumerate(b, 1):
            prev, row[j] = row[j], min(row[j] + 1, row[j - 1] + 1, prev + (ca != cb))
    return row[-1]


def _alike(w, v):
    """Two street words that are the same, or the same long name misspelt: no digits, same first
    letter, and one letter changed, added or dropped, or two neighbours swapped ("Poyrdas" for
    "Poydras"; not "Fremont" for "Fairmont", "110th" for "111th" or "Madison" for "Addison").
    Accepted though: real pairs one letter apart such as Harford/Hartford or Clark/Clarke, as a
    merge also needs the same kind, direction and cross street within 30 m."""
    (qw, w), (qv, v) = _split(w), _split(v)
    if qw and qv and qw != qv:               # "W Broad St" is not "N Broad St"
        return False
    if w == v:
        return True
    a, b = w.split(" ")[0], v.split(" ")[0]
    if w.split(" ")[1:] != v.split(" ")[1:] or any(c.isdigit() for c in a + b):
        return False
    swapped = len(a) == len(b) and any(a[:i] + a[i + 1] + a[i] + a[i + 2:] == b for i in range(len(a) - 1))
    return len(a) >= 5 and a[0] == b[0] and (_edits(a, b) <= 1 or swapped)


def different_addresses(a, b):
    """Whether two names give conflicting house numbers or compass qualifiers ("100 Main St" and
    "120 Main St"; "E Main St" and "W Main St"), so they are two places however close. (Per
    street, the qualifiers are compared again in _alike.)"""
    (ha, ca, _), (hb, cb, _) = place_words(a), place_words(b)
    return bool(ha and hb and ha != hb) or bool(ca and cb and ca != cb)


def same_streets(a, b):
    """Whether two names name the same place: no conflicting address (different_addresses), and
    the same street words matched one to one (allowing a misspelling, see _alike), at least one
    of them more than a bare suffix."""
    if different_addresses(a, b):
        return False
    wa, wb = place_words(a)[2], place_words(b)[2]
    if sum(wa.values()) != sum(wb.values()) or not any(_split(w)[1] not in SUFFIXES for w in wa):
        return False
    left = collections.Counter(wb)
    for w in sorted(wa.elements(), key=lambda x: (x not in wb, x)):
        match = w if left[w] else next((v for v in sorted(left) if left[v] and _alike(w, v)), None)
        if match is None:
            return False
        left[match] -= 1
    return True


def collapse(rows, near=NEAR_METERS, near_undirected=NEAR_UNDIRECTED):
    """One alert per camera: a row of the same kind and direction of travel as an earlier row,
    naming the same streets, within `near` metres of it (`near_undirected` when neither has a
    direction), or at the same spot (SAME_SPOT) whatever its name, is merged into that earlier
    row and logged. Agencies list one camera twice (New Orleans' :3 and :86, both S Carrollton
    Ave @ Palmetto St northbound, 27 m apart; Baltimore's Light St & Pratt St as :8 and :24, 44 m
    apart, neither with one direction; Toronto's same intersection twice at one point). Cameras
    on different streets are kept however close (Chicago's 6715 S Cornell Dr and 6717 S Stony
    Island Ave, both northbound, 27 m apart).
    Rows with different directions are distinct approaches and are all kept. A merge whose limits
    disagree leaves the limit unknown. Rows are compared with the first of each kept group, in
    input order, so the result does not depend on chains of close points."""
    import math
    out, cells = [], {}
    for r in rows:
        lat, lon = r["lat"], r["lon"]
        cell = (math.floor(lat * 1000), math.floor(lon * 1000))   # ~110 m; a match is in a neighbour
        kept, radius = None, near if r["travel_bearing"] is not None else near_undirected
        for dy in (-1, 0, 1):
            for dx in (-1, 0, 1):
                for i, k in cells.get((cell[0] + dy, cell[1] + dx), []):
                    if (k["kind"], k["travel_bearing"]) != (r["kind"], r["travel_bearing"]) \
                            or (kept is not None and i > kept[0]):
                        continue
                    d = _meters((k["lat"], k["lon"]), (lat, lon))
                    if d <= SAME_SPOT and not different_addresses(k["name"], r["name"]):
                        kept, why = (i, k), "at the same spot"
                    elif d <= radius and same_streets(k["name"], r["name"]):
                        kept, why = (i, k), "same streets"
        if kept:
            kept = kept[1]
            if kept["mph"] != r["mph"]:
                print(f"  {r['source']}: {kept['id']} and {r['id']} give {kept['mph']} and {r['mph']} mph; "
                      "limit left unknown", file=sys.stderr)
                kept["mph"] = None
            print(f"  {r['source']}: {r['id']} is {_meters((kept['lat'], kept['lon']), (lat, lon)):.0f} m "
                  f"from {kept['id']}, same kind and direction, {why}; merged", file=sys.stderr)
            continue
        r = dict(r)
        cells.setdefault(cell, []).append((len(out), r))
        out.append(r)
    return out


def prepared(rows):
    """Rows ready to publish: one canonical source, no repeated ids, inside bounds, duplicates
    merged. Ids are checked first: two rows under one id are a broken pull, and the spatial merge
    must not hide one of them by folding it into the other."""
    source = canonical_source(rows)
    check_rows(source, rows)
    rows = collapse(in_bounds(source, rows))
    check_rows(source, rows)
    return source, rows


def check_rows(source, rows):
    """Refuses an empty pull, one with missing or repeated ids, or a direction publish would
    refuse (not a number in [0, 360)), before anything is sent."""
    if not rows:
        raise ImportFailed(f"{source}: no rows; nothing replaced")
    seen, dupes = set(), set()
    for r in rows:
        if not isinstance(r.get("id"), str) or r["id"] != r["id"].strip() or ":" not in r["id"] or any(
                p.strip() in ("", "None", "nan") for p in re.split(r"[:|]", r["id"])):
            raise ImportFailed(f"{source}: a row without id ({r.get('id')!r}); nothing replaced")
        if r.get("mph") is not None and not (plausible_limit(r["mph"]) and r.get("kind") in ("speed", "average_speed")):
            raise ImportFailed(f"{source}: {r['id']} has limit {r['mph']!r} on a {r.get('kind')} camera; nothing replaced")
        if re.search(r"[\x00-\x1f\x7f]", r["id"]):     # one camera, one line in --plan and the digest
            raise ImportFailed(f"{source}: id {r['id']!r} has a control character; nothing replaced")
        b = r.get("travel_bearing")
        if b is not None and (isinstance(b, bool) or not isinstance(b, (int, float)) or not 0 <= b < 360):
            raise ImportFailed(f"{source}: {r['id']} has direction {b!r}, not in [0, 360); nothing replaced")
        (dupes if r["id"] in seen else seen).add(r["id"])
    if dupes:
        raise ImportFailed(f"{source}: repeated ids {sorted(dupes)[:5]}; nothing replaced")


def before_sending(error):
    """Whether psql's connection error came before it sent anything (no server, refused, login
    failed), so the statement cannot have run; a connection lost later, or a timeout, may have."""
    return bool(re.search(r"^psql: error: (connection to server .* failed|could not connect)", error, re.M))


class ConnectionLost(ImportFailed):
    """psql lost or could not open its connection; the statement may be sent again (every
    kova_import call is idempotent). Any other failure is a refusal and is not retried."""


def dsn_env(dsn):
    """libpq environment variables for a postgresql:// URL, so neither its password nor anything
    else of it appears in a process's arguments."""
    u = urllib.parse.urlsplit(dsn)
    if u.scheme not in ("postgres", "postgresql") or not u.hostname:
        raise ImportFailed("KOVA_IMPORT_DSN must be a postgresql:// URL")
    env = {"PGHOST": u.hostname, "PGPORT": str(u.port or 5432), "PGCONNECT_TIMEOUT": "15",   # psql's own
           # connect failure, not our 300 s timeout, so a call that never connected is not "maybe sent"
           "PGUSER": urllib.parse.unquote(u.username or ""),
           "PGPASSWORD": urllib.parse.unquote(u.password or ""),
           "PGDATABASE": urllib.parse.unquote(u.path.lstrip("/")) or "postgres"}
    for k, v in urllib.parse.parse_qsl(u.query):
        if k not in DSN_PARAMS:
            raise ImportFailed(f"KOVA_IMPORT_DSN: parameter {k!r} is not supported here")
        env[DSN_PARAMS[k]] = v
    if env["PGPORT"] == "6543" or "pooler" in u.hostname:
        # A pooler may run a statement on another backend, hand a backend that carried the token to
        # another client, or drop the startup option that carries it; publish must also be its own
        # transaction. The importer connects directly (db.<ref>.supabase.co:5432).
        raise ImportFailed("KOVA_IMPORT_DSN: use the direct connection (db.<ref>.supabase.co:5432), "
                           "not a pooler (the transaction-mode pooler is port 6543)")
    if u.hostname not in ("localhost", "127.0.0.1", "::1"):
        # A remote server must prove who it is: verify-full with the provider's CA (Supabase:
        # Project Settings > Database > SSL certificate, saved and named by sslrootcert).
        env.setdefault("PGSSLMODE", "verify-full")
        if env["PGSSLMODE"] != "verify-full":     # verify-ca does not check the host name
            raise ImportFailed(f"KOVA_IMPORT_DSN: sslmode={env['PGSSLMODE']} does not check the server; "
                               "use verify-full with sslrootcert=<the provider's CA file>")
        if "PGSSLROOTCERT" not in env:
            raise ImportFailed("KOVA_IMPORT_DSN: add sslrootcert=<the provider's CA file> for verify-full")
    return {k: v for k, v in env.items() if v}


# The URL parameters dsn_env passes on, as libpq environment variables.
DSN_PARAMS = {"sslmode": "PGSSLMODE", "sslrootcert": "PGSSLROOTCERT", "sslcert": "PGSSLCERT",
              "sslkey": "PGSSLKEY", "sslcrl": "PGSSLCRL", "connect_timeout": "PGCONNECT_TIMEOUT",
              "application_name": "PGAPPNAME", "target_session_attrs": "PGTARGETSESSIONATTRS",
              "channel_binding": "PGCHANNELBINDING"}   # not options: publish needs the role's timeouts


def psql_binary():
    """psql on PATH, else Homebrew's keg-only postgresql@N."""
    import glob
    import shutil
    kegs = glob.glob("/opt/homebrew/opt/postgresql@*/bin/psql")
    newest = lambda p: int(m.group(1)) if (m := re.search(r"postgresql@(\d+)", p)) else 0
    found = shutil.which("psql") or sorted(kegs, key=newest)[-1:]
    if not found:
        raise ImportFailed("psql not found")
    return found if isinstance(found, str) else found[0]


TOKEN = "current_setting('kova.token')"   # how every call names the token psql() set for its session


def psql(sql, token):
    """Runs SQL as the temporary importer role (KOVA_IMPORT_DSN) and returns the last output line.
    The connection and the token go in libpq's environment, so neither shows in the process list.
    The token reaches the server as a startup option (PGOPTIONS -c kova.token=...), read by every
    call with current_setting: no statement ever carries it, so pg_stat_activity and statement
    logs cannot show it. Exit status 2 (connection) raises ConnectionLost."""
    import subprocess
    if not re.fullmatch(r"[A-Za-z0-9_-]{16,128}", token or ""):
        raise ImportFailed("KOVA_IMPORT_TOKEN must be 16-128 letters, digits, - or _")
    env = {k: v for k, v in os.environ.items() if not k.startswith("PG")}
    env.update(dsn_env(os.environ["KOVA_IMPORT_DSN"]))
    env["PGOPTIONS"] = f"-c kova.token={token}"     # the token matched [A-Za-z0-9_-] above
    script = sql
    try:
        out = subprocess.run([psql_binary(), "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1"], input=script,
                             capture_output=True, text=True, encoding="utf-8", timeout=300, env=env)
    except subprocess.TimeoutExpired:
        raise ConnectionLost("psql timed out") from None
    err = out.stderr.replace(token, "<token>").strip()[-500:]   # an error's LINE 1 can quote it
    if out.returncode == 2:
        raise ConnectionLost(err)
    if out.returncode:
        raise ImportFailed(err)
    if not out.stdout.strip():                 # it ran, but its answer is lost: may have committed
        raise ConnectionLost("psql returned nothing")
    lines = out.stdout.strip().split("\n")    # not splitlines: a name may hold U+2028
    return lines[-1]


def _literal(rows):
    body = json.dumps(rows)
    tag = "rows"
    while f"${tag}$" in body:
        tag += "x"
    return f"${tag}${body}${tag}$::jsonb"


def shown(line):
    """A line as --plan prints it: format and control characters (bidi overrides, zero-width
    spaces) escaped, so what the operator reads is what the digest binds."""
    import unicodedata
    return "".join(f"\\u{ord(c):04x}" if unicodedata.category(c) in ("Cf", "Cc", "Zl", "Zp")
                   else "\\\\" if c == "\\" else c for c in line)    # a literal backslash is doubled


def approval_digest(lines):
    """A short fingerprint of the cameras a run adds, removes, changes, renames and nudges, with their
    values: the approval lines the database built (kova_import.live_rows and kova_import.changes),
    printed by --plan and given back to --allow-removed, so an upload publishes only exactly what
    was reviewed. Each line has its backslashes doubled and newlines written as \\n, then they are
    sorted by their UTF-8 bytes and joined by newlines, as kova_import.digest does (collate "C")."""
    import hashlib
    framed = (i.replace("\\", "\\\\").replace("\n", "\\n") for i in lines)   # as kova_import.digest
    return hashlib.sha256("\n".join(sorted(framed, key=lambda i: i.encode())).encode()).hexdigest()[:32]


def removal_refused(live, affected):
    """Whether a run removes, materially changes, adds and renames more than 10% of a source's live
    rows together, which needs those cameras approved (a first import, with none live, always does)."""
    return affected > live * 0.1


def is_unplaced(source, ident):
    """Whether a live id is one the publisher still lists without a usable point: listed exactly,
    or under a listed prefix ending in ":*" (a DelDOT site whose approaches cannot be read)."""
    marks = UNPLACED.get(source, set())
    return ident in marks or any(m.endswith(":*") and ident.startswith(m[:-1]) for m in marks)


def server_clock(call):
    """The database's now() through call(sql), as an aware datetime."""
    return datetime.datetime.fromtimestamp(float(call("select extract(epoch from now());")), datetime.timezone.utc)


def upload(rows, approved=None, fetched_at=None, run=psql, attempts=3, plan=False):
    """Publishes rows through kova_import (camera_import_session.sql) as the temporary importer
    role. It first reads the source's live cameras and their snapshot (kova_import.live_rows) and
    asks the database which rows it adds, changes materially, renames or nudges (kova_import.changes,
    the one definition of a material change), and prints each with its values, name included,
    before and after, under approval_digest of those lines. A run whose added, removed, changed and
    renamed cameras exceed 10% of the live rows (any, when none is live), whose nudged cameras
    alone do, or that removes a camera the publisher lists without a point (UNPLACED, which
    publish is told too), is refused unless `approved` is that digest (from a --plan run whose
    lists were checked); an `approved` that is not the digest is refused at any share. (main
    requires it for every --upload.) The rows are then staged in batches of 500, all under one import
    id (a retried batch is a no-op), and publish swaps them in for the live source in one
    transaction. Under its locks it checks that no camera of the source was edited since it was
    read (the snapshot), that the cameras it removes and changes are those reported here, the
    approval, the staged count, the rows' source, that each point is a real coordinate and each
    direction in [0, 360) (the source's BOUNDS are applied here, in prepared, not by the server),
    and that no import of the source downloaded later has been published in the session. The
    download time (fetched_at) is the server's clock read before the download started (main reads
    it; without one, now), so a host clock that is off cannot reorder imports. A run refused
    before or by publish leaves the table as it was; if the publish call itself is lost (no
    answer), the error says so and how to check whether it committed. With
    plan, nothing is staged."""
    import uuid
    if os.environ.get("KOVA_CAMERA_SOURCE_CACHE"):
        raise ImportFailed("KOVA_CAMERA_SOURCE_CACHE is set: cached downloads are for dry runs only")
    with open(os.devnull, "w") as quiet, contextlib.redirect_stderr(quiet):
        source, rows = prepared(rows)    # again, as a guard; main has already reported it
    token = os.environ["KOVA_IMPORT_TOKEN"]

    lost = []      # calls that lost their connection at least once (their outcome may be unknown)

    def retried(sql):
        import time
        for i in range(attempts):
            try:
                return run(sql, token)
            except ConnectionLost as e:
                if not before_sending(str(e)):
                    lost.append(sql)
                if i == attempts - 1:
                    raise
                time.sleep(2 * (i + 1))

    got = json.loads(retried(f"select kova_import.live_rows({TOKEN}, '{source}');"))
    snapshot, live = got["snapshot"], {r["id"]: r["line"] for r in got["cameras"]}
    new = {r["id"] for r in rows}
    removed = sorted(live.keys() - new, key=str.encode)
    seen = {"added": [], "changed": [], "renamed": [], "nudged": []}
    for i in range(0, len(rows), 500):
        got = json.loads(retried(f"select kova_import.changes({TOKEN}, '{source}', {_literal(rows[i:i + 500])}, "
                                 f"'{snapshot}');"))
        for op in seen:
            seen[op] += got[op]
    added, changed, renamed, nudged = (sorted(seen[op], key=lambda c: c["id"].encode())
                                       for op in ("added", "changed", "renamed", "nudged"))
    unplaced = [i for i in removed if is_unplaced(source, i)]
    # A removed camera the publisher still lists without a point is bound as "!id ..." (publish
    # builds the same line from p_unplaced), so an approval of a plain removal does not cover it.
    lines = [("!" + live[i][1:]) if i in unplaced else live[i] for i in removed] \
        + [c["line"] for c in added + changed + renamed + nudged]
    digest = approval_digest(lines)
    print(f"  {source}: {len(live)} live, {len(rows)} new: {len(added)} added, {len(removed)} removed, "
          f"{len(changed)} changed, {len(renamed)} renamed, {len(nudged)} nudged (approval {digest})", file=sys.stderr)
    for i in removed:
        print(f"    removed {shown(live[i])}" + (" (listed by the publisher without a point)" if i in unplaced else ""),
              file=sys.stderr)
    for c in changed:
        print(f"    changed ({c['why']}) {shown(c['line'])}", file=sys.stderr)
    for op, cs in (("added", added), ("renamed", renamed), ("nudged", nudged)):
        for c in cs:
            print(f"    {op} {shown(c['line'])}", file=sys.stderr)
    changed = [c["id"] for c in changed]
    # A camera the publisher still lists, only without a point today, is not silently removed.
    # Nudged lines are bound; they count only once they move more than 10% of the source themselves.
    why = [w for w, on in (
        ("added, removed, changed and renamed cameras are over 10% of the live rows",
         removal_refused(len(live), len(lines) - len(nudged)) and len(live) > 0),
        ("it is the source's first import", len(live) == 0 and bool(lines)),
        ("nudged cameras alone are over 10% of the live rows", removal_refused(len(live), len(nudged)) and len(live) > 0),
        (f"it removes {len(unplaced)} camera(s) the publisher lists without a point", bool(unplaced)),
    ) if on]
    big = bool(why)
    if approved is not None and approved != digest:
        raise ImportFailed(f"{source}: --allow-removed={approved}, but this run's cameras have approval {digest}")
    if plan:
        check = json.loads(retried(f"select kova_import.preflight({TOKEN}, {_literal(lines)});"))
        problems = [p for p, bad in (
            (f"publish would run at {check.get('isolation')}, not read committed",
             check.get("isolation") != "read committed"),
            ("publish would run without the role's timeouts (a pooler or options?)", not check.get("timeouts_ok")),
            ("publish would run inside a transaction block (a pooler?)", not check.get("own_transaction")),
            ("the functions' owner is subject to row security (it would see no rows)", not check.get("owner_sees_rows")),
            ("max_prepared_transactions is not 0 (a prepared publish would outlive the session)",
             not check.get("no_prepared_transactions")),
            ("this login may not stage", not check.get("can_stage")),
            ("this login may not publish", not check.get("can_publish")),
            (f"the database's approval digest {check.get('digest')} is not {digest}", check.get("digest") != digest),
        ) if bad]
        if problems:
            raise ImportFailed(f"{source}: preflight: " + "; ".join(problems))
        print(f"  {source}: preflight ok (read committed, own transaction, timeouts, may stage and publish, "
              f"digests agree)", file=sys.stderr)
        if big and approved is None:
            print(f"  {source}: approval needed ({'; '.join(why)}): check the lists, then upload with "
                  f"--allow-removed={digest}", file=sys.stderr)
        return source, 0
    if big and approved is None:
        raise ImportFailed(f"{source}: removes {len(removed)}, changes {len(changed)}, adds {len(added)}, "
                           f"renames {len(renamed)} and nudges {len(nudged)} of {len(live)} live rows; approval "
                           f"needed ({'; '.join(why)}): check the lists (--plan) and pass --allow-removed={digest}")
    imp = uuid.uuid4()
    at = (fetched_at or server_clock(retried)).isoformat()
    for i in range(0, len(rows), 500):
        retried(f"select kova_import.stage({TOKEN}, '{imp}', '{source}', '{at}', {_literal(rows[i:i + 500])});")
    call = (f"select kova_import.publish({TOKEN}, '{imp}', '{source}', {len(rows)}, {_literal(removed)}, "
            f"{repr(approved) if approved else 'null'}, {_literal(changed)}, '{snapshot}', {_literal(unplaced)});")
    try:
        total = int(retried(call))
    except ImportFailed as e:
        if call not in lost:
            raise
        raise ImportFailed(f"{source}: publish lost its connection and then failed ({e}); it may have "
                           f"committed. Before the session ends, check as postgres: select * from "
                           f"kova_import.camera_publish where import_id = '{imp}';") from None
    if total != len(rows):
        raise ImportFailed(f"{source}: published {total} rows, expected {len(rows)}")
    return source, total


def scram_verifier(password, salt=None, iterations=4096):
    """The SCRAM-SHA-256 verifier Postgres stores for a password (RFC 7677), so a session can
    create its login without the clear password reaching the server."""
    import base64
    import hashlib
    import hmac
    if not re.fullmatch(r"[\x21-\x7e]{16,128}", password or ""):
        raise ImportFailed("the importer password must be 16-128 printable ASCII characters")
    salt = salt or os.urandom(16)
    salted = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
    client = hmac.new(salted, b"Client Key", "sha256").digest()
    server = hmac.new(salted, b"Server Key", "sha256").digest()
    b64 = lambda b: base64.b64encode(b).decode()
    return f"SCRAM-SHA-256${iterations}:{b64(salt)}${b64(hashlib.sha256(client).digest())}:{b64(server)}"


def status(today=None):
    """One line per source: days since it was checked against its publisher and the age of the
    publisher's own list, flagged REVIEW past CHECK_DAYS (imports are refused until it is checked
    again) and STALE past SNAPSHOT_DAYS. Run it monthly, or before any import."""
    today = today or datetime.date.today()
    lines = []
    for key, (where, as_of, checked_on) in sorted(SOURCE_INFO.items()):
        age = (today - datetime.date.fromisoformat(checked_on)).days
        snap = "live" if as_of == "live" else f"list {(today - datetime.date.fromisoformat(as_of)).days} d old"
        flags = " ".join(f for f, on in (("REVIEW", review_due(key, today)), ("STALE", snapshot_stale(key, today))) if on)
        lines.append(f"{key:26} checked {age:4} d ago  {snap:16} {flags}".rstrip())
    return lines


def main(argv):
    if argv[1:2] == ["--status"]:
        print("\n".join(status()))
        return
    if argv[1:2] == ["--scram-verifier"]:     # password on stdin, verifier on stdout
        print(scram_verifier(sys.stdin.readline().strip()))
        return
    if len(argv) < 2 or argv[1] not in SOURCES:
        raise SystemExit(__doc__ + "\nSources: " + ", ".join(SOURCES))
    key = argv[1]
    sending = "--upload" in argv or "--plan" in argv
    if sending and REFRESH:
        raise SystemExit("--refresh-placements only rewrites camera_placements.json; review and commit "
                         "the diff, then upload in a separate run")
    if sending and os.environ.get("KOVA_CAMERA_SOURCE_CACHE"):
        raise SystemExit("KOVA_CAMERA_SOURCE_CACHE is set: cached downloads are for dry runs only")
    approved = None
    for a in argv[2:]:
        if a.startswith("--allow-removed="):
            if approved is not None or not re.fullmatch(r"--allow-removed=[0-9a-f]{32}", a):
                raise SystemExit("--allow-removed=DIGEST, once: the approval digest --plan printed "
                                 "for every line of the run (added, removed, changed, renamed, nudged)")
            approved = a.split("=", 1)[1]
        elif a not in ("--upload", "--plan", "--stale-ok", "--refresh-placements"):
            raise SystemExit(f"unknown argument {a!r}\n" + __doc__)
    if "--upload" in argv and "--plan" in argv:
        raise SystemExit("--plan or --upload, not both")
    if "--upload" in argv and approved is None:
        raise SystemExit("--upload needs --allow-removed=DIGEST: run --plan first, check its lines, and pass "
                         "the digest it printed")
    if approved is not None and not sending:
        raise SystemExit("--allow-removed goes with --upload or --plan")
    if sending:
        missing = [v for v in ("KOVA_IMPORT_DSN", "KOVA_IMPORT_TOKEN") if not os.environ.get(v)]
        if missing:
            raise SystemExit(f"set {' and '.join(missing)} first (camera_import_session.sql)")
        try:
            dsn_env(os.environ["KOVA_IMPORT_DSN"])
        except ImportFailed as e:
            raise SystemExit(str(e)) from None
    if review_due(key) and "--stale-ok" not in argv:
        raise SystemExit(f"{key}: last checked {SOURCE_INFO[key][2]} against {SOURCE_INFO[key][0]}; "
                         "check it again and update SOURCE_INFO, then import")
    if snapshot_stale(key):
        print(f"  {key}: the publisher's list dates from {SOURCE_INFO[key][1]}", file=sys.stderr)
    # The download time is the server's clock read before the download starts, so of two runs the
    # one that started later is always the later download, whatever the host clocks say.
    fetched_at = server_clock(lambda sql: psql(sql, os.environ["KOVA_IMPORT_TOKEN"])) if sending else None
    try:
        downloaded = list(SOURCES[key]())
    except (KeyError, ValueError, TypeError, AttributeError) as e:   # a field renamed or reshaped
        raise ImportFailed(f"{key}: the publisher's data is not in the shape this source expects "
                           f"({type(e).__name__}: {e}); nothing sent") from None
    source, rows = prepared(downloaded)
    print(f"{source}: {len(rows)} cameras, {sum(r['travel_bearing'] is not None for r in rows)} with direction"
          + (f", {len(SKIPPED[key])} listed entries not placed" if SKIPPED.get(key) else ""), file=sys.stderr)
    if sending:
        source, n = upload(rows, approved, fetched_at, plan="--plan" in argv)
        print(f"planned {source}, nothing staged or published" if "--plan" in argv else f"uploaded {source} {n}", file=sys.stderr)
    else:
        json.dump(rows, sys.stdout, indent=1)


if __name__ == "__main__":
    try:
        main(sys.argv)
    except ImportFailed as e:
        raise SystemExit(f"refused: {e}") from None
