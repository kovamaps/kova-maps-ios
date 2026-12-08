"""Two publishers can't run on one prefix at once: python3 supabase/imports/test_publish_indoor.py"""
import pathlib, sys, unittest
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from botocore.exceptions import ClientError
import publish_indoor as pub

class FakeR2:
    """Just enough of S3 for the lock: a conditional put, get and delete."""
    def __init__(self): self.objects = {}
    def put_object(self, Bucket, Key, Body, IfNoneMatch=None, **_):
        if IfNoneMatch == "*" and Key in self.objects:
            raise ClientError({"Error": {"Code": "PreconditionFailed"}, "ResponseMetadata": {"HTTPStatusCode": 412}}, "PutObject")
        self.objects[Key] = Body
    def get_object(self, Bucket, Key):
        if Key not in self.objects:
            raise ClientError({"Error": {"Code": "NoSuchKey"}, "ResponseMetadata": {"HTTPStatusCode": 404}}, "GetObject")
        body = self.objects[Key]
        return {"Body": type("B", (), {"read": lambda self: body})()}
    def delete_object(self, Bucket, Key): self.objects.pop(Key, None)

class LockTests(unittest.TestCase):
    def test_second_publisher_is_refused_until_the_first_releases(self):
        r2 = FakeR2()
        pub.acquire_lock(r2, "b", "first")
        with self.assertRaises(pub.Locked): pub.acquire_lock(r2, "b", "second")
        pub.release_lock(r2, "b", "second")   # not its lock: kept
        self.assertIn(pub.LOCK, r2.objects)
        pub.release_lock(r2, "b", "first")
        pub.acquire_lock(r2, "b", "second")
        self.assertIn(b'"second"', r2.objects[pub.LOCK])

if __name__ == "__main__":
    unittest.main()
