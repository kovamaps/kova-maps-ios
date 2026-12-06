# Android security hardening (Dec 2026): what still needs the owner

The app-side changes are on branch `sec/hardening-android`. These steps are live changes the
branch does not (and must not) make itself.

## Google keys
1. **Rotate the old Places/Routes REST key and the Gemini key** that earlier builds shipped in
   `BuildConfig`. Anyone with an old APK can read them. Do it once this build is the minimum
   (Tower `minimum_version` for Android), or sooner and accept that older builds lose Google data.
2. **Restrict the Maps SDK key** (`MAPS_API_KEY`, in the manifest): Android apps
   `com.kovamaps.android` + release SHA-1 `66:49:10:81:7D:A6:EF:EB:77:19:F5:39:CB:EE:C3:43:39:0F:F2:13`
   (+ Play App Signing SHA-1, + debug SHA-1 for development); API restriction Maps SDK for Android only.
3. Deploy kova-web's `google` function from `sec/hardening` (routes `places/*`, `routes`, `gemini`,
   budgets, `x-kova-install` / `x-kova-platform`). Until it is live, this build's place search,
   directions and assistant fail with the proxy's error message.

## Sign-in
4. Publish `https://app.kovamaps.com/.well-known/assetlinks.json` and the `/auth/android` landing
   page, and add `https://app.kovamaps.com/auth/android` to Supabase Auth redirect URLs
   (keep `com.kovamaps.android://login-callback`). Details: `docs/android-app-links.md`.

## Database
5. `traffic_reports.user_id`: the Android app no longer selects it. Once iOS and web also stop
   reading it, withhold it from readers, e.g.
   `revoke select on public.traffic_reports from authenticated; grant select (id, kind, latitude, longitude, created_at) on public.traffic_reports to authenticated;`
   (insert/delete policies keep working; `insert ... returning id` needs only `id`).
   Masking it instead (a zero UUID for other people's rows, as kova-web's 1147bbc tolerates) also
   works: Android does not select the column at all. Its own reports are recognised from the ids
   it filed, so a report filed from another device shows "flag" rather than "remove" on Android.
6. Confirm `public.delete_my_account()` exists in production (iOS `supabase/schema.sql`); Android
   account deletion now calls it directly.

## Network
7. **Certificate pinning: not done, on purpose.** The app refuses cleartext everywhere and trusts only
   system CAs in release (`res/xml/network_security_config.xml`), and the build refuses server keys
   (`clientSafe` in `app/build.gradle.kts`). Pinning Supabase (Cloudflare), Google or the CDN would
   break every installed copy the day one of them changes CA. Revisit only if Kova fronts its
   own API on a domain whose certificate it controls; then pin two SPKIs (current + backup) with
   an `expiration` on the pin set.
8. `GEMINI_API_KEY` in `local.properties` is no longer read by the build; delete it once the key
   is rotated (step 1).
