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

    def test_a_way_with_a_missing_point_is_skipped_and_its_old_copy_kept(self):
        def broken(i, tags):
            return {**way(i, tags), "geometry": way(i, tags)["geometry"][:2] + [None] + way(i, tags)["geometry"][3:]}
        self.assertIsNone(sync.inv.centre(broken(20, {})))
        shop, room = {"shop": "gift", "name": "Gifts"}, {"indoor": "room", "level": "1", "name": "Hall"}
        old = [way(21, room)]
        now, counts = run(old, [TERMINAL, broken(20, shop), broken(21, room), broken(22, room),
                                broken(23, {"aeroway": "terminal", "building": "yes", "name": "Terminal 9"}),
                                node(24, {"amenity": "cafe", "name": "Beans"})])
        self.assertEqual(set(now), {("way", 1), ("way", 21), ("node", 24)})
        self.assertEqual(now["way", 21], old[0])
        self.assertNotIn(("way", 21), counts)
        self.assertEqual(now["node", 24]["tags"]["within:terminal"], "Terminal 4")
        # The terminal's own outline has the gap: its places stay in it, by the outline on hand.
        now, counts = run([TERMINAL, now["node", 24]], [broken(1, TERMINAL["tags"]), node(24, {"amenity": "cafe", "name": "Beans"})])
        self.assertEqual((set(now), counts), ({("way", 1), ("node", 24)}, {}))

    def test_a_relation_with_no_usable_outline_is_left_out(self):
        points = [{"lat": a, "lon": b} for a, b in SQUARE]
        shop = {"type": "relation", "id": 11, "tags": {"shop": "gift", "name": "Gifts"},
                "members": [{"type": "way", "ref": 12, "role": "outer", "geometry": points}]}
        self.assertIn(("relation", 11), run([], [TERMINAL, shop])[0])
        # One member of two broken: what's left isn't its outline, so the copy on hand stays.
        held = run([], [TERMINAL, shop])[0]["relation", 11]
        half = {**shop, "members": shop["members"] + [{"type": "way", "ref": 13, "role": "outer", "geometry": points[:2] + [None]}]}
        self.assertNotIn(("relation", 11), run([], [TERMINAL, half])[0])
        now, counts = run([TERMINAL, held], [TERMINAL, half])
        self.assertEqual((now["relation", 11], counts), (held, {}))
        shop["members"][0]["geometry"] = points + [None]
        self.assertNotIn(("relation", 11), run([], [TERMINAL, shop])[0])

    def test_what_osm_removed_is_retired_and_what_moved_is_moved(self):
        gate = node(9, {"aeroway": "gate", "ref": "1"})
        moved = node(9, {"aeroway": "gate", "ref": "1"}, (40.004, -73.996))
        now, actions = run([TERMINAL, gate, node(10, {"aeroway": "gate", "ref": "2"})], [TERMINAL, moved])
        self.assertEqual(now["node", 9]["lat"], 40.004)
        self.assertNotIn(("node", 10), now)
        self.assertEqual(actions["node", 10], "retired")

    def test_a_place_that_moves_to_another_cell_leaves_the_old_ones(self):
        cells = {rc: {"elements": []} for rc in fv.cells_in(BOX)}
        def holding():
            return {rc for rc, data in cells.items() for e in data["elements"] if e["id"] == 9}
        def reached(e):
            return {rc for rc in cells if fv.touches(e, fv.cell_box(*rc))}
        gate, moved = node(9, {"aeroway": "gate", "ref": "1"}), node(9, {"aeroway": "gate", "ref": "1"}, (40.009, -73.990))
        self.assertNotEqual(reached(gate), reached(moved))
        for where in (gate, moved, moved):
            sync.sync(cells, [TERMINAL, where], BOX)
            self.assertEqual(holding(), reached(where))
            self.assertEqual(sum(e["id"] == 9 for d in cells.values() for e in d["elements"]), len(reached(where)), "once a cell")

    def test_a_cell_is_reached_by_the_shape_not_its_box(self):
        ell = way(1, {}, [(0, 0), (0, 9), (1, 9), (1, 1), (9, 1), (9, 0), (0, 0)])
        self.assertTrue(sync.reaches(ell, (0.5, 5, 2, 6)))
        self.assertFalse(sync.reaches(ell, (5, 5, 6, 6)), "in its box, not in it")
        block = [(0, 0), (0, 9), (9, 9), (9, 0), (0, 0)]
        self.assertTrue(sync.reaches(way(1, {}, block), (4, 4, 5, 5)), "a cell wholly inside")
        court = {"type": "relation", "id": 1, "members": [{"role": role, "geometry": way(1, {}, ring)["geometry"]} for role, ring in
                 (("outer", block), ("inner", [(2, 2), (2, 7), (7, 7), (7, 2), (2, 2)]))]}
        self.assertFalse(sync.reaches(court, (4, 4, 5, 5)), "wholly in its courtyard")
        self.assertTrue(sync.reaches(court, (6, 6, 8, 8)))

    def test_a_partial_snapshot_is_refused(self):
        whole = {"osm3s": {"timestamp_osm_base": "2026-12-22T00:00:00Z"}, "elements": [TERMINAL]}
        self.assertEqual(sync.checked(whole), [TERMINAL])
        for broken in ({**whole, "remark": "timed out"}, {**whole, "elements": []}, {"elements": [TERMINAL]}):
            with self.assertRaises(SystemExit):
                sync.checked(broken)
        sync.check_retired("JFK", 49, 900)
        with self.assertRaises(SystemExit):
            sync.check_retired("JFK", 400, 900)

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

    def test_each_element_is_in_every_cell_it_reaches(self):
        for airport in nyc.BOUNDS:
            cells = sync.load_cells(airport)[1]
            for rc, data in cells.items():
                for e in data["elements"]:
                    if sync.MARK in e["tags"] or e["tags"].get("aeroway") == "gate":
                        self.assertTrue(fv.touches(e, fv.cell_box(*rc)), (airport, rc, sync.key(e)))
            # The other way round for the outlines, which decide what terminal a place is in.
            outlines = {sync.key(e): e for d in cells.values() for e in d["elements"] if e["tags"].get("aeroway") == "terminal"}
            for k, e in outlines.items():
                for rc, data in cells.items():
                    if sync.reaches(e, fv.cell_box(*rc)):
                        self.assertIn(k, {sync.key(x) for x in data["elements"]}, (airport, rc))

    def test_jfk_terminal_7_is_gone(self):
        self.assertEqual([t for t in self.airports["JFK"].values() if "Terminal 7" in json.dumps(t)], [])


if __name__ == "__main__":
    unittest.main()
