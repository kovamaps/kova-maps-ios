"""Offline regressions for the three station complexes documented in docs/INDOOR.md."""
import json
import math
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ManhattanStationTests(unittest.TestCase):
    def cell(self, key):
        name = f"indoor_{key}.json"
        source = (ROOT / "IndoorCells" / name).read_bytes()
        self.assertEqual(source, (ROOT / "Waypoint/Resources/IndoorVenues" / name).read_bytes())
        return {e["id"]: e for e in json.loads(source)["elements"] if e["type"] == "way"}

    def check_platforms(self, key, levels):
        ways = self.cell(key)
        for way_id, level in levels.items():
            with self.subTest(way_id=way_id):
                way = ways[way_id]
                self.assertEqual(way["tags"]["indoor"], "area")
                self.assertEqual(way["tags"]["level"], str(level))
                ring = way["geometry"]
                self.assertEqual(ring[0], ring[-1])
                points = {(p["lat"], p["lon"]) for p in ring}
                self.assertGreaterEqual(len(points), 3)
                # The venue's cell carries the whole way (the build keeps every element touching
                # the cell plus its margin); any other bundled cell it reaches holds the same copy.
                cells = {(math.floor(y / 0.006), math.floor(x / 0.006)) for y, x in points}
                for row, col in cells:
                    if (ROOT / "IndoorCells" / f"indoor_{row}_{col}.json").exists():
                        self.assertEqual(self.cell(f"{row}_{col}")[way_id], way)

    def test_canal(self):
        self.check_platforms("6786_-12334", dict(enumerate([-1, -3, -3, -1, -1, -2, -2], 905665582)))

    def test_delancey_essex(self):
        self.check_platforms("6786_-12332", {514021979: -2, 514021982: -1})

    def test_lexington_including_crossing_platforms(self):
        self.check_platforms("6793_-12328", dict(enumerate([-4, -1, -4, -1, -2], 907507583)))

    def test_lexington_west_cell_is_not_a_partial_extract(self):
        # The crossing platforms reach ~30 m into 6793_-12329, and 6793_-12328 already holds them
        # whole. A built cell is final for the app (IndoorMapService.isBuilt), so a four-way extract
        # there would hide the rest of that cell (5th Avenue–59th Street, its shops) from R2 and Overpass.
        for folder in ("IndoorCells", "Waypoint/Resources/IndoorVenues"):
            self.assertFalse((ROOT / folder / "indoor_6793_-12329.json").exists(), folder)
