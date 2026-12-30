from itertools import zip_longest
from pathlib import Path
import sqlite3
import unittest

from conflate_places import APP, FULL, City, eligible, key, match, merge

ROOT = dict(dataset="Foursquare", record_id="abc", version="2026-04-14",
            license="Apache-2.0", property="")


def bundled(name):
    path = Path(__file__).resolve().parents[1] / name
    return sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)


def fixture():
    return ["overture/test", 40.71, -74., "Manhattan", "Café Uno", "cafe", None,
            "+12125550123", "https://example.org", None, None]


class ConflationTests(unittest.TestCase):
    def test_filter(self):
        self.assertTrue(eligible("Cafe Uno", "cafe", [ROOT]))
        for name in ("Private Cafe", "Cafe Closed", "!!!"):
            self.assertFalse(eligible(name, "cafe", [ROOT]))
        for source in (dict(ROOT, license=None), dict(ROOT, property="/properties/phones")):
            self.assertFalse(eligible("Cafe Uno", "cafe", [ROOT, source]))
        self.assertFalse(eligible("Cafe Uno", "home_service", [ROOT]))

    def test_ambiguity_and_conflicts(self):
        self.assertEqual(key("The CAFÉ-Uno"), key("Cafe Uno"))
        row = fixture()
        self.assertEqual(match(row, [fixture(), fixture()])[0], "skipped")
        other = fixture()
        other[7] = "+12125550999"
        self.assertEqual(match(row, [other])[0], "skipped")
        other[1] += .01
        self.assertEqual(match(row, [other])[0], "added")

    def test_preserves_osm_and_tracks_only_fills(self):
        db = sqlite3.connect(":memory:")
        db.executescript("""PRAGMA user_version=20261212;
            CREATE VIRTUAL TABLE places USING fts5(source,lat,lon,borough,name,category,
                hours,phone,website,chair,iata);""")
        osm = fixture()
        osm[0], osm[6], osm[7], osm[8] = "node/1", "24/7", None, "https://original.org"
        db.execute("INSERT INTO places VALUES(?,?,?,?,?,?,?,?,?,?,?)", osm)
        item = (fixture(), [ROOT], "coffee_shop")
        counts = merge(db, City({}, "snapshot", ()), [item, item])
        self.assertEqual(db.execute("PRAGMA user_version").fetchone(), (20261212,))
        with self.assertRaises(ValueError):
            merge(db, None, [])
        self.assertEqual(counts["Foursquare"]["filled"], 1)
        self.assertEqual(db.execute("SELECT source,hours,phone,website FROM places").fetchall(),
                         [("node/1", "24/7", "+12125550123", "https://original.org")])
        self.assertEqual(db.execute("SELECT gers,record_id,fields FROM contributions").fetchall(),
                         [("test", "abc", "phone")])

    def test_bundled_index(self):
        with bundled(FULL) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone(), ("ok",))
            total, unique, originals = db.execute("""
                SELECT count(*),count(distinct source),sum(source NOT LIKE 'overture/%')
                FROM places""").fetchone()
            self.assertEqual(total, unique)
            self.assertEqual(originals, 43119)
            self.assertGreater(total, originals)
            self.assertEqual(db.execute("""
                SELECT count(*) FROM places p LEFT JOIN contributions c
                ON p.source=c.place_id AND c.fields LIKE 'name,%'
                WHERE p.source LIKE 'overture/%' AND c.gers IS NULL""").fetchone(), (0,))
            self.assertGreater(db.execute("""
                SELECT count(*) FROM contributions WHERE dataset='Foursquare'
                AND license='Apache-2.0' AND version IS NOT NULL AND record_id IS NOT NULL
                AND fields LIKE 'name,%'""").fetchone()[0], 0)

    def test_app_copy_holds_the_same_places_without_sources(self):
        with bundled(FULL) as full, bundled(APP) as app:
            self.assertEqual(app.execute("PRAGMA integrity_check").fetchone(), ("ok",))
            for query in ("PRAGMA user_version", "SELECT * FROM snapshots"):
                self.assertEqual(app.execute(query).fetchall(), full.execute(query).fetchall())
            self.assertIsNone(app.execute(
                "SELECT 1 FROM sqlite_master WHERE name IN ('contributions','by_place')").fetchone())
            rows = "SELECT rowid,* FROM places ORDER BY rowid"
            for ours, theirs in zip_longest(app.execute(rows), full.execute(rows)):
                self.assertEqual(ours, theirs)
            for words in ('"pizza"*', '"jfk"*', '"star"* "coff"*', '"queens"* "place"*'):
                found = "SELECT rowid FROM places WHERE places MATCH ? ORDER BY rowid"
                matches = app.execute(found, [words]).fetchall()
                self.assertTrue(matches)
                self.assertEqual(matches, full.execute(found, [words]).fetchall())
