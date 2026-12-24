#!/usr/bin/env python3
"""Builds Waypoint/Resources/TransitAtlas.bin: the lines, stations and entrances of the cities in
transit_cities.json, for the Transit map. Offline, and in the operators' own colours.

  python3 Scripts/transit_atlas_fetch.py INPUTS     what it reads
  python3 Scripts/transit_atlas.py INPUTS           build, and print what each city got
  python3 Scripts/transit_atlas.py INPUTS paris     look at one city; writes nothing

Sources: OpenStreetMap's route relations and entrances (© OpenStreetMap contributors, ODbL 1.0; the
file is offered under the same licence) and, for New York, the MTA's, PATH's and NYC Ferry's public
timetables and the MTA's lists of stations and entrances. Nothing from Apple, Google or Mapbox.

A route in OpenStreetMap is every track of every variant both ways. On a map that is one line per
colour, so tracks beside one already drawn in that colour are left out, and where several colours
share a corridor each gets its `side` (in line widths, to the right of its path) so they lie next to
each other. Standard library only.
"""
import collections
import concurrent.futures
import csv
import io
import json
import math
import os
import re
import struct
import sys
import unicodedata
import zipfile
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
OUTPUT = os.path.join(os.path.dirname(HERE), "Waypoint", "Resources", "TransitAtlas.bin")

MODES = {"subway": "metro", "light_rail": "light_rail", "monorail": "monorail", "tram": "tram",
         "train": "rail", "ferry": "ferry"}
ORDER = ["metro", "rail", "light_rail", "monorail", "tram", "ferry"]
# For a line nobody has given a colour.
PLAIN = {"metro": "4A6FA5", "light_rail": "3C8D7D", "monorail": "3C8D7D", "tram": "7A8B3A",
         "rail": "6B7A90", "ferry": "2F7FB8"}
# What the operator publishes, where OpenStreetMap has none or another shade: NJ Transit's own GTFS
# route_color, read December 24, 2026. The MTA, PATH and NYC Ferry colours come with their feeds.
OFFICIAL = {
    "NJ Transit": {"NEC": "DD3439", "North Jersey Coast": "03A3DF", "Raritan Valley": "F2A537", "Main": "FFD411", "Bergen County": "FFD411",
                   "Port Jervis": "FFD411", "Morristown": "08A652", "Gladstone": "A4C9AA", "Montclair-Boonton": "E66859",
                   "Pascack Valley": "94219A", "Meadowlands": "C1AA72", "River Line": "00008B"},
    "Hudson–Bergen Light Rail": {"*": "008080"},
    "Newark Light Rail": {"*": "009AD1"},
}
# A row of branches is a wall of stripes: from four up these are drawn as one, in this colour. The
# LIRR's is its own for the City Terminal Zone.
TRUNK = {"LIRR": "4D5357", "NJ Transit": "F26522"}
TRUNK_FROM = 4
# A station on lines without short names wears its operator's.
SHORT = {"LIRR": ("LIRR", "0039A6"), "Metro-North": ("MNR", "0039A6"), "PATH": ("PATH", "004D9F"),
         "NJ Transit": ("NJT", "F26522"), "Staten Island Railway": ("SIR", "08179C"),
         "AirTrain JFK": ("AirTrain", "E0592A"), "Caltrain": ("Caltrain", "E31837"), "Metra": ("Metra", "005DAA"),
         "Metrolink": ("Metrolink", "005F83"), "MARC": ("MARC", "F47B20"), "VRE": ("VRE", "156DB4"),
         "Tri-Rail": ("Tri-Rail", "00754A"), "SunRail": ("SunRail", "F5B324")}
# New York's own feeds: which networks of OpenStreetMap's they stand in for.
REPLACED = re.compile(r"nyc subway|new york city subway|staten island railway|\blirr\b|long island rail|metro-north|\bpath\b|nyc ferry", re.I)
SHOWN_AS = {"6X": "6", "7X": "7", "FX": "F", "GS": "S", "FS": "S", "H": "S", "SF": "S", "SR": "S", "SI": "SIR"}
# Trains that call once or twice in a city and leave: not its transit. India's expresses go by a five-digit
# number from 1 or 2 (its locals' start with another), China's by a letter and a number.
INTERCITY = re.compile(
    r"amtrak|acela|\bice\b|\bicn\b|intercity|eurocity|\btgv\b|thalys|eurostar|flixtrain|nightjet|shinkansen|lner|london north eastern"
    r"|avanti|crosscountry|via rail|\bave\b|alvia|media distancia|frecciarossa|railjet|\bhsr\b|\bktx\b|\byht\b|al boraq"
    r"|rajdhani|shatabdi|duronto|gatimaan|superfast|sampark kranti|vande bharat|double decker express|\bmail\b|shosholoza|northern explorer"
    r"|新幹線|サンダーバード|はまかぜ|のぞみ|ひかり|こだま|みずほ|さくら|つばさ|かがやき|はくたか|しらさぎ|かもめ|ソニック|ゆふ|きのさき|まいづる"
    r"|自強|莒光|太魯閣|普悠瑪|\b[12]\d{4}\b|\b[VGDCKTZ]\d{1,4}[/：:](?=.*[\u4e00-\u9fff])", re.I)
# Whose colour a line wears that OpenStreetMap has none for: (mode, network or operator, ref or name,
# colour), the first that fits. All read December 24, 2026.
KNOWN = [(mode, re.compile(who, re.I), re.compile(what, re.I), colour) for mode, who, what, colour in [
    # From the operators' own timetables (route_color in their GTFS).
    ("ferry", r"san francisco bay ferry|^WETA", r"shuttle", "FFD400"),
    ("ferry", r"san francisco bay ferry|^WETA", r"richmond", "004576"),
    ("ferry", r"san francisco bay ferry|^WETA", r"harbor bay", "C74A5D"),
    ("ferry", r"san francisco bay ferry|^WETA", r"south san francisco", "851F83"),
    ("ferry", r"san francisco bay ferry|^WETA", r"vallejo", "008C99"),
    ("ferry", r"san francisco bay ferry|^WETA", r"seaplane", "DF7A1C"),
    ("ferry", r"san francisco bay ferry|^WETA", r"oakland|alameda", "4FAB47"),
    ("ferry", r"^staten island ferry|NYCDOT", r"", "FF8330"),
    ("ferry", r"^seastreak", r"", "013067"),
    ("ferry", r"ny waterway", r"^PI-M\b", "4FBFA5"),
    ("ferry", r"ny waterway", r"^PI-H14-BPC-11\b", "9A4597"),
    ("ferry", r"ny waterway", r"^HT-11\b", "7D004E"),
    ("ferry", r"ny waterway", r"^HT-BPC\b", "F47D38"),
    ("ferry", r"ny waterway", r"^LH-H14-M\b", "EB859C"),
    ("ferry", r"ny waterway", r"^PH-HT-M\b", "FF0000"),
    ("ferry", r"ny waterway", r"^E-PI-M\b", "F9AA8F"),
    ("ferry", r"ny waterway", r"^PH-BPC\b", "00B2E6"),
    ("ferry", r"ny waterway", r"^MB-PH-11\b", "85C557"),
    ("ferry", r"king county|metro transit", r"973|west seattle", "4298CC"),
    ("ferry", r"king county|metro transit", r"975|vashon", "32CD32"),
    ("ferry", r"^MBTA|massachusetts bay trans", r"", "008EAA"),
    ("ferry", r"chicago water taxi", r"", "E9F602"),
    ("ferry", r"^aquabus", r"", "995AA4"),
    ("ferry", r"^translink$|west coast express|coast mountain", r"seabus", "746661"),
    ("ferry", r"^AT$|^fullers|auckland transport|sealink (new zealand|pine|travel)|^explore group|belaire|island direct", r"", "00B1BF"),
    ("ferry", r"brisbane|citycat|river ?city ferries|translink.*queensland", r"", "61C5C9"),
    ("ferry", r"transperth", r"", "009645"),
    ("ferry", r"transport for new south wales|^sydney ferries", r"", "5AB031"),
    ("ferry", r"^movia", r"", "1A4F6C"),
    ("ferry", r"^BKK|budapesti közlekedési", r"", "D0033F"),
    ("ferry", r"transtejo|soflusa|^TTSL", r"montijo", "E6126C"),
    ("ferry", r"transtejo|soflusa|^TTSL", r"seixal", "009A9E"),
    ("ferry", r"transtejo|soflusa|^TTSL", r"cacilhas", "FAB900"),
    ("ferry", r"transtejo|soflusa|^TTSL", r"barreiro", "5185C4"),
    ("ferry", r"transtejo|soflusa|^TTSL", r"trafaria|porto brandão", "ED7402"),
    ("rail", r"^mbta|^keolis commuter", r"", "80276C"),
    ("rail", r"^septa", r"", "4F758B"),
    ("rail", r"altamont|^ACE\b", r"", "77297D"),
    ("rail", r"^trenitalia", r"", "DA1D2A"),
    ("rail", r"philippine national rail|^PNR", r"", "E58E11"),
    # From Wikipedia's or Wikidata's record of the lines (Module:Adjacent stations, sRGB colour).
    ("rail", r"mumbai suburban|central railway.*mumbai", r"trans.?harbour", "EBAB27"),
    ("rail", r"mumbai suburban", r"harbour", "5664AE"),
    ("rail", r"mumbai suburban", r"western", "EF4A27"),
    ("rail", r"mumbai suburban", r"central", "34B556"),
    ("rail", r"southern railway|^SR$", r"^west line", "FB3210"),
    ("rail", r"southern railway|^SR$", r"^north line", "0700FD"),
    ("rail", r"southern railway|^SR$", r"^south line", "16A117"),
    ("rail", r"iarnród|irish rail", r"dart", "00BB00"),
    ("rail", r"iarnród|irish rail", r"commuter", "00A550"),
    ("rail", r"marmaray", r"", "5A5F5C"),
    ("rail", r"北京市郊铁路", r"城市副中心|S1\d\d|sub-central", "11385B"),
    ("rail", r"上海市域铁路", r"机场", "BBBBBB"),
    ("rail", r"VRR", r"^S5\b", "98C60F"),
    ("rail", r"VRR", r"^S68\b", "14BAE6"),
    ("rail", r"VRR", r"^S8\b", "B23815"),
    ("rail", r"VRR", r"^S28\b", "4A0B4D"),
    ("rail", r"A-Welle|Passepartout", r"^S25\b", "F17079"),
    ("rail", r"A-Welle", r"^S27\b", "75593B"),
    ("rail", r"A-Welle|Passepartout", r"^S29\b", "00C0F3"),
    ("rail", r"A-Welle", r"^S23\b", "FECE08"),
    ("rail", r"Ostwind", r"^S27\b", "BB9977"),
    ("rail", r"Ostwind", r"^S17\b", "798649"),
    ("rail", r"Schwyz", r"^S31\b", "FFC709"),
    ("ferry", r"river services|woolwich", r"woolwich", "B3304A"),
    ("tram", r"^STIBM|azienda trasporti milanesi|^ATM$", r"", "F38230"),
    ("tram", r"^MARTA", r"", "4ABDD0"),
    ("tram", r"دبي|dubai|^RTA$", r"", "01A0B1"),
    ("monorail", r"", r"palm (jumeirah )?monorail", "748477"),
    # A train with no colour of its own wears its company's.
    ("rail", r"", r"^HX\b|heathrow express", "532E63"),
    ("rail", r"south western railway$", r"waterloo|SWR|guildford|reading|windsor|hounslow", "24398C"),
    ("rail", r"southeastern|^south eastern$", r"", "389CFF"),
    ("rail", r"greater anglia", r"", "D70428"),
    ("rail", r"thameslink", r"", "FF5AA4"),
    ("rail", r"^southern$|govia thameslink", r"", "8CC63E"),
    ("rail", r"great western railway|^GWR$", r"", "0A493E"),
    ("rail", r"chiltern", r"", "00BFFF"),
    ("rail", r"west midlands (railway|trains)", r"", "FF8300"),
    ("rail", r"london northwestern", r"", "00BF6F"),
    ("rail", r"scotrail", r"", "1E467D"),
    ("rail", r"^東急|^tokyu", r"新横浜|shin-?yokohama", "890D84"),
    ("rail", r"東日本旅客鉄道|^JR ?成田|east japan railway|JR ?東日本", r"", "0A8C0D"),
    ("rail", r"西日本旅客鉄道|アーバンネットワーク|^JR west|west japan railway", r"", "0068B7"),
    ("rail", r"東海旅客鉄道|^JR ?東海|^JR central", r"", "EE6D00"),
    ("rail", r"九州旅客鉄道|^JR kyushu|kyushu railway", r"", "E50012"),
    ("rail", r"北海道旅客鉄道|^JR hokkaido|hokkaido railway", r"", "00BD16"),
    ("rail", r"^近鉄|近畿日本鉄道|^kintetsu", r"", "0068B7"),
    ("rail", r"^小田急|^odakyu", r"", "0583C8"),
    ("rail", r"^京成|^keisei", r"", "011A68"),
    ("rail", r"^京急|^京浜急行|^keikyu", r"", "00BFFF"),
    ("rail", r"^阪神|^hanshin", r"", "1F64B1"),
    ("rail", r"^相模鉄道|^sotetsu", r"", "0F0536"),
    ("rail", r"臺灣鐵路|臺鐵|台鐵|^TRA$|taiwan railway", r"", "090980"),
]]
NAMED = {"red": "E0342C", "blue": "0A5FC4", "green": "1F9A4C", "yellow": "F2C21A", "orange": "F08A1C",
         "purple": "8A3FB0", "brown": "8A5A33", "pink": "E55A9B", "gray": "7A858F", "grey": "7A858F",
         "silver": "A5ACB0", "gold": "C8A02C", "black": "2B2B2B", "magenta": "C4268A", "cyan": "1FA8C9",
         "violet": "7A3FB0", "navy": "1C3F8C", "teal": "178A8A", "maroon": "7D2230", "lime": "7AC143"}

STEP, BESIDE = 25.0, 45.0          # metres
TWIN, TWIN_LENGTH = 250.0, 2_500.0
SAME_WAY = math.pi / 5

Route = collections.namedtuple("Route", "mode ref colour network chains stops")
Stop = collections.namedtuple("Stop", "name at group")


def colour_of(raw):
    text = (raw or "").split(";")[0].strip().lower()
    if re.fullmatch(r"#?[0-9a-f]{6}", text):
        return text.lstrip("#").upper()
    if re.fullmatch(r"#[0-9a-f]{3}", text):
        return "".join(c + c for c in text[1:]).upper()
    return NAMED.get(text)


def known_colour(mode, tags):
    """KNOWN's colour for a route: by its network, else its operator."""
    called = [tags.get(k) or "" for k in ("ref", "name", "name:en")]
    for who in filter(None, map(tags.get, ("network", "network:en", "operator", "operator:en", "name"))):
        for m, whose, which, colour in KNOWN:
            if m == mode and whose.search(who) and any(map(which.search, called)):
                return colour


def network_of(tags):
    return (tags.get("network:en") or tags.get("network") or tags.get("operator:en") or tags.get("operator") or "").split(";")[0].strip()


def is_intercity(tags):
    return bool(INTERCITY.search(" ".join(filter(None, map(tags.get, ("network", "network:en", "operator", "name", "service", "ref"))))))


def ref_of(tags):
    ref = (tags.get("ref:en") or tags.get("ref") or "").split(";")[0].strip()
    ref = re.sub(r"^<(.+)>$", r"\1", ref)                             # "<6>" is the 6's express
    ref = re.sub(r"^(\d+)(号线|號線|호선)$", r"\1", ref)
    return re.sub(r"^(?:line|línea|linha|ligne|linea|linia|tram|metro)\s+(\w{1,3})$", r"\1", ref, flags=re.I)


def is_badge(ref):
    """Short enough to be a line's badge: "A", "12", "U2", "RB23". Not "Victoria"."""
    return 0 < len(ref) <= 4 and (len(ref) <= 2 or not re.search(r"[a-z]{2}", ref))


# MARK: geometry, in metres around the city's middle

def dense(line):
    out = line[:1]
    for (ax, ay), (bx, by) in zip(line, line[1:]):
        n = max(1, math.ceil(math.hypot(bx - ax, by - ay) / STEP))
        out += [(ax + (bx - ax) * k / n, ay + (by - ay) * k / n) for k in range(1, n + 1)]
    return out


def angles(line):
    last = len(line) - 1
    return [math.atan2(line[min(last, i + 1)][1] - line[max(0, i - 1)][1],
                       line[min(last, i + 1)][0] - line[max(0, i - 1)][0]) for i in range(len(line))]


def length(line):
    return sum(math.hypot(b[0] - a[0], b[1] - a[1]) for a, b in zip(line, line[1:]))


def off_axis(a, b):
    """The angle between two tracks, whichever way each is drawn."""
    d = abs(a - b) % math.pi
    return min(d, math.pi - d)


def simplify(line, tolerance):
    """Douglas-Peucker, without recursion."""
    keep, todo = {0, len(line) - 1}, [(0, len(line) - 1)]
    while todo:
        i, j = todo.pop()
        (ax, ay), (bx, by) = line[i], line[j]
        dx, dy = bx - ax, by - ay
        square, far, at = dx * dx + dy * dy, tolerance, None
        for k in range(i + 1, j):
            px, py = line[k][0] - ax, line[k][1] - ay
            t = max(0, min(1, (px * dx + py * dy) / square)) if square else 0
            d = math.hypot(px - t * dx, py - t * dy)
            if d > far:
                far, at = d, k
        if at is not None:
            keep.add(at)
            todo += [(i, at), (at, j)]
    return [line[k] for k in sorted(keep)]


def join(ways):
    """A route's ways, in the relation's order, joined where they meet."""
    same = lambda a, b: math.hypot(a[0] - b[0], a[1] - b[1]) < 1
    out, ways_in = [], 0
    for way in ways:
        if out:
            line = out[-1]
            if ways_in == 1 and not same(line[-1], way[0]) and not same(line[-1], way[-1]) \
                    and (same(line[0], way[0]) or same(line[0], way[-1])):
                line.reverse()                    # the first way's direction shows only at the second
            if same(line[-1], way[0]):
                line += way[1:]
                ways_in += 1
                continue
            if same(line[-1], way[-1]):
                line += way[-2::-1]
                ways_in += 1
                continue
        out.append(list(way))
        ways_in = 1
    return out


def encode(points):
    """Google's encoding of (longitude, latitude) pairs, five places."""
    out, before = [], (0, 0)
    for lon, lat in points:
        now = (round(lat * 1e5), round(lon * 1e5))
        for a, b in zip(now, before):
            n = ~((a - b) << 1) if a < b else (a - b) << 1
            while n >= 0x20:
                out.append(chr((0x20 | (n & 0x1F)) + 63))
                n >>= 5
            out.append(chr(n + 63))
        before = now
    return "".join(out)


class Grid:
    """Points with a direction and an owner, to ask what runs beside a point."""

    def __init__(self, size=BESIDE):
        self.size, self.cells = size, collections.defaultdict(list)

    def add(self, line, turns, owner):
        for (x, y), a in zip(line, turns):
            self.cells[int(x // self.size), int(y // self.size)].append((x, y, a, owner))

    def beside(self, p, angle):
        """Each owner with track beside `p` going its way: its nearest point's distance and direction."""
        cx, cy, reach, found = int(p[0] // self.size), int(p[1] // self.size), self.size ** 2, {}
        for i in (cx - 1, cx, cx + 1):
            for j in (cy - 1, cy, cy + 1):
                for x, y, a, owner in self.cells.get((i, j), ()):
                    d = (x - p[0]) ** 2 + (y - p[1]) ** 2
                    if d <= reach and off_axis(a, angle) <= SAME_WAY and (owner not in found or d < found[owner][0]):
                        found[owner] = (d, a)
        return found

    def is_near(self, p):
        """Whether any track is within reach, whichever way it goes."""
        cx, cy = int(p[0] // self.size), int(p[1] // self.size)
        return any((x - p[0]) ** 2 + (y - p[1]) ** 2 <= self.size ** 2 for i in (cx - 1, cx, cx + 1) for j in (cy - 1, cy, cy + 1)
                   for x, y, _, _ in self.cells.get((i, j), ()))


def unseen(line, grid, tunnels=None):
    """The stretches of `line` that don't lie beside one already in the grid, which it then joins.
    `tunnels` is a wider grid of the same: a stretch that leaves the drawn line and is back within
    TWIN_LENGTH, never far from it, is the other direction's tunnel. Not for trams, whose two
    directions do take different streets."""
    turns = angles(line)
    covered = [bool(grid.beside(p, a)) for p, a in zip(line, turns)]
    out = []
    for i, j, is_covered in runs(covered):
        piece = line[max(0, i - 1):j + 1]
        if is_covered or len(piece) < 2 or length(piece) <= (250 if any(covered) else 60):      # crossovers and platform ends aren't lines
            continue
        if tunnels and i and j < len(line) and length(piece) < TWIN_LENGTH and all(map(tunnels.is_near, piece)):
            continue
        out.append(piece)
    grid.add(line, turns, 0)
    if tunnels:
        tunnels.add(line, turns, 0)
    return out


def once(chains, mode):
    """One track of each pair, one variant of each branch: the longest first, then what it lacks."""
    grid, tunnels = Grid(), Grid(TWIN) if mode in ("metro", "rail") else None
    return [piece for line in sorted((c for c in chains if len(c) > 1), key=len, reverse=True) for piece in unseen(line, grid, tunnels)]


# MARK: a city

class Place:
    """A city's box, less what belongs to the cities listed before it."""

    def __init__(self, box, taken=()):
        self.box, self.taken = box, [t for t in taken if t[0] < box[2] and t[2] > box[0] and t[1] < box[3] and t[3] > box[1]]
        self.lat0, self.lon0 = (box[0] + box[2]) / 2, (box[1] + box[3]) / 2
        self.kx, self.ky = 111_320 * math.cos(math.radians(self.lat0)), 111_320

    def xy(self, lat, lon):
        return ((lon - self.lon0) * self.kx, (lat - self.lat0) * self.ky)

    def lon_lat(self, p):
        return (p[0] / self.kx + self.lon0, p[1] / self.ky + self.lat0)

    def has(self, p):
        lon, lat = self.lon_lat(p)
        within = lambda b: b[0] <= lat <= b[2] and b[1] <= lon <= b[3]
        return within(self.box) and not any(map(within, self.taken))

    def clip(self, line):
        runs = [[]]
        for p in dense(line):
            if self.has(p):
                runs[-1].append(p)
            elif runs[-1]:
                runs.append([])
        return [r for r in runs if len(r) > 1]


def osm_routes(elements, place, skip=None):
    """The routes of an Overpass answer. `skip` is a pattern of networks another source covers."""
    nodes, ways = {}, {}
    for e in elements:
        tags = e.get("tags", {})
        if e["type"] == "node":
            nodes[e["id"]] = e
        elif e["type"] == "way" and "platform" not in tags.get("public_transport", "") and tags.get("railway") != "platform":
            line = [place.xy(p["lat"], p["lon"]) for p in e.get("geometry", []) if p]
            if len(line) > 1:
                ways[e["id"]] = line
    relations = [e for e in elements if e["type"] == "relation"]
    tagged = {}               # one variant of a line often lacks the colour the others have
    for r in relations:
        t = r.get("tags", {})
        colour = colour_of(t.get("colour") or t.get("color"))
        if colour and ref_of(t):
            tagged.setdefault((t.get("route"), t.get("network"), ref_of(t)), colour)
    out = []
    for r in relations:
        t = r.get("tags", {})
        mode = MODES.get(t.get("route"))
        if not mode or t.get("state") in ("proposed", "construction", "abandoned", "disused") or "tourism" in (t.get("usage"), t.get("service")):
            continue
        network = network_of(t)
        if mode == "rail" and is_intercity(t):
            continue
        if skip and skip.search(f"{network} {t.get('operator', '')}"):
            continue
        ref = ref_of(t)
        own = OFFICIAL.get(network, {})
        colour = own.get(ref) or own.get("*") or colour_of(t.get("colour") or t.get("color")) \
            or tagged.get((t.get("route"), t.get("network"), ref)) \
            or known_colour(mode, t) or PLAIN[mode]
        if colour in ("FFFFFF", "FEFEFE"):
            colour = PLAIN[mode]
        members = r.get("members", [])
        track = [ways[m["ref"]] for m in members if m["type"] == "way" and m["ref"] in ways
                 and "platform" not in m["role"] and "stop" not in m["role"]]
        stops = []
        for m in members:
            n = nodes.get(m["ref"]) if m["type"] == "node" else None
            tags = n.get("tags", {}) if n else {}
            name = tags.get("name:en") or tags.get("name")
            if name and "entrance" not in m["role"] and tags.get("railway") != "subway_entrance":
                stops.append(Stop(name.strip(), place.xy(n["lat"], n["lon"]), None))
        out.append(Route(mode, ref, colour, network, [c for line in join(track) for c in place.clip(line)],
                         [s for s in stops if place.has(s.at)]))
    return [r for r in out if r.chains or r.stops]


def table(archive, name):
    path = next((n for n in archive.namelist() if n.split("/")[-1] == name), None)
    if path is None:
        return []
    return csv.DictReader(io.StringIO(archive.read(path).decode("utf-8-sig")), skipinitialspace=True)


def gtfs_routes(data, place, mode, network, name=None, shown=None):
    """An operator's own timetable: for each pair of ends a route runs between, its busiest path.
    Pairs with under one train in forty are diversions."""
    z = zipfile.ZipFile(io.BytesIO(data))
    routes = {r["route_id"]: r for r in table(z, "routes.txt")}
    trips = {t["trip_id"]: (t["route_id"], t.get("shape_id")) for t in table(z, "trips.txt")}
    ends, calls = {}, collections.defaultdict(set)
    stops = {s["stop_id"]: s for s in table(z, "stops.txt")}
    station = lambda i: stops[i].get("parent_station") or i
    for row in table(z, "stop_times.txt"):
        trip, at = trips.get(row["trip_id"]), int(row["stop_sequence"])
        if not trip or row["stop_id"] not in stops:
            continue
        stop = station(row["stop_id"])
        calls[trip[0]].add(stop)
        first, last = ends.get(row["trip_id"], ((at, stop), (at, stop)))
        ends[row["trip_id"]] = (min(first, (at, stop)), max(last, (at, stop)))
    use = collections.defaultdict(lambda: collections.defaultdict(collections.Counter))
    for trip, (first, last) in ends.items():
        route, shape = trips[trip]
        use[route][tuple(sorted((first[1], last[1])))][shape] += 1
    wanted = {}
    for route, pairs in use.items():
        total = sum(sum(c.values()) for c in pairs.values())
        wanted[route] = {c.most_common(1)[0][0] for c in pairs.values() if sum(c.values()) * 40 >= total}
    needed, paths = set().union(*wanted.values()), collections.defaultdict(list)
    for p in table(z, "shapes.txt"):
        if p["shape_id"] in needed:
            paths[p["shape_id"]].append((int(p["shape_pt_sequence"]), float(p["shape_pt_lat"]), float(p["shape_pt_lon"])))
    out = []
    for route, shapes in sorted(wanted.items()):
        r = routes[route]
        ref = name(r) if name else SHOWN_AS.get(route, r.get("route_short_name") or route)
        colour = colour_of(r.get("route_color")) or PLAIN[mode]
        lines = [[place.xy(lat, lon) for _, lat, lon in sorted(paths[s])] for s in sorted(shapes) if s in paths]
        out.append(Route(mode, ref, colour, network, [c for line in lines for c in place.clip(line)],
                         [s for s in (Stop(" ".join(stops[i]["stop_name"].split()), place.xy(float(stops[i]["stop_lat"]), float(stops[i]["stop_lon"])), None)
                                      for i in sorted(calls[route])) if place.has(s.at)] if shown is None else shown))
    return out


def new_york(read, place):
    """The operators' own lines. The subway's stations are the MTA's list with its daytime service:
    the timetable has the night's too, when the 4 stops at every local station."""
    subway = gtfs_routes(read("subway.zip"), place, "metro", "NYC Subway", shown=[])
    colours = {r.ref: r.colour for r in subway}
    calls = collections.defaultdict(list)
    for s in json.loads(read("mta-stations.json")):
        at = place.xy(float(s["gtfs_latitude"]), float(s["gtfs_longitude"]))
        for ref in s["daytime_routes"].split():
            calls[ref].append(Stop(s["stop_name"], at, s["complex_id"]))
    out = [r._replace(network="Staten Island Railway") if r.ref == "SIR" else r for r in subway]
    out += [Route("metro", ref, colours[ref], "Staten Island Railway" if ref == "SIR" else "NYC Subway", [], stops)
            for ref, stops in sorted(calls.items())]
    branch = lambda r: re.sub(r"\s+Branch$", "", r["route_long_name"])
    # Between Penn Station, Grand Central or Atlantic Terminal and Jamaica: the branches' own trunk.
    out += [r for r in gtfs_routes(read("lirr.zip"), place, "rail", "LIRR", branch) if r.ref != "City Terminal Zone"]
    out += gtfs_routes(read("mnr.zip"), place, "rail", "Metro-North", branch)
    out += gtfs_routes(read("path.zip"), place, "metro", "PATH", lambda r: "PATH")
    out += gtfs_routes(read("ferry.zip"), place, "ferry", "NYC Ferry")
    return out


def trunks(routes):
    """Where four or more of a railway's branches run together they are drawn as one line."""
    for network, colour in TRUNK.items():
        own = [r for r in routes if r.network == network and r.mode == "rail"]
        grid, pieces = Grid(), []
        for r in own:
            for c in r.chains:
                grid.add(c, angles(c), r.colour)
        for r in own:
            kept = []
            for c in r.chains:
                shared = settle([len(grid.beside(p, a)) >= TRUNK_FROM for p, a in zip(c, angles(c))])
                for i, j, is_trunk in runs(shared):
                    (pieces if is_trunk else kept).append(c[i:min(len(c), j + 1)])
            r.chains[:] = kept
        if pieces:
            routes = routes + [Route("rail", SHORT[network][0], colour, network, pieces, [])]
    return routes


def runs(values):
    i = 0
    while i < len(values):
        j = i
        while j < len(values) and values[j] == values[i]:
            j += 1
        yield i, j, values[i]
        i = j


def settle(keys, least=10):
    """A change that lasts a few steps is a crossing, not another corridor."""
    out, before = list(keys), None
    for i, j, key in list(runs(keys)):
        if j - i < least and before is not None:
            out[i:j] = [before] * (j - i)
        else:
            before = key
    return out


def ease(keys, steps=4):
    """Moves a line from one side to another over a hundred metres, not in one jump."""
    out = list(keys)
    for i, j, (side, refs) in list(runs(keys)):
        if i and keys[i - 1][0] != side:
            before = keys[i - 1][0]
            for k in range(min(steps, j - i - 1)):
                out[i + k] = (round(before + (side - before) * (k + 1) / (steps + 1), 2) + 0.0, ())
    return out


def family(mode):
    """What lies side by side. Trams keep to the street above; ferries to themselves."""
    return mode if mode in ("tram", "ferry") else "rail"


def side_of(colour, angle, near):
    """Where a colour stands in the row of those beside a point, in line widths to its right."""
    row = sorted(set(near) | {colour})
    place_in_row = row.index(colour) - (len(row) - 1) / 2
    # Sides are counted along the row's first line, so all of a corridor agree on them.
    lead = near.get(row[0], (0, angle))[1] if row[0] != colour else angle
    side = place_in_row if math.cos(lead - angle) >= 0 else -place_in_row
    return round(side * min(1, 6 / len(row)), 2) + 0.0


def lines_of(routes, place):
    natural = lambda s: [(0, int(x), "") if x.isdigit() else (1, 0, x) for x in re.findall(r"\d+|\D+", s)]
    services = collections.defaultdict(list)
    for r in routes:
        services[family(r.mode), r.colour, r.ref].append(r)
    beside, tracks = collections.defaultdict(Grid), collections.defaultdict(list)
    for (kind, colour, ref), own in sorted(services.items()):
        mode, network = own[0].mode, own[0].network
        for line in once([c for r in own for c in r.chains], mode):
            beside[kind].add(line, angles(line), (colour, ref))
            tracks[kind, colour].append((line, mode, network))
    kept, drawn = [], collections.defaultdict(Grid)
    for (kind, colour), own in sorted(tracks.items()):
        grid, tunnels = Grid(), Grid(TWIN)
        for line, mode, network in sorted(own, key=lambda t: -len(t[0])):
            for piece in unseen(line, grid, tunnels if mode in ("metro", "rail") else None):
                kept.append((kind, colour, mode, network, piece))
                drawn[kind].add(piece, angles(piece), colour)
    out = []
    for kind, colour, mode, network, line in kept:
        keys = []
        for p, a in zip(line, angles(line)):
            refs = sorted({ref for (c, ref) in beside[kind].beside(p, a) if c == colour and ref}, key=natural)
            side = 0.0
            if kind != "ferry":
                side = side_of(colour, a, drawn[kind].beside(p, a))
            keys.append((side, tuple(refs)))
        for i, j, (side, refs) in runs(ease(settle(keys))):
            piece = line[i:min(len(line), j + 1)]
            if len(piece) > 1:
                out.append({"c": colour, "m": mode, "s": side, "r": [r for r in refs if is_badge(r)],
                            "n": " · ".join([r for r in refs if not is_badge(r) and re.search(r"[^\W\d_]{3}", r)][:3]) if mode != "ferry" else "",
                            "p": encode([place.lon_lat(p) for p in simplify(piece, 4)])})
    return out


def plain_name(name):
    name = "".join(c for c in unicodedata.normalize("NFKD", name.lower()) if not unicodedata.combining(c))
    name = re.sub(r"\bstreet\b", "st", name)
    name = re.sub(r"\b(avenue|ave)\b", "av", name)
    return re.sub(r"[\W_]+", " ", name).strip()


def stations_of(routes, place):
    found = collections.defaultdict(list)
    for r in routes:
        for s in r.stops:
            near = found[(s.group, s.name) if s.group else plain_name(s.name)]
            for st in near:
                n = len(st["at"])
                if s.group or math.hypot(sum(p[0] for p in st["at"]) / n - s.at[0], sum(p[1] for p in st["at"]) / n - s.at[1]) < 260:
                    break
            else:
                st = {"at": [], "names": collections.Counter(), "calls": {}, "modes": set(), "networks": set()}
                near.append(st)
            st["at"].append(s.at)
            st["names"][s.name] += 1
            st["modes"].add(r.mode)
            if r.network:
                st["networks"].add(r.network)
            st["calls"][r.colour, r.ref] = r
    out = []
    for st in (s for near in found.values() for s in near):
        lon, lat = place.lon_lat((sum(p[0] for p in st["at"]) / len(st["at"]), sum(p[1] for p in st["at"]) / len(st["at"])))
        badges = []
        for (colour, ref), r in sorted(st["calls"].items(), key=lambda c: (ORDER.index(c[1].mode), c[0][0], len(c[0][1]), c[0][1])):
            badge = [ref, colour] if is_badge(ref) and r.network != "PATH" else list(SHORT[r.network]) if r.network in SHORT else ["", colour]
            if badge not in badges:
                badges.append(badge)
        texts = [b for b in badges if b[0]]
        worn = {b[1] for b in texts}
        mode = min(st["modes"], key=ORDER.index)
        out.append({"n": st["names"].most_common(1)[0][0], "a": round(lat, 5), "o": round(lon, 5), "m": mode,
                    "b": texts + [b for b in badges if not b[0] and b[1] not in worn], "w": sorted(st["networks"])})
    return sorted(out, key=lambda s: (s["a"], s["o"], s["n"]))


KINDS = {"elevator": 1, "ramp": 1}       # a way in without steps; anything else is 0


SAME_SPOT = 2             # metres between the MTA's point for a stair and OSM's: the same one, whatever OSM says of it
SAME_DOOR = 6             # and at most: the ones OSM calls exits too are up to 5.3 m off (December 2026)


def is_way_in(tags):
    """Marked as an entrance, or lettered as the signs over them are: exits have neither."""
    return tags.get("entrance") in ("yes", "main") or bool(tags.get("ref"))


def entrances_of(elements, official, place):
    """[latitude, longitude, 1 if step-free, its letter or number]. New York's own list first; OSM's
    where that has none (PATH, and stations of others). Ways out only are neither."""
    out, seen, exits = [], set(), []
    cell = lambda p: (int(p[0] // 60), int(p[1] // 60))
    for e in official:
        if not e.get("entrance_latitude"):
            continue
        p = place.xy(float(e["entrance_latitude"]), float(e["entrance_longitude"]))
        if e.get("entry_allowed") == "NO":
            exits.append(p)
            continue
        seen |= {(cell(p)[0] + i, cell(p)[1] + j) for i in (-1, 0, 1) for j in (-1, 0, 1)}
        out.append([round(float(e["entrance_latitude"]), 5), round(float(e["entrance_longitude"]), 5),
                    KINDS.get(e.get("entrance_type", "").split("/")[0].strip().lower(), 0), ""])
    # OSM often has the MTA's exit too, without saying it is one. That is the node nearest it, unless it is
    # a step away and marked as a way in: then it's another door, and OSM lacks the exit.
    ways_out = set()
    for q in exits:
        off, near = min(((math.dist(q, place.xy(e["lat"], e["lon"])), i) for i, e in enumerate(elements)), default=(math.inf, None))
        if off <= SAME_SPOT or (off <= SAME_DOOR and not is_way_in(elements[near].get("tags", {}))):
            ways_out.add(elements[near]["id"])
    for e in elements:
        tags, p = e.get("tags", {}), place.xy(e["lat"], e["lon"])
        if not place.has(p) or cell(p) in seen or tags.get("access") in ("no", "private") or tags.get("entrance") in ("emergency", "exit"):
            continue
        if e["id"] in ways_out:
            continue
        ref = (tags.get("ref") or "").split(";")[0].strip()
        out.append([round(e["lat"], 5), round(e["lon"], 5), int(tags.get("wheelchair") == "yes" or tags.get("highway") == "elevator"),
                    ref if len(ref) <= 4 else ""])
    return sorted(out)


def build(folder, city, taken=()):
    def read(name):
        with open(os.path.join(folder, name), "rb") as f:
            return f.read()
    place = Place(city["box"], taken)
    answer = json.loads(read(f"tr-{city['id']}.json"))
    if "remark" in answer:
        raise ValueError(f"{city['id']}: a partial answer: {answer['remark']}")
    is_new_york = city["id"] == "newyork"
    routes = osm_routes(answer["elements"], place, REPLACED if is_new_york else None)
    if is_new_york:
        routes = new_york(read, place) + routes
    routes = trunks(routes)
    ways_in = json.loads(read(f"en-{city['id']}.json"))
    official = json.loads(read("mta-entrances.json")) if is_new_york else []
    return {"lines": lines_of(routes, place), "stations": stations_of(routes, place),
            "entrances": entrances_of(ways_in["elements"], official, place)}, answer["osm3s"]["timestamp_osm_base"]


def pack(built):
    """ "KTA1", the index's length, the index, then each city as raw deflate."""
    blobs, index, at = [], [], 0
    for city, data in built:
        squeeze = zlib.compressobj(9, zlib.DEFLATED, -15)
        blob = squeeze.compress(json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode()) + squeeze.flush()
        index.append({"id": city["id"], "name": city["name"], "box": city["box"], "at": at, "size": len(blob)})
        blobs.append(blob)
        at += len(blob)
    head = json.dumps(index, ensure_ascii=False, separators=(",", ":")).encode()
    return b"KTA1" + struct.pack("<I", len(head)) + head + b"".join(blobs)


def job(args):
    folder, city, taken = args
    return build(folder, city, taken)


def main(folder, only):
    cities = json.load(open(os.path.join(HERE, "transit_cities.json"), encoding="utf-8"))
    jobs = [(folder, c, [b["box"] for b in cities[:i]]) for i, c in enumerate(cities) if not only or c["id"] in only]
    ready = [j for j in jobs if all(os.path.exists(os.path.join(folder, f"{p}-{j[1]['id']}.json")) for p in ("tr", "en"))]
    built, dates, total = [], [], collections.Counter()
    with concurrent.futures.ProcessPoolExecutor(max(1, (os.cpu_count() or 4) - 3)) as pool:
        for (_, city, _), (data, date) in zip(ready, pool.map(job, ready)):
            named = sum(l["c"] not in PLAIN.values() for l in data["lines"])
            print(f"{city['name']:24}{len(data['lines']):6} lines{100 * named // max(1, len(data['lines'])):4}% coloured"
                  f"{len(data['stations']):6} stations{len(data['entrances']):6} entrances")
            total.update(lines=len(data["lines"]), stations=len(data["stations"]), entrances=len(data["entrances"]))
            dates.append(date)
            if data["lines"]:
                built.append((city, data))
    print(len(built), "cities,", dict(total), "OpenStreetMap", min(dates), "to", max(dates))
    missing = [j[1]["id"] for j in jobs if j not in ready]
    if missing:
        print("Not downloaded:", ", ".join(missing), file=sys.stderr)
    if only:
        return
    if missing:
        raise SystemExit("Nothing written.")
    data = pack(built)
    with open(OUTPUT, "wb") as out:
        out.write(data)
    print(OUTPUT, len(data) // 1024, "KB")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    main(sys.argv[1], set(sys.argv[2:]))
