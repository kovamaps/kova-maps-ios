"""Floor and cell checks for the eleventh US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class BatchElevenTests(unittest.TestCase):
    def test_batch_floors(self):
        expected = {
            "Mall of Georgia": [1, 2], "Haywood Mall": [0, 2], "The Streets at Southpoint": [0, 1],
            "Hanes Mall": [0, 1], "Four Seasons Town Centre": [1, 2], "Summit Mall": [0],
            "Southland Center": [0, 1, 2], "Shops at South Town": [0, 1],
            "The Gateway Mall": [0, 1, 2, 3], "LAN": [0, 1], "Superstition Springs Center": [1, 2],
            "Arrowhead Towne Center": [1, 2], "Tucson Mall": [0, 1],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)

    def test_unassigned_amenities_are_closed_and_scoped(self):
        fetch = indoor_inventory.fv
        for name, oid in [("Hanes Mall", 772332160), ("The Streets at Southpoint", 28992713)]:
            area = indoor_inventory.venue_areas()[name]
            cells = indoor_enrich.load(area[2])
            elements = indoor_prune.venue_elements(cells, area)
            way, = [e for e in elements if e["type"] == "way" and e["id"] == oid]
            self.assertTrue(indoor_inventory.closed(way))
            self.assertFalse(indoor_inventory.floors(way["tags"]))
            self.assertIsNone(fetch.compact(way))
            rings = [r for e in elements if e["tags"].get("shop") == "mall" for r in indoor_prune.outline_rings(e)]
            self.assertEqual(fetch.compact(way, mall_rings=rings), way)
            self.assertIsNone(fetch.compact(dict(way, geometry=way["geometry"][:-1]), mall_rings=rings))
