"""Floor and cell checks for the fourteenth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "San Jose McEnery Convention Center": [-1, 0, 1], "Outlets at Castle Rock": [0],
    "Tanger Kansas City at Legends": [0, 1, 2], "Design Center Santa Fe": [0, 1],
    "Salem Center North": [0, 1], "Salem Center South": [0, 1], "The Paseo": [0, 1], "Deerbrook Mall": [0, 1],
    "Eagle Rock Plaza": [-1, 1], "Mercado Central": [0, 1], "The Avenue Milwaukee": [0], "Mizner Park": [0, 1, 2, 3],
    "Reed Opera House": [-1, 0, 0.5, 1, 2], "Gateway Mall": [0, 1], "Ballston Quarter": [-1, 0, 1, 2, 7],
    "Tawa Gateway": [0, 1], "Metreon": [0, 1], "Town Center at Lake Forest Park": [0, 1], "Weller Court": [0, 1, 2],
    "Sawtelle Place": [0, 1, 2], "The Outlet Collection at Riverwalk": [0, 1],
}
# Left out: OpenStreetMap edits there cite a directory, leasing brochure, emergency map or the venue's own plans.
# Carousel Mall was here until batch 22: its edits cite only "website", which is allowed since 2026-12-28.
LEFT_OUT = {"Redmond Town Center", "The Outlet Shoppes at Laredo", "Great Wall Shopping Mall", "West Valley Mall",
            "Westgate Center", "Caesars Forum", "Oregon Convention Center", "Michelob Ultra Arena",
            "City Center Minneapolis", "The District at Northgate", "Santa Fe Arcade",
            "Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center"}


class BatchFourteenTests(unittest.TestCase):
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
