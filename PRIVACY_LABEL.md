# App Privacy ("nutrition label") draft: Kova Maps (Mapbox build)

Answers for App Store Connect → App Privacy. Derived from the code on this branch; re-check
if a feature or SDK changes. `Waypoint/Resources/PrivacyInfo.xcprivacy` is kept consistent with this.

**Tracking: No.** No ad SDKs, no IDFA, no data broker sharing, no `NSPrivacyTrackingDomains`.

## Data types to declare ("Yes, we collect data")

| Apple data type | Collected? | Linked to identity | Tracking | Purpose | Where it comes from |
|---|---|---|---|---|---|
| Precise Location | Yes | No (Yes only if you treat Supabase-synced favorites coordinates as location) | No | App Functionality | Sent to Google Places/Routes, Open-Meteo, Overpass (OSM) and Mapbox tiles/telemetry to show nearby places, routes, weather, speed limits |
| Name | Yes, only if user signs in | Yes | No | App Functionality | Sign in with Apple / Google |
| Email Address | Yes, only if user signs in | Yes | No | App Functionality | Sign in with Apple / Google |
| User ID | Yes, only if user signs in | Yes | No | App Functionality | Supabase account ID |
| Search History | Yes | No when signed out; Yes if synced | No | App Functionality | Queries go to Google Places; recents sync to Supabase when signed in |
| Other User Content | Yes, only if user signs in | Yes | No | App Functionality | Favorites/saved places synced to Supabase |
| Diagnostics / Crash Data | **No**: MetricKit reports stay on-device (`CrashReportingService`) | n/a | n/a | n/a | Nothing is uploaded |

Mapbox Maps SDK sends anonymous usage and location-derived telemetry. Mapbox documents this
as "Product Interaction", "Coarse/Precise Location" and "Diagnostics", not linked to identity,
for Analytics / App Functionality. Declare Precise Location (already above) and, to match
Mapbox's published guidance, also **Product Interaction → Analytics, not linked, not tracking**.
Verify against https://docs.mapbox.com/ios/maps/guides/privacy/ before submitting. Telemetry
opt-out lives in the Mapbox attribution (ⓘ) button, which is one more reason it must stay visible.

Not collected: Contacts, Photos, Health, Financial, Browsing History, Purchases, Advertising Data,
Audio Data (voice search audio is processed by Apple's speech recognizer and never stored or sent to us).

## Manifest coverage

- App: `PrivacyInfo.xcprivacy` declares the data types above and the required-reason APIs actually
  used: UserDefaults (`CA92.1` app's own defaults, `1C8F.1` App Group defaults shared with the
  widget) and file timestamps (`C617.1`, cache freshness checks in `PhotoCache`/`IndoorMapService`).
- Widget extension: own manifest (UserDefaults `1C8F.1`).
- Third-party SDKs (MapboxMaps, GoogleSignIn, supabase-swift and their dependencies) ship their
  own manifests as SwiftPM resource bundles; Xcode merges them into the archive's privacy report.
  After the first archive run *Product → Archive → Generate Privacy Report* in Organizer and
  confirm nothing there contradicts the table above.

## Permission strings (Info.plist)

- Location (when in use): "Kova Maps uses your location to center the map and show places near you."
- Location (always and when in use): "Kova Maps uses your location in the background to keep tracking your trip and reroute you if you drift off course while another app is open."
- Microphone: "Kova Maps uses the microphone for voice search."
- Speech recognition: "Kova Maps uses speech recognition to turn your voice into a search query."
- Photos, camera, contacts, Face ID, tracking (ATT): not used, so no strings and no ATT prompt.
- Background mode: `location` only (turn-by-turn). Review notes should say so.
