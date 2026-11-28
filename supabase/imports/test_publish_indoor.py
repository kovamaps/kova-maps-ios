"""python3 -m unittest supabase/imports/test_publish_indoor.py"""
import hashlib, json, pathlib, sys, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import publish_indoor as p  # noqa: E402

class Conflict(Exception):
    def __init__(self): self.response = {"Error": {"Code": "PreconditionFailed"}, "ResponseMetadata": {"HTTPStatusCode": 412}}

class Missing(Exception):
    def __init__(self): self.response = {"Error": {"Code": "404"}}

class FakeR2:
    """Just enough of an S3 client: objects with md5 ETags, conditional PUTs, and a hook that runs
    before each listing (another publisher acting in the middle of this one)."""
    class exceptions: ClientError = Missing
    def __init__(self): self.objects, self.before_list, self.gets = {}, [], 0
    def etag(self, key): return hashlib.md5(self.objects[key]).hexdigest()
    def put(self, key, body): self.objects[key] = body
    def put_object(self, Bucket, Key, Body, IfMatch=None, IfNoneMatch=None, **_):
        if IfMatch is not None and (Key not in self.objects or self.etag(Key) != IfMatch): raise Conflict()
        if IfNoneMatch == "*" and Key in self.objects: raise Conflict()
        self.objects[Key] = Body
    def head_object(self, Bucket, Key):
        if Key not in self.objects: raise Missing()
        return {"ETag": f'"{self.etag(Key)}"'}
    def get_object(self, Bucket, Key):
        self.gets += 1
        body = self.objects[Key]
        return {"Body": type("B", (), {"read": lambda self: body})()}
    def get_paginator(self, _):
        fake = self
        class Pages:
            def paginate(self, Bucket, Prefix):
                if fake.before_list: fake.before_list.pop(0)()
                return [{"Contents": [{"Key": k, "ETag": f'"{fake.etag(k)}"'} for k in sorted(fake.objects) if k.startswith(Prefix)]}]
        return Pages()

def cell(elements): return json.dumps({"elements": elements}).encode()

class WriteIndexTests(unittest.TestCase):
    def index(self, r2): return json.loads(r2.objects[p.INDEX])["cells"]

    def test_lists_every_cell_and_reads_only_unknown_bytes(self):
        r2 = FakeR2()
        mine, theirs = cell([{"id": 1}]), cell([])
        r2.put(p.PREFIX + "indoor_1_2.json", mine)
        r2.put(p.PREFIX + "indoor_3_-4.json", theirs)
        self.assertEqual(p.write_index(r2, "b", {hashlib.md5(mine).hexdigest(): True}), 2)
        self.assertEqual(self.index(r2), {"1_2": True, "3_-4": False})
        self.assertEqual(r2.gets, 1, "only the cell whose bytes this run doesn't know is read back")

    def test_a_publish_in_between_is_not_lost(self):
        r2 = FakeR2()
        r2.put(p.PREFIX + "indoor_1_1.json", cell([{"id": 1}]))
        # Between this run's read of index.json and its write, another run uploads a cell, changes
        # one this run listed, and writes its own index.
        def other_run():
            r2.put(p.PREFIX + "indoor_2_2.json", cell([{"id": 2}]))
            r2.put(p.PREFIX + "indoor_1_1.json", cell([]))
            r2.put_object("b", p.INDEX, json.dumps({"version": 1, "cells": {"1_1": False, "2_2": True}}).encode())
        r2.before_list = [other_run]
        p.write_index(r2, "b", {})
        self.assertEqual(self.index(r2), {"1_1": False, "2_2": True}, "this run listed again and saw both changes")

    def test_gives_up_when_the_index_keeps_changing(self):
        r2 = FakeR2()
        r2.put(p.PREFIX + "indoor_1_1.json", cell([]))
        r2.put(p.INDEX, b"{}")
        r2.before_list = [lambda n=n: r2.put(p.INDEX, f"{n}".encode()) for n in range(p.ATTEMPTS)]
        with self.assertRaises(SystemExit): p.write_index(r2, "b", {})

if __name__ == "__main__":
    unittest.main()
