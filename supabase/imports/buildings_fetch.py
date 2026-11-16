"""Buildings Mapbox's map does not have, from Overture Maps, for a box.

    python fetch.py <west> <south> <east> <north> out.parquet

Overture merges OpenStreetMap's buildings with footprints read from imagery (Microsoft, Google).
Mapbox's street data is built from OpenStreetMap, so the ones worth adding are those whose first
source is NOT OpenStreetMap: in a town like Mascotte, Florida, that is most of the houses."""
import sys, duckdb
w, s, e, n = map(float, sys.argv[1:5]); out = sys.argv[5]
c = duckdb.connect()
c.execute("install httpfs; load httpfs; install spatial; load spatial; set s3_region='us-west-2';")
c.execute(f"""
copy (
  select ST_AsWKB(geometry) as wkb, height, num_floors, sources[1].dataset as dataset,
         bbox.xmin as xmin, bbox.ymin as ymin, bbox.xmax as xmax, bbox.ymax as ymax
  from read_parquet('s3://overturemaps-us-west-2/release/2026-10-21.0/theme=buildings/type=building/*', hive_partitioning=1)
  where bbox.xmin > {w} and bbox.xmax < {e} and bbox.ymin > {s} and bbox.ymax < {n}
    and sources[1].dataset <> 'OpenStreetMap'
) to '{out}' (format parquet)""")
print(c.execute(f"select count(*), count(height) from '{out}'").fetchall(), c.execute(f"select dataset, count(*) from '{out}' group by 1 order by 2 desc").fetchall())
