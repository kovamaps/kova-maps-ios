"""Tests for fetch_indoor_venues: LEVEL_FIXES, applied at fetch time and to built cells, English
names beside other scripts, and Postpass as a source."""
import json, pathlib, sys, unittest
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv


class LevelFixTests(unittest.TestCase):
    def test_inventory_bounds_match_the_app(self):
        from indoor_inventory import levels
        self.assertEqual(levels("nan;inf;1e20-1e20;201;-51;1 - -2"), [-2, -1, 0, 1])

    def test_compact_applies_fix(self):
        out = fv.compact({"type": "node", "id": 2412802669, "lat": 39.86, "lon": -104.67,
                          "tags": {"aeroway": "gate", "ref": "C31", "level": "2"}})
        self.assertEqual(out["tags"]["level"], "1")

    def test_apply_to_built_cells(self):
        els = [{"type": "node", "id": 13522893199, "tags": {"aeroway": "gate", "level": "0"}},
               {"type": "node", "id": 1, "tags": {"aeroway": "gate", "level": "0"}}]
        self.assertEqual(fv.apply_level_fixes(els), 1)
        self.assertEqual([e["tags"]["level"] for e in els], ["1", "0"])
        self.assertEqual(fv.apply_level_fixes(els), 0)

    def test_built_cells_carry_every_fix(self):
        for p in fv.OUT.glob("indoor_*.json"):
            for e in json.loads(p.read_text()).get("elements", []):
                fixed = fv.LEVEL_FIXES.get((e["type"], e["id"]))
                if fixed and "level" in e.get("tags", {}):
                    self.assertEqual(e["tags"]["level"], fixed, p.name)


class NamesTests(unittest.TestCase):
    def name(self, **tags):
        return fv.compact({"type": "node", "id": 1, "lat": 35.68, "lon": 139.76, "tags": {"shop": "bakery", "level": "0", **tags}})["tags"]

    def test_english_comes_along_only_beside_another_script(self):
        self.assertEqual(self.name(name="東京駅", **{"name:en": "Tokyo Station"})["name:en"], "Tokyo Station")
        for name in ("Bäckerei Müller", "Café 21", "ＫＩＯＳＫ"):
            self.assertNotIn("name:en", self.name(name=name, **{"name:en": "Bakery"}), name)
        self.assertNotIn("name:en", self.name(name="東京駅"))


class PostpassTests(unittest.TestCase):
    def test_rows_read_as_overpass_gives_them(self):
        def row(kind, id_, tags, shape, places):
            return {"kind": kind, "id": id_, "tags": json.dumps(tags), "shape": json.dumps({"type": shape, "coordinates": places})}
        ring, hole = [[7.0, 48.0], [7.1, 48.0], [7.1, 48.1], [7.0, 48.0]], [[7.05, 48.01], [7.06, 48.01], [7.06, 48.02], [7.05, 48.01]]
        found = fv.postpass_elements([
            row("N", 1, {"aeroway": "gate", "ref": "A1"}, "Point", [7.1, 48.0]),
            row("W", 2, {"indoor": "corridor", "level": "1"}, "Polygon", [ring]),
            row("W", 2, {"indoor": "corridor", "level": "1"}, "LineString", ring),
            row("W", 3, {"indoor": "wall", "level": "1"}, "LineString", ring[:2]),
            row("R", 4, {"shop": "mall"}, "MultiPolygon", [[ring, hole]]),
            row("R", 5, {"public_transport": "station"}, "LineString", ring[:2]),
        ])
        self.assertEqual([(e["type"], e["id"]) for e in found], [("node", 1), ("way", 2), ("way", 3), ("relation", 4)])
        self.assertEqual((found[0]["lat"], found[0]["lon"]), (48.0, 7.1))
        self.assertEqual(found[1]["nodes"], [1])                  # the gate stands on the corridor, not the wall
        self.assertNotIn("nodes", found[2])
        self.assertEqual([m["role"] for m in found[3]["members"]], ["outer", "inner"])
        self.assertEqual(found[3]["tags"]["type"], "multipolygon")
        fv.record_gate_ways(found)
        self.assertEqual(found[0]["tags"]["level:ways"], "1")


if __name__ == "__main__":
    unittest.main()
