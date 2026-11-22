#!/usr/bin/env python3
"""Pre-fetches OpenStreetMap indoor data for major NYC-area venues into the app bundle.

Writes one file per map cell, named and bounded exactly as IndoorMapService requests them, so
these venues load instantly and offline. Re-run to refresh: python3 scripts/fetch_indoor_venues.py
Add --osm-api to skip the Overpass servers and read OpenStreetMap's own API (used when they are down).
"""
import json, math, pathlib, sys, time, urllib.parse, urllib.request

CELL, MARGIN = 0.006, 0.002
OUT = pathlib.Path(__file__).resolve().parent.parent / "Waypoint/Resources/IndoorVenues"
ENDPOINTS = [
    "https://overpass-api.de/api/interpreter",
    "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
    "https://overpass.private.coffee/api/interpreter",
]
VENUES = {
    "JFK Terminal 1": (40.6434, -73.7896), "JFK Terminal 4": (40.6440, -73.7826),
    "JFK Terminal 5": (40.6455, -73.7766), "JFK Terminal 8": (40.6467, -73.7898),
    "LGA Terminal B": (40.7737, -73.8870), "LGA Terminal C": (40.7701, -73.8645),
    "EWR Terminal A": (40.6873, -74.1828), "EWR Terminal B": (40.6905, -74.1772), "EWR Terminal C": (40.6950, -74.1770),
    "Grand Central": (40.7527, -73.9772), "Oculus": (40.7114, -74.0112), "Brookfield Place": (40.7126, -74.0152),
    "Fulton Center": (40.7102, -74.0091), "Penn Station": (40.7506, -73.9935), "Moynihan Train Hall": (40.7517, -73.9963),
    "Port Authority": (40.7570, -73.9903), "Hudson Yards": (40.7537, -74.0011),
    # Piers and concourses that spill into neighbouring cells — gates live out here.
    "JFK T4 A gates": (40.6418, -73.7790), "JFK T4 B gates": (40.6395, -73.7860),
    "JFK T5 gates": (40.6470, -73.7740), "LGA B east pier": (40.7745, -73.8745),
    # Malls and stations with real floor plans in OSM. Kings Plaza, Queens Center, American Dream,
    # Garden State Plaza, Palisades, Cross County, Westchester Airport and the ferry terminals were
    # tried and have no indoor data worth shipping yet.
    "Staten Island Mall": (40.5810, -74.1660), "Roosevelt Field": (40.7395, -73.6130),
    "Newport Centre": (40.7270, -74.0355), "Jamaica Station": (40.6999, -73.8080),
    "Atlantic Terminal": (40.6843, -73.9772), "Macy's Herald Square": (40.7508, -73.9895),
    "LGA B west pier": (40.7760, -73.8800), "LGA C piers": (40.7700, -73.8600),
}

# Whole terminal complexes, covered cell by cell: Orlando's four airsides, main terminal and
# Terminal C spread over too many cells to name one point each.
AREAS = {
    "MCO": (28.410, -81.326, 28.442, -81.294),
    # Florida airports Mapbox has no floor plans for; OpenStreetMap maps their gates, shops and
    # rooms. Boxes are the terminals, not the airfield.
    "FLL": (26.064, -80.153, 26.080, -80.135), "JAX": (30.487, -81.693, 30.499, -81.680),
    "PBI": (26.684, -80.096, 26.693, -80.085), "RSW": (26.520, -81.764, 26.535, -81.747),
    "SFB": (28.771, -81.249, 28.781, -81.239), "SRQ": (27.383, -82.559, 27.392, -82.548),
    "PIE": (27.899, -82.699, 27.911, -82.686), "DAB": (29.180, -81.063, 29.189, -81.053),
    # Florida malls where OpenStreetMap has stores tagged with their floor. No plan is drawn for
    # a mall (it has no terminal or station outline), but these give the directory its floors.
    "Dolphin Mall": (25.7845, -80.3850, 25.7912, -80.3765), "Dadeland Mall": (25.6878, -80.3160, 25.6936, -80.3092),
    "Brickell City Centre": (25.7660, -80.1953, 25.7689, -80.1920), "International Plaza": (27.9622, -82.5238, 27.9672, -82.5177),
    "Altamonte Mall": (28.6626, -81.3823, 28.6700, -81.3737), "Aventura Mall": (25.9527, -80.1478, 25.9615, -80.1378),
}

def cell(lat, lon):
    return math.floor(lat / CELL), math.floor(lon / CELL)

for name, (south, west, north, east) in AREAS.items():
    lat = south
    while lat < north:
        lon = west
        while lon < east:
            VENUES[f"{name} {lat:.3f},{lon:.3f}"] = (lat, lon)
            lon += CELL
        lat += CELL

def query(row, col):
    s, w = row * CELL - MARGIN, col * CELL - MARGIN
    box = f"{s},{w},{s + CELL + 2 * MARGIN},{w + CELL + 2 * MARGIN}"
    return (f"[out:json][timeout:25];(way[indoor]({box});way[level][shop]({box});way[level][amenity]({box});"
            f"way[highway=steps][level]({box});way[aeroway=gate]({box});"
            f"node[shop][level]({box});node[amenity][level]({box});node[aeroway=gate]({box});"
            f"way[aeroway=terminal]({box});way[building=train_station]({box});way[building=transportation]({box});"
            f"rel[aeroway=terminal]({box});rel[building=train_station]({box});rel[building=transportation]({box}););out body geom;")

def wanted(kind, tags):
    """The same picks as `query` above, for data that came from OpenStreetMap's own API."""
    level = "level" in tags
    if kind == "node":
        return tags.get("aeroway") == "gate" or (level and ("shop" in tags or "amenity" in tags))
    place = tags.get("aeroway") == "terminal" or tags.get("building") in ("train_station", "transportation")
    if kind == "relation":
        return place
    return (place or "indoor" in tags or tags.get("aeroway") == "gate"
            or (level and ("shop" in tags or "amenity" in tags or tags.get("highway") == "steps")))

def fetch_osm_api(row, col):
    """The cell straight from api.openstreetmap.org, reshaped into what Overpass would have sent.

    The Overpass servers are run by volunteers and can all be down at once (they were for two
    days in November 2026). OpenStreetMap's own API always answers for a box this small.
    """
    import xml.etree.ElementTree as ET
    s, w = row * CELL - MARGIN, col * CELL - MARGIN
    url = f"https://api.openstreetmap.org/api/0.6/map?bbox={w:.6f},{s:.6f},{w + CELL + 2 * MARGIN:.6f},{s + CELL + 2 * MARGIN:.6f}"
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Waypoint-iOS/1.0 (indoor maps prefetch)"})
        root = ET.fromstring(urllib.request.urlopen(req, timeout=120).read())
    except Exception as error:
        print(f"  api.openstreetmap.org failed: {error}", file=sys.stderr)
        return None
    def tags(el): return {t.get("k"): t.get("v") for t in el.findall("tag")}
    def bounds(points):
        return {"minlat": min(p["lat"] for p in points), "minlon": min(p["lon"] for p in points),
                "maxlat": max(p["lat"] for p in points), "maxlon": max(p["lon"] for p in points)}
    nodes, ways, elements = {}, {}, []
    for n in root.findall("node"):
        nodes[n.get("id")] = {"lat": float(n.get("lat")), "lon": float(n.get("lon"))}
        t = tags(n)
        if t and wanted("node", t):
            elements.append({"type": "node", "id": int(n.get("id")), **nodes[n.get("id")], "tags": t})
    for way in root.findall("way"):
        points = [nodes[r.get("ref")] for r in way.findall("nd") if r.get("ref") in nodes]
        if len(points) < 2: continue
        ways[way.get("id")] = points
        t = tags(way)
        if t and wanted("way", t):
            elements.append({"type": "way", "id": int(way.get("id")), "bounds": bounds(points), "geometry": points, "tags": t})
    for rel in root.findall("relation"):
        t = tags(rel)
        if not (t and wanted("relation", t)): continue
        members = [{"type": "way", "ref": int(m.get("ref")), "role": m.get("role") or "", "geometry": ways[m.get("ref")]}
                   for m in rel.findall("member") if m.get("type") == "way" and m.get("ref") in ways]
        if not members: continue
        every = [p for m in members for p in m["geometry"]]
        elements.append({"type": "relation", "id": int(rel.get("id")), "bounds": bounds(every), "members": members, "tags": t})
    return json.dumps({"version": 0.6, "generator": "api.openstreetmap.org", "elements": elements}, separators=(",", ":")).encode()

def fetch(row, col):
    if "--osm-api" in sys.argv:
        return fetch_osm_api(row, col)
    body = ("data=" + urllib.parse.quote(query(row, col), safe="")).encode()
    for attempt in range(4):
        for endpoint in ENDPOINTS:
            try:
                req = urllib.request.Request(endpoint, data=body, headers={"User-Agent": "Waypoint-iOS/1.0 (indoor maps prefetch)"})
                data = urllib.request.urlopen(req, timeout=60).read()
                json.loads(data)["elements"]
                return data
            except Exception as error:
                print(f"  {endpoint.split('/')[2]} failed: {error}", file=sys.stderr)
        time.sleep(5 * (attempt + 1))
    return fetch_osm_api(row, col)

OUT.mkdir(parents=True, exist_ok=True)
cells = {}
for name, (lat, lon) in VENUES.items():
    cells.setdefault(cell(lat, lon), []).append(name)
for (row, col), names in sorted(cells.items()):
    if (OUT / f"indoor_{row}_{col}.json").exists() and "--refresh" not in sys.argv:
        continue
    data = fetch(row, col)
    if data is None:
        print(f"skip {row},{col} ({', '.join(names)})")
        continue
    (OUT / f"indoor_{row}_{col}.json").write_bytes(data)
    print(f"{row},{col}: {len(json.loads(data)['elements'])} elements, {len(data) // 1024}KB  ({', '.join(names)})")
    time.sleep(2)
