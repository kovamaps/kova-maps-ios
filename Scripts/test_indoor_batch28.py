"""Floor, outline and cell checks for the twenty-eighth US expansion, and narrow shapes in the importer."""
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
from test_indoor_batch27 import LEFT_OUT_27, area, points

EXPECTED = {
    "Braille Institute": [0],
    "DTCC Wynn Student Services Center": [0, 1],
    "Wyndham Grand Pittsburgh Downtown": [0, 1],
    "Shedd Aquarium": [-1, 0, 1],
    "Anthem Community Church": [1],
    "Lynchburg City Hall": [0, 1, 2, 3],
    "Kirner-Johnson Building": [0, 1],
    "Cigar Factory": [0, 1],
    "Downtown Crown": [0],
    "Royal Plaza": [0],
    "Pilgrim Shopping Plaza": [0],
    "Granite Hill Shoppes": [1, 2],
}
# Looked at for this batch and left out; the reasons are on #182.
LEFT_OUT_28 = {"Trinity Lutheran Church", "The Westin San Antonio North", "Jerry's Home Improvement", "Marriott Marquis Chicago",
               "UNH Memorial Union", "Holiday Inn University Plaza", "Sheraton Kansas City Hotel at Crown Center", "Armory Square",
               "North Point High School", "Auburn Career Center", "Raven Knob Program Center"}


class BatchTwentyEightTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {tuple(rc) for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)
        cls.elements = {(e["type"], e["id"]): e for cell in cls.cells.values() for e in cell["elements"]}

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in self.areas}, EXPECTED)

    def test_every_venue_draws_its_own_plan(self):
        for name in EXPECTED:
            outlines = [o for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(outlines), 1, name)
            named = [e for e in outlines[0].contents if e["tags"].get("name") and indoor_prune.named_place(e)
                     and indoor_inventory.floors(e["tags"])]
            self.assertGreaterEqual(len(named), 10, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual((LEFT_OUT | LEFT_OUT_26 | LEFT_OUT_27 | LEFT_OUT_28) & {*fv.MALLS, *fv.STATIONS, *fv.HALLS}, set())

    def test_left_out_neighbours_are_not_in_the_cells(self):
        self.assertEqual(set(self.elements) & fv.LEFT_OUT, set())

    def test_la_fitness_is_one_of_downtown_crowns_buildings(self):
        """It is mapped as a relation with no floor, and was missing from the plan."""
        self.assertTrue(fv.is_site_building(self.elements["relation", 17072323]))

    def test_no_outline_is_malformed(self):
        bad = {key for key, e in self.elements.items()
               for ring in ([e["geometry"]] if e["type"] == "way" else [m["geometry"] for m in e.get("members", [])])
               if malformed(ring)}
        self.assertEqual(bad, set())

    def test_new_cells_agree_with_their_neighbours(self):
        """The app keeps the first copy it loads, so an object must be the same in every cell that holds it."""
        for row, col in self.keys:
            around = {(row + a, col + b) for a in (-1, 0, 1) for b in (-1, 0, 1)} - {(row, col)}
            own = {(e["type"], e["id"]): e for e in self.cells[row, col]["elements"]}
            for rc, other in indoor_enrich.load({k for k in around if (fv.OUT / f"indoor_{k[0]}_{k[1]}.json").exists()}).items():
                self.assertEqual([k for e in other["elements"] if (k := (e["type"], e["id"])) in own and own[k] != e], [], f"{row}_{col} and {rc}")


class NarrowShapeTests(unittest.TestCase):
    # 17 cm by 10 m: six decimals put its long sides 10 cm apart.
    STRIP = [(106, 0), (123, 0), (123, 900), (106, 900), (106, 0)]

    def test_a_narrow_shape_keeps_its_size(self):
        """A rectangle of 1.7 m² came back at half that, with nothing said (review of #234)."""
        strip = points(*self.STRIP)
        self.assertLess(area(fv.rounded(strip)), area(strip) * 0.8)
        for out in (fv.mended(strip), fv.stored(strip)):
            self.assertAlmostEqual(area(out), area(strip), delta=area(strip) * 0.05)
            self.assertFalse(malformed(out))

    def test_a_relations_narrow_outline_keeps_its_size(self):
        strip = points(*self.STRIP)
        out = fv.compact({"type": "relation", "id": 1, "tags": {"type": "multipolygon", "indoor": "room", "level": "0", "name": "Closet"},
                          "members": [{"type": "way", "role": "outer", "geometry": strip}]})
        self.assertAlmostEqual(area(out["members"][0]["geometry"]), area(strip), delta=area(strip) * 0.05)

    def test_ordinary_shapes_are_still_rounded(self):
        room = points((3, 3), (1003, 3), (1003, 1003), (3, 1003), (3, 3))
        self.assertEqual(fv.mended(room), fv.rounded(room))
        line = points((0, 0), (17, 900))
        self.assertEqual(fv.stored(line), fv.rounded(line))


if __name__ == "__main__":
    unittest.main()
