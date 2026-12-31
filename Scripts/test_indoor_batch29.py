"""Floor, outline and cell checks for the twenty-ninth US expansion, and the count of what its changesets cite."""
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

EXPECTED = {
    "Home2 Suites Shepherdsville": [0, 1, 2, 3],
    "Hampton Inn Louisville I-65 @ Brooks Rd.": [0, 1, 2],
    "Durham Technical Community College Orange Campus": [0, 1],
    "Santiago Canyon College Humanities": [0, 1, 2],
    "Santiago Canyon College Science": [0, 1],
    "Driftmier Engineering Center": [0, 1],
    "Comfort Inn Humboldt Bay": [0, 1],
    "Gateway Technical College IMET Center": [0],
    "Good Shepherd Hyland Center": [0, 1, 2],
    "Arrabelle at Vail": [0],
    "The Lodge at Vail": [0],
}
# Looked at for this batch and left out; the reasons are on #182.
LEFT_OUT_29 = {"Southwest High School", "West Geauga High School", "Glenbrook South High School", "Holly Square", "Panama Hotel",
               "Harris Dining Hall (HDH)", "Jack Kassewitz Building", "Jack Kassewitz Building (I)(9)"}


class BatchTwentyNineTests(unittest.TestCase):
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
        # By outline, as the app does: the boxes of Santiago Canyon's two buildings overlap.
        self.assertEqual({o.name: indoor_prune.listed_floors(o.contents, kind=self.bundle.kind)
                          for o in self.bundle.outlines if o.name in EXPECTED}, EXPECTED)

    def test_every_venue_draws_its_own_plan(self):
        for name in EXPECTED:
            outlines = [o for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(outlines), 1, name)
            named = [e for e in outlines[0].contents if indoor_prune.named_place(e)
                     and indoor_inventory.floors(e["tags"])]
            self.assertGreaterEqual(len(named), 10, name)

    def test_numbered_rooms_make_a_hall_a_venue_but_not_a_mall(self):
        """Santiago Canyon's science building has numbered classrooms and no named one."""
        room = {"type": "way", "id": 1, "tags": {"indoor": "room", "level": "0", "ref": "207"}}
        self.assertTrue(indoor_prune.numbered_room(room, "room"))
        self.assertFalse(indoor_prune.mall_tenant(room, "room"))
        for ref in ("3", "12b", "A-1"):
            self.assertFalse(indoor_prune.numbered_room({"tags": {"ref": ref}}, "room"))

    def test_left_out_venues_stay_out(self):
        self.assertEqual((LEFT_OUT | LEFT_OUT_26 | LEFT_OUT_27 | LEFT_OUT_28 | LEFT_OUT_29) & {*fv.MALLS, *fv.STATIONS, *fv.HALLS}, set())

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
    CHANGESETS = {"1": {"tags": {"source": "survey", "imagery_used": "Bing"}}, "2": {"tags": {"imagery_used": "Bing Maps Aerial"}},
                  "3": {"tags": {"comment": "rooms"}}, "4": {"tags": {"source": " "}}, "5": {}}

    def test_imagery_alone_is_not_a_stated_source(self):
        """Batch 28 reported 103 changesets with no source; 530 of its 791 had no source tag (review of #236)."""
        history = {"way/1": [{"changeset": 1, "nodes": [7]}, {"changeset": 2, "nodes": [7, 8]}], "node/7": [{"changeset": 3}],
                   "node/8": [{"changeset": 4}, {"changeset": 5}], "node/9": [{"changeset": 99}]}
        self.assertEqual(indoor_sources.report(["way/1"], history, self.CHANGESETS),
                         {"changesets": 5, "source": 1, "imagery only": 1, "neither": 3, "no source tag": 4, "no history": [], "not read": []})

    def test_what_was_not_read_is_named(self):
        found = indoor_sources.report(["relation/1"], {"relation/1": [{"changeset": 9, "members": [{"type": "way", "ref": 2}]}]}, self.CHANGESETS)
        self.assertEqual((found["no history"], found["not read"]), (["way/2"], ["9"]))


if __name__ == "__main__":
    unittest.main()
