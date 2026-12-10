-- Florida DOT posted speed limits -> public.speed_limit_segments.
--
-- Source: FDOT Transportation Data and Analytics Office, "Maximum Speed Limits (MAXSPEED)",
-- from the Roadway Characteristics Inventory. State roads only; the inventory is a snapshot,
-- so re-run this every few months. Safe to re-run: rows are matched on (source, source_id).
-- Run in the Supabase SQL editor. The database fetches the data itself, eight pages of 2,000.
-- First run 2026-11-11: 15,803 segments across 67 counties, about 10 MB.

create extension if not exists http with schema extensions;
do $$
declare
  off int := 0;
  body jsonb;
  n int;
  base text := 'https://services1.arcgis.com/O1JpcwDW8sjYuddV/ArcGIS/rest/services/Maximum_Speed_Limit_TDA/FeatureServer/0/query?where=1%3D1&outFields=FID,SPEED,COUNTY,ROADWAY&outSR=4326&geometryPrecision=5&maxAllowableOffset=0.00003&orderByFields=FID&resultRecordCount=1000&f=json&resultOffset=';
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT', '60');
  loop
    select content::jsonb into body from extensions.http_get(base || off);
    n := jsonb_array_length(coalesce(body->'features', '[]'::jsonb));
    exit when n = 0;
    insert into public.speed_limit_segments (region, source, source_id, mph, road, county, path, south, west, north, east)
    select 'FL', 'fdot-maxspeed', (f->'attributes'->>'FID') || '-' || (p.ord - 1),
           (f->'attributes'->>'SPEED')::numeric::smallint, f->'attributes'->>'ROADWAY', f->'attributes'->>'COUNTY',
           p.path, b.south, b.west, b.north, b.east
    from jsonb_array_elements(body->'features') f
    cross join lateral jsonb_array_elements(f->'geometry'->'paths') with ordinality p(path, ord)
    cross join lateral (
      select min((pt->>1)::float8) south, min((pt->>0)::float8) west,
             max((pt->>1)::float8) north, max((pt->>0)::float8) east
      from jsonb_array_elements(p.path) pt) b
    where (f->'attributes'->>'SPEED')::numeric between 5 and 90 and jsonb_array_length(p.path) > 1
    on conflict (source, source_id) do update set
      mph = excluded.mph, road = excluded.road, county = excluded.county, path = excluded.path,
      south = excluded.south, west = excluded.west, north = excluded.north, east = excluded.east, updated_at = now();
    off := off + n;
    exit when off > 40000;
  end loop;
end $$;
-- The fetch extension is only needed for the import; nothing else should be able to use it.
drop extension http;
