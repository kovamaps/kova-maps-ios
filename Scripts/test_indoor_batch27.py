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
from test_indoor_batch25 import LEFT_OUT
from test_indoor_batch26 import LEFT_OUT_26, malformed

LEHIGH = (6768, -12563)
EXPECTED = {
    "Ruffin Village": [1],
    "Flagler Park Plaza": [0],
    "Henderson Multigenerational Center": [1, 2, 3],
    "Getty Villa": [0, 1],
    "Centre Church": [-1, 0, 1],
    "Warren M. Lee Center for the Fine Arts": [0],
    "Brentwood Library": [0],
    "Engineering and Computer Science West": [0],
}
# Looked at for this batch and left out; the reasons are on #182.
LEFT_OUT_27 = {"Discovery Park", "Reiss Science Building", "Springfield City Hall", "Westminster Campus", "Exploratory Hall", "Writer Square", "Phoenix Center II",
               "Avery Hall", "Baltimore Museum of Art", "Normandale Community College"}


def points(*ring):
    """A ring in units of about 1 cm."""
    return [{"lat": 40 + y / 1e7, "lon": -75 + x / 1e7} for x, y in ring]


def area(ring):
    """What a closed outline encloses, in square metres."""
    a0 = ring[0]
    return abs(sum((a["lon"] - a0["lon"]) * (b["lat"] - a0["lat"]) - (b["lon"] - a0["lon"]) * (a["lat"] - a0["lat"])
                   for a, b in zip(ring, ring[1:]))) / 2 * 111_320 ** 2 * math.cos(math.radians(a0["lat"]))


class BatchTwentySevenTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {tuple(rc) for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)
        cls.elements = {(e["type"], e["id"]): e for cell in cls.cells.values() for e in cell["elements"]}

    def places(self, venue):
        return [e for o in self.bundle.outlines if o.name == venue for e in o.contents
                if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"])]

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in self.areas}, EXPECTED)

    def test_every_venue_draws_its_own_plan(self):
        for name in EXPECTED:
            self.assertEqual(len([o for o in self.bundle.outlines if o.name == name]), 1, name)
            self.assertGreaterEqual(len([e for e in self.places(name) if e["tags"].get("name")]), 10, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual((LEFT_OUT | LEFT_OUT_26 | LEFT_OUT_27) & {*fv.MALLS, *fv.STATIONS, *fv.HALLS}, set())

    def test_open_air_sites_have_their_buildings(self):
        """The rest of Flagler Park's and Ruffin Village's buildings are businesses with names of their own."""
        found = {e["id"] for e in self.elements.values() if fv.is_site_building(e)}
        self.assertLessEqual({31802128, 921827423, 279427548, 645106605, 645106609, 1347162737}, found)

    def test_closed_chains_are_left_out(self):
        self.assertEqual({e["tags"].get("name") for e in self.elements.values()} & {"Party City", "Buybuy Baby"}, set())

    def test_no_outline_is_malformed(self):
        bad = {key for key, e in self.elements.items()
               for points in ([e["geometry"]] if e["type"] == "way" else [m["geometry"] for m in e.get("members", [])])
               if malformed(points)}
        self.assertEqual(bad, set())

    def test_new_cells_agree_with_their_neighbours(self):
        """The app keeps the first copy it loads, so an object must be the same in every cell that holds it."""
        for row, col in {*self.keys, LEHIGH}:
            around = {(row + a, col + b) for a in (-1, 0, 1) for b in (-1, 0, 1)} - {(row, col)}
            own = {(e["type"], e["id"]): e for e in indoor_enrich.load({(row, col)})[row, col]["elements"]}
            for rc, other in indoor_enrich.load({k for k in around if (fv.OUT / f"indoor_{k[0]}_{k[1]}.json").exists()}).items():
                self.assertEqual([k for e in other["elements"] if (k := (e["type"], e["id"])) in own and own[k] != e], [], f"{row}_{col} and {rc}")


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
