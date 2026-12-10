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
        index = json.loads(core.EMPTY.read_text())
        self.assertEqual(index["cells"], empty)
        self.assertRegex(index["built"], r"^\d{4}-\d{2}-\d{2}$")
        self.assertEqual(index["built"], core.built_date(), "the last IndoorCells/ commit, in UTC")

    def test_manifest_lists_every_published_cell_with_a_non_empty_flag(self):
        sys.path.insert(0, str(core.ROOT / "supabase/imports"))
        import publish_indoor
        self.assertTrue(publish_indoor.has_elements(b'{"elements":[{"type":"node","id":1}]}'))
        self.assertFalse(publish_indoor.has_elements(b'{"landside":true,"elements":[]}'))
        # A key kept on R2 but gone from the checkout is listed too; other keys aren't.
        # Values are (has elements, landside); an empty cell built without the airport query is indoorOnly.
        published = {"indoor_1_2.json": (True, True), "indoor_3_-4.json": (False, False),
                     "indoor_5_5.json": (False, True), "indoor_9_9.json": (True, True), "index.json": (True, True)}
        manifest = json.loads(publish_indoor.manifest(published, revision="r1"))
        self.assertEqual(manifest, {"version": 1, "rev": "r1",
                                    "cells": {"1_2": True, "3_-4": False, "5_5": False, "9_9": True},
                                    "indoorOnly": ["3_-4"]})

if __name__ == "__main__":
    unittest.main()
