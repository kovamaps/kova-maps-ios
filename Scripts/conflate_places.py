"""Merge a city OSM index with one pinned Overture Places snapshot."""
from collections import Counter, defaultdict
from dataclasses import dataclass
from pathlib import Path
import hashlib
import json
import math
import re
import sqlite3
import sys
import unicodedata

from nyc_places import boundaries, phone, website, SHA, SNAPSHOT

# The full index with every place's sources stays in the repo; the app gets a copy without them.
FULL = "data/NYCPlaces-full.sqlite"
APP = "Waypoint/NYCPlaces.sqlite"
RELEASE = "2026-11-18.0"
REMOTE = f"s3://overturemaps-us-west-2/release/{RELEASE}/theme=places/type=place/*"
LICENSES = {"CDLA-Permissive-2.0", "CC0-1.0", "Apache-2.0"}


@dataclass
class City:
    areas: dict
    osm_snapshot: str
    bounds: tuple  # west, south, east, north


def key(name):
    name = re.sub(r"^the\s+", "", name.strip(), flags=re.I)
    return "".join(c for c in unicodedata.normalize("NFKD", name.casefold()) if c.isalnum())


def distance(a, b):
    return 111320 * math.hypot(a[1]-b[1], (a[2]-b[2])*math.cos(math.radians(a[1])))


def match(row, candidates):
    """Ignore ambiguous duplicates. Never merge on a shared chain URL or phone alone."""
    near = [(distance(row, other), other) for other in candidates]
    near = [(d, other) for d, other in near if d <= 80]
    if not near:
        return "added", row
    if len(near) == 1:
        d, other = near[0]
        same_phone = row[7] and row[7] == other[7]
        conflict = row[7] and other[7] and not same_phone
        if not conflict and (same_phone or d <= 30 and row[5] == other[5]):
            return "matched", other
    return "skipped", None


def extract(city, parquet):
    import duckdb
    import shapely
    west, south, east, north = city.bounds
    with duckdb.connect() as conn:
        conn.execute("SET threads=6")
        conn.execute("SET memory_limit='1GB'")
        if parquet == REMOTE:
            conn.execute("INSTALL httpfs; LOAD httpfs; SET s3_region='us-west-2'")
        cursor = conn.execute("""
            SELECT id, bbox.ymin, bbox.xmin, names.primary, basic_category,
                   phones, websites, sources
            FROM read_parquet(?) WHERE bbox.xmin BETWEEN ? AND ?
              AND bbox.ymin BETWEEN ? AND ? AND operating_status='open'
              AND confidence >= 0.8 ORDER BY confidence DESC, id
        """, [parquet, west, east, south, north])
        for area in city.areas.values():
            shapely.prepare(area)
        while batch := cursor.fetchmany(2048):
            for gers, lat, lon, name, category, phones, sites, sources in batch:
                if not eligible(name, category, sources):
                    continue
                borough = next((k for k, area in city.areas.items()
                                if shapely.contains_xy(area, lon, lat)), None)
                if borough:
                    yield (["overture/"+gers, round(lat, 6), round(lon, 6), borough,
                            name.strip(), CATEGORIES[category], None,
                            next(filter(None, map(phone, phones or [])), None),
                            next(filter(None, map(website, sites or [])), None), None, None], sources, category)


CATEGORIES = {c: c.replace("_", " ") for c in """
restaurant cafe bar hotel bakery convenience_store department_store museum library
hospital park zoo aquarium stadium supermarket shopping_mall dessert_shop music_venue
casual_eatery food_and_beverage_store shoe_store jewelry_store electronics_store
flowers_and_gifts_store books_music_and_video_store sporting_goods_store toy_store
hardware_home_and_garden_store grocery_store movie_theater performing_arts_venue
coffee_shop fashion_and_apparel_store fast_food_restaurant theatre_venue gym
pharmacy_and_drug_store bank_or_credit_union fitness_studio art_gallery ice_cream_shop
""".split()}
CATEGORIES.update(coffee_shop="cafe", fashion_and_apparel_store="clothes",
                  fast_food_restaurant="fast food", theatre_venue="theatre",
                  gym="fitness centre", pharmacy_and_drug_store="pharmacy",
                  movie_theater="cinema", shopping_mall="mall", shoe_store="shoes",
                  jewelry_store="jewelry", electronics_store="electronics")


def eligible(name, category, sources):
    if (not name or not name.isprintable() or not 2 <= len(key(name)) <= 120
            or len(name) > 120 or category not in CATEGORIES or not sources
            or re.search(r"\b(private|closed|members only|residence)\b", name, re.I)):
        return False
    roots = [s for s in sources if s["property"] == ""]
    return (len(roots) == 1 and roots[0]["record_id"]
            and all(s["license"] in LICENSES and s["property"] in
                    ("", "/properties/confidence", "/properties/operating_status") for s in sources))


def merge(db, city, incoming):
    if (db.execute("PRAGMA user_version").fetchone() != (SNAPSHOT,) or
            db.execute("SELECT 1 FROM sqlite_master WHERE name='contributions'").fetchone()):
        raise ValueError("Expected a fresh OSM-only index")
    rows = [list(r) for r in db.execute("SELECT * FROM places ORDER BY rowid")]
    index = defaultdict(list)
    for row in rows:
        index[key(row[4])].append(row)
    db.executescript("""
        BEGIN;
        CREATE TABLE snapshots(osm_sha256 TEXT, overture_release TEXT);
        CREATE TABLE contributions(place_id TEXT, gers TEXT PRIMARY KEY, dataset TEXT,
            record_id TEXT, version TEXT, license TEXT, category TEXT, fields TEXT,
            UNIQUE(dataset,record_id)) WITHOUT ROWID;
        CREATE INDEX by_place ON contributions(place_id);
    """)
    db.execute("INSERT INTO snapshots VALUES(?,?)", (city.osm_snapshot, RELEASE))
    counts = defaultdict(Counter)
    seen = set()
    for row, sources, raw_category in incoming:
        root = next(s for s in sources if s["property"] == "")
        dataset, rid = root["dataset"], root["record_id"]
        if (dataset, rid) in seen:
            continue
        seen.add((dataset, rid))
        stats = counts[dataset]
        candidates = index[key(row[4])]
        action, target = match(row, candidates)
        stats[action] += 1
        if target is None:
            continue
        fields = []
        if action == "added":
            rows.append(row)
            candidates.append(row)
            fields.extend(["name", "lat", "lon", "category"])
        for i, field in [(7, "phone"), (8, "website")]:
            if row[i] and (action == "added" or not target[i]):
                target[i] = row[i]
                fields.append(field)
                stats[action + "_" + field] += 1
        if action == "matched" and fields:
            stats["filled"] += 1
        db.execute("INSERT INTO contributions VALUES(?,?,?,?,?,?,?,?)",
                   (target[0], row[0][9:], dataset, rid, root.get("version"), root["license"],
                    raw_category, ",".join(fields)))
    db.execute("DELETE FROM places")
    db.executemany("INSERT INTO places VALUES(?,?,?,?,?,?,?,?,?,?,?)", rows)
    db.execute("INSERT INTO places(places) VALUES('optimize')")
    return counts


def write_app_copy(full, app):
    """Copy the index without the `contributions` table, which the app never reads."""
    app = Path(app)
    fresh = app.with_name(app.name + ".tmp")
    fresh.unlink(missing_ok=True)
    source, db = sqlite3.connect(Path(full).resolve().as_uri() + "?mode=ro", uri=True), sqlite3.connect(fresh)
    try:
        source.backup(db)
        db.execute("DROP TABLE contributions")
        db.commit()
        db.execute("VACUUM")
    finally:
        db.close()
        source.close()
    fresh.replace(app)


if __name__ == "__main__":
    if sys.argv[1:] == ["--app-copy"]:
        write_app_copy(FULL, APP)
        sys.exit()
    if hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest() != SHA:
        raise ValueError("Unexpected NYC extract")
    city = City(boundaries(sys.argv[1])[0], SHA, (-74.26, 40.49, -73.69, 40.92))
    with sqlite3.connect(FULL) as db:
        counts = merge(db, city, extract(city, sys.argv[2] if len(sys.argv) > 2 else REMOTE))
        db.commit()
        db.execute("VACUUM")
        print(json.dumps(counts, indent=2, sort_keys=True))
    write_app_copy(FULL, APP)
