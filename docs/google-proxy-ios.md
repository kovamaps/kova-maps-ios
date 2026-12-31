# Google through Kova's proxy (iOS)

> **Switch:** `KOVA_SERVICE_ROUTE` in `Secrets.xcconfig` picks the transport (`GoogleProxy.Transport`).
> `direct` (current default, while the deployed server lacks these routes) calls
> `places.googleapis.com`, `routes.googleapis.com` and MTA Bus Time with the restricted keys in
> `Scripts/allowed-client-keys.txt`, with the same bodies and field masks (the mask in
> `X-Goog-FieldMask`), and sends no Kova credential. `proxy` is everything below. To go back:
> set `KOVA_SERVICE_ROUTE = proxy`, delete the `GOOGLE_PLACES_API_KEY` and `MTA_BUS_TIME_API_KEY`
> lines, then rebuild. Set the route unconditionally. For proxy builds the Release check also
> checks conditional and commented-out assignments. It refuses either approved key in any
> file's bytes and any value under either name at the top level of any `Info.plist`, including
> conditional names. Blank settings and `YOUR_` placeholders are fine.
> A Release build with the route `direct` or blank and no allowlisted Google key is refused by
> `Scripts/check-release-secrets.sh` (it would otherwise fall back to the proxy), as is any other
> route value.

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
| Live bus arrivals (`MTABusRealtimeService`) | `POST /mta/bus-arrivals` | `{ line, stopId, maxVisits: 4 waiting, 10 riding }` | — (MTA Bus Time, not Google: no budget, no pause; the server holds the MTA key. The reply's `max-age` says when to ask again; a refusal's `Retry-After`, see below) |
| Bike | `POST /routes` | `{ origin, destination, intermediates?, travelMode: BICYCLE, fieldMask, computeAlternativeRoutes: <no stops>, polylineQuality: HIGH_QUALITY }` | `GoogleBicycleService.fieldMask` |
| Ask Kova (`AskKova`), signed in only | `POST /gemini` | `{ model: gemini-3.1-flash-lite, systemInstruction, contents: [one user question], generationConfig: { temperature: 0, maxOutputTokens: 80 } }` | — (no redirects followed; never retried signed out; a 404 stops asking for an hour this launch; a refusal refunds the device budget) |

`origin`, `destination` and intermediates are `{ location: { latLng: { latitude, longitude } } }`.
`GoogleProxyTests.testFieldMasksStayOnTheProxyAllowlists` keeps every mask on the server's
allowlists, and `testRouteBodiesMatchTheContract` keeps each body to the contract's fields.

## How refusals degrade

`GoogleProxy.send` / `fetch`:

- **401 with a user token**: retried once with the anon key (an expired session keeps Google).
  A 401 that remains pauses that API (Places or Routes) for 10 minutes.
- **429**: pauses that API for the reply's `Retry-After` (clamped to 1 min … 24 h; 1 h without one).
- **503**: pauses for `Retry-After` (default 1 min).
- **`/mta/bus-arrivals`** pauses no Google API, but every screen waits out a refusal's `Retry-After`
  together (`GoogleProxy.busWaits`: the trip card, its sheet and the Departures board; at most 1 h,
  this launch only, no wait without the header). A 429 or 503 holds every stop, a 502 only its own.
- Paused or refused calls throw `GooglePlacesError.disabled`, which every caller already treats as
  "use the free fallback" (MapKit place data, Apple/Mapbox routing).

`GoogleCallGate`'s per-device daily budget still runs before each call as a soft guard; the
server's per-user, per-install and per-IP budgets are the real limit.

Credentials go only to the proxy's exact origin (https, its host and port) and, for photos, only to
`<function>/places/photo?name=…&maxWidth=…` exactly (`GoogleProxy.owns`). A redirect off that origin
(the photo 302 to Google's image host, or the same host on another port) drops `Authorization`,
`apikey` and the `x-kova-*` headers, and a redirect to plain http is refused. Only replies from the
proxy's own origin can pause an API: a refusal from the image host fails that one photo.

## No secrets in the app

The app holds public values only: the Supabase publishable (or `anon`) key, a Mapbox `pk.` token,
the Google Sign-In client id. `Scripts/check-release-secrets.sh` checks `Secrets.xcconfig` before a
build and the archived `.app` after one (`Scripts/archive.sh`, `ci_scripts/ci_post_clone.sh`,
`ci_scripts/ci_post_xcodebuild.sh`), and fails on a Google API key, an MTA or other `*_API_KEY`
setting, a Supabase `sb_secret_` key, a Mapbox `sk.` token or any JWT whose role isn't `anon`.
