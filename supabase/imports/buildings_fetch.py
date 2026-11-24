"""Buildings Mapbox's map does not have, from Overture Maps, for a box.

    python fetch.py <west> <south> <east> <north> out.parquet

Overture merges OpenStreetMap's buildings with footprints read from imagery (Microsoft, Google).
Mapbox's street data is built from OpenStreetMap, so the ones worth adding are those whose first
source is NOT OpenStreetMap: in a town like Mascotte, Florida, that is most of the houses.

A building belongs to the box its centre is in (west and south edges included, east and north
not), so a state fetched as several boxes side by side gets every building exactly once."""
import sys, duckdb
w, s, e, n = map(float, sys.argv[1:5]); out = sys.argv[5]
c = duckdb.connect()
c.execute("install httpfs; load httpfs; install spatial; load spatial; set s3_region='us-west-2';")
c.execute(f"""
copy (
  select ST_AsWKB(geometry) as wkb, height, num_floors, sources[1].dataset as dataset,
         bbox.xmin as xmin, bbox.ymin as ymin, bbox.xmax as xmax, bbox.ymax as ymax
  from read_parquet('s3://overturemaps-us-west-2/release/2026-10-21.0/theme=buildings/type=building/*', hive_partitioning=1)
  where bbox.xmax > {w} and bbox.xmin < {e} and bbox.ymax > {s} and bbox.ymin < {n}
    and (bbox.xmin + bbox.xmax) / 2 >= {w} and (bbox.xmin + bbox.xmax) / 2 < {e}
    and (bbox.ymin + bbox.ymax) / 2 >= {s} and (bbox.ymin + bbox.ymax) / 2 < {n}
    and sources[1].dataset <> 'OpenStreetMap'
) to '{out}' (format parquet)""")
print(c.execute(f"select count(*), count(height) from '{out}'").fetchall(), c.execute(f"select dataset, count(*) from '{out}' group by 1 order by 2 desc").fetchall())
