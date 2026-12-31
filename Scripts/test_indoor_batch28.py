"""Floor, outline and cell checks for the twenty-eighth US expansion, and narrow shapes in the importer."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv
from test_indoor_batch26 import malformed
from test_indoor_batch27 import area, points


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
