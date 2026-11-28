# Google Places cost (Android)

The Android counterpart of the iPhone app's `docs/google-cost.md`. November 2026's bill was
mostly development traffic: debug and emulator launches with no limit, Enterprise field masks
on every shelf, searches cached only in memory, and photos at every width a screen asked for.

## The gate (`data/net/GoogleCallGate.kt`)

Every `places.googleapis.com` request and every request to Kova's photo cache passes through it
on the shared OkHttp client. It refuses (and the screen behaves as if offline) when:

- a unit test is running (JUnit or Robolectric). No override.
- the build is a **debug** build or the app runs on an **emulator**, unless the build was made
  with `KOVA_ENABLE_GOOGLE=true` in `android/local.properties` or the environment.
- Tower's `app_config` row `google` says `{"enabled": false}`: the kill switch.
- this phone has made `google.daily_budget` billed searches and place cards today (default 300),
  or bought `google.daily_photo_budget` photos from Google today (default 300).
- Google answered **429** in the last hour.

Cached searches and cached images never reach the gate. Autocomplete and photos from Kova's
photo cache are gated but not counted.

## What each call asks for

| Call | Mask / SKU | Cache |
|---|---|---|
| Nearby Search: discover shelves, categories, along route, venues, Android Auto | **Pro** (id, name, type, types, photos, address, location) | memory + disk, 12 h, ~1 km grid |
| Text Search: search, map lookups, Android Auto | **Pro** | memory + disk, 2 h |
| Text Search from the Kova assistant | Enterprise (rating, price, hours: it answers from them) | same, kept apart |
| Place Details (place card) | Enterprise + Atmosphere, unchanged | memory + disk 6 h |
| Photos | 400 or 800 px only | Coil disk cache (250 MB), 30 days |

Shelves no longer filter or sort by stars (Pro has none): they keep Google's POPULARITY order
and need a photo, as on iOS.

## Photos

A place's lead photo (shelf card, search row, venue directory row, first photo on the card)
comes from Kova's shared photo cache, `GET <supabase>/functions/v1/google/places/photo-cached?place=<id>&w=<400|800>`
with the anon key (`data/places/PlacePhotos.kt`). If the cache can't answer (unreachable, 404 or
5xx, or not an image), the same photo is asked of Google directly under the photo budget; after
three failures in a row the cache is skipped for 15 minutes. The cache's own 429 is respected.
Tower's `features.photo_cache: false` sends every photo straight to Google.

Only photos on screen are asked for: the place card's photos are a lazy row (two at open,
the rest as they are swiped to, instead of all ten at once).

Images are kept for 30 days, the most Google's terms allow: `PhotoCacheHeaders` sets
`Cache-Control: max-age=2592000` on place photo replies and Coil honours it.

## Android Auto

The search box searches once typing pauses (700 ms, 3+ characters), never twice in a row for the
same text, and at once on Search. It used to search on every key from the third.
