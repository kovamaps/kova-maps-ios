"""Floor, outline and cell checks for the twenty-seventh US expansion, and its importer repairs."""
import math
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv
import indoor_enrich
import indoor_inventory
import indoor_prune
from test_indoor_batch26 import malformed

LEHIGH = (6768, -12563)


def points(*ring):
    """A ring in units of about 1 cm."""
    return [{"lat": 40 + y / 1e7, "lon": -75 + x / 1e7} for x, y in ring]


def area(ring):
    """What a closed outline encloses, in square metres."""
    a0 = ring[0]
    return abs(sum((a["lon"] - a0["lon"]) * (b["lat"] - a0["lat"]) - (b["lon"] - a0["lon"]) * (a["lat"] - a0["lat"])
                   for a, b in zip(ring, ring[1:]))) / 2 * 111_320 ** 2 * math.cos(math.radians(a0["lat"]))


class RepairTests(unittest.TestCase):
    SQUARE = [(0, 0), (1000, 0), (1000, 1000), (0, 1000)]

    def test_a_room_traced_twice_keeps_its_size(self):
        """It came back as a sliver of 0.14 m² (review of #226)."""
        once, twice = points(*self.SQUARE, (0, 0)), points(*self.SQUARE, *self.SQUARE, (0, 0))
        out = fv.mended(twice)
        self.assertEqual(len(out), 5)
        self.assertAlmostEqual(area(out), area(once), delta=0.5)
        self.assertFalse(malformed(out))

    def test_a_repair_never_flattens_a_shape(self):
        """Traced twice, but not from the same corner back to itself, so it can't simply be taken once."""
        ring = points(*self.SQUARE, (0, 0), (500, 0), *self.SQUARE[1:], (0, 0))
        try:
            self.assertGreater(area(fv.mended(ring)), area(points(*self.SQUARE, (0, 0))) * 0.8)
        except ValueError:
            pass  # refused, and reported by the importer

    def test_lehighs_walls_keep_the_loops_inside_them(self):
        """Postpass gives only the outside of a wall drawn as one line with loops in it (review of #226)."""
        cell = indoor_enrich.load({LEHIGH})[LEHIGH]
        walls = {e["id"]: e["geometry"] for e in cell["elements"] if e["type"] == "way" and e["id"] in fv.LOOPED_WALLS}
        for way, corners, size in ((1430814054, 366, 67.5), (1431897870, 45, 15.8), (1432654577, 35, 23.4), (1432763970, 70, 13.1)):
            self.assertEqual(len(walls[way]), corners, way)
            self.assertAlmostEqual(area(walls[way]), size, delta=1.5, msg=str(way))
            self.assertFalse(malformed(walls[way]), way)

    def test_loops_are_read_from_openstreetmap(self):
        way = 1431897870
        asked = []

        def read(i):
            asked.append(i)
            return [{"type": "node", "id": n, "lat": 40.0, "lon": -75 + n / 1e5} for n in (1, 2, 3)] + [
                {"type": "way", "id": i, "nodes": [1, 2, 3, 1]}]
        other = {"type": "way", "id": 5, "geometry": [{"lat": 1, "lon": 2}]}
        out = fv.restore_loops([{"type": "way", "id": way, "geometry": []}, dict(other)], read)
        self.assertEqual(asked, [way])
        self.assertEqual([p["lon"] for p in out[0]["geometry"]], [-74.99999, -74.99998, -74.99997, -74.99999])
        self.assertEqual(out[1], other)


if __name__ == "__main__":
    unittest.main()
