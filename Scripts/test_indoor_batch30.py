"""Floor, outline and cell checks for the thirtieth US expansion, and what the review of batch 29 left open."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv
import indoor_enrich
import indoor_inventory
import indoor_prune
import indoor_sources


class SourceCountTests(unittest.TestCase):
    def test_the_corners_of_a_relations_ways_count(self):
        """Batch 29 reported 669 changesets; three more had only touched corners of member ways (review of #239)."""
        history = {"relation/1": [{"changeset": 1, "members": [{"type": "way", "ref": 2}]}],
                   "way/2": [{"changeset": 2, "nodes": [3, 4]}], "node/3": [{"changeset": 3}]}
        found = indoor_sources.report(["relation/1"], history, {str(c): {"tags": {"source": "survey"}} for c in (1, 2, 3)})
        self.assertEqual((found["changesets"], found["source"]), (3, 3))
        self.assertEqual(found["no history"], ["node/4"], "a corner nobody read is named")

    def test_relations_that_hold_each_other_end(self):
        history = {f"relation/{a}": [{"changeset": a, "members": [{"type": "relation", "ref": b}]}] for a, b in ((1, 2), (2, 1))}
        self.assertEqual(indoor_sources.report(["relation/1"], history, {"1": {}, "2": {}})["changesets"], 2)


class NumberedRoomTests(unittest.TestCase):
    def test_a_room_with_two_numbers_is_a_numbered_room(self):
        for ref, numbered in (("203;204", True), ("203; 204A", True), ("3;4", False), ("203;Lab", False)):
            self.assertEqual(indoor_prune.numbered_room({"tags": {"ref": ref}}, "room"), numbered, ref)


if __name__ == "__main__":
    unittest.main()
