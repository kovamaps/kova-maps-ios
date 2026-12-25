#!/usr/bin/env python3
"""Gives the lines TransitAtlas.bin has no colour for the one that is known today, without building it
again from Overpass, whose full download takes hours.

  python3 Scripts/transit_recolour.py INPUTS --fetch     download what INPUTS is missing, then recolour
  python3 Scripts/transit_recolour.py INPUTS             recolour, and print the shares before and after
  python3 Scripts/transit_recolour.py INPUTS london      look at one city; writes nothing

Only lines in the plain colour of their mode change. Each is laid over OpenStreetMap's routes of that
mode (from Postpass, © OpenStreetMap contributors, ODbL 1.0) and takes the colour of the route beside
it, by the rules of transit_atlas.py: the route's own, its operator's, its company's. Track only
long-distance trains use is left out, as when the atlas is built. Running it twice changes next to
nothing more. Standard library only.
"""
import argparse
import collections
import concurrent.futures
import gzip
import json
import math
import os
import struct
import sys
import time
import urllib.parse
import urllib.request
import zlib

import transit_atlas as ta

POSTPASS = "https://postpass.geofabrik.de/api/interpreter"
TAGS = ("route", "ref", "ref:en", "network", "network:en", "operator", "operator:en", "name", "name:en", "colour", "color", "service", "usage", "state")
LONG = "long_distance|high_speed|night|international|regional|tourism|car"
NEAR_STATION = 150.0
GONE = "gone"
LEAST_SHARED = 600          # metres of track before a second company on it is worth drawing


def load(path):
    with open(path, "rb") as f:
        data = f.read()
    size = struct.unpack("<I", data[4:8])[0]
    at = 8 + size
    return [({k: e[k] for k in ("id", "name", "box")}, json.loads(zlib.decompress(data[at + e["at"]:at + e["at"] + e["size"]], -15)))
            for e in json.loads(data[8:at])]


def decode(path):
    """(latitude, longitude) of each point `transit_atlas.encode` wrote."""
    out, at, now = [], 0, [0, 0]
    while at < len(path):
        for axis in (0, 1):
            value = shift = 0
            while True:
                byte = ord(path[at]) - 63
                at += 1
                value |= (byte & 31) << shift
                shift += 5
                if byte < 32:
                    break
            now[axis] += ~(value >> 1) if value & 1 else value >> 1
        out.append((now[0] / 1e5, now[1] / 1e5))
    return out


def routes_of(features, place):
    """[(mode, colour or None or GONE, ref, network, chains)] of an answer from Postpass."""
    tagged, out = {}, []
    tags_of = lambda f: {k: v for k, v in f["properties"].items() if isinstance(v, str)}
    for t in map(tags_of, features):
        colour = ta.colour_of(t.get("colour") or t.get("color"))
        if colour and ta.ref_of(t):
            tagged.setdefault((t.get("route"), t.get("network"), ta.ref_of(t)), colour)
    for feature in features:
        t, shape = tags_of(feature), feature["geometry"] or {}
        mode = ta.MODES.get(t.get("route"))
        chains = {"LineString": lambda c: [c], "MultiLineString": lambda c: c}.get(shape.get("type"), lambda c: [])(shape.get("coordinates"))
        if not mode or not chains or t.get("state") in ("proposed", "construction", "abandoned", "disused"):
            continue
        network, ref = ta.network_of(t), ta.ref_of(t)
        own = ta.OFFICIAL.get(network, {})
        colour = own.get(ref) or own.get("*") or ta.colour_of(t.get("colour") or t.get("color")) \
            or tagged.get((t.get("route"), t.get("network"), ref)) or ta.known_colour(mode, t)
        if colour in ("FFFFFF", "FEFEFE", ta.PLAIN[mode]):
            colour = None
        if mode == "rail" and ta.is_intercity(t):
            colour = GONE
        elif "tourism" in (t.get("usage"), t.get("service")):
            colour = GONE
        out.append((mode, colour, ref, network, [[place.xy(p[1], p[0]) for p in c] for c in chains]))
    return out


def recolour(city, data, features):
    place = ta.Place(city["box"])
    routes = routes_of(features, place)
    beside, drawn = collections.defaultdict(ta.Grid), collections.defaultdict(ta.Grid)
    for number, (mode, _, _, _, chains) in enumerate(routes):
        for chain in map(ta.dense, chains):
            beside[mode].add(chain, ta.angles(chain), number)
    paths = [[place.xy(*p) for p in decode(line["p"])] for line in data["lines"]]
    for line, path in zip(data["lines"], paths):
        if line["c"] != ta.PLAIN[line["m"]]:
            path = ta.dense(path)
            drawn[ta.family(line["m"])].add(path, ta.angles(path), line["c"])

    def key(line, p, angle):
        """What this point's colour becomes: None to stay plain, GONE to go."""
        near = sorted((d, number) for number, (d, _) in beside[line["m"]].beside(p, angle).items())
        found = [(routes[number][1], number) for _, number in near]
        # The line's own refs say which of several routes beside it is meant.
        own = [f for f in found if routes[f[1]][2] and routes[f[1]][2] in line["r"]] or found
        coloured = [f for f in own if f[0] and f[0] != GONE]
        if coloured:
            most = collections.Counter(c for c, _ in coloured).most_common()
            return min((c for c, n in most if n == most[0][1]))
        return GONE if found and all(c == GONE for c, _ in found) else None

    lines = []
    for line, path in zip(data["lines"], paths):
        plain = ta.PLAIN[line["m"]]
        if line["c"] != plain or len(path) < 2:
            lines.append(line)
            continue
        path = ta.dense(path)
        turns = ta.angles(path)
        keys = ta.settle([key(line, p, a) for p, a in zip(path, turns)])
        if set(keys) == {None}:
            lines.append(line)
            continue
        kind = ta.family(line["m"])
        for i, j, colour in ta.runs(keys):
            piece = path[i:min(len(path), j + 1)]
            if colour == GONE or len(piece) < 2:
                continue
            if colour is None:
                colour = plain
            # Already drawn beside it, in the colour it now has.
            pieces = [piece] if colour == plain else ta.unseen(piece, drawn[kind_colour(drawn, kind, colour)])
            for p in pieces:
                lines.append({**line, "c": colour, "p": ta.encode([place.lon_lat(q) for q in ta.simplify(p, 4)])})
    return {**data, "lines": lines, "stations": [station(s, routes, beside, place) for s in data["stations"]]}


def chains_of(lines):
    """[(places in `lines`)] of pieces cut from one track: each starts where the one before it stopped."""
    out, end = [], None
    for i, line in enumerate(lines):
        path = decode(line["p"])
        if end == (line["c"], line["m"], path[0]):
            out[-1].append(i)
        else:
            out.append([i])
        end = line["c"], line["m"], path[-1]
    return out


def companies_of(features):
    """Who runs the routes in each colour, under every name they go by."""
    out = collections.defaultdict(set)
    for f in features:
        t = {k: v for k, v in f["properties"].items() if isinstance(v, str)}
        mode = ta.MODES.get(t.get("route"))
        colour = mode and (ta.colour_of(t.get("colour") or t.get("color")) or ta.known_colour(mode, t))
        if colour:
            out[colour] |= {name.strip() for key in ("operator", "operator:en") for name in (t.get(key) or "").split(";")} - {""}
    return out


def share(city, data, features):
    """Adds the companies missing where two share a track. Recolouring gives a line one colour, so
    there the other's stops short. A colour is added only beside a line in another, where OpenStreetMap
    has a route in it, and only if the city draws it already: a colour changed since the atlas was
    built is no second company, and neither is a company's house colour beside its own numbered or
    coloured lines (JR West's blue along its Kyoto Line). Everything beside what is added moves over to make room."""
    if city["id"] == "newyork":
        return data                  # from the operators' own feeds, and its trunk lines are one on purpose
    place = ta.Place(city["box"])
    routes = [r for r in routes_of(features, place) if r[0] != "ferry" and r[1] not in (None, GONE)]
    old, drawn, known = [], collections.defaultdict(ta.Grid), collections.defaultdict(ta.Grid)
    for places in chains_of(data["lines"]):
        path, about = [], []
        for i in places:
            line = data["lines"][i]
            piece = ta.dense([place.xy(*p) for p in decode(line["p"])])[1 if path else 0:]
            path += piece
            about += [(tuple(line["r"]), line["n"])] * len(piece)
        line = data["lines"][places[0]]
        kind = ta.family(line["m"])
        old.append((places, kind, line["c"], line["m"], path, about))
        if len(path) > 1:
            drawn[kind].add(path, ta.angles(path), (line["c"], tuple(sorted({r for refs, _ in about for r in refs}))))
    runs_in = companies_of(features)
    has = {(kind, colour) for _, kind, colour, _, _, _ in old}
    missing = collections.defaultdict(list)
    for mode, colour, ref, _, chains in routes:
        kind = ta.family(mode)
        if (kind, colour) in has and (kind != "tram" or ref):
            clipped = [c for chain in chains for c in place.clip(chain)]
            missing[kind, colour, mode].append((ref, clipped))
            for c in clipped:
                known[kind].add(c, ta.angles(c), (colour, ref))
    new = []
    for (kind, colour, mode), own in sorted(missing.items()):
        grid = ta.Grid()
        for cell, points in drawn[kind].cells.items():
            if mine := [q for q in points if q[3][0] == colour]:
                grid.cells[cell] = mine
        for line in sorted((c for _, chains in own for c in chains), key=len, reverse=True):
            for piece in ta.unseen(line, grid):
                about, others = [], []
                for p, a in zip(piece, ta.angles(piece)):
                    refs = tuple(sorted({r for c, r in known[kind].beside(p, a) if c == colour and r}))
                    near = [o for o in drawn[kind].beside(p, a) if o[0] != colour]
                    # The same number in another colour is the same line, recoloured by a mapper.
                    others.append(bool(near) and not any(set(refs) & set(o[1]) or (not refs and runs_in[colour] & runs_in[o[0]]) for o in near))
                    names = " · ".join([r for r in refs if not ta.is_badge(r)][:3])
                    about.append((tuple(r for r in refs if ta.is_badge(r)), names))
                for i, j, is_shared in ta.runs(ta.settle(others)):
                    part = piece[i:min(len(piece), j + 1)]
                    if is_shared and ta.length(part) >= LEAST_SHARED:
                        new.append((None, kind, colour, mode, part, about[i:i + len(part)]))
    if not new:
        return data
    room = collections.defaultdict(ta.Grid)
    for _, kind, _, _, path, _ in new:
        room[kind].add(path, ta.angles(path), 0)
    row_of = collections.defaultdict(ta.Grid)
    for _, kind, colour, _, path, _ in old + new:
        if len(path) > 1:
            row_of[kind].add(path, ta.angles(path), colour)
    lines = []
    for places, kind, colour, mode, path, about in old + new:
        turns = ta.angles(path) if len(path) > 1 else []
        if places and not any(room[kind].beside(p, a) for p, a in zip(path, turns)):
            lines += [data["lines"][i] for i in places]
            continue
        sides = [ta.side_of(colour, a, row_of[kind].beside(p, a)) for p, a in zip(path, turns)]
        for i, j, (side, on) in ta.runs(ta.ease(ta.settle(list(zip(sides, about))))):
            piece = path[i:min(len(path), j + 1)]
            if len(piece) > 1:
                refs, name = on or ((), "")
                lines.append({"c": colour, "m": mode, "s": side, "r": list(refs), "n": name,
                              "p": ta.encode([place.lon_lat(q) for q in ta.simplify(piece, 4)])})
    return {**data, "lines": lines}


def kind_colour(drawn, kind, colour):
    """The grid of one colour of a family, made from the family's when first asked for."""
    name = (kind, colour)
    if name not in drawn:
        own = ta.Grid()
        for cell, points in drawn[kind].cells.items():
            kept = [(x, y, a, 0) for x, y, a, owner in points if owner == colour]
            if kept:
                own.cells[cell] = kept
        drawn[name] = own
    return name


def station(s, routes, beside, place):
    """A station's plain badges in the colours of its operator's lines that pass it."""
    plain = set(ta.PLAIN.values())
    if not any(b[1] in plain for b in s["b"]):
        return s
    x, y = place.xy(s["a"], s["o"])
    size, passing = ta.BESIDE, set()
    reach = math.ceil(NEAR_STATION / size)
    for grid in beside.values():
        for i in range(int(x // size) - reach, int(x // size) + reach + 1):
            for j in range(int(y // size) - reach, int(y // size) + reach + 1):
                passing |= {o for px, py, _, o in grid.cells.get((i, j), ()) if math.hypot(px - x, py - y) <= NEAR_STATION}
    known = [(ref, colour, network) for _, colour, ref, network, _ in (routes[n] for n in sorted(passing)) if colour and colour != GONE]
    badges = []
    for ref, colour in s["b"]:
        if colour in plain:
            fits = sorted({c for r, c, network in known if network in s["w"] and (r == ref if ref else not ta.is_badge(r))})
            colours = fits[:1] if ref else fits
        else:
            colours = []
        badges += [b for b in ([ref, c] for c in colours or [colour]) if b not in badges]
    worn = {b[1] for b in badges if b[0]}
    return {**s, "b": [b for b in badges if b[0] or b[1] not in worn]}


def shares(cities):
    """Kilometres drawn and coloured, by mode."""
    drawn, coloured = collections.Counter(), collections.Counter()
    for _, data in cities:
        for line in data["lines"]:
            path = decode(line["p"])
            km = sum(math.hypot(a[0] - b[0], (a[1] - b[1]) * math.cos(math.radians(a[0]))) for a, b in zip(path, path[1:])) * 111.32
            drawn[line["m"]] += km
            coloured[line["m"]] += km * (line["c"] != ta.PLAIN[line["m"]])
    return "  ".join(f"{m} {100 * coloured[m] / drawn[m]:.1f}% of {drawn[m]:.0f} km" for m in ta.ORDER if drawn[m])


def query(box):
    s, w, n, e = box
    area = f"ST_MakeEnvelope({w},{s},{e},{n},4326)"
    tags = ", ".join(f"tags->>'{t}' AS \"{t}\"" for t in TAGS)
    return (f"SELECT osm_id, {tags}, ST_SnapToGrid(ST_ClipByBox2D(geom, {area}), 0.00001) AS geom FROM postpass_line "
            f"WHERE osm_type='R' AND geom && {area} AND (tags->>'route' IN ('subway','light_rail','tram','monorail','ferry') "
            f"OR (tags->>'route'='train' AND coalesce(tags->>'service','') !~ '{LONG}'))")


def fetch(folder, cities):
    """One city at a time: the server is shared. A run cut short carries on."""
    os.makedirs(folder, exist_ok=True)
    for city in cities:
        path = os.path.join(folder, f"co-{city['id']}.json.gz")
        for attempt in range(4):
            if os.path.exists(path):
                break
            body = urllib.parse.urlencode({"options[geojson]": "true", "data": query(city["box"])}).encode()
            try:
                request = urllib.request.Request(POSTPASS, data=body, headers={"User-Agent": "transit-import/1.0"})
                with urllib.request.urlopen(request, timeout=240) as reply:
                    data = reply.read()
                if not isinstance(json.loads(data).get("features"), list):
                    raise ValueError("not an answer")
                with gzip.open(path + ".part", "wb", 4) as out:
                    out.write(data)
                os.replace(path + ".part", path)
                time.sleep(1)
            except (OSError, ValueError) as error:
                print(f"  {city['id']}: {error}", file=sys.stderr, flush=True)
                time.sleep(10 * (attempt + 1))


def job(args):
    path, city, data = args
    with gzip.open(path, "rt", encoding="utf-8") as f:
        features = json.load(f)["features"]
    return city, share(city, recolour(city, data, features), features)


def main(folder, only, fetches):
    before = [c for c in load(ta.OUTPUT) if not only or c[0]["id"] in only]
    if fetches:
        fetch(folder, [c for c, _ in before])
    path = lambda c: os.path.join(folder, f"co-{c['id']}.json.gz")
    missing = [c["id"] for c, _ in before if not os.path.exists(path(c))]
    if missing:
        raise SystemExit("Not downloaded: " + ", ".join(missing))
    with concurrent.futures.ProcessPoolExecutor(max(1, (os.cpu_count() or 4) - 4)) as pool:
        after = list(pool.map(job, [(path(c), c, data) for c, data in before]))
    print("before", shares(before))
    print("after ", shares(after))
    if not only:
        with open(ta.OUTPUT, "wb") as out:
            out.write(ta.pack(after))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("inputs")
    parser.add_argument("cities", nargs="*")
    parser.add_argument("--fetch", action="store_true")
    options = parser.parse_intermixed_args()
    main(options.inputs, set(options.cities), options.fetch)
