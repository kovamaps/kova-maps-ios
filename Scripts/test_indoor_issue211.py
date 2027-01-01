"""The live cells' missing gyms, clinics, arcades, anchors and wings (#211), and Danbury Fair's parking lot (#254)."""
import json
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv
import indoor_enrich
import indoor_inventory
import indoor_prune

DANBURY = ("relation", 11673986)
DANBURY_PROPERTY = ("way", 30731810)
# Anchors that stood outside their mall's outline. Nothing in OpenStreetMap says their floor, so they have none here.
ANCHORS = {
    "Woodbridge Center": {"Boscov's", "JCPenney", "Macy's"},
    "Arbor Place": {"Macy's", "Dillard's", "Belk", "JCPenney"},
    "Park Meadows Retail Resort": {"Nordstrom", "Macy's", "JCPenney", "Dillard's"},
    "Walden Galleria": {"Macy's", "JCPenney"},
    "Tysons Corner Center": {"Macy's", "Nordstrom"},
    "Hillsdale Shopping Center": {"Macy's", "Nordstrom"},
}
# Left alone: an edit to the outline itself cites the mall's map or directory, Nearmap or Lyft, or can't be read.
LEFT_ALONE = {("relation", 2240382), ("way", 58560973), ("way", 5115779), ("way", 31357765), ("way", 246241924),
              ("way", 61666027), ("way", 193426288), ("way", 24221344)}
HELD = {"Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center", "Nittany Mall",
        "Galleria Mall Henderson", "Stanley Marketplace", "Domino's Farms", "Westridge Shopping Center", "Excalibur",
        "Kent Station", "Kent Regional Library", "Paseo Nuevo"}
HELD_CELLS = [(6011, -19174), (6011, -19175), (6625, -17480), (6805, -12967), (6805, -12968), (7052, -13948), (7053, -13948)]


class Issue211Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        areas = indoor_inventory.venue_areas()
        cls.areas = {n: areas[n] for n in {*ANCHORS, "Danbury Fair", "Promenade Temecula", "CF Polo Park"}}
        cls.cells = indoor_enrich.load({rc for a in cls.areas.values() for rc in a[2]})
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)
        cls.elements = {(e["type"], e["id"]): e for c in cls.cells.values() for e in c["elements"]}

    def outline(self, key):
        found = [o for o in self.bundle.outlines if o.key == key]
        self.assertEqual(len(found), 1, key)
        return found[0]

    def test_every_floor_has_a_named_place(self):
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({rc for a in self.areas.values() for rc in a[2]}, set(self.cells))

    def test_danbury_fair_is_its_building_and_not_its_property(self):
        self.assertNotIn(DANBURY_PROPERTY, self.elements)
        mall = self.outline(DANBURY)
        self.assertEqual(mall.name, "Danbury Fair")
        self.assertIn("building", self.elements[DANBURY]["tags"])  # one enclosed floor, not an open-air site
        for spot in ((41.3780, -73.4805), (41.3830, -73.4790), (41.3795, -73.4765)):  # the lots around it
            self.assertFalse(indoor_prune.in_ring(spot, mall.ring), spot)
        self.assertEqual(self.bundle.listed("Danbury Fair"), [0, 1, 2])

    def test_anchors_stand_inside_their_mall(self):
        for key, wings in fv.MALL_WINGS.items():
            if key not in self.elements:
                continue
            rings = indoor_prune.outline_rings(self.elements[key])
            self.assertEqual(len(rings), 1, key)
            for wing in wings:
                if ("way", wing) in self.elements:
                    self.assertTrue(indoor_prune.in_ring(indoor_inventory.centre(self.elements[("way", wing)]), rings[0]), wing)
        for venue, anchors in ANCHORS.items():
            key = next(k for k in fv.MALL_WINGS if k in self.elements and self.in_box(k, venue))
            there = {self.elements[("way", i)]["tags"].get("name") for i in fv.MALL_WINGS[key] if ("way", i) in self.elements}
            self.assertLessEqual(anchors, there, venue)

    def in_box(self, key, venue):
        s, w, n, e = fv.MALLS[venue]
        lat, lon = indoor_inventory.centre(self.elements[key])
        return s - .002 <= lat <= n + .002 and w - .002 <= lon <= e + .002

    def test_outlines_with_unusable_sources_are_not_joined(self):
        self.assertEqual(LEFT_ALONE & fv.MALL_WINGS.keys(), set())

    def test_held_venues_stay_out(self):
        self.assertEqual(HELD & {*fv.MALLS, *fv.STATIONS, *fv.HALLS}, set())
        for row, col in HELD_CELLS:
            self.assertFalse((fv.OUT / f"indoor_{row}_{col}.json").exists(), (row, col))

    def test_places_outside_shop_and_amenity_are_there(self):
        seen = {}
        for path in fv.OUT.glob("indoor_*.json"):
            for e in json.loads(path.read_bytes())["elements"]:
                seen[e["type"], e["id"]] = e["tags"]
        for key, name, kind in [(("node", 4320633489), "Kela", "government"), (("node", 7134560577), "Punch Bowl Social", None),
                                (("node", 12177693313), "Round1", None), (("node", 2231961892), "GoodLife Fitness", "fitness_centre")]:
            self.assertEqual(seen[key]["name"], name)
            if kind:
                self.assertEqual(seen[key]["amenity"], kind)


class JoinWingsTests(unittest.TestCase):
    """`join_wings` on made-up squares."""
    KEY = ("way", 86300551)

    def square(self, i, west, width=0.001, **tags):
        ring = [(40.0, west), (40.0, west + width), (40.001, west + width), (40.001, west), (40.0, west)]
        return {"type": "way", "id": i, "tags": tags, "geometry": [{"lat": a, "lon": b} for a, b in ring]}

    def setUp(self):
        try:
            import shapely  # noqa: F401
        except ImportError:
            self.skipTest("shapely is only needed to fetch")
        self.saved, fv.MALL_WINGS = fv.MALL_WINGS, {self.KEY: (1, 2)}

    def tearDown(self):
        if hasattr(self, "saved"):
            fv.MALL_WINGS = self.saved

    def test_wings_become_one_outline(self):
        mall = self.square(self.KEY[1], -74, shop="mall")
        out = fv.join_wings([mall, self.square(1, -73.999), self.square(2, -74.001)])
        joined = next(e for e in out if e["id"] == self.KEY[1])
        lons = [p["lon"] for p in joined["geometry"]]
        self.assertAlmostEqual(min(lons), -74.001, 6)
        self.assertAlmostEqual(max(lons), -73.998, 6)
        self.assertEqual(joined["geometry"][0], joined["geometry"][-1])
        self.assertEqual(joined["tags"], {"shop": "mall"})
        self.assertEqual(min(p["lon"] for p in mall["geometry"]), -74)  # the input isn't changed

    def test_a_missing_or_distant_wing_stops_the_fetch(self):
        mall = self.square(self.KEY[1], -74)
        with self.assertRaises(ValueError):
            fv.join_wings([mall, self.square(1, -73.999)])
        with self.assertRaises(ValueError):
            fv.join_wings([mall, self.square(1, -73.999), self.square(2, -74.01)])

    def test_other_places_are_left_as_they_are(self):
        other = [self.square(5, -70)]
        self.assertIs(fv.join_wings(other), other)


if __name__ == "__main__":
    unittest.main()
