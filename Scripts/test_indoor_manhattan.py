"""Offline checks of the Delancey Street–Essex Street cell documented in docs/INDOOR.md."""
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
CELL = "indoor_6786_-12332.json"
OUTLINE = 812691071  # building=train_station: the venue the app draws the plan in
AREAS = {514021982: "-1", 514021979: "-2"}


def inside(point, ring):
    """Even-odd test, as IndoorViewModel.contains does it."""
    y, x = point
    hit = False
    for a, b in zip(ring, ring[1:]):
        (y1, x1), (y2, x2) = (a["lat"], a["lon"]), (b["lat"], b["lon"])
        if (y1 > y) != (y2 > y) and x < (x2 - x1) * (y - y1) / (y2 - y1) + x1:
            hit = not hit
    return hit


class DelanceyEssexTests(unittest.TestCase):
    def setUp(self):
        source = (ROOT / "IndoorCells" / CELL).read_bytes()
        self.assertEqual(source, (ROOT / "Waypoint/Resources/IndoorVenues" / CELL).read_bytes(),
                         "the bundled copy is the importer's cell, byte for byte")
        self.data = json.loads(source)
        self.ways = {e["id"]: e for e in self.data["elements"] if e["type"] == "way"}

    def test_cell_is_a_complete_importer_cell(self):
        self.assertEqual(self.data["generator"], "Scripts/fetch_indoor_venues.py")
        self.assertIs(self.data["landside"], True)
        self.assertNotIn("remark", self.data)

    def test_station_outline_holds_both_floors(self):
        outline = self.ways[OUTLINE]
        self.assertEqual(outline["tags"]["building"], "train_station")
        ring = outline["geometry"]
        self.assertEqual(ring[0], ring[-1])
        for way_id, level in AREAS.items():
            with self.subTest(way_id=way_id):
                area = self.ways[way_id]
                self.assertEqual(area["tags"]["indoor"], "area")
                self.assertEqual(area["tags"]["level"], level)
                points = area["geometry"]
                self.assertEqual(points[0], points[-1])
                self.assertGreaterEqual(len({(p["lat"], p["lon"]) for p in points}), 3)
                # The app places a feature by its centre (IndoorViewModel.isInside); the corners
                # share the outline's nodes.
                centre = (sum(p["lat"] for p in points[:-1]) / (len(points) - 1),
                          sum(p["lon"] for p in points[:-1]) / (len(points) - 1))
                self.assertTrue(inside(centre, ring), centre)


if __name__ == "__main__":
    unittest.main()
