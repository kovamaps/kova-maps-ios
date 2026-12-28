"""Floor and cell checks for the sixth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class BatchSixTests(unittest.TestCase):
    def test_batch_floors(self):
        expected = {
            "Destiny USA": [-1, 0, 1], "Cherry Hill Mall": [0, 1],
            "Eastview Mall": [1], "MOB": [1], "Portland Union Station": [0],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)
