#!/usr/bin/env python3
"""Brings the JFK, LGA and EWR cells in step with one pinned OpenStreetMap snapshot.

    python3 Scripts/nyc_airport_sync.py fetch DIR            # save a snapshot of each airport
    python3 Scripts/nyc_airport_sync.py sync DIR             # merge it into IndoorCells/
    python3 Scripts/nyc_airport_sync.py sync DIR --dry-run   # say what would change
    python3 Scripts/nyc_airport_sync.py retired DIR          # ask OSM what became of what sync drops

`nyc_airports.py` only ever added. This also refreshes and retires, and brings in what the
general importer leaves out:

- **Places with no floor.** Most shops, eateries and restrooms in these terminals are mapped as
  points with no `level`. Those standing inside an open terminal's outline are kept, marked
  `within:terminal=<outline's name>`. No floor is guessed: the app lists them in the airport's
  directory with their terminal and no level, and never draws them on a floor.
- **Terminal bus stops** (`highway=bus_stop` named for a terminal, within `STOP_REACH` of one),
  with the routes OSM lists (`route_ref`), and the `network` of each AirTrain and rail station.
- **Retired elements.** What the snapshot no longer has is dropped, so a demolished terminal
  leaves with its gates (JFK Terminal 7, December 2026).

Derived tags (`level:inferred`, `level:pruned`, Overture names...) on elements still in OSM are
kept. Run `indoor_prune.py` and `indoor_bundle_core.py` after it. See docs/OPEN_MAP_DATA.md.
"""
import datetime, hashlib, json, pathlib, sys, time, urllib.parse, urllib.request
from collections import Counter

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv  # noqa: E402
import indoor_inventory as inv  # noqa: E402
import indoor_prune as prune  # noqa: E402
import nyc_airports as nyc  # noqa: E402

# Amenities worth finding in a terminal. Shops count whatever they sell, when named.
FOOD = {"restaurant", "cafe", "fast_food", "bar", "pub", "food_court", "ice_cream"}
UNNAMED_OK = {"toilets", "atm", "bureau_de_change"}  # the app names these by what they are
AMENITIES = FOOD | UNNAMED_OK | {"lounge", "pharmacy", "bank", "clinic", "place_of_worship"}
CLOSED_TO_PUBLIC = {"private", "no", "permit", "employees"}
MAX_AGE = datetime.timedelta(days=2)
STOP_REACH = 200.0  # metres from a terminal's wall to its bus stop
MARK = "within:terminal"
EXTRA_TAGS = ("tourism", "network", "route_ref")
# Written by our own scripts, never by OSM: kept when an element's tags are refreshed.
DERIVED = ("level:inferred", "level:pruned", "level:ways", "level:jet_bridge", "level:source",
           "name:source", "ref:overture", "overture:added")


def box_of(airport):
    """Everything the airport's cells reach, so an element missing here is missing from OSM."""
    boxes = [fv.cell_box(*rc) for rc in fv.cells_in(nyc.BOUNDS[airport])]
    return (min(b[0] for b in boxes), min(b[1] for b in boxes), max(b[2] for b in boxes), max(b[3] for b in boxes))


def snapshot_query(airport):
    b = "{:.6f},{:.6f},{:.6f},{:.6f}".format(*box_of(airport))
    extra = (f"way[aeroway=jet_bridge]({b});nwr[shop]({b});nwr[amenity]({b});nwr[tourism=information]({b});"
             f"node[highway=bus_stop]({b});")
    return fv.query(box_of(airport), timeout=170).replace(");out body geom;", extra + ");out body geom;")


def is_fresh(timestamp, now=None):
    """Whether a server's data is current. A public mirror answered with July's map in December:
    synced, it would have brought back what OSM has since removed."""
    base = datetime.datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    return (now or datetime.datetime.now(datetime.timezone.utc)) - base < MAX_AGE


def fetch(directory):
    directory.mkdir(parents=True, exist_ok=True)
    for airport in nyc.BOUNDS:
        if (directory / f"{airport}.json").exists():
            continue
        for attempt, endpoint in enumerate(fv.ENDPOINTS * 5):
            time.sleep(min(30, 2 * attempt))
            body = ("data=" + urllib.parse.quote(snapshot_query(airport), safe="")).encode()
            try:
                request = urllib.request.Request(endpoint, data=body, headers={"User-Agent": fv.USER_AGENT})
                raw = urllib.request.urlopen(request, timeout=200).read()
                data = json.loads(raw)
                if not data.get("elements") or "remark" in data:
                    raise ValueError(data.get("remark", "no elements"))
                if not is_fresh(data["osm3s"]["timestamp_osm_base"]):
                    raise ValueError("a stale mirror, " + data["osm3s"]["timestamp_osm_base"])
            except Exception as error:
                print(f"  {airport}: {endpoint.split('/')[2]} failed: {error}", file=sys.stderr)
                continue
            (directory / f"{airport}.json").write_bytes(raw)
            print(airport, data["osm3s"]["timestamp_osm_base"], len(data["elements"]), "elements",
                  "sha256", hashlib.sha256(raw).hexdigest())
            break
        else:
            raise SystemExit(f"no server answered for {airport}")


def is_open(tags):
    """A terminal in use. OSM keeps Newark's old Terminal A as "Former Terminal A"."""
    return (tags.get("aeroway") == "terminal" and "indoor" not in tags
            and tags.get("building") not in ("disused", "construction", "demolished")
            and tags.get("access") not in CLOSED_TO_PUBLIC
            and not (tags.get("name") or "").lower().startswith("former "))


def has_gap(element):
    """Whether Overpass left a point of its outline out (null), so its shape isn't known."""
    lines = [element.get("geometry")] + [m.get("geometry") for m in element.get("members") or []]
    return any(None in line for line in lines if line)


def terminals(elements):
    """[(name, ring)] of the named, open terminals, smallest first (a concourse in its terminal)."""
    rings = [(fv.NAME_FIXES.get((e["type"], e["id"]), e["tags"]["name"]), ring)
             for e in elements if e["type"] != "node" and not has_gap(e) and is_open(e.get("tags") or {}) and e["tags"].get("name")
             for ring in prune.outline_rings(e)]
    return sorted(rings, key=lambda r: prune.ring_area(r[1]))


def terminal_place(element, outlines):
    """The element as a place in a terminal with no floor, or None."""
    tags = element.get("tags") or {}
    if inv.floors(tags) or tags.get("access") in CLOSED_TO_PUBLIC or fv.landside(tags) or fv.airport_service(tags):
        return None
    if element["type"] != "node" and "indoor" in tags:
        return None  # a room: the importer keeps its walls already
    named = bool((tags.get("name") or "").strip())
    amenity = tags.get("amenity")
    if not ((named and "shop" in tags and tags["shop"] not in ("mall", "vacant"))
            or (amenity in AMENITIES and (named or amenity in UNNAMED_OK))
            or (named and tags.get("tourism") == "information" and "shop" not in tags and not amenity)):
        return None
    point = inv.centre(element)
    if point is None:
        return None
    home = next((name for name, ring in outlines if prune.in_ring(point, ring)), None)
    if home is None:
        return None
    kept = {k: v for k, v in tags.items() if k in fv.KEEP_TAGS and k not in ("building", "level", "building:levels")}
    if not amenity and "shop" not in tags:
        kept["tourism"] = "information"
    kept[MARK] = home
    members = None
    if element["type"] == "relation":
        whole = fv.compact({**element, "tags": {**tags, "indoor": "room"}})
        if whole is None:  # no usable outline among its members
            return None
        members = whole["members"]
    # A point, whatever it was drawn as: with no floor there is no plan to draw its walls on.
    return {"type": element["type"], "id": element["id"], "tags": kept,
            **({"lat": round(point[0], 6), "lon": round(point[1], 6)} if element["type"] == "node"
               else {"geometry": fv.rounded(element["geometry"])} if element["type"] == "way"
               else {"members": members})}


def terminal_stop(element, outlines):
    """A bus stop named for a terminal and standing by one, or None."""
    tags = element.get("tags") or {}
    if element["type"] != "node" or tags.get("highway") != "bus_stop" or "terminal" not in (tags.get("name") or "").lower():
        return None
    if tags.get("access") in CLOSED_TO_PUBLIC:
        return None
    point = inv.centre(element)
    if not any(prune.in_ring(point, ring) or prune.ring_metres(point, ring) < STOP_REACH for _, ring in outlines):
        return None
    kept = {k: tags[k] for k in ("name", "highway", "public_transport", "operator", "network", "route_ref") if k in tags}
    return {"type": "node", "id": element["id"], "tags": kept, "lat": round(point[0], 6), "lon": round(point[1], 6)}


def compact(element, outlines):
    """What the cells carry for a snapshot element: the importer's own pick, else ours, else None."""
    tags = element.get("tags") or {}
    if tags.get("access") == "employees" or has_gap(element):  # one broken member is half an outline
        return None
    base = fv.compact(element)
    if base:
        if (tags.get("railway") == "station" or tags.get("public_transport") == "station") and "network" in tags:
            base["tags"]["network"] = tags["network"]
        return base
    return terminal_place(element, outlines) or terminal_stop(element, outlines)


def key(element):
    return element["type"], element["id"]


def shape(element):
    """Where the element is, without its tags."""
    return {k: v for k, v in element.items() if k in ("lat", "lon", "geometry", "members")}


def reaches(element, box):
    """Whether the element's own line, or the area it encloses, is in the cell, as Overpass picks
    them. Its bounding box can reach cells an L-shaped terminal doesn't."""
    if element["type"] == "node":
        return fv.touches(element, box)
    south, west, north, east = box
    lines = [element["geometry"]] if "geometry" in element else [m["geometry"] for m in element["members"] if m.get("geometry")]
    for line in lines:
        for a, b in zip(line, line[1:]):
            start, end = 0.0, 1.0  # the part of a-b inside the box (Liang-Barsky)
            for at, step, low, high in ((a["lat"], b["lat"] - a["lat"], south, north), (a["lon"], b["lon"] - a["lon"], west, east)):
                if step == 0:
                    if not low <= at <= high:
                        start, end = 1.0, 0.0
                    continue
                near, far = sorted(((low - at) / step, (high - at) / step))
                start, end = max(start, near), min(end, far)
            if start <= end:
                return True
    centre = ((south + north) / 2, (west + east) / 2)
    # Wholly inside it, and not in a courtyard.
    holes = [[(p["lat"], p["lon"]) for p in m["geometry"]] for m in element.get("members", []) if m.get("role") == "inner" and m.get("geometry")]
    return (any(prune.in_ring(centre, ring) for ring in prune.outline_rings(element))
            and not any(prune.in_ring(centre, hole) for hole in holes))


def checked(data):
    """A saved snapshot's elements, or an error: a partial reply would retire what it left out."""
    if "remark" in data or not data.get("osm3s", {}).get("timestamp_osm_base") or not data.get("elements"):
        raise SystemExit(f"not a complete Overpass reply: {data.get('remark', 'no timestamp or no elements')}")
    return data["elements"]


def check_retired(airport, retired, total):
    """A terminal closing is one thing (JFK's took 5%); a third of an airport gone is a bad snapshot."""
    if retired * 3 > total:
        raise SystemExit(f"{airport}: the snapshot lacks {retired} of {total} elements; not applied")


def refreshed(old, new):
    """`old` with the snapshot's geometry and tags, keeping what our scripts worked out."""
    tags = dict(new["tags"])
    for name in DERIVED:
        if name in old["tags"]:
            tags[name] = old["tags"][name]
    # Floors our scripts set (inferred, pruned) or OSM withheld stand while OSM's own don't differ.
    if any(k in old["tags"] for k in ("level:inferred", "level:pruned")):
        for name in ("level", "repeat_on"):
            tags.pop(name, None)
            if name in old["tags"]:
                tags[name] = old["tags"][name]
        if "level:inferred" in old["tags"] and new["tags"].get("level"):
            tags["level"] = new["tags"]["level"]  # reported now: no longer inferred
            tags.pop("level:inferred")
    if "name:source" in old["tags"]:
        if "name" in new["tags"]:
            for name in ("name:source", "ref:overture"):
                tags.pop(name, None)
        else:
            tags["name"] = old["tags"]["name"]
        for name in ("shop", "amenity"):
            if old["tags"].get("overture:added") == name and name not in tags:
                tags[name] = old["tags"][name]
    # Which way an escalator runs: nothing reads it, and adding it would rewrite every one of them.
    if "conveying" not in old["tags"]:
        tags.pop("conveying", None)
    # Tags the PBF overlay kept that `fv.compact` doesn't.
    for name in ("source", "location", "description"):
        if name in old["tags"] and name not in tags:
            tags[name] = old["tags"][name]
    return {**new, "tags": tags}


def sync(cells, snapshot, box, airport_box=None):
    """Applies one airport's snapshot to `cells` ({(row, col): cell JSON}) in place; what changed.

    Elements centred outside `box` (reaching in from a neighbour) are left alone, so a venue next
    door is never touched. `airport_box` limits what is added to the airport itself.
    """
    counts = Counter()
    # A terminal sent without its shape still has the one in the cells, and its places with it.
    held = {key(e): e for data in cells.values() for e in data["elements"]}
    outlines = terminals([held.get(key(e), e) if has_gap(e) else e for e in snapshot])
    fresh = {key(c): c for c in (compact(e, outlines) for e in snapshot) if c}
    # Still in OSM but sent without its shape: the cells keep the copy they have.
    broken = {key(e) for e in snapshot if has_gap(e)} - fresh.keys()
    south, west, north, east = box

    def ours(element):
        point = inv.centre(element)
        return point is not None and south <= point[0] <= north and west <= point[1] <= east

    known, moved = {}, {}
    for rc, data in cells.items():
        kept = []
        for element in data["elements"]:
            known[key(element)] = True
            if not ours(element) or key(element) in broken:
                kept.append(element)
            elif key(element) not in fresh:
                counts["retired", key(element)] += 1
            else:
                new = refreshed(element, fresh[key(element)])
                if new != element:
                    counts["refreshed", key(element)] += 1
                if shape(new) != shape(element):
                    moved[key(element)] = new
                    continue  # put back below, in the cells it reaches now
                kept.append(new)
        data["elements"] = kept
    for element in moved.values():
        for rc, data in cells.items():
            if reaches(element, fv.cell_box(*rc)):
                data["elements"] = [e for e in data["elements"] if key(e) != key(element)] + [element]
    s, w, n, e = airport_box or box
    for k, element in fresh.items():
        point = inv.centre(element)
        if k in known or point is None or not (s <= point[0] <= n and w <= point[1] <= e):
            continue
        for rc, data in cells.items():
            if fv.touches(element, fv.cell_box(*rc)):
                data["elements"].append(element)
                counts["added", k] += 1
    # As fetch_indoor_venues writes them; a cell sync didn't change keeps its order.
    if counts:
        for data in cells.values():
            data["elements"].sort(key=lambda c: ({"relation": 0, "way": 1, "node": 2}[c["type"]], c["id"]))
    return counts


def load_cells(airport):
    s, w, n, e = box_of(airport)
    files = {}
    for rc in fv.cells_in((s, w, n, e)):
        path = fv.OUT / f"indoor_{rc[0]}_{rc[1]}.json"
        if path.exists():
            files[rc] = path
    return files, {rc: json.loads(path.read_bytes()) for rc, path in files.items()}


def main():
    command, directory = sys.argv[1], pathlib.Path(sys.argv[2])
    if command == "fetch":
        return fetch(directory)
    for airport, bounds in nyc.BOUNDS.items():
        files, cells = load_cells(airport)
        before = {rc: json.dumps(data) for rc, data in cells.items()}
        old = {key(e): e for data in cells.values() for e in data["elements"]}
        snapshot = checked(json.loads((directory / f"{airport}.json").read_bytes()))
        counts = sync(cells, snapshot, box_of(airport), bounds)
        check_retired(airport, sum(action == "retired" for action, _ in counts), len(old))
        now = {key(e): e for data in cells.values() for e in data["elements"]}
        print(f"== {airport}", dict(Counter(action for action, _ in counts)))
        if command == "retired":
            report_retired([k for action, k in counts if action == "retired"], old)
            continue
        print("   added:", dict(Counter("place, no floor" if MARK in now[k]["tags"] else inv.classify(now[k]) or "bus stop"
                                         for action, k in counts if action == "added")))
        if "--dry-run" in sys.argv:
            for action, k in counts:
                if action == "refreshed":
                    a, b = old[k]["tags"], now[k]["tags"]
                    print("  ", k, {t: (a.get(t), b.get(t)) for t in {*a, *b} if a.get(t) != b.get(t)} or "geometry")
            continue
        for rc, data in cells.items():
            if json.dumps(data) != before[rc]:
                files[rc].write_text(json.dumps(data, separators=(",", ":"), ensure_ascii=False))


def report_retired(keys, old):
    """Each dropped element's own OSM state: deleted, or still there without the tags we use."""
    for kind in ("node", "way", "relation"):
        ids = sorted(i for t, i in keys if t == kind)
        if not ids:
            continue
        url = f"https://api.openstreetmap.org/api/0.6/{kind}s.json?{kind}s=" + ",".join(map(str, ids))
        request = urllib.request.Request(url, headers={"User-Agent": fv.USER_AGENT})
        for e in json.load(urllib.request.urlopen(request, timeout=60))["elements"]:
            state = "deleted" if e.get("visible") is False else "retagged"
            print("  ", state, e["timestamp"][:10], kind, e["id"], old[kind, e["id"]]["tags"], "->", e.get("tags"))


if __name__ == "__main__":
    main()
