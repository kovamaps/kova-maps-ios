"""python3 -m unittest supabase/imports/test_publish_indoor.py"""
import datetime, hashlib, json, pathlib, sys, unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import publish_indoor as p  # noqa: E402
p.sleep = lambda _: None

class Conflict(Exception):
    def __init__(self): self.response = {"Error": {"Code": "PreconditionFailed"}, "ResponseMetadata": {"HTTPStatusCode": 412}}

class Missing(Exception):
    def __init__(self, code="404"): self.response = {"Error": {"Code": code}}

class FakeR2:
    """Just enough of an S3 client: objects with md5 ETags, conditional PUTs, and a hook that runs
    before each listing (another publisher acting in the middle of this one)."""
    class exceptions: ClientError = Missing
    def __init__(self):
        self.objects, self.before_list, self.after_list, self.before_get, self.before_index_put, self.gets = {}, [], [], [], [], 0
    clock = datetime.datetime.now(datetime.timezone.utc)
    @property
    def modified(self):
        if not hasattr(self, "_modified"): self._modified = {}
        return self._modified
    def etag(self, key): return hashlib.md5(self.objects[key]).hexdigest()
    def put(self, key, body): self.objects[key] = body
    def put_object(self, Bucket, Key, Body, IfMatch=None, IfNoneMatch=None, **_):
        if Key == p.INDEX and self.before_index_put: self.before_index_put.pop(0)()
        if IfMatch is not None and (Key not in self.objects or f'"{self.etag(Key)}"' != IfMatch): raise Conflict()
        if IfNoneMatch == "*" and Key in self.objects: raise Conflict()
        self.objects[Key] = Body
        self.modified[Key] = self.clock
    def delete_object(self, Bucket, Key): self.objects.pop(Key, None)
    def head_object(self, Bucket, Key):
        if Key not in self.objects: raise Missing()
        return {"ETag": f'"{self.etag(Key)}"', "LastModified": self.modified.get(Key, self.clock)}
    def get_object(self, Bucket, Key):
        self.gets += 1
        if self.before_get: self.before_get.pop(0)()
        body = self.objects[Key]
        return {"Body": type("B", (), {"read": lambda self: body})(), "ETag": f'"{self.etag(Key)}"'}
    def get_paginator(self, _):
        fake = self
        class Pages:
            def paginate(self, Bucket, Prefix):
                if fake.before_list: fake.before_list.pop(0)()
                pages = [{"Contents": [{"Key": k, "ETag": f'"{fake.etag(k)}"'} for k in sorted(fake.objects) if k.startswith(Prefix)]}]
                if fake.after_list: fake.after_list.pop(0)()
                return pages
        return Pages()

def cell(elements, landside=True): return json.dumps({"landside": landside, "elements": elements}).encode()

class WriteIndexTests(unittest.TestCase):
    def index(self, r2): return json.loads(r2.objects[p.INDEX])["cells"]

    def test_lists_every_cell_and_reads_only_unknown_bytes(self):
        r2 = FakeR2()
        mine, theirs = cell([{"id": 1}]), cell([])
        r2.put(p.PREFIX + "indoor_1_2.json", mine)
        r2.put(p.PREFIX + "indoor_3_-4.json", theirs)
        self.assertEqual(p.write_index(r2, "b", {hashlib.md5(mine).hexdigest(): (True, True)}), 2)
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

    def test_bytes_read_back_are_remembered_under_their_own_etag(self):
        r2 = FakeR2()
        old, new = cell([{"id": 1}]), cell([])
        r2.put(p.PREFIX + "indoor_1_1.json", old)
        r2.put(p.PREFIX + "indoor_2_2.json", old)
        # After the listing, another run replaces 1_1 with an empty cell: the GET reads its bytes.
        r2.before_get = [lambda: r2.put(p.PREFIX + "indoor_1_1.json", new)]
        known = {}
        p.write_index(r2, "b", known)
        self.assertEqual(known, {hashlib.md5(new).hexdigest(): (False, True), hashlib.md5(old).hexdigest(): (True, True)})
        self.assertEqual(self.index(r2), {"1_1": False, "2_2": True},
                         "2_2 still has the listed bytes: read for itself, not answered from 1_1's newer copy")

    def test_a_partial_cell_on_r2_is_left_out_of_the_list(self):
        r2 = FakeR2()
        r2.put(p.PREFIX + "indoor_1_1.json", cell([{"id": 1}]))
        r2.put(p.PREFIX + "indoor_2_2.json", json.dumps({"remark": "runtime error: timeout", "elements": [{"id": 2}]}).encode())
        self.assertEqual(p.write_index(r2, "b", {}), 1)
        self.assertEqual(self.index(r2), {"1_1": True})
        self.assertIsNone(p.has_elements(b'{"remark":"out of memory","elements":[]}'))
        self.assertFalse(p.has_elements(b'{"elements":[]}'))

    def test_a_run_restoring_the_same_list_still_counts_as_a_change(self):
        r2 = FakeR2()
        full, empty = cell([{"id": 1}]), cell([])
        r2.put(p.PREFIX + "indoor_1_1.json", full)
        p.write_index(r2, "b", {})
        # This run replaces 1_1 with an empty copy. Just before its conditional index write, another
        # run puts the full copy back and writes an index with the same cells as the one read.
        r2.put(p.PREFIX + "indoor_1_1.json", empty)
        def other_run():
            r2.put(p.PREFIX + "indoor_1_1.json", full)
            p.write_index(r2, "b", {hashlib.md5(full).hexdigest(): (True, True)})
        r2.before_index_put = [other_run]
        p.write_index(r2, "b", {hashlib.md5(empty).hexdigest(): (False, True)})
        self.assertEqual(self.index(r2), {"1_1": True}, "the conflict made this run list again")

    def test_empty_cells_built_without_the_airport_query_are_named(self):
        r2 = FakeR2()
        r2.put(p.PREFIX + "indoor_1_1.json", cell([], landside=False))
        r2.put(p.PREFIX + "indoor_2_2.json", cell([], landside=True))
        r2.put(p.PREFIX + "indoor_3_3.json", cell([{"id": 3}], landside=False))
        p.write_index(r2, "b", {})
        written = json.loads(r2.objects[p.INDEX])
        self.assertEqual(written["cells"], {"1_1": False, "2_2": False, "3_3": True})
        self.assertEqual(written["indoorOnly"], ["1_1"], "only empty indoor-only cells: a full one says so itself")

    def test_a_cell_filled_after_the_listing_is_not_called_empty(self):
        r2 = FakeR2()
        empty, full = cell([]), cell([{"id": 1}])
        r2.put(p.PREFIX + "indoor_1_1.json", empty)
        # Right after this run lists R2, another publish uploads 1_1 with content and stops before
        # writing its index (a partial publish): the index ETag is unchanged.
        r2.after_list = [lambda: r2.put(p.PREFIX + "indoor_1_1.json", full)]
        p.write_index(r2, "b", {hashlib.md5(empty).hexdigest(): (False, True)})
        self.assertEqual(self.index(r2), {"1_1": True}, "listed again: 1_1 isn't called empty")

    def test_an_empty_cell_deleted_after_the_listing_is_listed_again(self):
        r2 = FakeR2()
        empty = cell([])
        r2.put(p.PREFIX + "indoor_1_1.json", empty)
        r2.put(p.PREFIX + "indoor_2_2.json", cell([{"id": 2}]))
        r2.after_list = [lambda: r2.objects.pop(p.PREFIX + "indoor_1_1.json")]
        p.write_index(r2, "b", {hashlib.md5(empty).hexdigest(): (False, True)})
        self.assertEqual(self.index(r2), {"2_2": True})

    def test_a_head_error_other_than_404_is_raised(self):
        r2 = FakeR2()
        r2.put(p.PREFIX + "indoor_1_1.json", cell([]))
        real_head = r2.head_object
        def head(Bucket, Key):
            if Key != p.INDEX: raise Missing("403")
            return real_head(Bucket, Key)
        r2.head_object = head
        with self.assertRaises(Missing): p.write_index(r2, "b", {})

    def cells_dir(self, cells):
        import tempfile
        d = tempfile.TemporaryDirectory(); self.addCleanup(d.cleanup)
        for name, body in cells.items(): (pathlib.Path(d.name) / name).write_bytes(body)
        old = p.SRC; p.SRC = pathlib.Path(d.name); self.addCleanup(lambda: setattr(p, "SRC", old))

    def test_a_publish_runs_under_the_lock_and_releases_it(self):
        r2 = FakeR2()
        self.cells_dir({"indoor_1_1.json": cell([{"id": 1}]), "indoor_2_2.json": cell([])})
        self.assertEqual(p.publish(r2, "b"), 2)
        self.assertNotIn(p.LOCK, r2.objects, "released")
        self.assertEqual(self.index(r2), {"1_1": True, "2_2": False})

    def test_a_second_publish_cannot_mark_the_firsts_upload_empty(self):
        # Sol's race: run A checks its empty cells, then run B uploads a filled copy of one of
        # them before A writes the index. Under the lock, B can't start until A is done.
        r2 = FakeR2()
        r2.put(p.PREFIX + "indoor_1_1.json", cell([]))
        self.cells_dir({"indoor_1_1.json": cell([])})
        def other_run():
            with self.assertRaises(SystemExit) as stop: p.acquire_lock(r2, "b")
            self.assertIn("holds the lock", str(stop.exception))
        r2.before_index_put = [other_run]
        p.publish(r2, "b")
        self.assertEqual(self.index(r2), {"1_1": False})
        # Once A is done, B runs and lists its filled cell.
        self.cells_dir({"indoor_1_1.json": cell([{"id": 1}])})
        p.publish(r2, "b")
        self.assertEqual(self.index(r2), {"1_1": True})

    def test_a_stale_lock_is_taken_over_and_a_fresh_one_is_not(self):
        r2 = FakeR2()
        r2.put(p.LOCK, b'{"token":"dead"}')
        later = FakeR2.clock + datetime.timedelta(seconds=p.LOCK_STALE + 1)
        token = p.acquire_lock(r2, "b", now=later)
        self.assertIn(token.encode(), r2.objects[p.LOCK])
        with self.assertRaises(SystemExit): p.acquire_lock(r2, "b", now=FakeR2.clock)
        p.release_lock(r2, "b", "someone-else")
        self.assertIn(p.LOCK, r2.objects, "only the holder releases it")
        p.release_lock(r2, "b", token)
        self.assertNotIn(p.LOCK, r2.objects)

    def test_a_lock_put_whose_response_was_lost_is_still_this_runs(self):
        r2 = FakeR2()
        real = r2.put_object
        def lossy(**kw):
            if kw["Key"] == p.LOCK and kw.get("IfNoneMatch") == "*" and p.LOCK not in r2.objects:
                real(**kw); raise Conflict()   # landed, but the response was lost and the retry 412'd
            return real(**kw)
        r2.put_object = lambda **kw: lossy(**kw)
        token = p.acquire_lock(r2, "b")
        self.assertIn(token.encode(), r2.objects[p.LOCK])

    def test_a_run_that_lost_its_lock_does_not_write_the_index(self):
        r2 = FakeR2()
        self.cells_dir({"indoor_1_1.json": cell([])})
        real = r2.put_object
        def put(**kw):
            real(**kw)
            if kw["Key"].endswith("indoor_1_1.json"): r2.objects[p.LOCK] = b'{"token":"other"}'
        r2.put_object = lambda **kw: put(**kw)
        with self.assertRaises(SystemExit) as stop: p.publish(r2, "b")
        self.assertIn("lost the publish lock", str(stop.exception))
        self.assertNotIn(p.INDEX, r2.objects)
        self.assertEqual(r2.objects[p.LOCK], b'{"token":"other"}', "the other run's lock is left")

    def test_each_file_is_read_once(self):
        r2 = FakeR2()
        self.cells_dir({"indoor_1_1.json": cell([{"id": 1}])})
        reads = []
        real = pathlib.Path.read_bytes
        def counting(self_path): reads.append(self_path.name); return real(self_path)
        pathlib.Path.read_bytes = counting
        try: p.publish(r2, "b")
        finally: pathlib.Path.read_bytes = real
        self.assertEqual(reads, ["indoor_1_1.json"])

    def test_gives_up_when_the_index_keeps_changing(self):
        r2 = FakeR2()
        r2.put(p.PREFIX + "indoor_1_1.json", cell([]))
        r2.put(p.INDEX, b"{}")
        r2.before_list = [lambda n=n: r2.put(p.INDEX, f"{n}".encode()) for n in range(p.ATTEMPTS)]
        with self.assertRaises(SystemExit): p.write_index(r2, "b", {})

if __name__ == "__main__":
    unittest.main()
