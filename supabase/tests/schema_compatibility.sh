#!/usr/bin/env bash
# Requires local PostgreSQL 15+ and a Tower checkout. All network extensions use Tower's test stubs.
set -euo pipefail
ios="$(cd "$(dirname "$0")/../.." && pwd)"
tower="${1:-$HOME/Personal-Projects/kova-admin}"
web="${2:-}"
work="$(mktemp -d "${TMPDIR:-/tmp}/kova-round10-pg.XXXXXX")"
cleanup() { pg_ctl -D "$work/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
initdb -D "$work/data" -U postgres -A trust >/dev/null
pg_ctl -D "$work/data" -o "-k $work -c listen_addresses=''" -l "$work/log" -w start >/dev/null
export PGHOST="$work" PGPORT=5432 PGUSER=postgres PGDATABASE=postgres
run() {
    sed -E 's/^create extension if not exists pg_net.*$/-- pg_net supplied by Tower test stubs/' "$1" > "$work/current.sql"
    if ! psql -X -q -v ON_ERROR_STOP=1 -f "$work/current.sql" > "$work/out" 2>&1; then
        echo "Failed: $1" >&2
        tail -70 "$work/out" >&2
        return 1
    fi
}
# What an admin changes in Tower on seeded rows: re-applying the schema must keep it.
admin_edits() {
    psql -X -q -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
update public.incident_feeds set enabled = false where url = 'https://api.depot.fdot.gov/wzdx-latest';
update public.venues set radius_m = 777, enabled = false where short_name = 'LEGOLAND';
SQL
}
run "$tower/supabase/tests/stubs.sql"
# Clone the Supabase substrate before either application schema is installed.
createdb -T postgres ios_standalone
PGDATABASE=ios_standalone run "$ios/supabase/schema.sql"
PGDATABASE=ios_standalone admin_edits
PGDATABASE=ios_standalone run "$ios/supabase/schema.sql"
PGDATABASE=ios_standalone run "$ios/supabase/tests/schema_compatibility.sql"
PGDATABASE=ios_standalone run "$ios/supabase/tests/sync_contract.sql"
PGDATABASE=ios_standalone run "$ios/supabase/tests/traffic_report_limits.sql"
PGDATABASE=ios_standalone run "$ios/supabase/tests/feedback_limits.sql"
PGDATABASE=ios_standalone run "$ios/supabase/tests/snapshot_size.sql"
# Hosted Supabase's postgres is not a superuser: every function SET clause must be one it can declare.
# The probe is Tower's (supabase/tests/hosted_role_test.sql); this copy may differ only in its comments.
if [[ ! -f "$tower/supabase/tests/hosted_role_test.sql" ]]; then
    echo "NOTICE: $tower has no supabase/tests/hosted_role_test.sql (Tower before kova-admin#4); the probe copy is not compared" >&2
elif ! diff <(grep -v '^--' "$ios/supabase/tests/hosted_role.sql") <(grep -v '^--' "$tower/supabase/tests/hosted_role_test.sql") >/dev/null; then
    echo "supabase/tests/hosted_role.sql differs from Tower's hosted_role_test.sql (beyond comments); copy it again" >&2
    exit 1
fi
PGDATABASE=ios_standalone run "$ios/supabase/tests/hosted_role.sql"
echo "iOS schema alone passed"

run "$tower/supabase/tests/fixtures/base_schema.sql"
for migration in "$tower"/supabase/migrations/*.sql; do
    case "$migration" in
        *_rollback.sql|*/0027_*) continue ;;
    esac
    run "$migration"
    case "$migration" in
        */0020_*) run "$tower/supabase/tests/fixtures/after_0020_cameras.sql" ;;
    esac
done
run "$tower/supabase/tests/fixtures/before_0027.sql"
run "$tower/supabase/migrations/0027_security_hardening.sql"
run "$tower/supabase/tests/0027_security_test.sql"
# The shared sync contract (sync_contract.sql). Tower adopts it on sec/hardening; until that lands
# its 0027 still clamps a future time to now, and only iOS's side can be checked.
if grep -q 'server_time=' "$tower/supabase/migrations/0027_security_hardening.sql" \
   && ! grep -q 'function public.sync_snapshots_touch' "$tower/supabase/migrations/0027_security_hardening.sql"; then
    run "$ios/supabase/tests/sync_contract.sql"
    echo "Tower 0027 alone keeps the sync contract"
    tower_contract=adopted
else
    echo "PENDING: Tower 0027 still clamps sync_snapshots.updated_at; the contract is checked once iOS is applied" >&2
    tower_contract=pending
fi
delete_rpc_definition() {
    psql -X -At -v ON_ERROR_STOP=1 -c "select pg_get_functiondef('public.delete_my_account()'::regprocedure)"
}
tower_delete_rpc="$(delete_rpc_definition)"
if [[ -n "$web" ]]; then
    run "$web/supabase/migrations/20261205140000_sync_snapshots_version.sql"
fi
run "$ios/supabase/schema.sql"
admin_edits
run "$ios/supabase/schema.sql"
run "$ios/supabase/tests/schema_compatibility.sql"
run "$ios/supabase/tests/sync_contract.sql"
if [[ "$(delete_rpc_definition)" != "$tower_delete_rpc" ]]; then
    echo "iOS replaced Tower's locked delete_my_account" >&2
    exit 1
fi
# Tower's own suite again, now over iOS. Nothing in it is skipped:
# - A suite that still asserts the clamp (Tower's contract commit not landed) has that block
#   replaced by the agreed contract in Tower's own helpers: the far-future write is refused with
#   23514, and the size cap is checked on a newer write (an unchanged time with new content is a
#   40001 conflict under newest-wins). Any other shape of that block fails the run.
# - With iOS installed, the suite's stand-in deletion RPCs would collide with the real ones, so
#   the real ones are used (Tower is replacing its authorize_account_deletion stub; until then
#   it is reported here).
awk -v contract="$tower_contract" '
    function fail(msg) { print "schema_compatibility.sh: " msg > "/dev/stderr"; bad = 1; exit 1 }
    pending_clamp == 1 { if ($0 !~ /^on conflict \(user_id\)/) fail("unexpected clamp block (line 2)"); pending_clamp++; next }
    pending_clamp == 2 { if ($0 !~ /never lands in the future/) fail("unexpected clamp block (line 3)"); pending_clamp++; next }
    pending_clamp == 3 {
        if ($0 !~ /oversized sync snapshots are refused/) fail("unexpected clamp block (line 4)")
        print "select test.err($$insert into public.sync_snapshots (user_id, favorites, recents, updated_at) values (" user ", '\''[]'\'', '\''[]'\'', now() + interval '\''10 years'\'') on conflict (user_id) do update set favorites = excluded.favorites, updated_at = excluded.updated_at$$, '\''23514'\'', '\''a far-future sync write is refused, never clamped (shared contract)'\'');"
        print "insert into public.sync_snapshots (user_id, favorites, recents, updated_at) values (" user ", '\''[]'\'', '\''[]'\'', clock_timestamp()) on conflict (user_id) do update set favorites = excluded.favorites, updated_at = excluded.updated_at;"
        print "select test.ok((select updated_at <= now() + interval '\''5 minutes'\'' from public.sync_snapshots), '\''sync updated_at stays inside the 5-minute contract tolerance'\'');"
        print "select test.err($$update public.sync_snapshots set updated_at = clock_timestamp() + interval '\''1 second'\'', favorites = (select jsonb_agg(repeat(md5(g::text), 40)) from generate_series(1, 2000) g)$$, '\''23514'\'', '\''oversized sync snapshots are refused'\'');"
        pending_clamp = 0; replaced++; next
    }
    /^insert into public.sync_snapshots .*10 years/ {
        if (contract == "adopted") fail("Tower adopted the contract but its suite still asserts the clamp")
        match($0, /values \('\''[0-9a-f-]+'\''/); user = substr($0, RSTART + 8, RLENGTH - 8)
        pending_clamp = 1; next
    }
    /^create function public.delete_account_queuing_revocation\(/ { skip = 2 }
    /^create function public.authorize_account_deletion\(target uuid, caller_session_id uuid, caller_aal text\)$/ {
        print "authorize_account_deletion stub collision: Tower suite creates one beside the iOS RPC; using the real one" > "/dev/stderr"
        skip = 2
    }
    /^drop function public.authorize_account_deletion\(uuid, uuid, text\);$/ { next }
    skip { skip--; next }
    { print }
    END {
        if (bad) exit 1
        if (pending_clamp) { print "schema_compatibility.sh: clamp block cut short" > "/dev/stderr"; exit 1 }
        if (contract == "pending" && replaced != 1) { print "schema_compatibility.sh: Tower clamps but its clamp assertion was not found" > "/dev/stderr"; exit 1 }
    }
' \
    "$tower/supabase/tests/0027_security_test.sql" > "$work/tower_after_ios.sql"
run "$work/tower_after_ios.sql"
run "$ios/supabase/tests/sync_contract.sql"
run "$ios/supabase/tests/hosted_role.sql"
echo "Tower 0027 followed by iOS schema passed"

# Tower's RPC is kept only with its lock ahead of the Apple check, not merely somewhere in it: a
# version locking after that check is replaced by iOS's (which schema_compatibility.sql checks).
psql -X -q -v ON_ERROR_STOP=1 <<'SQL'
do $$
declare
    def text := pg_get_functiondef('public.delete_my_account()'::regprocedure);
    lock_line text := 'perform 1 from auth.users where id = auth.uid() for update;';
    sweep_line text := 'perform kova_private.forget_account_feedback(auth.uid());';
begin
    if strpos(def, lock_line) = 0 or strpos(def, sweep_line) = 0 then
        raise exception 'fixture: Tower''s delete_my_account no longer has the expected lock and sweep lines';
    end if;
    execute replace(replace(def, lock_line, ''), sweep_line, lock_line || E'\n    ' || sweep_line);
end $$;
SQL
run "$ios/supabase/schema.sql"
if [[ "$(delete_rpc_definition)" != *assert_account_deletion_allowed* ]]; then
    echo "iOS kept a Tower delete_my_account that locks after its Apple check" >&2
    exit 1
fi
run "$ios/supabase/tests/schema_compatibility.sql"
echo "Tower RPC locking late is replaced"

# A comment naming the lock ahead of a late real lock doesn't pass for it: the check reads the
# definition with `--` and `/* */` comments stripped, nested block comments included. Tower's own
# definition comes back first (and is kept), then each commented variant must be replaced.
psql -X -q -v ON_ERROR_STOP=1 -c "$tower_delete_rpc" >/dev/null
run "$ios/supabase/schema.sql"
if [[ "$(delete_rpc_definition)" != "$tower_delete_rpc" ]]; then
    echo "iOS replaced Tower's restored, locked delete_my_account" >&2
    exit 1
fi
for early_comment in \
    '-- lock first: perform 1 from auth.users where id = auth.uid() for update;' \
    '/* lock first: perform 1 from auth.users where id = auth.uid() for update; */' \
    '/* outer /* inner */ lock first: perform 1 from auth.users where id = auth.uid() for update; */'; do
    psql -X -q -v ON_ERROR_STOP=1 -c "$tower_delete_rpc" >/dev/null
    psql -X -q -v ON_ERROR_STOP=1 -v early="$early_comment" <<'SQL'
set kova_test.early = :'early';
do $$
declare
    def text := pg_get_functiondef('public.delete_my_account()'::regprocedure);
    lock_line text := 'perform 1 from auth.users where id = auth.uid() for update;';
    sweep_line text := 'perform kova_private.forget_account_feedback(auth.uid());';
    early text := current_setting('kova_test.early');
begin
    if strpos(def, lock_line) = 0 or strpos(def, sweep_line) = 0 then
        raise exception 'fixture: Tower''s delete_my_account no longer has the expected lock and sweep lines';
    end if;
    -- The comment where the lock was; the real lock moved after the sweep (and the Apple check).
    execute replace(replace(def, lock_line, early), sweep_line, sweep_line || E'\n    ' || lock_line);
end $$;
SQL
    run "$ios/supabase/schema.sql"
    if [[ "$(delete_rpc_definition)" != *assert_account_deletion_allowed* ]]; then
        echo "iOS kept a Tower delete_my_account whose only early lock is a comment: $early_comment" >&2
        exit 1
    fi
    run "$ios/supabase/tests/schema_compatibility.sql"
done
echo "A commented-out early lock doesn't pass for one"

# Simulate the overlapping definitions from an older iOS overlay.
psql -X -q -v ON_ERROR_STOP=1 <<'SQL'
alter function public.speed_limits_in_box(double precision,double precision,double precision,double precision,integer)
    security invoker;
do $$
begin
    execute replace(pg_get_functiondef('public.delete_my_account()'::regprocedure),
        'perform 1 from auth.users where id = auth.uid() for update;', '');
end $$;
drop policy "Anyone can upload feedback screenshots" on storage.objects;
create policy "Anyone can upload feedback screenshots" on storage.objects for insert to anon, authenticated
    with check (bucket_id = 'feedback-screenshots');
-- An earlier Tower 0027's clamp: re-applying iOS must restore the shared contract.
create or replace function public.sync_snapshots_touch()
returns trigger language plpgsql set search_path = ''
as $$ begin new.updated_at := least(coalesce(new.updated_at, now()), now()); return new; end $$;
create trigger sync_snapshots_touch before insert or update on public.sync_snapshots
    for each row execute function public.sync_snapshots_touch();
SQL
run "$ios/supabase/schema.sql"
run "$ios/supabase/tests/schema_compatibility.sql"
run "$ios/supabase/tests/sync_contract.sql"
run "$work/tower_after_ios.sql"
echo "Repair of older iOS overrides passed"
if [[ "$tower_contract" == pending ]]; then
    echo "PENDING: Tower's sync contract (sec/hardening) has not landed; rerun once it has" >&2
fi
