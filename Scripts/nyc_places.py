"""Build the ODbL NYC place index from the pinned BBBike extract."""
import hashlib
from pathlib import Path
from tempfile import TemporaryDirectory
import re
import sqlite3
import sys
from urllib.parse import urlsplit

SHA = "d128278787dc1de8f9abfad52d2768b3051c610d1239236b9059a5c18e7ae7f1"
# BBBike's listed update date for that snapshot, stored as PRAGMA user_version (YYYYMMDD) so the
# app's attribution line reads the data's own date.
SNAPSHOT = 20261212
BOROUGHS = {8398124: "Manhattan", 9691750: "Brooklyn", 9691819: "Queens",
            9691916: "The Bronx", 9691948: "Staten Island"}
TYPES = {
    "shop": set("supermarket convenience clothes shoes department_store mall bakery hairdresser beauty electronics books florist jewelry sports furniture hardware optician bicycle mobile_phone gift variety_store deli butcher beverages alcohol cosmetics pet toys laundry dry_cleaning greengrocer seafood chocolate coffee pastry stationery chemist discount fashion computer music outdoor luggage newsagent".split()),
    "amenity": set("restaurant cafe bar pub fast_food food_court ice_cream pharmacy hospital library cinema theatre bank marketplace post_office arts_centre ferry_terminal bus_station community_centre".split()),
    "tourism": {"museum", "hotel", "gallery", "attraction", "zoo", "aquarium", "hostel"},
    "leisure": {"park", "fitness_centre", "sports_centre", "stadium", "bowling_alley"},
    "aeroway": {"terminal", "aerodrome"},
}


def website(value):
    if not value or len(value) > 300 or re.search(r'[^!-~]|[\\<>"{}|^`]|%(?![a-fA-F0-9]{2})', value):
        return
    try:
        url = urlsplit(value)
        if url.scheme in ("http", "https") and re.fullmatch(
                r"(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,24}", url.netloc):
            return value
    except ValueError:
        pass


def phone(value):
    if value and re.fullmatch(r"\+?[0-9 ().-]{10,24}", value):
        digits = re.sub("[^0-9]", "", value)
        if re.fullmatch("1?[2-9][0-9]{2}[2-9][0-9]{6}", digits):
            return "+1" + digits[-10:]


def fields(tags):
    name = tags.get("name", "").strip()
    category = next((tags[k] for k in TYPES if tags.get(k) in TYPES[k]), None)
    if not category or not name or len(name) > 120 or tags.get("access") in ("private", "no"):
        return
    if any(tags.get(k) == "yes" for k in ("disused", "abandoned", "demolished", "construction")):
        return
    hours = tags.get("opening_hours", "")
    chair = tags.get("wheelchair")
    return (name, category.replace("_", " "), hours if hours.isprintable() and 0 < len(hours) <= 240 else None,
            phone(tags.get("contact:phone")) or phone(tags.get("phone")),
            website(tags.get("contact:website")) or website(tags.get("website")),
            chair if chair in ("yes", "no", "limited", "designated") else None)


def boundaries(path):
    import osmium
    import shapely
    factory = osmium.geom.WKBFactory()
    areas = {}
    malls = {r.id: dict(r.tags) for r in osmium.FileProcessor(path, osmium.osm.RELATION)
             if r.tags.get("shop") == "mall" and fields(r.tags)}
    centers = []
    for area in osmium.FileProcessor(path).with_areas(osmium.filter.IdFilter(list(BOROUGHS) + list(malls))).with_filter(osmium.filter.EntityFilter(osmium.osm.AREA)):
        if not area.from_way() and area.orig_id() in malls:
            point = shapely.from_wkb(factory.create_multipolygon(area)).representative_point()
            centers.append((area.orig_id(), point.x, point.y, fields(malls[area.orig_id()])))
        if not area.from_way() and area.orig_id() in BOROUGHS:
            polygon = shapely.from_wkb(factory.create_multipolygon(area))
            shapely.prepare(polygon)
            areas[BOROUGHS[area.orig_id()]] = polygon
    assert len(areas) == 5, areas.keys()
    return areas, sorted(centers)


def records(path):
    import osmium
    import shapely
    areas, centers = boundaries(path)
    for source, x, y, data in centers:
        for borough, polygon in areas.items():
            if shapely.contains_xy(polygon, x, y):
                yield (f"relation/{source}", round(y, 6), round(x, 6), borough, *data, None)
                break
    for obj in osmium.FileProcessor(path).with_locations().with_filter(osmium.filter.KeyFilter(*TYPES)).with_filter(osmium.filter.KeyFilter("name")):
        if obj.is_relation():
            continue
        data = fields(obj.tags)
        if not data:
            continue
        if obj.is_node():
            x, y = obj.location.lon, obj.location.lat
        elif obj.is_closed() and len(obj.nodes) >= 4 and all(n.location.valid() for n in obj.nodes):
            point = shapely.Polygon([(n.lon, n.lat) for n in obj.nodes]).representative_point()
            x, y = point.x, point.y
        else:
            continue
        if not (-74.26 < x < -73.69 and 40.49 < y < 40.92):
            continue
        for borough, polygon in areas.items():
            if shapely.contains_xy(polygon, x, y):
                yield (f"{'node' if obj.is_node() else 'way'}/{obj.id}", round(y, 6), round(x, 6), borough, *data, obj.tags.get("iata"))
                break


def build(path, output):
    digest = hashlib.sha256()
    with open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1048576), b""):
            digest.update(chunk)
    if digest.hexdigest() != SHA:
        raise ValueError("Unexpected BBBike snapshot")
    with sqlite3.connect(":memory:") as db:
        db.execute("CREATE VIRTUAL TABLE places USING fts5(source UNINDEXED, lat UNINDEXED, lon UNINDEXED, borough, name, category, hours UNINDEXED, phone UNINDEXED, website UNINDEXED, chair UNINDEXED, iata)")
        db.executemany("INSERT INTO places VALUES(?,?,?,?,?,?,?,?,?,?,?)", records(path))
        db.execute("INSERT INTO places(places) VALUES('optimize')")
        db.execute(f"PRAGMA user_version={SNAPSHOT}")
        db.commit()
        # A fresh file keeps SQLite header counters reproducible across rebuilds.
        with TemporaryDirectory(dir=Path(output).parent) as directory:
            fresh = Path(directory) / "places.sqlite"
            target = sqlite3.connect(fresh)
            try:
                db.backup(target)
            finally:
                target.close()
            fresh.replace(output)


if __name__ == "__main__":
    build(sys.argv[1], "data/NYCPlaces-full.sqlite")
