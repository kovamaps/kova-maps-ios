"""What `bus_atlas.py` makes of bus routes, on made-up ones. python3 -m unittest test_bus_atlas"""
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


class Local(unittest.TestCase):
    def test_what_passes_a_stop_by_day(self):
        for tags in ({"network": "MTA"}, {"by_night": "yes"}):
            self.assertTrue(ba.is_local(tags), tags)
        for tags in ({"operator": "FlixBus"}, {"service": "night"}, {"by_night": "only"}, {"state": "proposed"}, {"bus": "school"}, {"name": "Airport hop-on tour"}):
            self.assertFalse(ba.is_local(tags), tags)


if __name__ == "__main__":
    unittest.main()
