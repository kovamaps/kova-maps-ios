-- Official speed / red-light camera positions (cameras_import.py loads them).
-- Applied to production 2026-11-27 (migration enforcement_cameras); Tower migration 0026 added
-- the per-source switch inside cameras_in_box. Additive only: builds 3 and 4 never read it.
-- Rows are loaded through a temporary token-guarded tmp_import_cameras(...) function that is
-- created for an import session and dropped afterwards; it is not part of the schema. Its
-- definition is recorded at the end of this file so each session recreates the same thing.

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
returns json language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', id, 'kind', kind, 'lat', lat, 'lon', lon,
         'bearing', travel_bearing, 'mph', mph, 'name', name)), '[]'::json)
  from (select * from public.enforcement_cameras
        where lat between p_south and p_north and lon between p_west and p_east
          and source <> all (public.disabled_regions('camera_sources'))  -- Tower's per-source switch
        limit 2000) c;
$$;
revoke all on function public.cameras_in_box(double precision,double precision,double precision,double precision) from public;
grant execute on function public.cameras_in_box(double precision,double precision,double precision,double precision) to anon, authenticated;

-- Import session only (drop both afterwards). cameras_import.upload() sends an empty
-- non-replacing call to clear staging, stages each batch, and marks the last batch p_replace,
-- which swaps the staged source in for the live one in one transaction (refusing an empty
-- stage or repeated ids), so a failed run leaves enforcement_cameras as it was.
-- <sha256-of-token> is the hex sha256 of that session's KOVA_IMPORT_TOKEN.
--
-- create table tmp_import_camera_stage (source text, row json);
-- alter table tmp_import_camera_stage enable row level security;  -- no policies
--
-- create or replace function tmp_import_cameras(p_token text, p_source text, p_rows json, p_replace boolean)
-- returns integer language plpgsql security definer set search_path = public, extensions as $$
-- declare n int;
-- begin
--   if encode(extensions.digest(p_token, 'sha256'), 'hex') <> '<sha256-of-token>' then
--     raise exception 'no';
--   end if;
--   if not p_replace and json_array_length(p_rows) = 0 then
--     delete from tmp_import_camera_stage where source = p_source;  -- start of a run
--     return 0;
--   end if;
--   insert into tmp_import_camera_stage (source, row) select p_source, r from json_array_elements(p_rows) r;
--   if not p_replace then
--     return json_array_length(p_rows);
--   end if;
--   select count(*) into n from tmp_import_camera_stage where source = p_source;
--   if n = 0 then raise exception 'nothing staged for %', p_source; end if;
--   if exists (select 1 from tmp_import_camera_stage where source = p_source
--              group by row->>'id' having count(*) > 1) then
--     raise exception 'repeated ids staged for %', p_source;
--   end if;
--   delete from enforcement_cameras where source = p_source;
--   insert into enforcement_cameras (id, source, kind, lat, lon, travel_bearing, mph, name)
--   select r->>'id', p_source, r->>'kind', (r->>'lat')::float8, (r->>'lon')::float8,
--          (r->>'travel_bearing')::float8, (r->>'mph')::int, r->>'name'
--   from tmp_import_camera_stage s, lateral (select s.row as r) x where s.source = p_source;
--   get diagnostics n = row_count;
--   delete from tmp_import_camera_stage where source = p_source;
--   return n;
-- end $$;
