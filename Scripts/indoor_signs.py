#!/usr/bin/env python3
"""Brings two small things from OpenStreetMap into the cells already in IndoorCells/, without
rebuilding them (a rebuild of the New York cells would drop what nyc_malls.py, nyc_airport_sync.py
and indoor_enrich.py added, and costs a long Overpass run):

1. **Floor signs.** `level:ref`, what the building's own signs call a floor, for elements a cell
   already holds and whose `level` hasn't changed since. The app shows it instead of the number
   (`IndoorFloorNames`).
2. **Outlines** of the buildings in `fetch_indoor_venues.VENUE_OUTLINES`, tagged so the app can draw
   their plan (Moynihan Train Hall, Brookfield Place).

    python3 Scripts/indoor_signs.py            # both, then run indoor_bundle_core.py
    python3 Scripts/indoor_signs.py --file=a.json   # from a saved Overpass answer, no network

Safe to run again: nothing changes when OpenStreetMap hasn't.
"""
import json, sys

import fetch_indoor_venues as f

# The cells outside the US are built with `level:ref` already (KEEP_TAGS).
US = (17.5, -160.5, 49.2, -64.5)


def query():
    box = ",".join(map(str, US))
    ways = "".join(f"{kind}({oid});" for kind, oid in f.VENUE_OUTLINES)
    return (f'[out:json][timeout:120];nwr["level:ref"]["level"]({box});out tags;({ways});out geom;')


def apply(cells, elements):
    """Changes `cells` ({(row, col): element list}) in place; the cells changed, and how many signs."""
    refs, outlines = {}, []
    for element in elements:
        key, tags = (element["type"], element["id"]), element.get("tags") or {}
        if "level:ref" in tags and "level" in tags:
            refs[key] = (tags["level"], tags["level:ref"])
        if key in f.VENUE_OUTLINES and element.get("geometry"):
            outlines.append(f.compact(element))
    changed, signs = set(), 0
    for cell, held in cells.items():
        for element in held:
            level, ref = refs.get((element["type"], element["id"]), (None, None))
            tags = element.get("tags") or {}
            if ref and tags.get("level") == level and tags.get("level:ref") != ref:
                tags["level:ref"] = ref
                changed.add(cell)
                signs += 1
        for outline in outlines:
            if not f.touches(outline, f.cell_box(*cell)):
                continue
            same = [i for i, e in enumerate(held) if (e["type"], e["id"]) == (outline["type"], outline["id"])]
            if [held[i] for i in same] != [outline]:
                for i in reversed(same):
                    del held[i]
                held.append(outline)
                changed.add(cell)
    return changed, signs


def main():
    saved = next((a.split("=", 1)[1] for a in sys.argv[1:] if a.startswith("--file=")), None)
    elements = json.load(open(saved))["elements"] if saved else f.overpass(query())["elements"]
    paths = {}
    for path in f.OUT.glob("indoor_*_*.json"):
        _, row, col = path.stem.split("_")
        paths[(int(row), int(col))] = path
    raw = {cell: json.loads(path.read_text()) for cell, path in paths.items()}
    changed, signs = apply({cell: data["elements"] for cell, data in raw.items()}, elements)
    for cell in changed:
        paths[cell].write_text(json.dumps(raw[cell], separators=(",", ":"), ensure_ascii=False))
    print(f"{signs} signs, {len(changed)} cells changed")


if __name__ == "__main__":
    main()
