"""What `transit_recolour.py` does to made-up lines. python3 -m unittest test_transit_recolour"""
import unittest

import transit_atlas as ta
import transit_recolour as tr

CITY = {"id": "x", "name": "X", "box": [40.0, -74.1, 40.2, -73.9]}
PLAIN = ta.PLAIN["rail"]


def path(lon, south=40.02, north=40.12):
    return ta.encode([(lon, south), (lon, north)])


def line(colour=PLAIN, lon=-74.0, mode="rail", refs=()):
    return {"c": colour, "m": mode, "s": 0.0, "r": list(refs), "n": "", "p": path(lon)}


def route(lon=-74.0, south=40.0, north=40.15, **tags):
    return {"properties": {"route": "train", **tags}, "geometry": {"type": "LineString", "coordinates": [[lon, south], [lon, north]]}}


def after(lines, features, stations=()):
    return tr.recolour(CITY, {"lines": lines, "stations": list(stations), "entrances": []}, features)


class Lines(unittest.TestCase):
    def colours(self, *args):
        return [l["c"] for l in after(*args)["lines"]]

    def test_a_plain_line_takes_the_colour_beside_it(self):
        self.assertEqual(self.colours([line()], [route(colour="#123456")]), ["123456"])
        self.assertEqual(self.colours([line()], [route(operator="Southeastern")]), ["389CFF"])

    def test_a_coloured_line_and_an_unknown_one_stay(self):
        self.assertEqual(self.colours([line("ABCDEF")], [route(colour="#123456")]), ["ABCDEF"])
        self.assertEqual(self.colours([line()], [route(operator="Nobody")]), [PLAIN])
        self.assertEqual(self.colours([line()], [route(lon=-73.95, colour="#123456")]), [PLAIN])

    def test_another_mode_does_not_colour_it(self):
        self.assertEqual(self.colours([line()], [{**route(colour="#123456"), "properties": {"route": "tram", "colour": "#123456"}}]), [PLAIN])

    def test_only_the_stretch_beside_it(self):
        found = after([line()], [route(north=40.07, colour="#123456"), route(operator="Nobody")])["lines"]
        self.assertEqual([l["c"] for l in found], ["123456", PLAIN])
        self.assertAlmostEqual(tr.decode(found[0]["p"])[-1][0], 40.07, places=2)

    def test_track_of_long_distance_trains_alone_goes(self):
        self.assertEqual(self.colours([line()], [route(name="のぞみ: 東京 -> 博多")]), [])
        self.assertEqual(self.colours([line()], [route(name="のぞみ"), route(operator="Nobody")]), [PLAIN])

    def test_not_drawn_twice_beside_its_own_colour(self):
        self.assertEqual(self.colours([line("123456", lon=-73.9999), line()], [route(colour="#123456")]), ["123456"])

    def test_its_own_ref_says_which(self):
        self.assertEqual(self.colours([line(refs=["B"])], [route(ref="A", colour="#111111"), route(ref="B", colour="#222222")]), ["222222"])


class SharedTrack(unittest.TestCase):
    RED, BLUE = "AA0000", "0000AA"

    def share(self, lines, features):
        data = {"lines": lines, "stations": [], "entrances": []}
        return tr.share(CITY, data, features)["lines"]

    def blue(self, south, north, lon=-74.0):
        return {**line(self.BLUE, refs=["B"]), "p": path(lon, south, north)}

    def test_the_company_that_stopped_short_runs_on_beside_the_other(self):
        # Red all the way; blue has a route over the whole of it, and the atlas has only its first part.
        lines = [line(self.RED, refs=["R"]), self.blue(40.02, 40.05)]
        found = self.share(lines, [route(ref="B", colour="#" + self.BLUE)])
        ends = [p[0] for l in found if l["c"] == self.BLUE for p in tr.decode(l["p"])]
        self.assertGreater(max(ends), 40.11)
        middles = [l for l in found if min(p[0] for p in tr.decode(l["p"])) < 40.09 < max(p[0] for p in tr.decode(l["p"]))]
        self.assertEqual(sorted((l["c"], l["s"]) for l in middles), [(self.BLUE, -0.5), (self.RED, 0.5)])
        self.assertEqual({tuple(l["r"]) for l in middles}, {("B",), ("R",)})
        # A second time there is nothing left to add.
        count = lambda ls: sorted((l["c"], l["s"], l["p"]) for l in ls)
        self.assertEqual(count(self.share(found, [route(ref="B", colour="#" + self.BLUE)])), count(found))

    def test_what_is_no_second_company(self):
        lines = [line(self.RED, refs=["R"]), self.blue(40.02, 40.05)]
        for name, features in (("the same line in a new colour", [route(ref="R", colour="#" + self.BLUE)]),
                               ("a colour the city doesn't draw", [route(ref="B", colour="#00AA00")]),
                               ("track of its own", [route(ref="B", lon=-73.95, colour="#" + self.BLUE)]),
                               ("no more than a station's length", [route(ref="B", north=40.053, colour="#" + self.BLUE)])):
            self.assertEqual(self.share(lines, features), lines, name)

    def test_a_house_colour_beside_the_companys_own_line(self):
        lines = [line(self.RED), {**self.blue(40.02, 40.05), "r": []}]
        def routes(operator):
            return [route(colour="#" + self.RED, ref="R", operator="JR"), route(colour="#" + self.BLUE, operator=operator)]
        self.assertEqual(self.share(lines, routes("JR")), lines)
        self.assertGreater(len(self.share(lines, routes("Kintetsu"))), 2)

    def test_new_york_is_its_operators_own(self):
        data = {"lines": [line(self.RED), self.blue(40.02, 40.05)]}
        self.assertIs(tr.share({**CITY, "id": "newyork"}, data, [route(ref="B", colour="#" + self.BLUE)]), data)


class Stations(unittest.TestCase):
    def badges(self, badge, network):
        station = {"n": "S", "a": 40.05, "o": -74.0, "m": "rail", "b": [badge], "w": [network]}
        return after([], [route(network="Rail", ref="A", colour="#123456"), route(network="Rail", colour="#654321")], [station])["stations"][0]["b"]

    def test_badges(self):
        self.assertEqual(self.badges(["A", PLAIN], "Rail"), [["A", "123456"]])
        self.assertEqual(self.badges(["", PLAIN], "Rail"), [["", "654321"]])
        self.assertEqual(self.badges(["A", PLAIN], "Other"), [["A", PLAIN]])
        self.assertEqual(self.badges(["A", "ABCDEF"], "Rail"), [["A", "ABCDEF"]])


class Shares(unittest.TestCase):
    def test_kilometres(self):
        self.assertIn("rail 50.0% of 22 km", tr.shares([(CITY, {"lines": [line(), line("123456")]})]))


if __name__ == "__main__":
    unittest.main()
