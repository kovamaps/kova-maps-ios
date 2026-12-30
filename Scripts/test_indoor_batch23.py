"""Floor and cell checks for the twenty-third US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "Natick Mall": [0, 1],
    "The Outlets at Orange": [0],
    "Carlsbad Premium Outlets": [0],
    "West Village Dallas": [0],
    "Platform Culver City": [0, 2],
    "Hinds University Center": [0, 1, 2],
    "UT Dallas Student Union": [0, 1],
    "UW-Stout Memorial Student Center": [0, 1],
    "O'Hare Multi-Modal Facility": [1, 3],
}
# Natick is an update of live cells: its food court gave the mall a second floor.
# Left out for their sources (a floor plan, a mall or emergency map, a directory, the City of Chicago's pedway map), or
# because refreshing their live cell would bring in neighbors' map-based edits (Harmon Corner, Bellevue Place).
LEFT_OUT = {"Rhatigan Student Center", "McCormick Place West", "Lincoln Square South",
            "Hyatt Regency San Francisco Airport", "Portland State Smith Memorial Student Union",
            "The Art Institute of Chicago", "Block 37", "Harmon Corner", "Bellevue Place", "Crossroads Bellevue",
            "Santana Row", "Legacy West", "The Landing", "North Georgia Premium Outlets", "San Francisco Premium Outlets",
            "Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center",
            "Nittany Mall", "Galleria Mall", "Stanley Marketplace", "Domino's Farms"}
# Hospital parking by The Outlets at Orange, with tags set from the hospital's campus maps.
CAMPUS_MAP_TAGS = {184314146: {"access"}, 289663954: {"amenity", "parking"}}
# Parking garages by Newport Centre whose floor counts came from Google imagery (batch 17).
NEWPORT_GARAGES = {27110670, 331072219, 403420233}


class BatchTwentyThreeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        areas = indoor_inventory.venue_areas()
        cls.areas = {n: a for n, a in areas.items() if n in EXPECTED}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.newport = {rc for rc in areas["Newport Centre"][2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in self.areas}, EXPECTED)

    def test_every_building_draws_its_own_plan(self):
        """At least 8 named places on floors inside each venue's one outline."""
        for name in EXPECTED:
            counts = [sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                      for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(counts), 1, name)
            self.assertGreaterEqual(counts[0], 8, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())

    def test_no_tags_from_campus_maps(self):
        for cell in self.cells.values():
            for e in cell["elements"]:
                if e["type"] == "way" and e["id"] in CAMPUS_MAP_TAGS:
                    self.assertEqual(CAMPUS_MAP_TAGS[e["id"]] & e["tags"].keys(), set(), e["id"])

    def test_open_air_sites_have_their_buildings(self):
        """Each is a floorless background shape: no name, and no outline that could take over as the venue."""
        found = {e["id"]: e for cell in self.cells.values() for e in cell["elements"]
                 if fetch_indoor_venues.is_site_building(e)}
        self.assertLessEqual({("way", i) for i in found}, fetch_indoor_venues.SITE_BUILDINGS)
        self.assertEqual(len(found), 37)
        for e in found.values():
            self.assertEqual(e["tags"].keys(), {"building", "shop"}, e["id"])
            self.assertEqual(e["tags"]["shop"], "vacant", e["id"])
            self.assertEqual(e["geometry"][0], e["geometry"][-1], e["id"])
            self.assertNotEqual(indoor_inventory.classify(e), "footprint", e["id"])

    def test_gyms_arcades_and_public_offices_are_places(self):
        places = {e["tags"].get("name"): e["tags"] for cell in self.cells.values() for e in cell["elements"]}
        for name, kind in {"SoulCycle": "fitness_centre", "Rumble": "fitness_centre", "Puttshack": "miniature_golf",
                           "Style N' Fix": "electronics_repair"}.items():
            self.assertEqual(places[name].get("amenity"), kind, name)

    def test_only_named_public_floored_services_count(self):
        kind = fetch_indoor_venues.service_kind
        gym = {"name": "Gym", "level": "1", "leisure": "fitness_centre"}
        self.assertEqual(kind(gym), "fitness_centre")
        self.assertEqual(kind({"name": "Lab", "level": "0", "healthcare": "alternative"}), "clinic")
        for tags in ({**gym, "name": ""}, {**gym, "access": "private"}, {k: v for k, v in gym.items() if k != "level"},
                     {**gym, "shop": "sports"}, {"name": "Leasing", "level": "1", "office": "property_management"},
                     {"name": "Table", "level": "1", "leisure": "picnic_table"}):
            self.assertIsNone(kind(tags), tags)

    def test_natick_food_court_is_upstairs(self):
        places = {e["tags"].get("name"): e["tags"].get("level") for o in self.bundle.outlines if o.name == "Natick Mall"
                  for e in o.contents}
        self.assertEqual({places[n] for n in ("Sbarro", "Taco Bell", "Kung Fu Tea", "Master Wok")}, {"1"})
        self.assertEqual({places[n] for n in ("Gap", "Madewell", "Talbots")}, {"0"})

    def test_natick_covers_its_wings(self):
        """The building tagged as the mall is one of a dozen: these places stand in the others."""
        inside = {e["tags"].get("name") for o in self.bundle.outlines if o.name == "Natick Mall" for e in o.contents}
        self.assertLessEqual({"Puttshack", "Level 99", "Dave & Buster's", "Night Shift Kitchen & Tap", "T Market", "Gap"}, inside)

    def test_newport_garages_have_no_floor_count(self):
        seen = set()
        for cell in indoor_enrich.load(self.newport).values():
            for e in cell["elements"]:
                if e["type"] == "way" and e["id"] in NEWPORT_GARAGES:
                    seen.add(e["id"])
                    self.assertNotIn("building:levels", e["tags"], e["id"])
        self.assertEqual(seen, NEWPORT_GARAGES)


if __name__ == "__main__":
    unittest.main()
