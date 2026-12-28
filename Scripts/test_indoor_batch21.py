"""Floor and cell checks for the twenty-first US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "5th Street Public Market": [0, 1],
    "Lexington Market": [0, 1],
    "The Boulevard Staten Island": [0, 1],
    "Bell Tower Plaza": [0, 1],
    "Powers Ferry Center": [1, 2],
    "Murrayhill Marketplace": [0, 1, 2],
    "The Bloc": [-1, 0, 1],
    "Fremont Town Center": [0, 1],
    "4820 University Drive": [0, 1],
    "South Shore Commons": [0, 1],
    "900 Hylan Boulevard": [0, 1],
    "5850 Eubank": [0, 1],
    "Broadway Alley Building": [0, 1],
    "660 9th Street North": [0, 1, 2],
    "Stow Country Plaza": [1, 2],
    "Cedar Hills Crossing": [0, 1],
    "Meridian Pavilion": [0, 1, 2],
    "Goodlette Medical Park": [0, 1],
    "Fifty West Fairfax": [0, 1],
    "Research One": [0, 1, 2],
}
# Left out for their sources (a floor plan, a mall or campus map or directory, an emergency map), or for a broken shape
# in their cell (Plaza Walk and Moorings Professional Building share one). The Garage has a floor taken from its
# landlord's directory. Trolley Square and Vancouver Mall have shop floors taken from "websites", and wait for a decision.
LEFT_OUT = {"Domino's Farms", "Vintage Faire Mall", "Spokane Valley Mall", "NorthTown Mall", "Mid Rivers Mall",
            "The Outlet Shoppes at Laredo", "The Avenues", "Vancouver Mall", "The Oaks Mall", "Plaza Mercado",
            "Paseo de Luz Shops", "CityScape", "Moench Hall", "Hitt Hall", "Moorings Professional Building", "Plaza Walk",
            "The Garage", "The Garage Harvard Square", "Trolley Square"}
# Parking garages by Newport Centre whose floor counts came from Google imagery (batch 17).
NEWPORT_GARAGES = {27110670, 331072219, 403420233}


class BatchTwentyOneTests(unittest.TestCase):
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
