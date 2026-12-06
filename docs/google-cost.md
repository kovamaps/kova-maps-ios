# Google Maps Platform cost (iOS)

November 2026 bill: **$281** — Place Details Photos 16,635 req ($109), Nearby Search Enterprise
4,085 ($108), Text Search Enterprise + Atmosphere 2,599 ($64). Everything else was inside the
free monthly caps (Essentials 10k, Pro 5k, Enterprise 1k per SKU).

## Where the calls are

| Call | File | Trigger | Field mask / SKU | Cache | Before → after |
|---|---|---|---|---|---|
| Text Search (`places:searchText`) | `GooglePlacesService.details(name:coordinate:)` | Opening a place card from a MapKit result | `places.id` → **IDs Only (free)** | Disk 6h by name+~11m grid | unchanged; now gated |
| Place Details | `GooglePlacesService.details(placeID:)` | Same card open, after the id match | Enterprise + Atmosphere (hours, phone, reviews, dining fields) | Disk 6h, 30-day offline retention; in-flight dedupe | unchanged mask (one call per card, fetched only on open); now gated |
| Place Details (reviews top-up) | `GooglePlacesService.reviews(for:)` | Scrolling to reviews on a card built from a shelf result | `id,reviews,editorialSummary` | Merged into details cache | gated |
| Nearby Search | `GooglePlacesService.searchNearby` | Discover (2), Guides (5), City guides (6), Search-along-route; Around me and category chips only when Apple finds nothing | **Enterprise** (rating, count, price, hours) → **Pro** (id, name, type, photos, address, location) | Disk 2h / 7d; in-flight dedupe | Pro mask; category chips and Around me are Apple-first (`MKLocalSearch`); a card opened from a shelf/along-route result fetches its Details |
| Place Photo | `GooglePhotoLoader` | Every Google photo drawn | Photos SKU, per request | Disk 14 days (`PhotoCache`), in-flight dedupe, widths bucketed 400/800/1600 | Larger cached copy now serves smaller sizes; gallery is lazy (was all 10 at open); menu detector reads cached photos only (was 10 downloads per food place) |
| Routes – transit | `GoogleTransitService` | Transit mode in directions | Routes Pro/Advanced | Disk 3 min | gated; 429 handled |
| Routes – bike | `GoogleBicycleService` | Only when Apple has no bike route | Routes Essentials | Disk 15 min | gated; 429 handled |
| Autocomplete / geocoding / driving / walking | — | — | **MapKit / Mapbox** (free / already paid) | — | no Google calls |

Text Search Enterprise + Atmosphere is **not** made by this iOS build (id-only mask). It matches
the Android edition (`android/*` branches, `PlacesService.kt` `searchText` with rating/photos/hours)
and the unmerged iOS branch `fix/explore-poi-tap-mapbox` (natural-language search). Those need
the same treatment before they ship; the Cloud Console quotas the user is adding are the backstop.

## Guards (`GoogleCallGate`)

Every billed request asks `GoogleCallGate.spend(_:)` first. It refuses — and callers fall back
to MapKit exactly as they do when Google is down — when:

- a test is running (unit-test host or UI-test app). No override.
- the build is **Debug** (Xcode runs, simulators) unless the scheme sets `KOVA_ENABLE_GOOGLE=1`.
- `KOVA_DISABLE_GOOGLE=1`, `-KovaDisableGoogle YES`, or any `-WaypointDebug…` flag is set.
- Tower's `app_config` row `google` says `{"enabled": false}` (remote kill switch).
- this device has used today's budget: `google.daily_budget` data calls (default **300**) or
  `google.daily_photo_budget` photos (default **800**) — separate, so photos can't starve cards.
- that API (Places or Routes, separately) answered **429 RESOURCE_EXHAUSTED** in the last hour
  (console quota): it pauses for an hour instead of retrying into the wall.

Tower row (`app_config`, key `google`): `{"enabled": true, "daily_budget": 300, "daily_photo_budget": 800}`.
A missing row, or a missing/zero/non-number budget, keeps the defaults and Google on.

Cache hits never reach the gate. Transit is the one feature with no free fallback; it shows
"Transit directions are paused right now."

Tests: `WaypointTests/GoogleNetworkGuard.swift` is the test bundle's principal class. It
registers a `URLProtocol` on `URLSession.shared` and on every `.default`/`.ephemeral`
configuration, answers any `*.googleapis.com` or Kova proxy (`/functions/v1/google`) request in-process with an error, and fails the
test that made it. The full unit suite (892 tests) runs with **0** Google requests (the only 2
blocked are the guard's own self-test).

Before this change the unit-test host launched the full app, which with a real
`Secrets.xcconfig` fired the 13 launch-time shelf searches plus their photos on **every test
run** — and every Debug launch on a simulator did the same.

## What the user sees

| Situation | Search lists, category chips, Around me, map pins, autocomplete | Discover / Guides shelves | Place card |
|---|---|---|---|
| Normal | Apple results (names, addresses, pins). Chips fall back to Google when Apple has none. | Google photos, names, types; **no stars or open/closed on shelf cards** (Pro mask) | Full Google card: photos, rating, reviews, hours, price, amenities. Cached 6h (offline: up to 30 days). Opened from a shelf result: shown at once, then rating/hours/phone fill in from one Details call. |
| Photo budget used up | unchanged | Cards show placeholders for photos not already cached | Everything except photos not yet cached (placeholders) |
| Data budget used, kill switch off, or Places 429 | unchanged | Cached shelves still show; otherwise Apple results with a "limited info" note (existing `isUsingFallbackData`) | Cached card if this place was opened before; otherwise Apple's info (name, category, address, phone, website, Directions) plus a **"Photos, ratings and hours — View in Apple Maps"** button that opens MapKit's own place card (Apple's photos, ratings and hours). |
| Routes 429 / blocked | — | — | Bike: Apple routes as before. Transit: "Transit directions are paused right now. Try again later." Drive/walk: unaffected (Apple/Mapbox). |
| Tests, UI tests, Debug/simulator runs | Same as "data budget used" for every Google call — the app is fully usable on Apple data. Set `KOVA_ENABLE_GOOGLE=1` in the scheme to test real Google on a Debug build. | | |

## Caching limits (Google Maps Platform terms)

- Place IDs may be stored indefinitely.
- Other Places content (details, photos) may be cached only temporarily for performance, at
  most 30 days. Ours: details 6h fresh / 30-day offline retention, nearby 2h or 7d, photos
  14 days, menu-photo verdicts 30 days (our own derived booleans keyed by photo name).
- Photo author attributions are kept with each cached photo and shown in the lightbox.

## Cost per monthly active user (list price, before free caps)

Assumed typical user: 8 sessions, 10 place cards opened, ~20 shelf photos per session (most
from the 14-day cache after the first week), 30 shelf searches, 2 transit trips.

| | Before | After |
|---|---|---|
| Nearby Search | 30 × $35/1k = $1.05 | ~18 × $32/1k = $0.58 (chips/Around me moved to Apple; 5k/mo free on Pro vs 1k) |
| Photos | 10 cards × ~11 + 80 shelf = 190 × $7/1k = $1.33 | 10 × ~3 + 50 (larger copies reused, chip lists have no photos) = 80 × $7/1k = $0.56 |
| Details (Enterprise + Atmosphere) | 10 × $25/1k = $0.25 | $0.25 |
| Text Search (IDs only) / Routes | ~$0.02 | ~$0.02 |
| **Total** | **≈ $2.65** | **≈ $1.41** (−47%) |

Development and testing: **before ≈ $40–60 per day of active development** (13 Nearby +
~25 photos per launch × dozens of simulator launches and test runs) → **after $0**.

Inside the free caps, after this change the app is free up to roughly 160 monthly active
users for Nearby (5k Pro) and ~11 for photos (1k), versus ~30 and ~5 before; the daily budget
caps any single device at about $10/day worst case (300 Pro Nearby calls), typically under $1.
