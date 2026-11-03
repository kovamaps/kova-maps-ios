# Shipping the Mapbox build to TestFlight

Not the App Store: internal/external beta testing only. **Nothing here has been uploaded,
archived for submission, or changed in your Apple account.** The repo side is prepared; the
numbered list below is what only you can do, in order.

## What this branch ships as

| | Value |
|---|---|
| Bundle ID (app) | `com.danielguzman.waypoint.mapbox` (was the MapKit app's `com.danielguzman.waypoint`) |
| Bundle ID (widget) | `com.danielguzman.waypoint.mapbox.widgets` |
| Display name | `Waypoint` (build setting `APP_DISPLAY_NAME`; use `Waypoint MB` on devices that also have the MapKit app) |
| Team | `Q9AGJR7SC5` (personal team, Daniel Lantigua) |
| App Group | `group.com.danielguzman.waypoint.mapbox` (separate from MapKit so widget/Live Activity data never mixes) |
| Capabilities | App Groups, WeatherKit, iCloud key-value storage, Sign in with Apple |
| Version / build | `MARKETING_VERSION` 0.2.0 in `project.yml`; build number = `git rev-list --count HEAD`, set by `Scripts/archive.sh` |
| Excluded on device | CarPlay entitlement (Apple has not granted it; it is simulator-only, see `project.yml`) |

> Before this change the branch used the MapKit bundle ID, so archiving it would have collided with
> the MapKit app. If your "Waypoint MB" device installs override the bundle ID on the command line,
> that override is now redundant and can go.

## Repo side (done)

- [x] Release archive config, bundle IDs, entitlements, display name, app group
- [x] `Scripts/archive.sh`: refuses a missing/`sk.`/non-`pk.` Mapbox token, uses `-packageAuthorizationProvider netrc` and `-allowProvisioningUpdates`
- [x] `ci_scripts/ci_post_clone.sh`: writes every key from Xcode Cloud env vars
- [x] Privacy manifests + usage strings + `PRIVACY_LABEL.md`
- [x] Debug flags (`-WaypointDebugCamera`, `-WaypointDebugNavigation`, `DebugNavigationFixture`) are `#if DEBUG` only; stray `print` removed
- [x] `ITSAppUsesNonExemptEncryption = false` (HTTPS only)
- [x] Release configuration compiles for generic iOS device with signing off (dry run)

## Only you can do (in this order)

1. **Developer Program**: confirm the personal team `Q9AGJR7SC5` is active.
2. **Register App Groups ID** `group.com.danielguzman.waypoint.mapbox` (developer.apple.com → Identifiers → App Groups).
3. **Register two App IDs** (Identifiers → +): `com.danielguzman.waypoint.mapbox` with App Groups (select the group above), WeatherKit, iCloud (key-value), Sign in with Apple; and `com.danielguzman.waypoint.mapbox.widgets` with App Groups. WeatherKit propagates slowly, so do this before archiving.
4. **Mapbox portal** (account.mapbox.com): create a **public `pk.` token** for the app (default public scopes are enough). No secret download token is needed: MapboxMaps 11.31 resolves from GitHub with no `.netrc`. Optionally add a URL restriction. Put it in `Secrets.xcconfig` as `MAPBOX_ACCESS_TOKEN`. Never use an `sk.` token.
5. **Google Cloud**: restrict the Places/Routes API key to iOS apps with bundle ID `com.danielguzman.waypoint.mapbox`, and restrict APIs to Places API (New) + Routes. If you want Google Sign-In, create an iOS OAuth client for the `.mapbox` bundle ID and add it to Supabase → Authentication → Providers → Google.
6. **Supabase** (optional): add `com.danielguzman.waypoint.mapbox` as an Apple provider client ID. The anon key is designed to ship in the app; make sure RLS from `supabase/schema.sql` is applied.
7. **Fill in `Secrets.xcconfig`** (git-ignored). Required: `GOOGLE_PLACES_API_KEY`, `MAPBOX_ACCESS_TOKEN`. Optional (feature just turns off): `MTA_BUS_TIME_API_KEY`, `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `GOOGLE_IOS_CLIENT_ID`, `GOOGLE_IOS_URL_SCHEME`. **Delete** optional lines you are not using rather than leaving `YOUR_...` placeholders. Note: every key in this file is readable from the shipped app bundle, so restriction in the provider consoles is the real protection.
8. **App Store Connect → Apps → +**: new iOS app, name (Waypoint may be taken; pick a unique name), bundle ID `com.danielguzman.waypoint.mapbox`, SKU of your choice.
9. **App Privacy**: answer from `PRIVACY_LABEL.md` (required before external testing). Add a privacy policy URL (required for external TestFlight).
10. **Export compliance**: already answered in the build (`ITSAppUsesNonExemptEncryption = false`). If App Store Connect still asks, choose "standard encryption / exempt (HTTPS only)".
11. **TestFlight → Test Information**: paste the text below, add feedback email and contact info (name, phone, email), no sign-in required for review. Note for reviewers that background location is for turn-by-turn navigation.
12. **Cut the build**: `./Scripts/archive.sh`, then upload `build/export/Waypoint.ipa` with Xcode Organizer or Transporter (the script never uploads). Wait for "Processing" to finish.
13. **Tester groups**: internal group first (instant, up to 100 team members); then an external group, add the build, submit for Beta App Review (first build of each version), then share the public link or email invites.
14. TestFlight builds expire after 90 days.

## Keys: what degrades without them

| Missing | Result |
|---|---|
| `MAPBOX_ACCESS_TOKEN` | Map is blank for everyone. **Hard requirement.** |
| `GOOGLE_PLACES_API_KEY` | Falls back to Apple-only place data; no Google routes for transit/bike |
| `MTA_BUS_TIME_API_KEY` | Bus rides show scheduled times |
| Supabase pair | Sign-in/sync off |
| Google client ID/scheme | Google login off (set both or neither) |

## Known tester-facing limits

- Mapbox ornaments: logo and ⓘ attribution button are **visible** (bottom left, just above the tab bar or place card; during navigation, beside the recenter button) in this tree. If any later commit hides them, that violates Mapbox's terms (logo and attribution must stay visible; the ⓘ button also hosts the telemetry opt-out).
- NYC-only features (everyone else sees them empty or silently off): MTA subway/bus data, live arrivals and subway line colours, NYC DOT speed limits (OSM fallback elsewhere), indoor venue maps (15 bundled venues), and the Apple-style traffic estimator baselines are tuned on NYC data. The city-guides list is global.
- Voice search recogniser is fixed to US English.

## Ready-to-paste TestFlight text

**Beta App Description**

Waypoint is a fast, clean map app for getting around: search places, see ratings, photos and hours, get driving, transit, walking and cycling directions, and follow turn-by-turn navigation with live traffic colours, voice guidance, lane guidance and speed limits. Maps are rendered with Mapbox. This beta is early: transit live data and some extras currently cover New York City only.

**What to Test**

Thanks for testing Waypoint! Please try:
1. Allow location "While Using", then "Always" when asked, and check the map centres on you.
2. Search for a place by typing, then by voice (tap the mic). Open a place card.
3. Get directions to somewhere nearby by car, then start navigation. Check the route line, turn prompts, voice, and that it reroutes if you miss a turn (please do this as a passenger).
4. Try transit, walking and cycling directions.
5. Deny location permission (Settings → Waypoint) and turn on Airplane Mode: the app should stay usable and show an offline banner, not crash.
6. Sign in with Apple or Google (optional) and save a favorite.
Known: transit data, indoor maps and some speed limits are New York only. Send feedback with the TestFlight screenshot tool, including what you were doing and what city you were in.
