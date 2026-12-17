"""Offline NYC mall import. See docs/NYC_MALLS.md for the pinned BBBike extract."""
import json
import sys

import fetch_indoor_venues as fv
import indoor_inventory as inv

MALLS = ("City Point", "Queens Place", "Staten Island Mall")
AUDIT = ("Columbus Circle", "Oculus", "Hudson Yards", "Brookfield Place", "Atlantic Terminal")
SI_CENTER = (6763, -12361)
FULL = {rc for name in MALLS for rc in fv.cells_in(fv.MALLS[name])} - {SI_CENTER}
OVERLAY = {fv.cell(*fv.VENUES[name]) for name in AUDIT} | {SI_CENTER}


def candidates(path):
    import osmium
    # Resolve relation members even when the individual ways have no indoor tags.
    relations = []
    refs = set()
    for obj in osmium.FileProcessor(path, osmium.osm.RELATION):
        tags = dict(obj.tags)
        if fv.wanted("relation", tags):
            members = [(m.ref, m.role) for m in obj.members if m.type == "w"]
            relations.append((obj.id, tags, members))
            refs.update(ref for ref, _ in members)
    ways = {}
    for obj in osmium.FileProcessor(path).with_locations():
        if obj.is_relation() or (not obj.tags and (obj.is_node() or obj.id not in refs)):
            continue
        kind = "node" if obj.is_node() else "way"
        tags = dict(obj.tags)
        if not fv.wanted(kind, tags) and (kind != "way" or obj.id not in refs):
            continue
        if obj.is_node():
            yield dict(type=kind, id=obj.id, tags=tags, lat=obj.location.lat, lon=obj.location.lon)
        elif obj.nodes and all(n.location.valid() for n in obj.nodes):
            geometry = [dict(lat=n.lat, lon=n.lon) for n in obj.nodes]
            if obj.id in refs:
                ways[obj.id] = geometry
            yield dict(type=kind, id=obj.id, tags=tags, geometry=geometry)
    for ident, tags, members in relations:
        if members and all(ref in ways for ref, _ in members):
            yield dict(type="relation", id=ident, tags=tags, members=[
                dict(type="way", role=role, geometry=ways[ref]) for ref, role in members])


def key(el):
    return el["type"], el["id"]


def merge(cells, elements):
    rows = {rc: {key(e): e for e in cell["elements"]} for rc, cell in cells.items()}
    boxes = {rc: fv.cell_box(*rc) for rc in rows}
    # Existing cells may contain enriched names or deliberately pruned levels.
    canonical = {k: e for rc in OVERLAY for k, e in rows.get(rc, {}).items()}
    si_mall = inv.venue_areas()["Staten Island Mall"][1]
    for raw in elements:
        el = fv.compact(raw)
        if not el:
            continue
        tags = el["tags"]
        for rc, box in boxes.items():
            if not fv.touches(el, box):
                continue
            old = rows[rc].get(key(el))
            if old:
                if tags.get("highway") == "steps" and "conveying" in tags:
                    old["tags"]["conveying"] = tags["conveying"]
                continue
            if rc in OVERLAY:
                if not (tags.get("craft") == "electronics_repair" or tags.get("highway") == "elevator"):
                    continue
                if not inv.floors(tags):
                    continue
                if rc == SI_CENTER:
                    if not si_mall(*inv.centre(el)):
                        continue
                elif not any(inv.metres(inv.centre(el), fv.VENUES[name]) <= inv.POINT_RADIUS[name]
                             for name in AUDIT):
                    continue
            rows[rc][key(el)] = canonical.get(key(el), el)
    for rc, by_id in rows.items():
        cells[rc]["elements"] = list(by_id.values())


def main(path):
    files = {rc: fv.OUT / f"indoor_{rc[0]}_{rc[1]}.json" for rc in FULL | OVERLAY}
    cells = {rc: json.loads(p.read_bytes()) if p.exists() else
             dict(version=0.6, generator="Scripts/nyc_malls.py", landside=True, elements=[])
             for rc, p in files.items()}
    merge(cells, candidates(path))
    for rc, p in files.items():
        data = cells[rc]
        if not p.exists() or data != json.loads(p.read_bytes()):
            print(rc, len(data["elements"]))
            p.write_text(json.dumps(data, separators=(",", ":"), ensure_ascii=False))


if __name__ == "__main__":
    main(sys.argv[1])
