# Google through Kova's proxy (iOS)

The app holds no Google Maps Platform key. Places and Routes calls go to the Supabase edge
function `google` (owned by kova-web: `supabase/functions/google`, contract in kova-web
`docs/google-proxy.md`). All route shapes live in `Waypoint/Services/GoogleProxy.swift`.

## Headers on every call

| Header | Value |
|---|---|
| `apikey` | the anon key |
| `Authorization` | `Bearer <user access token>` when signed in, else `Bearer <anon key>` |
| `x-kova-install` | the install id (`InstallIdentity`, the same id Tower's `report_client` gets) |
| `x-kova-platform` | `ios` |

## Routes iOS calls

| App call | Route | Body / query | Reply the app decodes |
|---|---|---|---|
| Place card from a MapKit result | `POST /places/search` | `{ query, near: {latitude, longitude} }` | `{ places: [<Place Details>] }` (0 or 1) |
| Place card by id, reviews | `GET /places/details?id=<place id>` | — | `<Place Details>` (Places v1 JSON) |
| Discovery shelves | `POST /places/nearby` | `{ latitude, longitude, radius, types, maxResults, primaryTypesOnly }` | `{ places: [...] }` |
| Photos | `GET /places/photo?name=places/<id>/photos/<ref>&maxWidth=400\|800\|1600` | — | 302 to Google's image URL |
| Transit | `POST /transit` | `{ origin, destination, departureTime?, arrivalTime? }` (RFC 3339) | Routes API `{ routes: [...] }` |
| Bike | `POST /bicycle` | `{ origin, destination, intermediates?: [{latitude, longitude}] }` | Routes API `{ routes: [...] }` |

`origin`, `destination` and each intermediate are `{ latitude, longitude }`.

Field masks are the server's. What the app reads:

- **Details**: `id, displayName, primaryTypeDisplayName, formattedAddress, location,
  internationalPhoneNumber, websiteUri, rating, userRatingCount, priceLevel, priceRange,
  businessStatus, currentOpeningHours, photos, googleMapsUri, reviews, editorialSummary`, plus the
  dining fields when present (`paymentOptions, goodForChildren, restroom, outdoorSeating,
  servesVegetarianFood, takeout, delivery, dineIn`). Missing fields are simply not shown.
- **Nearby**: Pro tier (`id, displayName, primaryTypeDisplayName, primaryType, photos,
  formattedAddress, location`). `primaryTypesOnly: false` means `includedTypes`, `true`
  `includedPrimaryTypes`.
- **Transit**: the existing `TRANSIT_FIELDS`.
- **Bike**: `routes.duration, routes.distanceMeters, routes.description,
  routes.polyline.encodedPolyline, routes.legs.steps.navigationInstruction,
  routes.legs.steps.distanceMeters, routes.legs.steps.polyline.encodedPolyline,
  routes.legs.steps.travelMode`, with `travelMode: BICYCLE`, `polylineQuality: HIGH_QUALITY` and
  alternatives only when there are no intermediates.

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
