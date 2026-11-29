# Google Places cost (Android)

The Android counterpart of the iPhone app's `docs/google-cost.md`. November 2026's bill was
mostly development traffic: debug and emulator launches with no limit, Enterprise field masks
on every shelf, searches cached only in memory, and photos at every width a screen asked for.

## The gate (`data/net/GoogleCallGate.kt`)

Every `places.googleapis.com` request and every request to Kova's photo cache passes through it
on the shared OkHttp client. It refuses (and the screen behaves as if offline) when:

- a Robolectric test is running. No override. (Plain JVM unit tests run the debug build, which is off anyway.)
- the build is a **debug** build or the app runs on an **emulator** (or in Firebase Test Lab,
  which runs Play's pre-launch report on real phones), unless a debug build was made with
  `KOVA_ENABLE_GOOGLE=true` in `android/local.properties` or the environment. Release builds
  never take that setting, so on an emulator or in Test Lab they stay off.
- Tower's `app_config` row `google` says `{"enabled": false}`: the kill switch. While Google is
  in use the app refetches Tower's row whenever its copy is over 15 minutes old, so a flipped
  switch reaches an open session within that time. An explicit
  `false` (here or for `photo_cache`) is obeyed even if the rest of the row is malformed.
- this phone has used up today's allowance: `google.daily_budget` searches and place cards
  (default 300), twice that in autocomplete requests, `google.daily_photo_budget` photos from
  Google (default 300), or three times that from Kova's photo cache.
- Google said a quota is used up (**429**, or a 403 `RESOURCE_EXHAUSTED`) in the last hour.
  Photos from Kova's cache are not held back by this pause.

The gate runs twice on the shared OkHttp client: once per request the app makes, where it
counts, and again on every hop OkHttp makes itself (redirects, connection retries), where a
redirect to Google from elsewhere, a redirect to a different kind of request, and any later hop
of a kind already sent in the same call (a retry) are counted like requests of their own.

Cached searches and cached images never reach the gate. A refused search says why ("off in
debug and emulator builds", "paused for today"), not "offline".

Picking an autocomplete suggestion sends its session token with the Details call, which ends
the session, so the typing that led to it is not billed request by request. Text the app puts in the search box itself (a picked suggestion, a submitted search) never asks
autocomplete. (When the picked place is already cached on the phone no Details call goes out,
so that session's few requests bill one by one; still cheaper than a Details call.)

## What each call asks for

| Call | Mask / SKU | Cache |
|---|---|---|
| Nearby Search: discover shelves, categories, along route, venues, Android Auto | **Pro** (id, name, type, types, photos, address, location) | memory + disk, 6 h, ~1 km grid (~110 m under a 1 km radius) |
| Text Search: search, map lookups, Android Auto | **Pro** | memory + disk, 2 h |
| Text Search from the Kova assistant | Enterprise (rating, price, hours: it answers from them) | same, kept apart |
| Place Details (place card) | Enterprise + Atmosphere, unchanged | memory + disk 6 h; offline and saved-place copies at most 30 days old |
| Photos | 400 or 800 px only | Coil disk cache (250 MB), 30 days |

Two screens asking for the same uncached search at once pay for it once.

Lists no longer have stars, prices or open/closed (Pro has none): shelves keep Google's
POPULARITY order and need a photo, as on iOS; search rows and Android Auto rows show the kind
of place and the address. The place card still shows all of it from its Details call, and the
assistant's results keep it.

## Photos

A place's lead photo on a shelf card, search row or venue directory row can come from Kova's shared photo cache, `GET <supabase>/functions/v1/google/places/photo-cached?place=<id>&w=<400|800>`
with the anon key (`data/places/PlacePhotos.kt`), following the contract in kova-web
`docs/photo-cache.md`:

- an image (or a redirect to one): shown, and kept on the phone for as long as the endpoint's
  own `Cache-Control` says;
- 404 (no photos), 429 (the server's daily cap) or 503 (its kill switch) from the endpoint
  itself: the placeholder shows; the app never goes around these to Google;
- anything else (unreachable, another 5xx, a rejected key, a reply that isn't an image): the
  same photo is asked of Google directly, under the photo budget, and kept on the phone like any
  Google photo; after three in a row the cache is skipped for 15 minutes.

Turn `photo_cache` on only after the endpoint is deployed: a function that isn't there also
answers 404, which reads as "no photos" and blanks every lead photo.

**The endpoint is not built**: kova-web's terms check found that Google's Places terms allow no
storage time for photos, so a shared server copy needs Google's written permission first. The
cache is therefore **off until Tower's `google` row says `"photo_cache": true`**; off, every
photo comes straight from Google, which is how this build behaves.

Only photos on screen are asked for: the place card's photos are a lazy row (two at open,
the rest as they are swiped to, instead of all ten at once). They come straight from Google,
each with its author shown, as Google asks.

Photos bought from Google are kept in this phone's own image cache for at most 30 days
(`PhotoCacheHeaders.MAX_AGE_SECONDS`, which Coil honours), the same kind of device cache
Google's own SDKs keep; before this change they were kept with no limit.

## Open questions for the owner

- **Caching terms.** Google's Places terms name 30 days for coordinates and allow place IDs
  indefinitely; they don't explicitly allow caching other content, and say photo names must not
  be cached (kova-web `docs/photo-cache.md` has the full reading). This change keeps short
  on-device performance caches (searches 2–6 h, place cards 6 h) and a 30-day on-device image
  lifetime. Each is one constant to shorten if the owner reads the terms more strictly. The
  shared server cache stays off without Google's permission.
- **Attribution for cached photos.** The contract returns the author in an
  `X-Kova-Photo-Attribution` header; the thumbnails don't show it yet (nor did shelf and row
  thumbnails before). The place card's photos do show their authors.
- **Server limits.** A miss at `photo-cached?place=<id>` costs the server a Details call plus
  a photo; the server needs its own per-client and daily caps.

## Android Auto

The search box searches once typing pauses (700 ms, 3+ characters), never twice in a row for the
same text after a search that came back, and at once on Search. Clearing the box stops a
search in flight. It used to search on every key from the third.
