"""SQL tests for enforcement_cameras.sql and the import session (camera_import_session.sql and
camera_import_session_end.sql), against a throwaway local Postgres started in a temporary
directory. They fail when Postgres is not installed (brew install postgresql@17); a CI job or
machine without it must install it or set KOVA_SKIP_SQL_TESTS=1, which skips them and says so.

    python3 -m unittest supabase/imports/test_cameras_import_sql.py
"""
import glob, hashlib, io, json, os, re, secrets, shutil, socket, subprocess, sys, tempfile, unittest
from unittest import mock

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import cameras_import as ci  # noqa: E402


def text(name):
    with open(os.path.join(HERE, name)) as f:
        return f.read()


def pg_bin(name):
    found = shutil.which(name) or sorted(glob.glob(f"/opt/homebrew/opt/postgresql@*/bin/{name}"))[-1:]
    return (found if isinstance(found, str) else found[0]) if found else None


INITDB, PG_CTL, PSQL = pg_bin("initdb"), pg_bin("pg_ctl"), pg_bin("psql")


def server_locale():
    """en_US.UTF-8 where the system has it, else C.UTF-8 (the collation the tests need is ICU's)."""
    import locale
    saved = locale.setlocale(locale.LC_ALL)
    try:
        locale.setlocale(locale.LC_ALL, "en_US.UTF-8")
        return "en_US.UTF-8"
    except locale.Error:
        return "C.UTF-8"
    finally:
        locale.setlocale(locale.LC_ALL, saved)

# What Supabase has and the local server lacks: the API roles, with Supabase's default grants on
# new public tables and service_role's BYPASSRLS, and Tower's per-source switch read by
# cameras_in_box. (The session needs no extension: it hashes with the built-in sha256.)
SUPABASE_STUBS = """
create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
create table public.disabled (kind text, region text);
create function public.disabled_regions(p_kind text) returns text[] language sql stable as
  $$ select coalesce(array_agg(region), '{}') from public.disabled where kind = p_kind $$;
"""


NOTHING_SEEN = hashlib.sha256(b"").hexdigest()     # the snapshot (p_seen) of a source with no live rows


def fetched(n=0):
    """A download time for stage: now plus 5n seconds (the server refuses more than a minute
    ahead), so later calls in a test can be later downloads."""
    import datetime
    return (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=5 * n)).isoformat()


def soon(hours=2):
    """A login expiry the session accepts (at most 24 hours ahead), in the recipe's form."""
    import datetime
    t = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=hours)
    return t.strftime("%Y-%m-%dT%H:%MZ")


def row(i, lat=38.9, lon=-77.0, source="dc_ddot", bearing=None):
    return {"id": f"{source}:{i}", "source": source, "kind": "speed", "lat": lat + i * 1e-3, "lon": lon,
            "travel_bearing": bearing, "mph": 25, "name": f"Camera {i}"}


# Without Postgres these tests fail, so a run that checked nothing cannot pass for one that did;
# KOVA_SKIP_SQL_TESTS=1 skips them, saying so.
SKIP_SQL = os.environ.get("KOVA_SKIP_SQL_TESTS") == "1"


@unittest.skipIf(SKIP_SQL, "SQL TESTS SKIPPED (KOVA_SKIP_SQL_TESTS=1): the import session was not checked")
class ImportSession(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not (INITDB and PG_CTL and PSQL):
            raise AssertionError("Postgres is not installed (brew install postgresql@17), so the SQL tests "
                                 "cannot run; set KOVA_SKIP_SQL_TESTS=1 to skip them knowingly")
        cls.dir = tempfile.mkdtemp(prefix="kcpg-", dir="/tmp")   # short: a socket path is at most 103 bytes
        data = os.path.join(cls.dir, "data")
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            cls.port = s.getsockname()[1]
        # ICU en-US, as a hosted database may be: it sorts "x:abb" before "x:ab-c" and "x:a" before
        # "x:B", unlike byte order, so the removal digest must not depend on the default collation.
        subprocess.run([INITDB, "-D", data, "-U", "postgres", "--auth-local=trust", "--auth-host=scram-sha-256",
                        "--locale-provider=icu", "--icu-locale=en-US", f"--locale={server_locale()}"],
                       check=True, capture_output=True)
        # A shell with no locale set makes the postmaster refuse to start ("became multithreaded").
        env = {**os.environ, "LC_ALL": server_locale()}
        subprocess.run([PG_CTL, "-D", data, "-l", os.path.join(cls.dir, "log"), "-w", "-o",
                        f"-p {cls.port} -k {cls.dir} -c listen_addresses=127.0.0.1", "start"],
                       capture_output=True, env=env)
        if not os.path.exists(os.path.join(data, "postmaster.pid")):
            raise AssertionError(open(os.path.join(cls.dir, "log")).read()[-2000:])
        cls.admin(SUPABASE_STUBS)
        cls.admin(text("enforcement_cameras.sql"))

    @classmethod
    def tearDownClass(cls):
        subprocess.run([PG_CTL, "-D", os.path.join(cls.dir, "data"), "-m", "immediate", "stop"], capture_output=True)
        shutil.rmtree(cls.dir, ignore_errors=True)

    @classmethod
    def admin(cls, sql, check=True):
        """Runs SQL as postgres over the socket; returns the CompletedProcess."""
        out = subprocess.run([PSQL, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-h", cls.dir, "-p", str(cls.port),
                              "-U", "postgres", "postgres"], input=sql, capture_output=True, text=True)
        if check and out.returncode:
            raise AssertionError(out.stderr)
        return out

    def setUp(self):
        self.token = secrets.token_urlsafe(32)
        self.password = secrets.token_urlsafe(24)
        self.start_session(self.token, self.password, soon())
        self.admin("delete from public.enforcement_cameras; delete from public.disabled;")
        self.env = mock.patch.dict(os.environ, {
            "KOVA_IMPORT_DSN": f"postgresql://kova_camera_importer:{self.password}@127.0.0.1:{self.port}/postgres",
            "KOVA_IMPORT_TOKEN": self.token})
        self.env.start()
        os.environ.pop("KOVA_CAMERA_SOURCE_CACHE", None)

    def tearDown(self):
        self.env.stop()
        out = self.admin(self.end_sql())
        self.assertEqual(out.stdout.split(), ["0", "0"])

    @staticmethod
    def header(token, verifier, valid_until):
        """The four variables, as the recipe in camera_import_session.sql sends them."""
        return (f"\\set token_sha256 '{hashlib.sha256(token.encode()).hexdigest()}'\n"
                f"\\set verifier '{verifier}'\n\\set valid_until '{valid_until}'\n"
                f"\\set sources 'dc_ddot,va_arlington'\n")

    def end_sql(self, token=None):
        """camera_import_session_end.sql as the recipe sends it, naming this test's session."""
        return (f"\\set token_sha256 '{hashlib.sha256((token or self.token).encode()).hexdigest()}'\n"
                + text("camera_import_session_end.sql"))

    def start_session(self, token, password, valid_until):
        self.admin(self.header(token, ci.scram_verifier(password), valid_until) + text("camera_import_session.sql"))

    def live(self, source="dc_ddot"):
        return self.admin(f"select coalesce(string_agg(id, ',' order by id), '') from public.enforcement_cameras "
                          f"where source = '{source}'").stdout.strip()

    def test_upload_end_to_end_and_replace(self):
        self.assertEqual(self.seed([row(i) for i in range(3)]), ("dc_ddot", 3))
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2")
        self.assertEqual(ci.upload([row(i) for i in range(1, 4)], approved=self.approval(["dc_ddot:0"], [row(i) for i in range(1, 4)])),
                         ("dc_ddot", 3))
        self.assertEqual(self.live(), "dc_ddot:1,dc_ddot:2,dc_ddot:3")
        got = json.loads(self.admin("select cameras_in_box(38, -78, 40, -76)::text").stdout)
        self.assertEqual(sorted((c["id"], c["mph"]) for c in got), [("dc_ddot:1", 25), ("dc_ddot:2", 25), ("dc_ddot:3", 25)])
        self.admin("insert into public.disabled values ('camera_sources', 'dc_ddot')")   # Tower's switch
        self.assertEqual(self.admin("select cameras_in_box(38, -78, 40, -76)::text").stdout.strip(), "[]")

    def test_upload_in_several_batches(self):
        rows = [dict(row(0), id=f"dc_ddot:{i}", lat=38.8 + i * 1e-4, travel_bearing=float(i % 360))
                for i in range(1200)]   # 11 m apart, each its own direction, so none merge
        self.assertEqual(self.seed(rows), ("dc_ddot", 1200))
        self.assertEqual(self.admin("select count(*) from public.enforcement_cameras").stdout.strip(), "1200")

    def test_shrink_guard_on_the_server(self):
        self.seed([row(i) for i in range(10)])
        imp = "00000000-0000-0000-0000-000000000001"       # downloaded after the upload above
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(6)}', {ci._literal([row(1)])});")
        gone = ci._literal([f"dc_ddot:{i}" for i in range(10) if i != 1])
        digest = self.approval([f"dc_ddot:{i}" for i in range(10) if i != 1])
        snap = self.snap()
        with self.assertRaisesRegex(ci.ImportFailed, "without approval"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, {gone}, null, '[]', '{snap}');")
        with self.assertRaisesRegex(ci.ImportFailed, "not this publish's digest"):     # another set's digest
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, {gone}, "
                          f"'{self.approval(['dc_ddot:0'])}', '[]', '{snap}');")
        with self.assertRaisesRegex(ci.ImportFailed, "live rows changed"):    # not the reported set
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, '[]', '{digest}', '[]', '{snap}');")
        with self.assertRaisesRegex(ci.ImportFailed, "edited since"):          # p_seen binds what was read
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, {gone}, '{digest}', '[]', "
                          f"'{NOTHING_SEEN}');")
        self.assertEqual(len(self.live().split(",")), 10)
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, {gone}, "
                                       f"'{digest}', '[]', '{snap}');"), "1")   # the database's digest matches the client's
        self.assertEqual(self.live(), "dc_ddot:1")

    def importer(self, sql, token=None):
        # The tests' shorthand :'token' names the token in the call, never inside a row literal.
        sql = re.sub(r"(\$(rows\w*)\$.*?\$\2\$)|:'token'", lambda m: m.group(1) or ci.TOKEN, sql, flags=re.S)
        return ci.psql(sql, token or self.token)

    def seed(self, rows):
        """A first import of rows, approved as a whole (as every first import must be)."""
        return ci.upload(rows, approved=self.approval([], rows, rows[0]["source"]))

    def snap(self, source="dc_ddot"):
        """The live rows' snapshot as the importer reads it: the p_seen a publish now needs."""
        return json.loads(self.importer(f"select kova_import.live_rows(:'token', '{source}');"))["snapshot"]

    def approval(self, removed=(), rows=(), source="dc_ddot", unplaced=()):
        """The digest --plan would print for removing these live ids and publishing these rows
        (those added, changed or renamed count), from the database's own approval lines as they
        stand now."""
        live = {r["id"]: r["line"] for r in json.loads(self.importer(
            f"select kova_import.live_rows(:'token', '{source}');"))["cameras"]}
        lines = [("!" + live[i][1:]) if i in unplaced else live[i] for i in removed]
        if rows:
            got = json.loads(self.importer(f"select kova_import.changes(:'token', '{source}', {ci._literal(list(rows))}, '{self.snap(source)}');"))
            lines += [c["line"] for op in ("added", "changed", "renamed", "nudged") for c in got[op]]
        return ci.approval_digest(lines)

    def test_wrong_token_refused(self):
        with self.assertRaisesRegex(ci.ImportFailed, "refused"):
            self.importer("select kova_import.live_rows(:'token', 'dc_ddot');", token="x" * 32)

    def test_an_import_id_keeps_its_source(self):
        imp = "00000000-0000-0000-0000-000000000002"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([row(1)])});")
        other = [row(1, source="va_arlington")]
        with self.assertRaisesRegex(ci.ImportFailed, "is for dc_ddot"):
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'va_arlington', '2026-11-28T10:00Z', {ci._literal(other)});")
        with self.assertRaisesRegex(ci.ImportFailed, "is for dc_ddot"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'va_arlington', 1, '[]', null, '[]', '{NOTHING_SEEN}');")
        self.assertEqual(self.live("va_arlington"), "")

    def test_rows_of_another_source_refused(self):
        imp = "00000000-0000-0000-0000-000000000003"
        with self.assertRaisesRegex(ci.ImportFailed, "another source"):
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', "
                          f"{ci._literal([row(1), row(2, source='va_arlington')])});")

    def test_overlapping_imports_publish_only_their_own(self):
        a, b = "00000000-0000-0000-0000-00000000000a", "00000000-0000-0000-0000-00000000000b"
        self.importer(f"select kova_import.stage(:'token', '{a}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([row(1), row(2)])});")
        self.importer(f"select kova_import.stage(:'token', '{b}', 'va_arlington', '2026-11-28T10:00Z', "
                      f"{ci._literal([row(1, 38.88, -77.1, source='va_arlington')])});")
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{a}', 'dc_ddot', 2, '[]', "
                                       f"'{self.approval([], [row(1), row(2)])}', '[]', '{NOTHING_SEEN}');"), "2")
        self.assertEqual(self.live(), "dc_ddot:1,dc_ddot:2")
        self.assertEqual(self.live("va_arlington"), "")
        seen = self.approval([], [row(1, 38.88, -77.1, source='va_arlington')], 'va_arlington')
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{b}', 'va_arlington', 1, '[]', "
                                       f"'{seen}', '[]', '{NOTHING_SEEN}');"), "1")
        self.assertEqual(self.live("va_arlington"), "va_arlington:1")

    def test_count_mismatch_and_repeats_refused(self):
        imp = "00000000-0000-0000-0000-000000000004"
        with self.assertRaisesRegex(ci.ImportFailed, "repeated"):
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([row(1), row(1)])});")
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([row(1), row(2)])});")
        changed = dict(row(2), name="other")
        with self.assertRaisesRegex(ci.ImportFailed, "different content"):
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([changed])});")
        with self.assertRaisesRegex(ci.ImportFailed, "staged 2, expected 3"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 3, '[]', null, '[]', '{NOTHING_SEEN}');")
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 2, '[]', "
                                       f"'{self.approval([], [row(1), row(2)])}', '[]', '{NOTHING_SEEN}');"), "2")
        # publishing again is a no-op that returns the count; staging more is refused
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 2, '[]', null, '[]', '{NOTHING_SEEN}');"), "2")
        with self.assertRaisesRegex(ci.ImportFailed, "already published"):
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([row(3)])});")

    def test_out_of_range_point_refused(self):
        imp = "00000000-0000-0000-0000-000000000005"
        bad = dict(row(1), lat=91.0)
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([bad])});")
        with self.assertRaisesRegex(ci.ImportFailed, "out of range"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, '[]', null, '[]', '{NOTHING_SEEN}');")

    def test_api_roles_reach_nothing(self):
        self.seed([row(i) for i in range(3)])
        for role in ("anon", "authenticated", "service_role"):
            out = self.admin(f"set role {role}; select kova_import.live_rows('x', 'dc_ddot');", check=False)
            self.assertIn("permission denied", out.stderr)
        for role in ("anon", "authenticated"):                  # granted by default, but RLS has no policy
            self.assertEqual(self.admin(f"set role {role}; select count(*) from public.enforcement_cameras;")
                             .stdout.strip(), "0")
            out = self.admin(f"set role {role}; insert into public.enforcement_cameras (id, source, kind, lat, lon) "
                             "values ('x:1', 'x', 'speed', 0, 0);", check=False)
            self.assertIn("row-level security", out.stderr)
        # service_role bypasses RLS on Supabase, as on every table: it is the server-side key.
        self.assertEqual(self.admin("set role service_role; select count(*) from public.enforcement_cameras;")
                         .stdout.strip(), "3")
        out = self.admin("set role anon; select cameras_in_box(0, 0, 1, 1)::text;")
        self.assertEqual(out.stdout.strip(), "[]")

    # Tower 0027's box check and its cameras_in_box (kova-admin supabase/migrations/0027_security_hardening.sql).
    TOWER_0027 = """
    create schema kova_private;
    create function kova_private.check_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision)
    returns void language plpgsql immutable set search_path = '' as $$ begin
        if p_north - p_south > 0.6 or p_east - p_west > 0.6 then
            raise exception 'Box is larger than 0.6 degrees a side' using errcode = '22023';
        end if;
    end $$;
    """

    def cameras_rpc_source(self):
        return self.admin("select prosrc from pg_proc where oid = "
                          "'public.cameras_in_box(double precision,double precision,double precision,double precision)'"
                          "::regprocedure;").stdout

    def test_rerunning_the_file_keeps_towers_box_check(self):
        # In one transaction, rolled back (psql stops at the expected error): the other tests keep
        # the standalone function. Tower installed, the function the earlier unchecked copy this
        # file used to write: re-running restores Tower's; re-running again leaves it alone.
        tower = self.TOWER_0027 + text("enforcement_cameras.sql")
        out = self.admin("begin;\n" + tower + "\nselect prosrc from pg_proc where oid = "
                         "'public.cameras_in_box(double precision,double precision,double precision,double precision)'::regprocedure;\n"
                         + text("enforcement_cameras.sql")
                         + "\nselect has_function_privilege('anon', 'public.cameras_in_box(double precision,double precision,double precision,double precision)', 'execute');"
                         + "\nselect has_function_privilege('public', 'public.cameras_in_box(double precision,double precision,double precision,double precision)', 'execute');"
                         + "\nselect cameras_in_box(0, 0, 0.5, 0.5)::text;"
                         + "\nselect cameras_in_box(38, -78, 40, -76)::text;\nrollback;", check=False)
        self.assertIn("kova_private.check_box", out.stdout, "Tower's definition restored")
        self.assertEqual(out.stdout.split()[-3:], ["t", "f", "[]"], "granted to the API roles only; small boxes answer")
        self.assertIn("larger than 0.6 degrees", out.stderr, "the box check is in force")
        # Rolled back: the standalone function is untouched for the other tests.
        self.assertNotIn("check_box", self.cameras_rpc_source())

    def test_importer_cannot_write_the_table_directly(self):
        with self.assertRaisesRegex(ci.ImportFailed, "permission denied"):
            self.importer("delete from public.enforcement_cameras; select 1;")
        with self.assertRaisesRegex(ci.ImportFailed, "permission denied"):
            self.importer("select count(*) from kova_import.session;")

    def test_expired_login_refused(self):
        self.admin("alter role kova_camera_importer valid until '2000-01-01'")
        with self.assertRaises(ci.ConnectionLost):
            self.importer("select 1;")

    def test_session_needs_its_variables(self):
        self.admin(self.end_sql())
        full = self.header(self.token, ci.scram_verifier(self.password), soon()).splitlines()
        for missing in range(3):
            head = "\n".join(l for i, l in enumerate(full) if i != missing) + "\n"
            out = self.admin(head + text("camera_import_session.sql"), check=False)
            self.assertNotEqual(out.returncode, 0)
            self.assertIn("set token_sha256, verifier, valid_until and sources first", out.stdout + out.stderr)
        # a clear password in place of the verifier is refused before anything is created
        head = self.header(self.token, self.password, soon())
        out = self.admin(head + text("camera_import_session.sql"), check=False)
        self.assertNotEqual(out.returncode, 0)
        self.assertEqual(self.admin("select count(*) from pg_roles where rolname = 'kova_camera_importer'")
                         .stdout.strip(), "0")
        self.start_session(self.token, self.password, soon())    # for tearDown

    def test_recipe_date_form(self):
        # The recipe's example expiry, quoted as the recipe sends it.
        self.admin(self.end_sql())
        self.start_session(self.token, self.password, soon(23))
        self.assertEqual(self.importer("select 1;"), "1")
        self.admin(self.end_sql())
        out = self.admin(self.header(self.token, ci.scram_verifier(self.password), soon(30))
                         + text("camera_import_session.sql"), check=False)
        self.assertIn("within the next 24 hours", out.stdout + out.stderr)
        self.start_session(self.token, self.password, soon())
        self.assertEqual(self.importer("select 1;"), "1")

    def test_an_older_download_cannot_replace_a_newer_publish(self):
        old, new = "00000000-0000-0000-0000-0000000000c1", "00000000-0000-0000-0000-0000000000c2"
        self.importer(f"select kova_import.stage(:'token', '{old}', 'dc_ddot', '2026-11-28T09:00Z', "
                      f"{ci._literal([row(1)])});")
        self.importer(f"select kova_import.stage(:'token', '{new}', 'dc_ddot', '2026-11-28T10:00Z', "
                      f"{ci._literal([row(2)])});")
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{new}', 'dc_ddot', 1, '[]', "
                                       f"'{self.approval([], [row(2)])}', '[]', '{NOTHING_SEEN}');"), "1")
        with self.assertRaisesRegex(ci.ImportFailed, "later download"):
            self.importer(f"select kova_import.publish(:'token', '{old}', 'dc_ddot', 1, '[]', null, '[]', '{NOTHING_SEEN}');")
        self.assertEqual(self.live(), "dc_ddot:2")
        with self.assertRaisesRegex(ci.ImportFailed, "fetched"):     # the download time is fixed
            self.importer(f"select kova_import.stage(:'token', '{old}', 'dc_ddot', '2026-11-28T11:00Z', "
                          f"{ci._literal([row(3)])});")

    def test_plan_and_exact_shrink(self):
        self.seed([row(i) for i in range(10)])
        digest = self.approval([f"dc_ddot:{i}" for i in range(10) if i != 1])
        self.assertEqual(ci.upload([row(1)], approved=digest, plan=True), ("dc_ddot", 0))
        self.assertEqual(len(self.live().split(",")), 10)
        with self.assertRaisesRegex(ci.ImportFailed, "this run.s cameras have approval"):
            ci.upload([row(2)], approved=digest)
        self.assertEqual(ci.upload([row(1)], approved=digest), ("dc_ddot", 1))
        self.assertEqual(self.live(), "dc_ddot:1")

    def test_digest_does_not_follow_the_database_collation(self):
        ids = ["dc_ddot:B", "dc_ddot:a", "dc_ddot:ab-c", "dc_ddot:abb", "dc_ddot:keep"]
        self.assertNotEqual(self.admin("select string_agg(x, ',' order by x) from unnest(array"
                                       f"{ids!r}) x").stdout.strip(), ",".join(sorted(ids)))  # it differs here
        rows = [dict(row(i), id=ident, lat=38.9 + i * 1e-3) for i, ident in enumerate(ids)]
        self.seed(rows)
        digest = self.approval(ids[:4])
        self.assertEqual(ci.upload([rows[4]], approved=digest), ("dc_ddot", 1))
        self.assertEqual(self.live(), "dc_ddot:keep")

    def test_plan_runs_the_preflight(self):
        self.seed([dict(row(i), id=ident) for i, ident in enumerate(["dc_ddot:B", "dc_ddot:ab-c", "dc_ddot:abb"])])
        out = io.StringIO()
        with mock.patch("sys.stderr", out):
            self.assertEqual(ci.upload([dict(row(0), id="dc_ddot:keep")], plan=True), ("dc_ddot", 0))
        self.assertIn("preflight ok", out.getvalue())
        got = json.loads(self.importer("select kova_import.preflight(:'token', '[\"x:abb\", \"x:ab-c\", \"x:B\"]');"))
        self.assertEqual(got["digest"], ci.approval_digest(["x:abb", "x:ab-c", "x:B"]))

    def test_publish_refuses_repeatable_read(self):
        imp = "00000000-0000-0000-0000-0000000000d1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '2026-11-28T10:00Z', {ci._literal([row(1)])});")
        with self.assertRaisesRegex(ci.ImportFailed, "READ COMMITTED"):
            self.importer(f"begin isolation level repeatable read; "
                          f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, '[]', null, '[]', '{NOTHING_SEEN}'); commit;")
        self.assertEqual(self.live(), "")

    def test_rows_published_in_between_are_not_lost_unseen(self):
        self.seed([row(i) for i in range(3)])

        def run(sql, token):          # another import publishes dc_ddot:9 just before ours does
            if "kova_import.publish" in sql:
                self.admin("insert into public.enforcement_cameras (id, source, kind, lat, lon) "
                           "values ('dc_ddot:9', 'dc_ddot', 'speed', 38.95, -77.0)")
            return ci.psql(sql, token)
        with self.assertRaisesRegex(ci.ImportFailed, "live rows changed"):
            ci.upload([row(i) for i in range(3)], run=run)
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2,dc_ddot:9")


    def test_moved_cameras_under_the_same_ids_need_approval(self):
        self.seed([row(i) for i in range(10)])
        moved = [row(i) for i in range(10)]
        moved[3]["lon"] += 0.01                                     # 865 m east
        moved[4].update(kind="red_light", mph=None)                # red-light cameras carry no limit
        with self.assertRaisesRegex(ci.ImportFailed, "removes 0, changes 2, adds 0, renames 0 and nudges 0 of 10"):
            ci.upload(moved)
        imp = "00000000-0000-0000-0000-0000000000e1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched()}', {ci._literal(moved)});")
        with self.assertRaisesRegex(ci.ImportFailed, "change 2 kept rows, not the 0"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 10, '[]', null, '[]', '{NOTHING_SEEN}');")
        changed = '\'["dc_ddot:3", "dc_ddot:4"]\''
        digest = self.approval([], moved[3:5])
        with self.assertRaisesRegex(ci.ImportFailed, "without approval"):  # the server enforces it too
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 10, '[]', null, {changed}, '{self.snap()}');")
        lines = [c["line"] for c in json.loads(self.importer(
            f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal(moved[3:5])}, '{self.snap("dc_ddot")}');"))["changed"]]
        self.assertEqual(lines[0], '~dc_ddot:3 speed 38.903,-77 dir none limit 25 "Camera 3" -> '
                                   'speed 38.903,-76.99 dir none limit 25 "Camera 3"')   # exact values
        got = json.loads(self.importer(f"select kova_import.preflight(:'token', {ci._literal(lines)});"))
        self.assertEqual(got["digest"], digest)
        self.assertEqual(ci.upload(moved, approved=digest, plan=True), ("dc_ddot", 0))
        elsewhere = [dict(r) for r in moved]                        # the same ids, moved somewhere else
        elsewhere[3]["lon"] += 0.01
        with self.assertRaisesRegex(ci.ImportFailed, "this run.s cameras have approval"):   # the values are bound
            ci.upload(elsewhere, approved=digest)
        imp2 = "00000000-0000-0000-0000-0000000000e2"
        self.importer(f"select kova_import.stage(:'token', '{imp2}', 'dc_ddot', '{fetched(3)}', {ci._literal(elsewhere)});")
        with self.assertRaisesRegex(ci.ImportFailed, "not this publish.s digest"):   # and the server agrees
            self.importer(f"select kova_import.publish(:'token', '{imp2}', 'dc_ddot', 10, '[]', '{digest}', {changed}, "
                          f"'{self.snap()}');")
        self.assertEqual(self.admin("select kind from public.enforcement_cameras where id = 'dc_ddot:4'").stdout.strip(),
                         "speed")
        self.assertEqual(ci.upload(moved, approved=digest), ("dc_ddot", 10))
        self.assertEqual(self.admin("select kind from public.enforcement_cameras where id = 'dc_ddot:4'").stdout.strip(),
                         "red_light")
        small = [dict(r) for r in moved]
        small[5]["lat"] += 0.00005                                  # 5.5 m: not material
        small[7]["travel_bearing"] = 90                             # gained a direction: material, but 1 of 10
        self.assertEqual(ci.upload(small), ("dc_ddot", 10))

    def test_change_thresholds_are_the_databases(self):
        base = dict(row(0), lat=38.9, lon=-77.0, travel_bearing=350)
        self.seed([base])
        cases = [                                       # (new row, why or None)
            (dict(base, lat=38.9 + 9.9 / 111000), None),                        # 9.9 m
            (dict(base, lat=38.9 + 10.1 / 111000), "moved 10 m"),               # 10.1 m
            (dict(base, travel_bearing=0), None),                               # 10 degrees over north
            (dict(base, travel_bearing=0.5), "direction 350 -> 0.5"),           # 10.5 degrees
            (dict(base, travel_bearing=None), "direction 350 -> none"),
            (dict(base, kind="red_light"), "speed -> red_light"),
            (dict(base, mph=35), "limit 25 -> 35 mph"),
            (dict(base, name="Somewhere Else"), None),                          # a rename alone
        ]
        for new, why in cases:
            got = json.loads(self.importer(f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal([new])}, '{self.snap("dc_ddot")}');"))
            self.assertEqual([(c["id"], c["why"]) for c in got["changed"]], [("dc_ddot:0", why)] if why else [], new)
            self.assertEqual(got["renamed"], [{"id": "dc_ddot:0", "line": '=dc_ddot:0 speed 38.9,-77 dir 350 limit 25 "Camera 0" -> '
                                                     'speed 38.9,-77 dir 350 limit 25 "Somewhere Else"'}]
                             if new.get("name") == "Somewhere Else" else [])
        with self.assertRaisesRegex(ci.ImportFailed, "repeated"):
            self.importer(f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal([base, base])}, '{self.snap("dc_ddot")}');")
        out = io.StringIO()
        with mock.patch("sys.stderr", out):                     # the plan reports the database's reason
            with self.assertRaisesRegex(ci.ImportFailed, "changes 1, adds 0, renames 0 and nudges 0 of 1"):
                ci.upload([dict(base, lat=38.9 + 10.1 / 111000)])
        self.assertIn("changed (moved 10 m) ~dc_ddot:0", out.getvalue())
        nudge = [dict(base, lat=38.9 + 9.9 / 111000)]                 # not material: a nudge, but 1 of 1
        self.assertEqual(ci.upload(nudge, approved=self.approval([], nudge)), ("dc_ddot", 1))

    def test_two_publishes_contending_for_one_source(self):
        import threading
        import time
        self.seed([row(i) for i in range(3)])
        a, b = "00000000-0000-0000-0000-0000000000f1", "00000000-0000-0000-0000-0000000000f2"
        self.importer(f"select kova_import.stage(:'token', '{a}', 'dc_ddot', '{fetched(1)}', "
                      f"{ci._literal([row(i) for i in (0, 1, 2, 5)])});")
        self.importer(f"select kova_import.stage(:'token', '{b}', 'dc_ddot', '{fetched(2)}', "
                      f"{ci._literal([row(i) for i in (0, 1, 2, 6)])});")
        seen = {a: self.approval([], [row(i) for i in (0, 1, 2, 5)]),       # 1 added to 3: approval
                b: self.approval([], [row(i) for i in (0, 1, 2, 6)])}
        snap = self.snap()
        # Hold the source's lock so both publishes queue on it, then let them go together.
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "postgres",
                                   "postgres", "-c", "select pg_advisory_lock(hashtext('enforcement_cameras:dc_ddot')), "
                                   "pg_sleep(2)"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.5)
        results = {}

        def publish(imp):
            try:
                results[imp] = self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 4, '[]', "
                                             f"'{seen[imp]}', '[]', '{snap}');")
            except ci.ImportFailed as e:
                results[imp] = e
        threads = [threading.Thread(target=publish, args=(imp,)) for imp in (a, b)]
        for t in threads:
            t.start()
        for t in threads:
            t.join(30)
        holder.wait(10)
        won = [imp for imp, r in results.items() if r == "4"]
        self.assertEqual(len(won), 1, results)                       # exactly one swap, never both
        lost = results[a if won == [b] else b]
        self.assertRegex(str(lost), "later download" if won == [b] else "live rows changed")
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2," + ("dc_ddot:6" if won == [b] else "dc_ddot:5"))

    def test_session_end_is_atomic_and_fails_loudly(self):
        # Objects the login owns in this database go with it (drop owned); a database it owns
        # does not, so the role cannot be dropped and the whole drop rolls back.
        self.admin("create table public.leftover (x int); alter table public.leftover owner to kova_camera_importer")
        self.admin("create database kova_leftover owner kova_camera_importer")
        out = self.admin(self.end_sql(), check=False)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("shared objects (database kova_leftover)", out.stderr)
        self.assertEqual(self.admin("select count(*) from pg_namespace where nspname = 'kova_import'")
                         .stdout.strip(), "1")                          # rolled back: the schema stays
        self.assertEqual(self.admin("select rolcanlogin from pg_roles where rolname = 'kova_camera_importer'")
                         .stdout.strip(), "f")                          # but no one can log in
        self.assertEqual(self.admin("select to_regclass('public.leftover') is not null").stdout.strip(), "t")
        self.admin("drop database kova_leftover")
        out = self.admin(self.end_sql())
        self.assertEqual(self.admin("select to_regclass('public.leftover') is null").stdout.strip(), "t")   # dropped with it
        self.assertEqual(out.stdout.split()[-2:], ["0", "0"])
        self.assertEqual(self.admin(self.end_sql()).stdout.split()[-2:], ["0", "0"])
        self.start_session(self.token, self.password, soon())    # for tearDown

    def test_an_edit_since_the_plan_is_not_overwritten(self):
        self.seed([row(i) for i in range(20)])
        moved = [row(i) for i in range(20)]
        moved[3]["lon"] += 0.01                                     # 1 of 20 changed: no approval needed
        seen = self.snap()
        imp = "00000000-0000-0000-0000-0000000002a1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal(moved)});")
        self.admin("update public.enforcement_cameras set lat = 38.95 where id = 'dc_ddot:3'")   # a correction
        with self.assertRaisesRegex(ci.ImportFailed, "edited since"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 20, '[]', null, "
                          f"'[\"dc_ddot:3\"]', '{seen}');")
        self.assertEqual(self.admin("select lat from public.enforcement_cameras where id = 'dc_ddot:3'").stdout.strip(),
                         "38.95")

    def test_a_publish_cannot_commit_after_the_session_ends(self):
        import time
        self.seed([row(i) for i in range(3)])
        imp = "00000000-0000-0000-0000-0000000002b1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal([row(0)])});")
        digest, snap = self.approval(['dc_ddot:1', 'dc_ddot:2']), self.snap()
        # An admin holds a row lock (compatible with publish's table lock), so publish passes every
        # check, then waits on the row in its delete until after the deadline.
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "postgres", "postgres"],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
        holder.stdin.write("begin; select 1 from public.enforcement_cameras where id = 'dc_ddot:1' for update; "
                           "select pg_sleep(3); commit;\n")
        holder.stdin.close()
        time.sleep(0.5)
        self.admin("update kova_import.session set valid_until = clock_timestamp() + interval '1.5 seconds'")
        with self.assertRaisesRegex(ci.ImportFailed, "before the publish could commit"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, "
                          f"{ci._literal(['dc_ddot:1', 'dc_ddot:2'])}, '{digest}', '[]', '{snap}');")
        holder.wait(10)
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2")

    def test_publish_refuses_a_transaction_block_and_loosened_timeouts(self):
        self.seed([row(i) for i in range(3)])
        imp = "00000000-0000-0000-0000-0000000002b2"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', "
                      f"{ci._literal([row(i) for i in range(3)])});")
        call = f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 3, '[]', null, '[]', '{self.snap()}');"
        with self.assertRaisesRegex(ci.ImportFailed, "not inside a transaction block"):
            self.importer("begin;\n" + call + "\ncommit;")
        for setting in ("statement_timeout = 0", "idle_in_transaction_session_timeout = 0",
                        "statement_timeout = '1h'"):
            with self.assertRaisesRegex(ci.ImportFailed, "role's timeouts"):
                self.importer(f"set {setting};\n" + call)
        self.assertEqual(self.importer(call), "3")

    def test_a_download_time_in_the_future_refused(self):
        with self.assertRaisesRegex(ci.ImportFailed, "in the future"):
            self.importer(f"select kova_import.stage(:'token', '00000000-0000-0000-0000-0000000002c1', 'dc_ddot', "
                          f"'{fetched(13)}', {ci._literal([row(0)])});")

    def test_session_lists_what_the_login_reaches_through_public(self):
        self.admin("create function public.kova_open() returns int language sql security definer as 'select 1';"
                   "grant usage on schema public to public; grant execute on function public.kova_open() to public;")
        try:
            self.admin(self.end_sql())
            out = self.admin(self.header(self.token, ci.scram_verifier(self.password), soon())
                             + text("camera_import_session.sql"))
            self.assertIn("the importer login can reach function kova_open() (security definer), through PUBLIC",
                          out.stderr)
        finally:
            self.admin("drop function public.kova_open()")

    def test_additions_need_approval_too(self):
        self.seed([row(i) for i in range(10)])
        more = [row(i) for i in range(12)]                          # 2 added to 10
        with self.assertRaisesRegex(ci.ImportFailed, "adds 2, renames 0 and nudges 0 of 10"):
            ci.upload(more)
        imp = "00000000-0000-0000-0000-0000000003a1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal(more)});")
        digest, snap = self.approval([], more), self.snap()
        with self.assertRaisesRegex(ci.ImportFailed, "adds 2, renames 0 and nudges 0 of 10 live rows .*without approval"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 12, '[]', null, '[]', '{snap}');")
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 12, '[]', '{digest}', "
                                       f"'[]', '{snap}');"), "12")

    def test_unchanged_cameras_keep_updated_at(self):
        self.seed([row(i) for i in range(10)])
        self.admin("update public.enforcement_cameras set updated_at = '2026-01-01T00:00Z'")
        moved = [row(i) for i in range(10)]
        moved[3]["lon"] += 0.01
        ci.upload(moved)
        got = dict(line.split("|") for line in self.admin(
            "select id, updated_at > '2026-01-02' from public.enforcement_cameras").stdout.split())
        self.assertEqual(got.pop("dc_ddot:3"), "t")
        self.assertEqual(set(got.values()), {"f"})

    def test_an_id_live_under_another_source_refused(self):
        self.seed([row(1, 38.88, -77.1, source="va_arlington")])
        clash = dict(row(1), id="va_arlington:1")
        with self.assertRaisesRegex(ci.ImportFailed, r"id va_arlington:1 \(va_arlington\) is live under another source"):
            ci.upload([clash, row(2)])
        imp = "00000000-0000-0000-0000-0000000003b1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal([clash])});")
        seen = self.admin(f"select kova_import.digest(array['+va_arlington:1 ' || "
                          f"kova_import.row_text(({ci._literal([clash])})->0)])").stdout.strip()
        with self.assertRaisesRegex(ci.ImportFailed, "live under another source"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, '[]', '{seen}', '[]', "
                          f"'{NOTHING_SEEN}');")
        self.assertEqual(self.live("va_arlington"), "va_arlington:1")
        self.assertEqual(self.admin("select source, lat from public.enforcement_cameras where id = 'va_arlington:1'")
                         .stdout.strip(), "va_arlington|38.881")    # untouched

    def test_refused_where_row_security_hides_the_table(self):
        self.admin("create role kova_rls_owner nologin; grant usage on schema kova_import to kova_rls_owner;"
                   "grant select on public.enforcement_cameras, kova_import.session to kova_rls_owner;"
                   "grant execute on all functions in schema kova_import to kova_rls_owner;"
                   "alter function kova_import.live_rows(text, text) owner to kova_rls_owner;")
        try:
            with self.assertRaisesRegex(ci.ImportFailed, "row security applies to kova_rls_owner"):
                self.importer("select kova_import.live_rows(:'token', 'dc_ddot');")
        finally:
            self.admin("alter function kova_import.live_rows(text, text) owner to postgres;"
                       "drop owned by kova_rls_owner; drop role kova_rls_owner;")

    def test_the_login_has_server_side_timeouts(self):
        got = self.importer("select current_setting('statement_timeout') || ' ' || "
                            "current_setting('idle_in_transaction_session_timeout');")
        self.assertEqual(got, "4min 1min")

    def test_a_tiny_correction_to_any_camera_is_not_reverted(self):
        self.seed([row(i) for i in range(10)])
        snap = self.snap()
        imp = "00000000-0000-0000-0000-0000000004a1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', "
                      f"{ci._literal([row(i) for i in range(10)])});")
        self.admin("update public.enforcement_cameras set lat = lat + 0.00001 where id = 'dc_ddot:7'")   # ~1 m
        with self.assertRaisesRegex(ci.ImportFailed, "edited since the importer read it"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 10, '[]', null, '[]', '{snap}');")

    def test_names_are_part_of_the_approval(self):
        self.seed([row(i) for i in range(10)])
        moved = [row(i) for i in range(10)]
        moved[3]["lon"] += 0.01
        moved[4]["lon"] += 0.01
        digest = self.approval([], moved)
        renamed = [dict(r) for r in moved]
        renamed[3]["name"] = "Somewhere Else"                     # the agency renames a moved camera
        with self.assertRaisesRegex(ci.ImportFailed, "this run's cameras have approval"):
            ci.upload(renamed, approved=digest)
        line = json.loads(self.importer(f"select kova_import.changes(:'token', 'dc_ddot', "
                                        f"{ci._literal([dict(row(1), name='a \"b\"\nc')])}, '{self.snap()}');"))["renamed"][0]["line"]
        self.assertNotIn("\n", line)                               # one line: the name is quoted as JSON
        self.assertTrue(line.endswith(' "Camera 1" -> speed 38.901,-77 dir none limit 25 "a \\"b\\"\\nc"')
                        or line.endswith('"a \\"b\\"\\nc"'), line)

    def test_a_first_import_needs_approval(self):
        with self.assertRaisesRegex(ci.ImportFailed, "adds 3, renames 0 and nudges 0 of 0"):
            ci.upload([row(i) for i in range(3)])
        self.assertEqual(self.live(), "")
        self.assertEqual(self.seed([row(i) for i in range(3)]), ("dc_ddot", 3))

    def test_the_token_is_not_in_the_query_text_other_sessions_see(self):
        import threading
        import time
        t = threading.Thread(target=lambda: self.importer("select kova_import.live_rows(:'token', 'dc_ddot'), pg_sleep(5);"))
        t.start()
        seen = ""
        for _ in range(40):              # poll: a loaded machine can take seconds to connect
            seen = self.admin("select coalesce(string_agg(query, ' | '), '') from pg_stat_activity "
                              "where usename = 'kova_camera_importer' and query like '%pg_sleep%'").stdout.strip()
            if seen:
                break
            time.sleep(0.1)
        t.join(30)
        self.assertIn("current_setting('kova.token')", seen)
        self.assertNotIn(self.token, seen)

    def test_removing_a_camera_listed_without_a_point_needs_approval_on_the_server(self):
        self.seed([row(i) for i in range(20)])
        imp = "00000000-0000-0000-0000-0000000005a1"
        keep = [row(i) for i in range(20) if i != 2]                 # 1 of 20: under 10%
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal(keep)});")
        call = (f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 19, '[\"dc_ddot:2\"]', {{}}, '[]', "
                f"'{self.snap()}', '[\"dc_ddot:2\"]');")
        with self.assertRaisesRegex(ci.ImportFailed, r"\(1 listed without a point\) without approval"):
            self.importer(call.format("null"))
        with self.assertRaisesRegex(ci.ImportFailed, "not this publish's digest"):   # a plain removal's
            self.importer(call.format(f"'{self.approval(['dc_ddot:2'])}'"))
        self.assertEqual(self.importer(call.format(f"'{self.approval(['dc_ddot:2'], unplaced=['dc_ddot:2'])}'")), "19")

    def test_small_moves_are_bound_but_not_counted(self):
        self.seed([row(i) for i in range(10)])
        nudged = [row(i) for i in range(10)]
        nudged[0]["lat"] += 0.00002                                 # ~2 m: 1 of 10, not counted
        got = json.loads(self.importer(f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal(nudged)}, '{self.snap("dc_ddot")}');"))
        self.assertEqual(len(got["nudged"]), 1)
        self.assertTrue(got["nudged"][0]["line"].startswith("=dc_ddot:0 speed 38.9,-77 "))
        self.assertEqual(ci.upload(nudged), ("dc_ddot", 10))       # no approval needed
        with self.assertRaisesRegex(ci.ImportFailed, "this run's cameras have approval"):
            ci.upload([dict(r, lat=r["lat"] + 0.00002) for r in nudged], approved=self.approval([], nudged))

    def test_a_whole_source_drifting_in_small_steps_needs_approval(self):    # Fable's probe P3
        self.seed([row(i) for i in range(10)])
        for step in (1, 2):
            drift = [dict(row(i), lat=row(i)["lat"] + 8e-5 * step) for i in range(10)]   # ~9 m a step
            with self.assertRaisesRegex(ci.ImportFailed, "nudges 10 of 10"):
                ci.upload(drift)
            self.assertEqual(ci.upload(drift, approved=self.approval([], drift)), ("dc_ddot", 10))

    def test_limits_are_plausible_and_only_on_speed_cameras(self):          # Fable's probes P1, P5
        imp = "00000000-0000-0000-0000-0000000006a1"
        for k, bad in enumerate([dict(row(0), mph=999), dict(row(0), mph=-5), dict(row(0), mph="25"),
                                 dict(row(0), kind="red_light", mph=40), dict(row(0), mph=25.5)]):
            imp = f"00000000-0000-0000-0000-0000000006{k:02d}"
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal([bad])});")
            with self.assertRaisesRegex(ci.ImportFailed, "bad limit"):
                self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, '[]', null, '[]', "
                              f"'{NOTHING_SEEN}');")
        no_bearing = row(0)
        del no_bearing["travel_bearing"]
        imp = "00000000-0000-0000-0000-0000000006b1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal([no_bearing])});")
        with self.assertRaisesRegex(ci.ImportFailed, "bad direction"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, '[]', null, '[]', '{NOTHING_SEEN}');")
        with self.assertRaisesRegex(ci.ImportFailed, "limit 999"):
            ci.prepared([dict(row(0), mph=999)])
        self.assertEqual(self.live(), "")

    def test_a_name_that_looks_like_the_token_is_published_as_it_is(self):   # Fable's probe P2
        self.seed([dict(row(0), name="A :'token' B")])
        self.assertEqual(self.admin("select name from public.enforcement_cameras").stdout.strip(), "A :'token' B")

    def test_non_ascii_names_under_a_c_locale(self):                        # Fable's probe P4
        self.seed([dict(row(0), name="Café Rd"), row(1)])
        code = ("import sys, json; sys.path.insert(0, %r); import cameras_import as ci; "
                "print(json.loads(ci.psql(\"select kova_import.live_rows(%s, 'dc_ddot');\", %r))['cameras'][0]['line'])"
                % (HERE, ci.TOKEN, self.token))
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, encoding="utf-8",
                             env={**os.environ, "LC_ALL": "C", "LANG": "C", "PYTHONUTF8": "0",
                                  "PYTHONCOERCECLOCALE": "0", "PYTHONIOENCODING": "utf-8"})   # psql's output is what is tested
        self.assertIn('"Café Rd"', out.stdout, out.stderr)

    def test_a_new_session_is_not_ended_by_an_old_end_run(self):
        # An end run works by the oid it found first: run as if it had found another session's role
        # (one ended and replaced while it ran), it leaves the current session alone and fails.
        capture = "select coalesce((select oid from pg_roles where rolname = 'kova_camera_importer'), 0) as importer_oid \gset"
        sql = self.end_sql()
        self.assertIn(capture, sql)
        out = self.admin(sql.replace(capture, "select 1 as importer_oid \gset"), check=False)
        self.assertIn("the importer role changed", out.stderr)
        self.assertEqual(self.importer("select 1;"), "1")             # the session still works
        self.assertEqual(self.importer("select kova_import.preflight(:'token', '[]') is not null;"), "t")   # not expired

    def test_a_failed_session_end_still_ends_the_session(self):
        # With connections that cannot be ended (no pg_signal_backend, say), step 2 fails; the
        # session must already be over by then.
        sql = self.end_sql().replace(
            "-- 2. End the open connections", "select 'cannot end connections'::int;\n-- 2. End the open connections", 1)
        out = self.admin(sql, check=False)
        self.assertNotEqual(out.returncode, 0)
        with self.assertRaisesRegex(ci.ImportFailed, "session ended|not permitted to log in"):
            self.importer("select kova_import.live_rows(:'token', 'dc_ddot');")
        self.assertEqual(self.admin("select valid_until <= clock_timestamp() from kova_import.session").stdout.strip(), "t")
        self.admin("update kova_import.session set valid_until = clock_timestamp() + interval '1 hour'; "
                   "alter role kova_camera_importer login")                       # for tearDown

    def test_preflight_sees_what_publish_would_refuse(self):
        call = "select kova_import.preflight(:'token', '[]');"
        ok = json.loads(self.importer(call))
        self.assertEqual((ok["timeouts_ok"], ok["own_transaction"]), (True, True))
        loose = json.loads(self.importer("set statement_timeout = 0;\n" + call))
        self.assertFalse(loose["timeouts_ok"])
        block = json.loads(self.importer("begin;\n" + call + "\ncommit;"))
        self.assertFalse(block["own_transaction"])

    def test_ids_with_control_characters_and_unknown_kinds_refused(self):
        imp = "00000000-0000-0000-0000-0000000007a1"
        for bad in (dict(row(0), id="dc_ddot:1\n+dc_ddot:2"), dict(row(0), id=" dc_ddot:1"),
                    dict(row(0), kind="speed\n+x"), dict(row(0), kind=None)):
            with self.assertRaisesRegex(ci.ImportFailed, "control character|unknown kind"):
                self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal([bad])});")
            with self.assertRaisesRegex(ci.ImportFailed, "control character|unknown kind"):
                self.importer(f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal([bad])}, '{self.snap("dc_ddot")}');")

    def test_a_no_change_publish_does_not_wait_on_a_locked_unchanged_row(self):
        import time
        self.seed([row(i) for i in range(3)])
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "postgres", "postgres"],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
        holder.stdin.write("begin; select 1 from public.enforcement_cameras where id = 'dc_ddot:1' for update; "
                           "select pg_sleep(4); commit;\n")
        holder.stdin.close()
        time.sleep(0.5)
        started = time.monotonic()
        self.assertEqual(ci.upload([row(i) for i in range(3)]), ("dc_ddot", 3))
        self.assertLess(time.monotonic() - started, 3)            # it did not wait for the row lock
        holder.wait(10)

    def test_the_digest_frames_lines_as_the_importer_does(self):
        lines = ["-dc_ddot:1 x\n-dc_ddot:2 y", "a\\b", "+z", "-dc_ddot:1 x", "-dc_ddot:2 y"]
        got = self.admin(f"select kova_import.digest(array(select jsonb_array_elements_text({ci._literal(lines)})))").stdout.strip()
        self.assertEqual(got, ci.approval_digest(lines))
        one = self.admin(f"select kova_import.digest(array(select jsonb_array_elements_text({ci._literal(lines[:1])})))").stdout.strip()
        two = self.admin(f"select kova_import.digest(array(select jsonb_array_elements_text({ci._literal(lines[3:])})))").stdout.strip()
        self.assertNotEqual(one, two)                               # a newline cannot fake two lines

    def test_a_truncated_verifier_is_refused(self):
        good = ci.scram_verifier(self.password)
        bad = good[:-6] + "AAAA="                                   # same shape, a key 3 bytes short
        out = self.admin(self.header(self.token, bad, soon()) + text("camera_import_session.sql"), check=False)
        self.assertNotEqual(out.returncode, 0)
        self.assertEqual(self.importer("select 1;"), "1")             # the session in place is untouched

    def test_a_whole_number_limit_written_with_a_fraction_publishes(self):
        self.seed([row(i) for i in range(3)])
        imp = "00000000-0000-0000-0000-0000000008a1"
        rows = [row(i) for i in range(3)]
        rows[0]["mph"] = 25.0                                       # the same limit, written 25.0
        rows[1]["mph"] = 30.0
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal(rows)});")
        snap, digest = self.snap(), self.approval([], rows)
        self.assertEqual(self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 3, '[]', "
                                       f"'{digest}', '[\"dc_ddot:1\"]', '{snap}');"), "3")
        self.assertEqual(self.admin("select mph from public.enforcement_cameras where id = 'dc_ddot:1'").stdout.strip(), "30")

    def test_the_importer_cannot_hold_teardown_off(self):
        # The login may take any advisory lock, but not the table lock setup and teardown use.
        with self.assertRaisesRegex(ci.ImportFailed, "permission denied"):
            self.importer("begin; lock table public.enforcement_cameras in share update exclusive mode; commit;")
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "kova_camera_importer",
                                   "postgres", "-c", "select pg_advisory_lock(hashtext('kova_import_session')), pg_sleep(30)"],
                                  env={**os.environ, "PGPASSWORD": self.password, "PGHOST": "127.0.0.1"},
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            import time
            time.sleep(1)
            started = time.monotonic()
            out = self.admin(self.end_sql())
            self.assertEqual(out.stdout.split(), ["0", "0"])
            self.assertLess(time.monotonic() - started, 15)           # not held off by the importer
        finally:
            holder.kill()
        self.start_session(self.token, self.password, soon())        # for tearDown

    def test_entry_points_refuse_an_older_snapshot(self):
        with self.assertRaisesRegex(ci.ImportFailed, "READ COMMITTED"):
            self.importer("begin isolation level repeatable read;\n"
                          "select kova_import.live_rows(:'token', 'dc_ddot');\ncommit;")

    def test_a_deadline_without_an_offset_and_odd_ids_refused(self):
        import datetime
        bare = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M")
        out = self.admin(self.header(self.token, ci.scram_verifier(self.password), bare)
                         + text("camera_import_session.sql"), check=False)
        self.assertIn("with its offset", out.stdout + out.stderr)
        day = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=2)).strftime("%Y-%m-%d")
        out = self.admin(self.header(self.token, ci.scram_verifier(self.password), day)
                         + text("camera_import_session.sql"), check=False)
        self.assertIn("with its offset", out.stdout + out.stderr)   # a bare date is not "-dd" offset
        for bad in ({"id": None, "kind": "speed"}, dict(row(0), lat=None), dict(row(0), id="dc_ddot:1\u00a0"), dict(row(0), id="\u3000dc_ddot:1")):
            with self.assertRaisesRegex(ci.ImportFailed, "control character|unknown kind"):
                self.importer(f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal([bad])}, '{self.snap("dc_ddot")}');")

    def test_the_end_script_ends_only_the_session_it_names(self):
        out = self.admin(text("camera_import_session_end.sql"), check=False)
        self.assertIn("set token_sha256", out.stdout + out.stderr)
        out = self.admin(self.end_sql(token="another" * 4), check=False)
        self.assertIn("not the one named by token_sha256", out.stderr)
        self.assertEqual(self.importer("select 1;"), "1")             # the open session goes on

    def test_preflight_and_publish_check_prepared_transactions(self):
        self.assertTrue(json.loads(self.importer("select kova_import.preflight(:'token', '[]');"))["no_prepared_transactions"])

    def test_only_the_sessions_sources_are_published(self):
        imp = "00000000-0000-0000-0000-0000000009a1"
        with self.assertRaisesRegex(ci.ImportFailed, "not one this session may publish"):
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'xx_invented', '{fetched(1)}', "
                          f"{ci._literal([dict(row(0), id='xx_invented:1', source='xx_invented')])});")

    def test_a_plan_reads_one_snapshot(self):
        self.seed([row(i) for i in range(3)])
        snap = self.snap()
        self.admin("update public.enforcement_cameras set name = 'Edited' where id = 'dc_ddot:1'")
        with self.assertRaisesRegex(ci.ImportFailed, "changed while the plan read them"):
            self.importer(f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal([row(0)])}, '{snap}');")

    def test_teardown_is_not_held_off_by_a_waiting_publish(self):
        import threading
        import time
        self.seed([row(i) for i in range(3)])
        imp = "00000000-0000-0000-0000-0000000009b1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal([row(0)])});")
        digest, snap = self.approval(['dc_ddot:1', 'dc_ddot:2']), self.snap()
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "postgres", "postgres"],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
        holder.stdin.write("begin; select 1 from public.enforcement_cameras where id = 'dc_ddot:1' for update; "
                           "select pg_sleep(8); commit;\n")
        holder.stdin.close()
        time.sleep(0.5)
        result = {}
        t = threading.Thread(target=lambda: result.update(r=self.run_quiet(lambda: self.importer(
            f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, {ci._literal(['dc_ddot:1', 'dc_ddot:2'])}, "
            f"'{digest}', '[]', '{snap}');"))))
        t.start()
        time.sleep(1)                                               # publish now holds the table, waiting on the row
        started = time.monotonic()
        out = self.admin(self.end_sql())
        self.assertEqual(out.stdout.split(), ["0", "0"])
        self.assertLess(time.monotonic() - started, 6)              # not held off by the waiting publish
        t.join(20)
        holder.wait(20)
        self.assertNotEqual(result["r"][0], "ok")
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2")
        self.start_session(self.token, self.password, soon())       # for tearDown

    def test_teardown_is_not_held_off_by_a_publish_held_open(self):
        # The case the publish comment admits: begin and publish in one message, then the
        # transaction held open with the table lock. The end script still ends it, and it commits nothing.
        import time
        self.seed([row(i) for i in range(3)])
        imp = "00000000-0000-0000-0000-0000000009c1"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched(1)}', {ci._literal([row(0)])});")
        digest, snap = self.approval(['dc_ddot:1', 'dc_ddot:2']), self.snap()
        call = (f"begin; select kova_import.publish({ci.TOKEN}, '{imp}', 'dc_ddot', 1, "
                f"'[\"dc_ddot:1\", \"dc_ddot:2\"]', '{digest}', '[]', '{snap}'); select pg_sleep(30); commit;")
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", "127.0.0.1", "-p", str(self.port), "-U", "kova_camera_importer",
                                   "postgres", "-c", call],
                                  env={**os.environ, "PGPASSWORD": self.password, "PGOPTIONS": f"-c kova.token={self.token}"},
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            time.sleep(2)
            self.assertEqual(self.admin("select count(*) from pg_locks l join pg_class c on c.oid = l.relation "
                                        "where c.relname = 'enforcement_cameras' and l.mode = 'ShareRowExclusiveLock' "
                                        "and l.granted").stdout.strip(), "1")      # publish holds the table
            started = time.monotonic()
            self.assertEqual(self.admin(self.end_sql()).stdout.split(), ["0", "0"])
            self.assertLess(time.monotonic() - started, 15)
            self.assertNotEqual(holder.wait(10), 0)                 # ended, not committed
        finally:
            holder.kill()
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2")
        self.start_session(self.token, self.password, soon())       # for tearDown

    def test_teardown_is_not_held_off_by_the_importer_holding_its_role_row(self):
        import time
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", "127.0.0.1", "-p", str(self.port), "-U", "kova_camera_importer",
                                   "postgres"], env={**os.environ, "PGPASSWORD": self.password},
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
        holder.stdin.write("set idle_in_transaction_session_timeout = 0; begin; "
                           "alter role kova_camera_importer password 'Another-password-1234'; select pg_sleep(30);\n")
        holder.stdin.flush()
        try:
            time.sleep(2)
            started = time.monotonic()
            self.assertEqual(self.admin(self.end_sql()).stdout.split(), ["0", "0"])
            self.assertLess(time.monotonic() - started, 20)
        finally:
            holder.kill()
        self.start_session(self.token, self.password, soon())       # for tearDown

    def test_reads_are_limited_to_the_sessions_sources(self):
        with self.assertRaisesRegex(ci.ImportFailed, "not one this session may publish"):
            self.importer("select kova_import.live_rows(:'token', 'il_chicago_speed');")

    def test_session_end_as_a_createrole_non_superuser(self):
        # As on Supabase: the operator is not a superuser, only CREATEROLE (with BYPASSRLS), and
        # createrole_self_grant is unset, so it holds no privileges of the role it created. The end
        # script must still drop what the importer owns, and the role.
        self.admin(self.end_sql())
        self.admin("create role kova_ops login createrole bypassrls; grant pg_signal_backend to kova_ops; "
                   "grant create on database postgres to kova_ops; "
                   "grant all on public.enforcement_cameras to kova_ops; grant usage on schema public to kova_ops")
        try:
            out = subprocess.run([PSQL, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-h", self.dir, "-p", str(self.port),
                                  "-U", "kova_ops", "postgres"], capture_output=True, text=True,
                                 input=self.header(self.token, ci.scram_verifier(self.password), soon())
                                 + text("camera_import_session.sql"))
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual(self.admin("select pg_has_role('kova_ops', 'kova_camera_importer', 'usage')").stdout.strip(), "f")
            # publish works under functions owned by this admin (it bypasses RLS like Supabase's postgres)
            self.seed([row(i) for i in range(20)])
            self.assertEqual(ci.upload([row(i) for i in range(21)]), ("dc_ddot", 21))
            self.assertEqual(len(self.live().split(",")), 21)
            self.admin("create table public.leftover (x int); alter table public.leftover owner to kova_camera_importer")
            held = subprocess.Popen([PSQL, "-X", "-At", "-h", "127.0.0.1", "-p", str(self.port), "-U", "kova_camera_importer",
                                     "postgres", "-c", "select pg_sleep(30)"], env={**os.environ, "PGPASSWORD": self.password},
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            import time
            for _ in range(50):
                if self.admin("select count(*) from pg_stat_activity where usename = 'kova_camera_importer'").stdout.strip() != "0":
                    break
                time.sleep(0.1)
            out = subprocess.run([PSQL, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-h", self.dir, "-p", str(self.port),
                                  "-U", "kova_ops", "postgres"], capture_output=True, text=True, input=self.end_sql())
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual(out.stdout.split()[-2:], ["0", "0"])
            self.assertEqual(self.admin("select to_regclass('public.leftover') is null").stdout.strip(), "t")
            self.assertNotEqual(held.wait(10), 0)          # ended by the non-superuser (pg_signal_backend)
        finally:
            self.admin("drop table if exists public.leftover")
            self.admin(self.end_sql(), check=False)
            self.admin("drop owned by kova_ops; drop role kova_ops")
        self.start_session(self.token, self.password, soon())       # for tearDown

    def test_string_coordinates_refused(self):
        bad = dict(row(0), lat="38.9", lon="-77.0")
        with self.assertRaisesRegex(ci.ImportFailed, "numeric point"):
            self.importer(f"select kova_import.changes(:'token', 'dc_ddot', {ci._literal([bad])}, '{self.snap("dc_ddot")}');")
        with self.assertRaisesRegex(ci.ImportFailed, "numeric point"):
            self.importer(f"select kova_import.stage(:'token', '00000000-0000-0000-0000-0000000007a1', 'dc_ddot', "
                          f"'{fetched(1)}', {ci._literal([bad])});")

    def test_a_writer_committing_mid_plan_cannot_split_changes(self):
        # One case of the race: a move committed after changes() has checked p_seen (here while
        # check_ids is slowed down) but before it reads the lines. Because the final snapshot check
        # and the lines are one statement, the call refuses instead of returning lines that do not
        # match p_seen. (It fails against the two-statement version; it does not cover a commit
        # inside the combined statement, which one MVCC snapshot rules out.)
        import threading, time
        self.seed([row(i) for i in range(3)])
        seen = self.snap()
        self.admin("alter function kova_import.check_ids(jsonb) rename to check_ids_real; "
                   "create function kova_import.check_ids(p_rows jsonb) returns void language plpgsql "
                   "set search_path = pg_catalog, pg_temp as "
                   "$$ begin perform pg_sleep(2); perform kova_import.check_ids_real(p_rows); end $$")
        writer = threading.Thread(target=lambda: (time.sleep(0.7), self.admin(
            "update public.enforcement_cameras set lat = lat + 0.01 where id = 'dc_ddot:1'")))
        writer.start()
        try:
            with self.assertRaisesRegex(ci.ImportFailed, "changed while the plan read them"):
                self.importer(f"select kova_import.changes(:'token', 'dc_ddot', "
                              f"{ci._literal([row(i) for i in range(3)])}, '{seen}');")
        finally:
            writer.join(10)
        self.assertNotEqual(self.snap(), seen)        # the move did commit meanwhile

    def test_session_end_names_another_databases_objects(self):
        self.admin("create database kova_other")
        try:
            subprocess.run([PSQL, "-X", "-q", "-v", "ON_ERROR_STOP=1", "-h", self.dir, "-p", str(self.port), "-U",
                            "postgres", "kova_other"], check=True, capture_output=True, text=True,
                           input="create table t (x int); alter table t owner to kova_camera_importer;")
            out = self.admin(self.end_sql(), check=False)
            self.assertNotEqual(out.returncode, 0)
            self.assertIn("objects in database(s) kova_other", out.stderr)
        finally:
            self.admin("drop database kova_other")
        self.assertEqual(self.admin(self.end_sql()).stdout.split()[-2:], ["0", "0"])
        self.start_session(self.token, self.password, soon())       # for tearDown

    def test_session_end_with_a_client_reconnecting(self):
        import threading
        stop = threading.Event()
        env = {**os.environ, "PGPASSWORD": self.password}

        def churn():
            while not stop.is_set():
                subprocess.run([PSQL, "-X", "-At", "-h", "127.0.0.1", "-p", str(self.port), "-U", "kova_camera_importer",
                                "postgres", "-c", "select pg_sleep(0.3)"], env=env, capture_output=True)
        t = threading.Thread(target=churn)
        t.start()
        try:
            out = self.admin(self.end_sql())
            self.assertEqual(out.stdout.split()[-2:], ["0", "0"])
        finally:
            stop.set()
            t.join(10)
        self.start_session(self.token, self.password, soon())       # for tearDown

    def test_nologin_retries_while_the_role_row_is_held(self):
        # Another session holds the importer's role row (an open ALTER ROLE) for 5 s, longer than
        # NOLOGIN's 1 s lock wait: the retry loop waits, re-reads who is connected, tries again,
        # and gets through once the row is free. (The reconnect case is covered by
        # test_session_end_with_a_client_reconnecting; which of the two a live holder hits is timing.)
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "postgres", "postgres"],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
        holder.stdin.write("begin; alter role kova_camera_importer connection limit 3; select pg_sleep(5); commit;\n")
        holder.stdin.close()
        import time
        time.sleep(0.5)
        try:
            out = self.admin(self.end_sql())
            self.assertEqual(out.stdout.split()[-2:], ["0", "0"])
            self.assertIn("NOLOGIN waited on the role row (try 1)", out.stderr)
        finally:
            holder.wait(15)
        self.start_session(self.token, self.password, soon())       # for tearDown

    def run_quiet(self, f):
        try:
            return ("ok", f())
        except Exception as e:
            return (type(e).__name__, str(e))

    def test_bad_staged_direction_refused(self):
        for k, b in enumerate(['"north"', "360", "-1"]):
            imp = f"00000000-0000-0000-0000-0000000001{k:02d}"
            bad = json.loads(json.dumps(row(1)).replace('"travel_bearing": null', f'"travel_bearing": {b}'))
            self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched()}', {ci._literal([bad])});")
            with self.assertRaisesRegex(ci.ImportFailed, "bad direction"):
                self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, '[]', null, '[]', '{NOTHING_SEEN}');")
        self.assertEqual(self.live(), "")

    def test_direct_writer_waits_for_the_swap(self):
        import time
        self.seed([row(i) for i in range(3)])
        # An admin inserts a camera in an open transaction; publish must wait for it (table lock),
        # then see it and refuse, not swap around it.
        writer = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "postgres", "postgres"],
                                  stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
        writer.stdin.write("begin; insert into public.enforcement_cameras (id, source, kind, lat, lon) "
                           "values ('dc_ddot:9', 'dc_ddot', 'speed', 38.95, -77.0); select pg_sleep(2); commit;\n")
        writer.stdin.close()
        time.sleep(0.5)
        with self.assertRaisesRegex(ci.ImportFailed, "live rows changed"):
            ci.upload([row(i) for i in range(3)])
        writer.wait(10)
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2,dc_ddot:9")

    def test_session_ending_while_publish_waits_writes_nothing(self):
        import time
        self.seed([row(i) for i in range(3)])
        imp = "00000000-0000-0000-0000-0000000000f9"
        self.importer(f"select kova_import.stage(:'token', '{imp}', 'dc_ddot', '{fetched()}', {ci._literal([row(0)])});")
        self.admin("update kova_import.session set valid_until = clock_timestamp() + interval '1 second'")
        holder = subprocess.Popen([PSQL, "-X", "-At", "-h", self.dir, "-p", str(self.port), "-U", "postgres", "postgres",
                                   "-c", "select pg_advisory_lock(hashtext('enforcement_cameras:dc_ddot')), pg_sleep(2.5)"],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.3)
        with self.assertRaisesRegex(ci.ImportFailed, "session ended"):
            self.importer(f"select kova_import.publish(:'token', '{imp}', 'dc_ddot', 1, "
                          f"{ci._literal(['dc_ddot:1', 'dc_ddot:2'])}, null, '[]', '{NOTHING_SEEN}');")
        holder.wait(10)
        self.assertEqual(self.live(), "dc_ddot:0,dc_ddot:1,dc_ddot:2")

    def test_open_connection_refused_after_the_session_ends(self):
        self.admin("update kova_import.session set valid_until = clock_timestamp() + interval '2 seconds'")
        with self.assertRaisesRegex(ci.ImportFailed, "session ended"):     # one connection throughout
            self.importer("select kova_import.live_rows(:'token', 'dc_ddot'); select pg_sleep(3); "
                          "select kova_import.live_rows(:'token', 'dc_ddot');")

    def test_session_end_closes_open_connections(self):
        env = {k: v for k, v in os.environ.items() if not k.startswith("PG")}
        env.update(ci.dsn_env(os.environ["KOVA_IMPORT_DSN"]))
        held = subprocess.Popen([PSQL, "-X", "-At", "-c", "select pg_sleep(30)"], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        for _ in range(50):
            if self.admin("select count(*) from pg_stat_activity where usename = 'kova_camera_importer'").stdout.strip() == "1":
                break
            import time; time.sleep(0.1)
        out = self.admin(self.end_sql())
        self.assertEqual(out.stdout.split()[-2:], ["0", "0"])
        self.assertNotEqual(held.wait(10), 0)
        held.stdout.close(); held.stderr.close()
        self.start_session(self.token, self.password, soon())    # for tearDown


if __name__ == "__main__":
    unittest.main()
