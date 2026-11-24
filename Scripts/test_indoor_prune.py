"""python3 -m unittest discover -s Scripts -p 'test_indoor_prune.py'"""
import copy, pathlib, sys, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import indoor_prune as pr  # noqa: E402

LAT, LON = 40.0, -73.0


def node(i, lat=LAT, lon=LON, **tags):
    return {"type": "node", "id": i, "lat": lat, "lon": lon, "tags": tags}


def square(i, lat=LAT, lon=LON, size=0.0001, **tags):
    g = [{"lat": lat, "lon": lon}, {"lat": lat, "lon": lon + size}, {"lat": lat + size, "lon": lon + size},
         {"lat": lat + size, "lon": lon}, {"lat": lat, "lon": lon}]
    return {"type": "way", "id": i, "geometry": g, "tags": tags}


def area(s, w, n, e, cells=((0, 0),)):
    """An inventory venue area: (kind, inside, cells, box)."""
    return ("airport", lambda la, lo: s <= la <= n and w <= lo <= e, list(cells), (s, w, n, e))


EVERYWHERE = area(-90, -180, 90, 180)


def run(elements, areas=None):
    cells = {(0, 0): {"elements": elements}}
    report, dropped = pr.prune_cells(cells, areas or {"V": EVERYWHERE})
    return cells[(0, 0)]["elements"], report, dropped


def by_id(elements):
    return {e["id"]: e for e in elements}


class NamedPlace(unittest.TestCase):
    def test_what_counts(self):
        yes = [
            node(1, aeroway="gate", level="1"),  # no name or ref: the app still lists it as a gate
            node(2, amenity="toilets", level="1"),  # the app calls it "Restroom"
            node(3, shop="clothes", name="Gap", level="1"),
            node(4, amenity="parking_section", ref="E", level="1"),  # labelled by its ref
            square(5, indoor="room", name="Delta Sky Club", level="1"),
            square(6, indoor="corridor", name="Silver Line Busway", level="-2"),
        ]
        no = [
            node(10, shop="electronics", level="0"),  # unnamed
            square(11, indoor="room", level="0"),
            square(12, indoor="area", name="Escalator", level="0-1"),  # a stair, by name
            square(13, indoor="room", name="Emergency Stairs West", level="0"),
            square(14, indoor="room", name="Cafe", level="0;1;2;3;4"),  # a shaft: five floors
            node(15, highway="elevator", name="Lift", level="0;1"),
            node(16, shop="clothes", name="Gap"),  # no floor
            square(17, indoor="wall", name="Wall", level="0"),
        ]
        for el in yes:
            self.assertTrue(pr.named_place(el), el)
        for el in no:
            self.assertFalse(pr.named_place(el), el)

    def test_a_stair_word_inside_a_real_name_is_a_name(self):
        self.assertTrue(pr.named_place(square(1, indoor="room", name="Stairway Coffee", level="1")))


class Prune(unittest.TestCase):
    def test_a_floor_with_only_unnamed_rooms_goes(self):
        els, report, dropped = run([
            node(1, shop="books", name="Hudson", level="1"),
            square(2, indoor="room", level="1"),
            square(3, indoor="room", level="0"),
            square(4, indoor="corridor", level="0;1"),
            square(5, indoor="wall", level="0"),
        ])
        self.assertEqual(report["V"]["removed"], [0.0])
        self.assertEqual(dropped, 2)
        els = by_id(els)
        self.assertEqual(set(els), {1, 2, 4})
        self.assertEqual(els[4]["tags"]["level"], "1")
        self.assertEqual(els[4]["tags"]["level:pruned"], "0")
        self.assertEqual(els[2]["tags"], {"indoor": "room", "level": "1"})

    def test_repeat_on_and_ranges_are_rewritten(self):
        els, _, _ = run([
            node(1, shop="books", name="Hudson", level="-1"),
            square(2, indoor="room", level="-1--2"),
            square(3, indoor="room", level="-1", repeat_on="-2;-3"),
        ])
        els = by_id(els)
        self.assertEqual(els[2]["tags"]["level"], "-1")
        self.assertEqual(els[2]["tags"]["level:pruned"], "-2")
        self.assertNotIn("repeat_on", els[3]["tags"])
        self.assertEqual(els[3]["tags"]["level:pruned"], "-3;-2")

    def test_gates_keep_their_floor_even_unnamed(self):
        els, report, _ = run([
            node(1, aeroway="gate", level="2"),
            node(2, shop="books", name="Hudson", level="1"),
            square(3, indoor="room", level="2"),
        ])
        self.assertNotIn("V", report)
        self.assertEqual(set(by_id(els)), {1, 2, 3})

    def test_stairs_and_shafts_stay_whole_while_the_venue_keeps_a_floor(self):
        stairs = square(2, highway="steps", level="0;1")
        shaft = square(3, indoor="room", level="0;1;2;3;4;5")
        lift = node(4, highway="elevator", level="0;1")
        els, report, _ = run([node(1, shop="books", name="Hudson", level="1"), stairs, shaft, lift])
        self.assertNotIn("V", report)  # stairs and shafts list no floor
        els = by_id(els)
        self.assertEqual(els[2]["tags"], {"highway": "steps", "level": "0;1"})
        self.assertEqual(els[3]["tags"]["level"], "0;1;2;3;4;5")

    def test_a_venue_with_nothing_named_keeps_no_floor(self):
        # CVG, OAK, SAT: gates with no floor, stairs, lifts and unnamed rooms.
        els, report, dropped = run([
            node(1, aeroway="gate", ref="B1"),
            square(2, highway="steps", level="0;1"),
            node(3, highway="elevator", level="0;1;2"),
            square(4, indoor="room", level="2"),
            square(5, aeroway="terminal", name="Terminal"),
        ])
        # Only the room's floor is listed; the stairs' and lift's would be once it went.
        self.assertEqual(report["V"]["removed"], [2.0])
        self.assertEqual(dropped, 3)
        self.assertEqual(set(by_id(els)), {1, 5})
        self.assertEqual(pr.listed_floors(els), [])

    def test_every_copy_of_an_element_is_pruned_alike(self):
        room = square(2, indoor="room", level="0;1")
        cells = {(0, 0): {"elements": [node(1, shop="books", name="Hudson", level="1"), room]},
                 (0, 1): {"elements": [copy.deepcopy(room)]}}
        pr.prune_cells(cells, {"V": area(-90, -180, 90, 180, cells=((0, 0), (0, 1)))})
        self.assertEqual(cells[(0, 0)]["elements"][1], cells[(0, 1)]["elements"][0])
        self.assertEqual(cells[(0, 1)]["elements"][0]["tags"]["level"], "1")

    def test_idempotent(self):
        elements = [
            node(1, shop="books", name="Hudson", level="1"),
            square(2, indoor="room", level="0;1"),
            square(3, indoor="room", level="0"),
            square(4, highway="steps", level="0;1"),
        ]
        once, _, _ = run(elements)
        twice, report, dropped = run(copy.deepcopy(once))
        self.assertEqual(once, twice)
        self.assertEqual((report, dropped), ({}, 0))

    def test_named_places_are_never_changed(self):
        elements = [node(1, shop="books", name="Hudson", level="1"),
                    square(2, indoor="room", name="Lounge", level="0;1"),
                    node(3, amenity="toilets", level="2")]
        before = copy.deepcopy(elements)
        els, report, _ = run(elements)
        self.assertEqual(els, before)
        self.assertEqual(report, {})


class Overlap(unittest.TestCase):
    """Back Bay Station's circle takes in Copley Place corridors on Prudential Center's floors."""

    def setUp(self):
        self.areas = {"Station": area(39.9, -73.1, 40.0005, -72.9995), "Mall": area(39.9995, -73.0005, 40.1, -72.9)}
        self.elements = [
            node(1, LAT - 0.001, LON - 0.001, shop="books", name="News", level="0"),  # station only
            node(2, LAT + 0.001, LON + 0.001, shop="clothes", name="Gap", level="2"),  # mall only
            square(3, LAT - 0.00005, LON - 0.00005, indoor="corridor", level="0;2"),  # in both
            square(4, LAT - 0.001, LON - 0.001, indoor="room", level="2"),  # station only, unnamed
        ]

    def test_an_element_in_two_venues_keeps_either_venues_floors(self):
        cells = {(0, 0): {"elements": self.elements}}
        report, dropped = pr.prune_cells(cells, self.areas)
        els = by_id(cells[(0, 0)]["elements"])
        self.assertEqual(els[3]["tags"]["level"], "0;2")  # the mall keeps 2
        self.assertNotIn(4, els)  # the station keeps no 2 of its own
        self.assertEqual(report["Station"]["removed"], [2.0])
        b = pr.Bundle(cells, self.areas)
        self.assertEqual(b.listed("Station"), [0.0])  # the corridor's 2 is credited to the mall
        self.assertEqual(b.listed("Mall"), [2.0])  # and its 0 to the station
        self.assertEqual((b.unnamed("Station"), b.unnamed("Mall")), ([], []))

    def test_a_floor_neither_venue_keeps_counts_for_both(self):
        self.elements[2]["tags"]["level"] = "0;5"
        b = pr.Bundle({(0, 0): {"elements": self.elements}}, self.areas)
        self.assertIn(5.0, b.unnamed("Station"))
        self.assertIn(5.0, b.unnamed("Mall"))


class Stations(unittest.TestCase):
    """IndoorMapParsing.isIndoorLandside: a floored station inside an outline is on the plan."""

    def terminal(self):
        return square(100, LAT - 0.001, LON - 0.001, size=0.002, aeroway="terminal", name="Terminal")

    def test_a_named_station_inside_a_terminal_keeps_its_floor(self):
        # SEA's satellite trains ("S Gates") on B1.
        els, report, _ = run([self.terminal(), node(1, shop="books", name="Hudson", level="1"),
                              node(2, railway="station", public_transport="station", name="S Gates", level="-1"),
                              square(3, indoor="area", level="-1")])
        self.assertNotIn("V", report)
        self.assertEqual(by_id(els)[3]["tags"]["level"], "-1")

    def test_an_unnamed_one_inside_lists_its_floor_and_loses_it_but_stays(self):
        # Washington Union Station's bus station on 1.
        els, report, dropped = run([self.terminal(), node(1, shop="books", name="Hudson", level="0"),
                                    node(2, amenity="bus_station", public_transport="station", level="1")])
        self.assertEqual(report["V"]["removed"], [1.0])
        self.assertEqual(dropped, 0)
        self.assertEqual(by_id(els)[2]["tags"], {"amenity": "bus_station", "public_transport": "station",
                                                 "level:pruned": "1"})

    def test_one_outside_every_outline_is_a_ground_place(self):
        # The Blue Line's "O'Hare", under the car park outside ORD's terminals.
        station = node(2, LAT + 0.01, LON + 0.01, railway="station", name="O'Hare", level="-2")
        els, report, _ = run([self.terminal(), node(1, shop="books", name="Hudson", level="1"),
                              station, square(3, indoor="room", level="-2")])
        self.assertEqual(report["V"]["removed"], [-2.0])
        self.assertEqual(by_id(els)[2]["tags"]["level"], "-2")  # untouched
        self.assertNotIn(3, by_id(els))

    def test_a_relation_outline_counts(self):
        ring = square(0, LAT - 0.001, LON - 0.001, size=0.002)["geometry"]
        rel = {"type": "relation", "id": 100, "tags": {"type": "multipolygon", "aeroway": "terminal"},
               "members": [{"role": "outer", "geometry": ring[:3]}, {"role": "outer", "geometry": ring[2:]}]}
        els, report, _ = run([rel, node(1, shop="books", name="Hudson", level="1"),
                              node(2, railway="station", name="Skylink", level="2")])
        self.assertNotIn("V", report)


class Edges(unittest.TestCase):
    def test_a_named_shop_on_many_floors_is_never_stripped(self):
        shop = node(2, shop="department_store", name="Macy's", level="0;1;2;3;4")
        els, _, dropped = run([square(1, highway="steps", level="0;1"), shop])
        self.assertEqual(by_id(els)[2]["tags"]["level"], "0;1;2;3;4")
        self.assertEqual(dropped, 1)

    def test_a_lift_node_lists_no_floor(self):
        els = [square(1, indoor="room", name="Lounge", level="1"), node(2, highway="elevator", level="0;1;2")]
        self.assertEqual(pr.listed_floors(els), [1.0])

    def test_names_limit_what_is_changed(self):
        cells = {(0, 0): {"elements": [node(1, LAT, LON, shop="books", name="A", level="1"),
                                       square(2, LAT, LON, indoor="room", level="0"),
                                       node(3, LAT + 1, LON, shop="books", name="B", level="1"),
                                       square(4, LAT + 1, LON, indoor="room", level="0")]}}
        areas = {"A": area(39.5, -73.5, 40.5, -72.5), "B": area(40.5, -73.5, 41.5, -72.5)}
        report, _ = pr.prune_cells(cells, areas, names=["A"])
        self.assertEqual(list(report), ["A"])
        self.assertEqual(set(by_id(cells[(0, 0)]["elements"])), {1, 3, 4})

    def test_enrich_after_prune_changes_nothing(self):
        import indoor_enrich as en
        gates = [node(i, LAT, LON + i * 0.00035, aeroway="gate", ref=f"G{i}", level="1") for i in range(1, 5)]
        gates.append(node(9, LAT, LON + 0.0035, aeroway="gate", ref="G9", **{"level:ways": "0"}))
        elements = gates + [square(10, indoor="room", level="0;1"), square(11, indoor="corridor", level="0")]
        cells = {(0, 0): {"elements": elements}}
        pr.prune_cells(cells, {"V": EVERYWHERE})
        before = copy.deepcopy(cells)
        en.enrich_cells(cells, "V", True, None)
        self.assertEqual(cells, before)
        self.assertEqual(pr.prune_cells(cells, {"V": EVERYWHERE}), ({}, 0))


class Listed(unittest.TestCase):
    def test_mirrors_floor_values(self):
        # Stairs, lifts and shafts list no floor while anything else does; walls do.
        els = [square(1, indoor="room", level="1"), square(2, highway="steps", level="0;1;2"),
               square(3, indoor="room", level="1;2;3;4;5"), square(4, indoor="wall", level="7")]
        self.assertEqual(pr.listed_floors(els), [1.0, 7.0])
        self.assertEqual(pr.listed_floors(els[1:2]), [0.0, 1.0, 2.0])


if __name__ == "__main__":
    unittest.main()
