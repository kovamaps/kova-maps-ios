"""Floor and cell checks for the eighth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class BatchEightTests(unittest.TestCase):
    def test_batch_floors(self):
        expected = {
            "Freehold Raceway Mall": [0, 1], "Dulles Town Center": [0, 1, 2],
            "Park Meadows Retail Resort": [0, 1],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)

    def test_moa_outline_has_one_floor_mapping(self):
        name = "Mall of America"
        area = indoor_inventory.venue_areas()[name]
        bundle = indoor_prune.Bundle(indoor_enrich.load(area[2]), {name: area})
        outline, = [o for o in bundle.outlines if o.name == name]
        self.assertEqual(indoor_prune.listed_floors(outline.contents), [0, 1, 2])

    def test_unassigned_anchor_sharing_a_wall(self):
        fetch = indoor_inventory.fv
        ring = [(0, 0), (0, 5), (5, 5), (5, 0), (0, 0)]
        store = dict(type="way", id=1, tags={"shop": "department_store"},
                     geometry=[dict(lat=x, lon=y) for x, y in [(0, 0), (0, 2), (2, 2), (0, 0)]])
        self.assertIsNone(fetch.compact(store))
        self.assertNotIn("level", fetch.compact(store, mall_rings=[ring])["tags"])
        outside = [(x + 10, y) for x, y in ring]
        self.assertIsNone(fetch.compact(store, mall_rings=[outside]))
        store["tags"]["access"] = "private"
        self.assertIsNone(fetch.compact(store, mall_rings=[ring]))

    def test_freehold_unassigned_shapes(self):
        name = "Freehold Raceway Mall"
        area = indoor_inventory.venue_areas()[name]
        shops = {e["id"]: e for e in indoor_prune.venue_elements(indoor_enrich.load(area[2]), area)}
        for osm_id in (1099944652, 1066813315):
            self.assertTrue(indoor_inventory.closed(shops[osm_id]))
            self.assertFalse(indoor_inventory.floors(shops[osm_id]["tags"]))
