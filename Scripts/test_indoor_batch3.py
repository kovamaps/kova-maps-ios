"""Batch 3 must retain named destinations on each listed floor."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class IndoorBatchThreeTests(unittest.TestCase):
    def test_named_floors_and_cells(self):
        expected = {
            "Westfield Garden State Plaza": [0, 1],
            "The Galleria": [-1, 0, 1],
            "Lenox Square": [1, 3],
            "Woodfield Mall": [0, 1],
            "American Dream": [0, 1, 2, 3],
            "BUF": [1],
        }
        areas = {k: v for k, v in indoor_inventory.venue_areas().items() if k in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertFalse(bundle.problems())
        for name, levels in expected.items():
            with self.subTest(venue=name):
                self.assertEqual(bundle.listed(name), levels)
