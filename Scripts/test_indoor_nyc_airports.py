"""Regression checks for the December 2026 OSM airport overlay."""
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fetch_indoor_venues as fv
import indoor_bundle_core as core
import indoor_prune as prune
import nyc_airports as nyc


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
