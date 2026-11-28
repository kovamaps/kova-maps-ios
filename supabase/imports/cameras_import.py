#!/usr/bin/env python3
"""Enforcement cameras from official open data, as SQL upserts for public.enforcement_cameras.

Usage: cameras_import.py SOURCE > out.sql   (SOURCE: dc)
Only agency-published camera positions are used; nothing is inferred from tickets or guessed.
travel_bearing is the direction of the traffic the camera enforces (the app points the beam
back at it).
"""
import json
import re
import sys
import urllib.parse
import urllib.request

BOUND = {"N": 0, "NE": 45, "E": 90, "SE": 135, "S": 180, "SW": 225, "W": 270, "NW": 315}


def get(url, params):
    with urllib.request.urlopen(url + "?" + urllib.parse.urlencode(params), timeout=60) as r:
        return json.load(r)


def q(v):
    if v is None:
        return "null"
    if isinstance(v, (int, float)):
        return repr(v)
    return "'" + str(v).replace("'", "''") + "'"


def dc():
    """DC DDOT Automated Safety Cameras (CC BY 4.0): speed, red-light and stop-sign cameras."""
    url = "https://maps2.dcgis.dc.gov/dcgis/rest/services/DCGIS_DATA/Public_Safety_WebMercator/MapServer/47/query"
    kinds = {"Speed": "speed", "Red Light": "red_light", "Stop Sign": "stop_sign"}
    data = get(url, {"where": "ACTIVE_STATUS='Active'", "outFields": "*", "returnGeometry": "false",
                     "f": "json", "resultRecordCount": 5000})
    for f in data["features"]:
        a = f["attributes"]
        kind = kinds.get(a.get("ENFORCEMENT_TYPE"))
        if not kind or a.get("CAMERA_STATUS") not in ("Live", "Warning"):
            continue
        if not a.get("CAMERA_LATITUDE") or not a.get("CAMERA_LONGITUDE"):
            continue
        desc = (a.get("LOCATION_DESCRIPTION") or "").strip()
        m = re.search(r"\b(NE|NW|SE|SW|N|S|E|W)\s*/\s*B\b", desc, re.I)
        mph = a.get("SPEED_LIMIT")
        yield {"id": f"dc:{a['OBJECTID']}", "source": "dc_ddot", "kind": kind,
               "lat": a["CAMERA_LATITUDE"], "lon": a["CAMERA_LONGITUDE"],
               "travel_bearing": BOUND[m.group(1).upper()] if m else None,
               "mph": int(mph) if kind == "speed" and mph else None, "name": desc.title() or None}


WORD = {"NORTH": "N", "SOUTH": "S", "EAST": "E", "WEST": "W", "NORTHEAST": "NE", "NORTHWEST": "NW",
        "SOUTHEAST": "SE", "SOUTHWEST": "SW"}


def travel_bearing(*texts):
    """The one direction of travel a camera's text names (NB, N/B, Northbound, "South"), or None
    when it names none or several (a camera watching both ways is drawn as a disc)."""
    found = set()
    for text in texts:
        t = (text or "").upper()
        for m in re.finditer(r"\b(NE|NW|SE|SW|N|S|E|W)\s*/?\s*B\b", t):
            found.add(m.group(1))
        for m in re.finditer(r"\b(NORTH|SOUTH|EAST|WEST)(EAST|WEST)?(BOUND)?\b", t):
            word = m.group(1) + (m.group(2) or "")
            if m.group(3) or t.strip() == word:
                found.add(WORD[word])
    return BOUND[found.pop()] if len(found) == 1 else None


def arcgis(url, where="1=1"):
    """Every feature of an ArcGIS layer, in WGS84, paged."""
    offset = 0
    while True:
        page = get(url + "/query", {"where": where, "outFields": "*", "outSR": 4326, "f": "json",
                                    "resultOffset": offset, "resultRecordCount": 1000})
        features = page.get("features", [])
        yield from features
        if not page.get("exceededTransferLimit") or not features:
            return
        offset += len(features)


def layer(source, url, kind, name, texts=(), mph=None, where="1=1", keep=lambda a: True):
    def run():
        for f in arcgis(url, where):
            a, g = f["attributes"], f.get("geometry") or {}
            if not g.get("x") or not g.get("y") or not keep(a):
                continue
            k = kind(a) if callable(kind) else kind
            if not k:
                continue
            limit = mph(a) if mph else None
            ident = a.get("OBJECTID", a.get("FID", a.get("ObjectId")))
            if ident is None:
                ident = f"{round(g['y'], 5)},{round(g['x'], 5)}"
            try:
                limit = int(float(limit)) if limit not in (None, "") else None
            except ValueError:
                limit = None
            yield {"id": f"{source}:{ident}", "source": source,
                   "kind": k, "lat": round(g["y"], 6), "lon": round(g["x"], 6),
                   "travel_bearing": travel_bearing(*(a.get(t) for t in texts)),
                   "mph": limit if k == "speed" and limit else None,
                   "name": (name(a) or "").strip().title() or None}
    return run


def socrata(source, url, kind, name, ident):
    """A Socrata dataset with latitude/longitude and first/second_approach columns."""
    def run():
        with urllib.request.urlopen(url + "?$limit=50000", timeout=60) as r:
            rows = json.load(r)
        for a in rows:
            if not a.get("latitude") or not a.get("longitude"):
                continue
            yield {"id": f"{source}:{ident(a)}", "source": source, "kind": kind,
                   "lat": float(a["latitude"]), "lon": float(a["longitude"]),
                   "travel_bearing": travel_bearing(a.get("first_approach"), a.get("second_approach"),
                                                    a.get("third_approach")),
                   "mph": None, "name": (name(a) or "").strip().title() or None}
    return run


def street_pattern(name):
    """An OSM name regex for a street as an agency writes it: optional N/S/E/W prefix, the
    usual suffix abbreviations spelled out either way."""
    n = re.sub(r"^(North|South|East|West|N\.?|S\.?|E\.?|W\.?)\s+", "", name.strip(), flags=re.I)
    n = re.escape(n).replace(r"\ ", " ")
    for full, short in (("Street", "St"), ("Avenue", "Ave"), ("Boulevard", "Blvd"), ("Road", "Rd"),
                        ("Drive", "Dr"), ("Parkway", "Pkwy"), ("Lane", "Ln"), ("Highway", "Hwy")):
        n = re.sub(rf"\b({full}|{short})$", f"({full}|{short})", n, flags=re.I)
    return f"^((North|South|East|West) )?{n}$"


def overpass_intersection(a, b, bbox):
    """The point where OSM roads named a and b meet inside bbox (s,w,n,e): the mean of their shared
    nodes, or None when they share none or the shared nodes are more than ~150 m apart (two
    different crossings, so not a confident match)."""
    import time
    query = f"""[out:json][timeout:60];
way[highway][name~"{street_pattern(a)}",i]({bbox})->.wa; node(w.wa)->.na;
way[highway][name~"{street_pattern(b)}",i]({bbox})->.wb; node(w.wb)->.nb;
node.na.nb; out;"""
    key = (a.lower(), b.lower(), bbox)
    if key in OVERPASS_CACHE:
        return OVERPASS_CACHE[key]
    nodes = None
    for attempt in range(6):
        endpoint = OVERPASS[attempt % len(OVERPASS)]
        try:
            req = urllib.request.Request(endpoint, urllib.parse.urlencode({"data": query}).encode(),
                                         {"User-Agent": "kova-camera-import/1.0"})
            with urllib.request.urlopen(req, timeout=90) as r:
                nodes = json.load(r)["elements"]
            break
        except Exception:
            time.sleep(3 * (attempt + 1))
    if nodes is None:
        return None
    OVERPASS_CACHE[key] = point = _shared_point(nodes)
    return point


def _shared_point(nodes):
    """The mean of the shared nodes when they lie within ~150 m of it, else None."""
    import math
    if not nodes:
        return None
    lat = sum(n["lat"] for n in nodes) / len(nodes)
    lon = sum(n["lon"] for n in nodes) / len(nodes)
    spread = max(math.hypot(n["lat"] - lat, (n["lon"] - lon) * math.cos(math.radians(lat))) for n in nodes)
    return (round(lat, 6), round(lon, 6)) if spread * 111000 < 150 else None


OVERPASS = ["https://overpass-api.de/api/interpreter", "https://maps.mail.ru/osm/tools/overpass/api/interpreter"]
OVERPASS_CACHE = {}


def nominatim_address(address):
    """A street address placed by OpenStreetMap's Nominatim geocoder, only when it matches a
    house number (not a street or town centroid). One request a second, per its usage policy."""
    import time
    time.sleep(1.1)
    req = urllib.request.Request("https://nominatim.openstreetmap.org/search?" + urllib.parse.urlencode(
        {"q": address, "format": "jsonv2", "addressdetails": 1, "limit": 1, "countrycodes": "us"}),
        headers={"User-Agent": "kova-camera-import/1.0"})
    with urllib.request.urlopen(req, timeout=60) as r:
        hits = json.load(r)
    if not hits or "house_number" not in hits[0].get("address", {}):
        return None
    return round(float(hits[0]["lat"]), 6), round(float(hits[0]["lon"]), 6)


def listed(source, kind, bbox, city, entries, mph=None):
    """Cameras an agency lists only as text. An entry "Street A & Street B" is placed where OSM's
    two named roads meet (Overpass); any other entry is a street address placed by Nominatim with
    ", <city>" appended. A direction in the entry (SB, Northbound) becomes travel_bearing.
    Entries neither can place confidently are reported and left out."""
    def run():
        for entry in entries:
            bearing = travel_bearing(entry)
            clean = re.sub(r"\b(NB|SB|EB|WB|[NSEW]/B|(North|South|East|West)bound)\b", "", entry, flags=re.I)
            clean = re.sub(r"\s+", " ", clean).strip()
            clean = re.sub(r"\s+at\s+", " & ", clean)
            if " & " in clean:
                a, b = (x.strip() for x in clean.split(" & ", 1))
                point = overpass_intersection(a, b, bbox)
            else:
                point = nominatim_address(f"{clean}, {city}")
            if not point:
                print(f"  {source}: no confident match for {entry}", file=sys.stderr)
                continue
            slug = re.sub(r"[^a-z0-9]+", "-", entry.lower()).strip("-")
            yield {"id": f"{source}:{slug}", "source": source, "kind": kind, "lat": point[0],
                   "lon": point[1], "travel_bearing": bearing, "mph": mph, "name": entry}
    return run

def kml_placemarks(url):
    """(name, description, lat, lon) of every point in a KML or KMZ file."""
    import html
    import io
    import zipfile
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 (kova-camera-import)"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = r.read()
    if data[:2] == b"PK":
        z = zipfile.ZipFile(io.BytesIO(data))
        data = z.read(next(n for n in z.namelist() if n.endswith(".kml")))
    text = data.decode("utf-8")
    for pm in re.findall(r"<Placemark.*?</Placemark>", text, re.S):
        point = re.search(r"<Point>\s*<coordinates>\s*([-\d.]+),([-\d.]+)", pm)
        if not point:
            continue
        name = re.search(r"<name>(.*?)</name>", pm, re.S)
        desc = re.search(r"<description>(?:<!\[CDATA\[)?(.*?)(?:\]\]>)?</description>", pm, re.S)
        yield (html.unescape(name.group(1)).strip() if name else "",
               html.unescape(desc.group(1)).strip() if desc else "",
               round(float(point.group(2)), 6), round(float(point.group(1)), 6))


def deldot():
    """DelDOT Electronic Red Light Safety Program: its KMZ of monitored intersections and approaches
    (deldot.gov/Programs/red_light). One row per monitored direction (NBT and NBL are both NB) at
    DelDOT's point for the intersection."""
    url = "https://deldot.gov/Programs/red_light/pdfs/ERLSP_Location.kmz"
    for name, desc, lat, lon in kml_placemarks(url):
        place, _, rest = desc.partition("<br>")
        monitored = re.search(r"Monitored:\s*([^<]*)", rest)
        bounds = sorted({m[:2] for m in re.findall(r"\b(NB|SB|EB|WB)[TLR]?\b", monitored.group(1))}) \
            if monitored else []
        for b in bounds or [None]:
            yield {"id": f"de_deldot:{name.split('_')[0]}:{b or 'all'}", "source": "de_deldot",
                   "kind": "red_light", "lat": lat, "lon": lon,
                   "travel_bearing": BOUND[b[0]] if b else None, "mph": None, "name": place}


def fairfax():
    """Fairfax County VA photo speed cameras: the points of the county's speed camera map (Google My
    Maps linked from fairfaxcounty.gov/topics/speed-cameras), school zones and the Fairfax County
    Parkway work zone. Each point lies on the enforced road; the map names the school, so the
    road from the county's list is added."""
    url = "https://www.google.com/maps/d/kml?mid=1SwlokcTrE6o6IhJKX7rXE9eXUOJRRHI&forcekml=1"
    for name, desc, lat, lon in kml_placemarks(url):
        slug = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
        yield {"id": f"va_fairfax:{slug}", "source": "va_fairfax", "kind": "speed", "lat": lat, "lon": lon,
               "travel_bearing": None, "mph": None, "name": name}

BALTIMORE = "https://services3.arcgis.com/ZTvQ9NuONePFYofE/ArcGIS/rest/services"
SOURCES = {
    "dc": dc,
    # Chicago DOT speed and red-light cameras (city data portal).
    "il_chicago_speed": socrata("il_chicago_speed", "https://data.cityofchicago.org/resource/4i42-qv3h.json",
        "speed", lambda a: a.get("address"), lambda a: a.get("location_id") or a.get("id")),
    "il_chicago_redlight": socrata("il_chicago_redlight", "https://data.cityofchicago.org/resource/thvf-6diy.json",
        "red_light", lambda a: f"{a.get('intersection')} {a.get('first_approach') or ''}",
        lambda a: f"{a.get('intersection')}|{a.get('first_approach')}"),
    # Arlington County VA school-zone speed cameras (county DES open data).
    "va_arlington": layer("va_arlington",
        "https://arlgis.arlingtonva.us/arcgis/rest/services/Open_Data/od_DES_Signal_PhotoSpeed_Cameras_pnt/FeatureServer/0",
        "speed", lambda a: f"{int(a['AddressNumber'] or 0) or ''} {a['Street']} {a['Direction'] or ''}",
        texts=("Direction",), mph=lambda a: a.get("BeaconSpeedLimit") or a.get("NonSchoolSpeedLimit"),
        keep=lambda a: a.get("Active") == "Yes" and not a.get("Retired")),
    # Baltimore City DOT ATVES: fixed and portable speed sites and red-light cameras.
    "md_baltimore_speed": layer("md_baltimore_speed", BALTIMORE + "/ATVES_Speed_Cameras_Fixed/FeatureServer/3",
        "speed", lambda a: a["Location"], texts=("Location",)),
    "md_baltimore_portable": layer("md_baltimore_portable", BALTIMORE + "/ATVES_Speed_Cameras_Portable/FeatureServer/1",
        "speed", lambda a: a["Location"], texts=("Location",)),
    "md_baltimore_redlight": layer("md_baltimore_redlight", BALTIMORE + "/Baltimore_ATVES_Red_Light_Camera/FeatureServer/0",
        "red_light", lambda a: a["Location"], texts=("Location",)),
    # Lakeland FL red-light cameras (city GIS).
    "fl_lakeland": layer("fl_lakeland",
        "https://services1.arcgis.com/mcbQY5xNGGGM1vBX/arcgis/rest/services/Red_Light_Cameras_and_Direction_WFL1/FeatureServer/7",
        "red_light", lambda a: f"{a['StrInt1']} @ {a['StrInt2']}", texts=("Direction",)),
    # Osceola County FL school-zone speed cameras.
    "fl_osceola": layer("fl_osceola",
        "https://services6.arcgis.com/9zKHLCgIwu2HFA5O/arcgis/rest/services/School_Speed_Camera_Locations___Sheet1/FeatureServer/0",
        "speed", lambda a: a["SCHOOL"], texts=("SCHOOL",)),
    # Seattle SDOT Automatic Traffic Safety Cameras (active view): red-light, school-zone and
    # full-time speed, transit-lane cameras. Block-the-box cameras have no kind and are left out.
    "wa_seattle": layer("wa_seattle",
        "https://services.arcgis.com/ZOyb2t4B0UYuYNYH/arcgis/rest/services/Automatic_Traffic_Safety_Cameras_(ATSC)_view/FeatureServer/0",
        lambda a: {"Red Light": "red_light", "Fixed School Zone": "speed", "Full-Time Speed": "speed",
                   "Transit Lane": "bus_lane"}.get(a.get("Camera_Type")),
        lambda a: a["SPD_Camera_Name"], texts=("SPD_Camera_Name",)),
    # Bellevue WA Transportation speed safety cameras (only those issuing citations).
    "wa_bellevue": layer("wa_bellevue",
        "https://services1.arcgis.com/EYzEZbDhXZjURPbP/arcgis/rest/services/Speed_Safety_Cameras/FeatureServer/0",
        "speed", lambda a: a["ClosestIntersection"], mph=lambda a: a.get("SpeedLimit"),
        keep=lambda a: a.get("OperationalStatus") == "Issuing Citations"),
    # City of New Orleans traffic safety cameras (red-light, school-zone and other speed).
    "la_new_orleans": layer("la_new_orleans",
        "https://services.arcgis.com/VhMjCzR3cIjEkh7L/arcgis/rest/services/Traffic_Safety_Cameras_for_Orleans_Parish/FeatureServer/0",
        lambda a: "red_light" if a.get("FUNCTION_") == "Red Light Camera" else "speed",
        lambda a: a["CAMLOC"], texts=("DIR",), mph=lambda a: a.get("CSL")),
    # City of Boulder CO red-light cameras.
    "co_boulder": layer("co_boulder",
        "https://services.arcgis.com/ePKBjXrBZ2vEEgWd/arcgis/rest/services/Red_Light_Cameras_PUBLIC_VIEW/FeatureServer/0",
        "red_light", lambda a: a["Location"], texts=("Location",)),
    # Town of Hamden CT automated traffic enforcement safety devices (town GIS). The layer has no
    # type: school-zone and mid-block sites are speed cameras, intersection ones red-light.
    "ct_hamden": layer("ct_hamden",
        "https://services7.arcgis.com/5UWZI2tAQt1CsRiC/arcgis/rest/services/Automated_Traffic_Enforcement_Safety_Devices_(ATESD)/FeatureServer/0",
        lambda a: "red_light" if "@" in a["Location"] and "School" not in a["Location"] else "speed",
        lambda a: a["Location"]),
    # Montgomery County MD Police Department speed cameras (active sites) and red-light cameras
    # (not deactivated), from the department's own ArcGIS layers.
    "md_montgomery_speed": layer("md_montgomery_speed",
        "https://services2.arcgis.com/gEFt9c3jUfWMXCEP/arcgis/rest/services/SpeedCameras_2024/FeatureServer/1",
        "speed", lambda a: f"{a.get('Block') or ''} {a['Street_Name']}", texts=("Street_Name",),
        mph=lambda a: a.get("Speed_limit"), keep=lambda a: a.get("ActiveYN") == "Active"),
    "md_montgomery_redlight": layer("md_montgomery_redlight",
        "https://services2.arcgis.com/gEFt9c3jUfWMXCEP/arcgis/rest/services/RedLightCameras_2024/FeatureServer/0",
        "red_light", lambda a: a["LocationsDescription"], texts=("LocationsDescription",),
        keep=lambda a: not a.get("DeactivationDate")),
    # CTDOT Work Zone Speed Control program: active cameras only (CTDOT calls the points approximate).
    "ct_dot_workzone": layer("ct_dot_workzone",
        "https://services1.arcgis.com/FCaUeJ5SOVtImake/arcgis/rest/services/Approximate_Speed_Safety_Camera_Locations_Public/FeatureServer/0",
        "speed", lambda a: f"Work zone {a.get('Town') or ''}", mph=lambda a: a.get("WorkZoneSpeed"),
        keep=lambda a: a.get("Active") == "Yes"),
    # Philadelphia Parking Authority red-light cameras: the 34 enforced intersections in the PPA's
    # Red Light Report 2024 (philapark.org), placed where OSM's two named roads meet (Overpass).
    # Street names as the PPA writes them (Gray Ferry corrected to Grays Ferry, Lindbergh Avenue to
    # Lindbergh Boulevard). One point per intersection; the report gives no approaches.
    "pa_philadelphia_redlight": listed("pa_philadelphia_redlight", "red_light",
        "39.86,-75.29,40.14,-74.95", "Philadelphia, PA", [
        "Grant Avenue & Roosevelt Boulevard",
        "Red Lion Road & Roosevelt Boulevard",
        "Cottman Avenue & Roosevelt Boulevard",
        "South Broad Street & Oregon Avenue",
        "South 34th Street & Grays Ferry Avenue",
        "North Mascher Street & Roosevelt Boulevard",
        "Levick Street & Roosevelt Boulevard",
        "Rhawn Street & Roosevelt Boulevard",
        "Welsh Road & Roosevelt Boulevard",
        "Southampton Road & Roosevelt Boulevard",
        "North 9th Street & Roosevelt Boulevard",
        "North Broad Street & Hunting Park Avenue",
        "South 58th Street & Walnut Street",
        "South Broad Street & South Penn Square",
        "North Broad Street & John F. Kennedy Boulevard",
        "Rising Sun Avenue & Adams Avenue",
        "Castor Avenue & Aramingo Avenue",
        "York Street & Aramingo Avenue",
        "Henry Avenue & Walnut Lane",
        "North Broad Street & Vine Street",
        "Island Avenue & Lindbergh Boulevard",
        "Grant Avenue & Academy Road",
        "Bustleton Avenue & Byberry Road",
        "Knights Road & Woodhaven Road",
        "Byberry Road & Worthington Road",
        "Ogontz Avenue & Stenton Avenue",
        "Island Avenue & Bartram Avenue",
        "North 2nd Street & Erie Avenue",
        "South 26th Street & Penrose Avenue",
        "Belmont Avenue & Parkside Avenue",
        "Rising Sun Avenue & Levick Street",
        "South 70th Street & Lindbergh Boulevard",
        "North 31st Street & Spring Garden Street",
        "North 52nd Street & Lancaster Avenue",
    ]),
    # Providence RI school-zone speed cameras (portable units): the 19 current locations in the
    # city's 26 Aug 2025 notice (providenceri.gov). Intersections placed where OSM's two named roads
    # meet (Overpass), street addresses by Nominatim; "across from N" is placed at N.
    "ri_providence": listed("ri_providence", "speed", "41.77,-71.48,41.87,-71.37", "Providence, RI", [
        "Union Avenue & Waverly Street", "156 Reservoir Ave", "500 Hope St",
        "Hartford Avenue & Longo Street", "Prairie Avenue & Ocean Street", "Eaton Street & Roslyn Avenue",
        "812 Douglas Ave", "961 Eddy St", "Dexter Street & Daboll Street", "93 Cranston St",
        "187 Douglas Ave", "179 Thurbers Ave", "Blackstone Boulevard SB & University Avenue",
        "331 Hope St", "Bridgham Street & Fales Street", "Branch Avenue & Burleigh Street",
        "417 Charles St", "301 Butler Ave", "114 Olney St",
    ]),
    # Tampa Police "Stop On Red Tampa" red-light cameras: the 52 approaches listed on tampa.gov
    # (updated 21 May 2024), each placed where OSM's two named roads meet (Overpass), with the
    # approach the city names as travel_bearing. Dale Mabry's "Eastbound"/"Westbound" entries at
    # Kennedy and Columbus are kept as the city wrote them.
    "fl_tampa": listed("fl_tampa", "red_light", "27.82,-82.65,28.17,-82.25", "Tampa, FL", [
        "Eastbound E. Fowler Avenue at N. Nebraska Avenue",
        "Westbound E. Busch Boulevard at N. Nebraska Avenue",
        "Southbound N. Nebraska Avenue at E. Busch Boulevard",
        "Northbound N. Nebraska Avenue at E. Fowler Avenue",
        "Westbound E. Hillsborough Avenue at N. Nebraska Avenue",
        "Northbound N. Nebraska Avenue at E. Hillsborough Avenue",
        "Eastbound E. Hillsborough Avenue at N. 40th Street",
        "Westbound E. Hillsborough Avenue at N. 40th Street",
        "Northbound N. 40th Street at E. Hillsborough Avenue",
        "Eastbound E. Hillsborough Avenue at N. 22nd Street",
        "Westbound E. Hillsborough Avenue at N. 22nd Street",
        "Eastbound W. Waters Avenue at N. Florida Avenue",
        "Southbound N. Florida Avenue at E. Waters Avenue",
        "Northbound N. Florida Avenue at E. Waters Avenue",
        "Southbound N. Florida Avenue at E. Busch Boulevard",
        "Eastbound E. Busch Boulevard at N. Florida Avenue",
        "Westbound E. Busch Boulevard at N. Florida Avenue",
        "Westbound W. Waters Avenue at N. Armenia Avenue",
        "Southbound N. Armenia Avenue at W. Waters Avenue",
        "Eastbound W. Waters Avenue at N. Armenia Avenue",
        "Northbound N. Armenia Avenue at W. Hillsborough Avenue",
        "Southbound N. Himes Avenue at W. Hillsborough Avenue",
        "Northbound N. Lois Avenue at W. Hillsborough Avenue",
        "Eastbound E. Adamo Drive at S. 50th Street",
        "Northbound S. 50th Street at E. Adamo Drive",
        "Southbound S. 50th Street at E. Adamo Drive",
        "Eastbound W. Kennedy Boulevard at N. Ashley Drive",
        "Eastbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Northbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Southbound S. Dale Mabry Highway at W. Gandy Boulevard",
        "Eastbound W. Gandy Boulevard at S. Dale Mabry Highway",
        "Eastbound N. Dale Mabry Highway at W. Columbus Drive",
        "Westbound N. Dale Mabry Highway at W. Columbus Drive",
        "Southbound S. Manhattan Avenue at W. Gandy Boulevard",
        "Eastbound W. Gandy Boulevard at S. Manhattan Avenue",
        "Westbound W. Gandy Boulevard at S. Manhattan Avenue",
        "Westbound W. Gandy Boulevard at S. Westshore Boulevard",
        "Eastbound W. Gandy Boulevard at S. Westshore Boulevard",
        "Northbound S. Westshore Boulevard at W. Gandy Boulevard",
        "Eastbound E. Busch Boulevard at N. Nebraska Avenue",
        "Northbound S. Dale Mabry Highway at W. Gandy Boulevard",
        "Southbound S. Dale Mabry Highway at W. Kennedy Boulevard",
        "Eastbound E. Fowler Avenue at N. 30th Street",
        "Westbound E. Fowler Avenue at N. 30th Street",
        "Northbound N. 30th Street at E. Fowler Avenue",
        "Southbound N. 30th Street at E. Fowler Avenue",
        "Northbound S. Howard Avenue at W. Kennedy Boulevard",
        "Eastbound W. Kennedy Boulevard at S. Howard Avenue",
        "Westbound E. Hillsborough Avenue at N. Florida Avenue",
        "Southbound N. Westshore Boulevard at W. Kennedy Boulevard",
        "Eastbound W. Kennedy Boulevard at N. Westshore Boulevard",
        "Westbound W. Kennedy Boulevard at N. Westshore Boulevard",
    ]),
    # DelDOT red-light cameras (see deldot()). The KMZ dates from 2017, but every one of its 46
    # intersections is on the program's current location list (checked Nov 2026); the 15 sites
    # added in 2026 are not in it and are not loaded.
    "de_deldot": deldot,
    # Fairfax County VA school-zone and work-zone speed cameras (see fairfax()).
    "va_fairfax": fairfax,
    # Richmond VA school-zone safety (speed) cameras: the 13 school-zone blocks on
    # rva.gov/police/safety-camera-program (2026; two cameras per zone, one point here). Each
    # "N block of Street" is placed by Nominatim at house number N, kept only on a house match.
    "va_richmond": listed("va_richmond", "speed", "37.45,-77.6,37.62,-77.38", "Richmond, VA", [
        "7900 Forest Hill Avenue", "1600 Laburnum Avenue", "6300 Jahnke Road", "4400 Cary Street Road",
        "4500 Grove Avenue", "3800 Chamberlayne Avenue", "1000 Mosby Street", "3400 Semmes Avenue",
        "4000 Midlothian Turnpike", "6300 Hull Street Road", "3100 Midlothian Turnpike",
        "3400 Hopkins Road", "1300 Malvern Avenue",
    ]),
    # Miami Beach Police red-light cameras: the 10 intersections and directions of travel on
    # miamibeachfl.gov/yourmbpd/services/camera-enforcement-violations (2025), placed where OSM's
    # two named roads meet (Overpass).
    "fl_miami_beach": listed("fl_miami_beach", "red_light", "25.76,-80.16,25.88,-80.11", "Miami Beach, FL", [
        "17th Street & Washington Ave Eastbound",
        "Indian Creek Dr & Abbott Ave Southbound",
        "Alton Rd & Chase Ave Northbound",
        "Indian Creek Dr & 63rd Street Southbound",
        "Prairie Ave & 41st Street Northbound",
        "Indian Creek Dr & 71st Street Northbound",
        "23rd Street & Prairie Ave Westbound",
        "17th Street & Alton Rd Westbound",
        "Dade Blvd & Washington Ave Eastbound",
        "Washington Ave & 17th Street Southbound",
    ]),
}

def upload(source, rows):
    """Through the temporary token-guarded tmp_import_cameras function (KOVA_IMPORT_TOKEN,
    SUPABASE_URL, SUPABASE_ANON_KEY from the environment). Replaces the source's rows."""
    import os
    url = os.environ["SUPABASE_URL"].rstrip("/") + "/rest/v1/rpc/tmp_import_cameras"
    key = os.environ["SUPABASE_ANON_KEY"]
    total = 0
    if not rows:
        raise SystemExit(f"{source}: no rows; nothing replaced")
    for i in range(0, len(rows), 1000):
        body = json.dumps({"p_token": os.environ["KOVA_IMPORT_TOKEN"], "p_source": rows[0]["source"],
                           "p_rows": rows[i:i + 1000], "p_replace": i == 0}).encode()
        req = urllib.request.Request(url, body, {"apikey": key, "Authorization": "Bearer " + key,
                                                 "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=120) as r:
            total += json.load(r)
    return total


if __name__ == "__main__":
    source = sys.argv[1]
    rows = list(SOURCES[source]())
    print(f"{source}: {len(rows)} cameras, {sum(r['travel_bearing'] is not None for r in rows)} with direction",
          file=sys.stderr)
    if "--upload" in sys.argv:
        print(f"uploaded {upload(source, rows)}", file=sys.stderr)
    else:
        json.dump(rows, sys.stdout, indent=1)
