"""Append public records to a disposable copy of an enriched city index."""
from collections import Counter, defaultdict
import csv
import json
from pathlib import Path
import re
import sqlite3
import sys
from conflate_places import boundaries, distance, key, phone, website


def records(path):
    with path.open(encoding='utf-8-sig', newline='') as stream:
        yield from csv.DictReader(stream)


def restaurants(rows, since):
    latest = {}
    for r in rows:
        date = r['inspection_date'][:10]
        closed = 'closed' in r['action'].lower()
        rank = (date, closed)
        if date >= since and rank > latest.get(r['camis'], (('', False),))[0]:
            latest[r['camis']] = rank, r
    for (_, closed), r in latest.values():
        if not closed and r['action'] and r['dba'].upper() not in ('N/A', 'TBD', 'UNKNOWN'):
            yield r


def unit_label(r):
    label = {'FL':'Floor','UNIT':'Unit','STE':'Suite','SPC':'Space'}.get(r['unit_type'])
    value = r['apt_suite'].strip()
    if label and re.fullmatch(r'[A-Za-z0-9 -]{1,16}',value):
        return ', '+label+' '+value
    return ''


def incoming(folder, asof):
    import shapely
    for r in restaurants(records(folder/'43nn-pn8j.csv'), str(int(asof[:4])-1)+asof[4:]):
        if re.search(r'\b(employee|staff|school|private|commissary|day care|corporate|cafeteria|foundation|university|chartwells|sodexo|bloomberg)\b',r['dba'],re.I):
            continue
        yield ('dohmh', r['camis'], r['latitude'], r['longitude'], r['dba'],
               {'Coffee/Tea':'cafe','Bakery Products/Desserts':'bakery','Frozen Desserts':'ice cream',
                'Pizza':'pizza restaurant'}.get(r['cuisine_description'], 'restaurant'), phone(r['phone']), None, r['building']+' '+r['street'])
    allowed = {'Electronics', 'Car Wash', 'Newsstand', 'Hotel', 'Pawnbroker',
               'Secondhand Dealer - Auto', 'Garage & Parking Lot'}
    for r in records(folder/'w7w3-xahh.csv'):
        unit = unit_label(r)
        if (r['business_category'] in allowed or (unit and r['business_category']=='Secondhand Dealer - General')):
            if not (r['license_status']=='Active' and r['lic_expir_dd'][:10]>=asof
                    and r['address_type']=='Complete Address'):
                continue
            yield ('dcwp', r['business_unique_id'], r['latitude'], r['longitude'],
                   r['dba_trade_name'], r['business_category'].lower(), None, None,
                   r['address_building']+' '+r['address_street_name']+unit)
    for r in records(folder/'mta.csv'):
        if r['entry_allowed'] != 'YES':
            continue
        identity = '|'.join(r[k] for k in ('station_id','entrance_latitude','entrance_longitude','entrance_type'))
        yield ('mta', identity, r['entrance_latitude'], r['entrance_longitude'],
               r['stop_name']+' · '+r['entrance_type'], 'subway entrance', None, None, '')
    for r in records(folder/'5zhs-2jue.csv'):
        if not re.search(r'\b(airport|terminal|mall|museum|stadium|arena|theater|theatre|library|aquarium|zoo)\b', r['name'], re.I):
            continue
        poly = shapely.from_wkt(r['the_geom'])
        if not poly.is_valid or poly.is_empty or not r['bin']:
            continue
        pt = poly.representative_point()
        yield ('nyc-building', r['bin'], pt.y, pt.x, r['name'], 'building', None, None, '')
    for r in json.loads((folder/'active.json').read_text())['results']['bindings']:
        qid = r['place']['value'].split('/')[-1]
        name = r['placeLabel']['value']
        category = r['typeLabel']['value']
        if category not in LANDMARKS or name == qid or name == 'TWA Flight Center':
            continue
        name = name.replace('John F. Kennedy International Airport Terminal ', 'Terminal ')
        lon, lat = r['coord']['value'][6:-1].split()
        yield ('wikidata', qid, lat, lon, name, category, None,
               website(r.get('website', {}).get('value')), '')


def append(db, areas, stream):
    import shapely
    stats = defaultdict(Counter)
    index = defaultdict(list)
    db.execute('CREATE TABLE public_sources(place_id TEXT, dataset TEXT, record TEXT, fields TEXT, address TEXT, PRIMARY KEY(dataset, record)) WITHOUT ROWID')
    db.execute('CREATE INDEX public_by_place ON public_sources(place_id)')
    for row in db.execute('SELECT rowid,* FROM places'):
        index[key(row[5])].append(list(row))
    seen = set()
    for src, rid, y, x, name, category, tel, url, addr in stream:
        if not rid or not y or not x or not key(name) or len(name)>120 or (src,rid) in seen:
            continue
        lat, lon = round(float(y),6), round(float(x),6)
        borough = next((b for b,p in areas.items() if shapely.contains_xy(p, lon, lat)), None)
        if not borough:
            continue
        seen.add((src,rid))
        row = [src+'/'+rid, lat, lon, borough, name.strip(), category, None, tel, url, None, None]
        candidates = index[key(name)]
        near = [(distance(row, c[1:]), c) for c in candidates]
        air = category in ('international airport','airport terminal')
        radius = 3 if src=='mta' else 600 if air else 100
        near = [(d,c) for d,c in near if d <= radius]
        fields = []
        if src == "nyc-building" and not near:
            continue
        if near:
            d, target = near[0]
            if len(near)>1 or (d>30 and not air) or (tel and target[8] and tel!=target[8]):
                stats[src]['ambiguous'] += 1
                continue
            for i, column in [(7,'phone'), (8,'website')]:
                if row[i] and not target[i+1]:
                    db.execute('UPDATE places SET '+column+'=? WHERE rowid=?',(row[i],target[0]))
                    target[i+1] = row[i]
                    fields.append(column)
                    stats[src]['filled_'+column] += 1
            identity = target[1]
            stats[src]['matched'] += 1
        else:
            identity = row[0]
            cursor = db.execute('INSERT INTO places VALUES(?,?,?,?,?,?,?,?,?,?,?)',row)
            candidates.append([cursor.lastrowid]+row)
            fields = ['name','lat','lon','category']
            stats[src]['added'] += 1
            if src=='mta' and name.endswith('· Elevator'):
                stats[src]['elevators'] += 1
            for col,value in [('phone',tel),('website',url)]:
                if value:
                    fields.append(col)
                    stats[src]['new_'+col] += 1
        if addr.strip():
            fields.append('address')
            stats[src]['addresses'] += 1
        db.execute('INSERT INTO public_sources VALUES(?,?,?,?,?)',(identity,src,rid,','.join(fields),addr.strip()))
    db.execute("INSERT INTO places(places) VALUES('optimize')")
    return stats


LANDMARKS = {'park','museum','shopping center','university','stadium','beach','cultural center',
             'skyscraper','airport terminal','international airport'}


if __name__ == '__main__':
    folder, pbf, database, asof = sys.argv[1:]
    areas, _ = boundaries(pbf)
    with sqlite3.connect(database) as db:
        if db.execute('PRAGMA user_version').fetchone() != (2,):
            raise ValueError('Require fresh conflated index')
        db.execute('BEGIN')
        counts = append(db, areas, incoming(Path(folder), asof))
        db.execute('CREATE TABLE venue_outlines(bin TEXT PRIMARY KEY, wkt TEXT) WITHOUT ROWID')
        for r in records(Path(folder)/'5zhs-2jue.csv'):
            db.execute("""INSERT OR IGNORE INTO venue_outlines SELECT ?,? WHERE EXISTS
                (SELECT 1 FROM public_sources WHERE dataset='nyc-building' AND record=?)""",
                       (r['bin'],r['the_geom'],r['bin']))
        db.execute('PRAGMA user_version=3')
        print(json.dumps(counts,indent=2))
        print(db.execute('SELECT count(*),count(hours),count(phone),count(website),count(coalesce(hours,phone,website)) FROM places').fetchone())
