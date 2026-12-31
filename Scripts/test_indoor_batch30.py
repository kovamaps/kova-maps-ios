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
from test_indoor_batch25 import LEFT_OUT
from test_indoor_batch26 import LEFT_OUT_26, malformed
from test_indoor_batch27 import LEFT_OUT_27
from test_indoor_batch28 import LEFT_OUT_28
from test_indoor_batch29 import LEFT_OUT_29

EXPECTED = {
    "Manhattan Area Technical College": [0],
    "J.E.R. Chilton YMCA at Rockwall": [0, 1],
    "Brier Creek Medical Complex": [0, 1, 2],
    "Pinecrest Village Plaza": [0],
    "San Gabriel Promenade": [0],
    "Calle Real Center": [0],
    "Alhambra Courtyard": [0],
    "President Square": [0],
    "Westminster Colony Plaza": [0],
    "University Commerce Center": [0, 1],
    "Creekside Village Calabasas": [0],
    "Calvert Village Marketplace": [0],
}
# Looked at for this batch and left out; the reasons are on #182.
LEFT_OUT_30 = {"Eagle Gymnasium", "Academic Complex", "Haas Chapel", "Linda Hall Library", "Shorewood Village Shopping Center"}


class BatchThirtyTests(unittest.TestCase):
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
        self.assertEqual({o.name: indoor_prune.listed_floors(o.contents, kind=self.bundle.kind)
                          for o in self.bundle.outlines if o.name in EXPECTED}, EXPECTED)

    def test_every_venue_draws_its_own_plan(self):
        for name in EXPECTED:
            outlines = [o for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(outlines), 1, name)
            named = [e for e in outlines[0].contents if indoor_prune.named_place(e)
                     and indoor_inventory.floors(e["tags"])]
            self.assertGreaterEqual(len(named), 10, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual((LEFT_OUT | LEFT_OUT_26 | LEFT_OUT_27 | LEFT_OUT_28 | LEFT_OUT_29 | LEFT_OUT_30)
                         & {*fv.MALLS, *fv.STATIONS, *fv.HALLS}, set())

    def test_left_out_neighbours_are_not_in_the_cells(self):
        self.assertEqual(set(self.elements) & fv.LEFT_OUT, set())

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
