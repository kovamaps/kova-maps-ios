"""Tests for cameras_import.py, offline.  python3 -m unittest supabase/imports/test_cameras_import.py"""
import datetime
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
        self.assertEqual(len(pts), 2)
        self.assertEqual(pts[0][0], "12_RT13")
        self.assertEqual(pts[0][2:], (39.6, -75.6))
        self.assertEqual(pts[1][::2], ("line", None))       # listed without a point: the caller decides

    def test_no_namespace(self):
        plain = KML.replace(b' xmlns="http://www.opengis.net/kml/2.2"', b"")
        self.assertEqual([p[2] is not None for p in ci.kml_points(plain)], [True, False])

    def test_deldot_rows(self):
        with mock.patch.object(ci, "kml_placemarks", return_value=list(ci.kml_points(KML))):
            rows = list(ci.deldot())
        self.assertEqual([(r["id"], r["travel_bearing"]) for r in rows],
                         [("de_deldot:12:NB", 0), ("de_deldot:12:SB", 180)])
        self.assertEqual(rows[0]["name"], "Route 13 & Route 72")
        self.assertEqual(ci.UNPLACED["de_deldot"], {"de_deldot:line:*"})

    def test_a_deldot_list_read_in_part_marks_the_site(self):
        self.assertTrue(ci.deldot_fully_read("Route 13 &amp; Route 72<br>Monitored: NBT, NBL, SBR"))
        self.assertFalse(ci.deldot_fully_read("Route 13<br>Monitored: NBT, <b>SBT</b>"))
        self.assertFalse(ci.deldot_fully_read("Route 13<br>Monitored: NBT, SXT"))
        self.assertFalse(ci.deldot_fully_read("Route 13<br>Monitored: NBT, EBSB"))     # run together
        self.assertFalse(ci.deldot_fully_read("Route 13<br>Monitored: NBT SBT"))
        kml = KML.replace(b"Monitored: NBT, NBL, SBR", b"Monitored: NBT, <i>SBR</i>")
        with mock.patch.object(ci, "kml_placemarks", return_value=list(ci.kml_points(kml))):
            self.assertEqual([r["id"] for r in ci.deldot()], ["de_deldot:12:NB"])
        self.assertIn("de_deldot:12:*", ci.UNPLACED["de_deldot"])

    def test_fractional_limits_are_unknown(self):
        feats = [{"attributes": {"OBJECTID": 1, "L": "25.9"}, "geometry": {"x": -77.0, "y": 38.9}}]
        src = ci.layer("dc_ddot", "u", "speed", lambda a: "x", mph=lambda a: a["L"])
        with mock.patch.object(ci, "arcgis", return_value=ci.Features(feats, "OBJECTID")):
            self.assertEqual([r["mph"] for r in src()], [None])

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


def row(i, lat, lon, source="dc_ddot", bearing=None, kind="speed", name=None):
    return {"id": f"{source}:{i}", "source": source, "kind": kind, "lat": lat, "lon": lon,
            "travel_bearing": bearing, "mph": None, "name": name}


def fake_digest(removed=(), changed=(), added=(), renamed=(), unplaced=()):
    """The approval digest for server(): its lines are "-id", "~id", "+id" and "=id" for a removed,
    changed, added and renamed camera (the database's lines carry the values; tested in the SQL
    suite)."""
    return ci.approval_digest([f"-{i}" for i in removed] + [f"!{i}" for i in unplaced] + [f"~{i}" for i in changed]
                              + [f"+{i}" for i in added] + [f"={i}" for i in renamed])


SERVER_NOW = "2026-01-01T00:00:00+00:00"
SNAPSHOT = "5a95b0f1ab1e"     # what server() says the live rows' snapshot is


def first(rows):
    """The approval a first import of rows needs (every camera added; fake_digest's lines)."""
    return fake_digest(added=[r["id"] for r in rows])


def server(live=(), publish=None, log=None):
    """A stand-in for psql: live_rows answers `live` (rows, or ids standing for a speed camera at
    38.9, -77.0 without direction) with fake_digest's lines; changes, the rows not live (added),
    the live ones whose kind, point or direction differ at all (changed) and those only renamed
    (the real thresholds are the database's, tested in the SQL suite); stage the staged count;
    publish `publish` (default: the count asked for)."""
    rows = {r["id"]: r for r in (r if isinstance(r, dict) else
                                 {"id": r, "kind": "speed", "lat": 38.9, "lon": -77.0, "travel_bearing": None}
                                 for r in live)}

    def run(sql, token):
        if log is not None:
            log.append(sql)
        if "now()" in sql:
            return str(datetime.datetime.fromisoformat(SERVER_NOW).timestamp())
        if "kova_import.changes" in sql:
            out = {"added": [], "changed": [], "renamed": [], "nudged": []}
            for r in json.loads(re.search(r"\$(rows\w*)\$(.*?)\$\1\$", sql).group(2)):
                c = rows.get(r["id"])
                if c is None:
                    out["added"].append({"id": r["id"], "line": f"+{r['id']}"})
                    continue
                why = (f"{c['kind']} -> {r['kind']}" if c["kind"] != r["kind"] else
                       "moved" if (c["lat"], c["lon"]) != (r["lat"], r["lon"]) else
                       "direction" if c["travel_bearing"] != r["travel_bearing"] else None)
                if why:
                    out["changed"].append({"id": r["id"], "why": why, "line": f"~{r['id']}"})
                elif c.get("name") != r.get("name"):
                    out["renamed"].append({"id": r["id"], "line": f"={r['id']}"})
            return json.dumps(out)
        if "live_rows" in sql:
            return json.dumps({"snapshot": SNAPSHOT, "cameras": [{"id": i, "line": f"-{i}"} for i in sorted(rows)]})
        if "preflight" in sql:
            lines = json.loads(re.search(r"\$(rows\w*)\$(.*?)\$\1\$", sql).group(2))
            return json.dumps({"isolation": "read committed", "timeouts_ok": True, "own_transaction": True, "owner_sees_rows": True, "no_prepared_transactions": True,
                               "can_stage": True, "can_publish": True,
                               "digest": ci.approval_digest(lines)})
        if "stage" in sql:
            return str(sql.count('"id"'))
        return str(publish if publish is not None else int(re.search(r"publish\(current_setting\('kova.token'\), '[^']+', '[^']+', (\d+),", sql).group(1)))
    return run


class Publishing(unittest.TestCase):
    def test_cli_key_is_the_canonical_source(self):
        self.assertIn("dc_ddot", ci.SOURCES)
        self.assertNotIn("dc", ci.SOURCES)
        self.assertEqual(set(ci.SOURCES), set(ci.SOURCE_INFO))
        self.assertTrue(set(ci.SOURCES) <= set(ci.BOUNDS))

    def test_dc_rows_publish_as_dc_ddot_not_cli_key(self):
        calls = []
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            source, n = ci.upload([row(1, 38.9, -77.0)], approved=first([row(1, 38.9, -77.0)]), run=server(log=calls))
        self.assertEqual((source, n), ("dc_ddot", 1))
        self.assertTrue(all("'dc_ddot'" in c and "'dc'" not in c for c in calls if "now()" not in c))

    def test_mixed_sources_refused(self):
        with self.assertRaises(ci.ImportFailed):
            ci.prepared([row(1, 38.9, -77.0), row(2, 38.9, -77.0, source="va_arlington")])

    def test_osceola_sign_error_quarantined(self):
        rows = [row(3, 28.243715, 81.462418, source="fl_osceola"),
                row(4, 28.24, -81.46, source="fl_osceola"), row(5, float("nan"), -81.4, source="fl_osceola")]
        source, kept = ci.prepared(rows)
        self.assertEqual([r["id"] for r in kept], ["fl_osceola:4"])

    def test_removal_guard(self):
        self.assertTrue(ci.removal_refused(46, 6))
        self.assertFalse(ci.removal_refused(46, 4))
        self.assertTrue(ci.removal_refused(0, 5))     # a first import is approved whole
        live = [f"dc_ddot:{i}" for i in range(20)]
        removed = [f"dc_ddot:{i}" for i in range(20) if i != 1]
        digest = fake_digest(removed)
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaisesRegex(ci.ImportFailed, f"--allow-removed={digest}"):
                ci.upload([row(1, 38.9, -77.0)], run=server(live))
            with self.assertRaisesRegex(ci.ImportFailed, "this run's cameras have approval"):    # another set is refused
                ci.upload([row(1, 38.9, -77.0)], approved=fake_digest(removed[1:]), run=server(live))
            calls = []
            self.assertEqual(ci.upload([row(1, 38.9, -77.0)], approved=digest, run=server(live, log=calls)),
                             ("dc_ddot", 1))
            self.assertTrue(calls[-1].endswith(f"::jsonb, '{digest}', $rows$[]$rows$::jsonb, '{SNAPSHOT}', $rows$[]$rows$::jsonb);"))
            self.assertIn(json.dumps(sorted(removed)), calls[-1])          # the server checks the set
            calls = []                                                       # a plan sends nothing
            self.assertEqual(ci.upload([row(1, 38.9, -77.0)], approved=digest, plan=True,
                                       run=server(live, log=calls)), ("dc_ddot", 0))
            self.assertEqual([c.split("(")[0].split(".")[-1] for c in calls], ["live_rows", "changes", "preflight"])

    def test_plan_fails_on_a_bad_preflight(self):
        def run(sql, token):
            if "preflight" in sql:
                return json.dumps({"isolation": "repeatable read", "timeouts_ok": False, "own_transaction": False,
                                   "can_stage": True, "can_publish": False, "digest": "000000000000"})
            return server()(sql, token)
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaisesRegex(ci.ImportFailed, "repeatable read.*timeouts.*transaction block.*may not publish.*digest"):
                ci.upload([row(1, 38.9, -77.0)], plan=True, run=run)

    def test_swapped_ids_need_approval_though_the_count_holds(self):
        live = ["dc_ddot:1", "dc_ddot:2", "dc_ddot:3"]
        rows = [row(i, 38.9 + i * 0.01, -77.0) for i in (7, 8, 9)]
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaisesRegex(ci.ImportFailed, "removes 3, changes 0, adds 3, renames 0 and nudges 0 of 3"):
                ci.upload(rows, run=server(live))

    def test_retried_batch_and_publish(self):
        seen = []

        answer = server()

        def run(sql, token):
            seen.append(sql)
            if "publish" in sql and seen.count(sql) == 1:
                raise ci.ConnectionLost("connection reset")
            return answer(sql, token)
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("time.sleep"):
            self.assertEqual(ci.upload([row(1, 38.9, -77.0)], approved=first([row(1, 38.9, -77.0)]), run=run), ("dc_ddot", 1))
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
        rows = [row(i, 38.8 + i * 1e-4, -77.0) for i in range(1200)]   # 11 m apart
        for i, r in enumerate(rows):
            r["travel_bearing"] = i % 360 * 1.0                         # every one its own direction
        run = server([dict(r) for r in rows[:1000]], log=calls)
        digest = fake_digest(added=[r["id"] for r in rows[1000:]])     # 200 added to 1000: approval
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaisesRegex(ci.ImportFailed, "adds 200, renames 0 and nudges 0 of 1000"):
                ci.upload(rows, run=run)
            calls.clear()
            self.assertEqual(ci.upload(rows, approved=digest, run=run), ("dc_ddot", 1200))
        kinds = [c.split("(")[0].split(".")[-1] for c in calls]
        self.assertEqual(kinds, ["live_rows", "changes", "changes", "changes", "select extract", "stage", "stage",
                                 "stage", "publish"])
        self.assertTrue(calls[-1].endswith(f", 1200, $rows$[]$rows$::jsonb, '{digest}', $rows$[]$rows$::jsonb, '{SNAPSHOT}', $rows$[]$rows$::jsonb);"))
        ids = {re.search(r"'([0-9a-f-]{36})'", c).group(1) for c in calls[5:]}
        self.assertEqual(len(ids), 1)   # one import id for every batch and the publish

    def test_download_time_is_on_the_server_clock(self):
        log = []
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            ci.upload([row(1, 38.9, -77.0)], approved=first([row(1, 38.9, -77.0)]), run=server(log=log))
        stage = next(c for c in log if "kova_import.stage" in c)
        self.assertIn("'2026-01-01T00:00:00+00:00'", stage)          # the server's now, not the host's
        self.assertEqual(ci.server_clock(lambda sql: "1767225600.5").isoformat(), "2026-01-01T00:00:00.500000+00:00")

    def test_publish_binds_the_values_it_read(self):
        log = []
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            ci.upload([row(1, 38.9, -77.0), row(2, 38.9, -77.0)], run=server(["dc_ddot:1"], log=log))
        self.assertTrue(log[-1].endswith(f", '{SNAPSHOT}', $rows$[]$rows$::jsonb);"))    # p_seen: the snapshot read, sent at any share

    def test_a_publish_lost_then_refused_may_have_committed(self):
        answer, seen = server(), []

        def run(sql, token):
            seen.append(sql)
            if "publish" in sql:
                if seen.count(sql) == 1:
                    raise ci.ConnectionLost("connection reset")
                raise ci.ImportFailed("ERROR: refused: the session ended")
            return answer(sql, token)
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("time.sleep"):
            with self.assertRaisesRegex(ci.ImportFailed, "may have committed.*camera_publish where import_id"):
                ci.upload([row(1, 38.9, -77.0)], approved=first([row(1, 38.9, -77.0)]), run=run)

    def test_a_direction_publish_would_refuse_is_refused_first(self):
        for b in (360, -1, "90", float("nan"), True):
            with self.assertRaisesRegex(ci.ImportFailed, "direction"):
                ci.prepared([row(1, 38.9, -77.0, bearing=b)])
        self.assertEqual(len(ci.prepared([row(1, 38.9, -77.0, bearing=359.9)])[1]), 1)

    def test_an_id_with_a_control_character_refused(self):
        with self.assertRaisesRegex(ci.ImportFailed, "control character"):
            ci.prepared([dict(row(1, 38.9, -77.0), id="dc_ddot:1\nx")])

    def test_the_token_is_redacted_from_errors(self):
        token = "t" * 20 + "SECRETTOKEN"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@127.0.0.1/db"}), \
                mock.patch.object(ci, "psql_binary", return_value="psql"), \
                mock.patch("subprocess.run", return_value=mock.Mock(
                    returncode=3, stdout="", stderr=f"ERROR: x\nLINE 1: select kova_import.live_rows('{token}', 'dc')")):
            with self.assertRaises(ci.ImportFailed) as e:
                ci.psql("select 1;", token)
        self.assertNotIn("SECRETTOKEN", str(e.exception))
        self.assertIn("<token>", str(e.exception))

    def test_plan_lists_added_cameras(self):
        err = io.StringIO()
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("sys.stderr", err):
            ci.upload([row(1, 38.9, -77.0), row(2, 38.95, -77.0)], plan=True, run=server(["dc_ddot:1"]))
        self.assertIn("    added +dc_ddot:2", err.getvalue())

    def test_removing_a_camera_listed_without_a_point_needs_approval(self):
        live = [f"dc_ddot:{i}" for i in range(20)]
        rows = [row(i, 38.9 + i * 0.001, -77.0) for i in range(20) if i != 2]     # 1 of 20 gone: 5%
        server_live = [{"id": r["id"], "kind": "speed", "lat": r["lat"], "lon": r["lon"], "travel_bearing": None}
                       for r in rows] + ["dc_ddot:2"]
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch.dict(ci.UNPLACED, {}, clear=True):
            self.assertEqual(ci.upload(rows, run=server(server_live)), ("dc_ddot", 19))   # a plain removal
            ci.UNPLACED["dc_ddot"] = {"dc_ddot:2"}                                       # listed, no point
            with self.assertRaisesRegex(ci.ImportFailed, f"--allow-removed={fake_digest(unplaced=['dc_ddot:2'])}"):
                ci.upload(rows, run=server(server_live))
            self.assertEqual(ci.upload(rows, approved=fake_digest(unplaced=["dc_ddot:2"]), run=server(server_live)),
                             ("dc_ddot", 19))

    def test_only_a_connection_lost_after_sending_may_have_committed(self):
        self.assertTrue(ci.before_sending('psql: error: connection to server at "db" (1.2.3.4), port 5432 '
                                          'failed: Connection refused'))
        self.assertTrue(ci.before_sending('psql: error: connection to server at "db", port 5432 failed: FATAL:  '
                                          'password authentication failed for user "kova_camera_importer"'))
        self.assertFalse(ci.before_sending("server closed the connection unexpectedly"))
        self.assertFalse(ci.before_sending("ERROR: the session's password expired\nconnection to server was lost"))
        self.assertFalse(ci.before_sending("psql timed out"))
        answer, seen = server(), []

        def run(sql, token):
            seen.append(sql)
            if "publish" in sql:
                raise ci.ConnectionLost('psql: error: connection to server at "db" failed: Connection refused')
            return answer(sql, token)
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("time.sleep"):
            with self.assertRaises(ci.ImportFailed) as e:
                ci.upload([row(1, 38.9, -77.0)], approved=first([row(1, 38.9, -77.0)]), run=run)
        self.assertNotIn("may have committed", str(e.exception))

    def test_newest_homebrew_psql(self):
        kegs = ["/opt/homebrew/opt/postgresql@9/bin/psql", "/opt/homebrew/opt/postgresql@17/bin/psql",
                "/opt/homebrew/opt/postgresql@16/bin/psql"]
        with mock.patch("shutil.which", return_value=None), mock.patch("glob.glob", return_value=kegs):
            self.assertEqual(ci.psql_binary(), "/opt/homebrew/opt/postgresql@17/bin/psql")

    def test_dsn_options_refused(self):
        with self.assertRaisesRegex(ci.ImportFailed, "options"):
            ci.dsn_env("postgresql://u:p@127.0.0.1/db?options=-c%20statement_timeout%3D0")

    def test_id_forms_without_a_value_refused(self):                     # Fable's probe P7
        for bad in ("il:X|None", "de_deldot::all", "x: ", "x:nan", "x:None", " x:1", "x1"):
            with self.assertRaisesRegex(ci.ImportFailed, "without id"):
                ci.check_rows("s", [dict(row(0, 38.9, -77.0), id=bad)])
        ci.check_rows("s", [dict(row(0, 38.9, -77.0), id="il:a & b|NB")])

    def test_a_dc_camera_without_a_point_is_unplaced_whatever_its_status(self):
        feats = [{"attributes": {"OBJECTID": 5, "ENFORCEMENT_TYPE": "Red Light", "CAMERA_STATUS": None,
                                 "CAMERA_LATITUDE": None, "CAMERA_LONGITUDE": None}}]
        with mock.patch.object(ci, "arcgis", return_value=feats):
            self.assertEqual(list(ci.dc()), [])
        self.assertEqual(ci.UNPLACED["dc_ddot"], {"dc:5"})

    def test_upload_needs_the_plans_digest(self):
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@127.0.0.1/db", "KOVA_IMPORT_TOKEN": "t" * 20}):
            with self.assertRaisesRegex(SystemExit, "--upload needs --allow-removed"):
                ci.main(["cameras_import.py", "dc_ddot", "--upload"])

    def test_a_reshaped_feed_is_a_refusal(self):
        with mock.patch.dict(ci.SOURCES, {"dc_ddot": lambda: iter([{}["AddressNumber"]])}), \
                mock.patch.object(ci, "review_due", return_value=False):
            with self.assertRaisesRegex(ci.ImportFailed, "not in the shape this source expects"):
                ci.main(["cameras_import.py", "dc_ddot"])

    def test_dc_rows_with_blanked_fields_are_unplaced_and_deliberate_ones_are_not(self):
        def f(i, **kw):
            a = {"OBJECTID": i, "ACTIVE_STATUS": "Active", "ENFORCEMENT_TYPE": "Red Light", "CAMERA_STATUS": "Live",
                 "CAMERA_LATITUDE": 38.9, "CAMERA_LONGITUDE": -77.0, "LOCATION_DESCRIPTION": "X St"}
            return {"attributes": {**a, **kw}}
        feats = [f(1), f(2, ACTIVE_STATUS=None), f(3, ENFORCEMENT_TYPE=" "), f(4, CAMERA_STATUS=""),
                 f(5, ACTIVE_STATUS="Inactive"), f(6, CAMERA_STATUS="Warning"), f(7, ENFORCEMENT_TYPE="Clear Lane")]
        with mock.patch.object(ci, "arcgis", return_value=feats):
            self.assertEqual([r["id"] for r in ci.dc()], ["dc:1"])
        self.assertEqual(ci.UNPLACED["dc_ddot"], {"dc:2", "dc:3", "dc:4"})

    def test_a_socrata_row_without_a_point_is_unplaced_before_its_filter(self):
        rows = [{":id": "a", "latitude": "53.5", "longitude": "-113.5", "go": "y"},
                {":id": "b", "latitude": None, "longitude": None, "go": None}]
        with mock.patch.object(ci, "get", side_effect=[[{"count": "2"}], rows]):
            got = list(ci.socrata("ab_edmonton", "u", "speed", lambda a: "x", lambda a: a[":id"],
                                  keep=lambda a: a.get("go") == "y")())
        self.assertEqual([r["id"] for r in got], ["ab_edmonton:a"])
        self.assertEqual(ci.UNPLACED["ab_edmonton"], {"ab_edmonton:b"})

    def test_digest_lines_are_framed(self):
        self.assertNotEqual(ci.approval_digest(["-a:1 x\n-a:2 y"]), ci.approval_digest(["-a:1 x", "-a:2 y"]))
        self.assertNotEqual(ci.approval_digest(["a\\nb"]), ci.approval_digest(["a\nb"]))

    def test_dc_limit_and_ids_without_a_value(self):
        self.assertEqual([ci.dc_limit(v) for v in (25, "25", "25 MPH", "25.0", "", None, "n/a", 0)],
                         [25, 25, 25, 25, None, None, None, None])
        for bad in ("il_chicago_speed:None", "dc:", "x:nan"):
            with self.assertRaisesRegex(ci.ImportFailed, "without id"):
                ci.check_rows("dc_ddot", [dict(row(1, 38.9, -77.0), id=bad)])

    def test_a_row_out_of_bounds_counts_as_unplaced(self):
        with mock.patch.dict(ci.UNPLACED, {}, clear=True):
            ci.in_bounds("dc_ddot", [row(1, 38.9, -77.0), row(2, 38.9, 77.0)])
            self.assertEqual(ci.UNPLACED["dc_ddot"], {"dc_ddot:2"})

    def test_a_row_of_an_unknown_kind_code_counts_as_unplaced(self):
        feats = [{"attributes": {"OBJECTID": i, "T": t}, "geometry": {"x": -77.0, "y": 38.9 + i * 0.001}}
                 for i, t in ((1, "S"), (2, "Bus Lane"), (3, "Skip"))]
        src = ci.layer("dc_ddot", "u", ci.mapped("dc_ddot", "T", {"S": "speed", "Skip": None}), lambda a: "x")
        with mock.patch.object(ci, "arcgis", return_value=ci.Features(feats, "OBJECTID")), \
                mock.patch("sys.stderr", io.StringIO()), mock.patch.dict(ci.UNPLACED, {}, clear=True):
            self.assertEqual([r["id"] for r in src()], ["dc_ddot:1"])
            self.assertEqual(ci.UNPLACED["dc_ddot"], {"dc_ddot:2"})   # not 3: mapped to None on purpose

    def test_the_token_is_named_in_the_templates_and_rows_are_sent_as_they_are(self):
        log, name = [], "a :'token' b"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            ci.upload([dict(row(1, 38.9, -77.0), name=name)], approved=first([row(1, 38.9, -77.0)]),
                      run=server(log=log))
        calls = [c for c in log if "kova_import." in c]
        self.assertTrue(calls and all(f"({ci.TOKEN}, " in c for c in calls))
        self.assertTrue(any(json.dumps(name) in c for c in calls))     # the row's text untouched
        captured = {}
        sql = "select 'a :''token'' b';"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@127.0.0.1/db"}), \
                mock.patch.object(ci, "psql_binary", return_value="psql"), \
                mock.patch("subprocess.run", side_effect=lambda *a, **k: captured.update(k) or
                           mock.Mock(returncode=0, stdout="1\n", stderr="")):
            ci.psql(sql, "t" * 20)
        self.assertTrue(captured["input"].endswith(sql))                 # psql() rewrites nothing

    def test_poolers_are_refused(self):
        for dsn in ("postgresql://u:p@aws-0-us-east-1.pooler.supabase.com:6543/postgres",
                    "postgresql://u:p@aws-0-us-east-1.pooler.supabase.com:5432/postgres",
                    "postgresql://u:p@db.example.com:6543/postgres"):
            with self.assertRaisesRegex(ci.ImportFailed, "direct connection"):
                ci.dsn_env(dsn)
        env = ci.dsn_env("postgresql://u:p@db.abcd.supabase.co:5432/postgres?sslrootcert=ca.crt")
        self.assertEqual(env["PGPORT"], "5432")

    def test_an_empty_answer_is_a_lost_call(self):
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@127.0.0.1/db"}), \
                mock.patch.object(ci, "psql_binary", return_value="psql"), \
                mock.patch("subprocess.run", return_value=mock.Mock(returncode=0, stdout="\n", stderr="")):
            with self.assertRaises(ci.ConnectionLost):
                ci.psql("select 1;", "t" * 20)

    def test_plan_lines_escape_invisible_characters(self):
        self.assertEqual(ci.shown('+x:1 speed 1,2 dir none limit 25 "A\u202eB\u200bC"'),
                         '+x:1 speed 1,2 dir none limit 25 "A\\u202eB\\u200bC"')
        self.assertNotEqual(ci.shown("a\u202eb"), ci.shown("a\\u202eb"))      # a literal "\u202e" differs

    def test_speed_limits_out_of_range_are_unknown(self):
        feats = [{"attributes": {"OBJECTID": i, "L": v}, "geometry": {"x": -77.0, "y": 38.9 + i * 0.001}}
                 for i, v in ((1, "25"), (2, "1e20"), (3, "inf"), (4, "-5"))]
        src = ci.layer("dc_ddot", "u", "speed", lambda a: "x", mph=lambda a: a["L"])
        with mock.patch.object(ci, "arcgis", return_value=ci.Features(feats, "OBJECTID")):
            self.assertEqual([r["mph"] for r in src()], [25, None, None, None])
        self.assertIsNone(ci.dc_limit("99999999999999999999"))

    def test_a_deldot_site_without_a_point_covers_every_live_approach(self):
        kml = KML.replace(b"<Point><coordinates>-75.6,39.6,0</coordinates></Point>", b"")
        with mock.patch.object(ci, "kml_placemarks", return_value=list(ci.kml_points(kml))):
            self.assertEqual(list(ci.deldot()), [])
        self.assertTrue(ci.is_unplaced("de_deldot", "de_deldot:12:NB"))
        self.assertTrue(ci.is_unplaced("de_deldot", "de_deldot:12:WB"))   # whatever the text lists now
        self.assertFalse(ci.is_unplaced("de_deldot", "de_deldot:120:NB"))

    def test_upload_refuses_a_short_publish(self):
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=server(publish=2))

    def test_moved_cameras_under_the_same_ids_need_approval(self):
        live = [row(i, 38.9 + i * 0.01, -77.0) for i in range(10)]
        moved = [dict(r) for r in live]
        moved[3]["lat"] += 0.005                                   # 555 m
        moved[4]["kind"] = "red_light"
        log, err = [], io.StringIO()
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("sys.stderr", err):
            with self.assertRaisesRegex(ci.ImportFailed, "removes 0, changes 2, adds 0, renames 0 and nudges 0 of 10"):
                ci.upload(moved, run=server(live, log=log))
            self.assertIn("changed (moved) ~dc_ddot:3", err.getvalue())
            self.assertIn("changed (speed -> red_light) ~dc_ddot:4", err.getvalue())
            digest = fake_digest([], ["dc_ddot:3", "dc_ddot:4"])
            self.assertEqual(ci.upload(moved, approved=digest, plan=True, run=server(live)), ("dc_ddot", 0))
            self.assertEqual(ci.upload(moved, approved=digest, run=server(live, log=log)), ("dc_ddot", 10))
            self.assertIn('["dc_ddot:3", "dc_ddot:4"]', log[-1])   # the server checks the changed set
            moved[5]["lat"] += 0.0001                              # 11 m: one more, another set
            with self.assertRaisesRegex(ci.ImportFailed, "this run.s cameras have approval"):
                ci.upload(moved, approved=digest, run=server(live))
        self.assertNotEqual(fake_digest(["dc_ddot:3"]), fake_digest([], ["dc_ddot:3"]))
        self.assertEqual(fake_digest(["a", "b"]), fake_digest(["b", "a"], []))

    def test_plan_lists_renames(self):
        live = [row(1, 38.9, -77.0, name="14th St NW")]
        err = io.StringIO()
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("sys.stderr", err):
            ci.upload([row(1, 38.9, -77.0, name="14th St NW & K St")], plan=True, run=server(live))
        self.assertIn("1 renamed", err.getvalue())
        self.assertIn("renamed =dc_ddot:1", err.getvalue())         # the database's line (SQL suite)

    def test_repeated_ids_refused_before_the_merge(self):
        a, b = row(1, 38.9, -77.0, name="14th St NW"), row(1, 38.9001, -77.0, name="14th St NW")   # 11 m
        with self.assertRaisesRegex(ci.ImportFailed, "repeated ids"):
            ci.prepared([a, b])
        with self.assertRaisesRegex(ci.ImportFailed, "without id"):
            ci.prepared([dict(a, id=None)])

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
                 {"attributes": {"OBJECTID": 9, "Loc": "SB Main", "Lim": "abc"}, "geometry": {"x": -122.31, "y": 47.61}},
                 {"attributes": {"OBJECTID": 10, "Loc": "EB Pine", "Lim": "inf"}, "geometry": {"x": -122.32, "y": 47.62}}]
        with mock.patch.object(ci, "arcgis", return_value=feats):
            rows = list(ci.layer("wa_seattle", "u", "speed", lambda a: a["Loc"], texts=("Loc",),
                                 mph=lambda a: a["Lim"])())
        self.assertEqual([(r["id"], r["travel_bearing"], r["mph"], r["name"]) for r in rows],
                         [("wa_seattle:7", 0, 25, "NB 45th St NE"), ("wa_seattle:9", 180, None, "SB Main"),
                          ("wa_seattle:10", 90, None, "EB Pine")])

    def test_seattle_block_the_box_left_out_quietly(self):
        feats = [{"attributes": {"OBJECTID": 1, "Camera_Type": "Block-the-Box", "SPD_Camera_Name": "3rd Ave & Pine St",
                                 "Site_ID": "BTB1"}, "geometry": {"x": -122.34, "y": 47.61}}]
        feats += [{"attributes": {"OBJECTID": n, "Camera_Type": "Full-Time Speed", "Site_ID": f"SEAF{n}"},
                   "geometry": {"x": -122.3, "y": 47.6}} for n in range(123, 130)]   # the held-back ones
        err = io.StringIO()
        with mock.patch.object(ci, "arcgis", return_value=feats), mock.patch("sys.stderr", err):
            self.assertEqual(list(ci.SOURCES["wa_seattle"]()), [])
        self.assertNotIn("unknown", err.getvalue())

    def test_seattle_nameless_block_the_box_does_not_abort(self):
        feats = [{"attributes": {"OBJECTID": 2, "Camera_Type": "Block-the-Box", "Site_ID": "BTB9"},
                  "geometry": {"x": -122.34, "y": 47.61}}]                     # no name at all
        feats += [{"attributes": {"OBJECTID": n, "Camera_Type": "Full-Time Speed", "Site_ID": f"SEAF{n}"},
                   "geometry": {"x": -122.3, "y": 47.6}} for n in range(123, 130)]
        with mock.patch.object(ci, "arcgis", return_value=feats), mock.patch("sys.stderr", io.StringIO()):
            self.assertEqual(list(ci.SOURCES["wa_seattle"]()), [])

    def test_dc_bearing_only_for_one_direction(self):
        def feat(oid, desc):
            return {"attributes": {"OBJECTID": oid, "ACTIVE_STATUS": "Active", "ENFORCEMENT_TYPE": "Speed", "CAMERA_STATUS": "Live",
                                   "DEVICE_MOBILITY": "Fixed", "CAMERA_LATITUDE": 38.9 + oid * 0.01,
                                   "CAMERA_LONGITUDE": -77.0, "LOCATION_DESCRIPTION": desc, "SPEED_LIMIT": 25}}
        feats = [feat(1, "1400 BLK 14TH ST NW N/B AND S/B"), feat(2, "BENNING RD NE E/B"),
                 feat(3, "Southbound 3RD ST TUNNEL"), feat(4, "K ST NW")]
        with mock.patch.object(ci, "arcgis", return_value=feats):
            rows = list(ci.dc())
        self.assertEqual([r["travel_bearing"] for r in rows], [None, 90, 180, None])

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
        a = row(3, 29.965531, -90.109873, source="la_new_orleans", bearing=0, kind="red_light",
                name="S Carrollton Ave @ Palmetto St")
        b = row(86, 29.965763, -90.109949, source="la_new_orleans", bearing=0, kind="red_light",
                name="S Carrollton Ave @ Palmetto St")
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
        a = row(8, 39.286594, -76.614023, name="Light St SB & Pratt St EB")
        b = row(24, 39.286902, -76.613695, name="E Pratt St EB @ Light St SB")
        self.assertEqual(len(ci.collapse([a, b])), 1)
        self.assertEqual(len(ci.collapse([row(1, 39.0, -77.0, name="Oak St"), row(2, 39.0006, -77.0, name="Oak St")])), 2)

    def test_different_streets_kept_however_close(self):
        # Chicago's two northbound cameras 27 m apart on Cornell Dr and Stony Island Ave.
        a = row("6715 S Cornell Dr|NB", 41.773, -87.586, source="il_chicago_redlight", bearing=0,
                kind="red_light", name="6715 S Cornell Dr NB")
        b = row("6717 S Stony Island Ave|NB", 41.77324, -87.586, source="il_chicago_redlight", bearing=0,
                kind="red_light", name="6717 S Stony Island Ave NB")
        self.assertEqual(len(ci.collapse([a, b])), 2)
        # two addresses stay two even at one spot; at one spot, names without addresses merge
        self.assertEqual(len(ci.collapse([a, dict(b, lat=41.77301)])), 2)
        c, d = row(1, 41.8, -87.6, name="Halsted & 79th"), row(2, 41.80001, -87.6, name="79th & Halsted St")
        self.assertEqual(len(ci.collapse([c, d])), 1)

    def test_street_words(self):
        self.assertEqual(ci.place_words("E Pratt St EB @ Light St SB"),
                         (None, {"e"}, {"e|pratt street": 1, "light street": 1}))
        self.assertEqual(ci.place_words("6715 S Cornell Dr NB"), ("6715", {"s"}, {"s|cornell drive": 1}))
        self.assertEqual(ci.place_words("K St NW & 14th St N/B"), (None, {"nw"}, {"k street|nw": 1, "14th street": 1}))
        self.assertFalse(ci.same_streets("W Broad St & N 5th St", "N Broad St & W 5th St"))   # per street
        self.assertTrue(ci.same_streets("K St NW & 14th St NW", "14th St NW @ K St NW"))
        self.assertTrue(ci.same_streets("Eastbound N. Dale Mabry Highway at W. Columbus Drive",
                                        "Westbound N. Dale Mabry Highway at W. Columbus Drive"))
        self.assertFalse(ci.same_streets(None, "A St"))
        self.assertTrue(ci.same_streets("Poydras St @ Loyola Ave", "Poyrdas St @ Loyola Ave"))
        self.assertFalse(ci.same_streets("100 Main St NB", "120 Main St NB"))          # two addresses
        self.assertTrue(ci.same_streets("100 Main St NB", "100 Main Street"))
        self.assertFalse(ci.same_streets("170 Street At 118 Avenue", "170 Street At 111 Avenue"))
        self.assertFalse(ci.same_streets("Ave", "5th Ave"))
        self.assertFalse(ci.same_streets("Main St", "Main St & Oak Ave"))             # both streets needed
        self.assertFalse(ci.same_streets("Madison St", "Addison St"))
        self.assertFalse(ci.same_streets("1200 Blk Main St", "1400 Blk Main St"))
        self.assertFalse(ci.same_streets("Washington Blvd & Fremont", "Washington Blvd & Fairmont"))
        self.assertFalse(ci.same_streets("Main St & Oak Ave", "Main Ave & Oak St"))     # suffixes kept with their street
        self.assertFalse(ci.same_streets("E Main St", "W Main St"))
        self.assertFalse(ci.same_streets("Pulaski Rd & 110th St", "Pulaski Rd & 111th St"))
        self.assertFalse(ci.same_streets("E St NW", "F St NW"))
        self.assertTrue(ci.same_streets("170 Street At 118 Avenue", "118 Avenue at 170 Street"))
        self.assertTrue(ci.same_streets("100 BLK X ST NW E/B", "100 Blk X St NW"))
        self.assertFalse(ci.same_streets("Route 1 & Main St", "Route 9 & Main St"))
        self.assertFalse(ci.same_streets("Avenue A & 5th St", "Avenue B & 5th St"))
        self.assertFalse(ci.same_streets("I-95 NB at Exit 4", "I-95 NB at Exit 5"))
        self.assertFalse(ci.same_streets("Walker Rd & Elm St", "Walton Rd & Elm St"))   # two edits
        self.assertTrue(ci.same_streets("Gessner Rd & Elm St", "Gesner Rd & Elm St"))   # one dropped
        self.assertFalse(ci.same_streets("6715 S Cornell Dr NB", "6717 S Stony Island Ave NB"))
        self.assertFalse(ci.same_streets("Main St & 1st Ave", "Main St & 2nd Ave"))

    def test_first_of_group_not_chain(self):
        # 0 m, 25 m, 50 m along one road: the third is 50 m from the first, so it stays.
        rows = [row(i, 39.0 + i * 0.000225, -77.0, bearing=0, name="Oak St") for i in range(3)]
        self.assertEqual([r["id"] for r in ci.collapse(rows)], ["dc_ddot:0", "dc_ddot:2"])


class Secrets(unittest.TestCase):
    def test_nothing_secret_in_psql_arguments(self):
        seen = {}

        def fake(args, **kw):
            seen.update(args=args, env=kw["env"], input=kw["input"])
            return mock.Mock(returncode=0, stdout="7\n", stderr="")
        dsn = ("postgresql://kova_camera_importer.ref:s3cr%40t@db.example:5432/postgres"
               "?sslmode=verify-full&sslrootcert=/ca.pem")
        token = "tok_" + "a" * 40
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": dsn}), mock.patch("subprocess.run", side_effect=fake), \
                mock.patch.object(ci, "psql_binary", return_value="psql"):
            self.assertEqual(ci.psql("select 7;", token), "7")
        joined = " ".join(seen["args"])
        self.assertNotIn("s3cr", joined)
        self.assertNotIn(token, joined)
        self.assertEqual(seen["env"]["PGPASSWORD"], "s3cr@t")
        self.assertEqual(seen["env"]["PGUSER"], "kova_camera_importer.ref")
        self.assertEqual((seen["env"]["PGSSLMODE"], seen["env"]["PGSSLROOTCERT"]), ("verify-full", "/ca.pem"))
        self.assertEqual(seen["env"]["PGOPTIONS"], f"-c kova.token={token}")   # a startup option
        self.assertNotIn(token, seen["input"])                                # never in a statement

    def test_bad_token_refused(self):
        for token in ("short", "x' ; drop table y; --" + "a" * 20):
            with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@127.0.0.1/db"}):
                with self.assertRaises(ci.ImportFailed):
                    ci.psql("select 1;", token)

    def test_only_connection_loss_is_retried(self):
        calls = []

        def run(sql, token):
            calls.append(sql)
            if "stage" in sql:
                raise ci.ImportFailed("ERROR: rows of another source or without id")
            if "changes" in sql:
                return json.dumps({"added": [], "changed": [], "renamed": [], "nudged": []})
            if "live_rows" in sql:
                return json.dumps({"snapshot": SNAPSHOT, "cameras": []})
            return str(datetime.datetime.fromisoformat(SERVER_NOW).timestamp()) if "now()" in sql else "[]"
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=run)
        self.assertEqual(sum("stage" in c for c in calls), 1)

    def test_exit_status_two_is_connection_loss(self):
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_DSN": "postgresql://u:p@127.0.0.1/db"}), \
                mock.patch.object(ci, "psql_binary", return_value="psql"), \
                mock.patch("subprocess.run", return_value=mock.Mock(returncode=2, stdout="", stderr="could not connect")):
            with self.assertRaises(ci.ConnectionLost):
                ci.psql("select 1;", "a" * 20)

    def test_cached_downloads_cannot_upload(self):
        with mock.patch.dict(os.environ, {"KOVA_CAMERA_SOURCE_CACHE": "/tmp/x", "KOVA_IMPORT_TOKEN": "t"}):
            with self.assertRaises(ci.ImportFailed):
                ci.upload([row(1, 38.9, -77.0)], run=lambda sql, token: "1")


class Round3(unittest.TestCase):
    def test_ottawa_notes_switch_cameras_off_and_new_notes_fail(self):
        def f(oid, desc, facing=None, point=True):
            return {"attributes": {"ObjectId": oid, "location_desc": desc, "CAMERA_FACING": facing},
                    "geometry": {"x": -75.7, "y": 45.3} if point else None}
        notes = [f(87, n, point=False) for n in sorted(ci.OTTAWA_NOTES)]
        cams = [f(1, "Kent Street and Gloucester Street", "Northbound"),
                f(18, "Greenbank Road and Berrigan Drive/Wessex Road", "Southbound"),
                f(19, "Greenbank Road and Berrigan Drive/Wessex Road", "Northbound"),
                f(80, "Jeanne D'Arc Boulevard and Vineyard Drive/ Fortune Drive", "Northbound")]

        def run(feats):
            with mock.patch.object(ci, "arcgis", return_value=ci.Features(feats, "ObjectId")):
                return [r["id"] for r in ci.SOURCES["on_ottawa"]()]
        self.assertEqual(run(cams + notes), ["on_ottawa:1", "on_ottawa:19"])
        # the city tidies the text: still held back
        tidy = cams[:3] + [f(80, "Jeanne D'Arc Boulevard and Vineyard Drive/Fortune Drive ", "Northbound")]
        self.assertEqual(run(tidy + notes), ["on_ottawa:1", "on_ottawa:19"])
        with self.assertRaisesRegex(ci.ImportFailed, "Bank Street"):        # a new note
            run(cams + notes + [f(89, "*Please note that the camera at Bank Street has been deactivated.", point=False)])
        with self.assertRaisesRegex(ci.ImportFailed, "notes no longer"):    # a note removed
            run(cams + notes[:1])
        with self.assertRaisesRegex(ci.ImportFailed, "other than one row"): # a held-back row renamed away
            run(cams[:3] + [f(80, "Jeanne D'Arc Blvd & Vineyard Dr", "Northbound")] + notes)
        with self.assertRaisesRegex(ci.ImportFailed, "other than one row"): # or doubled
            run(cams + [f(81, "Jeanne D'Arc Boulevard and Vineyard Drive/ Fortune Drive", "Northbound")] + notes)

    def test_rows_take_the_layers_own_id_field(self):
        feats = ci.Features([{"attributes": {"OBJECTID_1": 5, "OBJECTID": 9, "NAME": "A Rd @ B Rd"},
                              "geometry": {"x": -79.7, "y": 43.7}}], "OBJECTID_1")
        with mock.patch.object(ci, "arcgis", return_value=feats):
            self.assertEqual([r["id"] for r in ci.SOURCES["on_peel"]()], ["on_peel:5"])

    def test_refresh_placing_outside_bounds_is_not_committed(self):
        fresh()
        body = mock.MagicMock()
        body.__enter__.return_value = body
        body.read.return_value = json.dumps({"elements": [node(29.0, -82.5)]}).encode()
        with mock.patch("urllib.request.urlopen", return_value=body), refreshing():
            with self.assertRaisesRegex(ci.ImportFailed, "outside its bounds"):
                list(ci.listed("t", "red_light", "27,-83,28,-82", ["A St & B St"])())
        self.assertEqual(ci._read_json(ci.PLACEMENTS), {})

    def test_cli_guards(self):
        with self.assertRaises(SystemExit):
            ci.main(["cameras_import.py"])
        with mock.patch.object(ci, "REFRESH", True), self.assertRaisesRegex(SystemExit, "separate run"):
            ci.main(["cameras_import.py", "fl_tampa", "--refresh-placements", "--upload"])
        with mock.patch.dict(os.environ, {"KOVA_CAMERA_SOURCE_CACHE": "/tmp/x"}), NO_NETWORK:
            with self.assertRaisesRegex(SystemExit, "dry runs only"):     # refused before downloading
                ci.main(["cameras_import.py", "dc_ddot", "--upload"])
        with NO_NETWORK, self.assertRaisesRegex(SystemExit, "allow-removed=DIGEST"):
            ci.main(["cameras_import.py", "dc_ddot", "--upload", "--allow-removed=19"])
        with NO_NETWORK, self.assertRaisesRegex(SystemExit, "unknown argument '--uplaod'"):
            ci.main(["cameras_import.py", "dc_ddot", "--uplaod"])
        with NO_NETWORK, self.assertRaisesRegex(SystemExit, "goes with --upload or --plan"):
            ci.main(["cameras_import.py", "dc_ddot", "--allow-removed=0123456789abcdef0123456789abcdef"])
        env = {k: v for k, v in os.environ.items() if not k.startswith("KOVA_")}
        with mock.patch.dict(os.environ, env, clear=True), NO_NETWORK:   # checked before downloading
            with self.assertRaisesRegex(SystemExit, "KOVA_IMPORT_DSN and KOVA_IMPORT_TOKEN"):
                ci.main(["cameras_import.py", "dc_ddot", "--plan"])
            os.environ.update(KOVA_IMPORT_DSN="postgresql://u:p@db.example/postgres", KOVA_IMPORT_TOKEN="t" * 20)
            with self.assertRaisesRegex(SystemExit, "sslrootcert"):
                ci.main(["cameras_import.py", "dc_ddot", "--plan"])

    def test_plan_reports_a_large_removal_without_failing(self):
        live = [f"dc_ddot:{i}" for i in range(20)]
        err = io.StringIO()
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), mock.patch("sys.stderr", err):
            self.assertEqual(ci.upload([row(1, 38.9, -77.0)], plan=True, run=server(live)), ("dc_ddot", 0))
        digest = fake_digest([i for i in live if i != "dc_ddot:1"])
        self.assertIn(f"--allow-removed={digest}", err.getvalue())

    def test_a_direction_dropped_leaves_the_name(self):
        with mock.patch.object(ci, "PLACEMENTS", REAL_PLACEMENTS), NO_NETWORK:
            rows = {r["id"]: r for r in ci.SOURCES["fl_tampa"]()}
        self.assertEqual(rows["fl_tampa:eastbound-n-dale-mabry-highway-at-w-columbus-drive"]["name"],
                         "N. Dale Mabry Highway at W. Columbus Drive")
        self.assertEqual(rows["fl_tampa:eastbound-s-dale-mabry-highway-at-w-kennedy-boulevard"]["name"],
                         "S. Dale Mabry Highway at W. Kennedy Boulevard")
        self.assertEqual(rows["fl_tampa:northbound-s-dale-mabry-highway-at-w-kennedy-boulevard"]["name"],
                         "Northbound S. Dale Mabry Highway at W. Kennedy Boulevard")

    def test_dsn_parameters(self):
        env = ci.dsn_env("postgresql://u:p@db.example:5432/postgres?sslmode=verify-full&sslrootcert=/ca.pem")
        self.assertEqual((env["PGSSLMODE"], env["PGSSLROOTCERT"]), ("verify-full", "/ca.pem"))
        with self.assertRaisesRegex(ci.ImportFailed, "sslmode=verify-ca"):  # no host name check
            ci.dsn_env("postgresql://u:p@db.example:5432/postgres?sslmode=verify-ca&sslrootcert=/ca.pem")
        with self.assertRaisesRegex(ci.ImportFailed, "sslrootcert"):        # verify-full needs the CA
            ci.dsn_env("postgresql://u:p@db.example/postgres")
        for weak in ("require", "prefer", "disable"):
            with self.assertRaisesRegex(ci.ImportFailed, "does not check the server"):
                ci.dsn_env(f"postgresql://u:p@db.example/postgres?sslmode={weak}&sslrootcert=/ca.pem")
        self.assertNotIn("PGSSLMODE", ci.dsn_env("postgresql://u:p@127.0.0.1:5432/postgres"))
        with self.assertRaisesRegex(ci.ImportFailed, "gssencmode"):
            ci.dsn_env("postgresql://u:p@127.0.0.1/postgres?gssencmode=disable")

    def test_scram_verifier(self):
        # RFC 7677's example: user "user", password "pencil", salt W22ZaJ0SNY7soEsUEjb6gQ==, 4096.
        import base64
        v = ci.scram_verifier("pencil" * 3, salt=base64.b64decode("W22ZaJ0SNY7soEsUEjb6gQ=="))
        self.assertRegex(v, r"^SCRAM-SHA-256\$4096:W22ZaJ0SNY7soEsUEjb6gQ==\$[A-Za-z0-9+/=]{44}:[A-Za-z0-9+/=]{44}$")
        with self.assertRaises(ci.ImportFailed):
            ci.scram_verifier("short")


class SourceRules(unittest.TestCase):
    def test_dc_leaves_out_portable_and_warning(self):
        def f(i, status="Live", mobility=None, kind="Speed"):
            return {"attributes": {"OBJECTID": i, "ACTIVE_STATUS": "Active", "ENFORCEMENT_TYPE": kind, "CAMERA_STATUS": status,
                                   "DEVICE_MOBILITY": mobility, "CAMERA_LATITUDE": 38.9, "CAMERA_LONGITUDE": -77.0,
                                   "LOCATION_DESCRIPTION": "100 BLK X ST NW E/B", "SPEED_LIMIT": 25}}
        feats = [f(1), f(2, mobility="Fixed"), f(3, mobility="Portable"), f(4, mobility=" portable\xa0"),
                 f(5, status="Warning"), f(6, status="Configuration"), f(7, kind="Clear Lane"),
                 f(8, kind="Red Light"), f(9, kind="Red Light", mobility="Portable"), f(10, mobility="\xa0")]
        with mock.patch.object(ci, "arcgis", return_value=feats), mock.patch.object(ci, "DC_BLANK_MOBILITY_IS_FIXED", False):
            self.assertEqual([r["id"] for r in ci.dc()], ["dc:2", "dc:8"])   # blank speed mobility held back
        with mock.patch.object(ci, "arcgis", return_value=feats), mock.patch.object(ci, "DC_BLANK_MOBILITY_IS_FIXED", True):
            self.assertEqual([r["id"] for r in ci.dc()], ["dc:1", "dc:2", "dc:8", "dc:10"])

    def test_listed_without_a_point_is_recorded(self):
        feats = [{"attributes": {"OBJECTID": i, "ACTIVE_STATUS": "Active", "ENFORCEMENT_TYPE": "Red Light", "CAMERA_STATUS": "Live",
                                 "CAMERA_LATITUDE": lat, "CAMERA_LONGITUDE": -77.0, "LOCATION_DESCRIPTION": "X St"}}
                 for i, lat in ((1, 38.9), (2, None))]
        with mock.patch.object(ci, "arcgis", return_value=feats):
            self.assertEqual([r["id"] for r in ci.dc()], ["dc:1"])
        self.assertEqual(ci.UNPLACED["dc_ddot"], {"dc:2"})
        rows = [{":id": "a", "latitude": "41.9", "longitude": "-87.6"}, {":id": "b", "latitude": None, "longitude": None}]
        with mock.patch.object(ci, "get", side_effect=[[{"count": "2"}], rows]):
            got = list(ci.socrata("il_chicago_speed", "u", "speed", lambda a: "x", lambda a: a[":id"])())
        self.assertEqual([r["id"] for r in got], ["il_chicago_speed:a"])
        self.assertEqual(ci.UNPLACED["il_chicago_speed"], {"il_chicago_speed:b"})

    def test_publish_is_told_which_removals_are_listed_without_a_point(self):
        live = [f"dc_ddot:{i}" for i in range(20)]
        rows = [row(i, 38.9 + i * 0.001, -77.0) for i in range(20) if i != 2]
        server_live = [{"id": r["id"], "kind": "speed", "lat": r["lat"], "lon": r["lon"], "travel_bearing": None}
                       for r in rows] + ["dc_ddot:2"]
        log = []
        with mock.patch.dict(os.environ, {"KOVA_IMPORT_TOKEN": "t"}), \
                mock.patch.dict(ci.UNPLACED, {"dc_ddot": {"dc_ddot:2"}}, clear=True):
            ci.upload(rows, approved=fake_digest(unplaced=["dc_ddot:2"]), run=server(server_live, log=log))
        self.assertTrue(log[-1].endswith(f"'{SNAPSHOT}', $rows$[\"dc_ddot:2\"]$rows$::jsonb);"))

    def test_seattle_held_back_by_site_and_other_nameless_fail(self):
        def f(oid, site, name=None, school="NA"):
            return {"attributes": {"ObjectId": oid, "Site_ID": site, "SPD_Camera_Name": name, "School_Name": school,
                                   "Camera_Type": "Full-Time Speed"}, "geometry": {"x": -122.3, "y": 47.6}}
        held = [f(100 + n, f"SEAF{n}") for n in range(123, 130)]

        def run(feats):
            with mock.patch.object(ci, "arcgis", return_value=ci.Features(feats, "ObjectId")):
                return [r["id"] for r in ci.SOURCES["wa_seattle"]()]
        self.assertEqual(run([f(1, "SEAF001", "NB Aurora Ave N")] + held), ["wa_seattle:1"])
        with self.assertRaisesRegex(ci.ImportFailed, "SEAF130"):
            run(held + [f(2, "SEAF130")])
        with self.assertRaisesRegex(ci.ImportFailed, "other than one row"):
            run(held[1:])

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
