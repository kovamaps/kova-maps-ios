#!/usr/bin/env python3
"""Convert IMDF folders/ZIPs to Waypoint Overpass JSON (standard library only).

Mapping:
  level.ordinal                  -> level (numeric string)
  unit room / corridor, walkway  -> indoor=room / corridor
  nonpublic, unspecified, parking -> indoor=area
  restroom[.male/.female]        -> amenity=toilets, optional male/female=yes
  elevator / stairs / escalator  -> highway=elevator / steps / steps; conveying=yes
  occupant anchor               -> named amenity or shop node, unit's level
  amenity gate                  -> aeroway=gate, ref=name
  information / atm / security.checkpoint -> amenity=information / atm / security_checkpoint
  footprint (or building geometry fallback) -> building=yes; airport: aeroway=terminal

Localized labels prefer English. Polygon holes are omitted; MultiPolygon outer
rings become separate ways. Unknown categories/geometries are skipped. IDs are
stable negative 63-bit hashes of source identity and geometry, collision-checked
within an export. Missing floor references never invent a ground floor.

Current Swift decoder ignores highway-only nodes and non-airport building=yes
footprints; these retain the requested tags for future decoder support.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import zipfile
import sys

# This converter also runs under python -I.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from indoor_levels import clean_level

CELL = 0.006


def localized(value):
    if isinstance(value, dict):
        value = value.get('en') or next(iter(value.values()), '')
    return value if isinstance(value, str) else ''


def properties(feature):
    return feature.get('properties') or {}


def read_archive(source):
    """Read collections without extracting ZIP members to the filesystem."""
    source = Path(source)
    result = {}

    def add(name, raw):
        data = json.loads(raw)
        if isinstance(data, dict) and data.get('type') == 'FeatureCollection':
            result.setdefault(Path(name).stem, []).extend(
                f for f in data.get('features', []) if isinstance(f, dict))

    if source.is_dir():
        for path in sorted(source.rglob('*.geojson')):
            add(path.name, path.read_bytes())
    else:
        with zipfile.ZipFile(source) as archive:
            for name in sorted(archive.namelist()):
                if name.endswith('.geojson') and '__MACOSX/' not in name:
                    add(name, archive.read(name))
    return result


def category_tags(category):
    if not isinstance(category, str):
        return {}
    if category == 'restroom' or category.startswith('restroom.'):
        tags = {'amenity': 'toilets'}
        if category in ('restroom.male', 'restroom.female'):
            tags[category.split('.')[1]] = 'yes'
        return tags
    if category in ('stairs', 'escalator', 'elevator'):
        tags = {'highway': 'elevator' if category == 'elevator' else 'steps'}
        if category == 'escalator':
            tags['conveying'] = 'yes'
        return tags
    if category == 'gate':
        return {'aeroway': 'gate'}
    if category in ('information', 'atm', 'security.checkpoint'):
        return {'amenity': category.replace('.', '_')}
    indoor = {'room': 'room', 'corridor': 'corridor', 'walkway': 'corridor',
              'nonpublic': 'area', 'unspecified': 'area', 'parking': 'area', 'wall': 'wall'}
    return {'indoor': indoor[category]} if category in indoor else {}


def point(raw):
    if not isinstance(raw, (list, tuple)) or len(raw) < 2:
        return None
    lon, lat = raw[:2]
    if any(isinstance(v, bool) or not isinstance(v, (int, float)) or
           not math.isfinite(v) for v in (lon, lat)):
        return None
    if not (-180 <= lon <= 180 and -90 <= lat <= 90):
        return None
    return {'lat': lat, 'lon': lon}


def shapes(geometry):
    geometry = geometry or {}
    kind, coords = geometry.get('type'), geometry.get('coordinates')
    if kind == 'Point':
        p = point(coords)
        if p:
            yield {'type': 'node', **p}
    elif kind in ('Polygon', 'MultiPolygon') and isinstance(coords, list):
        for polygon in ([coords] if kind == 'Polygon' else coords):
            if not polygon or not isinstance(polygon[0], list):
                continue
            ring = [point(p) for p in polygon[0]]
            if not ring or None in ring:
                continue
            if ring[0] != ring[-1]:
                ring.append(ring[0])
            if len({(p['lat'], p['lon']) for p in ring}) >= 3:
                yield {'type': 'way', 'geometry': ring}


def convert(collections):
    levels = {f.get('id'): clean_level(properties(f)['ordinal'])
              for f in collections.get('level', [])
              if 'ordinal' in properties(f)}
    dropped = 0
    units = {f.get('id'): f for f in collections.get('unit', [])}
    anchors = {f.get('id'): f for f in collections.get('anchor', [])}
    elements, used = [], set()

    def floor_tags(props):
        ids = [props.get('level_id')]
        unit_ids = props.get('unit_ids') or [props.get('unit_id')]
        for uid in unit_ids:
            ids.append(properties(units.get(uid, {})).get('level_id'))
        values = {levels[i] for i in ids if i in levels}
        if None in values:
            return {'level': None}
        values = sorted(values, key=lambda v: (float(v) if v.lstrip('+-').replace('.', '', 1).isdigit() else math.inf, v))
        return {'level': ';'.join(values)} if values else {}

    def emit(family, feature, tags, geometry=None):
        if not tags:
            return
        props = properties(feature)
        nonlocal dropped
        floors = floor_tags(props)
        if tags.get('level') is None and 'level' in tags or floors == {'level': None}:
            dropped += 1
            return
        tags = {**tags, **floors}
        name = localized(props.get('name'))
        if name:
            tags['name'] = name
            if tags.get('aeroway') == 'gate':
                tags['ref'] = name
        for index, shape in enumerate(shapes(geometry or feature.get('geometry'))):
            key = json.dumps([family, feature.get('id'), index, shape, tags], sort_keys=True)
            ident = -(int.from_bytes(hashlib.sha256(key.encode()).digest()[:8], 'big') & ((1 << 63)-1) or 1)
            while ident in used:
                ident = ident - 1 if ident > -(1 << 63) else -1
            used.add(ident)
            elements.append({**shape, 'id': ident, 'tags': tags.copy()})

    for family in ('unit', 'amenity'):
        for feature in collections.get(family, []):
            emit(family, feature, category_tags(properties(feature).get('category')))
    for feature in collections.get('occupant', []):
        props = properties(feature)
        anchor = anchors.get(props.get('anchor_id'))
        category = props.get('category')
        if not anchor or not isinstance(category, str) or not category:
            continue
        food = {'restaurant', 'cafe', 'fastfood', 'fast_food', 'bar', 'bank', 'pharmacy'}
        value = {'fastfood': 'fast_food', 'bookstore': 'books', 'clothing': 'clothes'}.get(category, category)
        tags = {'amenity' if category in food else 'shop': value}
        tags.update(floor_tags(properties(anchor)))
        emit('occupant', feature, tags, anchor.get('geometry'))
    airport = any(properties(f).get('category') == 'airport' for f in collections.get('venue', []))
    footprints = collections.get('footprint', [])
    # IMDF building features often have null geometry; footprint owns the outline.
    for feature in footprints or collections.get('building', []):
        tags = {'building': 'yes'}
        if airport:
            tags['aeroway'] = 'terminal'
        emit('footprint', feature, tags)
    if dropped:
        print(f'IMDF dropped {dropped} features with invalid levels', file=sys.stderr)
    return {'elements': elements}


def representative(element):
    if element['type'] == 'node':
        return element['lat'], element['lon']
    ring = element['geometry']
    # Translate first to avoid cancellation at large geographic coordinates.
    x0, y0 = ring[0]['lon'], ring[0]['lat']
    xy = [(p['lon']-x0, p['lat']-y0) for p in ring]
    cross = [a*d-c*b for (a, b), (c, d) in zip(xy, xy[1:])]
    area = sum(cross)
    if area:
        x = sum((a[0]+b[0])*c for a, b, c in zip(xy, xy[1:], cross))/(3*area)
        y = sum((a[1]+b[1])*c for a, b, c in zip(xy, xy[1:], cross))/(3*area)
        return y+y0, x+x0
    return (sum(p['lat'] for p in ring[:-1])/(len(ring)-1),
            sum(p['lon'] for p in ring[:-1])/(len(ring)-1))


def write_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, ensure_ascii=False, allow_nan=False) + '\n', encoding='utf-8')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--out', type=Path)
    parser.add_argument('--single', type=Path)
    args = parser.parse_args()
    if not args.out and not args.single:
        parser.error('provide --out and/or --single')
    data = convert(read_archive(args.archive))
    if args.single:
        write_json(args.single, data)
    if args.out:
        args.out.mkdir(parents=True, exist_ok=True)
        cells = {}
        for element in data['elements']:
            lat, lon = representative(element)
            cell = math.floor(lat/CELL), math.floor(lon/CELL)
            cells.setdefault(cell, []).append(element)
        for (row, col), elements in sorted(cells.items()):
            write_json(args.out / f'indoor_{row}_{col}.json', {'elements': elements})


if __name__ == '__main__':
    main()
