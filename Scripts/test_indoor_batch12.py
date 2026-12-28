"""Floor and cell checks for the twelfth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class BatchTwelveTests(unittest.TestCase):
    def test_batch_floors(self):
        expected = {
            "Hamilton Place Mall": [0, 1, 2], "East Towne Mall": [0, 1], "West Town Mall": [1],
            "Southdale Center": [0, 1, 2, 3], "Glendale Galleria": [0], "Burlington Mall": [0],
            "Oakbrook Center": [-1, 0, 1, 2],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)

    def test_southdale_level_two_is_inside_mall(self):
        name = "Southdale Center"
        area = indoor_inventory.venue_areas()[name]
        cells = indoor_enrich.load(area[2])
        bundle = indoor_prune.Bundle(cells, {name: area})
        mall, = [o for o in bundle.outlines if o.name == "Southdale Shopping Center"]
        self.assertEqual(indoor_prune.listed_floors(mall.contents), [0, 1, 2, 3])

    def test_unassigned_anchor_stores(self):
        for name, ids in [("Oakbrook Center", [60007720, 60007488]),
                          ("Glendale Galleria", [471867648]), ("Burlington Mall", [260527467, 260527463])]:
            area = indoor_inventory.venue_areas()[name]
            cells = indoor_enrich.load(area[2])
            ways = {e["id"]: e for e in indoor_prune.venue_elements(cells, area) if e["type"] == "way"}
            for oid in ids:
                self.assertTrue(indoor_inventory.closed(ways[oid]))
                self.assertFalse(indoor_inventory.floors(ways[oid]["tags"]))
