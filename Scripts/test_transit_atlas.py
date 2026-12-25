"""What `transit_atlas.py` makes of routes, on made-up ones. python3 -m unittest test_transit_atlas"""
import json
import struct
import unittest
import zlib

import transit_atlas as ta

BOX = [40.0, -74.1, 40.2, -73.9]


def relation(id_, ways, stops=(), **tags):
    members = [{"type": "way", "ref": w, "role": ""} for w in ways] + [{"type": "node", "ref": n, "role": "stop"} for n in stops]
    return {"type": "relation", "id": id_, "tags": {"route": "subway", "network": "Metro", **tags}, "members": members}


def way(id_, points, **tags):
    return {"type": "way", "id": id_, "tags": tags, "geometry": [{"lat": a, "lon": o} for a, o in points]}


def node(id_, lat, lon, **tags):
    return {"type": "node", "id": id_, "lat": lat, "lon": lon, "tags": tags}


def lines(elements, box=BOX, taken=()):
    place = ta.Place(box, taken)
    return ta.lines_of(ta.trunks(ta.osm_routes(elements, place)), place)


def decode(path):
    out, at, lat, lon = [], 0, 0, 0
    while at < len(path):
        pair = []
        for _ in range(2):
            value = shift = 0
            while True:
                byte = ord(path[at]) - 63
                at += 1
                value |= (byte & 31) << shift
                shift += 5
                if byte < 32:
                    break
            pair.append(~(value >> 1) if value & 1 else value >> 1)
        lat, lon = lat + pair[0], lon + pair[1]
        out.append((lat / 1e5, lon / 1e5))
    return out


NORTH = [(40.05, -74.0), (40.1, -74.0)]
BESIDE = [(40.05, -73.9999), (40.1, -73.9999)]        # about 9 m east


class Tunnels(unittest.TestCase):
    # Leaves the drawn line, runs about 130 m east of it for a kilometre and comes back.
    OTHER = [(40.02, -74.0), (40.05, -74.0), (40.052, -73.9985), (40.06, -73.9985), (40.062, -74.0), (40.1, -74.0)]

    def drawn(self, **tags):
        found = lines([relation(1, [1], ref="A", colour="#ff0000", **tags), relation(2, [2], ref="A", colour="#ff0000", **tags),
                       way(1, [(40.0, -74.0), (40.12, -74.0)]), way(2, self.OTHER)])
        return len(found)

    def test_the_other_directions_tunnel_is_the_same_line(self):
        self.assertEqual(self.drawn(), 1)

    def test_a_trams_other_street_is_drawn(self):
        self.assertGreater(self.drawn(route="tram"), 1)

    def test_a_ride_for_tourists_is_not_transit(self):
        self.assertEqual(self.drawn(route="train", usage="tourism"), 0)


class Names(unittest.TestCase):
    def test_colours(self):
        self.assertEqual(ta.colour_of("#0062cf"), "0062CF")
        self.assertEqual(ta.colour_of("#abc"), "AABBCC")
        self.assertEqual(ta.colour_of("red;blue"), ta.NAMED["red"])
        self.assertIsNone(ta.colour_of("chartreuse-ish"))
        self.assertIsNone(ta.colour_of(None))

    def test_the_operators_colour_when_the_map_has_none(self):
        for mode, tags, colour in [("ferry", {"network": "San Francisco Bay Ferry", "name": "Vallejo => San Francisco"}, "008C99"),
                                   ("ferry", {"network": "AT", "operator": "Fullers360", "ref": "DEV"}, "00B1BF"),
                                   ("rail", {"network": "National Rail", "operator": "South Western Railway", "name": "SWR: Waterloo => Shepperton"}, "24398C"),
                                   ("rail", {"operator": "東日本旅客鉄道"}, "0A8C0D"),
                                   ("rail", {"network": "National Rail"}, None), ("ferry", {"operator": "Southeastern"}, None)]:
            self.assertEqual(ta.known_colour(mode, tags), colour, tags)
        for _, _, _, colour in ta.KNOWN:
            self.assertRegex(colour, "^[0-9A-F]{6}$")

    def test_long_distance_trains(self):
        for name in ("のぞみ: 東京 -> 博多", "Rajdhani Express 12432", "G12：北京 -> 上海", "Ankara - İstanbul YHT Hattı", "Train 12951: Mumbai"):
            self.assertTrue(ta.is_intercity({"name": name}), name)
        for name in ("C5: Móstoles - Humanes", "Train 64425: Ghaziabad-New Delhi Local", "S5: Hagen => Dortmund", "S106：乔庄东 -> 良乡"):
            self.assertFalse(ta.is_intercity({"name": name}), name)

    def test_refs(self):
        self.assertEqual(ta.ref_of({"ref": "<6>"}), "6")
        self.assertEqual(ta.ref_of({"ref": "2号线"}), "2")
        self.assertEqual(ta.ref_of({"ref": "Line 4"}), "4")
        self.assertEqual(ta.ref_of({"ref": "Victoria"}), "Victoria")

    def test_what_fits_a_badge(self):
        for ref in ("A", "12", "U2", "RB23", "T3a"):
            self.assertTrue(ta.is_badge(ref), ref)
        for ref in ("", "Bond", "Victoria"):
            self.assertFalse(ta.is_badge(ref), ref)


class Lines(unittest.TestCase):
    def test_two_tracks_of_a_colour_are_one_line(self):
        got = lines([way(1, NORTH), way(2, BESIDE[::-1]), relation(1, [1], ref="A", colour="#0062CF"), relation(2, [2], ref="C", colour="#0062CF")])
        self.assertEqual(len(got), 1)
        self.assertEqual(got[0]["r"], ["A", "C"])
        self.assertEqual(got[0]["s"], 0)

    def test_two_colours_lie_side_by_side_whichever_way_each_is_drawn(self):
        for second in (BESIDE, BESIDE[::-1]):
            got = lines([way(1, NORTH), way(2, second), relation(1, [1], ref="A", colour="#0062CF"), relation(2, [2], ref="B", colour="#EB6800")])
            self.assertEqual(len(got), 2)
            # To the right of each path; the east side is the right going north, the left going south.
            east = []
            for line in got:
                path = decode(line["p"])
                east.append(line["s"] if path[-1][0] > path[0][0] else -line["s"])
            self.assertEqual(sorted(east), [-0.5, 0.5])

    def test_a_branch_adds_only_itself(self):
        got = lines([way(1, NORTH), way(2, [(40.075, -74.0), (40.1, -73.95)]), way(3, [(40.05, -74.0), (40.075, -74.0)]),
                     relation(1, [1], ref="A", colour="#0062CF"), relation(2, [3, 2], ref="A", colour="#0062CF")])
        self.assertEqual(len(got), 2)
        self.assertLess(min(abs(p[0] - 40.075) for p in decode(got[1]["p"])), 0.002)

    def test_clipped_to_the_city_and_to_the_one_before(self):
        long = [way(1, [(39.5, -74.0), (40.5, -74.0)]), relation(1, [1], ref="A", colour="#0062CF")]
        lats = [p[0] for l in lines(long) for p in decode(l["p"])]
        self.assertGreaterEqual(min(lats), 39.999)
        self.assertLessEqual(max(lats), 40.201)
        lats = [p[0] for l in lines(long, taken=[[40.1, -75, 41, -73]]) for p in decode(l["p"])]
        self.assertLessEqual(max(lats), 40.101)

    def test_four_branches_of_a_railway_are_one_trunk(self):
        ways, routes = [], []
        for i, name in enumerate(("Babylon", "Hempstead", "Montauk", "Oyster Bay")):
            ways.append(way(i, [(40.05, -74.0), (40.1, -74.0), (40.15, -74.05 + i * 0.03)]))
            routes.append(relation(i, [i], route="train", network="LIRR", ref=name, colour=f"#1{i}2030"))
        got = lines(ways + routes)
        self.assertIn(ta.TRUNK["LIRR"], {l["c"] for l in got})
        self.assertEqual({l["n"] for l in got if l["c"] != ta.TRUNK["LIRR"]} - {""}, {"Babylon", "Hempstead", "Montauk", "Oyster Bay"})

    def test_not_intercity_nor_unbuilt(self):
        got = lines([way(1, NORTH), relation(1, [1], route="train", network="Amtrak", ref="Acela"),
                     relation(2, [1], ref="Z", state="proposed")])
        self.assertEqual(got, [])

    def test_a_side_is_changed_gradually(self):
        keys = ta.ease([(0.0, ("A",))] * 12 + [(1.0, ("A",))] * 12)
        sides = [k[0] for k in keys]
        self.assertEqual(sides, sorted(sides))
        self.assertLess(max(b - a for a, b in zip(sides, sides[1:])), 0.3)


class Stations(unittest.TestCase):
    def build(self, elements):
        place = ta.Place(BOX)
        return ta.stations_of(ta.osm_routes(elements, place), place)

    def test_one_station_for_its_platforms_with_every_line(self):
        got = self.build([node(1, 40.1, -74.0, name="Main St"), node(2, 40.1004, -74.0, name="Main Street"),
                          relation(1, [], [1], ref="A", colour="#0062CF"), relation(2, [], [2], ref="B", colour="#EB6800")])
        self.assertEqual(len(got), 1)
        self.assertEqual(got[0]["b"], [["A", "0062CF"], ["B", "EB6800"]])

    def test_the_same_name_across_town_is_another(self):
        got = self.build([node(1, 40.1, -74.0, name="23 St"), node(2, 40.1, -73.99, name="23 St"), relation(1, [], [1, 2], ref="A")])
        self.assertEqual(len(got), 2)

    def test_a_railway_station_wears_its_operators_name(self):
        got = self.build([node(1, 40.1, -74.0, name="Jamaica"), relation(1, [], [1], route="train", network="LIRR", ref="Babylon", colour="#00985F")])
        self.assertEqual(got[0]["b"], [["LIRR", "0039A6"]])

    def test_entrances(self):
        place = ta.Place(BOX)
        official = [{"entry_allowed": "YES", "entrance_latitude": "40.1", "entrance_longitude": "-74.0", "entrance_type": "Elevator"},
                    {"entry_allowed": "NO", "entrance_latitude": "40.11", "entrance_longitude": "-74.0", "entrance_type": "Stair"}]
        osm = [node(1, 40.1001, -74.0, ref="1"), node(2, 40.15, -74.0, ref="B2"), node(3, 40.16, -74.0, access="private"), node(4, 41, -74.0)]
        self.assertEqual(ta.entrances_of(osm, official, place), [[40.1, -74.0, 1, ""], [40.15, -74.0, 0, "B2"]])

    def test_a_way_out_is_not_a_way_in(self):
        place = ta.Place(BOX)
        out = {"entry_allowed": "NO", "entrance_latitude": "40.1", "entrance_longitude": "-74.0", "entrance_type": "Stair"}
        # The MTA's exit (3 m from OSM's node for it), an entrance 11 m from that node, one across the
        # street, and an exit only OSM knows with an entrance beside it.
        osm = [node(1, 40.10003, -74.0), node(2, 40.10007, -74.0, ref="A"), node(3, 40.1004, -74.0, ref="B"),
               node(4, 40.15, -74.0, entrance="exit"), node(5, 40.1501, -74.0, entrance="yes", ref="C")]
        self.assertEqual(ta.entrances_of(osm, [out], place), [[40.10007, -74.0, 0, "A"], [40.1004, -74.0, 0, "B"], [40.1501, -74.0, 0, "C"]])
        # An exit OSM doesn't have takes nothing with it, and one without a place is passed over.
        far = {**out, "entrance_latitude": "40.12"}
        self.assertEqual(len(ta.entrances_of(osm, [far, {"entry_allowed": "NO"}], place)), 4)
        # Nor does one OSM lacks beside an entrance it has, a step or a street's width away.
        for tags in ({"entrance": "yes", "ref": "A"}, {"ref": "A"}, {"entrance": "main"}, {}):
            self.assertEqual(ta.entrances_of([node(2, 40.10007, -74.0, **tags)], [out], place), [[40.10007, -74.0, 0, tags.get("ref", "")]])
        for tags in ({"entrance": "yes"}, {"ref": "A"}):       # 4 m off
            self.assertEqual(len(ta.entrances_of([node(2, 40.10004, -74.0, **tags)], [out], place)), 1)
        # On the same spot it is the exit, whatever OSM calls it; a little off, when nothing says otherwise.
        self.assertEqual(ta.entrances_of([node(2, 40.10001, -74.0, entrance="yes")], [out], place), [])
        self.assertEqual(ta.entrances_of([node(2, 40.10005, -74.0, description="Downtown trains")], [out], place), [])
        # The MTA's own entrance right beside its exit stays.
        inward = {**out, "entry_allowed": "YES", "entrance_latitude": "40.10005"}
        self.assertIn([40.10005, -74.0, 0, ""], ta.entrances_of(osm, [out, inward], place))


class Pack(unittest.TestCase):
    def test_round_trip(self):
        data = {"lines": [], "stations": [{"n": "Málaga"}], "entrances": []}
        packed = ta.pack([({"id": "a", "name": "A", "box": BOX}, data)] * 2)
        self.assertEqual(packed[:4], b"KTA1")
        size = struct.unpack("<I", packed[4:8])[0]
        index = json.loads(packed[8:8 + size])
        last = index[1]
        self.assertEqual(8 + size + last["at"] + last["size"], len(packed))
        self.assertEqual(json.loads(zlib.decompress(packed[8 + size + last["at"]:], -15)), data)


if __name__ == "__main__":
    unittest.main()
