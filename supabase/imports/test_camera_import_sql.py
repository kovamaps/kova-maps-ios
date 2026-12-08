"""The import session recipe run for real: a throwaway local Postgres (initdb in a temp dir),
camera_import_session.sql and camera_import_teardown.sql as written, and cameras_import.upload()
going through psql as the importer role. Skipped when no local Postgres is installed.

    python3 -m unittest supabase/imports/test_camera_import_sql.py
"""
import datetime, hashlib, os, shutil, socket, subprocess, sys, tempfile, threading, unittest
from unittest import mock

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import cameras_import as ci  # noqa: E402

TOKEN = "t0ken-for-tests"
PASSWORD = "importer-password"
SUPER = "super-password"


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


@unittest.skipUnless(shutil.which("initdb") and shutil.which("pg_ctl") and shutil.which("psql"),
                     "no local Postgres")
class ImportSession(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dir = tempfile.mkdtemp(prefix="kova-pg-")
        data, pw = os.path.join(cls.dir, "data"), os.path.join(cls.dir, "pw")
        with open(pw, "w") as f:
            f.write(SUPER)
        subprocess.run(["initdb", "-D", data, "-U", "postgres", "-A", "scram-sha-256", "--pwfile", pw,
                        "--no-sync"], check=True, capture_output=True)
        cls.port = free_port()
        subprocess.run(["pg_ctl", "-D", data, "-l", os.path.join(cls.dir, "log"), "-w", "start", "-o",
                        f"-p {cls.port} -c unix_socket_directories='' -c listen_addresses='127.0.0.1' -c fsync=off"],
                       check=True, capture_output=True)
        cls.data = data
        cls.sql("""create role anon nologin; create role authenticated nologin;
                   create schema extensions; create extension pgcrypto schema extensions;
                   create function public.disabled_regions(text) returns text[] language sql
                     as $$ select '{}'::text[] $$;""")
        cls.sql(file=os.path.join(HERE, "enforcement_cameras.sql"))

    @classmethod
    def tearDownClass(cls):
        subprocess.run(["pg_ctl", "-D", cls.data, "-m", "immediate", "stop"], capture_output=True)
        shutil.rmtree(cls.dir, ignore_errors=True)

    @classmethod
    def sql(cls, text=None, file=None, user="postgres", password=SUPER, variables=(), check=True):
        cmd = ["psql", "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-h", "127.0.0.1", "-p", str(cls.port),
               "-U", user, "-d", "postgres"]
        for v in variables:
            cmd += ["-v", v]
        cmd += ["-f", file] if file else ["-c", text]
        out = subprocess.run(cmd, env=dict(os.environ, PGPASSWORD=password), capture_output=True, text=True)
        if check and out.returncode:
            raise AssertionError(out.stderr)
        return out

    def open_session(self, valid_until=None):
        valid_until = valid_until or (datetime.datetime.now(datetime.timezone.utc)
                                      + datetime.timedelta(hours=1)).isoformat()
        self.sql(file=os.path.join(HERE, "camera_import_session.sql"), variables=[
            f"password={PASSWORD}", f"token_sha={hashlib.sha256(TOKEN.encode()).hexdigest()}",
            f"valid_until={valid_until}"])

    def setUp(self):
        self.sql("delete from public.enforcement_cameras")
        self.open_session()
        self.env = mock.patch.dict(os.environ, {
            "KOVA_IMPORT_DSN": f"host=127.0.0.1 port={self.port} dbname=postgres user=kova_camera_importer",
            "KOVA_IMPORT_PASSWORD": PASSWORD, "KOVA_IMPORT_TOKEN": TOKEN})
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.sql(file=os.path.join(HERE, "camera_import_teardown.sql"))

    def importer(self, text, check=False):
        return self.sql(text, user="kova_camera_importer", password=PASSWORD, check=check)

    def live(self, source="dc_ddot"):
        out = self.sql(f"select coalesce(string_agg(id, ',' order by id), '') from public.enforcement_cameras "
                       f"where source = '{source}'").stdout.strip()
        return out.split(",") if out else []

    @staticmethod
    def rows(n, source="dc_ddot", tag="a", kind="speed"):
        return [{"id": f"{source}:{tag}{i}", "source": source, "kind": kind, "lat": 38.9 + i * 1e-5,
                 "lon": -77.0, "travel_bearing": None, "mph": None, "name": None} for i in range(n)]

    def test_upload_through_psql_keeps_secrets_out_of_argv(self):
        seen = []
        real = subprocess.run

        def spy(cmd, *a, **k):
            seen.append(cmd)
            return real(cmd, *a, **k)
        with mock.patch("subprocess.run", side_effect=spy):
            self.assertEqual(ci.upload(self.rows(1200)), ("dc_ddot", 1200))
        self.assertEqual(len(self.live()), 1200)
        for cmd in seen:
            self.assertFalse(any(TOKEN in part or PASSWORD in part for part in cmd), cmd)

    def test_token_rejected(self):
        for token in ("null", "'wrong'"):
            out = self.importer(f"select kova_import.live_count({token}, 'dc_ddot')")
            self.assertIn("refused", out.stderr)

    def test_app_roles_and_importer_cannot_reach_tables(self):
        for role in ("anon", "authenticated"):
            out = self.sql(f"set role {role}; select kova_import.live_count('{TOKEN}', 'dc_ddot')", check=False)
            self.assertIn("permission denied", out.stderr)
            out = self.sql(f"set role {role}; select count(*) from kova_import.camera_stage", check=False)
            self.assertIn("permission denied", out.stderr)
        self.assertIn("permission denied", self.importer("delete from public.enforcement_cameras").stderr)
        self.assertIn("permission denied", self.importer("select * from kova_import.session").stderr)

    def test_mixed_sources_and_import_bound_to_one_source(self):
        imp = "00000000-0000-0000-0000-00000000000a"
        stage = lambda source, rows: self.importer(  # noqa: E731
            f"select kova_import.stage('{TOKEN}', '{imp}', '{source}', {ci._literal(rows)})")
        self.assertIn("another source", stage("dc_ddot", self.rows(1, source="fl_tampa")).stderr)
        self.assertEqual(stage("dc_ddot", self.rows(2)).returncode, 0)
        self.assertIn("belongs to dc_ddot", stage("fl_tampa", self.rows(1, source="fl_tampa")).stderr)
        out = self.importer(f"select kova_import.publish('{TOKEN}', '{imp}', 'fl_tampa', 2, false)")
        self.assertIn("belongs to dc_ddot", out.stderr)
        self.assertEqual(self.live(), [])

    def test_retries_are_idempotent(self):
        imp = "00000000-0000-0000-0000-00000000000b"
        batch = f"select kova_import.stage('{TOKEN}', '{imp}', 'dc_ddot', {ci._literal(self.rows(3))})"
        self.assertEqual(self.importer(batch, check=True).stdout.strip(), "3")
        self.assertEqual(self.importer(batch, check=True).stdout.strip(), "3")   # re-sent batch
        pub = f"select kova_import.publish('{TOKEN}', '{imp}', 'dc_ddot', 3, false)"
        self.assertEqual(self.importer(pub, check=True).stdout.strip(), "3")
        self.sql("delete from public.enforcement_cameras where id = 'dc_ddot:a0'")
        self.assertEqual(self.importer(pub, check=True).stdout.strip(), "3")      # retried publish
        self.assertEqual(len(self.live()), 2)                                      # did not run again
        self.assertIn("already published", self.importer(batch).stderr)

    def test_failed_publish_rolls_back(self):
        ci.upload(self.rows(5))
        before = self.live()
        bad = self.rows(5, tag="b")
        bad[3]["kind"] = "bogus"                     # fails the table's kind check at insert
        with self.assertRaises(ci.ImportFailed):
            ci.upload(bad, attempts=1)
        self.assertEqual(self.live(), before)

    def test_shrink_and_count_guards(self):
        ci.upload(self.rows(20))
        with self.assertRaises(ci.ImportFailed):
            ci.upload(self.rows(10, tag="c"))
        self.assertEqual(len(self.live()), 20)
        imp = "00000000-0000-0000-0000-00000000000c"
        self.importer(f"select kova_import.stage('{TOKEN}', '{imp}', 'dc_ddot', {ci._literal(self.rows(10, tag='d'))})",
                      check=True)
        pub = lambda n, allow: self.importer(  # noqa: E731
            f"select kova_import.publish('{TOKEN}', '{imp}', 'dc_ddot', {n}, {allow})")
        self.assertIn("staged 10, expected 11", pub(11, "false").stderr)       # count checked in SQL
        self.assertIn("would replace", pub(10, "false").stderr)                # shrink checked in SQL
        self.assertEqual(len(self.live()), 20)
        self.assertEqual(pub(10, "true").stdout.strip(), "10")

    def test_concurrent_uploads_never_mix(self):
        errors = []

        def go(tag):
            try:
                ci.upload(self.rows(300, tag=tag), allow_shrink=True)
            except Exception as e:  # noqa: BLE001
                errors.append(e)
        threads = [threading.Thread(target=go, args=(t,)) for t in ("x", "y")]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(errors, [])
        live = self.live()
        self.assertEqual(len(live), 300)
        self.assertEqual(len({i.split(":")[1][0] for i in live}), 1)   # all x or all y

    def test_teardown_cleans_up_and_expiry_locks_out(self):
        self.sql(file=os.path.join(HERE, "camera_import_teardown.sql"))
        out = self.sql(file=os.path.join(HERE, "camera_import_teardown.sql")).stdout   # twice is fine
        self.assertEqual(out.strip().splitlines()[-1], "0")
        self.open_session(valid_until="2000-01-01T00:00:00Z")
        out = self.importer("select 1")
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("authentication failed", out.stderr)


if __name__ == "__main__":
    unittest.main()
