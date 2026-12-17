"""Merge the audited NYC airport subset from BBBike NewYork.osm.pbf (osmium 4.4).
Run with a local extract as the only argument. See docs/OPEN_MAP_DATA.md.
"""
import json
import sys
from collections import Counter

import fetch_indoor_venues as fv
import indoor_inventory as inv

# Include the ends of JFK T4, LGA C and Newark A, already inside the cells' margins.
BOUNDS = {"JFK": (40.635, -73.797, 40.652, -73.771),
          "LGA": (40.767, -73.889, 40.779, -73.857),
          "EWR": (40.680, -74.190, 40.700, -74.172)}


def candidates(path):
    import osmium
    stream = osmium.FileProcessor(path).with_locations().with_filter(
        osmium.filter.KeyFilter("aeroway", "indoor", "room", "amenity"))
    for obj in stream:
        # Existing multipolygons stay intact. Only merge complete nodes and ways.
        if obj.is_relation():
            continue
        tags = dict(obj.tags)
        if tags.get("aeroway") not in ("gate", "jet_bridge", "terminal") and not fv.airport_service(tags):
            continue
        if obj.is_node():
            yield dict(type="node", id=obj.id, tags=tags, lat=obj.location.lat, lon=obj.location.lon)
        elif all(n.location.valid() for n in obj.nodes):
            yield dict(type="way", id=obj.id, tags=tags, nodes=[n.ref for n in obj.nodes],
                       geometry=[dict(lat=n.lat, lon=n.lon) for n in obj.nodes])


def merge(cells, elements):
    counts = {name: Counter() for name in BOUNDS}
    existing = {(el["type"], el["id"]) for cell in cells.values() for el in cell["elements"]}
    for raw in elements:
        el = fv.compact(raw)
        if not el:
            continue
        tags = el["tags"]
        kind = fv.airport_service(tags) or tags["aeroway"]
        if kind == "terminal" and not inv.closed(el):
            continue
        point = inv.centre(el)
        if point is None:  # a way or node with no usable coordinates
            continue
        lat, lon = point
        for name, (s, w, n, e) in BOUNDS.items():
            if not (s <= lat <= n and w <= lon <= e):
                continue
            found = (el["type"], el["id"]) in existing
            counts[name][("existing" if found else "new", kind)] += 1
            if found and not fv.airport_service(tags):
                continue
            for rc in fv.cells_in(BOUNDS[name]):
                if not fv.touches(el, fv.cell_box(*rc)):
                    continue
                rows = cells[rc]["elements"]
                old = next((x for x in rows if (x["type"], x["id"]) == (el["type"], el["id"])), None)
                if old:
                    old["tags"].update(tags)
                else:
                    rows.append(el)
    return counts


def main(path):
    files = {rc: fv.OUT / f"indoor_{rc[0]}_{rc[1]}.json"
             for box in BOUNDS.values() for rc in fv.cells_in(box)}
    cells = {rc: json.loads(p.read_bytes()) for rc, p in files.items()}
    for name, counts in merge(cells, candidates(path)).items():
        print(name, counts)
    for rc, data in cells.items():
        p = files[rc]
        if data != json.loads(p.read_bytes()):
            p.write_text(json.dumps(data, separators=(",", ":"), ensure_ascii=False))


if __name__ == "__main__":
    main(sys.argv[1])
