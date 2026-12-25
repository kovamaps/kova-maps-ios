#!/usr/bin/env python3
"""Builds the enforcement cameras bundled with the app, so a drive has cameras offline, on a busy
Overpass server and before the first lookup answers.

  python3 Scripts/speed_cameras.py --inputs DIR --fetch    download what DIR is missing
  python3 Scripts/speed_cameras.py --inputs DIR            build the three files and print coverage
  python3 Scripts/speed_cameras.py --inputs DIR --cities   only the two city files (Overpass is down)

Writes:
- Waypoint/Resources/SpeedCameras.bin: every speed, red-light and average-speed camera in
  OpenStreetMap (© OpenStreetMap contributors, ODbL 1.0; the file is offered under the same
  licence), except in the countries of `CameraWarningLaw`, where warning about them is illegal.
- Waypoint/Resources/NYCEnforcementCameras.json: New York City's speed and red-light camera sites,
  in the shape of the `cameras_in_box` feed. The city publishes no list of them, but every ticket
  they issue names the site ("WB ATLANTIC AVE @ CLASSON AVE") in NYC Open Data's Parking
  Violations. Only counts per site are downloaded, never a ticket, plate or person. Each site is
  placed where the two streets meet in the city's own Centerline, or in OpenStreetMap where the
  Centerline lacks one of them.
- Waypoint/Resources/CityEnforcementCameras.json: the cameras other cities and states list themselves
  (`city_cameras`), in the same shape.
- Waypoint/Resources/CountryEnforcementCameras.bin: the national lists of South Korea and Taiwan, too
  long for that shape, in the first file's.

Standard library only. No Apple, Google, Waze or other proprietary data.
"""
import argparse
import collections
import concurrent.futures
import csv
import datetime
import difflib
import hashlib
import html
import io
import json
import math
import os
import re
import statistics
import string
import struct
import sys
import urllib.parse
import urllib.request
import zipfile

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
BOUND = {"NB": 0, "EB": 90, "SB": 180, "WB": 270, "NEB": 45, "SEB": 135, "SWB": 225, "NWB": 315}
WORDS = {"AVENUE": "AVE", "AV": "AVE", "STREET": "ST", "ROAD": "RD", "BOULEVARD": "BLVD", "BL": "BLVD",
         "PARKWAY": "PKWY", "PKY": "PKWY", "PKW": "PKWY", "EXPRESSWAY": "EXPY", "EXPWY": "EXPY",
         "EXP": "EXPY", "EXPRESSWY": "EXPY", "TURNPIKE": "TPKE", "TNPK": "TPKE", "PLACE": "PL",
         "DRIVE": "DR", "LANE": "LN", "COURT": "CT", "TERRACE": "TER", "TERR": "TER", "PLAZA": "PLZ",
         "SQUARE": "SQ", "HIGHWAY": "HWY", "CONCOURSE": "CONC", "NORTH": "N", "SOUTH": "S",
         "EAST": "E", "WEST": "W", "SAINT": "ST", "FT": "FORT", "MT": "MOUNT", "BRDWAY": "BROADWAY",
         "BWAY": "BROADWAY", "GR": "GRAND", "BCH": "BEACH", "HEIGHTS": "HTS", "CIRCLE": "CIR",
         "EXTENSION": "EXT", "BRIDGE": "BRG", "CRESCENT": "CRES", "FIRST": "1", "SECOND": "2",
         "THIRD": "3", "FOURTH": "4", "FIFTH": "5", "SIXTH": "6", "SEVENTH": "7", "EIGHTH": "8",
         "FREEWAY": "FWY", "SOUTHWEST": "SW", "BV": "BLVD", "WHITEPLAINS": "WHITE PLAINS", "LITTLENECK": "LITTLE NECK",
         "VILLAGEE": "VILLAGE E", "WOODHVN": "WOODHAVEN", "RHNLNDR": "RHINELANDER", "WILLIAMSBRDG": "WILLIAMSBRIDGE"}


def street(name):
    """One spelling per street: "E 129TH STREET" and Centerline's "E  129 ST" are "E 129 ST"."""
    name = re.sub(r"\(.*?\)", " ", name.upper().replace(".", " ").replace("'", ""))
    name = re.sub(r"\s*/\s*", " / ", re.sub(r"[^A-Z0-9 /]", " ", name))
    name = re.sub(r"\b([NSEW])(?=\d+(?:ST|ND|RD|TH)\b)", r"\1 ", name)                     # "E143RD ST"
    name = re.sub(r"\b(\d+(?:ST|ND|RD|TH)?)(?=(?:ST|AVE?|PL|RD|DR)\b)", r"\1 ", name)      # "147THST", "28AV"
    name = re.sub(r"\b([A-Z]{4,})BLVD\b", r"\1 BLVD", name).replace("COLLEGE PT", "COLLEGE POINT")      # "VICTORYBLVD"
    words = re.sub(r"\b(\d+)(?:ST|ND|RD|TH)\b", r"\1", re.sub(r"\b(\d+)\s*(?:ST|ND|RD|TH)\b(?=\s*\S)", r"\1", name)).split()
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
    m = re.match(r"([NS]?[EW]B|[NS]B)\b\s*", text)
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


# One street, two names no spelling rule joins, by borough.
ALSO = {("1", "6 AVE"): "AVE OF THE AMERICAS", ("1", "MALCOLM X BLVD"): "LENOX AVE", ("1", "FDR DR"): "FRANKLIN D ROOSEVELT DR", ("4", "126 ST"): "SEAVER WAY",
        ("4", "N CONDUIT BLVD"): "N CONDUIT AVE", ("3", "N CONDUIT BLVD"): "N CONDUIT AVE", ("4", "BAY 32 ST"): "BEACH 32 ST",
        ("2", "BRONX AND PELHAM PKWY"): "PELHAM PKWY", ("4", "L I E N SVC RD"): "HORACE HARDING EXPY"}
TYPES = {"AVE", "ST", "RD", "BLVD", "PKWY", "EXPY", "TPKE", "PL", "DR", "LN", "CT", "TER", "PLZ", "SQ", "HWY", "CONC", "CIR", "LOOP", "CRES", "WAY", "FWY"}
SERVICE_ROAD = re.compile(r"\s*(?:\b[NSEW]\s+)?\b(?:SVC\s*RD|SVCRD|SERVICE\s*RD|SERVICERD)$")
CUT_AT = 38            # a ticket's two lines hold about this many letters: a name that fills them may go on


def block(text):
    """(travel bearing or None, street, one end, the other) of "NB 33 ST. 30 AV - 28AV", a stretch
    between two streets, or None."""
    text = re.sub(r"\s+", " ", text.upper()).strip()
    m = None if "@" in text else re.fullmatch(r"(?:([NS]?[EW]B|[NS]B)\s+)?(.+?)(?:\.\s*|\s-\s|(?<=AVE)\s|(?<=PKWY)\s|(?<=PWY)\s)(.+?)\s*-\s*(.+)", text)
    return m and (BOUND.get(m.group(1)), street(m.group(2)), street(m.group(3)), street(m.group(4)))


def metres(a, b):
    """Between two (lon, lat) points; flat, which is exact enough inside one city."""
    k = math.cos(math.radians((a[1] + b[1]) / 2))
    return math.hypot((a[0] - b[0]) * k, a[1] - b[1]) * 111_195


def bearing(a, b):
    k = math.cos(math.radians((a[1] + b[1]) / 2))
    return math.degrees(math.atan2((b[0] - a[0]) * k, b[1] - a[1])) % 360


def turn(a, b):
    return abs((a - b + 180) % 360 - 180)


BESIDE = 40               # metres from a corner to the far carriageway of a boulevard


class Streets:
    """The city's Centerline, by borough and street name. Its lines end at every corner;
    OpenStreetMap's run on, so there a corner can be `inside` a line."""

    def __init__(self, rows, inside=False):
        self.inside = inside
        self.lines = collections.defaultdict(lambda: collections.defaultdict(list))
        for row in rows:
            geometry = row.get("the_geom")
            if not geometry:
                continue
            for line in geometry["coordinates"]:
                line = [tuple(p[:2]) for p in line]
                names = {street(row.get("full_street_name") or ""), street(row.get("stname_label") or "")}
                for name in sorted(names - {""}):          # in one order, so a build repeats itself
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

    def nearest(self, borough, on, cross, reach):
        """Where two streets that stop short of each other come closest, within `reach` metres."""
        box = reach / 80_000
        gaps = [(metres(p, q), p) for p in {q for line, *_ in self.lines[borough][on] for q in line}
                for q in {q for line, *_ in self.lines[borough][cross] for q in line} if abs(p[0] - q[0]) < box and abs(p[1] - q[1]) < box]
        gaps = [g for g in gaps if g[0] <= reach]
        return [p for gap, p in gaps if gap <= min(gaps)[0] + 1]

    def crossings(self, borough, on, cross):
        """Where the two streets share a corner, else where they pass within 30 m (a service road,
        an overpass)."""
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
            here = [i for i in (range(len(line)) if self.inside else (0, len(line) - 1)) if metres(line[i], point) <= 3]
            for along, onward in ((side, way_on) for i in here for side, way_on in ((line[i:], True), (line[i::-1], False))):
                if len(along) < 2:
                    continue
                away = next((q for q in along[1:] if metres(along[0], q) >= 15), along[-1])
                out = bearing(along[0], away)                       # leaving the corner
                for heading, digitised in ((out, onward), ((out + 180) % 360, not onward)):
                    if (way == "FT" and not digitised) or (way == "TF" and digitised) or way == "NV":
                        continue
                    off = turn(heading, bound)
                    if off <= 60 and (best is None or off < best[0]):
                        best = (off, heading, mph)
        return best and (best[1], best[2])

    def beside(self, on, point, bound):
        """`approach` for a corner that isn't on the carriageway a site names: the street's lines within
        `BESIDE` metres, in whichever borough, by the way each runs past the corner. Up to 75° off
        what the ticket says ("NB" on Boston Road, which runs 64° or 244°): the other way is then at
        least 105° off, so the two can't be confused. None when no line there runs that way."""
        best, limits = None, set()
        for known in self.lines.values():
            for line, way, mph in known.get(on, ()):
                near = min(range(len(line)), key=lambda i: metres(line[i], point))
                if metres(line[near], point) > BESIDE:
                    continue
                first = next((i for i in range(near, -1, -1) if metres(line[i], line[near]) >= 15), 0)
                last = next((i for i in range(near, len(line)) if metres(line[i], line[near]) >= 15), len(line) - 1)
                if metres(line[first], line[last]) < 1:
                    continue
                out = bearing(line[first], line[last])
                for heading, digitised in ((out, True), ((out + 180) % 360, False)):
                    if (way == "FT" and not digitised) or (way == "TF" and digitised) or way == "NV":
                        continue
                    off = turn(heading, bound)
                    if off <= 75:
                        limits.add(mph)
                        best = min(best or (off, heading), (off, heading))
        # A limit only where every line that way has the same, and never an expressway's: the camera
        # may be on its service road, which has a lower one.
        return best and (best[1], limits.pop() if len(limits) == 1 and not on.endswith("EXPY") else None)

    def place(self, borough, bound, on, cross):
        """((lon, lat), travel bearing or None, mph or None, the two streets as the city spells
        them), or None when the city has no such corner, or several far apart."""
        undirected = None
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
                    return undirected
                if not undirected:
                    middle = tuple(sum(c) / len(points) for c in zip(*points))
                    undirected = min(points, key=lambda p: metres(p, middle)), None, None, (a, b)
                    # "EB ASTORIA BLVD" is Astoria Boulevard South, not the North that runs the other way.
                    if bound is None:
                        return undirected
        return undirected


def like(name, known, borough, cut=False, any_type=False):
    """The city's streets a ticket's name can stand for when none is spelled that way: without the
    type ("W 97TH"), by another name, a service road by its road's, cut off at the line's end, or
    with the wrong type ("DUNKIRK AVE" for Dunkirk Street)."""
    out = []
    for part in [name] + (name.split(" / ") if " / " in name else []):
        part = ALSO.get((borough, part), part)
        for form in dict.fromkeys((part, SERVICE_ROAD.sub("", part), re.sub(r"(?<=PKWY)([NSEW])$", r" \1", part),
                                   re.sub(r"\s+(?:[NSEW]B|EXIT \d+)$", "", part))):
            out += [form] if form in known else []
            out += [k for k in known if k.split()[:-1] == form.split() and k.split()[-1] in TYPES]
            if any_type and form.split()[-1] in TYPES:
                out += [k for k in known if k.split()[:-1] == form.split()[:-1] and k.split()[-1] in TYPES]
            if cut and len(form) >= (2 if any_type else 4):
                out += [k for k in known if k.startswith(form)]
    return list(dict.fromkeys(out))


SHORT_OF = 100            # metres: a ramp's end, a wide junction. Further, and a pin on one isn't at the other
APART = 150               # metres between the corners two streets share, before "the corner" says too little
STRETCH = 175, 250        # the same two, once nothing else fits: the pin is then within a block of the camera


def loosely(streets, borough, bound, on, cross, cut, last=False):
    """A site read by likeness, and only where a single corner of the borough fits: every reading
    whose streets meet has to meet at the same place. The `last` try allows more."""
    known = streets.lines[borough]
    short, apart = STRETCH if last else (SHORT_OF, APART)
    choices = lambda name, is_cut: like(name, known, borough, is_cut, last) or [n for n in streets.names(borough, name)]
    pairs = [(a, b) for a in choices(on, False) for b in choices(cross, cut) if a != b]
    for meet in (streets.crossings, lambda *names: streets.nearest(*names, short)):
        found = [(a, b, points) for a, b in pairs if (points := meet(borough, a, b))]
        if found:
            break
    everywhere = [p for _, _, points in found for p in points]
    if not found or spread(everywhere) > apart:
        return None
    if bound is not None:
        for a, b, points in found:
            for p in points:
                if way := streets.approach(borough, a, p, bound):
                    return p, way[0], way[1], (a, b)
    a, b, points = found[0]
    middle = tuple(sum(c) / len(points) for c in zip(*points))
    return min(points, key=lambda p: metres(p, middle)), None, None, (a, b)


BLOCK_METRES = 900        # longer, and "between" says too little to put a pin on


def midblock(streets, borough, bound, on, start, end, cut):
    """A ticket's stretch of street: the street's own point nearest the middle of it."""
    a, b = loosely(streets, borough, bound, on, start, False), loosely(streets, borough, bound, on, end, cut)
    if not a or not b or metres(a[0], b[0]) > BLOCK_METRES:
        return None
    name = a[3][0]
    middle = tuple((x + y) / 2 for x, y in zip(a[0], b[0]))
    point = min((p for line, *_ in streets.lines[borough][name] for p in line), key=lambda p: metres(p, middle))
    # The next corner, if the street has no point between: then the one it starts at.
    way = bound is not None and streets.approach(borough, name, point, bound)
    return point, way[0] if way else None, way[1] if way else a[2], (name, a[3][1])


NYC_BOXES = {"1": (40.68, -74.03, 40.88, -73.90), "2": (40.78, -73.94, 40.92, -73.75), "3": (40.56, -74.05, 40.74, -73.85),
             "4": (40.53, -73.97, 40.81, -73.69), "5": (40.49, -74.26, 40.65, -74.05)}


def osm_streets(rows):
    """OpenStreetMap's named streets as Centerline's rows, for every borough whose box they touch."""
    for row in rows:
        shape = json.loads(row["shape"])
        lines = shape["coordinates"] if shape["type"] == "MultiLineString" else [shape["coordinates"]]
        limit = re.match(r"(\d+) mph", row.get("maxspeed") or "")
        names = [n for key in ("name", "alt_name") for part in (row.get(key) or "").split(";") for n in re.split(r"/| - ", part) if n.strip()]
        for borough, (s, w, n, e) in NYC_BOXES.items():
            if any(s <= y <= n and w <= x <= e for line in lines for x, y in line):
                for name in names:
                    yield {"the_geom": {"coordinates": lines}, "full_street_name": name, "boroughcode": borough,
                           "trafdir": {"yes": "FT", "-1": "TF"}.get(row.get("oneway"), "TW"), "posted_speed": limit and limit.group(1)}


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


def read_loosely_in(maps, borough, reading, cut):
    """The one corner a site's text can mean, trying the likeliest first: its own borough in the city's
    map, then in OpenStreetMap, which has the lanes and the Nassau side the city leaves out, then the
    boroughs next door (a county line runs down the middle of a street), then with more allowed."""
    parsed, stretch = site(reading), block(reading)
    # The county is missing on a few: then the one borough that has the corner.
    for last in (False, True):
        for where in ([borough], [b for b in "12345" if b != borough]) if borough else ["12345"]:
            for streets in maps:
                hits = [h for b in where if (h := loosely(streets, b, *parsed, cut, last) if parsed
                                             else stretch and midblock(streets, b, *stretch, cut))]
                # Near a borough's edge OpenStreetMap's streets count for both: one place, found twice.
                if hits and all(metres(h[0], hits[0][0]) < 5 for h in hits):
                    return hits[0], parsed or stretch
                if hits:
                    return None
    return None


def nyc_cameras(tickets, streets, osm=None):
    """The feed's rows for {kind: [(month, rows)]} of ticket counts per site, and what was left out."""
    maps = [m for m in (streets, osm) if m]
    out, dropped = {}, collections.Counter()
    missed, read_loosely = [], []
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
                cut = len((first or "") + (second or "")) >= CUT_AT
                for reading in readings(first, second):
                    if found := read_loosely_in(maps, borough, reading, cut):
                        placed, parsed = found
                        read_loosely.append((count, kind, reading, " x ".join(placed[3])))
                        break
            if not placed:
                dropped[kind, "not placed"] += 1
                missed.append((count, kind, readings(first, second)[0], county))
                continue
            (lon, lat), heading, mph, (on, cross) = placed
            if heading is None and parsed[0] is not None:
                way = next((w for m in maps if (w := m.beside(on, (lon, lat), parsed[0]))), None)
                # The ticket names the traffic it watches: without its direction the app would warn
                # every other approach too, so a site whose street doesn't run that way is left out.
                if not way:
                    dropped[kind, "no such direction"] += 1
                    missed.append((count, kind, readings(first, second)[0], county))
                    continue
                heading, mph = way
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
    return sorted(out.values(), key=lambda r: r["id"]), dropped, sorted(missed, key=str, reverse=True), read_loosely


# MARK: Other cities' own lists

COMPASS = {"N": 0, "NE": 45, "E": 90, "SE": 135, "S": 180, "SW": 225, "W": 270, "NW": 315}
TRAVEL = re.compile(r"\b(?:([NS][EW]|[NSEW])/?B|(NORTH|SOUTH)?[ -]?(EAST|WEST)?[ -]?BOUND)\b")


def travel(text):
    """The bearing of the traffic a city's text names ("Malcolm X Ave e/b @ MLK Jr Ave SE", "SEB",
    "HINDMARSH DRIVE EASTBOUND BETWEEN ..."), wherever it stands in it, or None when it names none or
    several. An address's quadrant ("Wheeler Rd SE") is not one, as `travel_bearing` of
    supabase/imports/cameras_import.py. A field may also be only the letter or the word."""
    text = (text or "").upper().strip()
    initials = lambda *words: "".join(w[0] for w in words if w)
    ways = {m.group(1) or initials(m.group(2), m.group(3)) for m in TRAVEL.finditer(text)} - {""}
    if alone := re.fullmatch(r"(NORTH|SOUTH)?[ -]?(EAST|WEST)?", text):
        ways = {initials(*alone.groups())}
    elif text in COMPASS:
        ways = {text}
    return COMPASS.get(ways.pop()) if len(ways) == 1 else None


def approaches(*fields):
    """The bearing for each way a camera's fields list ("NA" is none), or one None when none does."""
    return sorted({way for f in fields if (way := travel(f)) is not None}) or [None]


def city_cameras(load):
    """The feed's rows from what each city publishes. Positions are the cities' own, so nothing is
    looked up. Vans that move about (most of Canberra's list) are not cameras at a place."""
    out = {}

    def add(city, kind, lat, lon, name, bearing=None, mph=None, kph=None):
        try:
            lat, lon = float(lat), float(lon)
        except (TypeError, ValueError):
            return
        if not (-90 <= lat <= 90 and -180 <= lon <= 180) or (lat == 0 and lon == 0):
            return
        id_ = f"{city}:{kind}:{round(lat, 5)},{round(lon, 5)}:{'x' if bearing is None else bearing}"
        out[id_] = {"id": id_, "kind": kind, "lat": round(lat, 6), "lon": round(lon, 6), "bearing": bearing,
                    "mph": mph, "kph": kph, "name": re.sub(r"\s+", " ", name or "").strip() or None}

    for r in load("chicago_speed.json"):
        # A camera for each way it lists; one that lists both has two.
        for way in approaches(r.get("first_approach"), r.get("second_approach")):
            add("chi", "speed", r.get("latitude"), r.get("longitude"), r.get("address"), way)
    for r in load("chicago_red.json"):
        for way in approaches(r.get("first_approach"), r.get("second_approach"), r.get("third_approach")):
            add("chi", "red_light", r.get("latitude"), r.get("longitude"), r.get("intersection"), way)
    for f in load("dc.json")["features"]:
        p = f["properties"]
        kind = {"Speed": "speed", "Red Light": "red_light"}.get(p.get("ENFORCEMENT_TYPE"))
        if kind and p.get("ACTIVE_STATUS") == "Active":
            text = p.get("LOCATION_DESCRIPTION") or ""
            limit = p.get("SPEED_LIMIT") if kind == "speed" else None
            add("dc", kind, p.get("CAMERA_LATITUDE"), p.get("CAMERA_LONGITUDE"), re.sub(r"\s(?:[NS][EW]|[NSEW])/?B\s*$", "", text, flags=re.I),
                travel(text), mph=int(limit) if limit and 5 <= int(limit) <= 65 else None)
    # Since April 2025 Alberta's intersection cameras may only watch the light.
    for r in load("edmonton.json"):
        add("yeg", "red_light", r.get("latitude"), r.get("longitude"), f"{r.get('approach', '')} {r.get('cross_street', '')}", travel(r.get("travel_direction")))
    for r in load("calgary.json"):
        lon, lat = (r.get("point") or {}).get("coordinates") or (None, None)
        text = r.get("description") or ""
        add("yyc", "red_light", lat, lon, re.split(r"Direction\s*:", text)[0], travel(text))
    # Speed cameras have been illegal in Ontario since November 2025; its red-light ones stay.
    for f in load("toronto_red.json")["features"]:
        for lon, lat in (f.get("geometry") or {}).get("coordinates") or []:
            add("yyz", "red_light", lat, lon, (f["properties"].get("NAME") or "").replace(" And ", " & "))
    kinds = {"RED LIGHT AND SPEED CAMERA": "red_light_speed", "FIXED ONLY SPEED CAMERA": "speed", "POINT TO POINT CAMERA": "average_speed"}
    for r in load("act.json"):
        if kind := kinds.get(r.get("camera_type")):
            text = r.get("location_description") or ""
            add("act", kind, r.get("latitude"), r.get("longitude"), text.split(", ")[0], travel(text))
    for f in load("ottawa_red.json")["features"]:
        p = f["properties"]
        add("yow", "red_light", p.get("LATITUDE"), p.get("LONGITUDE"), (p.get("location_desc") or "").replace(" and ", " & "), travel(p.get("CAMERA_FACING")))
    for f in load("york_red.json")["features"]:
        if f["properties"].get("LIFECYCLESTATUS") == "Active":
            lon, lat = f["geometry"]["coordinates"]
            add("york", "red_light", lat, lon, (f["properties"].get("LOCATIONDESC") or "").replace(" and ", " & "))
    # A mobile radar's place is a stretch of road it visits, so only the fixed ones.
    kinds = {"Radar photo fixe": "speed", "Radar photo fixe et surveillance au feu rouge": "red_light_speed", "Appareil de surveillance au feu rouge": "red_light"}
    for f in load("quebec.json")["features"]:
        p = f["properties"]
        if (kind := kinds.get(p.get("typeAppareil"))) and not p.get("dateFinService"):
            text = p.get("description") or ""
            way = re.search(r"en direction ((?:nord|sud)?-?(?:est|ouest)?)\b", text)
            lon, lat = f["geometry"]["coordinates"][:2]
            add("qc", kind, lat, lon, re.split(r",| en direction ", text)[0], way and travel("".join({"nord": "N", "sud": "S", "est": "E", "ouest": "W"}[w] for w in way.group(1).split("-") if w)))
    for name, kind in (("baltimore_speed.json", "speed"), ("baltimore_red.json", "red_light")):
        for f in load(name)["features"]:
            lon, lat = f["geometry"]["coordinates"]
            text = f["properties"].get("Location") or ""
            for way in approaches(*re.findall(r"\b[NSEW]B\b", text)):
                add("bal", kind, lat, lon, re.sub(r"\s+(?:[NSEW]B|and|Blk)\b", "", text), way)
    for name, kind in (("arlington_speed.json", "speed"), ("arlington_red.json", "red_light")):
        for f in load(name)["features"]:
            p = f["properties"]
            if p.get("Retired") or p.get("Active") == "No":
                continue
            lon, lat = f["geometry"]["coordinates"]
            cross, limit = p.get("IntersectingStreet"), str(p.get("NonSchoolSpeedLimit") or "")
            add("arl", kind, lat, lon, string.capwords((p.get("Street") or "") + (f" & {cross}" if cross else "")), travel(p.get("Direction")),
                mph=int(limit) if limit.isdigit() else None)
    for f in load("tacoma.json")["features"]:
        p = f["properties"]
        lon, lat = f["geometry"]["coordinates"]
        limit = re.match(r"(\d+) MPH", p.get("speed_limit") or "")
        add("tac", "red_light" if p.get("cameratype") == "Red Light" else "speed", lat, lon, re.sub(r"^\d+ Block of ", "", p.get("address") or ""),
            travel(p.get("direction_of_travel")), mph=int(limit.group(1)) if limit else None)
    for r in csv.reader(io.StringIO(load("nsw.csv"))):
        # "Hume Highway, between Rookwood Road and Stacey Street (school zone)", and one or two places.
        if len(r) >= 6 and re.match(r"-\d", r[4]):
            for i in range(4, min(len(r), 8) - 1, 2):          # whole pairs only: a row can stop after the first
                lat, lon = r[i:i + 2]
                add("nsw", "speed", lat, lon, re.split(r", (?:between|at|near)| \((?:North|South|East|West)bound", r[2])[0], travel(r[2]))
    for place in re.findall(r"<Placemark.*?</Placemark>", load("hong_kong_red.kmz"), re.S):
        cells = dict(re.findall(r"<th>(\w+)</th>\s*<td>(.*?)</td>", place, re.S))
        at = re.search(r"<coordinates>\s*([\d.]+),([\d.]+)", place)
        text = html.unescape(cells.get("SITE_DESC_ENG", ""))
        if at and text:
            name = re.sub(r"\s*\(.*?\)|^JUNCTION OF ", "", text)
            name = re.sub(r"\s+(?:AT )?JUNCTION WITH\s+", " & ", name, count=1)
            add("hk", "red_light", at.group(2), at.group(1), string.capwords(name),
                travel(" ".join(re.findall(r"\((.*?)\)", text))))      # "SHATIN ROAD SB SLIP ROAD" is a street
    return sorted(out.values(), key=lambda r: r["id"])


# MARK: National lists

KOREA, TAIWAN = (33.0, 124.5, 38.7, 131.0), (21.8, 118.1, 26.4, 122.1)
CHINESE = {name: i * 45 for i, name in enumerate(["北", "東北", "東", "東南", "南", "西南", "西", "西北"])}


def taiwan_heading(text):
    """Which way the traffic it watches goes, from "北向南", "往南", "南向" or "南下車道"; None for both ways."""
    text = text.strip()
    if "雙" in text or re.match("(南北|東西|北南|西東)向", text):
        return None
    way = "([東西]?[南北]|[東西][南北]?)"
    m = re.match(f"(?:由|從)?{way}(?:向|往|朝){way}", text)
    if m:
        return CHINESE.get(m.group(2), CHINESE.get(m.group(2)[::-1]))
    m = re.fullmatch(f"往?{way}(?:向|向車道|下|上|下車道|上車道|下方向|上方向|側)?", text)
    return m and CHINESE.get(m.group(1), CHINESE.get(m.group(1)[::-1]))


def misplaced(rows):
    """Which of [(place name, (road, kilometre post) or None, (lon, lat))] can't be where they say: far from
    the others of their district, or from the posts nearest theirs on the same road. Lists typed in by
    hand have a freeway's camera in the middle of a city, and it would warn there."""
    wrong, districts, roads = set(), collections.defaultdict(list), collections.defaultdict(list)
    for i, (name, post, at) in enumerate(rows):
        if name:
            districts[name].append(i)
        if post:
            roads[post[0]].append((post[1], i))
    for own in districts.values():
        middle = tuple(statistics.median(rows[i][2][axis] for i in own) for axis in (0, 1))
        away = {i: metres(rows[i][2], middle) for i in own}
        if len(own) >= 3:
            wrong |= {i for i in own if away[i] > max(25_000, 4 * statistics.median(away.values()))}
    for own in roads.values():
        for post, i in own:
            near = sorted((abs(other - post), j) for other, j in own if j != i)[:4]
            # No two places on a road are further apart than the road between them.
            off = sum(metres(rows[i][2], rows[j][2]) > apart * 1300 + 4000 for apart, j in near)
            if len(near) >= 3 and off > len(near) / 2:
                wrong.add(i)
    return wrong


def country_cameras(load):
    """(id, index, lat, lon, heading, kind, kph) as `osm_cameras`, from the national police lists. The
    heading is the camera's, back at the traffic, as OpenStreetMap's are."""
    out = {}

    def add(country, box, lat, lon, kind, kph, travel=None):
        try:
            lat, lon = float(lat), float(lon)
        except (TypeError, ValueError):
            return
        if not (box[0] <= lat <= box[2] and box[1] <= lon <= box[3]):
            return
        heading = None if travel is None else (travel + 180) % 360
        # Two lanes' cameras on one gantry are one place.
        key = f"{country}:{kind}:{lat:.5f},{lon:.5f}:{heading}"
        id_ = 1 << 62 | int.from_bytes(hashlib.sha256(key.encode()).digest()[:7], "big")       # no node of OpenStreetMap's
        out[id_] = (id_, 0, lat, lon, heading, kind, kph if kph and 20 <= kph <= 130 else None)

    def placed(rows, name, post, lat, lon):
        kept = []
        for r in rows:
            try:
                kept.append((r, (name(r), post(r), (float(r[lon]), float(r[lat])))))
            except (KeyError, TypeError, ValueError):
                pass
        wrong = misplaced([k for _, k in kept])
        if wrong:
            print(f"    {len(wrong)} of {len(kept)} not where they say:", *sorted(str(kept[i][1]) for i in wrong)[:12], sep="\n      ")
        return [r for i, (r, _) in enumerate(kept) if i not in wrong]

    district = lambda *keys: lambda r: " ".join(r.get(k) or "" for k in keys) if r.get(keys[-1]) else None
    for r in placed(load("korea.json"), district("CTPRVN_NM", "SIGNGU_NM"), lambda r: None, "LATITUDE", "LONGITUDE"):
        # 1 speed, 2 a light; 3 and 4 are bus lanes and parking. A stretch timed end to end has a start and an end.
        codes = {c.lstrip("0") for c in str(r.get("REGLT_SE") or "").split("+")}
        limit = str(r.get("LMTT_VE") or "")
        kind = RED_LIGHT_AND_SPEED if {"1", "2"} <= codes else RED_LIGHT if "2" in codes else SPEED if "1" in codes else None
        if str(r.get("REGLT_SCTN_LC_SE") or "").strip() in ("1", "2") and "2" not in codes and codes & {"1", "99"}:
            kind = AVERAGE
        if kind:
            add("kr", KOREA, r.get("LATITUDE"), r.get("LONGITUDE"), kind, int(limit) if limit.isdigit() else None)

    def freeway(r):
        m = re.search(r"(國道.+?號)\D*([\d.]+)\s*公里", r.get("Address") or "")
        return m and (m.group(1), float(m.group(2)))

    for r in placed(csv.DictReader(io.StringIO(load("taiwan.csv").lstrip("\ufeff"))), district("CityName", "RegionName"), freeway, "Latitude", "Longitude"):
        text = (r.get("Address") or "") + (r.get("direct") or "")
        kind = AVERAGE if "區間" in text else RED_LIGHT_AND_SPEED if "闖紅燈" in text else SPEED
        limit = str(r.get("limit") or "")
        add("tw", TAIWAN, r.get("Latitude"), r.get("Longitude"), kind, int(limit) if limit.isdigit() else None, taiwan_heading(r.get("direct") or ""))
    return list(out.values())


# MARK: Downloads

OVERPASS = ["https://overpass-api.de/api/interpreter", "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
            "https://overpass.private.coffee/api/interpreter", "https://overpass.kumi.systems/api/interpreter"]
STALE = datetime.timedelta(days=14)      # a mirror can stand still for months and answer all the same
QUERIES = {
    "nodes.json": '[out:json][timeout:120];node["highway"="speed_camera"];out body;',
    "rels.json": '[out:json][timeout:120];rel["type"="enforcement"];out body;',
    "reldev.json": '[out:json][timeout:120];rel["type"="enforcement"];node(r:"device");out body;',
    "force.json": '[out:json][timeout:120];rel["type"="enforcement"];node(r:"force");out body;',
}
NATURAL_EARTH = ("https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/"
                 "ne_10m_admin_0_countries.geojson")
POSTPASS = "https://postpass.geofabrik.de/api/interpreter"
NYC_STREETS = ("SELECT osm_id AS id, tags->>'name' AS name, tags->>'alt_name' AS alt_name, tags->>'oneway' AS oneway, "
               "tags->>'maxspeed' AS maxspeed, ST_AsGeoJSON(ST_SnapToGrid(geom, 0.000001)) AS shape FROM postpass_line "
               "WHERE osm_type='W' AND geom && ST_MakeEnvelope(-74.26, 40.49, -73.69, 40.92, 4326) AND tags ? 'name' "
               "AND tags ? 'highway' AND tags->>'highway' NOT IN ('footway', 'path', 'steps', 'cycleway')")
SODA = "https://data.cityofnewyork.us/resource/"
VIOLATIONS = "pvqr-7yc4"            # Parking Violations Issued, fiscal year 2027 (from 1 July 2026)
EVERY = "/query?where=1%3D1&outFields=*&outSR=4326&f=geojson"
CITY_LISTS = {
    "chicago_speed.json": "https://data.cityofchicago.org/resource/4i42-qv3h.json?$limit=5000",
    "chicago_red.json": "https://data.cityofchicago.org/resource/thvf-6diy.json?$limit=5000",
    "dc.json": "https://maps2.dcgis.dc.gov/dcgis/rest/services/DCGIS_DATA/Public_Safety_WebMercator/MapServer/43/query?where=1%3D1&outFields=*&f=geojson",
    "edmonton.json": "https://data.edmonton.ca/resource/7fnd-72gr.json?$limit=5000",
    "calgary.json": "https://data.calgary.ca/resource/dv2f-necx.json?$limit=5000",
    "toronto_red.json": "https://ckan0.cf.opendata.inter.prod-toronto.ca/dataset/9fcff3e1-3737-43cf-b410-05acd615e27b/resource/"
                        "7e4ac806-4e7a-49d3-81e1-7a14375c9025/download/red-light-cameras-data-4326.geojson",
    "act.json": "https://www.data.act.gov.au/resource/426s-vdu4.json?$limit=5000",
    "ottawa_red.json": "https://services.arcgis.com/G6F8XLCl5KtAlZ2G/arcgis/rest/services/Red_Light_Camera_Locations/FeatureServer/0" + EVERY,
    "york_red.json": "https://ww8.yorkmaps.ca/arcgis/rest/services/OpenData/Traffic/MapServer/1" + EVERY,
    "quebec.json": "https://ws.mapserver.transports.gouv.qc.ca/swtq?service=wfs&version=2.0.0&request=getfeature&typename=ms:radars_photos&srsname=EPSG:4326&outputformat=geojson",
    "baltimore_speed.json": "https://services3.arcgis.com/ZTvQ9NuONePFYofE/ArcGIS/rest/services/ATVES_Speed_Cameras_Fixed/FeatureServer/3" + EVERY,
    "baltimore_red.json": "https://services3.arcgis.com/ZTvQ9NuONePFYofE/ArcGIS/rest/services/Baltimore_ATVES_Red_Light_Camera/FeatureServer/0" + EVERY,
    "arlington_speed.json": "https://arlgis.arlingtonva.us/arcgis/rest/services/Open_Data/od_DES_Signal_PhotoSpeed_Cameras_pnt/FeatureServer/0" + EVERY,
    "arlington_red.json": "https://arlgis.arlingtonva.us/arcgis/rest/services/Open_Data/od_DES_Signal_PhotoRED_Cameras_pnt/FeatureServer/0" + EVERY,
    "tacoma.json": "https://services3.arcgis.com/SCwJH1pD8WSn5T5y/arcgis/rest/services/AutomatedEnforcementLocations_Tacoma/FeatureServer/0" + EVERY,
    "nsw.csv": "https://opendata.transport.nsw.gov.au/data/dataset/fb34bd89-443a-448c-a4a5-7c8caab70c44/resource/bcf2f6f4-ecfb-40e1-a807-0d5eb5f51507/download/fixed-speed-cameras_1.csv",
    "hong_kong_red.kmz": "https://www.td.gov.hk/datagovhk_td/junctions-with-rlc/resources/junctions_with_rlc.kmz",
    "taiwan.csv": "https://opdadm.moi.gov.tw/api/v1/no-auth/resource/api/dataset/EA5E6FCD-B82D-43B7-A5CF-E9893253187E/resource/46B9A079-22C7-42D9-B8EC-90FFC5E3F6D3/download",
}
KOREAN_LIST = "https://www.data.go.kr/download/"      # the public "download" button of dataset 15028200, in pages
NYC_CODES = {"speed": "36", "red_light": "7"}
NYC_MONTHS = ["2026-07-01", "2026-08-01", "2026-09-01", "2026-10-01", "2026-11-01"]


def next_month(day):
    d = datetime.date.fromisoformat(day)
    return (d.replace(day=28) + datetime.timedelta(days=4)).replace(day=1).isoformat()


def ask(url, data=None, timeout=150):
    request = urllib.request.Request(url, data=data, headers={"User-Agent": "osm-camera-bundle/1.0"})
    with urllib.request.urlopen(request, timeout=timeout) as reply:
        return reply.read()


def korean_list(page=2000):
    headers = {"User-Agent": "osm-camera-bundle/1.0", "Accept": "application/json", "X-Requested-With": "XMLHttpRequest"}

    def read(path, query):
        url = f"{KOREAN_LIST}{path}?{urllib.parse.urlencode(query, doseq=True)}"
        for attempt in range(4):
            try:
                with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=170) as reply:
                    return json.loads(reply.read())
            except (OSError, ValueError):
                if attempt == 3:
                    raise
    head = read("columList.json", {"pk": "15028200", "ext": "CSV"})
    table, total = head["tableVO"], head["totalCount"]
    ask_page = lambda i: read("standard.json", {"publicDataPk": "15028200", "colNmList": table["colNmList"], "totalCount": total,
                                                "svcTableNm": table["svcTableNm"], "perPage": page, "page": i})
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        rows = [r for part in pool.map(ask_page, range(1, -(-total // page) + 1)) for r in part]
    keep = ("CTPRVN_NM", "SIGNGU_NM", "LATITUDE", "LONGITUDE", "REGLT_SE", "LMTT_VE", "REGLT_SCTN_LC_SE", "ITLPC", "REFERENCE_DATE")
    return json.dumps([{k: r.get(k) for k in keep} for r in rows], ensure_ascii=False).encode()


def download(inputs, cities_only=False):
    """What `inputs` is missing. One file per request, so a run cut short carries on."""
    def overpass(name):
        for url in OVERPASS:
            try:
                data = ask(url, urllib.parse.urlencode({"data": QUERIES[name]}).encode())
                answer = json.loads(data)
                if "remark" in answer:                    # a 200 that ran out of time or memory
                    raise ValueError(answer["remark"][:80])
                made = datetime.datetime.fromisoformat(answer["osm3s"]["timestamp_osm_base"].replace("Z", "+00:00"))
                if datetime.datetime.now(datetime.timezone.utc) - made > STALE:
                    raise ValueError(f"a mirror left behind at {made:%Y-%m-%d}")
                return data
            except (OSError, ValueError) as error:
                print(name, url, error, file=sys.stderr)
        raise SystemExit(f"{name}: no Overpass server answered; run --fetch again later")

    def soda(dataset, query):
        return ask(f"{SODA}{dataset}.json?{urllib.parse.urlencode(query)}")

    jobs = {} if cities_only else {name: (lambda name=name: overpass(name)) for name in QUERIES}
    jobs.update({name: (lambda url=url: ask(url)) for name, url in CITY_LISTS.items()})
    jobs["korea.json"] = korean_list
    jobs["ne.json"] = lambda: ask(NATURAL_EARTH)
    jobs["nyc_osm.json"] = lambda: ask(POSTPASS, urllib.parse.urlencode({"options[geojson]": "false", "data": NYC_STREETS}).encode())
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


def write_rows(path, rows):
    with open(path, "w") as f:
        f.write("[\n" + ",\n".join(json.dumps(r, separators=(",", ":"), ensure_ascii=False) for r in rows) + "\n]\n")


def build(inputs, out=RESOURCES, cities_only=False):
    def load(name):
        if name.endswith(".kmz"):
            with zipfile.ZipFile(os.path.join(inputs, name)) as z:
                return z.read(next(n for n in z.namelist() if n.endswith(".kml"))).decode("utf-8")
        with open(os.path.join(inputs, name), encoding="utf-8") as f:
            return json.load(f) if name.endswith(".json") else f.read()
    codes = banned_codes()
    _, shapes = banned_shapes(load("ne.json"), codes)
    if not cities_only:
        build_world(load, shapes, out)

    streets = Streets(row for b in "12345" for row in load(f"cl_{b}.json"))
    osm = Streets(osm_streets(load("nyc_osm.json")["result"]), inside=True)
    tickets = {kind: [(m, load(f"nyc_{code}_{m}.json")) for m in NYC_MONTHS] for kind, code in NYC_CODES.items()}
    nyc, dropped, missed, read_loosely = nyc_cameras(tickets, streets, osm)
    write_rows(os.path.join(out, "NYCEnforcementCameras.json"), nyc)
    print(f"NYC sites: {len(nyc)}", dict(collections.Counter(r["kind"] for r in nyc)),
          "with a direction:", sum(r["bearing"] is not None for r in nyc),
          "with a limit:", sum(r["mph"] is not None for r in nyc))
    print("  left out:", {f"{k}, {why}": n for (k, why), n in dropped.items()})
    for count, kind, text, found in read_loosely:
        print(f"    read by likeness: {text} {kind}, {count} tickets => {found}")
    for count, kind, text, county in missed:
        print(f"    not placed: {text} [{county}] {kind}, {count} tickets")

    cities = city_cameras(load)
    if any(country_of(r["lat"], r["lon"], shapes) for r in cities):
        raise SystemExit("a city list in a country where warnings are illegal")
    write_rows(os.path.join(out, "CityEnforcementCameras.json"), cities)
    national = country_cameras(load)
    day = datetime.date.fromtimestamp(min(os.path.getmtime(os.path.join(inputs, n)) for n in ("korea.json", "taiwan.csv")))
    with open(os.path.join(out, "CountryEnforcementCameras.bin"), "wb") as f:
        f.write(pack(national, day))
    print(f"National lists: {len(national)}", {name: dict(collections.Counter(KIND_NAMES[c[5]] for c in national if (c[3] < 123) == west))
                                               for name, west in (("Taiwan", True), ("South Korea", False))},
          "with a direction:", sum(c[4] is not None for c in national))
    print(f"Other cities' own lists: {len(cities)}", dict(collections.Counter(r["id"].split(":")[0] for r in cities)))


def build_world(load, shapes, out):
    replies = [load(n) for n in ("nodes.json", "reldev.json", "force.json")]
    relations = load("rels.json")
    day = min(datetime.date.fromisoformat(r["osm3s"]["timestamp_osm_base"][:10]) for r in replies + [relations])
    nodes = {e["id"]: e for r in replies for e in r["elements"] if e["type"] == "node"}
    everywhere = osm_cameras(nodes, relations["elements"])
    left_out = collections.Counter()
    cameras = []
    for camera in everywhere:
        country = country_of(camera[2], camera[3], shapes)
        if country:
            left_out[country] += 1
        else:
            cameras.append(camera)
    with open(os.path.join(out, "SpeedCameras.bin"), "wb") as f:
        f.write(pack(cameras, day))
    sites = {c[0]: c for c in cameras}
    print(f"OpenStreetMap as of {day}: {len({c[0] for c in everywhere})} cameras, "
          f"{len(sites)} bundled ({len(cameras)} records)")
    print("  by kind:", dict(collections.Counter(KIND_NAMES[c[5]] for c in sites.values()).most_common()))
    print("  left out, warnings illegal:", dict(left_out.most_common()))
    for name, (s, w, n, e) in AREAS.items():
        print(f"  {name}: {sum(s <= c[2] <= n and w <= c[3] <= e for c in sites.values())} from OpenStreetMap")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--inputs", required=True, help="directory of downloads")
    parser.add_argument("--fetch", action="store_true", help="download what is missing first")
    parser.add_argument("--cities", action="store_true", help="leave the world's file as it is")
    parser.add_argument("--out", default=RESOURCES)
    options = parser.parse_args()
    if options.fetch:
        download(options.inputs, options.cities)
    build(options.inputs, options.out, options.cities)
