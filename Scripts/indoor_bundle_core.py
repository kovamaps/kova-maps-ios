#!/usr/bin/env python3
"""Picks the indoor cells that ship inside the app; the rest are served from Cloudflare R2.

    python3 Scripts/indoor_bundle_core.py           # rebuild Waypoint/Resources from IndoorCells/

`IndoorCells/` holds every cell `fetch_indoor_venues.py` builds (the source of truth, published by
`supabase/imports/publish_indoor.py` to https://tiles.kovamaps.com/indoor/v1/ and bundled into the
test target). The app bundles only the core: the New York metro (JFK, LGA, EWR, the Manhattan
stations and malls, Roosevelt Field, Staten Island) and Orlando's MCO, so they open offline on
first launch. Cells with no elements ("we asked, nothing here") are not copied as files: their
names go in `IndoorEmptyCells.json`, a sorted list of "row_column" ("row_column/i" when only the
indoor query was asked), so the app never asks
Overpass for them again.
"""
import json, pathlib, re, shutil

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "IndoorCells"
OUT = ROOT / "Waypoint/Resources/IndoorVenues"
EMPTY = ROOT / "Waypoint/Resources/IndoorEmptyCells.json"
CELL = 0.006
# south, west, north, east
CORE = {
    "New York metro": (40.50, -74.25, 40.90, -73.55),
    "MCO": (28.40, -81.33, 28.45, -81.29),
}

def cell_of(name):
    m = re.fullmatch(r"indoor_(-?\d+)_(-?\d+)\.json", name)
    return (int(m.group(1)), int(m.group(2))) if m else None

def in_core(row, col):
    lat, lon = row * CELL, col * CELL
    return any(s <= lat <= n and w <= lon <= e for s, w, n, e in CORE.values())

def is_empty(path):
    data = json.loads(path.read_text())
    return not data.get("elements") and data.get("remark") is None, data.get("landside") is True

def plan(src=SRC):
    """(core files, empty cell keys) from the full set."""
    core, empty = [], []
    for path in sorted(src.glob("indoor_*.json")):
        rc = cell_of(path.name)
        if rc is None: continue
        blank, landside = is_empty(path)
        if blank and landside: empty.append(f"{rc[0]}_{rc[1]}")
        # Empty from the indoor-only query outside the core: indexed too ("/i"), so the app doesn't
        # ask R2 for it each time; in the core it ships as a file as before.
        elif blank and not in_core(*rc): empty.append(f"{rc[0]}_{rc[1]}/i")
        elif in_core(*rc): core.append(path)
    return core, sorted(empty)

def main():
    core, empty = plan()
    if OUT.exists(): shutil.rmtree(OUT)
    OUT.mkdir(parents=True)
    for path in core: shutil.copy2(path, OUT / path.name)
    EMPTY.write_text(json.dumps(empty, separators=(",", ":")) + "\n")
    size = sum(p.stat().st_size for p in core)
    print(f"bundled {len(core)} cells ({size / 1e6:.1f} MB), {len(empty)} empty cells indexed")

if __name__ == "__main__":
    main()
