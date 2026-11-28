"""Tests for cameras_import.py, offline.  python3 -m unittest supabase/imports/test_cameras_import.py"""
import io, json, os, re, sys, tempfile, unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cameras_import as ci  # noqa: E402

_TMP = tempfile.TemporaryDirectory()


REAL_PLACEMENTS = ci.PLACEMENTS


def setUpModule():
    os.environ.pop("KOVA_CAMERA_SOURCE_CACHE", None)
    ci.PLACEMENTS = os.path.join(_TMP.name, "placements.json")


def fresh():
    ci.OVERPASS_CACHE.clear()
    try:
        os.remove(ci.PLACEMENTS)
    except OSError:
        pass


def refreshing():
    return mock.patch.object(ci, "REFRESH", True)


NO_NETWORK = mock.patch("urllib.request.urlopen", side_effect=AssertionError("no network"))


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
        self.assertEqual(ci.nice("MCDONALD AVE & MLK JR BLVD"), "McDonald Ave & MLK Jr Blvd")
        self.assertEqual(ci.nice("US 1 AT SR 7"), "US 1 At SR 7")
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
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5), ns_road])), \
                refreshing():
            rows = list(ci.listed("t", "red_light", "27,-83,28,-82", [
                "Eastbound S. Dale Mabry Highway at W. Kennedy Boulevard",
                "Northbound S. Dale Mabry Highway at W. Gandy Boulevard",
                "Northbound S. Dale Mabry Highway at W. Gandy Boulevard"])())
        self.assertEqual([r["travel_bearing"] for r in rows], [None, 0, 0])
        self.assertEqual(rows[1]["id"] + "-2", rows[2]["id"])  # slug counter

    def test_overpass_failure_fails_the_source(self):
        fresh()
        with mock.patch("urllib.request.urlopen", side_effect=OSError("504")), mock.patch("time.sleep"), \
                refreshing():
            with self.assertRaises(ci.OverpassError):
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A Street & B Street"])())

    def test_placements_committed_and_reused_without_overpass(self):
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5)])), refreshing():
            first = list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        ci.OVERPASS_CACHE.clear()
        with NO_NETWORK:
            again = list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        self.assertEqual(first, again)

    def test_normal_run_never_asks_overpass(self):
        fresh()
        with NO_NETWORK:   # an entry without a committed placement fails; it is not placed now
            with self.assertRaises(ci.ImportFailed):
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        ci.save_placements("t", {"A St & B St": {"lat": 27.9, "lon": -82.5, "bearing": None},
                                 "Old St & B St": {"lat": 27.8, "lon": -82.5, "bearing": None}})
        with NO_NETWORK:   # a file out of step with the list fails too
            with self.assertRaises(ci.ImportFailed):
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())

    def test_refresh_asks_again_whatever_is_committed(self):
        fresh()
        ci.save_placements("t", {"A St & B St": {"lat": 27.0, "lon": -82.0, "bearing": None}})
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5)])), refreshing():
            rows = list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        self.assertEqual((rows[0]["lat"], rows[0]["lon"]), (27.9, -82.5))
        self.assertEqual(ci._read_json(ci.PLACEMENTS)["t"]["A St & B St"]["lat"], 27.9)

    def test_expected_placed_count(self):
        fresh()
        ci.save_placements("t", {"A St & B St": {"lat": 27.0, "lon": -82.0, "bearing": None}})
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([])), refreshing():
            with self.assertRaises(ci.ImportFailed):          # an unexpected miss fails ...
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        # ... and is not committed
        self.assertEqual(ci._read_json(ci.PLACEMENTS)["t"]["A St & B St"]["lat"], 27.0)
        fresh()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([])), refreshing():
            self.assertEqual(list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"],
                                            allowed_missing=["A St & B St"])()), [])
        ci.OVERPASS_CACHE.clear()
        with mock.patch("urllib.request.urlopen", return_value=self.overpass([node(27.9, -82.5)])), refreshing():
            with self.assertRaises(ci.ImportFailed):          # a listed miss that now places fails too
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"],
                               allowed_missing=["A St & B St"])())
        self.assertIsNone(ci._read_json(ci.PLACEMENTS)["t"]["A St & B St"])

    def test_fixed_entries(self):
        fresh()
        fixed = {"Northbound A St at B St": {"lat": 27.9, "lon": -82.5, "why": "OSM spells it A Street"},
                 "Eastbound A St at B St": {"lat": 27.9, "lon": -82.5, "bearing": None, "why": "x"}}
        ci.save_placements("t", {})
        with NO_NETWORK:
            rows = list(ci.listed("t", "red_light", "27,-83,28,-82", list(fixed), fixed=fixed)())
        self.assertEqual([r["travel_bearing"] for r in rows], [0, None])
        with self.assertRaises(AssertionError):     # each must say why
            ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"], fixed={"A St & B St": {"lat": 1, "lon": 1}})

    def test_only_crossings(self):
        fresh()
        with self.assertRaises(ci.ImportFailed), refreshing():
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

    @staticmethod
    def feats(*ids):
        return [{"attributes": {"OID": i}} for i in ids]

    def test_arcgis_short_pull_fails(self):
        pages = [{"objectIdFieldName": "OID", "objectIds": [1, 2, 3]}, {"features": self.feats(1, 2)}]
        with mock.patch.object(ci, "get", side_effect=pages):
            with self.assertRaises(ci.ImportFailed):
                ci.arcgis("https://example/layer")

    def test_arcgis_repeat_and_drop_fails(self):
        pages = [{"objectIdFieldName": "OID", "objectIds": [1, 2, 3]}, {"features": self.feats(1, 2, 2)}]
        with mock.patch.object(ci, "get", side_effect=pages):
            with self.assertRaises(ci.ImportFailed):
                ci.arcgis("https://example/layer")

    def test_arcgis_pages_in_id_order(self):
        calls = []

        def get(url, params):
            calls.append(params)
            if "returnIdsOnly" in params:
                return {"objectIdFieldName": "OID", "objectIds": [3, 1, 2]}
            if params["resultOffset"] == 0:
                return {"features": self.feats(1, 2), "exceededTransferLimit": True}
            return {"features": self.feats(3)}
        with mock.patch.object(ci, "get", side_effect=get):
            self.assertEqual(len(ci.arcgis("https://example/layer")), 3)
        self.assertTrue(all(c["orderByFields"] == "OID" for c in calls[1:]))
        self.assertEqual([c["resultOffset"] for c in calls[1:]], [0, 2])

    def test_socrata_repeat_and_drop_fails(self):
        rows = [{":id": "a", "latitude": "41.9", "longitude": "-87.6"},
                {":id": "a", "latitude": "41.9", "longitude": "-87.6"}]
        with mock.patch.object(ci, "get", side_effect=[[{"count": "2"}], rows]):
            with self.assertRaises(ci.ImportFailed):
                list(ci.socrata("il_chicago_speed", "u", "speed", lambda a: "x", lambda a: "1")())

    def test_html_instead_of_kml_fails_clearly(self):
        with mock.patch.object(ci, "fetch", return_value=b"<!DOCTYPE html><html>Page moved</html>"):
            with self.assertRaisesRegex(ci.ImportFailed, "not a KML"):
                ci.kml_placemarks("https://deldot.gov/x.kmz")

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

        def run(sql, token):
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
                ci.upload([row(1, 38.9, -77.0)], run=lambda sql, token: "20")

    def test_retried_batch_and_publish(self):
        seen = []

        def run(sql, token):
            seen.append(sql)
            if "publish" in sql and seen.count(sql) == 1:
                raise ci.ConnectionLost("connection reset")
            return "1"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("time.sleep"):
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

        def run(sql, token):
            calls.append(sql)
            if "live_count" in sql:
                return "1000"
            if "stage" in sql:
                return str(sql.count('"id"'))
            return "1200"
        rows = [row(i, 38.8 + i * 1e-4, -77.0) for i in range(1200)]   # 11 m apart
        for i, r in enumerate(rows):
            r["travel_bearing"] = i % 360 * 1.0                         # every one its own direction
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            self.assertEqual(ci.upload(rows, run=run), ("dc_ddot", 1200))
        kinds = [c.split("(")[0].split(".")[-1] for c in calls]
        self.assertEqual(kinds, ["live_count", "stage", "stage", "stage", "publish"])
        self.assertIn(", 1200, false);", calls[-1])
        ids = {re.search(r"'([0-9a-f-]{36})'", c).group(1) for c in calls[1:]}
        self.assertEqual(len(ids), 1)   # one import id for every batch and the publish

    def test_upload_refuses_a_short_publish(self):
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=lambda sql, token: "0" if "live" in sql else "2")

    def test_conflicting_limits_become_unknown(self):
        a, b = row(1, 39.0, -77.1), row(2, 39.0, -77.1)
        a["mph"], b["mph"] = 25, 35
        merged = ci.collapse([a, b])
        self.assertEqual(len(merged), 1)
        self.assertIsNone(merged[0]["mph"])
        self.assertEqual(a["mph"], 25)   # the input rows are not changed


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


class PlacementsFile(unittest.TestCase):
    def test_save_keeps_other_sources(self):
        fresh()
        ci.save_placements("a", {"x": None})
        ci.save_placements("b", {"y": None})
        self.assertEqual(sorted(ci._read_json(ci.PLACEMENTS)), ["a", "b"])


class Offline(unittest.TestCase):
    """Every text-list source imports from the committed camera_placements.json with the
    network blocked, placing exactly its entries outside allowed_missing."""

    def test_every_listed_source_from_committed_placements(self):
        listed = [k for k, run in ci.SOURCES.items() if run.__qualname__.startswith("listed.")]
        self.assertEqual(sorted(listed), ["fl_miami_beach", "fl_tampa", "pa_philadelphia_redlight"])
        with mock.patch.object(ci, "PLACEMENTS", REAL_PLACEMENTS), NO_NETWORK, \
                mock.patch("subprocess.run", side_effect=AssertionError("no psql")):
            for key in listed:
                rows = list(ci.SOURCES[key]())
                source, kept = ci.prepared(rows)
                self.assertEqual(source, key)
                self.assertGreater(len(kept), 0, key)
        self.assertEqual(ci.SKIPPED["fl_tampa"], [])
        self.assertEqual(ci.SKIPPED["pa_philadelphia_redlight"], ["North Mascher Street & Roosevelt Boulevard"])


class NearDuplicates(unittest.TestCase):
    def test_new_orleans_pair_merges_keeping_the_first(self):
        # la_new_orleans:3 and :86, both "S Carrollton Ave @ Palmetto St", northbound, 27 m apart.
        a = row(3, 29.965531, -90.109873, source="la_new_orleans", bearing=0, kind="red_light")
        b = row(86, 29.965763, -90.109949, source="la_new_orleans", bearing=0, kind="red_light")
        self.assertLess(ci._meters((a["lat"], a["lon"]), (b["lat"], b["lon"])), 30)
        self.assertEqual([r["id"] for r in ci.collapse([a, b])], ["la_new_orleans:3"])
        self.assertEqual([r["id"] for r in ci.collapse([b, a])], ["la_new_orleans:86"])

    def test_kept_apart(self):
        base = row(1, 39.0, -77.0, bearing=0)
        other_way = row(2, 39.0001, -77.0, bearing=180)
        other_kind = row(3, 39.0001, -77.0, bearing=0, kind="red_light")
        far = row(4, 39.0004, -77.0, bearing=0)                 # 44 m
        self.assertEqual(len(ci.collapse([base, other_way, other_kind, far])), 4)

    def test_undirected_pairs_merge_further_out(self):
        # Baltimore's Light St & Pratt St, listed twice 44 m apart, neither with one direction.
        a, b = row(8, 39.286594, -76.614023), row(24, 39.286902, -76.613695)
        self.assertEqual(len(ci.collapse([a, b])), 1)
        self.assertEqual(len(ci.collapse([row(1, 39.0, -77.0), row(2, 39.0006, -77.0)])), 2)   # 67 m

    def test_first_of_group_not_chain(self):
        # 0 m, 25 m, 50 m along one road: the third is 50 m from the first, so it stays.
        rows = [row(i, 39.0 + i * 0.000225, -77.0, bearing=0) for i in range(3)]
        self.assertEqual([r["id"] for r in ci.collapse(rows)], ["dc_ddot:0", "dc_ddot:2"])


class Secrets(unittest.TestCase):
    def test_nothing_secret_in_psql_arguments(self):
        seen = {}

        def fake(args, **kw):
            seen.update(args=args, env=kw["env"], input=kw["input"])
            return mock.Mock(returncode=0, stdout="7\n", stderr="")
        dsn = "postgresql://kova_camera_importer.ref:s3cr%40t@pooler.example:6543/postgres?sslmode=require"
        token = "tok_" + "a" * 40
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": dsn}), mock.patch("subprocess.run", side_effect=fake), \
                mock.patch.object(ci, "psql_binary", return_value="psql"):
            self.assertEqual(ci.psql("select 7;", token), "7")
        joined = " ".join(seen["args"])
        self.assertNotIn("s3cr", joined)
        self.assertNotIn(token, joined)
        self.assertEqual(seen["env"]["PGPASSWORD"], "s3cr@t")
        self.assertEqual(seen["env"]["PGUSER"], "kova_camera_importer.ref")
        self.assertEqual(seen["env"]["PGSSLMODE"], "require")
        self.assertTrue(seen["input"].startswith(f"\\set token '{token}'\n"))

    def test_bad_token_refused(self):
        for token in ("short", "x' ; drop table y; --" + "a" * 20):
            with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@h/db"}):
                with self.assertRaises(ci.ImportFailed):
                    ci.psql("select 1;", token)

    def test_only_connection_loss_is_retried(self):
        calls = []

        def run(sql, token):
            calls.append(sql)
            if "stage" in sql:
                raise ci.ImportFailed("ERROR: rows of another source or without id")
            return "0"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=run)
        self.assertEqual(sum("stage" in c for c in calls), 1)

    def test_exit_status_two_is_connection_loss(self):
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@h/db"}), \
                mock.patch.object(ci, "psql_binary", return_value="psql"), \
                mock.patch("subprocess.run", return_value=mock.Mock(returncode=2, stdout="", stderr="could not connect")):
            with self.assertRaises(ci.ConnectionLost):
                ci.psql("select 1;", "a" * 20)

    def test_cached_downloads_cannot_upload(self):
        with mock.patch.dict(os.environ, {"KOVA_CAMERA_SOURCE_CACHE": "/tmp/x", "KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=lambda sql, token: "1")


class SourceRules(unittest.TestCase):
    def test_dc_leaves_out_portable_and_warning(self):
        def f(i, status="Live", mobility=None, kind="Speed"):
            return {"attributes": {"OBJECTID": i, "ENFORCEMENT_TYPE": kind, "CAMERA_STATUS": status,
                                   "DEVICE_MOBILITY": mobility, "CAMERA_LATITUDE": 38.9, "CAMERA_LONGITUDE": -77.0,
                                   "LOCATION_DESCRIPTION": "100 BLK X ST NW E/B", "SPEED_LIMIT": 25}}
        feats = [f(1), f(2, mobility="Fixed"), f(3, mobility="Portable"), f(4, mobility=" portable\xa0"),
                 f(5, status="Warning"), f(6, status="Configuration"), f(7, kind="Clear Lane")]
        with mock.patch.object(ci, "arcgis", return_value=feats):
            self.assertEqual([r["id"] for r in ci.dc()], ["dc:1", "dc:2"])

    def test_seattle_nameless_held_back_and_na_dates(self):
        self.assertIsNone(ci.seattle_named({"SPD_Camera_Name": None, "School_Name": "NA"}))
        self.assertEqual(ci.seattle_named({"SPD_Camera_Name": None, "School_Name": "Alki Elementary"}), "Alki Elementary")
        self.assertFalse(ci.seattle_deactivated({"Deactivation_Period_1_Begin": "NA", "Deactivation_Period_1_End": "NA"}))
        with self.assertRaises(ci.ImportFailed):
            ci.seattle_deactivated({"Deactivation_Period_1_Begin": "soon"})

    def test_status_flags(self):
        import datetime
        lines = ci.status(datetime.date(2027, 6, 1))
        self.assertTrue(any(l.startswith("fl_tampa") and "REVIEW" in l and "STALE" in l for l in lines))
        self.assertEqual(len(lines), len(ci.SOURCE_INFO))


if __name__ == "__main__":
    unittest.main()
