#!/usr/bin/env python3
"""Downloads what `transit_atlas.py` builds from: one Overpass answer per city of
transit_cities.json, the world's subway entrances, and New York's official feeds.

  python3 Scripts/transit_atlas_fetch.py INPUTS          everything INPUTS is missing
  python3 Scripts/transit_atlas_fetch.py INPUTS paris    one city

One file per answer, so a run cut short carries on where it stopped. Two requests at a time: the
Overpass servers are shared. No account or key is used. Standard library only.
"""
import concurrent.futures
import datetime
import json
import os
import sys
import threading
import time
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
OVERPASS = ["https://maps.mail.ru/osm/tools/overpass/api/interpreter", "https://overpass.kumi.systems/api/interpreter",
            "https://overpass-api.de/api/interpreter"]
CITY = """[out:json][timeout:170][bbox:{box}];
relation["type"="route"]["route"~"^(subway|light_rail|tram|monorail|ferry)$"]->.a;
relation["type"="route"]["route"="train"]["service"!~"long_distance|high_speed|night|international|regional|tourism|car"]->.b;
(.a;.b;)->.r; .r out body; node(r.r); out body qt;
way(r.r)["public_transport"!="platform"]["railway"!="platform"]; out body geom qt;"""
ENTRANCES = '[out:json][timeout:170];node["railway"="subway_entrance"]({box});out body qt;'
refusing = set()         # servers that turned the connection away; not asked again this run
# The MTA and NYC Ferry publish these for anyone to use; PATH through Trillium.
OFFICIAL = {
    "subway.zip": "https://rrgtfsfeeds.s3.amazonaws.com/gtfs_subway.zip",
    "lirr.zip": "https://rrgtfsfeeds.s3.amazonaws.com/gtfslirr.zip",
    "mnr.zip": "https://rrgtfsfeeds.s3.amazonaws.com/gtfsmnr.zip",
    "path.zip": "http://data.trilliumtransit.com/gtfs/path-nj-us/path-nj-us.zip",
    "ferry.zip": "http://nycferry.connexionz.net/rtt/public/resource/gtfs.zip",
    "mta-stations.json": "https://data.ny.gov/resource/39hk-dx4f.json?$limit=600",
    "mta-entrances.json": "https://data.ny.gov/resource/i9wp-a4ja.json?$limit=5000",
}


def get(url, data=None):
    request = urllib.request.Request(url, data=data, headers={"User-Agent": "transit-import/1.0"})
    with urllib.request.urlopen(request, timeout=200) as reply:
        return reply.read()


def overpass(name, query, turn=0, tries=12):
    for attempt in range(tries):
        servers = [s for s in OVERPASS if s not in refusing] or OVERPASS
        url = servers[(attempt + turn) % len(servers)]
        try:
            data = get(url, urllib.parse.urlencode({"data": query}).encode())
            answer = json.loads(data)
            if "remark" in answer:                       # a 200 that ran out of time or memory
                raise ValueError(answer["remark"][:80])
            made = datetime.datetime.fromisoformat(answer["osm3s"]["timestamp_osm_base"].replace("Z", "+00:00"))
            if datetime.datetime.now(datetime.timezone.utc) - made > datetime.timedelta(days=3):
                raise ValueError(f"a mirror left behind at {made:%Y-%m-%d}")
            return data
        except (OSError, ValueError) as error:
            print(f"  {name}: {urllib.parse.urlsplit(url).hostname}: {error}", file=sys.stderr, flush=True)
            if isinstance(getattr(error, "reason", None), ConnectionRefusedError) and url not in refusing:
                refusing.add(url)
                continue
            time.sleep(5 + 5 * attempt)
    raise SystemExit(f"{name}: no Overpass server answered; run again later")


def main(folder, only):
    os.makedirs(folder, exist_ok=True)
    cities = json.load(open(os.path.join(HERE, "transit_cities.json"), encoding="utf-8"))
    jobs = []
    if not only:
        jobs += [(name, lambda t, url=url: get(url)) for name, url in OFFICIAL.items()]
    for city in cities:
        if only and city["id"] not in only:
            continue
        box = ",".join(map(str, city["box"]))
        for prefix, query in (("tr", CITY), ("en", ENTRANCES)):
            name = f"{prefix}-{city['id']}.json"
            jobs.append((name, lambda t, n=name, q=query.format(box=box): overpass(n, q, t)))
    jobs = [j for j in jobs if not os.path.exists(os.path.join(folder, j[0]))]
    missed, lock = [], threading.Lock()

    def run(job):
        name, load = job[1]
        try:
            data = load(job[0])
        except (OSError, SystemExit) as error:
            with lock:
                missed.append(name)
            print(name, error, file=sys.stderr, flush=True)
            return
        path = os.path.join(folder, name)
        with open(path + ".part", "wb") as out:
            out.write(data)
        os.replace(path + ".part", path)
        print(name, len(data) // 1024, "KB", flush=True)

    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        list(pool.map(run, enumerate(jobs)))
    if missed:
        raise SystemExit("Missing: " + ", ".join(missed))


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    main(sys.argv[1], set(sys.argv[2:]))
