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
PGDATABASE=ios_standalone run "$ios/supabase/tests/traffic_report_limits.sql"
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
if [[ "$(delete_rpc_definition)" != "$tower_delete_rpc" ]]; then
    echo "iOS replaced Tower's locked delete_my_account" >&2
    exit 1
fi
# The 0027 suite expects a far-future write to be clamped. The iOS contract refuses it
# instead. The iOS test above checks that refusal and exercises the size cap on a newer write.
# With iOS already installed, the Apple test can use the real RPC instead of creating a stub.
awk '
    /^insert into public.sync_snapshots .*10 years/ { skip=4 }
    /^create function public.delete_account_queuing_revocation\(/ { skip=2 }
    skip { skip--; next }
    { print }
' \
    "$tower/supabase/tests/0027_security_test.sql" > "$work/tower_after_ios.sql"
run "$work/tower_after_ios.sql"
echo "Tower 0027 followed by iOS schema passed"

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
SQL
run "$ios/supabase/schema.sql"
run "$ios/supabase/tests/schema_compatibility.sql"
run "$work/tower_after_ios.sql"
echo "Repair of older iOS overrides passed"
