"""Floor and cell checks for the fifteenth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "Whalers Village": [-1, 0, 1],
    "La Encantada": [0, 1],
    "Provo Towne Centre": [-1, 1],
    "Manoa Marketplace": [0, 1],
    "Witch City Mall": [0, 1],
    "Glenbrook Square": [0, 1],
    "Tyrone Square Mall": [0],
    "Ocean County Mall": [0],
    "Hilldale": [-1, 0, 1],
    "North Market": [0, 1],
    "Windward Mall": [0, 1],
    "NewPark Mall": [0, 1],
    "The Shops at Wailea": [0, 1],
    "Parkway Place Mall": [0, 1],
    "Fifth + Broadway": [1, 2],
    "Edgewater Public Market": [0],
    "Thornes Marketplace": [-1, 0, 1],
    "Town Square Mall Breckenridge": [0, 1],
    "La Cima Mall": [0, 1, 2],
    "Sundial St. Pete": [0, 1],
}
# Left out: OpenStreetMap edits in these cells cite a directory, the venue's website, its own map or floor plan,
# an emergency map or Overture. 5th Street Public Market and Lexington Market were here until batch 21: website tags
# next to a survey, and Overture details on two shops, are allowed since 2026-12-28.
# Pearl Highlands Center and Pier 57 were here until batch 22 for the same reason.
LEFT_OUT = {"Prince Kuhio Plaza", "Manhattan Village", "The Oaks", "Mondawmin Mall",
            "Denver Pavilions", "Ward Parkway Shopping Center", "Findlay Market",
            "Marietta Square Market", "Main + Marketplace", "Savage Mill",
            "The Shops at Kenilworth", "Butte Plaza Mall", "The Shops at Sunset Place", "Gies Memorial Stadium",
            "Dobie Twenty21", "Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station",
            "State Farm Center"}


class BatchFifteenTests(unittest.TestCase):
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
