"""nyc_airport_sync.py: what it adds, refreshes and retires, and that it never makes up a floor."""
import datetime, json, unittest

import fetch_indoor_venues as fv
import nyc_airport_sync as sync
import nyc_airports as nyc

BOX = (40.0, -74.0, 40.012, -73.988)
SQUARE = [(40.002, -73.998), (40.002, -73.994), (40.005, -73.994), (40.005, -73.998), (40.002, -73.998)]


def way(i, tags, ring=SQUARE):
    return {"type": "way", "id": i, "tags": tags, "geometry": [{"lat": a, "lon": b} for a, b in ring]}


def node(i, tags, at=(40.003, -73.996)):
    return {"type": "node", "id": i, "tags": tags, "lat": at[0], "lon": at[1]}


TERMINAL = way(1, {"aeroway": "terminal", "building": "yes", "name": "Terminal 4"})


def run(old, snapshot):
    cells = {rc: {"elements": [e for e in old if fv.touches(e, fv.cell_box(*rc))]} for rc in fv.cells_in(BOX)}
    counts = sync.sync(cells, snapshot, BOX)
    return {sync.key(e): e for data in cells.values() for e in data["elements"]}, {k: a for a, k in counts}


class Sync(unittest.TestCase):
    def test_a_place_with_no_floor_is_kept_without_one(self):
        now, _ = run([], [TERMINAL, node(2, {"amenity": "cafe", "name": "Beans"})])
        tags = now["node", 2]["tags"]
        self.assertEqual(tags["within:terminal"], "Terminal 4")
        self.assertFalse({"level", "level:inferred", "repeat_on"} & tags.keys())

    def test_only_public_named_places_inside_an_open_terminal(self):
        former = way(3, {"aeroway": "terminal", "name": "Former Terminal A"}, [(a + 0.005, b) for a, b in SQUARE])
        now, _ = run([], [TERMINAL, former,
                          node(4, {"amenity": "cafe"}), node(5, {"shop": "gift", "name": "Staff", "access": "employees"}),
                          node(6, {"shop": "gift", "name": "Outside"}, (40.001, -73.990)),
                          node(7, {"shop": "gift", "name": "In the old one"}, (40.009, -73.996)), node(8, {"amenity": "toilets"})])
        self.assertEqual({i for t, i in now if t == "node"}, {8})

    def test_what_osm_removed_is_retired_and_what_moved_is_moved(self):
        gate = node(9, {"aeroway": "gate", "ref": "1"})
        moved = node(9, {"aeroway": "gate", "ref": "1"}, (40.004, -73.996))
        now, actions = run([TERMINAL, gate, node(10, {"aeroway": "gate", "ref": "2"})], [TERMINAL, moved])
        self.assertEqual(now["node", 9]["lat"], 40.004)
        self.assertNotIn(("node", 10), now)
        self.assertEqual(actions["node", 10], "retired")

    def test_a_floor_our_scripts_inferred_stands_until_osm_reports_one(self):
        old = {"tags": {"aeroway": "gate", "ref": "1", "level": "2", "level:inferred": "terminal"}}
        self.assertEqual(sync.refreshed(old, {"tags": {"aeroway": "gate", "ref": "1"}})["tags"]["level:inferred"], "terminal")
        now = sync.refreshed(old, {"tags": {"aeroway": "gate", "ref": "1", "level": "3"}})["tags"]
        self.assertEqual((now["level"], "level:inferred" in now), ("3", False))

    def test_a_stale_mirror_is_refused(self):
        now = datetime.datetime(2026, 12, 22, tzinfo=datetime.timezone.utc)
        self.assertTrue(sync.is_fresh("2026-12-21T22:00:00Z", now))
        self.assertFalse(sync.is_fresh("2026-07-28T00:00:00Z", now))


class Cells(unittest.TestCase):
    """The committed cells."""
    @classmethod
    def setUpClass(cls):
        cls.airports = {a: {sync.key(e): e["tags"] for c in sync.load_cells(a)[1].values() for e in c["elements"]} for a in nyc.BOUNDS}

    def test_places_with_no_floor(self):
        counts = {a: sum(sync.MARK in t for t in tags.values()) for a, tags in self.airports.items()}
        self.assertEqual(counts, {"JFK": 109, "LGA": 82, "EWR": 165})
        for tags in self.airports.values():
            for t in tags.values():
                if sync.MARK in t:
                    self.assertFalse({"level", "level:inferred", "repeat_on"} & t.keys(), t)
                    self.assertFalse(t[sync.MARK].startswith("Former"), t)

    def test_jfk_terminal_7_is_gone(self):
        self.assertEqual([t for t in self.airports["JFK"].values() if "Terminal 7" in json.dumps(t)], [])


if __name__ == "__main__":
    unittest.main()
