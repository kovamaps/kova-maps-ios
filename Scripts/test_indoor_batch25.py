"""Floor and cell checks for the twenty-fifth US expansion."""
import pathlib
import re
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

TARRANT = "Tarrant County College Southeast"
LEHIGH = "Health, Science, and Technology Building"
EXPECTED = {
    TARRANT: [0, 1, 2],
    LEHIGH: [-1, 0, 1, 2],
    "Southwest Justice Center": [-1, 0, 1, 2],
    "Cedar Point Center": [0, 1],  # its basement holds only a staircase
    "Foundation Hall": [0, 1],
    "Hayes Hall": [-1, 0, 1, 2],
    "Central Hall": [0, 1, 2, 3],
    "Vista Grande Dining Complex": [0, 1],
    "The Arbors": [0, 1],
    "The Orchard": [0],
    "Lake Forest Marketplace": [0],
    "Seabrook Commons": [0],
    "City Square Center": [0],
}
# Left out because their floors contradict each other: nearly every shop is on both floors at the Georgia centers,
# and ground-floor shops are split between 0 and 1 at Roosevelt Center and Belvedere Square. An edit to Westridge's
# buildings cites a leasing company's site plan. Then the held venues.
LEFT_OUT = {"Avenue East Cobb", "Barrett Pavilion", "Pavilions at Eastlake", "Town Center Market", "East Lake Shopping Center",
            "Woodlawn Square Shopping Center", "Main Street At Town Center", "Akers Mill Square", "Roosevelt Center",
            "Belvedere Square", "The Shops at Tanforan", "Westridge", "Westridge Shopping Center",
            "Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center",
            "Nittany Mall", "Galleria Mall", "Stanley Marketplace", "Domino's Farms", "Excalibur Hotel & Casino",
            "Kent Station", "Kent Station Shopping Center", "Kent Regional Library", "Paseo Nuevo"}


def crosses_itself(ring):
    """Whether a closed outline has no inside (out and back), visits a corner twice, or two sides that aren't neighbours meet."""
    ring = [p for i, p in enumerate(ring) if i == 0 or p != ring[i - 1]]  # corners centimetres apart round to one
    if len(ring) < 3 or ring[0] != ring[-1]:
        return False
    if len(ring) == 3 or len(set(ring)) < len(ring) - 1:
        return True

    def turn(a, b, c):
        return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])

    sides = list(zip(ring, ring[1:]))
    return any(turn(a, b, c) * turn(a, b, d) <= 0 and turn(c, d, a) * turn(c, d, b) <= 0
               and max(min(a[0], b[0]), min(c[0], d[0])) <= min(max(a[0], b[0]), max(c[0], d[0]))
               and max(min(a[1], b[1]), min(c[1], d[1])) <= min(max(a[1], b[1]), max(c[1], d[1]))
               for i, (a, b) in enumerate(sides) for j, (c, d) in enumerate(sides[i + 2:], i + 2)
               if (i, j) != (0, len(sides) - 1))


class BatchTwentyFiveTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.elements = {(e["type"], e["id"]): e for cell in cls.cells.values() for e in cell["elements"]}
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def places(self, venue):
        return [e for o in self.bundle.outlines if o.name == venue for e in o.contents
                if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"])]

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in self.areas}, EXPECTED)

    def test_every_venue_draws_its_own_plan(self):
        """One outline each with at least 10 named places on floors; Tarrant's campus has six buildings."""
        for name in EXPECTED:
            outlines = [o for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(outlines), 6 if name == TARRANT else 1, name)
            self.assertGreaterEqual(len(self.places(name)), 10, name)

    def test_tarrants_third_floor_is_in_one_building(self):
        upper = [o for o in self.bundle.outlines if o.name == TARRANT
                 and any(2 in indoor_inventory.floors(e["tags"]) for e in o.contents)]
        self.assertEqual([o.key for o in upper], [("way", 431816489)])

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())

    def test_objects_left_out_stay_out(self):
        self.assertEqual(fetch_indoor_venues.LEFT_OUT & self.elements.keys(), set())

    def test_no_room_is_named_after_a_person(self):
        """OpenStreetMap names Lehigh's offices and three of Tarrant's after whoever works there."""
        owner = re.compile(r"\w['’]s? (Office|Research Area|Lab)\b|\b(Dr|Prof(essor)?)\b")
        for name in (LEHIGH, TARRANT):
            for e in self.places(name):
                label = e["tags"].get("name", "")
                self.assertTrue(label == "President's Office" or not owner.search(label), label)
        offices = {e["tags"].get("name") for e in self.places(LEHIGH)}
        self.assertLessEqual({"Office 175", "Office L128", "Research Area 236", "Lab L132"}, offices)

    def test_lehighs_room_numbers_match_its_floors(self):
        """What `VenueFloorSigns` relies on: L101 is on 0, 101 on 1 and 201 on 2."""
        for e in self.places(LEHIGH):
            room = re.search(r" (L|\d)\d\d[A-Z]?$", e["tags"].get("name", ""))
            if room:
                self.assertEqual(e["tags"]["level"], {"0": "-1", "L": "0"}.get(room[1], room[1]), e["tags"]["name"])

    def test_open_air_sites_have_their_buildings(self):
        found = {k for k, e in self.elements.items() if fetch_indoor_venues.is_site_building(e)}
        self.assertEqual(len(found), 45)
        for key in found:
            self.assertEqual(self.elements[key]["tags"].keys(), {"building", "shop"}, key)

    def test_floored_buildings_stay_named_stores(self):
        stores = {e["tags"].get("name") for name in ("The Arbors", "Seabrook Commons") for e in self.places(name)}
        self.assertLessEqual({"The Home Depot", "El Pollo Loco", "Walmart Supercenter", "Panera Bread"}, stores)

    def test_departments_tagged_as_rooms_are_kept(self):
        places = {e["tags"].get("name"): e["tags"].get("level") for e in self.places("Central Hall")}
        self.assertEqual([places[f"Department of {n}"] for n in ("Finance", "Marketing", "Economics")], ["1", "1", "2"])
        point = {"type": "node", "id": 1, "lat": 0, "lon": 0,
                 "tags": {"name": "Advising", "level": "1", "room": "office", "indoor": "room", "office": "university"}}
        self.assertEqual(fetch_indoor_venues.compact(point)["tags"].get("amenity"), "university")

    def test_visitor_desks_and_campus_offices_are_places(self):
        places = {e["tags"].get("name"): e["tags"].get("amenity") for e in self.elements.values()}
        for name, kind in {"TCC Southeast SE04 Information Desk": "information", "Case Docket Board": "information",
                           "Clasen Welcome Center": "information", "Financial Aid": "financial",
                           "Student Accounts": "financial", "Software Engineering Lab": "research"}.items():
            self.assertEqual(places.get(name), kind, name)

    def test_college_rooms_drop_the_college_name(self):
        names = {e["tags"].get("name", "") for e in self.places(TARRANT)}
        self.assertLessEqual({"Gym", "Bookstore", "Learning Commons (First Floor)"}, names)
        self.assertEqual([n for n in names if "TCC SE |" in n], [])

    def test_a_malls_financial_adviser_is_not_a_place(self):
        point = {"type": "node", "id": 1, "tags": {"name": "Adviser", "level": "0", "indoor": "room", "office": "financial"}}
        kept = {name: fetch_indoor_venues.compact({**point, "lat": lat, "lon": lon}) is not None
                for name, lat, lon in (("The Arbors", 33.6196, -117.7042), ("Foundation Hall", 41.3974, -82.5942))}
        self.assertEqual(kept, {"The Arbors": False, "Foundation Hall": True})

    def test_outlines_do_not_cross_themselves(self):
        """All but eight at Lehigh, which touch or cross themselves at a corner in OpenStreetMap, and a corridor at
        Tarrant drawn as a line out and back (1392828431), which the app doesn't draw."""
        crossed = {key[1] for key, e in self.elements.items()
                   if crosses_itself([(round(p["lon"] * 1e7), round(p["lat"] * 1e7)) for p in e.get("geometry", [])])}
        self.assertEqual(crossed, {1484468561, 1349033281, 1349035132, 1430814054, 1431897870, 1432654577, 1432763970, 1432767495,
                                   1392828431})

    def test_boards_maps_and_company_offices_are_not_places(self):
        kind = fetch_indoor_venues.service_kind
        base = {"name": "X", "level": "0"}
        self.assertEqual(kind({**base, "tourism": "information", "information": "office"}), "information")
        self.assertEqual(kind({**base, "indoor": "room", "office": "financial"}), "financial")
        for tags in ({"tourism": "information", "information": "map"}, {"tourism": "information", "information": "board"},
                     {"tourism": "information"}, {"tourism": "hotel"}, {"office": "financial"}, {"office": "research"},
                     {"indoor": "room", "office": "lawyer"},
                     {"indoor": "room", "office": "financial", "access": "private"}):
            self.assertIsNone(kind({**base, **tags}), tags)


if __name__ == "__main__":
    unittest.main()
