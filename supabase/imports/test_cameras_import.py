"""Tests for cameras_import.py, offline.  python3 -m unittest supabase/imports/test_cameras_import.py"""
import io, json, os, re, sys, tempfile, unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cameras_import as ci  # noqa: E402

_TMP = tempfile.TemporaryDirectory()


def setUpModule():
    os.environ["XDG_CACHE_HOME"] = _TMP.name
    ci.PLACEMENTS = os.path.join(_TMP.name, "placements.json")


def fresh(refresh=True):
    ci.REFRESH = refresh
    ci.OVERPASS_CACHE.clear()
    for f in ("placements.json", os.path.join("kova-camera-import", "overpass.json")):
        try:
            os.remove(os.path.join(_TMP.name, f))
        except OSError:
            pass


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

    def test_letter_streets_are_not_directions(self):
        self.assertIsNone(ci.travel_bearing("E B St & 3rd Ave"))
        self.assertIsNone(ci.travel_bearing("S B ANTHONY ST"))
        self.assertEqual(ci.travel_bearing("E/B Main St"), 90)


class Names(unittest.TestCase):
    def test_casing(self):
        self.assertEqual(ci.nice("EB NE 45TH ST @ ROOSEVELT WAY NE"), "EB NE 45th St @ Roosevelt Way NE")
        self.assertEqual(ci.nice("1ST AND 22ND ST S/B"), "1st And 22nd St S/B")
        self.assertIsNone(ci.nice("  "))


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
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5), ns_road])):
            rows = list(ci.listed("t", "red_light", "27,-83,28,-82", [
                "Eastbound S. Dale Mabry Highway at W. Kennedy Boulevard",
                "Northbound S. Dale Mabry Highway at W. Gandy Boulevard",
                "Northbound S. Dale Mabry Highway at W. Gandy Boulevard"])())
        self.assertEqual([r["travel_bearing"] for r in rows], [None, 0, 0])
        self.assertEqual(rows[1]["id"] + "-2", rows[2]["id"])  # slug counter

    def test_overpass_failure_fails_the_source(self):
        fresh()
        with mock.patch("urllib.request.urlopen", side_effect=OSError("504")), mock.patch("time.sleep"):
            with self.assertRaises(ci.OverpassError):
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A Street & B Street"])())

    def test_placements_committed_and_reused_without_overpass(self):
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5)])):
            first = list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        with open(ci.PLACEMENTS) as f:
            written = f.read()
        ci.REFRESH = False
        with mock.patch("urllib.request.urlopen", side_effect=AssertionError("no network")):
            again = list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        self.assertEqual(first, again)
        with open(ci.PLACEMENTS) as f:
            self.assertEqual(f.read(), written)          # a normal run does not rewrite the file

    def test_normal_run_needs_complete_placements(self):
        fresh(refresh=False)
        with mock.patch("urllib.request.urlopen", side_effect=AssertionError("no network")):
            with self.assertRaises(ci.ImportFailed):
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())

    def test_refresh_ignores_old_cache_but_reuses_this_run(self):
        fresh()
        stale = {"at": 0, "result": {"point": [27.5, -82.5], "reason": None, "ways": []}}
        ci.cache_put(ci._cache_path("overpass.json"), "a st|b st|27,-83,28,-82", stale)
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5)])) as get:
            rows = list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St", "NB A St & B St"])())
        self.assertEqual([r["lat"] for r in rows], [27.9, 27.9])
        self.assertEqual(get.call_count, 1)

    def test_placement_outside_bounds_is_not_placed(self):
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(29.5, -82.5)])):
            self.assertEqual(list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"],
                                            allowed_missing=["A St & B St"])()), [])

    def test_expected_placed_count(self):
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([])):
            with self.assertRaises(ci.ImportFailed):          # an unexpected miss fails
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([])):
            self.assertEqual(list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"],
                                            allowed_missing=["A St & B St"])()), [])
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5)])):
            with self.assertRaises(ci.ImportFailed):          # a listed miss that now places fails too
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"],
                               allowed_missing=["A St & B St"])())

    def test_only_crossings(self):
        fresh()
        with self.assertRaises(ci.ImportFailed):
            list(ci.listed("t", "speed", "27,-83,28,-82", ["500 Hope St"])())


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

    def test_deldot_rows(self):
        with mock.patch.object(ci, "kml_placemarks", return_value=list(ci.kml_points(KML))):
            rows = list(ci.deldot())
        self.assertEqual([(r["id"], r["travel_bearing"]) for r in rows],
                         [("de_deldot:12:NB", 0), ("de_deldot:12:SB", 180)])
        self.assertEqual(rows[0]["name"], "Route 13 & Route 72")

    def test_deldot_approaches(self):
        desc = list(ci.kml_points(KML))[0][1]
        self.assertEqual(ci.deldot_approaches(desc), ("Route 13 & Route 72", ["NB", "SB"]))
        self.assertEqual(ci.deldot_approaches("Main St"), ("Main St", []))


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
        ids = {"objectIdFieldName": "OBJECTID", "objectIds": [1, 2, 3]}
        feat = lambda i: {"attributes": {"OBJECTID": i}}  # noqa: E731
        for pages in ([ids, {"features": [feat(1), feat(2)]}],                       # one short
                      [ids, {"features": [feat(1), feat(2), feat(2)]}],              # one repeated
                      [ids, {"features": [feat(1), feat(2), feat(4)]}]):             # shifted
            with mock.patch.object(ci, "get", side_effect=pages):
                with self.assertRaises(ci.ImportFailed):
                    ci.arcgis("https://example/layer")
        pages = [ids, {"features": [feat(1), feat(2)], "exceededTransferLimit": True}, {"features": [feat(3)]}]
        with mock.patch.object(ci, "get", side_effect=pages):
            self.assertEqual(len(ci.arcgis("https://example/layer")), 3)

    def test_unknown_code_left_out(self):
        kind = ci.mapped("la", "F", {"Red Light Camera": "red_light"})
        self.assertEqual(kind({"F": "Red Light Camera"}), "red_light")
        self.assertIsNone(kind({"F": "FS"}))


def row(i, lat, lon, source="dc_ddot", bearing=None, kind="speed"):
    return {"id": f"{source}:{i}", "source": source, "kind": kind, "lat": lat, "lon": lon,
            "travel_bearing": bearing, "mph": None, "name": None}


class Publishing(unittest.TestCase):
    def test_cli_key_is_the_canonical_source(self):
        self.assertIn("dc_ddot", ci.SOURCES)
        self.assertNotIn("dc", ci.SOURCES)
        self.assertEqual(set(ci.SOURCES), set(ci.SOURCE_INFO))
        self.assertTrue(set(ci.SOURCES) <= set(ci.BOUNDS))

    def test_dc_rows_publish_as_dc_ddot_not_cli_key(self):
        calls = []

        def run(sql):
            calls.append(sql)
            return "1" if "live_count" in sql else "1"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            source, n = ci.upload([row(1, 38.9, -77.0)], run=run)
        self.assertEqual((source, n), ("dc_ddot", 1))
        self.assertTrue(all("'dc_ddot'" in c and "'dc'" not in c for c in calls))

    def test_mixed_sources_refused(self):
        with self.assertRaises(ci.ImportFailed):
            ci.prepared([row(1, 38.9, -77.0), row(2, 38.9, -77.0, source="va_arlington")])

    def test_osceola_sign_error_quarantined(self):
        rows = [row(3, 28.243715, 81.462418, source="fl_osceola"),
                row(4, 28.24, -81.46, source="fl_osceola"), row(5, float("nan"), -81.4, source="fl_osceola")]
        source, kept = ci.prepared(rows)
        self.assertEqual([r["id"] for r in kept], ["fl_osceola:4"])

    def test_shrink_guard(self):
        self.assertTrue(ci.shrink_refused(46, 40))
        self.assertFalse(ci.shrink_refused(46, 42))
        self.assertFalse(ci.shrink_refused(46, 40, allow=True))
        self.assertFalse(ci.shrink_refused(0, 5))
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=lambda sql: "20")

    def test_retried_batch_and_publish(self):
        seen = []

        def run(sql):
            seen.append(sql)
            if "publish" in sql and seen.count(sql) == 1:
                raise ci.ImportFailed("connection reset")
            return "1"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            self.assertEqual(ci.upload([row(1, 38.9, -77.0)], run=run), ("dc_ddot", 1))
        publishes = [c for c in seen if "publish" in c]
        self.assertEqual(len(publishes), 2)
        self.assertEqual(publishes[0], publishes[1])   # same import id: the retry is idempotent

    def test_identical_duplicates_collapse_distinct_approaches_kept(self):
        rows = [row(1, 39.0, -77.1), row(2, 39.0, -77.1), row(3, 39.0, -77.1, bearing=0),
                row(4, 39.0, -77.1, bearing=180)]
        self.assertEqual([r["id"] for r in ci.collapse(rows)], ["dc_ddot:1", "dc_ddot:3", "dc_ddot:4"])

    def test_review_date(self):
        import datetime
        self.assertFalse(ci.review_due("fl_tampa", datetime.date(2026, 12, 1)))
        self.assertTrue(ci.review_due("fl_tampa", datetime.date(2027, 6, 1)))
        self.assertTrue(ci.snapshot_stale("fl_tampa", datetime.date(2026, 12, 1)))
        self.assertFalse(ci.snapshot_stale("dc_ddot", datetime.date(2030, 1, 1)))

    def test_upload_batches_stage_then_publish_once(self):
        calls = []

        def run(sql):
            calls.append(sql)
            if "live_count" in sql:
                return "1000"
            if "stage" in sql:
                return str(sql.count('"id"'))
            return "1200"
        rows = [row(i, 38.9 + i * 1e-5, -77.0) for i in range(1200)]
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            self.assertEqual(ci.upload(rows, run=run), ("dc_ddot", 1200))
        kinds = [c.split("(")[0].split(".")[-1] for c in calls]
        self.assertTrue(all(c.startswith("select kova_import.") and "($1, " in c and "\\bind :token" in c
                            for c in calls))
        self.assertEqual(kinds, ["live_count", "stage", "stage", "stage", "publish"])
        self.assertIn(", 1200, false) \\bind", calls[-1])
        ids = {re.search(r"'([0-9a-f-]{36})'", c).group(1) for c in calls[1:]}
        self.assertEqual(len(ids), 1)   # one import id for every batch and the publish

    def test_upload_refuses_a_short_publish(self):
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=lambda sql: "0" if "live" in sql else "2")

    def test_conflicting_limits_become_unknown(self):
        a, b = row(1, 39.0, -77.1), row(2, 39.0, -77.1)
        a["mph"], b["mph"] = 25, 35
        merged = ci.collapse([a, b])
        self.assertEqual(len(merged), 1)
        self.assertIsNone(merged[0]["mph"])
        self.assertEqual(a["mph"], 25)   # the input rows are not changed

    def test_repeated_ids_fail_before_rows_merge(self):
        with self.assertRaises(ci.ImportFailed):
            ci.prepared([row(1, 39.0, -77.1), row(1, 39.0, -77.1)])


def dc_record(i, status="Live", mobility=None, kind="Speed"):
    return {"attributes": {"OBJECTID": i, "ENFORCEMENT_TYPE": kind, "CAMERA_STATUS": status,
                           "DEVICE_MOBILITY": mobility, "CAMERA_LATITUDE": 38.9, "CAMERA_LONGITUDE": -77.0,
                           "LOCATION_DESCRIPTION": "4100 BLK MINNESOTA AVE NE NE/B", "SPEED_LIMIT": 25}}


class Dc(unittest.TestCase):
    def test_feed_cases(self):
        feed = [dc_record(1, mobility="Fixed"), dc_record(2, mobility="Portable"), dc_record(3),
                dc_record(4, mobility="\xa0"), dc_record(5, status="Warning"), dc_record(6, status="Test"),
                dc_record(7, status="Configuration"), dc_record(8, kind="Red Light"),
                dc_record(9, kind="Clear Lane"), dc_record(10, mobility=" Portable ")]
        with mock.patch.object(ci, "arcgis", return_value=feed):
            rows = list(ci.dc())
        self.assertEqual([r["id"] for r in rows], ["dc:1", "dc:3", "dc:4", "dc:8"])
        self.assertEqual(rows[0]["travel_bearing"], 45)
        self.assertEqual(rows[0]["mph"], 25)
        self.assertIsNone(rows[3]["mph"])


class Layer(unittest.TestCase):
    def test_rows_from_features(self):
        feats = [{"attributes": {"OBJECTID": 7, "Loc": "NB 45TH ST NE", "Lim": "25.0"}, "geometry": {"x": -122.3, "y": 47.6}},
                 {"attributes": {"OBJECTID": 8, "Loc": "x", "Lim": None}, "geometry": {}},
                 {"attributes": {"OBJECTID": 9, "Loc": "SB Main", "Lim": "abc"}, "geometry": {"x": -122.31, "y": 47.61}}]
        with mock.patch.object(ci, "arcgis", return_value=feats):
            rows = list(ci.layer("wa_seattle", "u", "speed", lambda a: a["Loc"], texts=("Loc",),
                                 mph=lambda a: a["Lim"])())
        self.assertEqual([(r["id"], r["travel_bearing"], r["mph"], r["name"]) for r in rows],
                         [("wa_seattle:7", 0, 25, "NB 45th St NE"), ("wa_seattle:9", 180, None, "SB Main")])

    def test_seattle_deactivation_and_boulder_citation(self):
        import datetime
        a = {"Deactivation_Period_1_Begin": "3/12/2020", "Deactivation_Period_1_End": "1/27/2025"}
        self.assertTrue(ci.seattle_deactivated(a, datetime.date(2024, 1, 1)))
        self.assertFalse(ci.seattle_deactivated(a, datetime.date(2026, 1, 1)))
        self.assertTrue(ci.seattle_deactivated({"Deactivation_Period_2_Begin": "1/1/2026"}, datetime.date(2026, 6, 1)))
        self.assertFalse(ci.seattle_deactivated({}, datetime.date(2026, 6, 1)))
        self.assertTrue(ci.citing(1_000_000_000_000, now=2_000_000_000))
        self.assertFalse(ci.citing(3_000_000_000_000, now=2_000_000_000))
        self.assertFalse(ci.citing(None))


class OverpassPartial(unittest.TestCase):
    def setUp(self):
        fresh()

    def response(self, body):
        r = mock.MagicMock()
        r.__enter__.return_value = io.BytesIO(json.dumps(body).encode())
        return r

    def test_remark_is_retried_not_a_miss(self):
        partial = {"elements": [], "remark": "runtime error: Query timed out in \"query\" at line 2"}
        full = {"elements": [{"type": "node", "lat": 1.0, "lon": 2.0}]}
        with mock.patch.object(ci.urllib.request, "urlopen",
                               side_effect=[self.response(partial), self.response(full)]), \
                mock.patch("time.sleep"):
            hit = ci.overpass_intersection("A St", "B St", "0,0,3,3")
        self.assertEqual(hit["point"], (1.0, 2.0))

    def test_only_partial_answers_fail_the_source(self):
        partial = {"elements": [], "remark": "runtime error: out of memory"}
        with mock.patch.object(ci.urllib.request, "urlopen",
                               side_effect=lambda *a, **k: self.response(partial)), \
                mock.patch("time.sleep"):
            with self.assertRaises(ci.OverpassError):
                ci.overpass_intersection("A St", "C St", "0,0,3,3", budget=60)


class DiskCache(unittest.TestCase):
    def test_merge_keeps_other_writers_and_misses_expire(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "c.json")
            ci.cache_put(path, "a", {"at": 1, "hits": []})
            with open(path, "w") as f:          # another run wrote in between
                json.dump({"a": {"at": 1, "hits": []}, "b": [1]}, f)
            ci.cache_put(path, "c", {"at": 2, "hits": []})
            self.assertEqual(sorted(ci._read_cache(path)), ["a", "b", "c"])
        self.assertEqual(ci.cache_entry([{"x": 1}]), {"at": 0, "hits": [{"x": 1}]})


if __name__ == "__main__":
    unittest.main()
