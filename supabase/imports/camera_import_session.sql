-- Opens a camera import session: a temporary login role and the kova_import schema it publishes
-- through. Run as postgres, all in one transaction:
--   psql ... -v password=<fresh random> -v token_sha=<hex sha256 of KOVA_IMPORT_TOKEN> \
--            -v valid_until='<timestamp a few hours ahead>' -f camera_import_session.sql
-- The role logs in only until valid_until, so a session nobody closes expires by itself; close
-- it with camera_import_teardown.sql. Nothing here is reachable from PostgREST: the schema is not
-- exposed, and every grant is revoked from public, anon and authenticated before the commit.
-- Invariants: an import id is bound to one source at its first batch; stage and publish take the
-- same per-source lock; every query is scoped to the import id and the source; publish checks
-- the staged count, the points, the shrink guard and the rows it inserted before it commits.
\set ON_ERROR_STOP on
begin;
create role kova_camera_importer login password :'password' noinherit connection limit 2
  valid until :'valid_until';
create schema kova_import;
revoke all on schema kova_import from public, anon, authenticated;
grant usage on schema kova_import to kova_camera_importer;

create table kova_import.session (token_sha text not null);
insert into kova_import.session values (:'token_sha');
create table kova_import.camera_imports (import_id uuid primary key, source text not null,
  published_n int, created_at timestamptz not null default now());
create table kova_import.camera_stage (import_id uuid not null references kova_import.camera_imports,
  source text not null, id text not null, row jsonb not null, primary key (import_id, id));
revoke all on all tables in schema kova_import from public, anon, authenticated;

create function kova_import.check_token(p_token text) returns void language plpgsql
set search_path = pg_catalog, pg_temp as $$
begin
  if p_token is null or encode(extensions.digest(p_token, 'sha256'), 'hex')
       is distinct from (select token_sha from kova_import.session) then
    raise exception 'refused';
  end if;
end $$;

create function kova_import.lock_source(p_source text) returns void language sql
set search_path = pg_catalog, pg_temp as $$
  select pg_advisory_xact_lock(hashtext('enforcement_cameras:' || p_source));
$$;

create function kova_import.live_count(p_token text, p_source text) returns int language plpgsql
security definer set search_path = pg_catalog, pg_temp as $$
begin
  perform kova_import.check_token(p_token);
  return (select count(*) from public.enforcement_cameras where source = p_source);
end $$;

-- Stages one batch. The first batch binds the import id to its source; a batch for another
-- source, a row of another source, the same id with other content, or a batch after the import
-- was published is refused. Re-sending a batch is a no-op.
create function kova_import.stage(p_token text, p_import uuid, p_source text, p_rows jsonb)
returns int language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare imp kova_import.camera_imports;
begin
  perform kova_import.check_token(p_token);
  if p_import is null or p_source is null or jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'bad arguments';
  end if;
  perform kova_import.lock_source(p_source);
  insert into kova_import.camera_imports (import_id, source) values (p_import, p_source)
  on conflict (import_id) do nothing;
  select * into imp from kova_import.camera_imports where import_id = p_import;
  if imp.source <> p_source then
    raise exception 'import % belongs to %', p_import, imp.source;
  end if;
  if imp.published_n is not null then
    raise exception 'import % already published', p_import;
  end if;
  if exists (select 1 from jsonb_array_elements(p_rows) r
             where r->>'source' is distinct from p_source or r->>'id' is null) then
    raise exception 'rows of another source or without id';
  end if;
  if exists (select 1 from jsonb_array_elements(p_rows) r join kova_import.camera_stage s
             on s.import_id = p_import and s.source = p_source and s.id = r->>'id'
             where s.row is distinct from r) then
    raise exception 'id staged twice with different content';
  end if;
  insert into kova_import.camera_stage (import_id, source, id, row)
  select p_import, p_source, r->>'id', r from jsonb_array_elements(p_rows) r
  on conflict (import_id, id) do nothing;
  return (select count(*) from kova_import.camera_stage where import_id = p_import and source = p_source);
end $$;

-- Swaps an import in for its live source in one transaction, under the same per-source lock as
-- stage. Refuses an unknown import or one of another source, a count other than p_expected, a
-- non-finite or out-of-range point, losing more than 10% of the live rows unless p_allow_shrink,
-- and an insert that does not add exactly the staged rows. Called again for a published import,
-- it returns that import's count and changes nothing.
create function kova_import.publish(p_token text, p_import uuid, p_source text, p_expected int,
  p_allow_shrink boolean) returns int language plpgsql security definer
set search_path = pg_catalog, pg_temp as $$
declare imp kova_import.camera_imports; n int; live int; inserted int;
begin
  perform kova_import.check_token(p_token);
  if p_import is null or p_source is null or p_expected is null or p_allow_shrink is null then
    raise exception 'bad arguments';
  end if;
  perform kova_import.lock_source(p_source);
  select * into imp from kova_import.camera_imports where import_id = p_import for update;
  if not found then raise exception 'unknown import %', p_import; end if;
  if imp.source <> p_source then raise exception 'import % belongs to %', p_import, imp.source; end if;
  if imp.published_n is not null then return imp.published_n; end if;
  select count(*) into n from kova_import.camera_stage where import_id = p_import and source = p_source;
  if n = 0 or n <> p_expected then raise exception 'staged %, expected %', n, p_expected; end if;
  if exists (select 1 from kova_import.camera_stage where import_id = p_import and source = p_source
             and not ((row->>'lat')::float8 between -90 and 90 and (row->>'lon')::float8 between -180 and 180)) then
    raise exception 'point out of range';
  end if;
  select count(*) into live from public.enforcement_cameras where source = p_source;
  if not p_allow_shrink and live > 0 and n < live * 0.9 then
    raise exception '% rows would replace %', n, live;
  end if;
  delete from public.enforcement_cameras where source = p_source;
  insert into public.enforcement_cameras (id, source, kind, lat, lon, travel_bearing, mph, name)
  select row->>'id', p_source, row->>'kind', (row->>'lat')::float8, (row->>'lon')::float8,
         (row->>'travel_bearing')::float8, (row->>'mph')::int, row->>'name'
  from kova_import.camera_stage where import_id = p_import and source = p_source;
  get diagnostics inserted = row_count;
  if inserted <> n then raise exception 'inserted %, staged %', inserted, n; end if;
  delete from kova_import.camera_stage where import_id = p_import and source = p_source;
  update kova_import.camera_imports set published_n = n where import_id = p_import;
  return n;
end $$;

revoke all on all functions in schema kova_import from public, anon, authenticated;
grant execute on function kova_import.live_count(text, text), kova_import.stage(text, uuid, text, jsonb),
  kova_import.publish(text, uuid, text, int, boolean) to kova_camera_importer;
commit;
