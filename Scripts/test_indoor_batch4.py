"""Regression checks for the published sparse path and batch 4."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class BatchFourTests(unittest.TestCase):
    def test_batch_floors(self):
        expected = {
            "Kings Plaza Shopping Center": [0, 3], "Natick Mall": [0, 1],
            "Burlington Mall": [0], "Oakbrook Center": [-1, 0, 1, 2],
            "MSN": [1, 2], "MDT": [0, 1, 2], "CID": [1, 2],
            "BTV": [0, 1, 3], "FAR": [0, 1], "BIL": [1], "PVU": [0],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)

    def test_two_anchor_mall_requires_published_distinct_floors(self):
        name = "Kings Plaza Shopping Center"
        area = indoor_inventory.venue_areas()[name]
        cells = indoor_enrich.load(area[2])

        def eligible():
            return any(o.name == name for o in indoor_prune.Bundle(cells, {name: area}).outlines)

        self.assertTrue(eligible())
        for cell in cells.values():
            cell["generator"] = "Overpass API"
        self.assertFalse(eligible())
        for cell in cells.values():
            cell["generator"] = "Scripts/fetch_indoor_venues.py"
            for el in cell["elements"]:
                if el["tags"].get("level") == "3":
                    el["tags"]["level"] = "0"
        self.assertFalse(eligible())
