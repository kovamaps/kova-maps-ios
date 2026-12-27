"""Synthetic IMDF integration and geometry tests; runnable in isolated mode."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import zipfile

SCRIPT = Path(__file__).with_name('imdf_to_indoor.py')
spec = importlib.util.spec_from_file_location('imdf_to_indoor', SCRIPT)
converter = importlib.util.module_from_spec(spec)
# Avoid creating any files besides the two authorized source files.
sys.dont_write_bytecode = True
spec.loader.exec_module(converter)


def feature(ident, props, geometry=None):
    return {'type': 'Feature', 'id': ident, 'properties': props, 'geometry': geometry}


RING = [[-73.001, 40.001], [-73.0008, 40.001],
        [-73.0008, 40.0012], [-73.001, 40.0012]]
POLYGON = {'type': 'Polygon', 'coordinates': [RING]}
POINT = {'type': 'Point', 'coordinates': [-73.0009, 40.0011]}


class ConverterTests(unittest.TestCase):
    def fixture(self):
        return {
            'level': [feature('l', {'ordinal': 0, 'short_name': {'en': 'Ground'}})],
            'unit': [feature(c, {'category': c, 'level_id': 'l', 'name': {'en': c}}, POLYGON)
                     for c in ('corridor', 'room', 'restroom')],
            'anchor': [feature('a', {'unit_id': 'room'}, POINT)],
            'occupant': [feature('o', {'category': 'cafe', 'anchor_id': 'a',
                                      'name': {'fr': 'Cafe FR', 'en': 'Coffee'}})],
            'amenity': [feature('g', {'category': 'gate', 'unit_ids': ['room'],
                                     'name': {'en': 'A1'}}, POINT)],
            'footprint': [feature('f', {}, POLYGON)],
            'venue': [feature('v', {'category': 'airport'})],
        }

    def test_folder_zip_cli(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'input'
            source.mkdir()
            for name, features in self.fixture().items():
                (source / (name + '.geojson')).write_text(json.dumps(
                    {'type': 'FeatureCollection', 'features': features}))
            archive = root / 'archive.zip'
            with zipfile.ZipFile(archive, 'w') as z:
                for path in source.iterdir():
                    z.write(path, 'nested/' + path.name)
            outputs = []
            for index, input_path in enumerate((source, archive)):
                out, single = root / str(index), root / f'{index}.json'
                subprocess.run([sys.executable, '-I', str(SCRIPT), str(input_path),
                                '--out', str(out), '--single', str(single)], check=True)
                data = json.loads(single.read_text())
                outputs.append(data)
                elements = data['elements']
                self.assertEqual(len(elements), 6)
                ids = [e['id'] for e in elements]
                self.assertEqual(len(set(ids)), 6)
                self.assertTrue(all(-(2**63) <= i < 0 for i in ids))
                tags = [e['tags'] for e in elements]
                self.assertIn({'indoor': 'corridor', 'level': '0', 'name': 'corridor'}, tags)
                self.assertIn({'indoor': 'room', 'level': '0', 'name': 'room'}, tags)
                self.assertIn({'amenity': 'toilets', 'level': '0', 'name': 'restroom'}, tags)
                self.assertIn({'amenity': 'cafe', 'level': '0', 'name': 'Coffee'}, tags)
                self.assertIn({'aeroway': 'gate', 'level': '0', 'name': 'A1', 'ref': 'A1'}, tags)
                self.assertIn({'building': 'yes', 'aeroway': 'terminal'}, tags)
                for element in elements:
                    if element['type'] == 'way':
                        self.assertEqual(element['geometry'][0], element['geometry'][-1])
                        self.assertEqual(len(element['geometry']), 5)
                self.assertEqual([p.name for p in out.iterdir()], ['indoor_6666_-12167.json'])
                self.assertEqual(json.loads(next(out.iterdir()).read_text()), data)
            self.assertEqual(*outputs)

    def test_multipolygon_and_categories(self):
        data = self.fixture()
        data['unit'] = [feature('multi', {'category': 'escalator', 'level_id': 'l'},
                               {'type': 'MultiPolygon', 'coordinates': [[RING], [RING]]})]
        elements = converter.convert(data)['elements']
        steps = [e for e in elements if e['tags'].get('highway') == 'steps']
        self.assertEqual(len(steps), 2)
        self.assertTrue(all(e['tags']['conveying'] == 'yes' for e in steps))
        self.assertEqual(converter.category_tags('restroom.female'),
                         {'amenity': 'toilets', 'female': 'yes'})
        self.assertEqual(converter.category_tags('unknown'), {})
        self.assertEqual(converter.localized({'es': 'Nombre'}), 'Nombre')
        self.assertEqual(list(converter.shapes({'type': 'Point', 'coordinates': [float('nan'), 0]})), [])
        self.assertEqual(list(converter.shapes({'type': 'LineString', 'coordinates': RING})), [])

    def test_invalid_ordinal(self):
        data = self.fixture()
        data['level'][0]['properties']['ordinal'] = '2ref=A4'
        self.assertTrue(any(e['tags'].get('level') == '2' for e in converter.convert(data)['elements']))
        data['level'][0]['properties']['ordinal'] = '2 or 3'
        self.assertFalse(any('indoor' in e['tags'] for e in converter.convert(data)['elements']))

    def test_centroid_and_missing_level(self):
        ring = list(converter.shapes(POLYGON))[0]
        lat, lon = converter.representative(ring)
        self.assertAlmostEqual(lat, 40.0011)
        self.assertAlmostEqual(lon, -73.0009)
        data = self.fixture()
        data['level'] = []
        self.assertTrue(all('level' not in e['tags'] for e in converter.convert(data)['elements']))


if __name__ == '__main__':
    unittest.main()
