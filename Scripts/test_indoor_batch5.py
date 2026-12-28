"""Regression checks for the published sparse path and batch 5."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


from unittest.mock import patch


class BatchFiveTests(unittest.TestCase):
    def test_natick_neighbors_do_not_establish_a_second_mall_floor(self):
        name = "Natick Mall"
        area = indoor_inventory.venue_areas()[name]
        cells = indoor_enrich.load(area[2])
        with patch.object(indoor_inventory, "load_cells", return_value=cells), \
                patch.object(indoor_inventory, "venue_areas", return_value={name: area}):
            rows, _ = indoor_inventory.inventory()
        self.assertEqual(rows[0]["levels"], [0, 1])
        self.assertEqual(rows[0]["outline_levels"], [0])

    def test_batch_floors(self):
        expected = {
            "Southdale Center": [0, 1, 2, 3], "Glendale Galleria": [0],
            "EUG": [0, 1, 2], "SBA": [1, 2], "ITO": [0, 1], "FAI": [0, 1],
            "ABE": [1], "RAP": [1, 2], "ROA": [1],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)
