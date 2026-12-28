"""Floor and cell checks for the thirteenth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "Asian Garden Mall": [0, 1], "Governor's Square": [0, 1], "Promenade Temecula": [0, 1, 3],
    "Westfield Meriden": [1, 2], "Belden Village Mall": [0, 1], "South Hill Mall": [0],
    "Santa Rosa Plaza": [0, 2], "Wilton Mall": [0],
    "Kentucky Oaks Mall": [0], "Northlake Mall": [0, 1], "Arbor Place": [1, 2],
    "Rimrock Mall": [0, 1], "Valdosta Mall": [0], "Arnot Mall": [0, 1], "Sugarloaf Mills": [0],
    "City Center Bishop Ranch": [0, 1], "River Park Square": [0, 1, 2, 3],
    "Kansas City Union Station": [-3, -2, -1, 0, 1],
}
# Left out: too little inside the mall, or places copied from the mall's own directory or map.
# Nittany and Galleria (Henderson) only show as copies in the changesets that created their stores, and Stanley only in
# those changesets' imagery_used: photos of the mall's printed map. Trolley Square was here until batch 22: its edits
# cite only "websites", which is allowed since 2026-12-28.
LEFT_OUT = {"The Mall at Rockingham Park", "Meadowbrook Mall", "Vintage Faire Mall", "Crossroads Bellevue",
            "Nittany Mall", "Galleria Mall", "Stanley Marketplace"}


class BatchThirteenTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(len(self.keys), 41)
        self.assertEqual(self.bundle.problems(), [])
        for name, floors in EXPECTED.items():
            self.assertEqual(self.bundle.listed(name), floors, name)

    def test_every_venue_has_its_outline_with_named_places_inside(self):
        for name, area in self.areas.items():
            best = max((sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                        for i, o in enumerate(self.bundle.outlines) if self.bundle.outline_area(i) == name), default=0)
            self.assertGreaterEqual(best, 8, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS}, set())


if __name__ == "__main__":
    unittest.main()
