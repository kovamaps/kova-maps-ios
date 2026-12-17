# Shipping the Mapbox build to TestFlight

Not the App Store: internal/external beta testing only. **Nothing here has been uploaded,
archived for submission, or changed in your Apple account.** The repo side is prepared; the
numbered list below is what only you can do, in order.

## What this branch ships as

| | Value |
|---|---|
| Bundle ID (app) | `com.danielguzman.waypoint.mapbox` (was the MapKit app's `com.danielguzman.waypoint`) |
| Bundle ID (widget) | `com.danielguzman.waypoint.mapbox.widgets` |
| Display name | `Kova Maps` (build setting `APP_DISPLAY_NAME`; use `Kova Maps MB` on devices that also have the MapKit app) |
| Team | `Q9AGJR7SC5` (personal team, Daniel Lantigua) |
| App Group | `group.com.danielguzman.waypoint.mapbox` (separate from MapKit so widget/Live Activity data never mixes) |
| Capabilities | App Groups, WeatherKit, iCloud key-value storage, Sign in with Apple |
| Version / build | `MARKETING_VERSION` 1.0.0; `CURRENT_PROJECT_VERSION` 3 in `project.yml` |
| Excluded on device | CarPlay entitlement (Apple has not granted it; it is simulator-only, see `project.yml`) |

> Before this change the branch used the MapKit bundle ID, so archiving it would have collided with
> the MapKit app. If your "Kova Maps MB" device installs override the bundle ID on the command line,
> that override is now redundant and can go.

## Repo side (done)

- [x] Release archive config, bundle IDs, entitlements, display name, app group
- [x] `Scripts/archive.sh`: refuses a missing/`sk.`/non-`pk.` Mapbox token, uses `-packageAuthorizationProvider netrc` and `-allowProvisioningUpdates`
- [x] `ci_scripts/ci_post_clone.sh`: writes every key from Xcode Cloud env vars
- [x] Privacy manifests + usage strings + `PRIVACY_LABEL.md`
- [x] Debug flags (`-WaypointDebugCamera`, `-WaypointDebugNavigation`, `DebugNavigationFixture`) are `#if DEBUG` only; stray `print` removed
- [x] `ITSAppUsesNonExemptEncryption = false` (HTTPS only)
- [x] Release configuration compiles for generic iOS device with signing off (dry run)

## Done in the portals (Oct 27, 2026, team Q9AGJR7SC5, not Civic Politics)

- [x] App Group `group.com.danielguzman.waypoint.mapbox` registered
- [x] App IDs `com.danielguzman.waypoint.mapbox` and `.mapbox.widgets` already existed (made by Xcode) with App Groups (incl. the new group), iCloud, Sign in with Apple, WeatherKit enabled (widget: App Groups)
- [x] App Store Connect record created: **Kova Maps** (renamed from "Waypoint: Maps & Navigation" on Oct 29, 2026; Kova is the umbrella brand for the apps), bundle ID `com.danielguzman.waypoint.mapbox`, SKU `waypoint-mapbox-001`, app ID 6827830148 ("Waypoint Maps" was taken; the name can be changed before release)
- [x] Google Cloud (project "Waypoint iOS"): the Places/Routes key already allows both bundle IDs and only Air Quality, Places (New), Routes, Weather. New iOS OAuth client "Waypoint iOS Mapbox" for `.mapbox`: client ID `1010825897096-m9vrnmhfc5bjh0a80gh0bt2am4kt0mk7.apps.googleusercontent.com`, URL scheme `com.googleusercontent.apps.1010825897096-m9vrnmhfc5bjh0a80gh0bt2am4kt0mk7` (put both in `Secrets.xcconfig` as `GOOGLE_IOS_CLIENT_ID` / `GOOGLE_IOS_URL_SCHEME`).
- [x] Supabase (project "Waypoint iOS"): the new client ID was added to the Google provider and `com.danielguzman.waypoint.mapbox` to the Apple provider's client IDs.
- [x] Privacy policy published at https://xdaniel1.github.io/kova-privacy/ (GitHub Pages, repo `xDaniel1/kova-privacy`, kept outside this repo; one umbrella policy for all Kova apps; the old `waypoint-privacy` URL redirects here)
- [x] TestFlight → Test Information saved (Oct 28, 2026): feedback email, privacy policy URL, review contact, beta description. "What to Test" is entered per build when one is uploaded.
- [x] Mapbox billing added (pay-as-you-go, free monthly tiers); public token set in the local `Secrets.xcconfig`
- [x] App Privacy published (Oct 28, 2026) from `PRIVACY_LABEL.md`: Name, Email, Precise Location, Other User Content, Search History, User ID (linked, App Functionality) and Product Interaction (not linked, Analytics); no tracking. Privacy policy URL set.
- [x] Mapbox usage notifications (email only, they never pause service): Maps SDKs for Mobile at 20,000 monthly active users, Directions API at 50,000 requests/month. Mapbox has no hard spend cap.
- [x] App Store availability set to the **United States only** (so EU trader status is not required). Add countries later only after declaring trader status.
- Google OAuth consent screen is in **Testing** mode: only listed test users can use Google Sign-In until it is published. Add testers as test users or publish the app.
- The existing "Waypoint iOS" record (6807999765) is the MapKit app (`com.danielguzman.waypoint`). Leave it alone.

## Only you can do (in this order)

1. **Account Holder: accept the updated Apple Developer Program License Agreement** (developer.apple.com/account; App Store Connect shows a banner). Uploads and updates are blocked until then. EU trader status (DSA) is only needed if the app is offered in the EU; availability is US-only for now.
2. **Mapbox portal** (done; kept for reference): create a **public `pk.` token** (default public scopes). No secret download token is needed: MapboxMaps 11.31 resolves from GitHub with no `.netrc`. Optionally add a URL restriction. Put it in `Secrets.xcconfig` as `MAPBOX_ACCESS_TOKEN`. Never use an `sk.` token.
3. **Fill in `Secrets.xcconfig`** (git-ignored). Required: `MAPBOX_ACCESS_TOKEN`. Optional (feature just turns off): `SUPABASE_URL`, `SUPABASE_ANON_KEY` (publishable or `anon` only), `GOOGLE_IOS_CLIENT_ID`, `GOOGLE_IOS_URL_SCHEME`, and for Google place data, transit/bike routes and live bus times either `KOVA_SERVICE_ROUTE = direct` with the restricted `GOOGLE_PLACES_API_KEY` and `MTA_BUS_TIME_API_KEY` (the current default; only the keys fingerprinted in `Scripts/allowed-client-keys.txt` pass the check) or `KOVA_SERVICE_ROUTE = proxy` with no key lines (Kova's server holds them). **Delete** optional lines you are not using rather than leaving `YOUR_...` placeholders: every value in this file is readable from the shipped app bundle, and `Scripts/check-release-secrets.sh` refuses the archive for any key it doesn't recognise.
3a. **Release blockers for the first build with Kova's proxy:** rotate the Google and MTA keys older builds shipped ([docs/key-rotation.md](docs/key-rotation.md)), and deploy the `delete-account` function with a Sign in with Apple key so deleting an account revokes Apple's tokens ([docs/account-deletion.md](docs/account-deletion.md)).
3b. **Release blocker for build 85 (database before app):** the production project needs the `sync_snapshots.version` column **and** the newest-wins trigger in place of Tower's `sync_snapshots_touch` clamp **before** build 85 is uploaded or offered to any tester. The version-only migration (kova-web `20261205140000` on its own) is **not enough**. Apply one of:
    - the full iOS schema, `supabase/schema.sql` from this branch (adds `version`, installs newest-wins and drops `sync_snapshots_touch`); then deploy `delete-account` right after it (see [docs/account-deletion.md](docs/account-deletion.md)); or
    - kova-web's `20261205140000` **and** its after-mobile `supabase/after-mobile/20261205150000_sync_snapshots_newest_wins.sql` (which drops `sync_snapshots_touch`).

    Without the column, build 85 stops syncing ("waiting for a server update"; places stay on the phone). With Tower's clamp still installed, a phone whose clock runs ahead gets its writes stamped earlier; build 85 recognises those as its own (same version step, same content), but the clamp should not stay. Order: (1) the migration, (2) check both landed: `select 1 from information_schema.columns where table_schema = 'public' and table_name = 'sync_snapshots' and column_name = 'version';` returns a row, and `select 1 from pg_trigger where tgrelid = 'public.sync_snapshots'::regclass and tgname = 'sync_snapshots_touch';` returns **none**, (3) only then archive and upload build 85.
4. **App Privacy**: done and published. Re-publish if a feature or SDK changes what is collected.
5. **Export compliance**: already answered in the build (`ITSAppUsesNonExemptEncryption = false`). If App Store Connect still asks, choose "standard encryption / exempt (HTTPS only)".
6. **TestFlight → Test Information** (done, except "What to Test" per build): no sign-in required for review. Note for reviewers that background location is for turn-by-turn navigation.
7. **Cut the build** when you say the beta is ready: `./Scripts/archive.sh`, then upload `build/export/Waypoint.ipa` (the file name stays `Waypoint`; the app's display name is Kova Maps) with Xcode Organizer or Transporter (the script never uploads). Wait for "Processing" to finish.
8. **Tester groups**: internal group first (instant, up to 100 team members); then an external group, add the build, submit for Beta App Review (first build of each version), then share the public link or email invites.
9. TestFlight builds expire after 90 days.

## Keys: what degrades without them

| Missing | Result |
|---|---|
| `MAPBOX_ACCESS_TOKEN` | Map is blank for everyone. **Hard requirement.** |
| Supabase pair | Sign-in/sync off. With `KOVA_SERVICE_ROUTE = proxy` also Google place data, transit/bike routes and live bus times (Apple-only fallbacks and scheduled bus times) |
| `GOOGLE_PLACES_API_KEY` (direct route) | A Release build is refused: with `KOVA_SERVICE_ROUTE` direct or blank (or never set) the key must be the restricted one in `Scripts/allowed-client-keys.txt`. Set `KOVA_SERVICE_ROUTE = proxy` to build without it. (A Debug build falls back to the proxy route.) |
| `MTA_BUS_TIME_API_KEY` (direct route) | Scheduled bus times only |
| Google client ID/scheme | Google login off (set both or neither) |

## Known tester-facing limits

- Mapbox ornaments: logo and ⓘ attribution button are **visible** (bottom left, just above the tab bar or place card; during navigation, beside the recenter button) in this tree. If any later commit hides them, that violates Mapbox's terms (logo and attribution must stay visible; the ⓘ button also hosts the telemetry opt-out).
- NYC-only features (everyone else sees them empty or silently off): MTA subway/bus data, live arrivals and subway line colours, NYC DOT speed limits (OSM fallback elsewhere), indoor venue maps (15 bundled venues), and the Apple-style traffic estimator baselines are tuned on NYC data. The city-guides list is global.
- Voice search uses the current locale, with US English as a fallback.

## Ready-to-paste TestFlight text

**Beta App Description**

Kova Maps is a fast, clean map app for getting around: search places, see ratings, photos and hours, get driving, transit, walking and cycling directions, and follow turn-by-turn navigation with live traffic colours, voice guidance, lane guidance and speed limits. Maps are rendered with Mapbox. This beta is early: transit live data and some extras currently cover New York City only.

**What to Test**

Thanks for testing Kova Maps! Please try:
1. Allow location "While Using", then "Always" when asked, and check the map centres on you.
2. Search for a place by typing, then by voice (tap the mic). Open a place card.
3. Get directions to somewhere nearby by car, then start navigation. Check the route line, turn prompts, voice, and that it reroutes if you miss a turn (please do this as a passenger).
4. Try transit, walking and cycling directions.
5. Deny location permission (Settings → Kova Maps) and turn on Airplane Mode: the app should stay usable and show an offline banner, not crash.
6. Sign in with Apple or Google (optional) and save a favorite.
Known: transit data, indoor maps and some speed limits are New York only. Send feedback with the TestFlight screenshot tool, including what you were doing and what city you were in.
