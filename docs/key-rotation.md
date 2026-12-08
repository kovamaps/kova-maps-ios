# Rotating the keys earlier builds shipped

Builds before the proxy (every TestFlight build up to and including 1.0.0 build 83) carried two
server-grade keys in their `Info.plist`, readable by anyone who downloads the app:

- `GOOGLE_PLACES_API_KEY`: Google Maps Platform (Places, Routes, photos).
- `MTA_BUS_TIME_API_KEY`: MTA Bus Time.

Current builds hold neither: Google and Bus Time calls go through Kova's `google` edge function
(kova-web `supabase/functions/google`), and `Scripts/check-release-secrets.sh` refuses an archive
that carries either. Taking a key out of the app does **not** revoke it, though. Anyone who pulled
it from an old build can still call Google directly, outside every budget the proxy keeps, and
that is billed to Kova.

**Release blocker (owner only):** do this before, or together with, the first build that ships
the proxy. Nothing in this repo does it for you.

## Before you start

- The `google` function is deployed and answering for every client (kova-web
  `docs/google-cost.md`, steps 1-6). The MTA key is currently set there as
  `MTA_BUS_TIME_API_KEY` (step 1 of that list sets the old key so buses keep working).
- Decide how long old builds may keep working. Once the old Google key is deleted, Google place
  cards, photos, shelves and transit/bike routes in those builds fall back to Apple's data. Old
  builds keep scheduled bus times when the old MTA key stops.

## Google

1. Google Cloud console → the Kova project → APIs & Services → Credentials → **Create
   credentials → API key**. Restrict it: **API restrictions** to Places API (New) and Routes API
   only; **Application restrictions: None** (it's used from the server, so no bundle ID or
   referrer). Name it `kova-proxy-server`.
2. `supabase secrets set GOOGLE_API_KEY=<new key>` on the project that runs `google`. Open a
   place in the app and check its card has a rating and photos.
3. Watch the old key's traffic: Credentials → the old key → *Metrics* (or APIs & Services →
   Metrics filtered by credential). When only old builds use it, the numbers fall as testers
   update.
4. **Delete the old key** (Credentials → old key → Delete). If you can't wait, *Regenerate key*
   invalidates the old string immediately and the regenerated one goes in step 2. Deleting a key
   is permanent after Google's 30-day undelete window.
5. Check the billing report the next day: no spend should be attributed to the old key.

## MTA Bus Time

1. Request a new key at https://register.developer.obanyc.com (free, emailed).
2. `supabase secrets set MTA_BUS_TIME_API_KEY=<new key>`. Open a bus stop in the app and check
   live arrivals show.
3. MTA has no self-service revoke: email the address on the Bus Time developer page asking them
   to deactivate the old key (quote its first and last four characters, never the whole key).

## Everywhere the old values may still be

- Xcode Cloud → the workflow → Environment: delete `GOOGLE_PLACES_API_KEY` and
  `MTA_BUS_TIME_API_KEY` if they're still listed (`ci_scripts/ci_post_clone.sh` no longer reads
  them, and `check-release-secrets.sh` refuses the build if they reach `Secrets.xcconfig`).
- Your local `Secrets.xcconfig` (git-ignored): delete both lines.
- The MapKit app's `Secrets.xcconfig` and Xcode Cloud workflow, if it still uses the same keys:
  rotating breaks its Google features until it moves to the proxy too.
- Password manager or notes: replace the old values.

## Done when

- [ ] `GOOGLE_API_KEY` is the new restricted key and a place card loads.
- [ ] The old Google key is deleted (or regenerated) and shows no traffic.
- [ ] `MTA_BUS_TIME_API_KEY` is the new key and live bus times load; MTA asked to deactivate the old one.
- [ ] No Xcode Cloud workflow or local config holds either old key.
