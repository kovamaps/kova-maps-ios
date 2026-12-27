"""Check the actual Southeast cells against the floors exposed by the inventory."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class SoutheastAirportTests(unittest.TestCase):
    def test_terminal_floors(self):
        expected = {
            "CHS": [0], "RIC": [0, 1], "GSP": [3], "GSO": [0, 1],
            "ECP": [0, 1], "LEX": [0, 1], "CAE": [0, 1], "JAN": [1],
        }
        areas = {k: v for k, v in indoor_inventory.venue_areas().items() if k in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for code, floors in expected.items():
            with self.subTest(code=code):
                self.assertEqual(bundle.listed(code), floors)

    def test_cvg_gate_floors(self):
        area = indoor_inventory.venue_areas()["CVG"]
        cells = indoor_enrich.load(area[2])
        self.assertEqual(len(cells), 9)
        bundle = indoor_prune.Bundle(cells, {"CVG": area})
        self.assertEqual(bundle.problems(), [])
        self.assertEqual(bundle.listed("CVG"), [2])
        gates = {e["id"]: e["tags"] for cell in cells.values() for e in cell["elements"]
                 if e["tags"].get("aeroway") == "gate"}
        self.assertEqual(len(gates), 47)
        tagged = [t for t in gates.values() if t.get("level") == "2"]
        self.assertEqual(len(tagged), 19)
        self.assertEqual(sum("level:inferred" in t for t in tagged), 1)

    def test_level_sanitizer(self):
        from fetch_indoor_venues import sanitize_levels
        valid = ["0", "-1", "1.5", "0;1", "0-2", "-1-1"]
        raw = valid + ["2ref=A4", "-1.5name=Lobby", "2level=3", "2 or 3", "1;?", "nan", "2.3.4"]
        result = sanitize_levels([{"tags": {"level": v}} for v in raw])
        self.assertEqual([e["tags"]["level"] for e in result], valid + ["2", "-1.5"])

    def test_bridge_in_both_cells(self):
        for c in (-14100, -14101):
            data = indoor_enrich.load([(6339, c)])[(6339, c)]
            self.assertEqual([e["tags"]["level"] for e in data["elements"]
                              if e["type"] == "way" and e["id"] == 965488156], ["2"])
