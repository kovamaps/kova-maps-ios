-- County and city street speed limits -> public.speed_limit_segments (authoritative = false).
--
-- Each source is a public ArcGIS street-centreline layer with a speed field. Run in the
-- Supabase SQL editor: the function below, then ONE call at a time from the list at the
-- bottom (the editor times out on long runs, so big layers go in slices of 15 pages of 2,000).
-- Safe to re-run: rows are matched on (source, source_id). Re-run every few months.
--
-- Loaded 2026-11-11: Orlando / Orange County, Seminole County, City of Tampa, Miami-Dade.
-- Loaded 2026-11-12: Osceola County (Kissimmee, St. Cloud), 22,892 streets.
-- Loaded 2026-11-12 (second pass): Palm Beach 62,923, Lee 80,248, Manatee 39,670, Marion 47,535,
-- Lake 35,572. Database at 297 MB of the free plan's 500 MB after this: no more counties
-- until the plan is upgraded. One call per county now works with `set statement_timeout = '15min'`
-- first; a whole county fits in one call (pages = rows / 2000, rounded up).
-- Not used: Jacksonville. Both layers found (a consultant's copy and the city tax map) show
-- 25 mph on nearly every street, which reads as a filled-in default, not posted limits. Hillsborough County's
-- layer only has an estimated speed, so it is left out.

create extension if not exists http with schema extensions;

create or replace function pg_temp.import_arcgis_speeds(
    p_source text, p_county text, p_url text, p_oid text, p_speed text, p_name text,
    p_first_page int, p_pages int)
returns int language plpgsql as $f$
declare
  off int := p_first_page * 2000;
  body jsonb;
  n int;
  total int := 0;
  i int := 0;
  tries int;
  q text;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT', '90');
  perform extensions.http_set_curlopt('CURLOPT_CONNECTTIMEOUT', '20');
  q := p_url || '/query?where=' || p_speed || '%3E%3D5+AND+' || p_speed || '%3C%3D90&outFields='
       || p_oid || ',' || p_speed || ',' || p_name
       || '&outSR=4326&geometryPrecision=5&maxAllowableOffset=0.00003&orderByFields=' || p_oid
       || '&resultRecordCount=2000&f=json&resultOffset=';
  while i < p_pages loop
    tries := 0;
    loop                                  -- a county server that drops one request gets three more
      begin
        select content::jsonb into body from extensions.http_get(q || off);
        exit;
      exception when others then
        tries := tries + 1;
        if tries >= 4 then raise; end if;
        perform pg_sleep(3);
      end;
    end loop;
    n := jsonb_array_length(coalesce(body->'features', '[]'::jsonb));
    exit when n = 0;
    insert into public.speed_limit_segments
        (region, source, source_id, mph, road, county, path, south, west, north, east, authoritative)
    select 'FL', p_source, (f->'attributes'->>p_oid) || '-' || (p.ord - 1),
           round((f->'attributes'->>p_speed)::numeric)::smallint,
           nullif(btrim(f->'attributes'->>p_name), ''), p_county,
           p.path, b.south, b.west, b.north, b.east, false
    from jsonb_array_elements(body->'features') f
    cross join lateral jsonb_array_elements(f->'geometry'->'paths') with ordinality p(path, ord)
    cross join lateral (
      select min((pt->>1)::float8) south, min((pt->>0)::float8) west,
             max((pt->>1)::float8) north, max((pt->>0)::float8) east
      from jsonb_array_elements(p.path) pt) b
    where round((f->'attributes'->>p_speed)::numeric) between 5 and 90 and jsonb_array_length(p.path) > 1
    on conflict (source, source_id) do update set
      mph = excluded.mph, road = excluded.road, county = excluded.county, path = excluded.path,
      south = excluded.south, west = excluded.west, north = excluded.north, east = excluded.east,
      authoritative = false, updated_at = now();
    total := total + n;
    off := off + n;
    i := i + 1;
  end loop;
  return total;
end $f$;

-- One at a time. Arguments: source, county, layer URL, id field, speed field, name field,
-- first page, pages. A call that returns fewer than pages x 2,000 reached the end.
-- select pg_temp.import_arcgis_speeds('orlando-streets', 'ORANGE', 'https://services5.arcgis.com/mMuoPCaIYD4wEgDl/arcgis/rest/services/Streets/FeatureServer/0', 'Object_ID', 'SPEED', 'StreetName', 0, 15);   -- then 15, 30
-- select pg_temp.import_arcgis_speeds('seminole-streets', 'SEMINOLE', 'https://services.arcgis.com/XK7Y8pE5CiojuXeU/arcgis/rest/services/Street_Maintain_WFL1/FeatureServer/4', 'FID', 'SpeedLimit', 'Street', 0, 15);
-- select pg_temp.import_arcgis_speeds('tampa-centerline', 'HILLSBOROUGH', 'https://arcgis.tampagov.net/arcgis/rest/services/OpenData/StreetsandAddresses/MapServer/2', 'OBJECTID', 'SpeedLimit', 'FULLNAME', 0, 15);
-- select pg_temp.import_arcgis_speeds('osceola-roads', 'OSCEOLA', 'https://services6.arcgis.com/9zKHLCgIwu2HFA5O/arcgis/rest/services/Centerlines/FeatureServer/0', 'OBJECTID', 'SPEEDLIMIT', 'STREET', 0, 12);   -- the county's own server (gis.osceola.org) fails the database's certificate check
-- select pg_temp.import_arcgis_speeds('palmbeach-centerline', 'PALM BEACH', 'https://services5.arcgis.com/79IoFXBn9ZeqmVlC/arcgis/rest/services/Centerline/FeatureServer/0', 'OBJECTID', 'SPEED_LIM', 'STREET', 0, 40);
-- select pg_temp.import_arcgis_speeds('lee-centerlines', 'LEE', 'https://services2.arcgis.com/LvWGAAhHwbCJ2GMP/arcgis/rest/services/Road_Centerlines_with_Address_Ranges/FeatureServer/0', 'OBJECTID', 'SpeedLimit', 'St_Name', 0, 45);
-- select pg_temp.import_arcgis_speeds('manatee-centerline', 'MANATEE', 'https://services1.arcgis.com/t03WDvnSR7gSDOB2/arcgis/rest/services/CENTERLINE/FeatureServer/0', 'OBJECTID', 'SPEEDLIMIT911', 'STREET_NAME', 0, 25);
-- select pg_temp.import_arcgis_speeds('marion-streets', 'MARION', 'https://services1.arcgis.com/oMGpBoZpy1Db2sAl/arcgis/rest/services/Streets/FeatureServer/0', 'OBJECTID', 'SPEEDLIMIT', 'NAME', 0, 28);
-- select pg_temp.import_arcgis_speeds('lake-centerlines', 'LAKE', 'https://services.arcgis.com/zLC7H02knb9WOIHk/arcgis/rest/services/Street_Centerlines/FeatureServer/0', 'FID', 'SpeedLimit', 'FullStreet', 0, 22);
-- select pg_temp.import_arcgis_speeds('miamidade-streets', 'MIAMI-DADE', 'https://services.arcgis.com/8Pc9XBTAsYuxx9Ny/arcgis/rest/services/StreetNetwork_gdb/FeatureServer/0', 'OBJECTID', 'SPEEDLIMIT', 'SNAME', 0, 15);   -- then 15, 30, 45

-- When finished: the fetch extension is only needed for imports.
-- drop extension if exists http;

-- ALWAYS after loading rows: put neighbouring roads on the same disk pages. Without this each
-- road sits on its own page, a first lookup of a city square reads hundreds of pages, and the
-- API's 3-second limit for app requests cuts it off (seen 2026-11-11: an Orlando square timed
-- out cold, then took 3.7 s). After it, squares never asked before answer in about a second.
-- set statement_timeout = '10min';
-- cluster public.speed_limit_segments using speed_limit_segments_overlap;
-- analyze public.speed_limit_segments;
