"""Coverage regressions for level-tagged OSM rooms and overlapping cell IDs."""
import json
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fetch
from indoor_levels import clean_level
from indoor_enrich import point_id


class CompletenessTests(unittest.TestCase):
    def test_explicit_room_without_indoor(self):
        ring = [dict(lat=x, lon=y) for x, y in [(1, 2), (1, 3), (2, 3), (1, 2)]]
        e = dict(type="way", id=4, tags=dict(room="office", level="0"), geometry=ring)
        self.assertEqual(fetch.compact(e)["tags"]["indoor"], "room")
        self.assertIsNone(fetch.compact(dict(e, geometry=ring[:-1])))
        self.assertIsNone(fetch.compact(dict(e, tags=dict(room="office"))))
        self.assertIsNone(fetch.compact(dict(e, tags=dict(room="office", level="0", access="private"))))

    def test_repeat_restroom_and_query(self):
        e = dict(type="node", id=1, lat=1, lon=2, tags=dict(room="toilets", repeat_on="0;1"))
        self.assertEqual(fetch.compact(e)["tags"]["amenity"], "toilets")
        query = fetch.query((0, 0, 1, 1))
        self.assertIn("rel[indoor]", query)
        self.assertIn("nwr[repeat_on][room]", query)

    def test_lists(self):
        self.assertEqual(clean_level("0,_-1"), "0;-1")
        self.assertEqual(clean_level("0,_1"), "0;1")
        self.assertIsNone(clean_level("0,_bad"))

    def test_overlapping_ids(self):
        for c in (-20324, -20325):
            data = json.loads((fetch.OUT / f"indoor_6220_{c}.json").read_text())
            for e in data["elements"]:
                if e["id"] < 0:
                    self.assertEqual(e["id"], point_id(e["tags"]["ref:overture"]))
