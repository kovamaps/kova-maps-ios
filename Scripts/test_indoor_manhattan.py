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


class OutlineLessComplexTests(unittest.TestCase):
    """#84: the inventory sees the platform complexes the app makes (IndoorViewModel.subwayComplexes)."""

    def test_canal_and_lexington_are_platform_complexes(self):
        import sys
        sys.path.insert(0, str(ROOT / "Scripts"))
        import indoor_inventory as ii
        report, _ = ii.inventory()
        by_name = {v["name"]: v for v in report}
        for name, floors, platforms in (("Canal Street", [-3.0, -2.0, -1.0], 7),
                                        ("Lexington Avenue–59th Street", [-4.0, -2.0, -1.0], 5)):
            with self.subTest(name=name):
                (complex_,) = by_name[name]["complexes"]
                self.assertEqual(complex_["floors"], floors)
                self.assertEqual(complex_["platforms"], platforms)
                self.assertEqual(complex_["unnamed_floors"], [])
                self.assertNotIn((name, "outline"), ii.KNOWN_GAPS)
        # A station with its own outline gets no made-up complex.
        self.assertEqual(by_name["Delancey Street–Essex Street"]["complexes"], [])

    def test_53rd_street_platform_stays_out_of_59th(self):
        import sys
        sys.path.insert(0, str(ROOT / "Scripts"))
        import indoor_inventory as ii
        els = json.loads((ROOT / "IndoorCells/indoor_6793_-12328.json").read_text())["elements"]
        (group,) = ii.subway_complexes(els)
        self.assertNotIn(907542974, {el["id"] for el in group})


def _rect(id_, level, east, north, width=10, length=120):
    """A closed platform way, `width` x `length` metres (length eastward), south-west corner
    `east`/`north` metres from a fixed point."""
    lat0, lon0 = 40.75, -73.98
    m_lat, m_lon = 111_320.0, 111_320.0 * math.cos(math.radians(lat0))
    corners = [(0, 0), (length, 0), (length, width), (0, width), (0, 0)]
    return {"type": "way", "id": id_, "tags": {"indoor": "area", "railway": "platform", "level": str(level), "name": f"P{id_}"},
            "geometry": [{"lat": lat0 + (north + n) / m_lat, "lon": lon0 + (east + e) / m_lon} for e, n in corners]}


def _ring(el):
    return [(p["lat"], p["lon"]) for p in el["geometry"]]


class ComplexGroupingTests(unittest.TestCase):
    """Review of #110: grouping is order-independent and matches IndoorViewModel.subwayComplexes."""

    @classmethod
    def setUpClass(cls):
        import sys
        sys.path.insert(0, str(ROOT / "Scripts"))
        import indoor_inventory
        cls.ii = indoor_inventory

    def long_and_short(self):
        return [_rect(1, -1, 0, 0, length=300), _rect(2, -2, 140, 70, length=20),
                _rect(3, -2, 140, 90, length=20), _rect(4, -1, 0, -20, length=300)]

    def test_reversed_and_shuffled_order(self):
        import random
        base = self.long_and_short()
        orders = [base, list(reversed(base))]
        rng = random.Random(84)
        for _ in range(8):
            order = base[:]
            rng.shuffle(order)
            orders.append(order)
        for order in orders:
            with self.subTest(order=[el["id"] for el in order]):
                (group,) = self.ii.subway_complexes(order)
                self.assertEqual({el["id"] for el in group}, {1, 2, 3, 4})

    def test_distance_is_symmetric_and_crossing_edges_are_zero(self):
        long, short = _ring(_rect(1, -1, 0, 0, length=300)), _ring(_rect(2, -2, 140, 70, length=20))
        self.assertAlmostEqual(self.ii.polygon_metres(long, short), self.ii.polygon_metres(short, long))
        self.assertAlmostEqual(self.ii.polygon_metres(long, short), 60, delta=1)
        across = _ring(_rect(3, -2, 140, -50, width=110, length=10))
        self.assertEqual(self.ii.polygon_metres(long, across), 0)
        self.assertEqual(self.ii.polygon_metres(across, long), 0)
        # Collinear but apart: not touching.
        self.assertAlmostEqual(self.ii.polygon_metres(_ring(_rect(5, -1, 0, 0, length=10)), _ring(_rect(6, -1, 50, 0, length=10))),
                               40, delta=1)

    def test_intersecting_platforms_group(self):
        platforms = [_rect(1, -1, 0, 0, length=200), _rect(2, -2, 90, -50, width=110, length=10),
                     _rect(3, -1, 0, 30, length=200), _rect(4, -2, 120, -50, width=110, length=10)]
        self.assertEqual(len(self.ii.subway_complexes(platforms)), 1)
        self.assertEqual(len(self.ii.subway_complexes(list(reversed(platforms)))), 1)

    def test_an_unrelated_outline_does_not_stop_a_complex(self):
        far = _ring(_rect(99, 0, 2000, 0, width=80))
        self.assertEqual(len(self.ii.subway_complexes(self.long_and_short(), [far])), 1)

    def test_platforms_touching_a_real_outline_are_its_own(self):
        terminal = _ring(_rect(99, 0, -50, -40, width=160, length=100))
        self.assertEqual(self.ii.subway_complexes(self.long_and_short(), [terminal]), [])

    def test_separate_nearby_stations_do_not_merge(self):
        # 57th Street–7th Avenue and 7th Avenue: 147 m apart, two stations.
        import indoor_prune
        els = json.loads((ROOT / "IndoorCells/indoor_6794_-12331.json").read_text())["elements"]
        rings = [r for el in els if self.ii.classify(el) == "footprint" for r in indoor_prune.outline_rings(el) if len(r) >= 3]
        # Columbus Circle's platforms touch its outline; these two stations are no complex either.
        self.assertEqual(self.ii.subway_complexes(els, rings), [])
        grouped = {el["tags"].get("name") for g in self.ii.subway_complexes(els) for el in g}
        self.assertFalse(grouped & {"57th Street-7th Avenue", "7th Avenue"})
