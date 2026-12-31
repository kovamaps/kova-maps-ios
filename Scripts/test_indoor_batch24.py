"""Floor and cell checks for the twenty-fourth US expansion."""
import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues
import indoor_enrich
import indoor_inventory
import indoor_prune

EXPECTED = {
    "The Village at Meridian": [0, 1],
    "The Palms at Town & Country": [0],
    "Wolfchase Galleria": [0, 1],
    "Brambleton Town Center": [0, 1, 2],
    "The Crossroads Carmel": [0],
    "Camino Real Marketplace": [0, 1],
    "Villa Park Town Center": [0],
    "Milpitas Square": [0],
    "Danville Town & Country": [0, 1],
    "Meadows on the Parkway": [0, 1, 2],
    "Lake Washington Square": [0],
}
# Left out for their sources (a floor plan, an emergency or mall map, a directory or site plan) or for floors that
# contradict each other (Midtown Tampa, Avalon). Excalibur and Kent Station were ruled out in earlier batches for
# property maps and a floor plan behind other buildings in their cells, and Paseo Nuevo for Google Maps.
LEFT_OUT = {"St. Matthews Branch Library", "Oldham County Public Library", "Ekstrom Library", "Caribe Royale Orlando",
            "Prince Kuhio Plaza", "The Village at Orange", "Seville Commons", "Orange Villa", "Snohomish Station",
            "Tanger Outlets Nashville", "Manhattan Beach Towers", "Avalon", "Midtown Tampa", "Kent Station", "Kent Station Shopping Center",
            "Kent Regional Library", "Excalibur Hotel & Casino", "Paseo Nuevo",
            "Mandalay Bay Convention Center", "KFC Yum! Center", "St. Louis Union Station", "State Farm Center",
            "Nittany Mall", "Galleria Mall", "Stanley Marketplace", "Domino's Farms"}


class BatchTwentyFourTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.areas = {n: a for n, a in indoor_inventory.venue_areas().items() if n in EXPECTED}
        cls.keys = {rc for area in cls.areas.values() for rc in area[2]}
        cls.cells = indoor_enrich.load(cls.keys)
        cls.elements = {(e["type"], e["id"]): e for cell in cls.cells.values() for e in cell["elements"]}
        cls.bundle = indoor_prune.Bundle(cls.cells, cls.areas)

    def floors_at(self, venue):
        return {e["tags"].get("name"): e["tags"].get("level") for o in self.bundle.outlines if o.name == venue
                for e in o.contents if "level" in e["tags"]}

    def test_batch_floors(self):
        self.assertEqual(set(self.areas), set(EXPECTED))
        self.assertEqual(set(self.cells), self.keys)
        self.assertEqual(self.bundle.problems(), [])
        self.assertEqual({name: self.bundle.listed(name) for name in self.areas}, EXPECTED)

    def test_every_venue_draws_its_own_plan(self):
        """At least 15 named places on floors inside each venue's one outline."""
        for name in EXPECTED:
            counts = [sum(1 for e in o.contents if indoor_prune.named_place(e) and indoor_inventory.floors(e["tags"]))
                      for o in self.bundle.outlines if o.name == name]
            self.assertEqual(len(counts), 1, name)
            self.assertGreaterEqual(counts[0], 15, name)

    def test_left_out_venues_stay_out(self):
        self.assertEqual(LEFT_OUT & {*fetch_indoor_venues.MALLS, *fetch_indoor_venues.STATIONS, *fetch_indoor_venues.HALLS}, set())

    def test_objects_left_out_stay_out(self):
        self.assertEqual(fetch_indoor_venues.LEFT_OUT & self.elements.keys(), set())

    def test_open_air_sites_have_their_buildings(self):
        found = {k for k, e in self.elements.items() if fetch_indoor_venues.is_site_building(e)}
        self.assertEqual(len(found), 120)
        for key in found:
            self.assertEqual(self.elements[key]["tags"].keys(), {"building", "shop"}, key)

    def test_signed_floors_become_levels(self):
        wolfchase = self.floors_at("Wolfchase Galleria")
        self.assertEqual({wolfchase[n] for n in ("Sephora", "H&M", "Buckle")}, {"1"})
        self.assertEqual(sum(1 for v in wolfchase.values() if v == "0"), 5)

    def test_signed_floors_apply_inside_their_outline_only(self):
        ring = [{"lat": a, "lon": b} for a, b in ((0, 0), (0, 1), (1, 1), (1, 0), (0, 0))]
        mall = {"type": "way", "id": 1051651764, "tags": {"shop": "mall"}, "geometry": ring}
        shop = {"type": "node", "id": 1, "lat": 0.5, "lon": 0.5, "tags": {"shop": "shoes", "level": "UL"}}
        read = fetch_indoor_venues.read_signed_levels([mall, shop, {**shop, "id": 2, "lat": 3}])
        self.assertEqual([e["tags"].get("level") for e in read], [None, "1", "UL"])
        self.assertEqual(shop["tags"]["level"], "UL", "the shared answer stays as it came")


if __name__ == "__main__":
    unittest.main()
