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
-- Loaded 2026-11-13 (plan limit lifted by Daniel): Volusia 38,872, Flagler 39,924, St. Lucie 23,660,
-- Citrus 21,918, Highlands 20,185, Bay 17,366, Santa Rosa 16,779, Indian River 12,934, Sumter 18,305,
-- St. Petersburg 12,847, Walton 11,518, Sarasota 35,081, Leon (Tallahassee) 19,388, Lakeland 15,610, Columbia 8,577. These used imports.arcgis_speeds (a kept copy of
-- the function below in schema imports, with an optional where clause for text speed fields) through the
-- Management API. Sarasota's server fails the database's TLS handshake, so its pages were fetched on the
-- Mac and passed to imports.load_page instead.
-- Loaded 2026-11-15 with arcgis_speed_pages.py (fetched on the Mac; Clay's server fails the database's TLS
-- handshake, and the rest went the same way): Pasco 36,326 (a 2022 copy on the City of Clearwater's server),
-- Clay 12,965, Clearwater 11,610, Palm Bay 9,620, Gainesville 7,888, Fort Lauderdale 4,549, Martin 4,032
-- (a road-maintenance layer, not every street). Sources and fields are in the list at the bottom.
-- Looked for and not found 2026-11-15: Broward (county server refuses), Pinellas County (speeds only on
-- trails), Hillsborough (estimated speed only), Polk, Escambia, Hernando, St. Johns, Alachua County, Charlotte,
-- Monroe. Nassau's layer is two values (25, 45) and reads as a default; Collier's is one line per street
-- name with a text speed on a quarter of them; Cape Coral's own layer overlaps Lee, already loaded.
-- Skipped: Brevard (speeds like 26, 36, 48: not mph), Okaloosa (TF_MPH is a model speed), a Polk TPO
-- layer whose FR/TO_SPD_LIM fields look like licensed commercial data, Jacksonville (as before).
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

-- select imports.arcgis_speeds('volusia-streets', 'VOLUSIA', 'https://maps5.vcgov.org/arcgis/rest/services/Open_Data/Open_Data_4/FeatureServer/24', 'OBJECTID', 'MPH', 'NAME', 0, 25, 'MPH+IS+NOT+NULL');
-- select imports.arcgis_speeds('flagler-streets', 'FLAGLER', 'https://services3.arcgis.com/hSKL9bYjhP4rHxSD/arcgis/rest/services/Streets/FeatureServer/0', 'OBJECTID', 'MPH', 'LABEL', 0, 25, 'MPH+IS+NOT+NULL');
-- select imports.arcgis_speeds('stlucie-streets', 'ST. LUCIE', 'https://slcgis.stlucieco.gov/hosting/rest/services/Transportation/Streets/MapServer/0', 'OBJECTID', 'speedlimit', 'roadname', 0, 15);
-- select imports.arcgis_speeds('citrus-centerlines', 'CITRUS', 'https://services7.arcgis.com/G6NDVglwRcrz6l7N/arcgis/rest/services/STREET_CENTERLINES/FeatureServer/0', 'OBJECTID', 'SPEED', 'St_Name', 0, 15);
-- select imports.arcgis_speeds('highlands-centerline', 'HIGHLANDS', 'https://gis.highlandsfl.gov/server/rest/services/Layers/Road_Centerline/FeatureServer/0', 'OBJECTID', 'SEGSPEED', 'FULLNAME', 0, 15);
-- select imports.arcgis_speeds('bay-centerlines', 'BAY', 'https://gis.baycountyfl.gov/arcgis/rest/services/BasicLayers/MapServer/2', 'OBJECTID', 'SPEEDLIMIT', 'NAME', 0, 30);   -- serves 1,000 a page
-- select imports.arcgis_speeds('santarosa-streets', 'SANTA ROSA', 'https://services.arcgis.com/Eg4L1xEv2R3abuQd/arcgis/rest/services/StreetsOpenData/FeatureServer/0', 'FID', 'MPH', 'STREETNAME', 0, 12);
-- select imports.arcgis_speeds('indianriver-centerline', 'INDIAN RIVER', 'https://services9.arcgis.com/M0DpVhTwTZ42jNsw/arcgis/rest/services/IRC_Street_Centerline_CM/FeatureServer/1', 'OBJECTID', 'SPEED', 'RDLABEL', 0, 10);
-- select imports.arcgis_speeds('sumter-roads', 'SUMTER', 'https://services.arcgis.com/aksOfXJY5OJdBHI0/arcgis/rest/services/Roads_SC_USE/FeatureServer/0', 'FID', 'SpeedLimit', 'NAME', 0, 12);
-- select imports.arcgis_speeds('stpete-streets', 'PINELLAS', 'https://services2.arcgis.com/9qPLjNtocjo438CJ/arcgis/rest/services/Streets_view/FeatureServer/0', 'OBJECTID', 'SPEEDLIMIT', 'FULLNAME', 0, 10, 'SPEEDLIMIT+IS+NOT+NULL');
-- select imports.arcgis_speeds('walton-roads', 'WALTON', 'https://services.arcgis.com/aCxIMhLp85dmgutS/arcgis/rest/services/Walton_County_Roads_Classification/FeatureServer/2', 'OBJECTID', 'SpeedLimit', 'RoadFullName', 0, 10);
-- select imports.arcgis_speeds('leon-roads', 'LEON', 'https://services.arcgis.com/HdtZMT2FmI4wPzTM/arcgis/rest/services/TT_Leon_Tallahassee_FieldMap/FeatureServer/1', 'OBJECTID_1', 'SPEED', 'FULLNAME', 0, 30);   -- Leon County road file, as copied by Tetra Tech; 1,000 a page
-- select imports.arcgis_speeds('lakeland-streets', 'POLK', 'https://services1.arcgis.com/mcbQY5xNGGGM1vBX/arcgis/rest/services/LandBase_Feature_Service/FeatureServer/8', 'OBJECTID', 'SPEED', 'NAME', 0, 10);
-- select imports.arcgis_speeds('columbia-centerline', 'COLUMBIA', 'https://services.arcgis.com/4YineAQdtmx0tv46/arcgis/rest/services/RoadCenterline_ColumbiaFL/FeatureServer/0', 'OBJECTID', 'L_SPDLIM', 'FULLNAME', 0, 6);
-- Fetched on the Mac (python3 -I supabase/imports/arcgis_speed_pages.py <source> <COUNTY> <url> <oid> <speed> <name>):
--   clay-streets CLAY https://maps.claycountygov.com/server/rest/services/EnerGov_CSS_Map/MapServer/22 OBJECTID SpeedLimit Full_StreetName
--   pasco-streets PASCO https://gis.myclearwater.com/arcgis/rest/services/ArcGISMapServices/Gas_Centroid_Builder/MapServer/33 OBJECTID SPEED_LIMI FULL_STREE
--   palm-bay-streets BREVARD https://services1.arcgis.com/wg8dR8lh5iQ4TX0X/arcgis/rest/services/Streets/FeatureServer/0 OBJECTID Speed_Limit St_Name_Ty
--   gainesville-streets ALACHUA https://services2.arcgis.com/Zzhtlau4ccHkQgTu/arcgis/rest/services/PW_streets_copy/FeatureServer/0 FID SPEED FULL_NAME
--   clearwater-streets PINELLAS https://gis.myclearwater.com/arcgis/rest/services/ArcGISMapServices/Basemap_Web/MapServer/8 OBJECTID SPEED NAME
--   martin-roads MARTIN https://geoweb.martin.fl.us/arcgis/rest/services/Roadway_Assets/Roadway_Maintenance/MapServer/0 OBJECTID SPEEDLIMIT STREET
--   fort-lauderdale-streets BROWARD https://gis.fortlauderdale.gov/arcgis/rest/services/GeneralPurpose/gisdata/MapServer/78 OBJECTID SPEEDLIMIT FULLNAME
-- New York State (region 'NY', authoritative): NYSDOT's posted limits for the state highway system, 63,036 rows, source 'nysdot-posted'.
--   https://gisdev.dot.ny.gov/hostingny/rest/services/Roadways/RoadwayData/FeatureServer/15  OBJECTID / Posted_Speed_Limit_MPH / Route_Display_Value
--   The server refuses the database's connection, so pages are fetched on the Mac and handed to imports.load_page;
--   afterwards: update public.speed_limit_segments set region='NY', authoritative=true where source='nysdot-posted';
-- Sarasota (fetch on the Mac, then imports.load_page per page): https://ags3.scgov.net/server/rest/services/Hosted/Street/FeatureServer/0  objectid / speedlimit / full_name

-- Every state (region = the state's letters, source 'fhwa-hpms', not authoritative): main roads from the
-- federal highway inventory, FHWA HPMS, one layer per state:
--   https://geo.dot.gov/server/rest/services/Hosted/HPMS_FULL_<ST>_2025/FeatureServer/0   objectid / speed_limit / route_name
-- Loaded with hpms_speed_limits.py in this folder, which joins the short pieces of a road into longer
-- lines first. It posts to this function, which exists only while importing (drop it afterwards):
--   create function public.tmp_import_region_page(p_token text, p_region text, p_source text, p_county text,
--       p_oid text, p_speed text, p_name text, body jsonb) returns integer language plpgsql security definer ...
--   the body is imports.load_page with p_region in place of 'FL', source_id prefixed with the region, and a
--   first line that raises unless sha256(p_token) matches the import token's hash; execute granted to anon.

-- When finished: the fetch extension is only needed for imports.
-- drop extension if exists http;

-- ALWAYS after loading rows: put neighbouring roads on the same disk pages. Without this each
-- road sits on its own page, a first lookup of a city square reads hundreds of pages, and the
-- API's 3-second limit for app requests cuts it off (seen 2026-11-11: an Orlando square timed
-- out cold, then took 3.7 s). After it, squares never asked before answer in about a second.
-- set statement_timeout = '10min';
-- cluster public.speed_limit_segments using speed_limit_segments_overlap;
-- analyze public.speed_limit_segments;
