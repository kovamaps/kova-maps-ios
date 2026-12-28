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
        result = sanitize_levels([{"type": "node", "id": i, "tags": {"level": v}} for i, v in enumerate(raw)])
        self.assertEqual([e["tags"]["level"] for e in result], valid + ["2", "-1.5"])

    def test_outline_keeps_its_place_when_its_floor_is_unreadable(self):
        """Westfield Vélizy 2's outline is tagged `level=0:1`: without it the mall has no plan."""
        from fetch_indoor_venues import compact, sanitize_levels
        ring = [{"lat": 0, "lon": 0}, {"lat": 0, "lon": 1}, {"lat": 1, "lon": 1}, {"lat": 0, "lon": 0}]
        way = {"type": "way", "id": 1, "geometry": ring}
        mall = {**way, "tags": {"shop": "mall", "name": "Mall", "level": "0:1", "repeat_on": "0;1"}}
        shop = {**way, "id": 2, "tags": {"shop": "gift", "name": "Gift", "level": "0:1"}}
        kept, = sanitize_levels([mall, shop])
        self.assertEqual(kept["tags"], {"shop": "mall", "name": "Mall", "repeat_on": "0;1"})
        self.assertEqual(mall["tags"]["level"], "0:1", "the shared answer is not changed")
        self.assertEqual(compact(kept)["tags"]["name"], "Mall")

    def test_bridge_in_both_cells(self):
        for c in (-14100, -14101):
            data = indoor_enrich.load([(6339, c)])[(6339, c)]
            self.assertEqual([e["tags"]["level"] for e in data["elements"]
                              if e["type"] == "way" and e["id"] == 965488156], ["2"])
