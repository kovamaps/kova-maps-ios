"""Tests for cameras_import.py, offline.  python3 -m unittest supabase/imports/test_cameras_import.py"""
import json, os, re, sys, tempfile, unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cameras_import as ci  # noqa: E402


class TravelBearing(unittest.TestCase):
    def test_forms(self):
        for text, want in [("NB", 0), ("S/B", 180), ("Eastbound", 90), ("North Bound", 0),
                           ("N", 0), ("(Westbound)", 270), ("South", 180), ("SW/B", 225)]:
            self.assertEqual(ci.travel_bearing(text), want, text)

    def test_none_or_several(self):
        for text in [None, "", "North 30th Street", "(Northbound and Southbound)", "NB", "Main St"]:
            if text == "NB":
                self.assertIsNone(ci.travel_bearing("NB", "SB"))
            else:
                self.assertIsNone(ci.travel_bearing(text), text)

    def test_street_initial_is_not_a_direction(self):
        self.assertEqual(ci.travel_bearing("Northbound N. Nebraska Avenue at E. Busch Boulevard"), 0)


def matches(agency, osm):
    return re.search(ci.street_pattern(agency), osm, re.I) is not None


class StreetPattern(unittest.TestCase):
    def test_prefix_kept(self):
        self.assertTrue(matches("N. 30th Street", "North 30th Street"))
        self.assertTrue(matches("N. 30th Street", "N 30th St"))
        self.assertFalse(matches("N. 30th Street", "South 30th Street"))
        self.assertFalse(matches("N. 30th Street", "30th Street"))

    def test_no_prefix_allows_any(self):
        self.assertTrue(matches("Walnut Street", "Walnut Street"))
        self.assertTrue(matches("Walnut Street", "South Walnut Street"))

    def test_abbreviations_anywhere_and_optional_periods(self):
        self.assertTrue(matches("Cary Street Road", "Cary St Rd"))
        self.assertTrue(matches("Washington Ave", "Washington Avenue"))
        self.assertTrue(matches("John F. Kennedy Boulevard", "John F Kennedy Blvd."))
        self.assertFalse(matches("Main Street", "Main Streetcar Line"))

    def test_safe_for_overpass(self):
        self.assertNotIn("\\", ci.street_pattern("St. Paul's Ave."))


def node(lat, lon):
    return {"type": "node", "lat": lat, "lon": lon}


class Intersection(unittest.TestCase):
    def test_dual_carriageway_is_one_crossing(self):
        point, reason = ci.crossing([node(27.9, -82.5), node(27.9003, -82.5), node(27.9, -82.5004)])
        self.assertIsNone(reason)
        self.assertAlmostEqual(point[0], 27.9001, places=4)

    def test_two_places_rejected(self):
        self.assertEqual(ci.crossing([node(27.9, -82.5), node(27.95, -82.5)]), (None, "ambiguous"))
        self.assertEqual(ci.crossing([]), (None, "none"))

    def test_axis(self):
        ns_road = [{"geometry": [{"lat": 27.899, "lon": -82.5}, {"lat": 27.901, "lon": -82.5}]}]
        axis = ci.road_axis(ns_road, (27.9, -82.5))
        self.assertAlmostEqual(axis, 0, delta=1)
        self.assertTrue(ci.fits_axis(180, axis))
        self.assertFalse(ci.fits_axis(90, axis))
        self.assertIsNone(ci.road_axis(ns_road, (27.95, -82.5)))

    def overpass(self, elements):
        body = mock.MagicMock()
        body.__enter__.return_value = body
        body.read.return_value = json.dumps({"elements": elements}).encode()
        return body

    def test_listed_drops_a_direction_that_does_not_fit(self):
        ns_road = {"type": "way", "geometry": [{"lat": 27.899, "lon": -82.5}, {"lat": 27.901, "lon": -82.5}]}
        ci.OVERPASS_CACHE.clear()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5), ns_road])):
            rows = list(ci.listed("t", "red_light", "27,-83,28,-82", "Tampa, FL", [
                "Eastbound S. Dale Mabry Highway at W. Kennedy Boulevard",
                "Northbound S. Dale Mabry Highway at W. Gandy Boulevard",
                "Northbound S. Dale Mabry Highway at W. Gandy Boulevard"])())
        self.assertEqual([r["travel_bearing"] for r in rows], [None, 0, 0])
        self.assertEqual(rows[1]["id"] + "-2", rows[2]["id"])  # slug counter

    def test_overpass_failure_fails_the_source(self):
        ci.OVERPASS_CACHE.clear()
        with mock.patch("urllib.request.urlopen", side_effect=OSError("504")), mock.patch("time.sleep"):
            with self.assertRaises(ci.OverpassError):
                list(ci.listed("t", "red_light", "27,-83,28,-82", "Tampa, FL", ["A Street & B Street"])())


KML = b"""<?xml version="1.0" encoding="UTF-8"?>
<kml xmlns="http://www.opengis.net/kml/2.2"><Document><Folder>
 <Placemark><name>12_RT13</name><description><![CDATA[Route 13 &amp; Route 72<br>Monitored: NBT, NBL, SBR]]></description>
  <Point><coordinates>-75.6,39.6,0</coordinates></Point></Placemark>
 <Placemark><name>line</name><LineString><coordinates>-75,39 -75.1,39.1</coordinates></LineString></Placemark>
</Folder></Document></kml>"""


class Kml(unittest.TestCase):
    def test_points_with_namespace(self):
        pts = list(ci.kml_points(KML))
        self.assertEqual(len(pts), 1)
        self.assertEqual(pts[0][0], "12_RT13")
        self.assertEqual(pts[0][2:], (39.6, -75.6))

    def test_no_namespace(self):
        plain = KML.replace(b' xmlns="http://www.opengis.net/kml/2.2"', b"")
        self.assertEqual(len(list(ci.kml_points(plain))), 1)

    def test_deldot_approaches(self):
        desc = list(ci.kml_points(KML))[0][1]
        self.assertEqual(ci.deldot_approaches(desc), ("Route 13 & Route 72", ["NB", "SB"]))
        self.assertEqual(ci.deldot_approaches("Main St"), ("Main St", []))


BBOX = "41.77,-71.48,41.87,-71.37"


def hit(number="500", road="Hope Street", city="Providence", lat=41.83, lon=-71.40):
    return {"lat": str(lat), "lon": str(lon),
            "address": {"house_number": number, "road": road, "city": city}}


class Geocode(unittest.TestCase):
    def test_accepts_exact(self):
        self.assertTrue(ci.geocode_ok(hit(), "500", "Hope St", "Providence, RI", BBOX))

    def test_rejects_wrong_house_street_city_or_place(self):
        self.assertFalse(ci.geocode_ok(hit(number="502"), "500", "Hope St", "Providence, RI", BBOX))
        self.assertFalse(ci.geocode_ok(hit(road="Hope Avenue"), "500", "Hope St", "Providence, RI", BBOX))
        self.assertFalse(ci.geocode_ok(hit(city="Pawtucket"), "500", "Hope St", "Providence, RI", BBOX))
        self.assertFalse(ci.geocode_ok(hit(lat=42.5), "500", "Hope St", "Providence, RI", BBOX))
        self.assertFalse(ci.geocode_ok(hit(road="South Hope Street"), "500", "Hope St", "Providence, RI", BBOX))

    def test_cached_on_disk(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(os.environ, {"XDG_CACHE_HOME": d}), \
                mock.patch("time.sleep"):
            body = mock.MagicMock()
            body.__enter__.return_value = body
            body.read.return_value = json.dumps([hit(number="502"), hit()]).encode()
            with mock.patch("urllib.request.urlopen", return_value=body) as get:
                self.assertEqual(ci.nominatim_address("500 Hope St", "Providence, RI", BBOX), (41.83, -71.4))
                self.assertEqual(ci.nominatim_address("500 Hope St", "Providence, RI", BBOX), (41.83, -71.4))
            self.assertEqual(get.call_count, 1)
            self.assertIn("bounded=1", get.call_args[0][0].full_url)


class Rows(unittest.TestCase):
    def test_refuses_empty_and_repeated(self):
        with self.assertRaises(ci.ImportFailed):
            ci.check_rows("x", [])
        with self.assertRaises(ci.ImportFailed):
            ci.check_rows("x", [{"id": "a"}, {"id": "a"}])

    def test_arcgis_error_payload_fails(self):
        with mock.patch.object(ci, "get", return_value={"error": {"code": 500}}):
            with self.assertRaises(ci.ImportFailed):
                ci.arcgis("https://example/layer")

    def test_arcgis_short_pull_fails(self):
        pages = [{"count": 3}, {"features": [{}, {}]}]
        with mock.patch.object(ci, "get", side_effect=pages):
            with self.assertRaises(ci.ImportFailed):
                ci.arcgis("https://example/layer")

    def test_unknown_code_left_out(self):
        kind = ci.mapped("la", "F", {"Red Light Camera": "red_light"})
        self.assertEqual(kind({"F": "Red Light Camera"}), "red_light")
        self.assertIsNone(kind({"F": "FS"}))


if __name__ == "__main__":
    unittest.main()
