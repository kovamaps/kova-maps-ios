-- One camera import session: a temporary kova_import schema and login role through which
-- cameras_import.py --upload publishes rows into public.enforcement_cameras (enforcement_cameras.sql).
-- Nothing here is part of the schema; camera_import_session_end.sql drops it all afterwards.
--
-- Run as postgres with four psql variables, sent on stdin so no secret reaches a process list:
--   token_sha256  hex sha256 of the session's KOVA_IMPORT_TOKEN
--   verifier      the SCRAM-SHA-256 verifier of a fresh random password for kova_camera_importer
--                 (cameras_import.py --scram-verifier < password-file); the server stores and
--                 logs only that, and KOVA_IMPORT_DSN carries the password. (A clear password sent
--                 here by mistake is refused below, but has then reached the server.)
--   sources       the sources the session may read and publish, comma-separated (dc_ddot)
--   valid_until   when the session ends, e.g. 2026-11-29T18:00Z: at most 24 hours ahead. The login
--                 stops then, and check_token refuses every call after it, also on a connection
--                 opened before it.
--
-- The token reaches the server as a startup option of each importer connection (PGOPTIONS, see
-- the psql() function in cameras_import.py) and every kova_import call reads it with current_setting, so no statement
-- carries it: pg_stat_activity and statement logs never show it. It is worthless without the
-- login, and both end with the session;
-- KOVA_IMPORT_DSN must use sslmode=verify-full with Supabase's CA for a remote host.
--   { printf "\\set token_sha256 '%s'\n\\set verifier '%s'\n\\set valid_until '%s'\n\\set sources '%s'\n" \
--       "$SHA" "$VERIFIER" "$UNTIL" "$SOURCES"        # SOURCES: e.g. dc_ddot (comma-separated)
--     cat camera_import_session.sql; } | psql -X -v ON_ERROR_STOP=1
-- (the admin connection comes from libpq's environment, e.g. PGHOST and PGPASSWORD.)
--
-- camera_import_session_end.sql ends the importer's open connections. As a superuser that just
-- works; on Supabase, postgres is not one, and it needs membership in pg_signal_backend
-- (Supabase grants it by default; check with: select pg_has_role('pg_signal_backend', 'member')).
--
-- This script and camera_import_session_end.sql also run over a direct connection (PGHOST
-- db.<ref>.supabase.co, port 5432): the end script keeps a session setting across statements.
--
-- KOVA_IMPORT_DSN must reach Postgres directly (db.<ref>.supabase.co:5432), not through the
-- transaction-mode pooler (6543): the importer sends the token as a startup option
-- (PGOPTIONS -c kova.token=...), never in a statement, and publish needs its statement to be its
-- own transaction under the role's timeouts. A pooler that drops startup options makes every call
-- refused, safely. --plan's preflight checks all of it over the same path.
--
-- p_unplaced (cameras the publisher lists without a usable point) is the importer's report: the
-- server cannot know it, and a caller that leaves a camera out of it is only held to the 10% rule.
--
-- Nothing is reachable from PostgREST: the schema is not exposed, and every grant is revoked from
-- public, anon and authenticated before the transaction ends. The tests in
-- test_cameras_import_sql.py run this file against a throwaway local Postgres.

\set ON_ERROR_STOP 1
\if :{?token_sha256}
  \if :{?verifier}
    \if :{?valid_until}
      \if :{?sources}
        \set ok 1
      \endif
    \endif
  \endif
\endif
\if :{?ok}
\else
  \echo 'set token_sha256, verifier, valid_until and sources first'
  select 'set token_sha256, verifier, valid_until and sources first'::int;   -- fails, so psql exits 3
\endif
-- sources: the sources this session may publish, comma-separated SOURCES keys (dc_ddot,va_arlington).
select :'sources' ~ '^[a-z][a-z0-9_]*(,[a-z][a-z0-9_]*)*$' as sources_ok \gset
\if :sources_ok
\else
  select 'sources must be comma-separated source names'::int;
\endif

-- Only a SCRAM verifier is accepted (Postgres stores it as given); a clear password would be
-- stored by the server and could reach its log.
-- Its two keys must decode to 32 bytes each: a malformed one would be taken as a clear password.
select :'verifier' ~ '^SCRAM-SHA-256\$[1-9][0-9]{3,6}:([A-Za-z0-9+/]{4})+(|[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)\$[A-Za-z0-9+/]{43}=:[A-Za-z0-9+/]{43}=$'
   and length(decode(split_part(split_part(:'verifier', '$', 3), ':', 1), 'base64')) = 32
   and length(decode(split_part(split_part(:'verifier', '$', 3), ':', 2), 'base64')) = 32 as is_verifier \gset
\if :is_verifier
\else
  select 'verifier is not a SCRAM-SHA-256 verifier'::int;   -- fails, so psql exits 3
\endif
-- With its offset spelled out (a bare time would be read in this session's TimeZone).
select :'valid_until' ~ '[T ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)$'
   and :'valid_until'::timestamptz between now() and now() + interval '24 hours' as soon_enough \gset
\if :soon_enough
\else
  select 'valid_until must be within the next 24 hours, with its offset (Z or +hh:mm)'::int;
\endif

begin;
-- Setup and teardown (camera_import_session_end.sql) take this lock, so one cannot run inside the
-- other. The importer login has no privilege on the table itself, but publish (security definer)
-- takes SHARE ROW EXCLUSIVE on it for the importer, which conflicts with this lock: teardown
-- therefore ends the importer's connections before it waits here. A wait for it fails after
-- 30 s instead of hanging.
set local lock_timeout = '30s';
lock table public.enforcement_cameras in share update exclusive mode;
create role kova_camera_importer login password :'verifier' valid until :'valid_until'
  noinherit connection limit 3;
-- A statement is cancelled by the server before psql's own 300 s timeout gives up on it, so a call
-- the importer reported as lost is not still waiting on a lock to publish later.
alter role kova_camera_importer set statement_timeout = '240s';
alter role kova_camera_importer set idle_in_transaction_session_timeout = '60s';
create schema kova_import;
revoke all on schema kova_import from public, anon, authenticated, service_role;
grant usage on schema kova_import to kova_camera_importer;

-- The session's token, as its sha256, and when it ends; one row.
create table kova_import.session (token_sha256 text not null check (token_sha256 ~ '^[0-9a-f]{64}$'),
  valid_until timestamptz not null);
insert into kova_import.session values (:'token_sha256', :'valid_until');
-- The sources this session may stage and publish; any other is refused, whatever its digest.
create table kova_import.allowed_source (source text primary key);
insert into kova_import.allowed_source select regexp_split_to_table(:'sources', ',');
-- Each import id belongs to the one source it was first staged for, and carries when its rows
-- were downloaded.
create table kova_import.camera_import (import_id uuid primary key, source text not null,
  fetched_at timestamptz not null);
create table kova_import.camera_stage (import_id uuid not null references kova_import.camera_import,
  id text not null, row jsonb not null, primary key (import_id, id));
create table kova_import.camera_publish (import_id uuid primary key, source text not null, n int not null,
  fetched_at timestamptz not null, at timestamptz not null default now());
revoke all on all tables in schema kova_import from public, anon, authenticated, service_role;

-- VALID UNTIL only stops new logins, so the deadline is checked here too, on the clock (not the
-- transaction's start), for a connection held open across it.
create function kova_import.check_token(p_token text) returns void language plpgsql
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
declare s kova_import.session;
begin
  -- At READ COMMITTED each statement sees what is committed when it starts, so a session ended by
  -- camera_import_session_end.sql is refused at once; an older snapshot could still show it open.
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'kova_import runs only at READ COMMITTED, not %', current_setting('transaction_isolation');
  end if;
  select * into s from kova_import.session
  where p_token is not null and token_sha256 = encode(sha256(convert_to(p_token, 'UTF8')), 'hex');
  if not found then
    raise exception 'refused';
  end if;
  if clock_timestamp() >= s.valid_until then
    raise exception 'refused: the session ended at %', s.valid_until;
  end if;
end $$;

-- The functions below run as their owner. If row security applied to it, they would see no live
-- rows: --plan would report every camera as added and publish would find nothing to guard. On
-- Supabase the owner (postgres) has BYPASSRLS; this refuses to run where it does not.
create function kova_import.check_owner() returns void language plpgsql
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
begin
  if row_security_active('public.enforcement_cameras') then
    raise exception 'refused: row security applies to % on enforcement_cameras, so it would see no rows',
      current_user;
  end if;
end $$;

-- Why a live camera kept under its id changes materially, or null: another kind, another speed
-- limit, a direction gained, lost or turned more than 10 degrees, or a move of more than 10 m.
-- This is the only definition: --plan and upload ask the database (kova_import.changes) and
-- publish applies the same function under its lock, so the importer and the server cannot
-- disagree at a threshold. A new name alone is not material (--plan lists it).
create function kova_import.change_reason(c public.enforcement_cameras, r jsonb) returns text
language sql stable set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select case
    when c.kind is distinct from r->>'kind' then c.kind || ' -> ' || coalesce(r->>'kind', 'none')
    when c.mph is distinct from (r->>'mph')::numeric::int
      then 'limit ' || coalesce(c.mph::text, 'none') || ' -> ' || coalesce(r->>'mph', 'none') || ' mph'
    when (c.travel_bearing is null) <> (jsonb_typeof(r->'travel_bearing') is distinct from 'number')
      or (c.travel_bearing is not null and
          least(mod(abs(c.travel_bearing - (r->>'travel_bearing')::float8)::numeric, 360),
                360 - mod(abs(c.travel_bearing - (r->>'travel_bearing')::float8)::numeric, 360)) > 10)
      then 'direction ' || coalesce(c.travel_bearing::text, 'none') || ' -> '
           || coalesce(case when jsonb_typeof(r->'travel_bearing') = 'number' then r->>'travel_bearing' end, 'none')
    when sqrt(power(c.lat - (r->>'lat')::float8, 2)
              + power((c.lon - (r->>'lon')::float8) * cos(radians(c.lat)), 2)) * 111000 > 10
      then 'moved ' || round((sqrt(power(c.lat - (r->>'lat')::float8, 2)
              + power((c.lon - (r->>'lon')::float8) * cos(radians(c.lat)), 2)) * 111000)::numeric) || ' m'
  end
$$;

-- A camera's values as an approval binds them, exactly as stored (Postgres prints a float8 in its
-- shortest exact form): kind, point, direction, limit and name (as JSON, so a quote or newline in
-- it cannot split the line).
-- Approval lines are built only here, so the importer never formats them.
create function kova_import.row_text(p_kind text, p_lat float8, p_lon float8, p_bearing float8, p_mph int,
  p_name text) returns text language sql stable set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select coalesce(p_kind, 'none') || ' ' || p_lat::text || ',' || p_lon::text
      || ' dir ' || coalesce(p_bearing::text, 'none')
      || ' limit ' || coalesce(p_mph::text, 'none') || ' ' || coalesce(to_json(p_name)::text, 'null')
$$;
create function kova_import.row_text(c public.enforcement_cameras) returns text
language sql stable set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select kova_import.row_text(c.kind, c.lat, c.lon, c.travel_bearing, c.mph, c.name)
$$;
create function kova_import.row_text(r jsonb) returns text
language sql stable set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select kova_import.row_text(r->>'kind', (r->>'lat')::float8, (r->>'lon')::float8,
                              (r->>'travel_bearing')::float8, (r->>'mph')::numeric::int, r->>'name')
$$;
-- The line an approval binds for a removed camera ("-id values") and a changed one
-- ("~id values before -> values after").
create function kova_import.removed_line(c public.enforcement_cameras) returns text
language sql stable set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select '-' || c.id || ' ' || kova_import.row_text(c)
$$;
create function kova_import.changed_line(c public.enforcement_cameras, r jsonb) returns text
language sql stable set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select '~' || c.id || ' ' || kova_import.row_text(c) || ' -> ' || kova_import.row_text(r)
$$;

-- The digest an approval names: its lines (added, removed, changed, renamed and nudged cameras with their
-- values), each with backslashes doubled and newlines written as \n (so the joined text splits
-- back into exactly those lines, whatever an id holds), sorted
-- by bytes (collate "C", as the importer sorts), joined by newlines; the first 32 hex (128 bits) of their
-- sha256 (cameras_import.approval_digest).
create function kova_import.digest(p_lines text[]) returns text
language sql stable set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select left(encode(sha256(convert_to(coalesce(string_agg(x, E'\n' order by x collate "C"), ''), 'UTF8')),
              'hex'), 32)
  from (select replace(replace(l, E'\\', E'\\\\'), E'\n', E'\\n') x   -- escaped: a newline in an
        from unnest(p_lines) l) e                                     -- id cannot fake a second line
$$;

-- A fingerprint of every live camera of p_source with all its values at full precision: publish
-- refuses unless it is what the importer read, so no edit made since (however small, to any
-- camera of the source) is overwritten unseen.
create function kova_import.snapshot(p_source text) returns text language sql stable
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select encode(sha256(convert_to(coalesce(string_agg(
    jsonb_build_array(c.id, c.kind, c.lat, c.lon, c.travel_bearing, c.mph, c.name)::text, E'\n'
    order by c.id collate "C"), ''), 'UTF8')), 'hex')                  -- all 64 hex: no one types it
  from public.enforcement_cameras c where c.source = p_source
$$;

-- Refuses a source this session was not set up for (reads included).
create function kova_import.check_source(p_source text) returns void language plpgsql
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
begin
  if not exists (select 1 from kova_import.allowed_source where source = p_source) then
    raise exception 'source % is not one this session may publish', p_source;
  end if;
end $$;

-- The source's live cameras, read once: {snapshot, cameras: [{id, line}]}, line being the
-- approval line if the camera were removed.
create function kova_import.live_rows(p_token text, p_source text) returns json language plpgsql
security definer set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
begin
  perform kova_import.check_token(p_token);
  perform kova_import.check_owner();
  perform kova_import.check_source(p_source);
  return json_build_object('snapshot', kova_import.snapshot(p_source),
    'cameras', (select coalesce(json_agg(json_build_object('id', c.id, 'line', kova_import.removed_line(c))
                                         order by c.id collate "C"), '[]')
                from public.enforcement_cameras c where c.source = p_source));
end $$;

-- How rows of an import meet the live cameras of p_source, one line each for the approval:
-- added ("+id values"), changed materially ("~id values before -> values after", with why),
-- renamed and otherwise not materially changed, and nudged (values changed below the material
-- thresholds, name kept), both "=id values before -> values after". Every line is in the approval
-- digest, which binds them whenever an approval is passed; nudged ones count toward approval only
-- once they are more than 10% of the source by themselves. Rows the same as their live camera
-- are left out.
create function kova_import.row_changes(p_source text, p_rows jsonb)
returns table (op text, id text, why text, line text) language sql stable
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select case when c.id is null then 'added' when w.why is not null then 'changed'
              when c.name is distinct from r->>'name' then 'renamed' else 'nudged' end,
         r->>'id', w.why,
         case when c.id is null then '+' || (r->>'id') || ' ' || kova_import.row_text(r)
              when w.why is not null then kova_import.changed_line(c, r)
              else '=' || c.id || ' ' || kova_import.row_text(c) || ' -> ' || kova_import.row_text(r) end
  from jsonb_array_elements(p_rows) r
  left join public.enforcement_cameras c on c.source = p_source and c.id = r->>'id'
  left join lateral (select kova_import.change_reason(c, r) why where c.id is not null) w on true
  where c.id is null or w.why is not null or kova_import.row_text(c) <> kova_import.row_text(r)
$$;

-- p_rows (a batch of a planned import) as kova_import.row_changes sees them: {added, changed,
-- renamed, nudged: [{id, why, line}]}. Refuses a batch repeating an id, or an id live under another
-- source (the key is global; publish would fail on it). Reads; writes nothing.
create function kova_import.changes(p_token text, p_source text, p_rows jsonb, p_seen text) returns json language plpgsql
security definer set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
declare clash text; now_seen text; result json;
begin
  perform kova_import.check_token(p_token);
  perform kova_import.check_owner();
  perform kova_import.check_source(p_source);
  -- One read for the whole plan: every batch is measured against the snapshot live_rows returned.
  if p_seen is distinct from kova_import.snapshot(p_source) then
    raise exception 'the live rows changed while the plan read them; plan again';
  end if;
  if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'bad arguments'; end if;
  perform kova_import.check_ids(p_rows);
  if (select count(distinct r->>'id') <> count(*) from jsonb_array_elements(p_rows) r) then
    raise exception 'an id repeated within the batch';
  end if;
  select c.id || ' (' || c.source || ')' into clash from jsonb_array_elements(p_rows) r
  join public.enforcement_cameras c on c.id = r->>'id' and c.source <> p_source limit 1;
  if found then raise exception 'id % is live under another source', clash; end if;
  -- The snapshot and the lines in one statement (one MVCC snapshot: both functions are STABLE),
  -- so a writer committing while this runs cannot make the lines differ from the snapshot checked.
  select kova_import.snapshot(p_source), (select json_build_object(
    'added', coalesce(json_agg(json_build_object('id', x.id, 'line', x.line) order by x.id collate "C")
                      filter (where x.op = 'added'), '[]'),
    'changed', coalesce(json_agg(json_build_object('id', x.id, 'why', x.why, 'line', x.line) order by x.id collate "C")
                        filter (where x.op = 'changed'), '[]'),
    'renamed', coalesce(json_agg(json_build_object('id', x.id, 'line', x.line) order by x.id collate "C")
                        filter (where x.op = 'renamed'), '[]'),
    'nudged', coalesce(json_agg(json_build_object('id', x.id, 'line', x.line) order by x.id collate "C")
                       filter (where x.op = 'nudged'), '[]'))
    from kova_import.row_changes(p_source, p_rows) x)
  into now_seen, result;
  if p_seen is distinct from now_seen then
    raise exception 'the live rows changed while the plan read them; plan again';
  end if;
  return result;
end $$;

-- Whether this session runs under the role's timeouts (statement 240 s, idle in transaction 60 s),
-- neither turned off nor loosened; publish requires it.
create function kova_import.timeouts_ok() returns boolean language sql stable
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
  select current_setting('statement_timeout') not in ('0', '')
     and current_setting('statement_timeout')::interval <= interval '240 s'
     and current_setting('idle_in_transaction_session_timeout') not in ('0', '')
     and current_setting('idle_in_transaction_session_timeout')::interval <= interval '60 s'
$$;

-- Refuses rows whose id has a control character or whose kind is not one the table takes: an id
-- or kind goes verbatim into an approval line, and a newline in it could make one row read as two.
create function kova_import.check_ids(p_rows jsonb) returns void language plpgsql
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
begin
  if exists (select 1 from jsonb_array_elements(p_rows) r
             where r->>'id' is null or r->>'id' ~ '[[:cntrl:]]' or r->>'id' = ''
                -- whitespace at an end, as Python's str.strip sees it (control characters are above)
                or r->>'id' ~ '^[ \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]|[ \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]$'
                or r->>'kind' is null
                or jsonb_typeof(r->'lat') is distinct from 'number' or jsonb_typeof(r->'lon') is distinct from 'number'
                or r->>'kind' not in ('speed', 'red_light', 'average_speed', 'stop_sign', 'bus_lane')) then
    raise exception 'a row with an id holding a control character or space at an end, an unknown kind, or no numeric point';
  end if;
end $$;

-- What --plan checks before an upload spends the session, over the same connection path: the
-- isolation level, timeouts and own-transaction condition publish will see,
-- that this login may stage and publish, and the digest the database computes for p_lines (the
-- approval lines the importer got from live_rows and changes; it compares it with its own).
-- Reads nothing but the catalog and the session's token row.
create function kova_import.preflight(p_token text, p_lines jsonb)
returns json language plpgsql
security definer set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
begin
  perform kova_import.check_token(p_token);
  return json_build_object(
    'isolation', current_setting('transaction_isolation'),
    'timeouts_ok', kova_import.timeouts_ok(),
    'own_transaction', transaction_timestamp() = statement_timestamp(),   -- as publish requires
    'owner_sees_rows', not row_security_active('public.enforcement_cameras'),   -- check_owner
    'no_prepared_transactions', current_setting('max_prepared_transactions') = '0',   -- as publish requires
    'can_stage', has_function_privilege(session_user,
                   'kova_import.stage(text, uuid, text, timestamptz, jsonb)', 'execute'),
    'can_publish', has_function_privilege(session_user,
                   'kova_import.publish(text, uuid, text, int, jsonb, text, jsonb, text, jsonb)', 'execute'),
    'digest', kova_import.digest(array(select jsonb_array_elements_text(p_lines))));
end $$;

-- Stages one batch of an import. Re-sending a batch is a no-op. Refused: an import id first
-- staged for another source or another download time, a row of another source or without id,
-- the same id with other content, and a batch for an import already published.
create function kova_import.stage(p_token text, p_import uuid, p_source text, p_fetched_at timestamptz,
  p_rows jsonb)
returns int language plpgsql security definer set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
declare owner kova_import.camera_import;
begin
  perform kova_import.check_token(p_token);
  if p_import is null or p_source is null or p_fetched_at is null
     or jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'bad arguments';
  end if;
  perform pg_advisory_xact_lock(hashtext('kova_import:' || p_import::text));
  perform kova_import.check_token(p_token);   -- again: the session may have ended while it waited
  if p_fetched_at > now() + interval '1 minute' then
    raise exception 'fetched % is in the future', p_fetched_at;
  end if;
  if exists (select 1 from kova_import.camera_publish where import_id = p_import) then
    raise exception 'import % already published', p_import;
  end if;
  insert into kova_import.camera_import values (p_import, p_source, p_fetched_at)
  on conflict (import_id) do nothing;
  select * into owner from kova_import.camera_import where import_id = p_import;
  perform kova_import.check_source(p_source);
  if owner.source <> p_source or owner.fetched_at <> p_fetched_at then
    raise exception 'import % is for % fetched %, not % fetched %', p_import, owner.source,
      owner.fetched_at, p_source, p_fetched_at;
  end if;
  if exists (select 1 from jsonb_array_elements(p_rows) r where r->>'source' is distinct from p_source
             or r->>'id' is null) then
    raise exception 'rows of another source or without id';
  end if;
  perform kova_import.check_ids(p_rows);
  if (select count(distinct r->>'id') <> count(*) from jsonb_array_elements(p_rows) r) then
    raise exception 'an id repeated within the batch';
  end if;
  if exists (select 1 from jsonb_array_elements(p_rows) r join kova_import.camera_stage s
             on s.import_id = p_import and s.id = r->>'id' where s.row is distinct from r) then
    raise exception 'id staged twice with different content';
  end if;
  insert into kova_import.camera_stage (import_id, id, row)
  select p_import, r->>'id', r from jsonb_array_elements(p_rows) r
  on conflict (import_id, id) do nothing;
  return (select count(*) from kova_import.camera_stage where import_id = p_import);
end $$;

-- Swaps an import in for its live source in one transaction, under a per-source lock (and the
-- import's own, so no batch lands while it runs). Refused: an import staged for another source;
-- one downloaded before an import of the source already published in this session (a stalled run must not put
-- back older rows); a count other than p_expected; a point out of range or a direction that is
-- not a number in [0, 360); live rows it would remove that are not exactly p_removed, or kept
-- rows it would change materially (change_reason) that are not exactly p_changed (both
-- required: the sets the importer reported, so nothing published since is lost or moved unseen);
-- any live camera of the source edited since this upload run read it (p_seen must equal
-- kova_import.snapshot, whatever the share; an edit made before the run, after a --plan, is
-- caught only by passing the plan's digest, which binds the values the plan showed); and
-- removing, changing, adding and renaming more than 10% of the live rows together (any at all
-- when none is live: a source's first import is approved whole), nudging more than 10% by
-- itself, or removing a camera the importer
-- says the publisher still lists without a point (p_unplaced), unless p_approved equals
-- kova_import.digest of their approval lines (removed_line and row_changes), which carry each
-- camera's values, name included, before and after, recomputed here (a p_approved that is not
-- that digest is refused at any share). p_approved is whatever the caller sends: the check proves
-- that this publish
-- adds, removes, changes and renames exactly the cameras, with exactly the values, that a --plan printed under
-- that digest, not that a person read them: any caller can compute it (changes() returns the
-- lines), so the review is the operator's, between --plan and --upload --allow-removed. A
-- correction made in the table is overwritten by the next import of its source (whose publisher
-- is the record); the snapshot only makes sure that import's plan was read after it.
-- Locks: the import's and the source's advisory locks (other publishes), then the table in SHARE
-- ROW EXCLUSIVE mode, so no other writer (a direct admin insert or update included) can change
-- the source between the checks and the swap; reads go on. The token is checked again after the
-- locks, so a session that ended while it waited cannot write. It runs only at READ COMMITTED, so
-- each statement after the locks sees what was committed before them (a REPEATABLE READ snapshot
-- taken before the lock could miss it). It refuses to run inside a transaction block begun by an
-- earlier statement, or with the role's timeouts loosened, and a deferred trigger on
-- camera_publish checks the deadline again at commit, so a publish that waited on a row lock past
-- it cannot commit. What remains possible for a caller holding the login and the token: sending
-- "begin; select kova_import.publish(...)" as one message, then SET CONSTRAINTS ... IMMEDIATE and
-- the timeouts off, and committing later. That publish passed every check before the deadline and
-- could have committed then; the hard end is camera_import_session_end.sql, which ends every
-- importer connection (and with it any such transaction and its table lock). That holds only
-- while max_prepared_transactions is 0 (Supabase's default): a prepared transaction outlives its
-- connection. Check with: show max_prepared_transactions.
-- Calling it again for a published import returns its
-- count without changing anything.
create function kova_import.publish(p_token text, p_import uuid, p_source text, p_expected int,
  p_removed jsonb, p_approved text, p_changed jsonb, p_seen text, p_unplaced jsonb default '[]') returns int language plpgsql security definer
set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
declare n int; live int; adding int; renaming int; nudging int; removing text[]; changing text[]; lines text[]; owner kova_import.camera_import; done kova_import.camera_publish;
begin
  perform kova_import.check_token(p_token);
  if p_import is null or p_source is null or p_expected is null
     or jsonb_typeof(p_removed) is distinct from 'array' or jsonb_typeof(p_changed) is distinct from 'array'
     or p_seen is null or jsonb_typeof(p_unplaced) is distinct from 'array' then
    raise exception 'bad arguments';
  end if;
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'publish runs only at READ COMMITTED, not %', current_setting('transaction_isolation');
  end if;
  -- A publish is its own transaction, under the role's timeouts: inside a transaction block the
  -- caller could hold its locks and commit after the deadline (see below). The test relies on the
  -- simple query protocol (psql's), where both timestamps are the message's arrival; a client
  -- using the extended protocol would be refused here.
  if transaction_timestamp() <> statement_timestamp() then
    raise exception 'publish runs only as a statement of its own, not inside a transaction block';
  end if;
  if not kova_import.timeouts_ok() then
    raise exception 'publish runs only under the role''s timeouts (statement 240 s, idle in transaction 60 s)';
  end if;
  -- A prepared transaction outlives its connection, so the session end could not stop one.
  if current_setting('max_prepared_transactions') <> '0' then
    raise exception 'publish runs only where max_prepared_transactions is 0';
  end if;
  perform pg_advisory_xact_lock(hashtext('kova_import:' || p_import::text));
  perform pg_advisory_xact_lock(hashtext('enforcement_cameras:' || p_source));
  lock table public.enforcement_cameras in share row exclusive mode;
  perform kova_import.check_token(p_token);   -- again: the session may have ended while it waited
  perform kova_import.check_owner();
  perform kova_import.check_source(p_source);
  select * into done from kova_import.camera_publish where import_id = p_import;
  if found then
    if done.source <> p_source then raise exception 'import % was %', p_import, done.source; end if;
    return done.n;
  end if;
  select * into owner from kova_import.camera_import where import_id = p_import;
  if not found or owner.source <> p_source then
    raise exception 'import % is for %, not %', p_import, owner.source, p_source;
  end if;
  if exists (select 1 from kova_import.camera_publish where source = p_source
             and fetched_at > owner.fetched_at) then
    raise exception 'a later download of % is already published', p_source;
  end if;
  select count(*) into n from kova_import.camera_stage where import_id = p_import;
  if n = 0 or n <> p_expected then raise exception 'staged %, expected %', n, p_expected; end if;
  if exists (select 1 from kova_import.camera_stage where import_id = p_import and (
       row->>'source' is distinct from p_source
       or jsonb_typeof(row->'lat') is distinct from 'number' or jsonb_typeof(row->'lon') is distinct from 'number'
       or not ((row->>'lat')::float8 between -90 and 90 and (row->>'lon')::float8 between -180 and 180)
       or not (row ? 'travel_bearing') or jsonb_typeof(row->'travel_bearing') not in ('null', 'number')
       or (jsonb_typeof(row->'travel_bearing') = 'number'
           and not ((row->>'travel_bearing')::float8 >= 0 and (row->>'travel_bearing')::float8 < 360))
       or not (row ? 'mph') or jsonb_typeof(row->'mph') not in ('null', 'number')
       or (jsonb_typeof(row->'mph') = 'number'
           and not (row->>'kind' in ('speed', 'average_speed') and (row->>'mph')::numeric between 5 and 85
                    and (row->>'mph')::numeric = trunc((row->>'mph')::numeric))))) then
    raise exception 'a staged row of another source, with a point out of range, a bad direction or a bad limit';
  end if;
  select count(*) into live from public.enforcement_cameras where source = p_source;
  -- collate "C": byte order, as the importer sorts; the database's own collation may not be
  select coalesce(array_agg(c.id order by c.id collate "C"), '{}') into removing from public.enforcement_cameras c
  where c.source = p_source
    and not exists (select 1 from kova_import.camera_stage s where s.import_id = p_import and s.id = c.id);
  if removing is distinct from (select coalesce(array_agg(x order by x collate "C"), '{}')
                                from jsonb_array_elements_text(p_removed) x) then
    raise exception 'the live rows changed: this would remove % rows, not the % reported',
      cardinality(removing), jsonb_array_length(p_removed);
  end if;
  select coalesce(array_agg(x.id order by x.id collate "C") filter (where x.op = 'changed'), '{}'),
         count(*) filter (where x.op = 'added'), count(*) filter (where x.op = 'renamed'),
         count(*) filter (where x.op = 'nudged'), coalesce(array_agg(x.line), '{}')
  into changing, adding, renaming, nudging, lines
  from kova_import.row_changes(p_source, (select coalesce(jsonb_agg(row), '[]') from kova_import.camera_stage
                                          where import_id = p_import)) x;
  if changing is distinct from (select coalesce(array_agg(x order by x collate "C"), '{}')
                                from jsonb_array_elements_text(p_changed) x) then
    raise exception 'the live rows changed: this would change % kept rows, not the % reported',
      cardinality(changing), jsonb_array_length(p_changed);
  end if;
  lines := lines || array(
    select case when c.id in (select jsonb_array_elements_text(p_unplaced))
                then '!' || substr(kova_import.removed_line(c), 2)    -- listed without a point
                else kova_import.removed_line(c) end
    from public.enforcement_cameras c where c.source = p_source and c.id = any(removing));
  if p_seen is distinct from kova_import.snapshot(p_source) then
    raise exception 'the live rows changed: a camera of % was edited since the importer read it', p_source;
  end if;
  if p_approved is not null and p_approved <> kova_import.digest(lines) then
    raise exception 'the approval % is not this publish''s digest', p_approved;
  end if;
  -- Nudges count once they move more than 10% of the source by themselves: small steps repeated
  -- over runs could otherwise shift a whole source without anyone looking.
  if (cardinality(removing) + cardinality(changing) + adding + renaming > live * 0.1
      or nudging > live * 0.1
      or removing && array(select jsonb_array_elements_text(p_unplaced)))
     and p_approved is null then
    raise exception 'removes %, changes %, adds %, renames % and nudges % of % live rows (% listed without a point) without approval of those cameras',
      cardinality(removing), cardinality(changing), adding, renaming, nudging, live,
      cardinality(array(select unnest(removing) intersect select jsonb_array_elements_text(p_unplaced)));
  end if;
  -- Kept rows are updated in place, so updated_at moves only for a camera whose values changed.
  if exists (select 1 from kova_import.camera_stage s join public.enforcement_cameras c on c.id = s.id
             where s.import_id = p_import and c.source <> p_source) then
    raise exception 'an id of this import is live under another source';
  end if;
  delete from public.enforcement_cameras where source = p_source and id = any(removing);
  insert into public.enforcement_cameras as c (id, source, kind, lat, lon, travel_bearing, mph, name)
  select row->>'id', p_source, row->>'kind', (row->>'lat')::float8, (row->>'lon')::float8,
         (row->>'travel_bearing')::float8, (row->>'mph')::numeric::int, row->>'name'
  from kova_import.camera_stage s where s.import_id = p_import
    and not exists (select 1 from public.enforcement_cameras l   -- unchanged: not touched, not locked
                    where l.id = s.id and l.source = p_source
                      and (l.kind, l.lat, l.lon, l.travel_bearing, l.mph, l.name) is not distinct from
                          (s.row->>'kind', (s.row->>'lat')::float8, (s.row->>'lon')::float8,
                           (s.row->>'travel_bearing')::float8, (s.row->>'mph')::numeric::int, s.row->>'name'))
  on conflict (id) do update set kind = excluded.kind, lat = excluded.lat, lon = excluded.lon,
    travel_bearing = excluded.travel_bearing, mph = excluded.mph, name = excluded.name, updated_at = now()
  where c.source = p_source         -- and only a camera whose values changed is written
    and (c.kind, c.lat, c.lon, c.travel_bearing, c.mph, c.name) is distinct from
        (excluded.kind, excluded.lat, excluded.lon, excluded.travel_bearing, excluded.mph, excluded.name);
  delete from kova_import.camera_stage where import_id = p_import;
  insert into kova_import.camera_publish (import_id, source, n, fetched_at)
  values (p_import, p_source, n, owner.fetched_at);
  return n;
end $$;

-- The deadline, again at commit: deferred, so it runs as the publishing transaction commits (see
-- publish for what SET CONSTRAINTS ... IMMEDIATE allows).
create function kova_import.check_deadline() returns trigger language plpgsql
security definer set search_path = pg_catalog, pg_temp set extra_float_digits = 1 as $$
begin
  if clock_timestamp() >= (select valid_until from kova_import.session) then
    raise exception 'refused: the session ended before the publish could commit';
  end if;
  return null;
end $$;
create constraint trigger deadline_at_commit after insert on kova_import.camera_publish
  deferrable initially deferred for each row execute function kova_import.check_deadline();

revoke all on all functions in schema kova_import from public, anon, authenticated, service_role;
grant execute on function kova_import.live_rows(text, text), kova_import.changes(text, text, jsonb, text),
  kova_import.preflight(text, jsonb),
  kova_import.stage(text, uuid, text, timestamptz, jsonb),
  kova_import.publish(text, uuid, text, int, jsonb, text, jsonb, text, jsonb) to kova_camera_importer;

-- NOINHERIT does not cover PUBLIC: the login can also call what PUBLIC may call and write what
-- PUBLIC may write, as anon can through the API. Lists, outside the system schemas, the
-- security-definer functions it can call (the others run with its own, empty, rights) and the
-- tables it can write, so the operator sees them.
do $$ declare f text; begin
  for f in select 'function ' || p.oid::regprocedure::text || case when p.prosecdef then ' (security definer)' else '' end
           from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname not in ('pg_catalog', 'information_schema', 'kova_import') and n.nspname !~ '^pg_'
             and p.prosecdef and has_schema_privilege('kova_camera_importer', n.oid, 'usage')
             and has_function_privilege('kova_camera_importer', p.oid, 'execute')
           union all
           select 'table ' || c.oid::regclass::text from pg_class c join pg_namespace n on n.oid = c.relnamespace
           where n.nspname not in ('pg_catalog', 'information_schema', 'kova_import') and n.nspname !~ '^pg_'
             and c.relkind in ('r', 'p', 'v') and has_schema_privilege('kova_camera_importer', n.oid, 'usage')
             and (has_table_privilege('kova_camera_importer', c.oid, 'insert, update, delete, truncate')
                  or has_any_column_privilege('kova_camera_importer', c.oid, 'insert, update'))
           order by 1 loop
    raise warning 'the importer login can reach %, through PUBLIC', f;
  end loop;
end $$;
commit;
