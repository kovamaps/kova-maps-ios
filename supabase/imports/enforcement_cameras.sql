-- Official speed / red-light camera positions (cameras_import.py loads them).
-- Applied to production 2026-11-27 (migration enforcement_cameras); Tower migration 0026 added
-- the per-source switch inside cameras_in_box. Additive only: builds 3 and 4 never read it.
-- Rows are loaded through a temporary kova_import schema and login role that exist only for an
-- import session and are dropped afterwards; they are not part of the schema. The recipe is at
-- the end of this file so each session recreates the same thing.

create table if not exists public.enforcement_cameras (
  id text primary key,            -- source:its own id
  source text not null,           -- e.g. dc_ddot
  kind text not null check (kind in ('speed','red_light','average_speed','stop_sign','bus_lane')),
  lat double precision not null,
  lon double precision not null,
  travel_bearing double precision, -- direction of the traffic it enforces, degrees; null = unknown
  mph int,
  name text,
  updated_at timestamptz not null default now()
);
create index if not exists enforcement_cameras_lat_lon on public.enforcement_cameras (lat, lon);
-- RLS on with no policies: the table is read only through the function below.
alter table public.enforcement_cameras enable row level security;

create or replace function public.cameras_in_box(p_south double precision, p_west double precision,
                                                p_north double precision, p_east double precision)
returns json language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(json_agg(json_build_object('id', id, 'kind', kind, 'lat', lat, 'lon', lon,
         'bearing', travel_bearing, 'mph', mph, 'name', name)), '[]'::json)
  from (select * from public.enforcement_cameras
        where lat between p_south and p_north and lon between p_west and p_east
          and source <> all (public.disabled_regions('camera_sources'))  -- Tower's per-source switch
        limit 2000) c;
$$;
revoke all on function public.cameras_in_box(double precision,double precision,double precision,double precision) from public;
grant execute on function public.cameras_in_box(double precision,double precision,double precision,double precision) to anon, authenticated;


-- Sources and their terms (checked 28 Nov 2026). Rule: a source is loaded only when it is an
-- official agency publication of fixed camera positions and its terms do not forbid reuse. "No
-- licence" means the publisher states none; such data is loaded as public government information
-- and is to be confirmed with the agency before a paid release. cameras_import.py SOURCE_INFO
-- holds each source's URL, publisher date and last check.
--
-- source                    publisher                                  terms                     credit
-- dc_ddot                   DC DDOT (Open Data DC)                     CC BY 4.0                 "District of Columbia, DDOT"
-- il_chicago_speed/_redlight City of Chicago Data Portal               portal terms, reuse ok    "City of Chicago"
-- va_arlington              Arlington County DES                       no licence
-- md_baltimore_speed/_redlight Baltimore City DOT                      no licence
-- fl_lakeland               City of Lakeland                           no licence
-- fl_osceola                Osceola County                             no licence
-- wa_seattle                City of Seattle SDOT                       disclaimer only           "City of Seattle, SDOT"
-- la_new_orleans            City of New Orleans                        "informational purposes only" disclaimer, no
--                                                                      reuse restriction; kept, red-light only
-- co_boulder                City of Boulder                            Boulder open data terms
-- de_deldot                 DelDOT (program KMZ)                       no licence
-- pa_philadelphia_redlight  PPA list + OSM placement                   list: no licence; points: ODbL
-- fl_tampa                  City of Tampa list + OSM placement         list: no licence; points: ODbL
-- fl_miami_beach            Miami Beach PD list + OSM placement        list: no licence; points: ODbL
--
-- Decided not to load (rows deleted):
--   wa_bellevue            item forbids commercial reuse without written permission
--   md_montgomery_speed    speed list is corridors of blocks, not camera positions
--   md_montgomery_redlight 2024 snapshot in a staff member's own ArcGIS account, no licence
--   ct_hamden              no licence, and its one site is not shown as operating
--   ct_dot_workzone, md_baltimore_portable, ri_providence   portable or moving units
--   va_richmond            school-zone blocks, not positions
--   va_fairfax             Google My Maps only, no reuse permission
--
-- OSM: rows placed through Overpass (camera_placements.json) are derived from OpenStreetMap
-- (ODbL 1.0). The app credits "© OpenStreetMap contributors" wherever it shows them, and the
-- table is an ODbL derived database: if it is ever redistributed, it goes out under the ODbL.
--
-- Retire a source (after removing it from cameras_import.py SOURCES):
--   delete from public.enforcement_cameras where source = '<source>';

-- Import session only; drop it all afterwards. Run as postgres in one transaction, with
-- <sha256-of-token> the hex sha256 of the session's KOVA_IMPORT_TOKEN and <password> a fresh random
-- password; the importer then connects as kova_camera_importer (KOVA_IMPORT_DSN through the pooler).
-- Nothing is reachable from PostgREST: the schema is not exposed, and every grant is revoked from
-- public, anon and authenticated before the transaction ends.
--
-- begin;
-- create role kova_camera_importer login password '<password>' noinherit connection limit 2;
-- create schema kova_import;
-- revoke all on schema kova_import from public, anon, authenticated;
-- grant usage on schema kova_import to kova_camera_importer;
-- create table kova_import.camera_stage (import_id uuid not null, source text not null, id text not null,
--   row jsonb not null, primary key (import_id, id));
-- create table kova_import.camera_publish (import_id uuid primary key, source text not null, n int not null,
--   at timestamptz not null default now());
-- revoke all on all tables in schema kova_import from public, anon, authenticated;
--
-- create function kova_import.check_token(p_token text) returns void language plpgsql
-- set search_path = pg_catalog, pg_temp as $$
-- begin
--   if p_token is null or encode(extensions.digest(p_token, 'sha256'), 'hex')
--        is distinct from '<sha256-of-token>' then
--     raise exception 'refused';
--   end if;
-- end $$;
--
-- create function kova_import.live_count(p_token text, p_source text) returns int language plpgsql
-- security definer set search_path = pg_catalog, pg_temp as $$
-- begin
--   perform kova_import.check_token(p_token);
--   return (select count(*) from public.enforcement_cameras where source = p_source);
-- end $$;
--
-- -- Stages one batch of an import. Re-sending a batch is a no-op; the same id with other content,
-- -- a row of another source, or a batch for an import already published is refused.
-- create function kova_import.stage(p_token text, p_import uuid, p_source text, p_rows jsonb)
-- returns int language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
-- begin
--   perform kova_import.check_token(p_token);
--   if p_import is null or p_source is null or jsonb_typeof(p_rows) is distinct from 'array' then
--     raise exception 'bad arguments';
--   end if;
--   if exists (select 1 from kova_import.camera_publish where import_id = p_import) then
--     raise exception 'import % already published', p_import;
--   end if;
--   if exists (select 1 from jsonb_array_elements(p_rows) r where r->>'source' is distinct from p_source
--              or r->>'id' is null) then
--     raise exception 'rows of another source or without id';
--   end if;
--   if exists (select 1 from jsonb_array_elements(p_rows) r join kova_import.camera_stage s
--              on s.import_id = p_import and s.id = r->>'id' where s.row is distinct from r) then
--     raise exception 'id staged twice with different content';
--   end if;
--   insert into kova_import.camera_stage (import_id, source, id, row)
--   select p_import, p_source, r->>'id', r from jsonb_array_elements(p_rows) r
--   on conflict (import_id, id) do nothing;
--   return (select count(*) from kova_import.camera_stage where import_id = p_import);
-- end $$;
--
-- -- Swaps an import in for its live source in one transaction, under a per-source lock. Refuses
-- -- a count other than p_expected, a non-finite or out-of-range point, and (unless p_allow_shrink)
-- -- losing more than 10% of the live rows. Calling it again for a published import returns its
-- -- count without changing anything.
-- create function kova_import.publish(p_token text, p_import uuid, p_source text, p_expected int,
--   p_allow_shrink boolean) returns int language plpgsql security definer
-- set search_path = pg_catalog, pg_temp as $$
-- declare n int; live int; done kova_import.camera_publish;
-- begin
--   perform kova_import.check_token(p_token);
--   if p_import is null or p_source is null or p_expected is null or p_allow_shrink is null then
--     raise exception 'bad arguments';
--   end if;
--   perform pg_advisory_xact_lock(hashtext('enforcement_cameras:' || p_source));
--   select * into done from kova_import.camera_publish where import_id = p_import;
--   if found then
--     if done.source <> p_source then raise exception 'import % was %', p_import, done.source; end if;
--     return done.n;
--   end if;
--   select count(*) into n from kova_import.camera_stage where import_id = p_import and source = p_source;
--   if n = 0 or n <> p_expected then raise exception 'staged %, expected %', n, p_expected; end if;
--   if exists (select 1 from kova_import.camera_stage where import_id = p_import and not (
--        (row->>'lat')::float8 between -90 and 90 and (row->>'lon')::float8 between -180 and 180)) then
--     raise exception 'point out of range';
--   end if;
--   select count(*) into live from public.enforcement_cameras where source = p_source;
--   if not p_allow_shrink and live > 0 and n < live * 0.9 then
--     raise exception '% rows would replace %', n, live;
--   end if;
--   delete from public.enforcement_cameras where source = p_source;
--   insert into public.enforcement_cameras (id, source, kind, lat, lon, travel_bearing, mph, name)
--   select row->>'id', p_source, row->>'kind', (row->>'lat')::float8, (row->>'lon')::float8,
--          (row->>'travel_bearing')::float8, (row->>'mph')::int, row->>'name'
--   from kova_import.camera_stage where import_id = p_import;
--   delete from kova_import.camera_stage where import_id = p_import;
--   insert into kova_import.camera_publish (import_id, source, n) values (p_import, p_source, n);
--   return n;
-- end $$;
--
-- revoke all on all functions in schema kova_import from public, anon, authenticated;
-- grant execute on function kova_import.live_count(text, text), kova_import.stage(text, uuid, text, jsonb),
--   kova_import.publish(text, uuid, text, int, boolean) to kova_camera_importer;
-- commit;
--
-- Afterwards, as postgres:
--   drop schema kova_import cascade;
--   drop role kova_camera_importer;
--   select count(*) from pg_roles where rolname = 'kova_camera_importer'
--   union all select count(*) from pg_namespace where nspname = 'kova_import';   -- both 0
