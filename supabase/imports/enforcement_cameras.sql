-- Official speed / red-light camera positions (cameras_import.py loads them).
-- Applied to production 2026-11-27 (migration enforcement_cameras); Tower migration 0026 added
-- the per-source switch inside cameras_in_box, and Tower 0027 its box check (kept when this file
-- is re-run: see the guard below). Additive only: builds 3 and 4 never read it.
-- Rows are loaded through a temporary kova_import schema and login role that exist only for an
-- import session and are dropped afterwards; they are not part of the schema (see the end).

create table if not exists public.enforcement_cameras (
  id text primary key,            -- a source prefix and the publisher's own id (dc:<OBJECTID> for dc_ddot)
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
-- RLS on with no policies: anon and authenticated read it only through the function below
-- (service_role, Supabase's server-side key, bypasses RLS here as on every table).
alter table public.enforcement_cameras enable row level security;

-- Tower owns this RPC where its migration 0027_security_hardening ran (kova-admin, section on box
-- queries): there it checks the box first (kova_private.check_box: finite, ordered corners, at most
-- 0.6° a side) and runs with an empty search_path. Re-running this file must never put back the
-- unchecked version below, so the same guard as speed_limits_in_box in supabase/schema.sql:
--   * Tower installed and its definition in place: left alone.
--   * Tower installed but the function replaced by an earlier copy of this file: Tower 0027's
--     definition restored, verbatim.
--   * No Tower (a standalone project): the plain version, as before.
do $cameras$ begin
    if to_regprocedure('kova_private.check_box(double precision,double precision,double precision,double precision)') is not null then
        if coalesce((select position('kova_private.check_box' in p.prosrc) > 0 from pg_proc p where p.oid =
            to_regprocedure('public.cameras_in_box(double precision,double precision,double precision,double precision)')), false) then
            return;
        end if;
        create or replace function public.cameras_in_box(p_south double precision, p_west double precision, p_north double precision, p_east double precision)
        returns json language plpgsql stable security definer set search_path = ''
        as $body$ begin
            perform kova_private.check_box(p_south, p_west, p_north, p_east);
            return (select coalesce(json_agg(json_build_object('id', c.id, 'kind', c.kind, 'lat', c.lat, 'lon', c.lon,
                    'bearing', c.travel_bearing, 'mph', c.mph, 'name', c.name)), '[]'::json)
               from (select * from public.enforcement_cameras e
                      where e.lat between p_south and p_north and e.lon between p_west and p_east
                        and e.source <> all (public.disabled_regions('camera_sources'))
                      limit 2000) c);
        end $body$;
    else
        create or replace function public.cameras_in_box(p_south double precision, p_west double precision,
                                                        p_north double precision, p_east double precision)
        returns json language sql stable security definer set search_path = public, pg_temp as $body$
          select coalesce(json_agg(json_build_object('id', id, 'kind', kind, 'lat', lat, 'lon', lon,
                 'bearing', travel_bearing, 'mph', mph, 'name', name)), '[]'::json)
          from (select * from public.enforcement_cameras
                where lat between p_south and p_north and lon between p_west and p_east
                  and source <> all (public.disabled_regions('camera_sources'))  -- Tower's per-source switch
                limit 2000) c;
        $body$;
    end if;
    -- Tower 0027's grants (kova_private.api_grants): the two API roles, nobody else.
    revoke all on function public.cameras_in_box(double precision,double precision,double precision,double precision)
        from public, anon, authenticated;
    grant execute on function public.cameras_in_box(double precision,double precision,double precision,double precision)
        to anon, authenticated;
end $cameras$;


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
-- on_toronto                City of Toronto                            OGL - Toronto             "Contains information licensed under the
--                                                                                                 Open Government Licence – Toronto"
-- on_ottawa                 City of Ottawa                             OGL - City of Ottawa v2.0 same form, Ottawa
-- on_york                   York Region                                York Region Open Data Licence   same form
-- on_peel                   Region of Peel                             Peel Open Data Licence v1.0     same form
-- ab_edmonton               City of Edmonton                           OGL - Edmonton            same form
-- The credits are in the app's Data Sources list (Waypoint/Views/Support/Attribution.swift).
--
-- Held back within loaded sources: DC's portable units, its warning, configuration and test
-- sites, and its 131 live speed cameras whose DEVICE_MOBILITY is blank (DDOT does not say whether
-- blank means fixed; ask DDOT, then set DC_BLANK_MOBILITY_IS_FIXED); Seattle's seven nameless
-- Full-Time Speed cameras (SEAF123-129), until SDOT says where each one watches; the two Ottawa
-- cameras the city's notes say are deactivated (Greenbank/Berrigan southbound since 2023, Jeanne
-- D'Arc/Vineyard since 2024); Ontario speed cameras (banned by the province in November 2025).
-- Edmonton's devices are loaded as red_light only: Alberta ended speed-on-green tickets on
-- 1 April 2025. Canadian limits are km/h, so no mph is stored for them.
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

-- Rolling out a change to a source (each step as the importer, inside one session):
--   1. cameras_import.py SOURCE --plan   prints live vs new: each camera added, removed, changed
--      materially (another kind or limit, a direction gained, lost or turned over 10 degrees, a
--      move over 10 m), renamed, or nudged (moved or turned below those thresholds), with its
--      values (name included) before and after, and a 32-character digest of all of them.
--   2. Check every line. Then cameras_import.py SOURCE --upload --allow-removed=DIGEST: the CLI
--      requires the plan's digest on every upload, and refuses unless its own pull and the live
--      rows give that same digest, so a correction made in the table after the plan stops it.
--      Publish checks the approval again under its lock, and the database requires it on its own
--      when the added, removed, changed and renamed cameras together exceed 10% of the live rows
--      (or the nudged ones alone do), on a source's first import, or when the run removes a camera
--      the publisher lists without a point.
--
-- Import sessions: camera_import_session.sql creates the temporary kova_import schema and
-- kova_camera_importer login (with an expiry) that cameras_import.py --upload publishes through;
-- camera_import_session_end.sql drops them. test_cameras_import_sql.py runs both, with this file,
-- against a throwaway local Postgres.
