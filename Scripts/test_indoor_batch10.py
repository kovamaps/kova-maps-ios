"""Floor and cell checks for the tenth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_enrich
import indoor_inventory
import indoor_prune


class BatchTenTests(unittest.TestCase):
    def test_batch_floors(self):
        expected = {
            "The Mall at Robinson": [0, 1], "Briarwood Mall": [0], "Oakland Mall": [0, 1, 2],
            "Fox Valley Mall": [0, 1, 2], "Hawthorn Mall": [0, 1], "Valley River Center": [0],
            "Maplewood Mall": [0, 1], "La Place at Beachwood Place": [0, 1],
            "Tacoma Mall": [0, 1], "MLI": [0, 1], "Northridge Fashion Center": [0, 1, 2],
        }
        areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in expected}
        keys = {rc for area in areas.values() for rc in area[2]}
        cells = indoor_enrich.load(keys)
        self.assertEqual(set(cells), keys)
        bundle = indoor_prune.Bundle(cells, areas)
        self.assertEqual(bundle.problems(), [])
        for name, floors in expected.items():
            self.assertEqual(bundle.listed(name), floors, name)

    def test_unassigned_units_keep_geometry_and_no_floor(self):
        ring = [(0, 0), (0, 4), (4, 4), (4, 0), (0, 0)]
        points = [dict(lat=x, lon=y) for x, y in [(1, 1), (1, 2), (2, 2), (1, 1)]]
        for tags in ({"unit": "A4"}, {"room": "office"}, {"amenity": "restaurant"}):
            way = dict(type="way", id=1, tags=tags, geometry=points)
            result = indoor_inventory.fv.compact(way, mall_rings=[ring])
            self.assertEqual(result["tags"], tags)
            self.assertEqual(result["geometry"], points)
            self.assertIsNone(indoor_inventory.fv.compact(way))

    def test_northridge_building_and_unassigned_dining(self):
        for name, oid in [("Northridge Fashion Center", 431115604), ("Hawthorn Mall", 1226981407),
                          ("Valley River Center", 1120598290)]:
            area = indoor_inventory.venue_areas()[name]
            cells = indoor_enrich.load(area[2])
            way, = [e for e in indoor_prune.venue_elements(cells, area) if e["type"] == "way" and e["id"] == oid]
            self.assertTrue(indoor_inventory.closed(way))
            self.assertFalse(indoor_inventory.floors(way["tags"]))
            if oid == 431115604:
                self.assertEqual(indoor_inventory.classify(way), "footprint")
