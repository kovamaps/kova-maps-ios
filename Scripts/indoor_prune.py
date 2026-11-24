#!/usr/bin/env python3
"""Takes floors with no named place off the bundled indoor cells, so they get no floor button.

    python3 Scripts/indoor_prune.py            # every bundled venue
    python3 Scripts/indoor_prune.py --dry-run  # say what would go, change nothing

The rule: a floor gets a button only when at least one named place is on it. The app lists a
floor when anything but stairs, lifts and outlines is on it (`IndoorViewModel.floorValues`), so
a floor holding only unnamed rooms, corridors or walls, or reached only by stairs, lifts and
escalators, shows a button for an empty plan. Such floors are taken out of the data:

- A **named place** (`named_place`) is a gate (named or not: the app labels it by its `ref`), a
  restroom (the app calls an unnamed one "Restroom"), or any shop, amenity, room, area or
  corridor with a `name` or `ref`, spanning at most `MAX_FLOORS` floors (a shaft's floors are no
  floor of the plan). A room or area named only for a stair, lift or escalator ("Escalator" at
  ABQ) is a stair, not a place. A station, bus station, taxi or rental desk with a floor is an
  amenity on that floor when it stands inside a terminal, station or mall outline, as in the app
  (`IndoorMapParsing.isIndoorLandside`); outside every outline it is a ground place, with no floor.
- A venue keeps every floor a named place inside it stands on (`kept_floors`), per the
  inventory's venue areas. An element inside two venues' areas keeps the floors either keeps.
- Every other element that lists floors (rooms, corridors, areas, walls, amenities) loses the
  floors its venues don't keep: `level` and `repeat_on` are rewritten to the kept ones and the
  removed ones are recorded in `level:pruned`. An element left on no floor is dropped from every
  cell it sits in. Stairs, lifts and shafts (more than `MAX_FLOORS` floors) list no floor while
  anything else does, so they're left whole, except in a venue that keeps no floor at all
  (CVG, OAK, SAT): there they'd list theirs, and go. Gates, outlines, ground places and named
  places are never changed; an unnamed station inside an outline loses its floor but stays.

`fetch_indoor_venues.py` runs this after `indoor_enrich.py` (whose Overture names can make a floor
named), over every venue, since a rebuilt cell can hold more than one venue's elements. Pruning is
idempotent: run again, it changes nothing. `indoor_inventory.py --check` fails on a listed floor
with no named place.
"""
import collections, json, re, sys
import pathlib

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv  # noqa: E402
import indoor_inventory as inv  # noqa: E402

MAX_FLOORS = 4  # IndoorViewModel.maxFloorsSpanned
# Never touched: gates keep every floor they're on, outlines' and street-level places' floors
# aren't plan floors.
UNTOUCHED = {None, "footprint", "landside", "gate"}
# A room or area named for nothing but a way up or down: "Escalator", "Emergency Stairs West".
_SIDE = r"(emergency|east|west|north|south|main|central|[a-z]|\d+)"
CONVEYANCE = re.compile(rf"^\s*({_SIDE}\s+)*(escalators?|elevators?|lifts?|stairs?|stairways?|stairwells?|steps)"
                        rf"(\s+{_SIDE})*\s*$", re.I)


def label(tags):
    return (tags.get("name") or "").strip() or (tags.get("ref") or "").strip()


def indoor_landside(tags):
    """IndoorMapParsing.isIndoorLandside: a station, bus station, taxi or rental desk or pick-up
    point (not a car park) with a floor. Inside a terminal the app puts it on that plan floor
    (DFW's Skylink stops, SEA's satellite trains); outside every outline it is a ground place."""
    a = tags.get("amenity")
    return (fv.landside(tags) and a not in ("parking",) and "indoor" not in tags
            and ("level" in tags or "repeat_on" in tags))


def stitch(segments):
    """Closed rings from a relation's outline ways (IndoorMap.swift's `stitch`, roughly)."""
    segs = [[(p["lat"], p["lon"]) for p in g] for g in segments if g and len(g) >= 2]
    rings = []
    while segs:
        ring = segs.pop(0)
        while ring[0] != ring[-1]:
            for i, sg in enumerate(segs):
                if sg[0] == ring[-1]:
                    ring += sg[1:]
                elif sg[-1] == ring[-1]:
                    ring += sg[::-1][1:]
                elif sg[-1] == ring[0]:
                    ring = sg[:-1] + ring
                elif sg[0] == ring[0]:
                    ring = sg[::-1][:-1] + ring
                else:
                    continue
                segs.pop(i)
                break
            else:
                break
        if len(ring) >= 4 and ring[0] == ring[-1]:
            rings.append(ring)
    return rings


def outline_rings(el):
    if el["type"] == "way":
        return stitch([el.get("geometry") or []])
    return stitch([m.get("geometry") for m in el.get("members") or [] if (m.get("role") or "") in ("outer", "")])


def in_ring(point, ring):
    lat, lon = point
    hit = False
    for (alat, alon), (blat, blon) in zip(ring, ring[1:]):
        if (alat > lat) != (blat > lat) and lon < (blon - alon) * (lat - alat) / (blat - alat) + alon:
            hit = not hit
    return hit


def plan_kind(el, rings=()):
    """What the app's plan makes of an element: the inventory's class, except that a floored
    station or desk inside a terminal, station or mall outline is an amenity on its floor."""
    kind = inv.classify(el)
    if kind == "landside" and indoor_landside(el.get("tags", {})) and rings:
        c = inv.centre(el)
        if c and any(in_ring(c, r) for r in rings):
            return "amenity"
    return kind


def named_place(el, kind=None):
    """Whether this element makes its floors worth a button (see the module docstring)."""
    kind = kind if kind is not None else inv.classify(el)
    t = el.get("tags", {})
    fl = inv.floors(t)
    if not fl or len(fl) > MAX_FLOORS:
        return False
    if kind == "gate" or kind == "restroom":
        return True
    if kind in ("shop", "food", "amenity"):
        return bool(label(t))
    if kind in ("room", "area", "corridor"):
        return bool(label(t)) and not CONVEYANCE.match(label(t))
    return False


def listed_floors(els, credited=lambda el, f: True, kind=inv.classify):
    """IndoorViewModel.floorValues over a venue's elements: what the floor button lists.
    `credited(el, f)` says whether an element's floor counts for this venue (see `Bundle`)."""
    every, specific = set(), set()
    for el in els:
        k = kind(el)
        if k in (None, "footprint", "landside"):
            continue
        fl = [f for f in inv.floors(el.get("tags", {})) if credited(el, f)]
        every.update(fl)
        if k not in ("stairs", "elevator") and len(inv.floors(el.get("tags", {}))) <= MAX_FLOORS:
            specific.update(fl)
    return sorted(specific or every)


def kept_floors(els, kind=inv.classify):
    return sorted({f for el in els if named_place(el, kind(el)) for f in inv.floors(el.get("tags", {}))})


def venue_elements(cells, area):
    """The unique elements whose centre is inside a venue's area (as the inventory counts them)."""
    _, inside, area_cells, _ = area
    seen, out = set(), []
    for rc in area_cells:
        for el in cells.get(rc, {}).get("elements", []):
            key = (el["type"], el["id"])
            if key in seen:
                continue
            seen.add(key)
            c = inv.centre(el)
            if c and inside(*c):
                out.append(el)
    return out


def level_text(values):
    return ";".join(fv.level_text(v) for v in sorted(values))


def strip(tags, keep):
    """Rewrites `level` and `repeat_on` to the floors in `keep`; returns the floors removed."""
    removed = set()
    for key in ("level", "repeat_on"):
        if key not in tags:
            continue
        values = inv.levels(tags[key])
        if not values:
            continue  # unreadable: the app doesn't list it either
        gone = [v for v in values if v not in keep]
        if not gone:
            continue
        removed.update(gone)
        left = [v for v in values if v in keep]
        if left:
            tags[key] = level_text(left)
        else:
            del tags[key]
    if removed:
        before = set(inv.levels(tags.get("level:pruned")))
        tags["level:pruned"] = level_text(before | removed)
    return removed


class Bundle:
    """The venues' elements, the floors each venue keeps, and which venues hold each element.

    The inventory's venue areas (boxes and circles) can overlap where the app's venues (terminal,
    station and mall outlines) don't: Back Bay Station's circle takes in part of Copley Place,
    which is Prudential Center's. An element in two areas keeps the floors either venue keeps,
    and a floor of it counts toward a venue's buttons only when that venue keeps the floor or
    no venue holding the element does: a Copley room on a Prudential floor doesn't give Back Bay
    a button, as it doesn't in the app, whose Back Bay is the station's outline."""

    def __init__(self, cells, areas):
        self.cells, self.areas = cells, areas
        self.els = {name: venue_elements(cells, area) for name, area in areas.items()}
        self.owners = collections.defaultdict(list)
        for name, els in self.els.items():
            for el in els:
                self.owners[(el["type"], el["id"])].append(name)
        # Every outline in a venue's cells (its centre may lie outside the venue's area).
        self.rings = {}
        for name, (_, _, area_cells, _) in areas.items():
            seen, rings = set(), []
            for rc in area_cells:
                for el in cells.get(rc, {}).get("elements", []):
                    if (el["type"], el["id"]) not in seen and inv.classify(el) == "footprint":
                        seen.add((el["type"], el["id"]))
                        rings += outline_rings(el)
            self.rings[name] = rings
        self._kinds = {}
        self.keep = {name: set(kept_floors(els, self.kind)) for name, els in self.els.items()}

    def kind(self, el):
        """`plan_kind`, against the outlines of every venue holding the element."""
        key = (el["type"], el["id"])
        if key not in self._kinds:
            rings = [r for v in self.owners.get(key, []) for r in self.rings[v]]
            self._kinds[key] = plan_kind(el, rings)
        return self._kinds[key]

    def credited(self, venue):
        def test(el, f):
            others = self.owners[(el["type"], el["id"])]
            return f in self.keep[venue] or not any(f in self.keep[v] for v in others)
        return test

    def listed(self, venue):
        return listed_floors(self.els[venue], self.credited(venue), self.kind)

    def unnamed(self, venue):
        """Floors the venue lists with no named place on them: what the rule forbids."""
        return [f for f in self.listed(venue) if f not in self.keep[venue]]


def prune_cells(cells, areas, names=None):
    """Prunes {(row, col): cell JSON} in place over `areas` (inventory.venue_areas()); only the
    named venues' elements when `names` is given. Returns ({venue: {"removed", "kept",
    "listed_before"}} for venues that lose a floor, the number of elements dropped)."""
    b = Bundle(cells, areas)
    report = {}
    for name in areas:
        gone = b.unnamed(name)
        if gone and (names is None or name in names):
            report[name] = {"removed": gone, "kept": sorted(b.keep[name]), "listed_before": b.listed(name)}
    dropped = set()
    for d in cells.values():
        for el in d["elements"]:
            key = (el["type"], el["id"])
            venues = b.owners.get(key)
            if not venues or (names is not None and not set(venues) & set(names)):
                continue
            kind = b.kind(el)
            if kind in UNTOUCHED:
                continue
            t = el.get("tags", {})
            fl = inv.floors(t)
            if not fl or named_place(el, kind) or (kind in ("shop", "food", "amenity") and label(t)):
                continue  # a named place keeps every floor it's on, even a shaft's
            # Stairs, lifts and shafts list no floor while anything else does: they're left
            # whole, unless a venue holding them keeps no floor at all (then they'd list theirs).
            if (kind in ("stairs", "elevator") or len(fl) > MAX_FLOORS) and all(b.keep[v] for v in venues):
                continue
            strip(t, set().union(*(b.keep[v] for v in venues)))
            # A station or desk left with no floor is still a ground place: it stays, unfloored.
            if not inv.floors(t) and t.get("level:pruned") and not fv.landside(t):
                dropped.add(key)
    for d in cells.values():
        d["elements"] = [el for el in d["elements"] if (el["type"], el["id"]) not in dropped]
    return report, len(dropped)


def audit():
    """{venue: [floors listed with no named place]} over the bundle, for `indoor_inventory --check`."""
    b = Bundle(inv.load_cells(), inv.venue_areas())
    return {name: gone for name in b.areas if (gone := b.unnamed(name))}


def save(rc, data):
    body = json.dumps(data, separators=(",", ":"), ensure_ascii=False).encode()
    path = fv.OUT / f"indoor_{rc[0]}_{rc[1]}.json"
    if path.read_bytes() != body:
        path.write_bytes(body)
        return True
    return False


def prune(names=None, dry_run=False):
    """Prunes the bundle (only elements of the named venues when given); returns the report."""
    cells = inv.load_cells()
    report, dropped = prune_cells(cells, inv.venue_areas(), names)
    changed = 0 if dry_run else sum(save(rc, d) for rc, d in cells.items())
    for name, r in report.items():
        print(f"{name}: no named place on {', '.join(inv.level_label(f) for f in r['removed'])}"
              f" (floors {', '.join(inv.level_label(f) for f in r['listed_before'])}"
              f" -> {', '.join(inv.level_label(f) for f in r['listed_before'] if f in r['kept']) or 'none'})")
    print(f"{len(report)} venues pruned, {dropped} elements dropped, {changed} cells changed"
          f"{' (dry run)' if dry_run else ''}")
    return report


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    prune(args or None, dry_run="--dry-run" in sys.argv)


if __name__ == "__main__":
    main()
