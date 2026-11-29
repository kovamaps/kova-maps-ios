-- One camera import session: a temporary kova_import schema and login role through which
-- cameras_import.py --upload publishes rows into public.enforcement_cameras (enforcement_cameras.sql).
-- Nothing here is part of the schema; camera_import_session_end.sql drops it all afterwards.
--
-- Run as postgres with three psql variables, sent on stdin so no secret reaches a process list:
--   token_sha256  hex sha256 of the session's KOVA_IMPORT_TOKEN
--   verifier      the SCRAM-SHA-256 verifier of a fresh random password for kova_camera_importer
--                 (cameras_import.py --scram-verifier < password-file); the server stores and
--                 logs only that, and KOVA_IMPORT_DSN carries the password. (A clear password sent
--                 here by mistake is refused below, but has then reached the server.)
--   valid_until   when the session ends, e.g. 2026-11-29T18:00Z: at most 24 hours ahead. The login
--                 stops then, and check_token refuses every call after it, also on a connection
--                 opened before it.
--
-- The token travels as a literal in each kova_import call, so a refused call (shrink, stale,
-- count) may write it to the server log. It is worthless without the login, and both end with
-- the session; use KOVA_IMPORT_DSN with sslmode=verify-full (Supabase's CA) where available.
--   { printf "\\set token_sha256 '%s'\n\\set verifier '%s'\n\\set valid_until '%s'\n" \
--       "$SHA" "$VERIFIER" "$UNTIL"
--     cat camera_import_session.sql; } | psql -X -v ON_ERROR_STOP=1
-- (the admin connection comes from libpq's environment, e.g. PGHOST and PGPASSWORD.)
--
-- Nothing is reachable from PostgREST: the schema is not exposed, and every grant is revoked from
-- public, anon and authenticated before the transaction ends. The tests in
-- test_cameras_import_sql.py run this file against a throwaway local Postgres.

\set ON_ERROR_STOP 1
\if :{?token_sha256}
  \if :{?verifier}
    \if :{?valid_until}
      \set ok 1
    \endif
  \endif
\endif
\if :{?ok}
\else
  \echo 'set token_sha256, verifier and valid_until first'
  select 'set token_sha256, verifier and valid_until first'::int;   -- fails, so psql exits 3
\endif

-- Only a SCRAM verifier is accepted (Postgres stores it as given); a clear password would be
-- stored by the server and could reach its log.
select :'verifier' ~ '^SCRAM-SHA-256\$[0-9]+:[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+$' as is_verifier \gset
\if :is_verifier
\else
  select 'verifier is not a SCRAM-SHA-256 verifier'::int;   -- fails, so psql exits 3
\endif
select :'valid_until'::timestamptz between now() and now() + interval '24 hours' as soon_enough \gset
\if :soon_enough
\else
  select 'valid_until must be within the next 24 hours'::int;
\endif

begin;
create role kova_camera_importer login password :'verifier' valid until :'valid_until'
  noinherit connection limit 2;
create schema kova_import;
revoke all on schema kova_import from public, anon, authenticated, service_role;
grant usage on schema kova_import to kova_camera_importer;

-- The session's token, as its sha256, and when it ends; one row.
create table kova_import.session (token_sha256 text not null check (token_sha256 ~ '^[0-9a-f]{64}$'),
  valid_until timestamptz not null);
insert into kova_import.session values (:'token_sha256', :'valid_until');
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
set search_path = pg_catalog, pg_temp as $$
declare s kova_import.session;
begin
  select * into s from kova_import.session
  where p_token is not null and token_sha256 = encode(sha256(convert_to(p_token, 'UTF8')), 'hex');
  if not found then
    raise exception 'refused';
  end if;
  if clock_timestamp() >= s.valid_until then
    raise exception 'refused: the session ended at %', s.valid_until;
  end if;
end $$;

-- Why a live camera kept under its id changes materially, or null: another kind, a direction
-- gained, lost or turned more than 10 degrees, or a move of more than 10 m. This is the only
-- definition: --plan and upload ask the database (kova_import.changes) and publish applies the
-- same function under its lock, so the importer and the server cannot disagree at a threshold.
create function kova_import.change_reason(c public.enforcement_cameras, r jsonb) returns text
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select case
    when c.kind is distinct from r->>'kind' then c.kind || ' -> ' || coalesce(r->>'kind', 'none')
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

-- The digest an approval names: the removed ids and, prefixed "~", the materially changed ones,
-- sorted by bytes (collate "C", as the importer sorts), joined by newlines; the first 12 hex of
-- their sha256 (cameras_import.removal_digest).
create function kova_import.digest(p_removed text[], p_changed text[]) returns text
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select left(encode(sha256(convert_to(coalesce(string_agg(x, E'\n' order by x collate "C"), ''), 'UTF8')),
              'hex'), 12)
  from (select unnest(p_removed) x union all select '~' || unnest(p_changed)) l
$$;

-- The source's live ids, as a JSON array, so the importer can report what a run removes.
create function kova_import.live_ids(p_token text, p_source text) returns json language plpgsql
security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform kova_import.check_token(p_token);
  return (select coalesce(json_agg(id order by id), '[]') from public.enforcement_cameras
          where source = p_source);
end $$;

-- Which of p_rows (a batch of a planned import) change a live camera of p_source kept under the
-- same id, and why (change_reason), as a JSON array of {id, why}. Reads; writes nothing.
create function kova_import.changes(p_token text, p_source text, p_rows jsonb) returns json language plpgsql
security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform kova_import.check_token(p_token);
  if jsonb_typeof(p_rows) is distinct from 'array' then raise exception 'bad arguments'; end if;
  return (select coalesce(json_agg(json_build_object('id', c.id, 'why', w.why) order by c.id collate "C"), '[]')
          from jsonb_array_elements(p_rows) r
          join public.enforcement_cameras c on c.source = p_source and c.id = r->>'id'
          cross join lateral (select kova_import.change_reason(c, r) why) w
          where w.why is not null);
end $$;

-- What --plan checks before an upload spends the session: the isolation level publish will see,
-- that this login may stage and publish, and the digest publish would compute for p_removed
-- and p_changed (the importer compares it with its own). Reads nothing but the catalog.
create function kova_import.preflight(p_token text, p_removed jsonb, p_changed jsonb default '[]')
returns json language plpgsql
security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform kova_import.check_token(p_token);
  return json_build_object(
    'isolation', current_setting('transaction_isolation'),
    'can_stage', has_function_privilege(session_user,
                   'kova_import.stage(text, uuid, text, timestamptz, jsonb)', 'execute'),
    'can_publish', has_function_privilege(session_user,
                   'kova_import.publish(text, uuid, text, int, jsonb, text, jsonb)', 'execute'),
    'digest', kova_import.digest(array(select jsonb_array_elements_text(p_removed)),
                                 array(select jsonb_array_elements_text(p_changed))));
end $$;

-- Stages one batch of an import. Re-sending a batch is a no-op. Refused: an import id first
-- staged for another source or another download time, a row of another source or without id,
-- the same id with other content, and a batch for an import already published.
create function kova_import.stage(p_token text, p_import uuid, p_source text, p_fetched_at timestamptz,
  p_rows jsonb)
returns int language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare owner kova_import.camera_import;
begin
  perform kova_import.check_token(p_token);
  if p_import is null or p_source is null or p_fetched_at is null
     or jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'bad arguments';
  end if;
  perform pg_advisory_xact_lock(hashtext('kova_import:' || p_import::text));
  if exists (select 1 from kova_import.camera_publish where import_id = p_import) then
    raise exception 'import % already published', p_import;
  end if;
  insert into kova_import.camera_import values (p_import, p_source, p_fetched_at)
  on conflict (import_id) do nothing;
  select * into owner from kova_import.camera_import where import_id = p_import;
  if owner.source <> p_source or owner.fetched_at <> p_fetched_at then
    raise exception 'import % is for % fetched %, not % fetched %', p_import, owner.source,
      owner.fetched_at, p_source, p_fetched_at;
  end if;
  if exists (select 1 from jsonb_array_elements(p_rows) r where r->>'source' is distinct from p_source
             or r->>'id' is null) then
    raise exception 'rows of another source or without id';
  end if;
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
-- one downloaded before an import of the source already published (a stalled run must not put
-- back older rows); a count other than p_expected; a non-finite or out-of-range point; live rows
-- it would remove that are not exactly p_removed, or kept rows it would change materially
-- (change_reason) that are not exactly p_changed (the sets the importer reported, so nothing
-- published since is lost or moved unseen); and removing plus changing more than 10% of the live
-- rows unless p_approved equals kova_import.digest of those two sets, recomputed here. p_approved
-- is whatever the caller sends: the check proves that this publish removes and changes exactly
-- the sets a --plan printed under that digest, not that a person read them. The review is the
-- operator's, between --plan and --upload --allow-removed. It runs only at READ
-- COMMITTED, so each statement after the locks sees what an earlier publish committed (a
-- REPEATABLE READ snapshot taken before the lock could miss it). Calling it again for a
-- published import returns its count without changing anything.
create function kova_import.publish(p_token text, p_import uuid, p_source text, p_expected int,
  p_removed jsonb, p_approved text, p_changed jsonb default '[]') returns int language plpgsql security definer
set search_path = pg_catalog, pg_temp as $$
declare n int; live int; removing text[]; changing text[]; owner kova_import.camera_import; done kova_import.camera_publish;
begin
  perform kova_import.check_token(p_token);
  if p_import is null or p_source is null or p_expected is null
     or jsonb_typeof(p_removed) is distinct from 'array' or jsonb_typeof(p_changed) is distinct from 'array' then
    raise exception 'bad arguments';
  end if;
  if current_setting('transaction_isolation') <> 'read committed' then
    raise exception 'publish runs only at READ COMMITTED, not %', current_setting('transaction_isolation');
  end if;
  perform pg_advisory_xact_lock(hashtext('kova_import:' || p_import::text));
  perform pg_advisory_xact_lock(hashtext('enforcement_cameras:' || p_source));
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
       or not ((row->>'lat')::float8 between -90 and 90 and (row->>'lon')::float8 between -180 and 180))) then
    raise exception 'a staged row of another source or with a point out of range';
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
  select coalesce(array_agg(c.id order by c.id collate "C"), '{}') into changing
  from public.enforcement_cameras c join kova_import.camera_stage s on s.import_id = p_import and s.id = c.id
  where c.source = p_source and kova_import.change_reason(c, s.row) is not null;
  if changing is distinct from (select coalesce(array_agg(x order by x collate "C"), '{}')
                                from jsonb_array_elements_text(p_changed) x) then
    raise exception 'the live rows changed: this would move, turn or re-kind % kept rows, not the % reported',
      cardinality(changing), jsonb_array_length(p_changed);
  end if;
  if live > 0 and cardinality(removing) + cardinality(changing) > live * 0.1
     and p_approved is distinct from kova_import.digest(removing, changing) then
    raise exception 'removes % and changes % of % live rows without approval of those sets',
      cardinality(removing), cardinality(changing), live;
  end if;
  delete from public.enforcement_cameras where source = p_source;
  insert into public.enforcement_cameras (id, source, kind, lat, lon, travel_bearing, mph, name)
  select row->>'id', p_source, row->>'kind', (row->>'lat')::float8, (row->>'lon')::float8,
         (row->>'travel_bearing')::float8, (row->>'mph')::int, row->>'name'
  from kova_import.camera_stage where import_id = p_import;
  delete from kova_import.camera_stage where import_id = p_import;
  insert into kova_import.camera_publish (import_id, source, n, fetched_at)
  values (p_import, p_source, n, owner.fetched_at);
  return n;
end $$;

revoke all on all functions in schema kova_import from public, anon, authenticated, service_role;
grant execute on function kova_import.live_ids(text, text), kova_import.changes(text, text, jsonb),
  kova_import.preflight(text, jsonb, jsonb),
  kova_import.stage(text, uuid, text, timestamptz, jsonb),
  kova_import.publish(text, uuid, text, int, jsonb, text, jsonb) to kova_camera_importer;
commit;
