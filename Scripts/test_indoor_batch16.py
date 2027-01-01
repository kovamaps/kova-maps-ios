"""Floor and cell checks for the sixteenth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "Cordova Mall": [0],
    "Northlake Mall Charlotte": [0, 1],
    "The Pavilion Bainbridge Island": [0, 1],
    "Madison Public Market": [0],
    "Santa Monica Plaza": [0, 1],
    "The Greenery Mall": [0],
    "Throggs Neck Shopping Center": [0, 1],
    "Port Angeles Wharf": [0, 1, 2],
    "Solaris Vail": [0, 1],
    "9th & Front Shopping Platz": [0, 1],
    "Del Mar Highlands Town Center": [0, 1, 2],
    "Sunset Collection": [0, 1],
    "Sunset Plaza Silver Lake": [1, 2],
}
# Left out: OpenStreetMap edits in these cells cite the venue's website or map, an emergency map, Google, Lyft, a
# web search or another venue's map. The last four wait for a decision. Coors Field, Woodbridge Center and Cielo
# Vista Mall were here until batch 17: edits with no source, and updates to live cells, are allowed since 2026-12-28.
# McCully Shopping Center and The Wharf were here until batch 22: one edit only removed Google data, the other took shop
# types from a web search.
LEFT_OUT = {"The Garage", "Wilkes-Barre/Scranton International Airport", "City Center San Francisco", "Southland Mall",
            "CityScape", "Plaza Mercado",
            "Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center"}


class BatchSixteenTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in EXPECTED}, EXPECTED)

    def test_every_venue_has_its_outline_with_named_places_inside(self):
        for name in self.areas:
            best = max((sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                        for i, o in enumerate(self.bundle.outlines) if self.bundle.outline_area(i) == name), default=0)
            self.assertGreaterEqual(best, 8, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())


if __name__ == "__main__":
    unittest.main()
