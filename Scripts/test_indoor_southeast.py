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
