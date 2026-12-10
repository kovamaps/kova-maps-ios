# US incident and road-closure feed inventory

Research checked 2026-11-08. No feed integration code was added.

## Verification and eligibility

Every feed URL below was requested with `curl --compressed -g -L -sS --max-time 25`; statuses are final HTTP statuses after redirects, without private credentials. HTTP 200 alone is not proof of a usable feed: 511NY returned HTML. Key-protected payloads remain **unverified**. Placeholder-key requests test the endpoint, not successful authenticated access. No accounts were created.

The [USDOT WZDx registry](https://datahub.transportation.gov/resource/69qe-yiui.json) supplied official feed URLs, key-registration links and advertised update intervals. Work-zone feeds cover construction/closures, **not all crashes or unplanned incidents**. CWZ feeds can be limited to instrumented work zones. Regional feeds are explicitly labeled. A nominal publication interval is not a freshness guarantee.

Confirmed no-key, CC0 candidates include Minnesota, New Jersey, Washington and Arizona's Maricopa regional feed; their returned feed metadata links the licence. Other rows are candidates, not a claim that all 20 states meet the free/self-service requirement. Where free access, self-service issuance or redistribution terms could not be established, this is marked unverified. In particular Pennsylvania uses Basic credentials rather than an API key and is outside the strict eligibility requirement until its onboarding is confirmed.

## Feed endpoints

Terms links taken from returned metadata are authoritative for that payload. “Unverified; portal” links are onboarding/documentation leads, **not verified licences**. GeoJSON coordinates are longitude/latitude in geometry; a work-zone line is not a point incident. For inaccessible payloads the coordinate column describes the published format, not validated records.

| State / provider / coverage | Feed URL | Format | Auth / cost qualification | Cadence | Licence / terms | Lat/lon | HTTP GET result |
|---|---|---|---|---|---|---|---|
| Colorado / Colorado DOT — work zones | [GET](https://data.cotrip.org/api/v1/wzdx?apiKey=) | GeoJSON | Key required; free/self-service terms unverified | 5m | [Unverified; portal](https://maps.cotrip.org/help/section/for-developers.html) | Yes, geometry (point/line) | 403; authenticated payload unverified |
| Florida / Florida DOT — work zones | [GET](https://us-datacloud.one.network/fdot/feed.json?app_key=c4090b04-26de-c9ee-873b2bd9a38c) | GeoJSON | No key; public GET | 4m | [Unverified; portal](https://datahub.transportation.gov/resource/69qe-yiui.json) | Yes, geometry (point/line) | 200; structured response |
| Minnesota / Minnesota DOT — work zones | [GET](https://mn.carsprogram.org/carsapi_v1/api/wzdx) | GeoJSON | No key; public GET | 1m | [Feed licence](https://creativecommons.org/publicdomain/zero/1.0/) | Yes, geometry (point/line) | 200; structured response |
| Arizona / Maricopa County DOT — work zones; Maricopa regional, includes ADOT sources | [GET](https://wzdxapi.aztech.org/construction) | GeoJSON | No key; public GET | 1m | [Feed licence](https://creativecommons.org/publicdomain/zero/1.0) | Yes, geometry (point/line) | 200; structured response |
| Virginia / Virginia DOT — work zones | [GET](https://data.511-atis-ttrip-prod.iteriscloud.com/smarterRoads/workzone/workZoneJSON/current/workZone.json?token=INSERT-API-KEY-HERE) | GeoJSON | Key required; free/self-service terms unverified | 1m | [Unverified; portal](https://smarterroads.vdot.virginia.gov/register) | Yes, geometry (point/line) | 403; authenticated payload unverified |
| New York / New York DOT — work zones | [GET](https://511ny.org/api/wzdx) | GeoJSON | No key; public GET | 15m | [Unverified; portal](https://datahub.transportation.gov/resource/69qe-yiui.json) | Yes, geometry (point/line) | 200 HTML; feed unverified |
| Texas / Texas DOT — work zones | [GET](https://api.drivetexas.org/api/conditions.wzdx.geojson?key=) | GeoJSON | Key required; free/self-service terms unverified | 5m | [Unverified; portal](https://api.drivetexas.org/) | Yes, geometry (point/line) | 401; authenticated payload unverified |
| Washington / Washington State DOT — work zones | [GET](https://wzdx.wsdot.wa.gov/api/v4/WorkZoneFeed) | GeoJSON | No key; public GET | 1m | [Feed licence](https://creativecommons.org/publicdomain/zero/1.0/) | Yes, geometry (point/line) | 200; structured response |
| New Jersey / New Jersey Institute of Technology — work zones | [GET](https://smartworkzones.njit.edu/nj/wzdx) | GeoJSON | No key; public GET | 2m | [Feed licence](https://creativecommons.org/publicdomain/zero/1.0/) | Yes, geometry (point/line) | 200; structured response |
| Texas / City of Austin — work zones; Austin only | [GET](https://data.austintexas.gov/download/d9mm-cjw9) | GeoJSON | No key; public GET | 60m | [Feed licence](https://creativecommons.org/publicdomain/zero/1.0/) | Yes, geometry (point/line) | 200; structured response |
| Illinois / Illinois Tollway — work zones; tollway only | [GET](https://tims2go.tollway.state.il.us/wzdx/v4.2?api_key=[Your-API-Key-Here]) | GeoJSON | Key required; free/self-service terms unverified | 60m | [Unverified; portal](https://tims2go.tollway.state.il.us/) | Yes, geometry (point/line) | 400; authenticated payload unverified |
| Ohio / Ohio DOT — work zones | [GET](https://publicapi.ohgo.com/api/work-zones/wzdx/4.2?api-key=INSERT-API-KEY-HERE) | GeoJSON | Key required; free/self-service terms unverified | 60m | [Unverified; portal](https://publicapi.ohgo.com/accounts/registration) | Yes, geometry (point/line) | 401; authenticated payload unverified |
| Colorado / Colorado DOT — work zones | [GET](https://data.cotrip.org/api/v1/cwz?apiKey=[INSERT_API_KEY]) | GeoJSON | Key required; free/self-service terms unverified | 5m | [Unverified; portal](https://manage-api.cotrip.org/subscriber/subscription) | Yes, geometry (point/line) | 403; authenticated payload unverified |
| Michigan / Michigan DOT — work zones | [GET](https://mdotridedata.state.mi.us//api/v1/organization/michigan_department_of_transportation/dataset/work_zone_information/query?limit=200&_format=json) | GeoJSON | Key required; free/self-service terms unverified | 5m | [Unverified; portal](https://www.michigan.gov/mdot/travel/safety/efforts/its/its-data) | Yes, geometry (point/line) | 401; authenticated payload unverified |
| Massachusetts / Massachusetts DOT — work zones | [GET](https://api.massdot-swzm.com/api/v1/cwz/work-zone-feed) | GeoJSON | Key required; free/self-service terms unverified | 1m | [Unverified; portal](https://api-app.massdot-swzm.com/) | Yes, geometry (point/line) | 401; authenticated payload unverified |
| Illinois / IDOT — work zones | [GET](https://wzad-idot.illinois.gov/cwz/01.00?api_key=YOUR-CWZ-API-KEY) | GeoJSON | Key required; free/self-service terms unverified | 1m | [Unverified; portal](https://wzad-idot.illinois.gov/cwz/api-key/) | Yes, geometry (point/line) | 401; authenticated payload unverified |
| North Carolina / North Carolina DOT — work zones | [GET](https://drivenc.gov/api/wzdx) | GeoJSON | Key required; free/self-service terms unverified | 4m | [Unverified; portal](https://www.drivenc.gov/developers/doc) | Yes, geometry (point/line) | 400; authenticated payload unverified |
| Oregon / Oregon DOT — work zones | [GET](https://api.odot.state.or.us/WZDx/v4.0/Workzones) | GeoJSON | Key required; free/self-service terms unverified | 1m | [Unverified; portal](https://apiportal.odot.state.or.us/) | Yes, geometry (point/line) | 401; authenticated payload unverified |
| Florida / Florida DOT — work zones | [GET](https://api.depot.fdot.gov/wzdx-latest) | GeoJSON | No key; public GET | 1m | [Unverified; portal](https://datahub.transportation.gov/resource/69qe-yiui.json) | Yes, geometry (point/line) | 200; structured response |
| Florida Fl511 /  — incidents/events | [GET](https://fl511.com/api/v2/get/event) | JSON/XML | Key required; free/self-service terms unverified | Not verified | [Unverified; portal](https://fl511.com/developers/doc) | Unverified for this payload | 400; authenticated payload unverified |
| New York 511Ny /  — incidents/events | [GET](https://511ny.org/api/getevents?format=json) | JSON/XML | Account → developer key; no price stated; issuance unverified | Not verified | [Unverified; portal](https://511ny.org/developers/help) | Unverified for this payload | 200 HTML; feed unverified |
| Georgia /  — incidents/events | [GET](https://511ga.org/api/v2/get/event) | JSON/XML | Account → developer key; no price stated; issuance unverified | Not verified | [Unverified; portal](https://511ga.org/developers/doc) | Unverified for this payload | 400; authenticated payload unverified |
| Nevada /  — incidents/events | [GET](https://www.nvroads.com/api/v2/get/event) | JSON/XML | Account → developer key; no price stated; issuance unverified | Not verified | [Unverified; portal](https://www.nvroads.com/developers/doc) | Unverified for this payload | 400; authenticated payload unverified |
| Utah /  — incidents/events | [GET](https://www.udottraffic.utah.gov/api/v2/get/event) | JSON/XML | Account → developer key; no price stated; issuance unverified | Not verified | [Unverified; portal](https://www.udottraffic.utah.gov/developers/doc) | Unverified for this payload | 400; authenticated payload unverified |
| Pennsylvania /  — incidents/events | [GET](https://eventsdata.dot.pa.gov/liveEvents) | JSON | HTTP Basic credentials; free per PennDOT; self-service unverified | Not verified | [Unverified; portal](https://www.pa.gov/agencies/penndot/programs-and-doing-business/online-services/developer-resources-documentation-api) | Unverified for this payload | 401; authenticated payload unverified |
| California Chp /  — incidents/events | [GET](https://media.chp.ca.gov/sa_xml/sa.xml) | XML | No key; public GET | Not verified | [Unverified; portal](https://www.chp.ca.gov/) | Location fields present; completeness per incident unverified | 200; structured response |
| Washington Incidents /  — incidents/events | [GET](https://www.wsdot.wa.gov/Traffic/api/HighwayAlerts/HighwayAlertsREST.svc/GetAlertsAsJson) | JSON | Key required; free/self-service terms unverified | Not verified | [Unverified; portal](https://www.wsdot.wa.gov/traffic/api/) | Unverified for this payload | 401; authenticated payload unverified |

## Incident-specific follow-up and known limitations

- **Ohio:** Prefer `https://publicapi.ohgo.com/api/v1/incidents` (JSON; GET **401**, API key required), plus construction for closures. [OHGO](https://publicapi.ohgo.com/) explicitly describes its data as freely available/public domain and offers registration. Its April 2026 changelog removes the WZDx endpoint still present in the federal registry; do not wire that registry entry. Incident coordinates and update cadence need validation after key issuance.
- **Florida:** The FL511 event endpoint answered 400 Invalid Key; the attempted `/developers/doc` documentation page returned 404 in web retrieval. Use the verified FDOT SunGuide WZDx endpoint for closure research; full incident onboarding and terms remain unverified.
- **New York:** Both tested 511ny.org URLs returned HTML. [Current publisher documentation](https://prod-ny.ibi511.com/developers/help) lists `GetEvents`, JSON/XML and a developer key with 10 calls/minute. [Resources](https://prod-ny.ibi511.com/developers/resources) calls the service free. Resolve the production API hostname before integration; the documented alternate host's data endpoint was not probed.
- **Georgia / Nevada / Utah:** Developer documentation exposes account-based key requests. Georgia [event schema](https://511ga.org/help/endpoint/event) and Utah [event schema](https://udottraffic.utah.gov/help/endpoint/event) are the field-mapping references. An invalid-key response does not validate coordinates or update frequency. Ten requests/minute on Nevada/Utah is a rate limit, not publication cadence.
- **Pennsylvania / 511PA:** [PennDOT documentation](https://www.pa.gov/agencies/penndot/programs-and-doing-business/online-services/developer-resources-documentation-api) describes active RCRS events, free access, JSON and HTTP Basic authentication. Access was denied without credentials; do not represent it as anonymous or confirmed self-service.
- **California / Caltrans / CHP:** CHP XML answered successfully. The [Caltrans report](https://dot.ca.gov/-/media/dot-media/programs/research-innovation-system-information/documents/f0017210-task-1930-tsm.pdf) identifies this official feed. Publication cadence and reuse licence remain unverified. Bay Area MTC is an additional regional source, not a statewide substitute.
- **Texas, Illinois, Massachusetts, Virginia, North Carolina, Michigan, Colorado and Oregon:** Official registry entries and onboarding links are included, but successful key issuance, cost and applicable terms were not independently established. Keep these disabled pending verification. Michigan requires an `api_key` header; Oregon reports a missing subscription key. Do not infer the header name for other providers from these errors.
- **Washington:** Returned work-zone metadata advertises 60-second updates but its top-level update date was November 7 during the November 8 probe. Apply freshness checks rather than assuming an answering endpoint is current.
- **Arizona:** The regional feed includes source timestamps far older than its current publication time. Validate each event/source; this is not evidence of complete statewide AZ511 incident coverage.

## Recommended normalization

Use one `incident_feeds` row per endpoint: `source`, `state`, `url`, `format`, `fieldMapping` (JSON), `authSecretRef`, `pollIntervalSeconds`, `termsUrl`, `coverage`, `enabled`, `lastSuccessAt`. Store secrets server-side, separately from URLs and field mappings. Enable only feeds whose eligibility and payload have been validated.

Normalize into:

| Field | Rule |
|---|---|
| id | Stable source-prefixed upstream ID; never title alone |
| kind | incident, closure, construction, weather, restriction, other |
| title | Upstream headline; otherwise kind + roadName |
| description | Plain text, preserving operational detail |
| lat, lon | WGS84 numeric coordinates; GeoJSON order is lon, lat. Derive a representative point for lines, retain original geometry separately, and mark it derived. Null is preferable to invented coordinates. |
| roadName | Source roadway name; nullable |
| startTime, endTime | ISO 8601 UTC; preserve source timezone interpretation; nullable endTime |
| severity | minor, moderate, major, unknown; source-specific mapping, not guessed from prose |
| source | Stable feed identifier and attribution |

Field mappings should declare the record root, ID path, geometry extractor, timestamp parser, and enum maps. WZDx commonly maps `features[].id`, `properties.core_details.event_type`, `properties.core_details.description`, `properties.core_details.road_names`, `properties.start_date`, `properties.end_date`, and `geometry.coordinates`; versions vary, so validate fixtures before enabling. JSON/XML incident APIs need their own mappings. ArcGIS FeatureServer sources would need pagination and `outSR=4326`; none was substituted for an unverified feed in this inventory.

Retain raw payloads and fetched/updated timestamps. Deduplicate within each source; do not collapse overlapping agency reports without evidence. Treat successful snapshots separately from fetch failures: outages must not clear active incidents. Expire records using explicit end times or a documented snapshot absence policy.

## First five to wire

1. **Minnesota WZDx** — verified JSON response, no key, CC0 metadata; simplest statewide closure adapter.
2. **New Jersey NJIT WZDx** — verified no-key CC0 response, TRANSCOM-backed work-zone coverage; useful for the NYC region.
3. **Washington WZDx** — verified no-key CC0 response; add stale-source detection before launch.
4. **Arizona Maricopa WZDx** — verified no-key CC0 response; explicitly label regional coverage and filter stale sources.
5. **Ohio OHGO incidents** — free/public-domain documented API with registration; first full-incident adapter after obtaining a key and verifying its schema.

These five balance immediate no-key closure coverage with an explicit path to live incidents. They do not imply nationwide crash coverage. Revisit FL511 and 511NY next once onboarding and the New York production endpoint are resolved.
