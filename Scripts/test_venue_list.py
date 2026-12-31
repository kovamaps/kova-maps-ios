"""Every area with indoor cells is a venue the app lists: without a row it has a plan and no name on
Browse, no "Look Inside" label and, at an airport, no directory (the venues of #148 and #150 had none)."""
import math, pathlib, re, sys, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import fetch_indoor_venues as fv  # noqa: E402

MODELS = pathlib.Path(__file__).resolve().parent.parent / "Waypoint/Models"
# Listed by the server's `venues` table, not in the app.
SERVER = {"FLL", "JAX", "PBI", "RSW", "SFB", "SRQ", "PIE", "DAB", "Dolphin Mall", "Dadeland Mall", "Brickell City Centre",
          "International Plaza", "Altamonte Mall", "Aventura Mall"}
# Cells built, not listed: OpenStreetMap has too little on their floors (2026-12-28) for the app to
# open any. List one again once `WorldVenuePlanTests` passes with it.
TOO_THIN = {
    "Tacoma Mall",  # two food stands on 0; the four anchor stores have no floor
    "Glendale Galleria",  # three food stands, all on 0; Macy's and Nordstrom have no floor
    "Eastview Mall",  # three places, all on 1; Bass Pro Shops and Von Maur have no floor
    # Five places, all but JCPenney (1-2) on 1. The 82 stores a bot added to OpenStreetMap on
    # 2026-12-28 came from the mall's own directory and map: not used until that source is cleared.
    "Ridgedale Center",
}


def venues():
    """(short name, kind, latitude, longitude, radius) of each venue in the app."""
    home = re.findall(r'shortName: "([^"]+)",\s*center: CLLocationCoordinate2D\(latitude: ([-\d.]+), longitude: ([-\d.]+)\), '
                      r'radius: ([\d_]+), kind: \.(\w+)', (MODELS / "KnownVenue.swift").read_text())
    rows = [(n, kind, float(a), float(b), float(r.replace("_", ""))) for n, a, b, r, kind in home]
    world = (MODELS / "WorldVenues.swift").read_text()
    for kind, name in (("airport", "worldAirports"), ("station", "worldStations"), ("mall", "worldMalls")):
        block = world.split(f"let {name}: [Row] = [")[1].split("\n    ]")[0]
        rows += [(n, kind, float(a), float(b), float(r))
                 for n, a, b, r in re.findall(r'\("[^"]+", "([^"]+)", ([-\d.]+), ([-\d.]+), (\d+)\)', block)]
    return rows


def metres(a, b, c, d):
    return math.hypot((a - c) * 111_320, (b - d) * 111_320 * math.cos(math.radians(a)))


class VenueListTests(unittest.TestCase):
    def test_every_area_is_listed(self):
        listed = venues()
        self.assertGreater(len(listed), 480)
        for kind, areas in (("airport", fv.AIRPORTS), ("mall", fv.MALLS), ("station", fv.STATIONS), ("other", fv.HALLS)):
            for name, (s, w, n, e) in areas.items():
                if name in SERVER | TOO_THIN:
                    continue
                lat, lon = (s + n) / 2, (w + e) / 2
                self.assertTrue(any(k == kind and (metres(lat, lon, a, b) <= r or (s <= a <= n and w <= b <= e)) for _, k, a, b, r in listed),
                                f"{name} isn't listed")

    def test_thin_malls_are_not_listed(self):
        self.assertLessEqual(TOO_THIN, set(fv.MALLS))
        self.assertEqual(TOO_THIN & {row[0] for row in venues()}, set())

    def test_no_venue_answers_for_its_neighbour(self):
        """Of two venues, one inside the other, the smaller wins (`KnownVenue.at`), so none may hold a bigger one's middle."""
        listed = venues()
        taken = [(big[0], small[0]) for big in listed for small in listed
                 if big[0] != small[0] and big[4] >= small[4] and metres(*big[2:4], *small[2:4]) <= small[4]]
        self.assertEqual(taken, [])

    def test_a_closed_terminal_is_left_out(self):
        gate = {"type": "node", "id": 1, "tags": {"aeroway": "gate", "ref": "17"}}
        self.assertTrue(fv.is_closed({**gate, "lat": -12.0241, "lon": -77.1086}))
        self.assertFalse(fv.is_closed({**gate, "lat": -12.0297, "lon": -77.1187}), "the new terminal's")
        self.assertFalse(fv.is_closed({"type": "node", "id": 2, "lat": -12.0241, "lon": -77.1086, "tags": {"highway": "bus_stop"}}))

    def test_a_vacant_unit_has_no_name(self):
        room = {"type": "way", "id": 1, "geometry": [{"lat": 0, "lon": 0}, {"lat": 0, "lon": 1}, {"lat": 1, "lon": 1}, {"lat": 0, "lon": 0}]}
        for tags in ({"indoor": "room", "name": "Empty"}, {"shop": "vacant", "name": "McDonald's", "indoor": "room"}):
            self.assertNotIn("name", fv.compact({**room, "tags": {**tags, "level": "1"}})["tags"])
        self.assertEqual(fv.compact({**room, "tags": {"shop": "clothes", "name": "Closed", "level": "1"}})["tags"]["name"], "Closed")

    def test_short_names_are_unique(self):
        """The list is keyed by them (`VenueDirectory.merged`): one of two alike would be dropped."""
        names = [row[0] for row in venues()]
        self.assertEqual(sorted(n for n in set(names) if names.count(n) > 1), [])


if __name__ == "__main__":
    unittest.main()
