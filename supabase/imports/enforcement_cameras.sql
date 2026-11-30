-- Official speed / red-light camera positions (cameras_import.py loads them).
-- Applied to production 2026-11-27 (migration enforcement_cameras); Tower migration 0026 added
-- the per-source switch inside cameras_in_box. Additive only: builds 3 and 4 never read it.
-- Rows are loaded through a temporary token-guarded tmp_import_cameras(...) function that is
-- created for an import session and dropped afterwards; it is not part of the schema.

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
