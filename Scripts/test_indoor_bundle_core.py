"""Tests for indoor_bundle_core: which cells ship, and the empty-cell index."""
import json, pathlib, sys, tempfile, unittest
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_bundle_core as core


class BundleCoreTests(unittest.TestCase):
    def test_core_and_empty_cells(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            def write(name, elements, landside=True):
                (src / name).write_text(json.dumps({"landside": landside, "elements": elements}))
            write("indoor_6774_-12297.json", [{"type": "node", "id": 1}])   # JFK: core
            write("indoor_7907_-20384.json", [{"type": "node", "id": 2}])   # Seattle: R2 only
            write("indoor_3547_-26309.json", [])                            # empty: index
            write("indoor_6775_-12297.json", [], landside=False)            # empty, indoor-only: kept as a file
            write("indoor_7908_-20384.json", [], landside=False)            # empty, indoor-only, off the core: index
            files, empty = core.plan(src)
            self.assertEqual([p.name for p in files], ["indoor_6774_-12297.json", "indoor_6775_-12297.json"])
            self.assertEqual(empty, ["3547_-26309", "7908_-20384/i"])

    def test_repo_bundle_matches_plan(self):
        files, empty = core.plan()
        self.assertEqual(sorted(p.name for p in core.OUT.glob("indoor_*.json")), sorted(p.name for p in files))
        self.assertEqual(json.loads(core.EMPTY.read_text()), empty)


if __name__ == "__main__":
    unittest.main()
