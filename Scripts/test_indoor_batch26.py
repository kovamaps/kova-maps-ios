"""Floor, outline and cell checks for the twenty-sixth US expansion, and its repairs (#218, #224, #225)."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv
import indoor_enrich
import indoor_inventory
import indoor_prune
from test_indoor_batch25 import LEFT_OUT

EXPECTED = {
    "Boulevard Shops": [0],
    "Shoppes at Questover": [0],
    "Stratham Plaza": [0],
    "The Marketplace": [0],
    "Magnolia Shopping Center": [0],
    "Turnpike Shopping Center": [0],
    "Prince Frederick Shopping Center": [0],
    "Emory Walk Shopping Center": [0],
    "Life Science Building": [0, 4],
    "Psychology Building": [0, 1, 2, 3],
}
# Every cell this batch adds or rebuilds: the venues', Lehigh's, Tarrant's and Bowling Green's three.
REBUILT = {(6768, -12563), (5439, -16179), (6896, -13941), (6896, -13940), (6896, -13939)}
# Looked at for this batch and left out; the reasons are on #182.
LEFT_OUT_26 = {"Riverwalk Plaza", "Tanglewood Commons", "Alhambra Place", "Hollister Village Retail Plaza", "Pinecrest Plaza",
               "Eureka East", "Bixby Village Plaza", "The Vineyard Shopping Center",
               "Overman Hall", "White Hall", "Mathematics and Computer Science", "Carlen Plaza", "Orange Tree Plaza"}


def malformed(points):
    """Whether a closed outline touches or crosses itself, or has no inside."""
    ring = fv.whole(points, 7)
    return points[0] == points[-1] and (len(ring) < 4 or bool(fv.self_contacts(ring)))


class BatchTwentySixTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {tuple(rc) for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)
        cls.changed = indoor_enrich.load(cls.keys | REBUILT)
        cls.elements = {(e["type"], e["id"]): e for cell in cls.changed.values() for e in cell["elements"]}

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
            self.assertGreaterEqual(len(self.places(name)), 10, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual((LEFT_OUT | LEFT_OUT_26) & {*fv.MALLS, *fv.STATIONS, *fv.HALLS}, set())

    def test_open_air_sites_have_their_buildings(self):
        """The Marketplace's third building is a restaurant with its own name, and Turnpike's eighth is Vons."""
        found = {e["id"] for cell in self.cells.values() for e in cell["elements"] if fv.is_site_building(e)}
        self.assertLessEqual({430541367, 430541432, 430541453, 421580310, 421580311, 421580511, 362331348, 205774894, 205774895,
                              133530470, 133530475, 622589926, 131525341, 131525342, 623186890, 623189267, 623191540, 623195780,
                              662532839}, found)
        self.assertEqual(self.elements["way", 205774893]["tags"]["name"], "Dish N Dash")
        self.assertEqual(self.elements["way", 131525336]["tags"]["name"], "Vons")

    def test_room_513_is_with_the_fifth_floors_rooms(self):
        """Life Science's rooms are numbered by floor: 1xx on 0 and 5xx on 4. OpenStreetMap has one 513 on 3."""
        rooms = {e["tags"]["ref"]: e["tags"]["level"] for e in self.places("Life Science Building") if "ref" in e["tags"]}
        self.assertEqual({r: l for r, l in rooms.items() if l != {"1": "0", "5": "4"}[r[0]]}, {})
        self.assertEqual(self.elements["node", 4003375295]["tags"]["level"], "4")

    def test_no_outline_is_malformed(self):
        """Lehigh's room and eight walls and Tarrant's corridor were (#224). Relations are checked too."""
        bad = {key for key, e in self.elements.items()
               for points in ([e["geometry"]] if e["type"] == "way" else [m["geometry"] for m in e.get("members", [])])
               if malformed(points)}
        self.assertEqual(bad, set())

    def test_the_repaired_shapes_are_all_there(self):
        for way in (1484468561, 1349033281, 1349035132, 1349035133, 1430814054, 1431897870, 1432654577, 1432763970, 1432767495):
            points = self.elements["way", way]["geometry"]
            self.assertEqual(points[0], points[-1], way)
        self.assertEqual(len(self.elements["way", 1392828431]["geometry"]), 2, "a line drawn out and back is a line")

    def test_rebuilt_cells_agree_with_their_neighbours(self):
        """The app keeps the first copy it loads, so an object must be the same in every cell that holds it (#225)."""
        around = {(r + a, c + b) for r, c in self.changed for a in (-1, 0, 1) for b in (-1, 0, 1)}
        neighbours = indoor_enrich.load({rc for rc in around if (fv.OUT / f"indoor_{rc[0]}_{rc[1]}.json").exists()})
        for (row, col), cell in self.changed.items():
            own = {(e["type"], e["id"]): e for e in cell["elements"]}
            for (r, c), other in neighbours.items():
                if (r, c) != (row, col) and abs(r - row) <= 1 and abs(c - col) <= 1:
                    self.assertEqual([k for e in other["elements"] if (k := (e["type"], e["id"])) in own and own[k] != e], [],
                                     f"{row}_{col} and {r}_{c}")


class MendedOutlineTests(unittest.TestCase):
    """`mended` on small shapes, in units of about 1 cm."""

    def mend(self, *ring):
        points = [{"lat": 40 + y / 1e7, "lon": -75 + x / 1e7} for x, y in ring]
        out = fv.mended(points)
        return points, [(round((p["lon"] + 75) * 1e7), round((p["lat"] - 40) * 1e7)) for p in out]

    def test_a_sound_outline_is_only_rounded(self):
        points, _ = self.mend((0, 0), (1000, 0), (1000, 1000), (0, 1000), (0, 0))
        self.assertEqual(fv.mended(points), fv.rounded(points))

    def test_a_thin_wall_keeps_its_own_precision(self):
        """4 cm thick: rounding to 10 cm folds it."""
        ring = [(1, 1), (1002, 1), (1002, 4), (1, 4), (1, 1)]
        self.assertEqual(self.mend(*ring)[1], ring)

    def test_a_corner_visited_twice_is_moved_apart(self):
        ring = [(0, 0), (500, 500), (1000, 0), (1000, 1000), (500, 500), (0, 1000), (0, 0)]
        _, out = self.mend(*ring)
        self.assertEqual(fv.self_contacts(out), set())
        self.assertEqual(len(out), len(ring))
        self.assertLessEqual(max(max(abs(a[0] - b[0]), abs(a[1] - b[1])) for a, b in zip(ring, out)), fv.MEND_REACH)

    def test_a_stretch_traced_the_wrong_way_round_is_turned(self):
        _, out = self.mend((0, 0), (1000, 1000), (1000, 0), (0, 1000), (0, 0))
        self.assertEqual(fv.self_contacts(out), set())
        self.assertEqual(set(out), {(0, 0), (1000, 1000), (1000, 0), (0, 1000)})

    def test_a_line_out_and_back_is_a_line(self):
        _, out = self.mend((0, 0), (1000, 500), (0, 0))
        self.assertEqual(out, [(0, 0), (1000, 500)])

    def test_contacts(self):
        self.assertEqual(fv.self_contacts([(0, 0), (10, 0), (10, 10), (0, 10), (0, 0)]), set())
        self.assertIn((0, 1), fv.self_contacts([(0, 0), (10, 0), (5, 0), (5, 10), (0, 0)]), "turns straight back")


if __name__ == "__main__":
    unittest.main()
