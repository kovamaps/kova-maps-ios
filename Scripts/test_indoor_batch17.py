"""Floor and cell checks for the seventeenth US expansion."""
import pathlib
import re
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "Newport Centre": [0, 1, 2, 3],
    "Woodbridge Center": [0, 1],
    "Cielo Vista Mall": [0, 1],
    "Milwaukee Public Market": [0],
    "Shops at Canal Place": [0, 1, 2],
    "Little Tokyo Galleria": [1, 2, 3],
    "Far East Plaza": [0, 1],
    "Pier 39": [0, 1, 2],
    "Mockingbird Commons": [0, 1],
    "Pioneer Place": [-1, 0, 1, 2, 3],
    "Atlantic Times Square": [0, 1],
    "Manono Street Marketplace": [0, 1],
    "The Shops at Charleston Place": [0, 1, 2, 3],
    "Coors Field": [0, 1, 2],
    "ArtsQuest Center at SteelStacks": [0, 1, 2],
}
# Left out: OpenStreetMap edits to these venues cite their own floor plan, map, directory or website (Kent Station
# shares its cell with a building drawn from a floor plan), or an emergency map. Grand Central stays listed
# but isn't updated: one edit there cites the terminal's own map.
LEFT_OUT = {"Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center",
            "Nittany Mall", "Galleria Mall Henderson", "Stanley Marketplace", "Kent Station", "Santana Row", "Legacy West",
            "The Point", "Metlox", "Promenade on the Peninsula", "The Village at Totem Lake", "The Landing"}


class BatchSeventeenTests(unittest.TestCase):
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

    def test_coors_field_has_no_twentieth_floor(self):
        levels = [e["tags"].get("level") for cell in self.cells.values() for e in cell["elements"]
                  if (e["type"], e["id"]) == ("node", 6150664643)]
        self.assertTrue(levels)
        self.assertEqual(set(levels), {"0"})

    def test_newport_centre_point_is_on_the_mall(self):
        swift = (pathlib.Path(__file__).resolve().parents[1] / "Waypoint/Models/KnownVenue.swift").read_text()
        lat, lon = map(float, re.search(
            r'name: "Newport Centre".*?latitude: ([-\d.]+), longitude: ([-\d.]+)', swift, re.S).groups())
        south, west, north, east = fetch_indoor_venues.MALLS["Newport Centre"]
        self.assertTrue(south < lat < north and west < lon < east, (lat, lon))

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())


if __name__ == "__main__":
    unittest.main()
