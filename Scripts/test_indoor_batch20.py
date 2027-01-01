"""Floor and cell checks for the twentieth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "Village Square at Cross Keys": [0, 1],
    "Foothill Village": [-1, 0, 1],
    "301 West Valley Boulevard": [0, 1],
    "227 West Valley Boulevard": [0, 1],
    "Lion Plaza": [0, 1],
    "Timonium Crossing": [0, 1],
    "Carmel Country Plaza": [0, 1],
    "Mira Mesa Commercial Center": [0, 1],
    "Mira Mesa Square": [0, 1],
    "Berkeley Square Plano": [0, 1],
    "Liberty Plaza Naples": [0, 1],
    "Tottenville Square": [0, 1],
    "Hylan Shopping Center": [0, 1],
    "Liberty Square Westminster": [0, 1],
    "Marina Center": [0, 1],
    "South Bay Place": [0, 1],
    "Wendover Medical Center": [0, 1, 2, 3],
    "Corporate Commons Three": [0, 1, 2, 3, 4, 5, 6, 7],
}
# Venues whose live cells also hold a new plaza: their own floors stay as they were.
NEIGHBOURS = {"Tawa Gateway": [0, 1], "Del Mar Highlands Town Center": [0, 1, 2]}
# Left out for their sources (a floor plan, a venue map or directory, an emergency map, Google or company websites and
# PDFs), or for a broken shape in their cell (Plaza Walk). Meridian Pavilion and The Boulevard came in with batch 21,
# and an Industry City building with batch 22 (surveys and company websites).
LEFT_OUT = {"Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center",
            "Nittany Mall", "Galleria Mall Henderson", "Stanley Marketplace", "J. Wayne Reitz Union",
            "Paseo de Luz Shops", "Plaza Walk"}
# Parking garages by Newport Centre whose floor counts came from Google imagery (batch 17).
NEWPORT_GARAGES = {27110670, 331072219, 403420233}


class BatchTwentyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        areas = indoor_inventory.venue_areas()
        cls.areas = {n: a for n, a in areas.items() if n in EXPECTED or n in NEIGHBOURS}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.newport = {rc for rc in areas["Newport Centre"][2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), {*EXPECTED, *NEIGHBOURS})
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in self.areas}, {**EXPECTED, **NEIGHBOURS})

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
