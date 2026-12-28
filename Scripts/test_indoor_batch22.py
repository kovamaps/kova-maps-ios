"""Floor and cell checks for the twenty-second US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "The Outlet Collection Seattle": [0],
    "The Avenues Jacksonville": [0, 1, 2],
    "Vancouver Mall": [0, 1],
    "Trolley Square": [0, 1],
    "Pearl Highlands Center": [0, 2],
    "Pier 57": [0, 1],
    "Carousel Mall": [0],
    "Jungle Jim's International Market": [0, 1],
    "Main Street Promenade": [1, 2],
    "The Culver Steps": [0, 1],
    "McCully Shopping Center": [0, 1],
    "934 3rd Avenue": [0, 1],
    "5728 Rosemead Boulevard": [0, 1],
    "711 Fair Oaks Avenue": [0, 1],
    "Shoppes at Dockside": [0, 1],
    "The Wharf G Building": [1, 2],
    "The Wharf L Building": [1, 2],
    "450 Southwest Powerhouse Drive": [0, 1],
    "Taggart Student Center": [0, 1, 2],
}
# Left out for their sources (a floor plan, a mall or campus map or directory, a photo of a directory), or for a broken
# shape in their cell (Plaza Walk and 2500 Tamiami Trail North). Livat Mall and Macy's Union Square share a cell with
# parts of two BART stations, which need their own floors first.
LEFT_OUT = {"Heritage Village", "Meadowbrook Mall", "Excalibur", "Circus Circus", "UCF Student Union", "Butte Plaza Mall",
            "Armstrong Student Center", "Rensselaer Union", "Wilkinson Student Center", "Issaquah Commons",
            "Chula Vista Center", "The Oaks", "Plaza Walk", "2500 Tamiami Trail North", "Livat Mall",
            "Macy's Union Square", "Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station",
            "State Farm Center", "Nittany Mall", "Galleria Mall", "Stanley Marketplace", "Domino's Farms"}
# Parking garages by Newport Centre whose floor counts came from Google imagery (batch 17).
NEWPORT_GARAGES = {27110670, 331072219, 403420233}


class BatchTwentyTwoTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        areas = indoor_inventory.venue_areas()
        cls.areas = {n: a for n, a in areas.items() if n in EXPECTED}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.newport = {rc for rc in areas["Newport Centre"][2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in self.areas}, EXPECTED)

    def test_every_building_draws_its_own_plan(self):
        """At least 8 named places on floors inside each venue's one outline."""
        for name in EXPECTED:
            counts = [sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                      for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(counts), 1, name)
            self.assertGreaterEqual(counts[0], 8, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())

    def test_newport_garages_have_no_floor_count(self):
        seen = set()
        for cell in indoor_enrich.load(self.newport).values():
            for e in cell["elements"]:
                if e["type"] == "way" and e["id"] in NEWPORT_GARAGES:
                    seen.add(e["id"])
                    self.assertNotIn("building:levels", e["tags"], e["id"])
        self.assertEqual(seen, NEWPORT_GARAGES)


if __name__ == "__main__":
    unittest.main()
