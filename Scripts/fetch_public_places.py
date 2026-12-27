"""Download public inputs to an empty working directory. No credentials needed."""
import subprocess
import csv
from pathlib import Path


def fetch(host, dataset, fields, where, filename):
    subprocess.run(['curl','-fsSLG','--max-time','180',f'https://{host}/resource/{dataset}.csv',
                    '--data-urlencode','$select='+fields,'--data-urlencode','$where='+where,
                    '--data-urlencode','$limit=500000','-o',filename],check=True)
    with Path(filename).open() as stream:
        if sum(1 for _ in csv.DictReader(stream)) >= 500000:
            raise RuntimeError('paginate before importing')


if __name__ == '__main__':
    city = 'data.cityofnewyork.us'
    fetch(city,'43nn-pn8j','distinct camis,dba,boro,building,street,zipcode,phone,cuisine_description,inspection_date,action,latitude,longitude,bin',
          'latitude > 40 AND dba IS NOT NULL','43nn-pn8j.csv')
    fetch(city,'w7w3-xahh','business_unique_id,dba_trade_name,business_category,license_status,lic_expir_dd,address_type,address_building,address_street_name,address_zip,latitude,longitude,bin,unit_type,apt_suite',
          "license_status='Active' AND latitude > 40 AND dba_trade_name IS NOT NULL",'w7w3-xahh.csv')
    fetch(city,'5zhs-2jue','the_geom,bin,name','name IS NOT NULL','5zhs-2jue.csv')
    fetch('data.ny.gov','i9wp-a4ja','*','1=1','mta.csv')
    q="""SELECT DISTINCT ?type ?typeLabel ?place ?placeLabel ?coord ?website ?iata WHERE {
     SERVICE wikibase:box { ?place wdt:P625 ?coord . bd:serviceParam wikibase:cornerWest "Point(-74.26 40.49)"^^geo:wktLiteral ; wikibase:cornerEast "Point(-73.69 40.92)"^^geo:wktLiteral . }
     VALUES ?type {wd:Q1248784 wd:Q483110 wd:Q11303 wd:Q644371 wd:Q33506 wd:Q40080 wd:Q219577 wd:Q3918 wd:Q22698 wd:Q46169 wd:Q55488 wd:Q3231690 wd:Q11315 wd:Q4663385 wd:Q849706 wd:Q62447 wd:Q54831 wd:Q11315 wd:Q1329623 wd:Q3914}
     ?place wdt:P31 ?type .
     FILTER NOT EXISTS { ?place wdt:P576 ?end } FILTER NOT EXISTS { ?place wdt:P3999 ?close } FILTER NOT EXISTS { ?place wdt:P582 ?ended }
     OPTIONAL { ?place wdt:P856 ?website } OPTIONAL { ?place wdt:P238 ?iata }
     SERVICE wikibase:label { bd:serviceParam wikibase:language "en". }
    } LIMIT 10000"""
    subprocess.run(['curl','-fsSLG','--max-time','80','-A','KovaMapData/1.0 (https://github.com/xDaniel1/kova-maps)','https://query.wikidata.org/sparql','--data-urlencode','query='+q,'--data-urlencode','format=json','-o','active.json'],check=True)
