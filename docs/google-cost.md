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
| Cover photo (lists, cards, shelves, guides, venue directories) | `PlacePhotoLoader` via `PlacePhoto` URLs | A row or card coming on screen (plus the next 3 rows) | Shared endpoint `/places/photo-cached?place=<id>&w=<400\|800>`; direct Photos SKU only as fallback | Phone disk (`PhotoCache`) → server cache → Google | New: Apple-answered rows (search results, chips, Around me, venue directories) get photos before a tap; their Google id comes from the free id-only Text Search, kept for good |
| Place Photo (card gallery, lightbox, menu) | `GooglePhotoLoader` | Every Google photo drawn | Photos SKU, per request | Disk 14 days (`PhotoCache`), in-flight dedupe, widths bucketed 400/800/1600 | Larger cached copy now serves smaller sizes; gallery is lazy (was all 10 at open); menu detector reads cached photos only (was 10 downloads per food place) |
| Routes – transit | `GoogleTransitService` | Transit mode in directions | Routes Pro/Advanced | Disk 3 min | gated; 429 handled |
| Routes – bike | `GoogleBicycleService` | Only when Apple has no bike route | Routes Essentials | Disk 15 min | gated; 429 handled |
| Autocomplete / geocoding / driving / walking | — | — | **MapKit / Mapbox** (free / already paid) | — | no Google calls |

Text Search Enterprise + Atmosphere is **not** made by this iOS build (id-only mask). It matches
the Android app in [`kovamaps/kova-maps-android`](https://github.com/kovamaps/kova-maps-android) (`PlacesService.kt` `searchText` with rating/photos/hours)
and the unmerged iOS branch `fix/explore-poi-tap-mapbox` (natural-language search). Those need
the same treatment before they ship; the Cloud Console quotas the user is adding are the backstop.

## Guards (`GoogleCallGate`)

Every billed request asks `GoogleCallGate.spend(_:)` first. It refuses — and callers fall back
to MapKit exactly as they do when Google is down — when:

- a test is running (unit-test host or UI-test app). No override.
- the build is **Debug** (Xcode runs), or the app runs on **any simulator** (Release and OTA
  builds there too), unless the scheme sets `KOVA_ENABLE_GOOGLE=1`. The photo endpoint counts as
  Google here: a miss on the server is a Google call.
- `KOVA_DISABLE_GOOGLE=1`, `-KovaDisableGoogle YES`, or any `-WaypointDebug…` flag is set.
- Tower's `app_config` row `google` says `{"enabled": false}` (remote kill switch).
- this device has used today's budget: `google.daily_budget` data calls (default **300**) or
  `google.daily_photo_budget` photos that missed the phone's cache (default **300**; a server
  cache hit is handed back, so it doesn't count either), or `google.daily_lookup_budget` free
  id-only lookups (default **600**) — separate, so photos can't starve cards.
- that API (Places or Routes, separately) answered **429 RESOURCE_EXHAUSTED** in the last hour
  (console quota): it pauses for an hour instead of retrying into the wall.

Tower row (`app_config`, key `google`):
`{"enabled": true, "daily_budget": 300, "daily_photo_budget": 300, "daily_lookup_budget": 600, "daily_fallback_photo_budget": 60, "photo_endpoint": false, "photo_direct_fallback": true, "photo_cache_days": 14}`.
**Ops:**
- If the live row still says `"daily_photo_budget": 800`, it overrides the new default; update it
  with this release.
- `photo_endpoint` is off by default. Leave it off until Google allows a shared photo cache and
  the route is deployed.
- Numbers and switches may be typed as JSON numbers/bools or as strings.
`photo_endpoint: true` reads through the shared endpoint first (off: not deployed);
`photo_direct_fallback: false` shows placeholders when the endpoint fails instead of buying from
the phone; `photo_cache_days` is
clamped to 0–30 (0: no disk cache).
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

## Cover photos (`PlacePhoto`, `PlacePhotoLoader`)

Every list, card and shelf asks for a place's cover through a `kova-photo:` URL:

- `kova-photo://place/<placeID>?w=400&photo=<name>` for a Google place (shelves, guides, nearby).
- `kova-photo://match?name=…&lat=…&lng=…&w=400` for a row Apple answered. Its Google id is found
  once with a Text Search whose mask is `places.id` (Google's free IDs Only SKU), restricted to a
  box ±150 m around the row (±80 m in venue directories), and stored in `PlaceIDStore` (place ids
  may be kept indefinitely; keys are hashed). A row whose card was already opened reuses the
  card's checked match and photo, kept for good; a lookup guess is checked again after 30 days.
  "Nothing there" and "no photo" are kept a week.

Loading, first answer wins:

1. Phone cache at this width or larger, or the card's direct copy of the same photo. Free.
2. **Default: Google directly**, on the day's photo budget (300). With no photo name known, or a
   stored name that has expired (Google answers 400/404), one Place Details call with mask
   `photos` (free IDs Only SKU) finds it. A 429 on these free lookups pauses only the lookups,
   for 5 minutes, not place cards.
3. **Only with Tower `photo_endpoint: true`:** the shared endpoint
   `GET <SUPABASE_URL>/functions/v1/google/places/photo-cached?place=<id>&w=<400|800>` comes first.
   kova-web `docs/photo-cache.md` (PR #41) has the contract and says it is **not built**: Google's
   terms allow no shared photo cache today. Switch it on only once permission exists and the
   route is live. As the client reads the contract:
   - 200: image bytes. `Cache-Control: max-age` caps how long the phone keeps it.
   - **404 (or 204): the place has no photos.** Kept for its `max-age`, at most a day (a bad deploy can't blank places for long), no fallback. TLS handshake failures count as never sent.
   - **429 / 503: the server's cap or kill switch.** The endpoint rests for its `Retry-After`
     (10 minutes if none, at most an hour), and nothing is bought from Google meanwhile.
   - 400/422: the endpoint refused the id. That place rests 5 minutes with no fallback.
   - Other 5xx is a failure; three in a row rest the endpoint for 10 minutes. A 5xx stays
     counted against the budget (the server may have paid Google first).
   - A timeout, or a 200 that isn't an image, may have bought the photo upstream: it stays
     counted, and nothing else is bought for that place for 5 minutes. An offline phone spends
     nothing, isn't an outage, and doesn't fall back.
   - The contract has no "served from cache" signal, so every endpoint photo counts against the
     phone's budget. `X-Kova-Cache: hit`, if the server adds it, hands it back.
   - On failure, Google directly with `photo_direct_fallback`, at most
     `daily_fallback_photo_budget` (60) a day per phone. That cap is checked before anything else.

A row or place whose last try failed rests 5 minutes; a refused or unanswered request is handed
back to the budget. A cover is bought only once its row has stayed on screen 250 ms, so a fling
through a long list or directory buys nothing.

Only rows on screen ask: shelves are `LazyHStack`s (a plain `HStack` built, and so bought, every
card), lists are `List`/`LazyVStack`, and the category and Around me lists start the next three
rows' photos as a row appears (`GooglePhotoLoader.prefetch`). A place card shows its row's cover
from the phone at once while its own photos load, without buying one.

## Caching limits (Google Maps Platform terms)

**Read before shipping the shared photo cache.** The current Service Specific Terms (checked
2026-11-28, §15.3 Places API) allow caching only latitude/longitude for up to 30 days, and place
ids indefinitely (General Terms §3). Unlike the older terms, they give **no** caching allowance
for other Places content, photos included. The old "up to 30 days for performance" clause is
gone. So:

- **Owner decision pending:** the phone's photo cache keeps the 14 days it has had since build 82,
  capped at 30 by code. Expired files are now deleted, including copies in memory. Tower's
  `photo_cache_days` lowers it without a release: 1 keeps a day, 0 keeps nothing on disk (and
  purges what's there) with photos held in memory for an hour only.
- **Known gap: author attributions.** Google asks that photo authors be credited where a photo is
  shown. The place card's lightbox shows them; list thumbnails and covers never have, before
  this change or since. The endpoint contract carries `X-Kova-Photo-Attribution` for this; the
  direct path would need the photo's `authorAttributions` from Nearby or Details.
- kova-web's check (docs/photo-cache.md) also flags §15.2: Places content must not be used with
  a non-Google map, and Kova shows it beside Apple and Mapbox maps. That is a separate decision.
- A server cache of photo bytes shared across users is the riskier part. The kova-web change keeps
  photo TTL at 0 in its own policy for this reason. Settle this with the terms (or Google)
  before relying on server hits. The app works either way: with no server cache every endpoint
  request is a Google photo call, as it was from the phone.


- Place IDs may be stored indefinitely.
- Other Places content (details, photos): see above. The 30-day figure was the old terms. Ours: details 6h fresh / 30-day offline retention, nearby 2h or 7d, photos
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

## Expected photo calls per 1,000 users (this change)

Assumed active day: ~40 covers come on screen (shelves, guides, search results, a directory),
about half already on the phone from earlier days (14-day cache). That's ~20 photo requests per
active user-day. A typical monthly user is active ~8 days.

| Per 1,000 monthly users, per month | Requests | Google cost (list) |
|---|---|---|
| Cover photos that miss the phone's cache (default: straight to Google) | ~160,000 | ~$1,100 |
| The same, if the shared endpoint is ever allowed and hits 65% | ~56,000 Google calls | ~$385 |
| Id lookups (Text Search IDs Only; Details `photos` only) | ~40,000, once per new Apple row | $0 (free SKUs) |
| Worst case per device per day | 300 photos | $2.10 |

Before this change the search rows had no photos at all (that was the bug), so this is more photo
traffic than build 82, not less. The savings over the pre-82 app come from fewer photos per screen
and the caches. Simulators, Debug and tests: 0. kova-web's estimate for the web place panel is in
its docs/photo-cache.md.
