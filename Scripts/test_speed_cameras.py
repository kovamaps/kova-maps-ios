"""The bundled camera data: which OSM tags count, the file format the app reads, the countries
left out, and placing New York City's ticket sites."""
import datetime
import json
import os
import struct
import unittest

import speed_cameras as sc

RESOURCES = sc.RESOURCES


def node(id_, lat=40.7, lon=-73.9, **tags):
    return {"type": "node", "id": id_, "lat": lat, "lon": lon, "tags": {k.replace("__", ":"): v for k, v in tags.items()}}


def relation(enforcement, *members, **tags):
    return {"type": "relation", "tags": {"enforcement": enforcement, **tags},
            "members": [{"type": "node", "ref": ref, "role": role} for role, ref in members]}


class Kinds(unittest.TestCase):
    def test_values(self):
        for value, kind in {None: sc.SPEED, "maxspeed": sc.SPEED, "speed": sc.SPEED,
                            "traffic_signals": sc.RED_LIGHT, "red_light_camera": sc.RED_LIGHT,
                            "average_speed": sc.AVERAGE, "maxspeed;traffic_signals": sc.RED_LIGHT_AND_SPEED,
                            "traffic_signals; maxspeed": sc.RED_LIGHT_AND_SPEED,
                            "maxspeed;road_marking": sc.SPEED, "check": None, "toll": None, "maxweight": None}.items():
            self.assertEqual(sc.kind_for(value), kind, value)

    def test_two_relations_on_one_camera(self):
        self.assertEqual(sc.combine(sc.SPEED, sc.RED_LIGHT), sc.RED_LIGHT_AND_SPEED)
        self.assertEqual(sc.combine(sc.AVERAGE, sc.SPEED), sc.AVERAGE)
        self.assertEqual(sc.combine(None, sc.RED_LIGHT), sc.RED_LIGHT)
        self.assertEqual(sc.combine(sc.RED_LIGHT_AND_SPEED, sc.AVERAGE), sc.RED_LIGHT_AND_SPEED)

    def test_cameras(self):
        nodes = {n["id"]: n for n in [
            node(1, highway="speed_camera", maxspeed="25 mph", direction="90;SW"),
            node(2, highway="traffic_signals"),                       # a relation's device
            node(3, highway="speed_camera", enforcement="check"),
            node(4, highway="traffic_signals"),                       # only a relation's `force`
            node(5, highway="traffic_signals")]}                      # nobody's
        got = sc.osm_cameras(nodes, [relation("traffic_signals", ("device", 2)), relation("maxspeed", ("device", 2), maxspeed="50"),
                                     relation("traffic_signals", ("force", 4)), relation("maxspeed", ("force", 5))])
        self.assertEqual([(c[0], c[1], c[4], c[5], c[6]) for c in got],
                         [(1, 0, 90.0, sc.SPEED, 40), (1, 1, 225.0, sc.SPEED, 40),
                          (2, 0, None, sc.RED_LIGHT_AND_SPEED, 50), (4, 0, None, sc.RED_LIGHT, None)])

    def test_limits(self):
        self.assertEqual([sc.limit_kph(v) for v in ("50", "30 mph", "RU:urban", "none", None, "50;70", "0")],
                         [50, 48, None, None, None, None, None])


class Bundle(unittest.TestCase):
    def test_format(self):
        data = sc.pack([(7, 1, 40.7, -73.9, 359.96, sc.RED_LIGHT, None), (9, 0, -33.8, 151.2, None, sc.SPEED, 60)],
                       datetime.date(2026, 12, 24))
        self.assertEqual(sc.HEADER.unpack_from(data), (b"KCM1", 20811, 2))
        self.assertEqual(sc.RECORD.unpack_from(data, 12), (9, -338000000, 1512000000, 0xFFFF, 1, 60))
        self.assertEqual(sc.RECORD.unpack_from(data, 32), (7, 407000000, -739000000, 0, 0x12, 0))

    def test_committed_bundle(self):
        with open(os.path.join(RESOURCES, "SpeedCameras.bin"), "rb") as f:
            data = f.read()
        magic, _, count = sc.HEADER.unpack_from(data)
        self.assertEqual((magic, len(data)), (b"KCM1", sc.HEADER.size + count * sc.RECORD.size))
        self.assertGreater(count, 60_000)
        rows = list(sc.RECORD.iter_unpack(data[sc.HEADER.size:]))
        self.assertEqual([r[1] for r in rows], sorted(r[1] for r in rows))
        self.assertTrue(all(abs(r[1]) <= 9e8 and abs(r[2]) <= 18e8 and r[4] & 15 in sc.KIND_NAMES for r in rows))
        # None in the middle of a country where warnings are illegal.
        for name, (s, w, n, e) in {"Paris": (48.6, 2.0, 49.1, 2.7), "Berlin": (52.3, 13.1, 52.7, 13.7),
                                   "Vienna": (48.1, 16.2, 48.3, 16.5), "Ankara": (39.7, 32.5, 40.1, 33.1)}.items():
            self.assertFalse([r for r in rows if s <= r[1] / 1e7 <= n and w <= r[2] / 1e7 <= e], name)

    def test_banned_countries_come_from_the_app(self):
        self.assertEqual(sc.banned_codes(), {"FR", "GP", "MQ", "GF", "RE", "YT", "DE", "CH", "AT", "BE",
                                             "LU", "SK", "TR", "CY", "BA"})
        square = [[0, 0], [10, 0], [10, 10], [0, 10], [0, 0]]
        hole = [[4, 4], [6, 4], [6, 6], [4, 6], [4, 4]]
        shape = {"features": [{"properties": {"ISO_A2_EH": "FR"}, "geometry": {"type": "Polygon", "coordinates": [square, hole]}},
                              {"properties": {"ISO_A2_EH": "ES"}, "geometry": {"type": "Polygon", "coordinates": [square]}}]}
        found, shapes = sc.banned_shapes(shape, {"FR"})
        self.assertEqual(found, {"FR"})
        self.assertEqual([sc.country_of(*p, shapes) for p in ((2, 2), (5, 5), (2, 11))], ["FR", None, None])


def segment(name, points, way="TW", mph="25", borough="3"):
    return {"the_geom": {"type": "MultiLineString", "coordinates": [points]}, "full_street_name": name,
            "stname_label": name, "boroughcode": borough, "trafdir": way, "posted_speed": mph}


class NewYork(unittest.TestCase):
    def test_sites(self):
        self.assertEqual(sc.site("WB ASTOR AVE @ WILSON AVENUE"), (270, "ASTOR AVE", "WILSON AVE"))
        self.assertEqual(sc.site("LINDEN BLVD (E/B) @ E 129TH ST"), (90, "LINDEN BLVD", "E 129 ST"))
        self.assertEqual(sc.site("BEACH CHANNEL DR (W/B) @ B 140TH ST"), (270, "BEACH CHANNEL DR", "BEACH 140 ST"))
        self.assertIsNone(sc.site("EB THOMSN AVE. SKILLMN AV- 32 PL"))
        self.assertEqual(sc.street("E  43 ST"), sc.street("E 43rd Street"))
        self.assertEqual(sc.nice("E 43 ST"), "E 43rd St")
        self.assertEqual(sc.nice("112 AVE"), "112th Ave")

    def test_column_cut(self):
        self.assertEqual(sc.readings("WB ASTOR AVE @ WILSO", "N AVE")[0], "WB ASTOR AVE @ WILSON AVE")
        self.assertEqual(sc.readings("NB CONEY ISLAND AVE", "@ 1 CT"), ["NB CONEY ISLAND AVE @ 1 CT"])
        self.assertEqual(sc.readings("SB 4TH AVE @ 72ND ST", None), ["SB 4TH AVE @ 72ND ST"])

    def streets(self):
        corner = [-73.9, 40.7]
        # An avenue leaning 29° like Manhattan's, a two-way cross street, and one far away.
        north = [corner[0] + 0.00128, corner[1] + 0.00175]
        south = [corner[0] - 0.00128, corner[1] - 0.00175]
        return sc.Streets([segment("1 AVE", [south, corner], "FT"), segment("1 AVE", [corner, north], "FT"),
                           segment("E  43 ST", [[corner[0] - 0.002, corner[1] + 0.001], corner]),
                           segment("OTHER ST", [[-73.95, 40.75], [-73.96, 40.75]])])

    def test_placing(self):
        streets = self.streets()
        point, heading, mph, names = streets.place("3", 0, "1 AVE", "E 43 ST")
        self.assertEqual((point, names, mph), ((-73.9, 40.7), ("1 AVE", "E 43 ST"), "25"))
        self.assertAlmostEqual(heading, 29, delta=2)
        # The avenue is one way north, so a southbound site there has no known direction.
        self.assertIsNone(streets.place("3", 180, "1 AVE", "E 43 ST")[1])
        self.assertIsNone(streets.place("3", 0, "1 AVE", "OTHER ST"))
        self.assertIsNone(streets.place("3", 0, "1 AVE", "E 44 ST"))      # not the next number over
        self.assertIsNone(streets.place("1", 0, "1 AVE", "E 43 ST"))      # not in another borough

    def test_a_site_whose_corner_is_on_the_other_carriageway(self):
        """Hylan Boulevard at Rose Avenue: the cross street ends at the southbound side."""
        north, south = [[-73.9, 40.69], [-73.9, 40.71]], [[-73.9002, 40.71], [-73.9002, 40.7]]
        streets = sc.Streets([segment("MAIN BLVD", [north[0], [-73.9, 40.7], north[1]], "FT"), segment("MAIN BLVD", south, "FT", "30"),
                              segment("MAIN BLVD", [south[1], [-73.9002, 40.69]], "FT", "30"), segment("ROSE AVE", [[-73.91, 40.7], south[1]])])
        ticket = lambda text: [("2026-11-01", [{"street_name": text, "intersecting_street": None, "violation_county": "BK", "n": "40"}])]
        self.assertIsNone(streets.place("3", 0, "MAIN BLVD", "ROSE AVE")[1])
        for text, way, mph in (("NB MAIN BLVD @ ROSE AVE", 0, 25), ("SB MAIN BLVD @ ROSE AVE", 180, 30)):
            rows, dropped, _, _ = sc.nyc_cameras({"speed": ticket(text)}, streets)
            self.assertEqual([(r["name"], r["mph"]) for r in rows], [(text[:2] + " Main Blvd @ Rose Ave", mph)])
            self.assertLess(sc.turn(rows[0]["bearing"], way), 1)
            self.assertFalse(dropped)
        # Nothing on Main Boulevard goes east: no all-round warning in its place.
        rows, dropped, missed, _ = sc.nyc_cameras({"speed": ticket("EB MAIN BLVD @ ROSE AVE")}, streets)
        self.assertEqual((rows, dict(dropped), len(missed)), ([], {("speed", "no such direction"): 1}, 1))
        # A ticket that names no direction still makes a site, whichever way.
        rows, *_ = sc.nyc_cameras({"speed": ticket("MAIN BLVD @ ROSE AVE")}, streets)
        self.assertEqual([r["bearing"] for r in rows], [None])

    def test_a_street_that_leans_far_from_the_ticket(self):
        """Boston Road runs 64° and 244°: "NB" can only be the first, "SB" the second."""
        streets = sc.Streets([segment("BOSTON RD", [[-73.912, 40.6956], [-73.9, 40.7], [-73.888, 40.7044]])])
        self.assertAlmostEqual(streets.beside("BOSTON RD", (-73.9, 40.7), 0)[0], 64, delta=2)
        self.assertAlmostEqual(streets.beside("BOSTON RD", (-73.9, 40.7), 180)[0], 244, delta=2)
        self.assertIsNone(streets.beside("BOSTON RD", (-73.9, 40.71), 0), "another street's corner")
        across = sc.Streets([segment("BOSTON RD", [[-73.91, 40.7], [-73.89, 40.7]])])
        self.assertIsNone(across.beside("BOSTON RD", (-73.9, 40.7), 0), "as far from north either way")

    def test_only_active_sites(self):
        def row(first, second, n):
            return {"street_name": first, "intersecting_street": second, "violation_county": "BK", "n": str(n)}
        months = [("2026-07-01", [row("NB 1ST AVE @ E 43RD", "ST", 90), row("NB 1 AVE @ E 43 ST", None, 40)]),
                  ("2026-11-01", [row("NB 1ST AVE @ E 43RD", "ST", 5), row("SB 1ST AVE @ E 43RD", "ST", 3),
                                  row("NB OTHER ST @ 1ST AV", "E", 50)])]
        rows, dropped, missed, _ = sc.nyc_cameras({"speed": months}, self.streets())
        self.assertEqual([(r["name"], r["mph"], r["kind"]) for r in rows], [("NB 1st Ave @ E 43rd St", 25, "speed")])
        self.assertEqual(dict(dropped), {("speed", "under 20 tickets"): 1, ("speed", "no recent ticket"): 1,
                                         ("speed", "not placed"): 1})
        self.assertEqual(missed[0][0], 50)

    def test_a_name_the_tickets_cut_short_is_read_by_likeness(self):
        months = [("2026-11-01", [{"street_name": "NB 1 AVE @ E 43", "intersecting_street": None, "violation_county": "BK", "n": "40"},
                                  {"street_name": "NB 1 @ E 43 ST", "intersecting_street": None, "violation_county": None, "n": "40"},
                                  {"street_name": "NB 1 AVE @ NOWHERE", "intersecting_street": None, "violation_county": "BK", "n": "40"}])]
        rows, _, missed, read_loosely = sc.nyc_cameras({"speed": months}, self.streets())
        self.assertEqual([r["name"] for r in rows], ["NB 1st Ave @ E 43rd St"])
        self.assertEqual(sorted((r[2:] for r in read_loosely), reverse=True), [("NB 1 AVE @ E 43", "1 AVE x E 43 ST"), ("NB 1 @ E 43 ST", "1 AVE x E 43 ST")])
        self.assertEqual([m[2] for m in missed], ["NB 1 AVE @ NOWHERE"])

    def test_the_other_map_and_the_borough_next_door(self):
        city = sc.Streets([segment("1 AVE", [[-73.95, 40.7], [-73.9, 40.7]])])
        lines = {"type": "LineString", "coordinates": [[-73.9, 40.69], [-73.9, 40.7], [-73.9, 40.71]]}
        other = sc.Streets(sc.osm_streets([{"name": "Main Street", "shape": json.dumps(lines)},
                                           {"name": "1st Avenue", "shape": json.dumps({"type": "LineString", "coordinates": [[-73.95, 40.7], [-73.9, 40.7]]})}]), inside=True)
        self.assertIsNone(sc.read_loosely_in([city], "3", "1 AVE @ MAIN ST", False))
        # Main Street runs on through the corner there. Queens has no such corner of its own; Brooklyn next door has.
        for borough in ("3", "4", None):
            hit, _ = sc.read_loosely_in([city, other], borough, "NB MAIN ST @ 1 AVE", False)
            self.assertLess(sc.metres(hit[0], (-73.9, 40.7)), 5)

    def test_directions_between_the_four(self):
        self.assertEqual(sc.site("NEB MAIN ST @ 1 AVE")[0], 45)
        self.assertEqual(sc.site("WB MAIN ST @ 1 AVE")[0], 270)

    def test_two_places_that_fit_are_neither(self):
        corner = lambda x: [x, 40.7]
        streets = sc.Streets([segment("1 AVE", [[-73.95, 40.7], corner(-73.9)]), segment("MAIN ST", [corner(-73.9), [-73.9, 40.71]]),
                              segment("MAIN AVE", [[-73.95, 40.7], [-73.95, 40.71]])])
        self.assertIsNone(sc.loosely(streets, "3", None, "1 AVE", "MAIN", False))
        self.assertIsNotNone(sc.loosely(streets, "3", None, "1 AVE", "MAIN ST", False))

    def test_a_stretch_of_a_street(self):
        self.assertEqual(sc.block("NB 33 ST. 30 AV - 28AV"), (0, "33 ST", "30 AVE", "28 AVE"))
        self.assertIsNone(sc.block("NB 1 AVE @ E 43 ST"))

    def test_committed_sites(self):
        with open(os.path.join(RESOURCES, "NYCEnforcementCameras.json")) as f:
            rows = json.load(f)
        self.assertGreater(len(rows), 2_500)
        self.assertEqual(len({r["id"] for r in rows}), len(rows))
        for r in rows:
            self.assertTrue(40.49 <= r["lat"] <= 40.92 and -74.26 <= r["lon"] <= -73.70, r)
            self.assertIn(r["kind"], ("speed", "red_light"))
            # Places only: nothing about a ticket or a car.
            self.assertEqual(set(r), {"id", "kind", "lat", "lon", "bearing", "mph", "name"})
            # A site that says which traffic it watches never ships as an all-round warning.
            bound = sc.BOUND.get(r["name"].split()[0])
            if bound is not None:
                self.assertIsNotNone(r["bearing"], r)
                self.assertLessEqual(sc.turn(r["bearing"], bound), 75, r)


# An empty list, in the shape each source gives one.
FLAT = ("chicago", "edmonton", "calgary", "act", "korea")
NOTHING = lambda name: "" if not name.endswith(".json") else [] if name.startswith(FLAT) else {"features": []}


class OtherCities(unittest.TestCase):
    def rows(self, **files):
        return sc.city_cameras(lambda name: files.get(name.split(".")[0], NOTHING(name)))

    def test_a_camera_for_each_way_it_watches(self):
        rows = self.rows(chicago_red=[{"latitude": "41.9", "longitude": "-87.7", "intersection": "A  and B", "first_approach": "SB", "second_approach": "EB"}])
        self.assertEqual(sorted((r["bearing"], r["kind"], r["name"]) for r in rows), [(90, "red_light", "A and B"), (180, "red_light", "A and B")])

    def test_washington_limits_and_closed_ones(self):
        def camera(kind, status, limit, lat):
            return {"properties": {"ENFORCEMENT_TYPE": kind, "ACTIVE_STATUS": status, "SPEED_LIMIT": limit, "CAMERA_LATITUDE": lat, "CAMERA_LONGITUDE": -77.0,
                                   "LOCATION_DESCRIPTION": "600 blk K St NE W/B"}}
        rows = self.rows(dc={"features": [camera("Speed", "Active", 25, 38.9), camera("Speed", "Inactive", 25, 38.8), camera("Red Light", "Active", 25, 38.7),
                                          camera("Truck Restriction", "Active", 25, 38.6)]})
        self.assertEqual(sorted((r["kind"], r["mph"], r["bearing"], r["name"]) for r in rows),
                         [("red_light", None, 270, "600 blk K St NE"), ("speed", 25, 270, "600 blk K St NE")])

    def test_the_way_traffic_goes_is_not_the_address_quadrant(self):
        for text, bearing in {
            "Malcolm X Ave e/b @ MLK Jr Ave SE": 90, "Southern Ave ne/b @ Wheeler Rd SE": 45, "400 blk Southern Ave SE sw/b": 225,
            "2300 BLK MARION BARRY AVE SE NW/B": 315, "2500 BLK BENNING RD NE SE/B": 135, "3RD ST TUNNEL NW S/B BY 3RD ST": 180,
            "1300 blk Pennsylvania Ave SE w/b (WZ)": 270, "BRANCH AVE N/B @ ALABAMA AVE SE": 0,
            "HINDMARSH DRIVE EASTBOUND BETWEEN PALMER STREET AND DALRYMPLE STREET": 90, "TUGGERANONG PARKWAY NEAR COTTER ROAD OVERPASS, NORTHBOUND": 0,
            "A ST NORTHEAST BOUND": 45, "SEB": 135, "NWB": 315, "Southwestbound": 225, "W": 270, "se": 135, "North": 0,
            "600 blk K St NE": None, "N CAPITOL ST @ H ST NW": None, "MONARO HIGHWAY NEAR HINDMARSH DRIVE OVERPASS": None, "E B St": None,
            "NA": None, "": None, None: None, "K ST N/B AND S/B": None, "NORTHBOUND/SOUTHBOUND": None,
        }.items():
            self.assertEqual(sc.travel(text), bearing, text)

    def test_chicago_diagonals_and_no_second_approach(self):
        row = {"latitude": "41.7", "longitude": "-87.5", "address": "A"}
        ways = lambda *a: [r["bearing"] for r in self.rows(chicago_speed=[{**row, "first_approach": a[0], "second_approach": a[1]}])]
        self.assertEqual(sorted(ways("SEB", "NWB")), [135, 315])
        self.assertEqual(ways("SB", "NA"), [180])
        self.assertEqual(ways("NA", None), [None])

    def test_canberra_and_calgary_directions(self):
        act = {"camera_type": "FIXED ONLY SPEED CAMERA", "latitude": "-35.3193", "longitude": "149.06346",
               "location_description": "TUGGERANONG PARKWAY NEAR COTTER ROAD OVERPASS, NORTHBOUND"}
        self.assertEqual([(r["bearing"], r["name"]) for r in self.rows(act=[act])], [(0, "TUGGERANONG PARKWAY NEAR COTTER ROAD OVERPASS")])
        for text, name in (("37 Street SW and 46 Avenue SW Direction : Southbound", "37 Street SW and 46 Avenue SW"), ("52 ST & Peigan TR SE SB", "52 ST & Peigan TR SE SB")):
            rows = self.rows(calgary=[{"point": {"coordinates": [-114.1, 51.0]}, "description": text}])
            self.assertEqual([(r["bearing"], r["name"]) for r in rows], [(180, name)])

    def test_no_place_no_camera(self):
        self.assertEqual(self.rows(edmonton=[{"latitude": None, "longitude": None}, {"latitude": "0", "longitude": "0"}],
                                   act=[{"camera_type": "MOBILE SPEED CAMERA", "latitude": "-35.3", "longitude": "149.1"}]), [])

    def test_a_corner_watched_two_ways_and_a_block(self):
        def at(place):
            return {"geometry": {"coordinates": [-76.6, 39.3]}, "properties": {"Location": place}}
        rows = self.rows(baltimore_red={"features": [at("Pulaski Hwy EB and Monument St WB")]})
        self.assertEqual(sorted((r["bearing"], r["kind"]) for r in rows), [(90, "red_light"), (270, "red_light")])

    def test_quebec_only_its_fixed_ones(self):
        def radar(kind, text, ended=None):
            return {"geometry": {"coordinates": [-73.6, 45.5]}, "properties": {"typeAppareil": kind, "description": text, "dateFinService": ended}}
        rows = self.rows(quebec={"features": [radar("Radar photo fixe", "A-15 en direction sud, Montréal"), radar("Radar photo mobile", "A-20"),
                                              radar("Radar photo fixe", "A-40 en direction sud-est", "2020-01-01")]})
        self.assertEqual([(r["kind"], r["bearing"], r["name"]) for r in rows], [("speed", 180, "A-15")])
        rows = self.rows(quebec={"features": [radar("Appareil de surveillance au feu rouge", "Rue A en direction sud-est")]})
        self.assertEqual([r["bearing"] for r in rows], [135])
        rows = self.rows(quebec={"features": [radar("Radar photo fixe", "Boulevard B, en direction de la rue C")]})
        self.assertEqual([r["bearing"] for r in rows], [None])

    def test_hong_kongs_direction_is_the_one_in_brackets(self):
        place = "<Placemark><table><th>SITE_DESC_ENG</th> <td>{}</td></table><coordinates>114.2,22.3</coordinates></Placemark>"
        for text, bearing in (("SHA TIN WAI ROAD (WEST BOUND) JUNCTION WITH SHATIN ROAD SB SLIP ROAD", 270), ("A ROAD JUNCTION WITH B ROAD SB SLIP ROAD", None)):
            self.assertEqual([r["bearing"] for r in self.rows(hong_kong_red=place.format(text))], [bearing], text)

    def test_new_south_wales_lists_both_ends(self):
        rows = self.rows(nsw='1,Sydney,"Hume Highway, between Rookwood Road and Stacey Street (school zone)",x,-33.9,151.0,-33.91,151.01\n')
        self.assertEqual([(r["lat"], r["name"]) for r in rows], [(-33.9, "Hume Highway"), (-33.91, "Hume Highway")])

    def test_new_south_wales_rows_with_one_place(self):
        for rest in ("-33.9,151.0", "-33.9,151.0,", "-33.9,151.0,,", "-33.9,151.0,-33.91"):
            rows = self.rows(nsw=f'1,Sydney,"Hume Highway, at A Street (Northbound)",x,{rest}\n')
            self.assertEqual([(r["lat"], r["lon"], r["bearing"]) for r in rows], [(-33.9, 151.0, 0)], rest)

    def test_committed_cities(self):
        with open(os.path.join(RESOURCES, "CityEnforcementCameras.json"), encoding="utf-8") as f:
            rows = json.load(f)
        self.assertEqual(len({r["id"] for r in rows}), len(rows))
        boxes = {"chi": (41.6, -87.95, 42.05, -87.5), "dc": (38.79, -77.12, 39.0, -76.9), "yyz": (43.55, -79.65, 43.86, -79.1),
                 "yeg": (53.38, -113.75, 53.72, -113.25), "yyc": (50.84, -114.32, 51.22, -113.85), "act": (-35.6, 148.9, -35.1, 149.25),
                 "yow": (44.9, -76.4, 45.6, -75.2), "york": (43.75, -79.85, 44.4, -79.1), "qc": (45.0, -79.8, 49.5, -64.0), "bal": (39.19, -76.72, 39.38, -76.52),
                 "arl": (38.82, -77.18, 38.94, -77.03), "tac": (47.15, -122.6, 47.33, -122.3), "nsw": (-37.6, 140.9, -28.1, 153.7), "hk": (22.15, 113.8, 22.57, 114.45)}
        for r in rows:
            s, w, n, e = boxes[r["id"].split(":")[0]]
            self.assertTrue(s <= r["lat"] <= n and w <= r["lon"] <= e, r)
            self.assertIn(r["kind"], ("speed", "red_light", "red_light_speed", "average_speed"))
        self.assertEqual({r["id"].split(":")[0] for r in rows}, set(boxes))
        # A name that says which way it watches never ships as an all-round warning (Toronto's "404 Nb Off Ramp" is a street).
        self.assertEqual([r["name"] for r in rows if r["bearing"] is None and r["id"][:3] != "yyz" and sc.travel(r["name"]) is not None], [])
        self.assertEqual([r["name"] for r in rows if r["bearing"] is None and r["id"].startswith("dc:")], [])
        self.assertEqual(sum(r["bearing"] is not None for r in rows if r["id"].startswith("act:")), 6)
        # Speed cameras are illegal in Ontario and, at intersections, in Alberta.
        self.assertEqual({r["kind"] for r in rows if r["id"].split(":")[0] in ("yyz", "yow", "york", "yeg", "yyc")}, {"red_light"})


class NationalLists(unittest.TestCase):
    def cameras(self, korea=(), taiwan=""):
        return sc.country_cameras(lambda name: list(korea) if name == "korea.json" else taiwan)

    def test_which_way_taiwan_watches(self):
        for text, heading in (("北向南", 180), ("往南", 180), ("南向", 180), ("南下車道", 180), ("東北向西南", 225), ("由西向東", 90),
                              ("雙向", None), ("南北向", None), ("", None)):
            self.assertEqual(sc.taiwan_heading(text), heading, text)

    def test_taiwans_kinds(self):
        rows = self.cameras(taiwan="\ufeffAddress,Longitude,Latitude,direct,limit\nA,121.5,25.0,北向南,50\nB 闖紅燈,121.6,25.1,雙向,60\nC 區間,121.7,25.2,,70\nD,0,0,,70\n")
        self.assertEqual([(r[4], r[5], r[6]) for r in rows], [(0, sc.SPEED, 50), (None, sc.RED_LIGHT_AND_SPEED, 60), (None, sc.AVERAGE, 70)])

    def test_koreas_codes(self):
        def camera(code, lat, stretch="", limit="60"):
            return {"LATITUDE": lat, "LONGITUDE": "127.0", "REGLT_SE": code, "LMTT_VE": limit, "REGLT_SCTN_LC_SE": stretch}
        rows = self.cameras([camera("01", "37.1"), camera("02", "37.2", limit="0"), camera("1+2", "37.3"), camera("01", "37.4", "1"),
                             camera("03", "37.5"), camera("04", "37.6"), camera("01", "3.7"), camera("01", "37.1")])
        self.assertEqual([(r[5], r[6]) for r in rows], [(sc.SPEED, 60), (sc.RED_LIGHT, None), (sc.RED_LIGHT_AND_SPEED, 60), (sc.AVERAGE, 60)])

    def test_a_place_that_cant_be(self):
        town = [("County Town", None, (121.0 + i / 100, 24.0)) for i in range(5)]
        road = [(None, ("1", 10.0 * i), (120.0, 23.0 + i / 12)) for i in range(5)]
        self.assertEqual(sc.misplaced(town + road), set())
        self.assertEqual(sc.misplaced(town + [("County Town", None, (121.0, 25.0))] + road + [(None, ("1", 25.0), (121.5, 25.0))]), {5, 11})
        # Two alone say nothing about each other.
        self.assertEqual(sc.misplaced([("A B", None, (121.0, 24.0)), ("A B", None, (121.0, 25.0))]), set())

    def test_the_committed_file(self):
        with open(os.path.join(RESOURCES, "CountryEnforcementCameras.bin"), "rb") as f:
            data = f.read()
        magic, _, count = struct.unpack_from("<4sII", data)
        self.assertEqual((magic, len(data)), (b"KCM1", 12 + 20 * count))
        self.assertGreater(count, 30_000)
        for i in range(0, count, 97):
            id_, lat, lon = struct.unpack_from("<qii", data, 12 + 20 * i)
            self.assertTrue(id_ >> 62 & 1)            # never one of OpenStreetMap's
            self.assertTrue(any(s <= lat / 1e7 <= n and w <= lon / 1e7 <= e for s, w, n, e in (sc.KOREA, sc.TAIWAN)))


if __name__ == "__main__":
    unittest.main()
