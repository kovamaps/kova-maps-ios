"""Floor and cell checks for the ninth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class BatchNineTests(unittest.TestCase):
    def test_batch_floors(self):
        expected = {
            "North Point Mall": [0, 1], "Ridgedale Center": [1, 2],
            "Barton Creek Square Mall": [1, 2],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)

    def test_unknown_floors_and_corridor_geometry(self):
        for name, anchors in [
            ("Lenox Square", [630040774]),
            ("Woodfield Mall", [1579973731, 1580070832, 1579998240, 1580198574, 1579998248, 1579998249]),
        ]:
            area = indoor_inventory.venue_areas()[name]
            cells = indoor_enrich.load(area[2])
            ways = {e["id"]: e for e in indoor_prune.venue_elements(cells, area) if e["type"] == "way"}
            for osm_id in anchors:
                self.assertTrue(indoor_inventory.closed(ways[osm_id]))
                self.assertFalse(indoor_inventory.floors(ways[osm_id]["tags"]))
            if name == "Woodfield Mall":
                corridors = [e for e in ways.values() if e["tags"].get("highway") == "corridor"
                             and not indoor_inventory.closed(e)]
                self.assertEqual(len(corridors), 31)
                self.assertEqual(sum(e["tags"].get("level") == "1" for e in corridors), 20)
