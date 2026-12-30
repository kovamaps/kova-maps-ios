"""Floor and cell checks for the seventeenth US expansion."""
import json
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

    def test_newport_garages_have_no_google_floor_counts(self):
        garages = {("way", 27110670), ("way", 331072219), ("way", 403420233)}
        self.assertLessEqual(garages, set(fetch_indoor_venues.DROPPED_TAGS))
        ring = [{"lat": 40.7, "lon": -74.0}, {"lat": 40.7, "lon": -74.1}, {"lat": 40.8, "lon": -74.1}, {"lat": 40.7, "lon": -74.0}]
        tags = {"name": "Garage", "amenity": "parking", "parking": "multi-storey", "building": "yes", "building:levels": "6"}
        for kind, number in garages:  # a rebuild from OSM leaves the count out
            self.assertEqual(fetch_indoor_venues.compact({"type": kind, "id": number, "tags": tags, "geometry": ring})["tags"],
                             {k: v for k, v in tags.items() if k != "building:levels"})
        other = fetch_indoor_venues.compact({"type": "way", "id": 1, "tags": tags, "geometry": ring})
        self.assertEqual(other["tags"]["building:levels"], "6")
        root = pathlib.Path(__file__).resolve().parents[1]
        for folder in ("IndoorCells", "Waypoint/Resources/IndoorVenues"):  # and so do the built cells
            found = set()
            for name in ("indoor_6787_-12340.json", "indoor_6788_-12340.json"):
                for e in json.loads((root / folder / name).read_text())["elements"]:
                    if (e["type"], e["id"]) in garages:
                        found.add((e["type"], e["id"]))
                        self.assertNotIn("building:levels", e["tags"], (folder, name, e["id"]))
            self.assertEqual(found, garages, folder)

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())


if __name__ == "__main__":
    unittest.main()
