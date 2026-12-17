import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from venue_submission import stage
import test_imdf_to_indoor as fixtures


class VenueSubmissionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / 'venue.zip'
        self.data = fixtures.ConverterTests().fixture()
        self.rights = dict(venue='Mall', city='City', publisher='Owner', attribution='Owner',
                           evidence='Signed release', license='CC0-1.0')

    def package(self):
        with zipfile.ZipFile(self.path, 'w') as archive:
            for name, rows in self.data.items():
                archive.writestr(name + '.geojson', json.dumps(dict(type='FeatureCollection', features=rows)))
        self.rights['sha256'] = hashlib.sha256(self.path.read_bytes()).hexdigest()

    def test_stage(self):
        self.package()
        self.assertEqual(stage(self.path, self.rights)['counts']['occupant'], 1)

    def test_dangling_store(self):
        self.data['occupant'][0]['properties']['anchor_id'] = 'unknown'
        self.package()
        with self.assertRaisesRegex(ValueError, 'unresolved anchor'):
            stage(self.path, self.rights)

    def test_rights(self):
        self.package()
        for change in [dict(license='Unknown'), dict(attribution=''), dict(sha256='old')]:
            with self.assertRaises(ValueError):
                stage(self.path, {**self.rights, **change})

    def test_properties_must_be_an_object(self):
        original = self.data['occupant'][0]
        for broken in [{k: v for k, v in original.items() if k != 'properties'},
                       {**original, 'properties': None}, {**original, 'properties': ['cafe']}]:
            self.data['occupant'][0] = broken
            self.package()
            with self.assertRaisesRegex(ValueError, 'properties must be an object'):
                stage(self.path, self.rights)
