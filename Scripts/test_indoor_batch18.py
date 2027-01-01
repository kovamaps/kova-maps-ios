"""Floor and cell checks for the eighteenth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "Kent State Student Center": [-1, 0, 1, 2],
    "Bowen-Thompson Student Union": [0, 1, 2, 3],
    "Russell House University Union": [-1, 0, 1],
    "Tresidder Memorial Union": [0, 1],
    "Carlton Union Building": [1, 2],
    "University Center River Falls": [-1, 1, 2, 3],
    "UCSB University Center": [0, 1],
    "Cohon University Center": [1, 2],
    "Ilani Casino Resort": [0, 1],
    "Grand Sierra Resort": [0, 1],
    "Hard Rock Hotel and Casino Atlantic City": [0, 1],
    "UB Commons": [0, 1],
    "George Town Plaza": [0, 1],
    "Dairy Block": [0],
    "Fifth + Broadway": [1, 2],
}
# Left out: OpenStreetMap edits to these venues, or to rooms sharing their cells, cite a floor plan, the venue's own map
# or directory, an emergency map, a campus site map, Overture or Lyft. The Louisville venues, Caribe Royale, Peppermill,
# Manchester Grand Hyatt and Rosen Shingle Creek were mapped for a conference app from plans the venues supplied, or
# by the same mappers with no source stated.
LEFT_OUT = {"Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center",
            "Nittany Mall", "Galleria Mall Henderson", "Stanley Marketplace", "Wisconsin State Capitol",
            "Tivoli Student Union", "Community Commons", "Swain Student Activities Center", "Kentucky Exposition Center",
            "Kentucky International Convention Center", "Louisville Slugger Field", "Caribe Royale Orlando", "Peppermill Reno",
            "Manchester Grand Hyatt San Diego", "Rosen Shingle Creek", "Rosen Centre Hotel", "Pierpont Commons",
            "Excalibur Hotel & Casino", "Circus Circus Las Vegas", "Ernest L. Wilkinson Student Center",
            "Rensselaer Student Union", "Student Center South", "Franklin Park Conservatory", "Illini Union", "IDS Center",
            "Armstrong Student Center", "Hitt Hall", "J. Wayne Reitz Union"}


class BatchEighteenTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in EXPECTED}, EXPECTED)

    def test_every_venue_has_its_outline_with_named_places_inside(self):
        for name in self.areas:
            best = max((sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                        for i, o in enumerate(self.bundle.outlines) if self.bundle.outline_area(i) == name), default=0)
            self.assertGreaterEqual(best, 8, name)

    def test_new_venues_draw_their_own_plan(self):
        """Dairy Block shares its cell with Union Station and Coors Field, so its own outline is what counts."""
        named = {o.name: sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                 for o in self.bundle.outlines}
        for name in EXPECTED:
            self.assertGreaterEqual(named.get(name, 0), 8, name)
        self.assertEqual(sum(o.name == "Fifth + Broadway" for o in self.bundle.outlines), 2)

    def test_postpass_asks_for_relation_outlines_too(self):
        """Hard Rock Atlantic City's building is a relation, which the importer used to leave out."""
        self.assertIn(("relation", 14005266), fetch_indoor_venues.VENUE_OUTLINES)
        shapes = [e for cell in self.cells.values() for e in cell["elements"] if (e["type"], e["id"]) == ("relation", 14005266)]
        self.assertTrue(shapes)
        self.assertEqual({e["tags"].get("shop") for e in shapes}, {"mall"})

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())


if __name__ == "__main__":
    unittest.main()
