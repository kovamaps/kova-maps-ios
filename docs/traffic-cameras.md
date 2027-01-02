# Live traffic cameras

The Live Cameras layer shows pictures from public traffic cameras. It is off by default, with its own switch in Map Modes and in Settings → Navigation & Voice. It is the iPhone side of Kova Web's layer ([kova-web #81](https://github.com/kovamaps/kova-web/pull/81)), whose `docs/traffic-cameras.md` also lists every agency looked at and turned down.

These cameras fine nobody and never warn. Speed, red-light and toll cameras are `SpeedCameraService`.

## What is covered

Every feed is public, needs no key and answers the phone directly. Kova Web read the terms on January 1, 2027.

| Feed | Coverage | Cameras | New picture | Terms |
| --- | --- | --- | --- | --- |
| [Caltrans](https://cwwp2.dot.ca.gov/documentation/cctv/cctv.htm) | California's highways | 2,668 | 1 to 15 min | [Public domain](https://dot.ca.gov/conditions-of-use) unless marked otherwise |
| [DriveBC](https://catalogue.data.gov.bc.ca/dataset/bc-highwaycams) | British Columbia | 1,021 | 2 to 15 min | [Open Government Licence – British Columbia](https://www2.gov.bc.ca/gov/content/data/policy-standards/open-data/open-government-licence-bc), with its sentence |
| [Fintraffic](https://www.digitraffic.fi/en/road-traffic/) | Finland's main roads | 808 | about 10 min | CC BY 4.0 |
| [City of Austin](https://data.austintexas.gov/d/b4k4-adkb) | Austin | 516 | a few min | Public domain |
| [York Region](https://www.arcgis.com/home/item.html?id=a30c307c24524130845a7c6095e58997) | Markham, Vaughan, Richmond Hill, Newmarket | 385 | about 1 min | [York Region Open Data Licence](https://www.arcgis.com/sharing/rest/content/items/78cc02388af248c0b7a30eda6adfade0/data), with its sentence |
| [City of Toronto](https://open.toronto.ca/dataset/traffic-cameras/) | Toronto | 324 | 1 to 3 min | [Open Government Licence – Toronto](https://open.toronto.ca/open-data-licence/), with its sentence |
| [Kentucky (KYTC, TRIMARC)](https://www.arcgis.com/home/item.html?id=54ca2c585b1b4b4dab1e5024f9b9e532) | Louisville, Lexington, northern Kentucky | 236 | 2 min | CC0 |
| [City of Calgary](https://data.calgary.ca/d/k7p9-kppz) | Calgary | 219 | about 1 min | [Open Government Licence – City of Calgary](https://data.calgary.ca/stories/s/Open-Calgary-Terms-of-Use/u45n-7awa), with its sentence |
| [LTA Singapore](https://data.gov.sg/datasets/d_6cdb6b405b25aaaacbaf7689bcc6fae0/view) | Singapore | 8 | 1 to 5 min | [Singapore Open Data Licence](https://data.gov.sg/open-data-licence), with its sentence |
| NYC DOT | New York | its whole list, read live | a few s | As before this layer: not read again |

The sentences are shown under the pictures (`LiveCameraFeed.credit`) and in the app's attribution list.

## Held back

Kova Web has these three. They are not in the app, its data or its code until Daniel confirms their terms.

| Feed | Cameras | What to confirm |
| --- | --- | --- |
| [Transport for London JamCams](https://tfl.gov.uk/corporate/terms-and-conditions/transport-data-service) | 811 | TfL's page turns away automated readers, so its terms were only read second-hand. Above all the 500 calls a minute, the "Powered by TfL Open Data" credit and registering as a developer |
| [Hong Kong Transport Department](https://data.gov.hk/en/terms-and-conditions) | 968 | Commercial use with credit |
| [Iowa DOT](https://iowadot.gov/policies-statements/terms-use) | 656 | CC0, but its GIS terms make whoever uses the data cover the state for claims from that use |

To add one: a case in `LiveCameraFeed` with its credit, key pattern and address, its name in `FEEDS` in `Scripts/live_cameras.py`, a credit in `Attribution.swift`, and the tables here and in [privacy.md](privacy.md).

## On the map

`LiveCamerasModel` decides what shows, `MapboxLiveCameraLayers` draws it, and `LiveCameraDock` has the strip and the picture.

- **Zoom 6 to 13:** counts that open up when tapped, and a dot for a camera on its own. Below 6, nothing.
- **From 12:** the strip, with the 12 cameras nearest the middle of the map, one card for each pole ("3 views"), and a pin for each. Folded to a button, as it starts, there are no pins.
- **From 13:** a small dot for every camera.
- **A picture** opens in the strip's place. The map above stays free, and moves only when the camera would be hidden.
- **Off by default**, so the Explore map stays clear. Map Modes turns it on. On a drive, the trip card has Show Live Cameras (and Hide) for that trip only; it never leaves cameras on the map afterwards.
- **On a drive** the strip has the cameras within 80 m of the route in the order you meet them, and no others are marked. One you have passed leaves it. With the phone on its side there is no room for pictures under the turn banner, so a drive has only the pins. Nothing shows over a route preview or a transit, walking or cycling trip.

## Loads

- A picture goes straight from the agency to the phone, only for cards scrolled into the strip and the one that is open, and never with the app in the background or the phone locked.
- An open picture loads again every 60 or 120 s (New York's every 4 s), a card no more than every 90 s. The last 24 are kept in memory and nothing on disk.
- A camera that stops answering keeps its last picture, marked Paused. An agency's "no picture" card says "No picture now" (`LiveCameraList.isNotice`).
- Addresses are made in the app from a short key that has to look right, so the list can't send the phone anywhere else.

## Refreshing the list

Every month or so, in a kova-web checkout run `npm run data:live-cameras`, then here:

```sh
python3 Scripts/live_cameras.py ../kova-web/public/live-cameras
```

## Turning it off

`features.toll_traffic_cameras` off in Kova Tower takes the layer and its switch in Map Modes away, and toll points.
