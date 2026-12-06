# Google through Kova's proxy (iOS)

The app holds no Google Maps Platform key. Places and Routes calls go to the Supabase edge
function `google` (owned by kova-web: `supabase/functions/google`, contract in kova-web
`docs/google-proxy.md` on `sec/hardening`). Route shapes live in
`Waypoint/Services/GoogleProxy.swift`; each service keeps the field mask for the reply it reads.

## Headers on every call

| Header | Value |
|---|---|
| `apikey` | the anon key |
| `Authorization` | `Bearer <user access token>` when signed in, else `Bearer <anon key>` |
| `x-kova-install` | the install id (`InstallIdentity`, the same id Tower's `report_client` gets) |
| `x-kova-platform` | `ios` |

## Routes iOS calls

The mobile routes of the contract. Bodies hold only the contract's fields (the function refuses
unknown ones) and the field mask goes in the body as `fieldMask`.

| App call | Route | Body | Mask (`Waypoint/Services/…`) |
|---|---|---|---|
| Place card from a MapKit result, step 1 | `POST /places/textsearch` | `{ textQuery, fieldMask: "places.id", locationBias: Circle(200 m) }` | id only (free SKU) |
| Place card, step 2 / by id | `POST /places/details` | `{ placeId, fieldMask }` | `GooglePlacesService.detailFields` |
| Reviews for a shelf place | `POST /places/details` | `{ placeId, fieldMask }` | `GooglePlacesService.reviewFields` |
| Discovery shelves | `POST /places/nearbysearch` | `{ includedTypes \| includedPrimaryTypes, fieldMask, maxResultCount ≤ 20, rankPreference: POPULARITY, locationRestriction: Circle(≤ 50 km) }` | `GooglePlacesService.nearbyFields` (Pro tier) |
| Photos | `GET /places/photo?name=places/<id>/photos/<ref>&maxWidth=400\|800\|1600` | — | — (302 to Google's image URL) |
| Transit | `POST /routes` | `{ origin, destination, travelMode: TRANSIT, fieldMask, computeAlternativeRoutes: true, departureTime? \| arrivalTime? }` | `GoogleTransitService.fieldMask` |
| Bike | `POST /routes` | `{ origin, destination, intermediates?, travelMode: BICYCLE, fieldMask, computeAlternativeRoutes: <no stops>, polylineQuality: HIGH_QUALITY }` | `GoogleBicycleService.fieldMask` |

`origin`, `destination` and intermediates are `{ location: { latLng: { latitude, longitude } } }`.
`GoogleProxyTests.testFieldMasksStayOnTheProxyAllowlists` keeps every mask on the server's
allowlists, and `testRouteBodiesMatchTheContract` keeps each body to the contract's fields.

## How refusals degrade

`GoogleProxy.send` / `fetch`:

- **401 with a user token**: retried once with the anon key (an expired session keeps Google).
  A 401 that remains pauses that API (Places or Routes) for 10 minutes.
- **429**: pauses that API for the reply's `Retry-After` (clamped to 1 min … 24 h; 1 h without one).
- **503**: pauses for `Retry-After` (default 1 min).
- Paused or refused calls throw `GooglePlacesError.disabled`, which every caller already treats as
  "use the free fallback" (MapKit place data, Apple/Mapbox routing).

`GoogleCallGate`'s per-device daily budget still runs before each call as a soft guard; the
server's per-user, per-install and per-IP budgets are the real limit.

A redirect off the proxy's host (the photo 302) drops `Authorization`, `apikey` and the
`x-kova-*` headers, and a redirect to plain http is refused.
