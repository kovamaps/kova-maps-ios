"""Stage rights-reviewed IMDF ZIPs for human review, never into live map cells."""
import argparse
import hashlib
import json
from pathlib import Path
import zipfile

from imdf_to_indoor import convert, read_archive, write_json


def stage(source, rights):
    for key in ('venue', 'city', 'publisher', 'attribution', 'evidence'):
        if not isinstance(rights.get(key), str) or not rights[key].strip():
            raise ValueError('missing ' + key)
    if rights.get('license') not in ('CC0-1.0', 'CC-BY-4.0', 'ODbL-1.0'):
        raise ValueError('unreviewed license')
    if source.stat().st_size > 32 * 1024**2:
        raise ValueError('archive too large')
    if hashlib.sha256(source.read_bytes()).hexdigest() != rights.get('sha256'):
        raise ValueError('wrong archive')
    with zipfile.ZipFile(source) as archive:
        members = archive.infolist()
        if len(members) > 200 or sum(m.file_size for m in members) > 64 * 1024**2:
            raise ValueError('archive expansion limit')
        names = [Path(m.filename).name for m in members if m.filename.endswith('.geojson')]
        if len(set(names)) != len(names):
            raise ValueError('duplicate collection')
    collections = read_archive(source)
    ids = set()
    for rows in collections.values():
        for row in rows:
            key = row.get('id')
            if not isinstance(key, str) or not key or key in ids:
                raise ValueError('invalid or duplicate feature ID')
            ids.add(key)
            if not isinstance(row.get('properties'), dict):
                raise ValueError('feature properties must be an object: ' + key)
    for kind, parent in [('unit', 'level'), ('anchor', 'unit'), ('occupant', 'anchor')]:
        allowed = {f['id'] for f in collections.get(parent, [])}
        for row in collections.get(kind, []):
            if row['properties'].get(parent + '_id') not in allowed:
                raise ValueError('unresolved ' + parent)
    if not collections.get('unit') or any(type(f['properties'].get('ordinal')) is not int
                                          for f in collections['level']):
        raise ValueError('require units on numbered levels')
    result = convert(collections)
    if not result['elements']:
        raise ValueError('no usable geometry')
    return {'rights': rights, 'counts': {k: len(v) for k, v in collections.items()},
            'preview': result}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ('archive', 'rights', 'preview'):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    if args.preview.exists():
        parser.error('choose a new preview path')
    write_json(args.preview, stage(args.archive, json.loads(args.rights.read_text())))
