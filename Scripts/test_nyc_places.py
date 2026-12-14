import unittest

from nyc_places import fields, phone, website


class PlaceTests(unittest.TestCase):
    def test_contacts(self):
        for value in ("javascript:alert(1)", "https://a@bad.com", "https://127.0.0.1",
                      "https://bad host.com", "https://[", "https://bad.com/%xx", "file:///tmp"):
            self.assertIsNone(website(value))
        self.assertEqual(website("https://example.org/path"), "https://example.org/path")
        self.assertEqual(phone("(718) 555-1234"), "+17185551234")
        for value in ("911", "+1 718 555 1234;123", "tel:123456", "555-1234"):
            self.assertIsNone(phone(value))

    def test_missing_private_and_closed(self):
        tags = dict(name="Cafe", amenity="cafe", wheelchair="unsure", **{"addr:street": "Hidden"})
        self.assertEqual(fields(tags), ("Cafe", "cafe", None, None, None, None))
        for extra in (dict(access="private"), dict(disused="yes"), dict(name=""), dict(amenity="house")):
            self.assertIsNone(fields({**tags, **extra}))
        self.assertEqual(fields(dict(tags, wheelchair="no"))[-1], "no")
