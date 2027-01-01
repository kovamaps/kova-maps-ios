"""Floor and cell checks for the nineteenth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "King Plaza": [0, 1],
    "The Mercado Rancho Bernardo": [0, 1],
    "The Plaza Rancho Bernardo": [0, 1],
    "Franklin Galleria": [-1, 0, 1],
    "50th and France": [-1, 0, 1],
    "908 Main": [0, 1, 2],
    "Wintergreen Plaza": [0, 1],
    "Kent State University Library": [0, 1, 2, 3, 4, 6, 7, 8, 10, 11],
    "Bowman Hall": [0, 1, 2],
    "BGSU Fine Arts Center": [0, 1],
    "BGSU Health and Human Services": [-1, 0, 1],  # upstairs departments came in with batch 25
    "UCHealth Memorial Hospital North": [-1, 1, 2, 3, 4],
    "Hilldale": [-1, 0, 1],
    "La Encantada": [0, 1],
    "La Cima Mall": [0, 1, 2],
}
# Already listed; this batch adds each one's second building.
UPDATED = {"Hilldale", "La Encantada", "La Cima Mall"}
# Left out: OpenStreetMap edits to these venues, or to things sharing their cells, cite a floor plan, the venue's own
# map or directory, an emergency or evacuation map, a leasing brochure, Google Maps, or proprietary Lyft or Nearmap imagery.
LEFT_OUT = {"Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center",
            "Nittany Mall", "Galleria Mall Henderson", "Stanley Marketplace", "J. Wayne Reitz Union",
            "Kaiser Permanente Santa Clara Medical Center", "AdventHealth Castle Rock Hospital",
            "Malcolm Grow Medical Clinics and Surgery Center", "Hyatt Regency Minneapolis", "LaSalle Plaza",
            "The Crossings", "LAX Rental Car Center", "Overstreet Mall", "Orange Villa Shopping Center",
            "Domino's Farms"}
# Village Square at Cross Keys and Foothill Village were left out here too, for a Lyft edit to a parking garage beside
# each. Batch 20 checked those edits (roads only, nothing indoors) and added both.


class BatchNineteenTests(unittest.TestCase):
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

    def test_every_building_draws_its_own_plan(self):
        """At least 8 named places on floors inside each outline, and two outlines where a building was added."""
        for name in EXPECTED:
            counts = [sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                      for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(counts), 2 if name in UPDATED else 1, name)
            self.assertGreaterEqual(min(counts), 8, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())


if __name__ == "__main__":
    unittest.main()
