-- Transit stops and rail lines -> public.transit_stops, public.transit_lines.
--
-- Source: each agency's public GTFS feed, processed by `python3 Scripts/import_gtfs.py build`
-- and published as one file per agency at https://kovamaps.com/transit/<agency>.json (the
-- waypoint-site repo's transit/ folder, with index.json listing them). To refresh: rebuild,
-- replace those files, wait for the site to deploy, then run this in the Supabase SQL editor.
-- Safe to re-run: an agency's rows are replaced only when its file downloads and has stops.
-- First run 2026-11-11: 23 Florida agencies, 37,341 stops, 32 rail lines.

create extension if not exists http with schema extensions;
do $$
declare
  entry jsonb;
  body jsonb;
  key text;
begin
  perform extensions.http_set_curlopt('CURLOPT_TIMEOUT', '120');
  for entry in
    select jsonb_array_elements(content::jsonb) from extensions.http_get('https://kovamaps.com/transit/index.json')
  loop
    key := entry->>'agency';
    begin
      select content::jsonb into body from extensions.http_get('https://kovamaps.com/transit/' || key || '.json');
    exception when others then
      raise notice '% skipped: %', key, sqlerrm; continue;
    end;
    if coalesce(jsonb_array_length(body->'stops'), 0) = 0 then
      raise notice '% skipped: no stops in file', key; continue;
    end if;
    delete from public.transit_stops where agency = key;
    delete from public.transit_lines where agency = key;
    insert into public.transit_stops (agency, region, agency_name, stop_id, name, latitude, longitude, mode, routes)
    select s->>'agency', s->>'region', s->>'agency_name', s->>'stop_id', s->>'name',
           (s->>'latitude')::float8, (s->>'longitude')::float8, s->>'mode', coalesce(s->'routes', '[]'::jsonb)
    from jsonb_array_elements(body->'stops') s
    on conflict (agency, stop_id) do nothing;
    insert into public.transit_lines (agency, region, agency_name, line_id, name, long_name, color, mode, path, south, west, north, east)
    select l->>'agency', l->>'region', l->>'agency_name', l->>'line_id', l->>'name', l->>'long_name', l->>'color', l->>'mode',
           l->'path', (l->>'south')::float8, (l->>'west')::float8, (l->>'north')::float8, (l->>'east')::float8
    from jsonb_array_elements(coalesce(body->'lines', '[]'::jsonb)) l
    on conflict (agency, line_id) do nothing;
    raise notice '% loaded', key;
  end loop;
end $$;
-- The fetch extension is only needed for the import; nothing else should be able to use it.
drop extension if exists http;

select agency, count(*) as stops from public.transit_stops group by agency order by agency;
