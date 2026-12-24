"""What `bus_atlas.py` makes of bus routes, on made-up ones. python3 -m unittest test_bus_atlas"""
import base64
import json
import lzma
import struct
import unittest

import bus_atlas as ba
from transit_atlas import Place

PLACE = Place([40.0, -74.1, 40.2, -73.9])
A, B, C, D = (-74.0, 40.05), (-74.0, 40.06), (-74.0, 40.07), (-73.99, 40.06)


def route(ref, *points, **tags):
    return {"properties": {"ref": ref, "network": "Metro", **tags}, "geometry": {"type": "LineString", "coordinates": list(points)}}


def streets(*features):
    """{route numbers on it: how many streets}, and each street's points."""
    routes, found = ba.streets_of(features, PLACE)
    return sorted((tuple(sorted(routes[i] for i in who)), len(points)) for who, points in found)


class Streets(unittest.TestCase):
    def test_a_shared_street_is_one_line_that_knows_both_routes(self):
        self.assertEqual(streets(route("M1", A, B, C), route("M2", A, B, D)), [(("M1",), 2), (("M1", "M2"), 2), (("M2",), 2)])

    def test_both_directions_are_one_street_and_one_route(self):
        self.assertEqual(streets(route("M1", A, B, C), route("M1", C, B, A)), [(("M1",), 3)])

    def test_the_same_number_of_another_company_is_another_route(self):
        self.assertEqual(streets(route("1", A, B), route("1", A, B, network="Other")), [(("1", "1"), 2)])

    def test_only_what_is_in_the_city(self):
        self.assertEqual(streets(route("M1", (-74.0, 41.0), (-74.0, 41.1))), [])

    def test_a_shape_without_points(self):
        self.assertEqual(streets({"properties": {"ref": "M1"}, "geometry": {"type": "GeometryCollection", "geometries": []}},
                                 {"properties": {"ref": "M2"}, "geometry": None}), [])


# What `readsWhatTheScriptPacks` in TransitAtlasTests.swift reads back.
IN_THE_APP = "CwAAAAIAAAAIAAAAAgAAAAIAAAAEAAAAAgAAAAUAAABbIk0xIiwiTTIiXQMCiLn0Ab/UwwP//wAA6AfoB9jYAgABAQA="


class Packing(unittest.TestCase):
    def test_the_bytes_the_app_is_tested_with(self):
        routes, found = ba.streets_of([route("M1", A, B, C), route("M2", A, B)], PLACE)
        lines = sorted((who, [(x / 1e5, y / 1e5) for x, y in points]) for who, points in found)
        self.assertEqual(base64.b64encode(ba.squeeze({"routes": routes, "lines": lines})).decode(), IN_THE_APP)

    def test_a_long_number_takes_more_bytes(self):
        out = bytearray()
        for value in (0, 127, 128, 300):
            ba.varint(out, value)
        self.assertEqual(list(out), [0, 127, 128, 1, 172, 2])
        self.assertEqual([ba.signed(v) for v in (0, -1, 1, -2)], [0, 1, 2, 3])

    def test_the_committed_file(self):
        with open(ba.OUTPUT, "rb") as f:
            data = f.read()
        self.assertEqual(data[:4], b"KTB2")
        size = struct.unpack_from("<I", data, 4)[0]
        cities = json.loads(data[8:8 + size])
        self.assertGreater(len(cities), 140)
        self.assertEqual(8 + size + sum(c["size"] for c in cities), len(data))
        self.assertLess(len(data), 9_000_000)
        for city in cities:
            start = 8 + size + city["at"]
            with self.subTest(city=city["id"]):
                blob = data[start:start + city["size"]]
                self.assertGreater(len(lzma.decompress(blob, memlimit=1024 * 1024)), 32)

    def test_new_cities_unpack_with_a_small_dictionary(self):
        packed = ba.pack([({"id": "example", "name": "Example", "box": [40, -74, 41, -73]},
                           {"routes": ["M1"], "lines": [([0], [A, B])]})])
        start = 8 + struct.unpack_from("<I", packed, 4)[0]
        self.assertGreater(len(lzma.decompress(packed[start:], memlimit=1024 * 1024)), 32)


class Local(unittest.TestCase):
    def test_what_passes_a_stop_by_day(self):
        for tags in ({"network": "MTA"}, {"by_night": "yes"}):
            self.assertTrue(ba.is_local(tags), tags)
        for tags in ({"operator": "FlixBus"}, {"service": "night"}, {"by_night": "only"}, {"state": "proposed"}, {"bus": "school"}, {"name": "Airport hop-on tour"}):
            self.assertFalse(ba.is_local(tags), tags)


if __name__ == "__main__":
    unittest.main()
