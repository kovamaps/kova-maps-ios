"""Tests for fetch_indoor_venues.LEVEL_FIXES: applied at fetch time and to built cells."""
import json, pathlib, sys, unittest
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv


class LevelFixTests(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
