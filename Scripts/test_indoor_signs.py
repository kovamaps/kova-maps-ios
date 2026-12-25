"""Tests for indoor_signs: floor signs and venue outlines put into cells already built."""
import copy, json, pathlib, sys, unittest
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv
import indoor_signs


def node(oid, **tags):
    return {"type": "node", "id": oid, "lat": 40.75, "lon": -73.99, "tags": tags}


class IndoorSignsTests(unittest.TestCase):
    def test_a_sign_is_added_only_where_the_floor_still_matches(self):
        cells = {(6791, -12333): [node(1, shop="yes", level="1"), node(2, shop="yes", level="1"), node(3, shop="yes", level="0")]}
        answer = [node(1, level="1", **{"level:ref": "2"}), node(2, level="2", **{"level:ref": "3"})]
        self.assertEqual(indoor_signs.apply(cells, answer), ({(6791, -12333)}, 1))
        self.assertEqual([e["tags"].get("level:ref") for e in cells[(6791, -12333)]], ["2", None, None])
        self.assertEqual(indoor_signs.apply(cells, answer), (set(), 0), "running it again changes nothing")

    def test_an_outline_replaces_its_old_copy_in_the_cells_it_touches(self):
        key = ("way", 264667030)
        (lat, lon), tags = fv.VENUE_OUTLINES[key]
        ring = [{"lat": lat + a, "lon": lon + b} for a, b in ((0, 0), (0, 1e-3), (1e-3, 1e-3), (0, 0))]
        way = {"type": "way", "id": key[1], "tags": {"building": "commercial", "name": "James A. Farley Building"}, "geometry": ring}
        here, far = fv.cell(lat, lon), (0, 0)
        cells = {here: [copy.deepcopy(way), node(1, shop="yes", level="0")], far: []}
        changed, _ = indoor_signs.apply(cells, [way])
        self.assertEqual(changed, {here})
        outline = [e for e in cells[here] if e["id"] == key[1]]
        self.assertEqual([e["tags"] for e in outline], [tags])
        self.assertEqual(indoor_signs.apply(cells, [way])[0], set())

    def test_the_query_asks_for_an_outline_only_in_its_own_box(self):
        (lat, lon), _ = fv.VENUE_OUTLINES[("way", 264667030)]
        self.assertIn("way(264667030);", fv.query((lat - .01, lon - .01, lat + .01, lon + .01)))
        self.assertNotIn("way(264667030);", fv.query((0, 0, 1, 1)))

    def test_built_cells_carry_the_outlines(self):
        for (kind, oid), ((lat, lon), tags) in fv.VENUE_OUTLINES.items():
            row, col = fv.cell(lat, lon)
            held = json.loads((fv.OUT / f"indoor_{row}_{col}.json").read_text())["elements"]
            self.assertTrue(any((e["type"], e["id"]) == (kind, oid) and tags.items() <= e["tags"].items() for e in held), tags["name"])


if __name__ == "__main__":
    unittest.main()
