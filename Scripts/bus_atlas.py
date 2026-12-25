#!/usr/bin/env python3
"""Builds Waypoint/Resources/BusAtlas.bin: the streets buses run on in the cities of
transit_cities.json, and which routes run on each, for the Transit map up close. Offline.

  python3 Scripts/bus_atlas.py INPUTS --fetch     download what INPUTS is missing, then build
  python3 Scripts/bus_atlas.py INPUTS             build, and print what each city got
  python3 Scripts/bus_atlas.py INPUTS paris       look at one city; writes nothing

Source: OpenStreetMap's bus and trolleybus route relations (© OpenStreetMap contributors, ODbL 1.0;
the file is offered under the same licence), read from Postpass, Geofabrik's public copy. Kova Web
builds its bus routes from the same place.

Forty routes down one avenue would be forty lines on top of each other. Here each street with a bus on
it is one line that knows which routes use it. Standard library only.
"""
import argparse
import collections
import concurrent.futures
import gzip
import json
import lzma
import os
import re
import struct
import sys
import time
import urllib.parse
import urllib.request

from transit_atlas import HERE, Place, simplify

OUTPUT = os.path.join(os.path.dirname(HERE), "Waypoint", "Resources", "BusAtlas.bin")
POSTPASS = "https://postpass.geofabrik.de/api/interpreter"
TAGS = ("ref", "network", "operator", "name", "service", "by_night", "bus", "state")
# Coaches that leave town, school runs, hotel shuttles and the night's own routes: not what passes a
# stop by day.
NOT_LOCAL = re.compile(r"flixbus|greyhound|megabus|national express|eurolines|blablacar|ouibus|peter pan|trailways|bolt ?bus|sightseeing"
                       r"|hop[- ]on|school|rail ?replacement|\bsev\b|schienenersatz", re.I)
NOT_LOCAL_SERVICE = {"long_distance", "night", "school", "tourism", "international", "high_speed", "charter"}
NOT_RUNNING = {"proposed", "construction", "abandoned", "disused"}


def is_local(tags):
    if tags.get("state") in NOT_RUNNING or tags.get("by_night") == "only" or tags.get("bus") == "school":
        return False
    return tags.get("service") not in NOT_LOCAL_SERVICE \
        and not NOT_LOCAL.search(" ".join(tags.get(k) or "" for k in ("network", "operator", "name")))


def first(value):
    return (value or "").split(";")[0].strip()


def streets_of(features, place):
    """(route numbers, [routes on it, points] for each street). Routes that share a street share its
    points in OpenStreetMap, so the streets fall out of the pieces between neighbouring points."""
    routes, numbers, pieces = [], {}, collections.defaultdict(set)
    for feature in features:
        tags, shape = feature["properties"], feature["geometry"]
        ref = first(tags.get("ref"))
        if not ref or not shape or not is_local(tags):
            continue
        lines = {"LineString": lambda c: [c], "MultiLineString": lambda c: c}.get(shape["type"], lambda c: [])(shape.get("coordinates"))
        if not lines:
            continue
        # Each direction and variant is a relation of its own; a rider knows one "M15".
        who = (ref, first(tags.get("network")) or first(tags.get("operator")))
        if who not in numbers:
            numbers[who] = len(routes)
            routes.append(ref)
        for line in lines:
            points = [(round(p[0] * 1e5), round(p[1] * 1e5)) for p in line]
            for a, b in zip(points, points[1:]):
                if a != b:
                    pieces[(a, b) if a < b else (b, a)].add(numbers[who])
    inside = lambda a, b: place.has(place.xy((a[1] + b[1]) / 2e5, (a[0] + b[0]) / 2e5))
    on = {piece: tuple(sorted(who)) for piece, who in pieces.items() if inside(*piece)}
    return routes, joined(on)


def joined(on):
    """Pieces joined again into streets, as far as the same routes run and the street doesn't fork."""
    ends = collections.defaultdict(list)
    for a, b in on:
        ends[a].append(b)
        ends[b].append(a)
    used, out = set(), []
    piece = lambda a, b: (a, b) if a < b else (b, a)

    def walk(at, who):
        path = []
        while True:
            ways = [p for p in ends[at] if on[piece(at, p)] == who]
            ahead = [p for p in ways if piece(at, p) not in used] if len(ways) <= 2 else []
            if not ahead:
                return path
            used.add(piece(at, ahead[0]))
            at = ahead[0]
            path.append(at)

    for (a, b), who in on.items():
        if (a, b) in used:
            continue
        used.add((a, b))
        out.append((who, walk(a, who)[::-1] + [a, b] + walk(b, who)))
    return out


def build(folder, city, taken=()):
    with gzip.open(os.path.join(folder, f"bus-{city['id']}.json.gz"), "rt", encoding="utf-8") as f:
        answer = json.load(f)
    place = Place(city["box"], taken)
    routes, streets = streets_of(answer["features"], place)
    lines = []
    for who, points in streets:
        path = simplify([place.xy(y / 1e5, x / 1e5) for x, y in points], 6)
        if len(path) == 2 and path[0] == path[1]:
            continue
        lines.append([list(who), [place.lon_lat(p) for p in path]])
    # Only the routes left in the box, in their order.
    kept = sorted({i for who, _ in lines for i in who})
    number = {old: new for new, old in enumerate(kept)}
    return {"routes": [routes[i] for i in kept], "lines": [[[number[i] for i in who], path] for who, path in lines]}, \
        answer["postpass_properties"]["timestamp"]


# MARK: The file. `BusCity` reads it.

GRID = 5e4                # steps to a degree: 2 m, so a point moves a metre at most; streets are drawn to within 6
FAR = 255                 # a step too long for a byte
# A city is unpacked on its own. Even the largest fits in 256 KiB, so don't ask
# the phone for preset 9's 64 MiB dictionary every time the map changes cities.
FILTERS = [{"id": lzma.FILTER_LZMA2, "preset": 9 | lzma.PRESET_EXTREME, "pb": 0, "dict_size": 256 * 1024}]
RECENT, BASES = 200, 16   # route sets remembered, and how many of them a new one is compared with


def varint(out, value):
    while value > 127:
        out.append(value & 127 | 128)
        value >>= 7
    out.append(value)


def signed(value):
    return value * 2 if value >= 0 else -value * 2 - 1


def squeeze(data):
    """One city as bytes. Streets are put end to end, so most start where the last one stopped and need
    no position, and mostly share its routes. Each kind of number is kept apart, which packs better."""
    streets, at = [], collections.defaultdict(list)
    for who, points in data["lines"]:
        path = []
        for lon, lat in points:
            point = (round(lat * GRID), round(lon * GRID))
            if not path or point != path[-1]:
                path.append(point)
        if len(path) > 1:
            for end in {path[0], path[-1]}:
                at[end].append(len(streets))
            streets.append((frozenset(who), path))
    counts, starts, lats, lons, far, sets, changes = streams = [bytearray() for _ in range(7)]
    recent, left = [], set(range(len(streets)))

    def put(index, pen, joins):
        left.remove(index)
        who, path = streets[index]
        if joins and path[0] != pen:
            path = path[::-1]
        varint(counts, (len(path) - 1) * 2 + (not joins))
        if not joins:
            varint(starts, signed(path[0][0] - pen[0]))
            varint(starts, signed(path[0][1] - pen[1]))
        for a, b in zip(path, path[1:]):
            for out, step in ((lats, signed(b[0] - a[0])), (lons, signed(b[1] - a[1]))):
                out.append(min(step, FAR))
                if step >= FAR:
                    varint(far, step)
        if who in recent:
            sets.append(recent.index(who))
            recent.remove(who)
        else:
            base = min(range(min(len(recent), BASES)), key=lambda i: len(who ^ recent[i]), default=BASES)
            if base == BASES or len(who ^ recent[base]) >= len(who):
                base, change = BASES, who
            else:
                change = who ^ recent[base]
            sets.append(RECENT + base)
            varint(changes, len(change))
            before = 0
            for route in sorted(change):
                varint(changes, route - before)
                before = route
        recent.insert(0, who)
        del recent[RECENT:]
        return path[-1]

    pen = (0, 0)
    for first_of in sorted(range(len(streets)), key=lambda i: (streets[i][1][0][0] // 200, streets[i][1][0][1])):
        if first_of not in left:
            continue
        pen = put(first_of, pen, False)
        while ahead := [i for i in at[pen] if i in left]:
            pen = put(min(ahead, key=lambda i: len(streets[i][0] ^ recent[0])), pen, True)
    streams.insert(0, json.dumps(data["routes"], ensure_ascii=False, separators=(",", ":")).encode())
    return struct.pack("<8I", *map(len, streams)) + b"".join(streams)


def pack(built):
    """ "KTB2", the index's length, the index, then each city as xz."""
    blobs, index, at = [], [], 0
    for city, data in built:
        blob = lzma.compress(squeeze(data), check=lzma.CHECK_CRC32, filters=FILTERS)
        index.append({"id": city["id"], "name": city["name"], "box": city["box"], "at": at, "size": len(blob)})
        blobs.append(blob)
        at += len(blob)
    head = json.dumps(index, ensure_ascii=False, separators=(",", ":")).encode()
    return b"KTB2" + struct.pack("<I", len(head)) + head + b"".join(blobs)


def query(box):
    s, w, n, e = box
    area = f"ST_MakeEnvelope({w},{s},{e},{n},4326)"
    tags = ", ".join(f"tags->>'{t}' AS {t}" for t in TAGS)
    return (f"SELECT osm_id, {tags}, ST_SnapToGrid(ST_ClipByBox2D(geom, {area}), 0.00001) AS geom FROM postpass_line "
            f"WHERE osm_type='R' AND tags->>'route' IN ('bus','trolleybus') AND geom && {area}")


def fetch(folder, cities):
    """One city at a time, politely: the server is shared. A run cut short carries on."""
    os.makedirs(folder, exist_ok=True)
    missed = []
    for city in cities:
        path = os.path.join(folder, f"bus-{city['id']}.json.gz")
        if os.path.exists(path):
            continue
        body = urllib.parse.urlencode({"options[geojson]": "true", "data": query(city["box"])}).encode()
        for attempt in range(4):
            try:
                request = urllib.request.Request(POSTPASS, data=body, headers={"User-Agent": "transit-import/1.0"})
                with urllib.request.urlopen(request, timeout=240) as reply:
                    data = reply.read()
                if not isinstance(json.loads(data).get("features"), list):
                    raise ValueError("not an answer")
                with gzip.open(path + ".part", "wb", 4) as out:
                    out.write(data)
                os.replace(path + ".part", path)
                print(city["id"], len(data) // 1024, "KB", flush=True)
                break
            except (OSError, ValueError) as error:
                print(f"  {city['id']}: {error}", file=sys.stderr, flush=True)
                time.sleep(10 * (attempt + 1))
        else:
            missed.append(city["id"])
        time.sleep(1)
    if missed:
        raise SystemExit("Missing: " + ", ".join(missed))


def job(args):
    return build(*args)


def main(folder, only, fetches):
    with open(os.path.join(HERE, "transit_cities.json"), encoding="utf-8") as f:
        cities = json.load(f)
    wanted = [(i, c) for i, c in enumerate(cities) if not only or c["id"] in only]
    if fetches:
        fetch(folder, [c for _, c in wanted])
    built, dates, streets = [], [], 0
    with concurrent.futures.ProcessPoolExecutor(max(1, (os.cpu_count() or 4) - 4)) as pool:
        jobs = [(folder, c, [b["box"] for b in cities[:i]]) for i, c in wanted]
        for (_, city), (data, date) in zip(wanted, pool.map(job, jobs)):
            print(f"{city['name']:24}{len(data['routes']):6} routes{len(data['lines']):7} streets")
            streets += len(data["lines"])
            dates.append(date)
            if data["lines"]:
                built.append((city, data))
    print(len(built), "cities,", streets, "streets, OpenStreetMap", min(dates), "to", max(dates))
    if only:
        return
    data = pack(built)
    with open(OUTPUT, "wb") as out:
        out.write(data)
    print(OUTPUT, len(data) // 1024, "KB")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("inputs")
    parser.add_argument("cities", nargs="*")
    parser.add_argument("--fetch", action="store_true")
    options = parser.parse_intermixed_args()
    main(options.inputs, set(options.cities), options.fetch)
