#!/usr/bin/env python3
"""Turns public GTFS schedule feeds into rows for our `transit_stops` and `transit_lines` tables.

    python3 Scripts/import_gtfs.py build  OUT_DIR             # download + process every feed below
    python3 Scripts/import_gtfs.py upload OUT_DIR             # replace each agency's rows

`upload` needs SUPABASE_URL and SUPABASE_SERVICE_KEY in the environment (the service key, not
the app's anon key: the tables are read-only to the app). Re-run both every few months; a feed
that fails to download keeps the rows it already has.

A stop row carries the routes that call there, so the map can label it without a second lookup.
Lines are kept for rail only (trains, metro, streetcars, people movers): bus routes are drawn
nowhere in the app, and their shapes are most of a feed's size.
"""
import argparse, csv, io, json, os, urllib.request, zipfile, collections, math

# agency key, region, display name, feed URL. Add a line here to add an agency.
# storage.googleapis.com/…/mdb-latest links are the Mobility Database's daily mirror, used where
# the agency's own link is dead or refuses scripts.
FEEDS = [
    ("mbta", "MA", "MBTA", "https://cdn.mbta.com/MBTA_GTFS.zip"),
    ("cta", "IL", "Chicago Transit Authority", "https://www.transitchicago.com/downloads/sch_data/google_transit.zip"),
    ("sunrail", "FL", "SunRail", "https://corporate.sunrail.com/gtfs/google_transit.zip"),
    ("lynx", "FL", "LYNX", "http://gtfsrt.golynx.com/gtfsrt/google_transit.zip"),
    ("hart", "FL", "HART", "http://www.gohart.org/google/google_transit.zip"),
    ("psta", "FL", "PSTA", "https://storage.googleapis.com/storage/v1/b/mdb-latest/o/us-florida-pinellas-suncoast-transit-authority-psta-gtfs-326.zip?alt=media"),
    ("mdt", "FL", "Miami-Dade Transit", "http://www.miamidade.gov/transit/googletransit/current/google_transit.zip"),
    ("trirail", "FL", "Tri-Rail", "https://storage.googleapis.com/storage/v1/b/mdb-latest/o/us-florida-tri-rail-gtfs-333.zip?alt=media"),
    ("brightline", "FL", "Brightline", "http://feed.gobrightline.com/bl_gtfs.zip"),
    ("bct", "FL", "Broward County Transit", "https://www.arcgis.com/sharing/rest/content/items/acd9791dc1fd49a8aaeaab261dd61b89/data"),
    ("palmtran", "FL", "Palm Tran", "http://www.palmtran.org/feed/google_transit.zip"),
    ("jta", "FL", "JTA", "https://storage.googleapis.com/storage/v1/b/mdb-latest/o/us-florida-jacksonville-transportation-authority-jta-gtfs-346.zip?alt=media"),
    ("miamibeach", "FL", "Miami Beach Trolley", "https://data.trilliumtransit.com/gtfs/miamibeach-fl-us/miamibeach-fl-us.zip"),
    ("votran", "FL", "Votran", "https://ftis.org/PostFileDownload.aspx?id=425A0"),
    ("leetran", "FL", "LeeTran", "https://storage.googleapis.com/storage/v1/b/mdb-latest/o/us-florida-leetran-gtfs-324.zip?alt=media"),
    ("mcat", "FL", "Manatee County Area Transit", "https://realtimemcat.availtec.com/InfoPoint/GTFS-Zip.ashx"),
    ("starmetro", "FL", "StarMetro", "http://data.trilliumtransit.com/gtfs/starmetro-fl-us/starmetro-fl-us.zip"),
    ("rts", "FL", "Gainesville RTS", "http://go-rts.com/wp-content/uploads/2025/01/RTSGTFS_Spring2025.zip"),
    ("ecat", "FL", "ECAT", "http://data.trilliumtransit.com/gtfs/ecat-fl-us/ecat-fl-us.zip"),
    ("keywest", "FL", "Key West Transit", "http://data.trilliumtransit.com/gtfs/keywest-fl-us/keywest-fl-us.zip"),
    ("spacecoast", "FL", "Space Coast Area Transit", "http://data.trilliumtransit.com/gtfs/spacecoast-fl-us/spacecoast-fl-us.zip"),
    ("pasco", "FL", "GoPasco", "https://storage.googleapis.com/storage/v1/b/mdb-latest/o/us-florida-pasco-county-public-transportation-gtfs-340.zip?alt=media"),
    ("suntran", "FL", "SunTran", "http://data.trilliumtransit.com/gtfs/suntran-fl-us/suntran-fl-us.zip"),
    ("sunshine", "FL", "Sunshine Bus", "http://data.trilliumtransit.com/gtfs/sunshinebuscompany-fl-us/sunshinebuscompany-fl-us.zip"),
    ("lakexpress", "FL", "LakeXpress", "https://www.ridelakexpress.com/gtfs/gtfs.zip"),
    ("cat", "FL", "Collier Area Transit", "https://cat.cadavl.com:4431/CAT/GTFS/GTFS_CAT.zip"),
]

# GTFS route_type -> our mode. Extended types (100s rail, 400s metro, 700s bus, 900s tram) fold in.
def mode(route_type):
    t = int(route_type or 3)
    if t in (0, 5, 12) or 900 <= t < 1000: return "tram"
    if t == 1 or 400 <= t < 500: return "metro"
    if t == 2 or 100 <= t < 200: return "rail"
    if t == 4 or t == 1000 or 1200 <= t < 1300: return "ferry"
    return "bus"

RAIL = {"rail": 0, "metro": 1, "tram": 2, "ferry": 3, "bus": 4}

def table(z, name):
    try:
        raw = z.read(next(n for n in z.namelist() if n.split("/")[-1] == name))
    except StopIteration:
        return []
    return csv.DictReader(io.StringIO(raw.decode("utf-8-sig", "replace")), skipinitialspace=True)

def simplify(points, tolerance=0.00015):
    """Douglas-Peucker in degrees (about 15 m): these draw at city zoom."""
    if len(points) < 3: return points
    keep = [False] * len(points); keep[0] = keep[-1] = True
    stack = [(0, len(points) - 1)]
    while stack:
        a, b = stack.pop()
        (x1, y1), (x2, y2) = points[a], points[b]
        dx, dy = x2 - x1, y2 - y1
        length = math.hypot(dx, dy) or 1e-12
        worst, index = 0, None
        for i in range(a + 1, b):
            d = abs(dy * (points[i][0] - x1) - dx * (points[i][1] - y1)) / length
            if d > worst: worst, index = d, i
        if index is not None and worst > tolerance:
            keep[index] = True; stack += [(a, index), (index, b)]
    return [p for p, k in zip(points, keep) if k]

def process(key, region, agency, data):
    z = zipfile.ZipFile(io.BytesIO(data))
    routes = {r["route_id"].strip(): r for r in table(z, "routes.txt")}
    def label(r):
        return (r.get("route_short_name") or "").strip() or (r.get("route_long_name") or "").strip() or r["route_id"].strip()
    trip_route, trip_shape = {}, {}
    for t in table(z, "trips.txt"):
        trip_route[t["trip_id"].strip()] = t["route_id"].strip()
        if (t.get("shape_id") or "").strip(): trip_shape[t["trip_id"].strip()] = t["shape_id"].strip()
    stop_routes = collections.defaultdict(set)
    shape_trips = collections.Counter()
    for trip, shape in trip_shape.items(): shape_trips[(trip_route[trip], shape)] += 1
    for st in table(z, "stop_times.txt"):
        route = trip_route.get(st["trip_id"].strip())
        if route: stop_routes[st["stop_id"].strip()].add(route)

    stops = []
    for s in table(z, "stops.txt"):
        sid = s["stop_id"].strip()
        served = [routes[r] for r in stop_routes.get(sid, ()) if r in routes]
        if not served: continue                      # station parents, entrances, retired stops
        try: lat, lon = float(s["stop_lat"]), float(s["stop_lon"])
        except (KeyError, ValueError): continue
        if not (-90 <= lat <= 90 and -180 <= lon <= 180) or (lat == 0 and lon == 0): continue
        best = min((mode(r.get("route_type")) for r in served), key=RAIL.get)
        names = sorted({label(r) for r in served}, key=lambda n: (len(n), n))
        stops.append({"agency": key, "region": region, "agency_name": agency, "stop_id": sid,
                      "name": " ".join((s.get("stop_name") or "").split()).title() if (s.get("stop_name") or "").isupper() else " ".join((s.get("stop_name") or "").split()),
                      "latitude": round(lat, 6), "longitude": round(lon, 6), "mode": best, "routes": names[:12]})

    shapes = collections.defaultdict(list)
    wanted = {shape for (route, shape) in shape_trips if route in routes and mode(routes[route].get("route_type")) != "bus"}
    if wanted:
        for p in table(z, "shapes.txt"):
            sid = p["shape_id"].strip()
            if sid in wanted:
                shapes[sid].append((int(float(p["shape_pt_sequence"])), float(p["shape_pt_lon"]), float(p["shape_pt_lat"])))
    lines = []
    by_route = collections.defaultdict(list)
    for (route, shape), n in shape_trips.items():
        if shape in shapes: by_route[route].append((n, shape))
    for route, options in by_route.items():
        r = routes[route]
        # The busiest shape is the line as riders know it; branches and short turns add the rest.
        for index, (_, shape) in enumerate(sorted(options, reverse=True)[:3]):
            pts = simplify([(round(lon, 5), round(lat, 5)) for _, lon, lat in sorted(shapes[shape])])
            if len(pts) < 2: continue
            lons, lats = [p[0] for p in pts], [p[1] for p in pts]
            color = (r.get("route_color") or "").strip().lstrip("#").upper()
            lines.append({"agency": key, "region": region, "agency_name": agency, "line_id": f"{route}:{index}",
                          "name": label(r), "long_name": (r.get("route_long_name") or "").strip() or None,
                          "color": color if len(color) == 6 else None, "mode": mode(r.get("route_type")),
                          "path": [list(p) for p in pts],
                          "south": min(lats), "west": min(lons), "north": max(lats), "east": max(lons)})
    return stops, lines

def build(out, agencies=()):
    os.makedirs(out, exist_ok=True)
    failed = False
    for key, region, agency, url in FEEDS:
        if agencies and key not in agencies:
            continue
        try:
            request = urllib.request.Request(url, headers={"User-Agent": "gtfs-import/1.0"})
            data = urllib.request.urlopen(request, timeout=120).read()
            stops, lines = process(key, region, agency, data)
        except Exception as error:
            print(f"{key:12} FAILED: {error}")
            failed = True
            continue
        if not stops:
            print(f"{key:12} no served stops; skipped")
            failed = True
            continue
        json.dump({"stops": stops, "lines": lines}, open(os.path.join(out, key + ".json"), "w"), separators=(",", ":"))
        print(f"{key:12} {len(stops):6} stops {len(lines):3} lines  {collections.Counter(s['mode'] for s in stops).most_common()}")

    return failed

def call(method, path, body=None, prefer=None):
    base, service = os.environ["SUPABASE_URL"].rstrip("/"), os.environ["SUPABASE_SERVICE_KEY"]
    headers = {"apikey": service, "Authorization": "Bearer " + service, "Content-Type": "application/json"}
    if prefer: headers["Prefer"] = prefer
    request = urllib.request.Request(base + "/rest/v1/" + path, method=method, headers=headers,
                                     data=json.dumps(body).encode() if body is not None else None)
    return urllib.request.urlopen(request, timeout=120).read()

def upload(out):
    for name in sorted(os.listdir(out)):
        if not name.endswith(".json"): continue
        key = name[:-5]
        data = json.load(open(os.path.join(out, name)))
        for tbl, rows in (("transit_stops", data["stops"]), ("transit_lines", data["lines"])):
            call("DELETE", f"{tbl}?agency=eq.{key}")
            for i in range(0, len(rows), 500):
                call("POST", tbl, rows[i:i + 500], prefer="return=minimal")
        print(f"{key:12} uploaded {len(data['stops'])} stops, {len(data['lines'])} lines")

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    build_command = commands.add_parser("build")
    build_command.add_argument("out")
    build_command.add_argument("--agency", action="append", choices=[feed[0] for feed in FEEDS], default=[])
    commands.add_parser("upload").add_argument("out")
    args = parser.parse_args()
    if args.command == "build":
        raise SystemExit(int(build(args.out, args.agency)))
    upload(args.out)
