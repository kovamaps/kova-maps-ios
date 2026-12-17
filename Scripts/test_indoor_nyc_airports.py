"""Regression checks for the December 2026 OSM airport overlay."""
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import re

import fetch_indoor_venues as fv
import indoor_bundle_core as core
import indoor_inventory as inv
import indoor_prune as prune
import nyc_airports as nyc

ROOT = Path(__file__).resolve().parent.parent


def node(i, lat, lon, **tags):
    return dict(type="node", id=i, lat=lat, lon=lon, tags=tags)


def gate(i, lat, lon, level, inferred=None, ref="1"):
    tags = {"aeroway": "gate", "ref": ref, "level": level}
    if inferred:
        tags["level:inferred"] = inferred
    return node(i, lat, lon, **tags)


class AirportOverlayTests(unittest.TestCase):
    def test_adjoining_cells_and_gate_topology(self):
        for airport, (bridges, connected) in {"JFK": (144, 121), "LGA": (79, 79), "EWR": (119, 27)}.items():
            cells = {}
            for rc in fv.cells_in(nyc.BOUNDS[airport]):
                path = core.SRC / f"indoor_{rc[0]}_{rc[1]}.json"
                if not core.is_empty(path)[0]:
                    self.assertEqual(path.read_bytes(), (core.OUT / path.name).read_bytes())
                rows = json.loads(path.read_bytes())["elements"]
                cells[rc] = {(e["type"], e["id"]): e for e in rows}
                self.assertEqual(len(cells[rc]), len(rows))
            unique = {key: el for rows in cells.values() for key, el in rows.items()}
            gates = {e["id"] for e in unique.values() if e["tags"].get("aeroway") == "gate"}
            ways = [e for e in unique.values() if e["tags"].get("aeroway") == "jet_bridge"]
            self.assertEqual(len(ways), bridges)
            self.assertEqual(len(gates & {n for e in ways for n in e["nodes"]}), connected)
            self.assertEqual(prune.listed_floors(ways), [])
            for way in ways:
                self.assertEqual(len(way["nodes"]), len(way["geometry"]))
                self.assertIn("level", way["tags"])
                for rc, rows in cells.items():
                    if fv.touches(way, fv.cell_box(*rc)):
                        self.assertEqual(rows["way", way["id"]], way)
            if airport == "JFK":
                self.assertEqual(unique["way", 1556624971]["tags"]["name"], "Terminal 6")
                checkpoint = unique["way", 1198447252]
                self.assertEqual(fv.airport_service(checkpoint["tags"]), "security_check")
                self.assertTrue(prune.named_place(checkpoint))
            if airport == "EWR":
                claim = unique["node", 6991087100]
                self.assertEqual(fv.airport_service(claim["tags"]), "baggage_claim")
                self.assertEqual(claim["tags"]["level"], "0")

    def test_compaction_preserves_unknown_floor(self):
        node = dict(type="node", id=1, lat=40, lon=-74)
        for key, value in [("aeroway", "security_check"), ("room", "baggage_reclaim")]:
            tags = {key: value, "ref": "A"}
            self.assertEqual(fv.compact(dict(node, tags=tags))["tags"], tags)
            self.assertIsNone(fv.compact(dict(node, tags=dict(tags, access="private"))))
        for name in ["Security Office", "Pre-security Cafe", "Baggage Drop"]:
            self.assertIsNone(fv.airport_service({"indoor": "room", "name": name}))


class InferredGateFloorParityTests(unittest.TestCase):
    """listed_floors / kept_floors mirror IndoorViewModel.floorValues: an inferred gate floor
    counts toward a plan's floors at every airport (the app only marks it a guess at JFK, LGA and
    EWR). Same fixtures as AirportIndoorTests' Swift tests."""

    def test_service_and_bridge_fixture_lists_like_the_app(self):
        line = [dict(lat=40, lon=-74), dict(lat=40, lon=-73.999)]
        els = [node(1, 40, -74, indoor="room", name="Baggage Claim", level="0"),
               node(2, 40, -74, aeroway="baggage_claim", level="0"),
               dict(type="way", id=3, geometry=line,
                    tags={"indoor": "yes", "description": "Airport security checkpoint", "level": "2"}),
               dict(type="way", id=4, geometry=line, tags={"aeroway": "jet_bridge", "access": "private", "level": "3"}),
               gate(5, 40, -74, "1", ref="7"),
               node(6, 40, -74, aeroway="security_check", ref="B")]
        self.assertEqual(prune.listed_floors(els), [0, 1, 2])  # testAirportServicesAndBridgeLevels

    def test_inferred_gate_floors_count_everywhere(self):
        els = [gate(1, 40.645, -73.78, "3", "ways", "B22"), gate(2, 40.7735, -73.87, "2", "gates", "C1"),
               gate(3, 40.69, -74.18, "1", "outline", "A1"), gate(4, 40.645, -73.78, "1", ref="B23"),
               gate(5, 28.43, -81.31, "2", "ways"), gate(6, 39.877, -75.24, "2", "gates", "C16")]
        # testInferredGateFloorsAreGuessesOnlyAtNYCAirports
        self.assertEqual(prune.listed_floors(els), [1, 2, 3])
        self.assertEqual(prune.kept_floors(els), [1, 2, 3])
        self.assertEqual(prune.listed_floors(els[4:6]), [2])
        self.assertEqual(prune.kept_floors(els[4:6]), [2])

    def test_bundled_floor_lists_keep_inferred_gates(self):
        # testInferredGateFloorsOnlyBecomeGuessesAtNYCAirports: the same boxes, cells and lists.
        for box, inferred, listed in [((28.410, -81.326, 28.442, -81.294), 110, [0, 2, 6]),
                                      ((40.636, -73.797, 40.652, -73.771), 31, [0, 1, 2, 3])]:
            s, w, n, e = box
            unique = {}
            for rc in fv.cells_in(box):
                path = core.OUT / f"indoor_{rc[0]}_{rc[1]}.json"
                if path.exists():
                    for el in json.loads(path.read_bytes())["elements"]:
                        unique.setdefault((el["type"], el["id"]), el)
            els = [el for el in unique.values() if (c := inv.centre(el)) and s <= c[0] <= n and w <= c[1] <= e]
            gates = [el for el in els if el["tags"].get("aeroway") == "gate" and "level:inferred" in el["tags"]]
            self.assertEqual(len(gates), inferred)
            self.assertTrue(all(inv.floors(el["tags"]) for el in gates))
            self.assertEqual(prune.listed_floors(els), listed)

    def test_phl_terminal_c_keeps_both_floors(self):
        cells, areas = inv.load_cells(), inv.venue_areas()
        bundle = prune.Bundle(cells, {"PHL": areas["PHL"]})
        inside = areas["PHL"][1]
        terminal_c = [o for o in bundle.outlines if o.name == "Terminal C"
                      and inside(sum(p[0] for p in o.ring) / len(o.ring), sum(p[1] for p in o.ring) / len(o.ring))]
        self.assertEqual(len(terminal_c), 1)
        o = terminal_c[0]
        self.assertTrue(any("level:inferred" in el["tags"] for el in o.contents + o.piers))
        self.assertEqual(prune.listed_floors(o.contents + o.piers, kind=bundle.kind), [1, 2])
        self.assertEqual(bundle.listed("PHL"), [1, 2])

    def test_nyc_boxes_match_the_app(self):
        swift = (ROOT / "Waypoint/Models/IndoorMap.swift").read_text()
        block = swift[swift.index("reportedGateFloorAirports:"):]
        block = block[:block.index("]\n")]
        found = {code: tuple(float(v) for v in values.split(","))
                 for code, values in re.findall(r'"(\w+)": \(([-\d., ]+)\)', block)}
        self.assertEqual(found, nyc.BOUNDS)
