#!/usr/bin/env python3
"""Builds the enforcement cameras bundled with the app, so a drive has cameras offline, on a busy
Overpass server and before the first lookup answers.

  python3 Scripts/speed_cameras.py --inputs DIR --fetch    download what DIR is missing
  python3 Scripts/speed_cameras.py --inputs DIR            build the two files and print coverage

Writes:
- Waypoint/Resources/SpeedCameras.bin: every speed, red-light and average-speed camera in
  OpenStreetMap (© OpenStreetMap contributors, ODbL 1.0; the file is offered under the same
  licence), except in the countries of `CameraWarningLaw`, where warning about them is illegal.
- Waypoint/Resources/NYCEnforcementCameras.json: New York City's speed and red-light camera sites,
  in the shape of the `cameras_in_box` feed. The city publishes no list of them, but every ticket
  they issue names the site ("WB ATLANTIC AVE @ CLASSON AVE") in NYC Open Data's Parking
  Violations. Only counts per site are downloaded, never a ticket, plate or person. Each site is
  placed where the two streets meet in the city's own Centerline.

Standard library only. No Apple, Google, Waze or other proprietary data.
"""
import argparse
import collections
import concurrent.futures
import datetime
import difflib
import json
import math
import os
import re
import struct
import sys
import urllib.parse
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RESOURCES = os.path.join(ROOT, "Waypoint", "Resources")

# MARK: OpenStreetMap kinds. Must match `SpeedCameraService.cameraType(forEnforcement:)`.

SPEED, RED_LIGHT, AVERAGE, RED_LIGHT_AND_SPEED = 1, 2, 3, 4
KIND_NAMES = {SPEED: "speed", RED_LIGHT: "red_light", AVERAGE: "average_speed",
              RED_LIGHT_AND_SPEED: "red_light_speed"}
SPEED_WORDS = {"maxspeed", "speed", "speed_camera"}
RED_WORDS = {"traffic_signals", "red_light", "red_light_camera", "traffic_lights"}


def kind_for(value):
    """The kind an `enforcement` value names, None for one drivers aren't warned about. OSM lists
    several with `;`. A missing value on a camera is a speed camera."""
    if value is None:
        return SPEED
    words = {w.strip().lower() for w in re.split(r"[;,/]", value)}
    speed, red = bool(words & SPEED_WORDS), bool(words & RED_WORDS)
    if speed and red:
        return RED_LIGHT_AND_SPEED
    if "average_speed" in words:
        return AVERAGE
    return RED_LIGHT if red else SPEED if speed else None


def combine(a, b):
    """The kind of a camera two relations describe: one for speed and one for the light is both."""
    if a is None or a == b:
        return b
    if b is None:
        return a
    pair = {a, b}
    if RED_LIGHT_AND_SPEED in pair or (RED_LIGHT in pair and pair & {SPEED, AVERAGE}):
        return RED_LIGHT_AND_SPEED
    return AVERAGE


CARDINALS = {name: i * 22.5 for i, name in enumerate(
    "N NNE NE ENE E ESE SE SSE S SSW SW WSW W WNW NW NNW".split())}


def directions(raw):
    """OSM's `direction` in degrees, as `SpeedCameraService.parseDirections`."""
    out = []
    for part in (raw or "").split(";"):
        part = part.strip()
        try:
            value = float(part)
            if math.isfinite(value):
                out.append(value % 360)
        except ValueError:
            if part.upper() in CARDINALS:
                out.append(CARDINALS[part.upper()])
    return out


def limit_kph(raw):
    """`maxspeed` in km/h, None when it is not one number ("RU:urban", "none")."""
    m = re.fullmatch(r"\s*(\d+(?:\.\d+)?)\s*(mph|km/h|kmh|kph)?\s*", raw or "", re.I)
    if not m:
        return None
    value = float(m.group(1)) * (1.609344 if (m.group(2) or "").lower() == "mph" else 1)
    return round(value) if 5 <= value <= 200 else None


def osm_cameras(nodes, relations):
    """(id, index, lat, lon, heading or None, kind, kph or None) for each camera, as the app's own
    parser makes them from a live reply, so a live answer and the bundle share ids."""
    named = {}
    for r in relations:
        tags = r.get("tags", {})
        if "enforcement" not in tags:
            continue
        kind = kind_for(tags["enforcement"])
        if kind is None:
            continue
        points = [m for m in r.get("members", []) if m["type"] == "node"]
        devices = [m["ref"] for m in points if m["role"] == "device"]
        if not devices and kind in (RED_LIGHT, RED_LIGHT_AND_SPEED):
            devices = [m["ref"] for m in points if m["role"] == "force"]   # the light it guards
        for ref in devices:
            was = named.get(ref)
            named[ref] = (combine(was and was[0], kind), (was and was[1]) or tags.get("maxspeed"))
    out = []
    for node in sorted(nodes.values(), key=lambda n: n["id"]):
        tags = node.get("tags", {})
        relation = named.get(node["id"])
        if relation:
            kind = relation[0]
        elif tags.get("highway") == "speed_camera":
            kind = kind_for(tags.get("enforcement"))
        else:
            continue
        if kind is None:
            continue
        kph = limit_kph(tags.get("maxspeed") or (relation and relation[1]))
        found = directions(tags.get("direction") or tags.get("camera:direction"))[:16]
        for index, heading in enumerate(found or [None]):
            out.append((node["id"], index, node["lat"], node["lon"], heading, kind, kph))
    return out


# MARK: Countries where warnings are illegal

def banned_codes():
    """The list the app enforces, read from it so the two can't drift apart."""
    with open(os.path.join(ROOT, "Waypoint", "Services", "CameraWarningRegion.swift")) as f:
        block = re.search(r"bannedCountries: Set<String> = \[(.*?)\]", f.read(), re.S).group(1)
    return set(re.findall(r'"([A-Z]{2})"', block))


def banned_shapes(countries, codes):
    """(country, bounds, rings) per polygon of the banned countries in Natural Earth's 1:10m map.
    An overseas department is a polygon of France there."""
    found, shapes = set(), []
    for feature in countries["features"]:
        properties = feature["properties"]
        code = properties.get("ISO_A2_EH") or properties.get("ISO_A2")
        if code not in codes:
            continue
        found.add(code)
        geometry = feature["geometry"]
        polygons = geometry["coordinates"] if geometry["type"] == "MultiPolygon" else [geometry["coordinates"]]
        for rings in polygons:
            xs, ys = [p[0] for p in rings[0]], [p[1] for p in rings[0]]
            shapes.append((code, (min(xs), min(ys), max(xs), max(ys)), rings))
    return found, shapes


def in_ring(lon, lat, ring):
    inside = False
    for (x1, y1), (x2, y2) in zip(ring, ring[1:] + ring[:1]):
        if (y1 > lat) != (y2 > lat) and lon < (x2 - x1) * (lat - y1) / (y2 - y1) + x1:
            inside = not inside
    return inside


def country_of(lat, lon, shapes):
    """The banned country a point is in, or None."""
    for code, (w, s, e, n), rings in shapes:
        if w <= lon <= e and s <= lat <= n and in_ring(lon, lat, rings[0]) \
                and not any(in_ring(lon, lat, hole) for hole in rings[1:]):
            return code
    return None


# MARK: The bundle

MAGIC = b"KCM1"
HEADER = struct.Struct("<4sII")     # magic, days since 1970 the data is from, count
RECORD = struct.Struct("<qiiHBB")   # OSM id, lat and lon × 10⁷, heading × 10, index << 4 | kind, km/h
NO_HEADING = 0xFFFF


def pack(cameras, day):
    """South to north, so the app finds an area by binary search without reading the rest."""
    rows = sorted(cameras, key=lambda c: (round(c[2] * 1e7), c[0], c[1]))
    body = b"".join(RECORD.pack(id_, round(lat * 1e7), round(lon * 1e7),
                                NO_HEADING if heading is None else round(heading * 10) % 3600,
                                index << 4 | kind, kph or 0)
                    for id_, index, lat, lon, heading, kind, kph in rows)
    return HEADER.pack(MAGIC, (day - datetime.date(1970, 1, 1)).days, len(rows)) + body


# MARK: New York City

BOROUGHS = {"MN": "1", "NY": "1", "BX": "2", "BK": "3", "K": "3", "QN": "4", "Q": "4", "ST": "5", "R": "5"}
BOUND = {"NB": 0, "EB": 90, "SB": 180, "WB": 270}
WORDS = {"AVENUE": "AVE", "AV": "AVE", "STREET": "ST", "ROAD": "RD", "BOULEVARD": "BLVD", "BL": "BLVD",
         "PARKWAY": "PKWY", "PKY": "PKWY", "PKW": "PKWY", "EXPRESSWAY": "EXPY", "EXPWY": "EXPY",
         "EXP": "EXPY", "EXPRESSWY": "EXPY", "TURNPIKE": "TPKE", "TNPK": "TPKE", "PLACE": "PL",
         "DRIVE": "DR", "LANE": "LN", "COURT": "CT", "TERRACE": "TER", "TERR": "TER", "PLAZA": "PLZ",
         "SQUARE": "SQ", "HIGHWAY": "HWY", "CONCOURSE": "CONC", "NORTH": "N", "SOUTH": "S",
         "EAST": "E", "WEST": "W", "SAINT": "ST", "FT": "FORT", "MT": "MOUNT", "BRDWAY": "BROADWAY",
         "BWAY": "BROADWAY", "GR": "GRAND", "BCH": "BEACH", "HEIGHTS": "HTS", "CIRCLE": "CIR",
         "EXTENSION": "EXT", "BRIDGE": "BRG", "CRESCENT": "CRES", "FIRST": "1", "SECOND": "2",
         "THIRD": "3", "FOURTH": "4", "FIFTH": "5", "SIXTH": "6", "SEVENTH": "7", "EIGHTH": "8"}


def street(name):
    """One spelling per street: "E 129TH STREET" and Centerline's "E  129 ST" are "E 129 ST"."""
    name = re.sub(r"\(.*?\)", " ", name.upper().replace(".", " ").replace("'", ""))
    words = re.sub(r"\b(\d+)\s*(?:ST|ND|RD|TH)\b(?=\s*\S)", r"\1", re.sub(r"[^A-Z0-9 ]", " ", name)).split()
    words = [WORDS.get(w, w) for w in words]
    if len(words) > 1 and words[0] == "B" and words[1].isdigit():
        words[0] = "BEACH"
    return " ".join(words)


def readings(first, second):
    """A ticket cuts its site at 20 characters into two columns and trims the space at the cut:
    "WB ASTOR AVE @ WILSO" + "N AVE", but "NB CONEY ISLAND AVE" + "@ 1 CT". A cut that fell just
    after a word is read both ways."""
    first, second = (first or "").rstrip(), (second or "").strip()
    if not second:
        return [first]
    return [f"{first} {second}"] if len(first) < 20 else [first + second, f"{first} {second}"]


def site(text):
    """(travel bearing or None, street, cross street) of "WB ASTOR AVE @ WILSON AVE", or None."""
    text = re.sub(r"\s+", " ", text.upper()).strip()
    bound = None
    m = re.match(r"([NSEW]B)\b\s*", text)
    if m:
        bound, text = m.group(1), text[m.end():]
    else:
        m = re.search(r"\(\s*([NSEW])/?B\s*\)", text)       # "LINDEN BLVD (E/B) @ FOUNTAIN AVE"
        if m:
            bound, text = m.group(1) + "B", text[:m.start()] + text[m.end():]
    parts = text.split("@")
    if len(parts) != 2:
        return None
    on, cross = street(parts[0]), street(parts[1])
    return (BOUND.get(bound), on, cross) if on and cross else None


def metres(a, b):
    """Between two (lon, lat) points; flat, which is exact enough inside one city."""
    k = math.cos(math.radians((a[1] + b[1]) / 2))
    return math.hypot((a[0] - b[0]) * k, a[1] - b[1]) * 111_195


def bearing(a, b):
    k = math.cos(math.radians((a[1] + b[1]) / 2))
    return math.degrees(math.atan2((b[0] - a[0]) * k, b[1] - a[1])) % 360


def turn(a, b):
    return abs((a - b + 180) % 360 - 180)


class Streets:
    """The city's Centerline, by borough and street name."""

    def __init__(self, rows):
        self.lines = collections.defaultdict(lambda: collections.defaultdict(list))
        for row in rows:
            geometry = row.get("the_geom")
            if not geometry:
                continue
            for line in geometry["coordinates"]:
                line = [tuple(p[:2]) for p in line]
                names = {street(row.get("full_street_name") or ""), street(row.get("stname_label") or "")}
                for name in names - {""}:
                    self.lines[row["boroughcode"]][name].append((line, row.get("trafdir"), row.get("posted_speed")))

    def names(self, borough, name):
        """Centerline's names for a ticket's: the same one, the ones that only add or drop a
        compass letter or a type, then close spellings. The crossing has to exist either way."""
        known = self.lines[borough]
        if name in known:
            yield name
        words = name.split()
        core = [w for w in words if w not in ("N", "S", "E", "W")]
        for other in known:
            if other != name and [w for w in other.split() if w not in ("N", "S", "E", "W")] == core:
                yield other
        close = [m for m in difflib.get_close_matches(name, known, n=3, cutoff=0.86) if not number_differs(m, name)]
        yield from (m for m in close if m != name)

    def crossings(self, borough, on, cross):
        """Where the two streets share a corner, else where they pass within 30 m (a service road,
        an overpass): (point, metres apart)."""
        a = [p for line, *_ in self.lines[borough][on] for p in (line[0], line[-1])]
        ends = {tuple(round(c, 6) for c in p) for line, *_ in self.lines[borough][cross] for p in (line[0], line[-1])}
        shared = [p for p in set(a) if tuple(round(c, 6) for c in p) in ends]
        if shared:
            return shared
        others = [p for line, *_ in self.lines[borough][cross] for p in line]
        near = []
        for p in {q for line, *_ in self.lines[borough][on] for q in line}:
            if any(abs(p[1] - q[1]) < 0.0004 and abs(p[0] - q[0]) < 0.0004 and metres(p, q) <= 30 for q in others):
                near.append(p)
        return near

    def approach(self, borough, on, point, bound):
        """The way traffic bound that way runs along the street at a corner, and its posted limit.
        "Northbound" in Manhattan is 29°, so the street's own line decides, within 60°. A one-way
        carriageway only counts the way it runs."""
        best = None
        for line, way, mph in self.lines[borough][on]:
            for at, along in ((0, line), (-1, line[::-1])):
                if metres(line[at], point) > 3 or len(line) < 2:
                    continue
                away = next((q for q in along[1:] if metres(along[0], q) >= 15), along[-1])
                out = bearing(along[0], away)                       # leaving the corner
                for heading, digitised in ((out, at == 0), ((out + 180) % 360, at != 0)):
                    if (way == "FT" and not digitised) or (way == "TF" and digitised) or way == "NV":
                        continue
                    off = turn(heading, bound)
                    if off <= 60 and (best is None or off < best[0]):
                        best = (off, heading, mph)
        return best and (best[1], best[2])

    def place(self, borough, bound, on, cross):
        """((lon, lat), travel bearing or None, mph or None, the two streets as the city spells
        them), or None when the city has no such corner, or several far apart."""
        for a in self.names(borough, on):
            for b in self.names(borough, cross):
                if a == b:
                    continue
                points = self.crossings(borough, a, b)
                if not points:
                    continue
                if bound is not None:
                    going = [(p, self.approach(borough, a, p, bound)) for p in points]
                    going = [(p, w) for p, w in going if w]
                    if going:
                        if spread([p for p, _ in going]) > 150:
                            return None
                        point, (heading, mph) = min(going, key=lambda g: turn(g[1][0], bound))
                        return point, heading, mph, (a, b)
                if spread(points) > 150:
                    return None
                middle = tuple(sum(c) / len(points) for c in zip(*points))
                return min(points, key=lambda p: metres(p, middle)), None, None, (a, b)
        return None


def number_differs(a, b):
    """"88 ST" is a near spelling of "89 ST" and never the same street."""
    return re.findall(r"\d+", a) != re.findall(r"\d+", b)


def spread(points):
    return max((metres(a, b) for a in points for b in points), default=0)


def nice(name):
    """"E 43 ST" as people write it: "E 43rd St"."""
    def ordinal(m):
        n = int(m.group(1))
        return f"{n}" + ("th" if n % 100 in (11, 12, 13) else {1: "st", 2: "nd", 3: "rd"}.get(n % 10, "th"))
    return re.sub(r"\b(\d+)\b(?= )", ordinal, name.title())


NYC_MINIMUM_TICKETS = 20      # below it: a typo of another site, or a camera only being tested
NYC_ACTIVE_DAYS = 62          # a site with no ticket in the last two months of data is gone


def nyc_cameras(tickets, streets):
    """The feed's rows for {kind: [(month, rows)]} of ticket counts per site, and what was left out."""
    out, dropped = {}, collections.Counter()
    missed = []
    for kind, months in tickets.items():
        months = [(m, rows) for m, rows in months if rows]
        latest = max(datetime.date.fromisoformat(m) for m, _ in months)
        total, recent = collections.Counter(), collections.Counter()
        for month, rows in months:
            for row in rows:
                key = (row.get("street_name"), row.get("intersecting_street"), row.get("violation_county"))
                total[key] += int(row["n"])
                if (latest - datetime.date.fromisoformat(month)).days < NYC_ACTIVE_DAYS:
                    recent[key] += int(row["n"])
        for (first, second, county), count in sorted(total.items(), key=lambda i: (-i[1], str(i[0]))):
            if count < NYC_MINIMUM_TICKETS:
                dropped[kind, "under 20 tickets"] += 1
                continue
            if not recent[first, second, county]:
                dropped[kind, "no recent ticket"] += 1
                continue
            borough = BOROUGHS.get(county)
            placed = None
            for reading in readings(first, second):
                parsed = site(reading)
                placed = parsed and borough and streets.place(borough, *parsed)
                if placed:
                    break
            if not placed:
                dropped[kind, "not placed"] += 1
                missed.append((count, kind, readings(first, second)[0], county))
                continue
            (lon, lat), heading, mph, (on, cross) = placed
            # Two spellings of one site ("N CONDUIT AVE", "N.CONDUIT AVE") land on one corner.
            id_ = f"nyc:{kind}:{round(lat, 5)},{round(lon, 5)}:" + ("x" if heading is None else str(round(heading)))
            if id_ in out:
                dropped[kind, "same site spelled twice"] += 1
                continue
            letters = {v: k for k, v in BOUND.items()}.get(parsed[0])
            mph = int(mph) if kind == "speed" and str(mph or "").isdigit() and 5 <= int(mph) <= 65 else None
            out[id_] = {"id": id_, "kind": kind, "lat": round(lat, 6), "lon": round(lon, 6),
                        "bearing": None if heading is None else round(heading, 1), "mph": mph,
                        "name": (letters + " " if letters else "") + f"{nice(on)} @ {nice(cross)}"}
    return sorted(out.values(), key=lambda r: r["id"]), dropped, sorted(missed, reverse=True)


# MARK: Downloads

OVERPASS = ["https://overpass-api.de/api/interpreter", "https://overpass.kumi.systems/api/interpreter",
            "https://overpass.private.coffee/api/interpreter"]
QUERIES = {
    "nodes.json": '[out:json][timeout:120];node["highway"="speed_camera"];out body;',
    "rels.json": '[out:json][timeout:120];rel["type"="enforcement"];out body;',
    "reldev.json": '[out:json][timeout:120];rel["type"="enforcement"];node(r:"device");out body;',
    "force.json": '[out:json][timeout:120];rel["type"="enforcement"];node(r:"force");out body;',
}
NATURAL_EARTH = ("https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/"
                 "ne_10m_admin_0_countries.geojson")
SODA = "https://data.cityofnewyork.us/resource/"
VIOLATIONS = "pvqr-7yc4"            # Parking Violations Issued, fiscal year 2027 (from 1 July 2026)
NYC_CODES = {"speed": "36", "red_light": "7"}
NYC_MONTHS = ["2026-07-01", "2026-08-01", "2026-09-01", "2026-10-01", "2026-11-01"]


def next_month(day):
    d = datetime.date.fromisoformat(day)
    return (d.replace(day=28) + datetime.timedelta(days=4)).replace(day=1).isoformat()


def ask(url, data=None, timeout=150):
    request = urllib.request.Request(url, data=data, headers={"User-Agent": "osm-camera-bundle/1.0"})
    with urllib.request.urlopen(request, timeout=timeout) as reply:
        return reply.read()


def download(inputs):
    """What `inputs` is missing. One file per request, so a run cut short carries on."""
    def overpass(name):
        for url in OVERPASS:
            try:
                data = ask(url, urllib.parse.urlencode({"data": QUERIES[name]}).encode())
                if "remark" not in json.loads(data):      # a 200 that ran out of time or memory
                    return data
            except (OSError, ValueError) as error:
                print(name, url, error, file=sys.stderr)
        raise SystemExit(f"{name}: no Overpass server answered; run --fetch again later")

    def soda(dataset, query):
        return ask(f"{SODA}{dataset}.json?{urllib.parse.urlencode(query)}")

    jobs = {name: (lambda name=name: overpass(name)) for name in QUERIES}
    jobs["ne.json"] = lambda: ask(NATURAL_EARTH)
    for b in "12345":
        jobs[f"cl_{b}.json"] = lambda b=b: soda("inkn-q76z", {
            "$select": "the_geom,full_street_name,stname_label,boroughcode,trafdir,posted_speed",
            "$where": f"boroughcode='{b}'", "$limit": 60000})
    for code in NYC_CODES.values():
        for month in NYC_MONTHS:
            jobs[f"nyc_{code}_{month}.json"] = lambda code=code, month=month: soda(VIOLATIONS, {
                "$select": "street_name,intersecting_street,violation_county,count(*) as n",
                "$where": f"violation_code='{code}' and issue_date>='{month}' and issue_date<'{next_month(month)}'",
                "$group": "street_name,intersecting_street,violation_county", "$limit": 50000})
    os.makedirs(inputs, exist_ok=True)

    def run(item):
        name, job = item
        path = os.path.join(inputs, name)
        if not os.path.exists(path):
            data = job()
            with open(path + ".part", "wb") as f:
                f.write(data)
            os.replace(path + ".part", path)
    # Overpass allows two requests at a time from one address.
    mapped = [i for i in jobs.items() if i[0] in QUERIES]
    rest = [i for i in jobs.items() if i[0] not in QUERIES]
    with concurrent.futures.ThreadPoolExecutor(2) as a, concurrent.futures.ThreadPoolExecutor(4) as b:
        for future in [a.submit(run, i) for i in mapped] + [b.submit(run, i) for i in rest]:
            future.result()


# MARK: Build

AREAS = {"New York City": (40.49, -74.26, 40.92, -73.70), "Los Angeles": (33.7, -118.7, 34.35, -117.9),
         "San Francisco Bay": (37.2, -122.6, 38.0, -121.8), "Washington DC": (38.79, -77.12, 39.0, -76.9),
         "London": (51.28, -0.51, 51.69, 0.33), "Toronto": (43.55, -79.7, 43.9, -79.1),
         "Sydney": (-34.2, 150.6, -33.5, 151.4), "Sao Paulo": (-23.8, -46.9, -23.3, -46.3),
         "Madrid": (40.3, -3.9, 40.6, -3.5), "Rome": (41.75, 12.3, 42.05, 12.75)}


def build(inputs, out=RESOURCES):
    def load(name):
        with open(os.path.join(inputs, name)) as f:
            return json.load(f)
    replies = [load(n) for n in ("nodes.json", "reldev.json", "force.json")]
    relations = load("rels.json")
    day = min(datetime.date.fromisoformat(r["osm3s"]["timestamp_osm_base"][:10]) for r in replies + [relations])
    nodes = {e["id"]: e for r in replies for e in r["elements"] if e["type"] == "node"}
    everywhere = osm_cameras(nodes, relations["elements"])
    codes = banned_codes()
    _, shapes = banned_shapes(load("ne.json"), codes)
    left_out = collections.Counter()
    cameras = []
    for camera in everywhere:
        country = country_of(camera[2], camera[3], shapes)
        if country:
            left_out[country] += 1
        else:
            cameras.append(camera)

    streets = Streets(row for b in "12345" for row in load(f"cl_{b}.json"))
    tickets = {kind: [(m, load(f"nyc_{code}_{m}.json")) for m in NYC_MONTHS] for kind, code in NYC_CODES.items()}
    nyc, dropped, missed = nyc_cameras(tickets, streets)

    with open(os.path.join(out, "SpeedCameras.bin"), "wb") as f:
        f.write(pack(cameras, day))
    with open(os.path.join(out, "NYCEnforcementCameras.json"), "w") as f:
        f.write("[\n" + ",\n".join(json.dumps(r, separators=(",", ":")) for r in nyc) + "\n]\n")

    sites = {c[0]: c for c in cameras}
    print(f"OpenStreetMap as of {day}: {len({c[0] for c in everywhere})} cameras, "
          f"{len(sites)} bundled ({len(cameras)} records)")
    print("  by kind:", dict(collections.Counter(KIND_NAMES[c[5]] for c in sites.values()).most_common()))
    print("  left out, warnings illegal:", dict(left_out.most_common()))
    print(f"NYC sites: {len(nyc)}", dict(collections.Counter(r["kind"] for r in nyc)),
          "with a direction:", sum(r["bearing"] is not None for r in nyc),
          "with a limit:", sum(r["mph"] is not None for r in nyc))
    print("  left out:", {f"{k}, {why}": n for (k, why), n in dropped.items()})
    for count, kind, text, county in missed[:25]:
        print(f"    not placed: {text} [{county}] {kind}, {count} tickets")
    for name, (s, w, n, e) in AREAS.items():
        inside = sum(s <= c[2] <= n and w <= c[3] <= e for c in sites.values())
        city = sum(s <= r["lat"] <= n and w <= r["lon"] <= e for r in nyc)
        print(f"  {name}: {inside} from OpenStreetMap" + (f", {city} from the city" if city else ""))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--inputs", required=True, help="directory of downloads")
    parser.add_argument("--fetch", action="store_true", help="download what is missing first")
    parser.add_argument("--out", default=RESOURCES)
    options = parser.parse_args()
    if options.fetch:
        download(options.inputs)
    build(options.inputs, options.out)
