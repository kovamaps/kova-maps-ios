# App Privacy ("nutrition label") draft: Kova Maps (Mapbox build)

Answers for App Store Connect → App Privacy. Derived from the code on this branch; re-check
if a feature or SDK changes. `Waypoint/Resources/PrivacyInfo.xcprivacy` is kept consistent with this.

**Tracking: No.** No ad SDKs, no IDFA, no data broker sharing, no `NSPrivacyTrackingDomains`.

## Data types to declare ("Yes, we collect data")

| Apple data type | Collected? | Linked to identity | Tracking | Purpose | Where it comes from |
|---|---|---|---|---|---|
| Precise Location | Yes | **Yes, when signed in** | No | App Functionality | Linked: a traffic or speed-trap report sends its exact coordinates with the signed-in user ID (`SupabaseBackend.postTrafficReport`, `MapScreen.reportSpeedTrap`); Google Places/Routes requests carry the location through Kova's proxy (`GoogleProxy`) with the user's token and the install ID; nearby-report fetches send a box about 50 km across with the user's token (`TrafficReportsService`). Not linked: indoor map cells go to Overpass mirrors overpass-api.de, overpass.kumi.systems and overpass.private.coffee. Overpass (OSM) and Kova's `cameras_in_box` (anon key only) get a box about 6 km across around the driver (`SpeedCameraService`), Mapbox gets tiles, telemetry and Map Matching traces of route points ahead (`SpeedLimitService`), plus Open-Meteo and roadwork feeds. Favorites synced to Supabase are also linked location |
| Name | Yes, only if user signs in | Yes | No | App Functionality | Sign in with Apple / Google |
| Email Address | Yes, only if user signs in | Yes | No | App Functionality | Sign in with Apple / Google |
| User ID | Yes, only if user signs in | Yes | No | App Functionality | Supabase account ID |
| Search History | Yes | Yes when signed in (queries pass through Kova's proxy with the user's token; recents sync to Supabase); No when signed out | No | App Functionality | Queries go to Google Places through Kova's proxy; recents sync to Supabase when signed in. When live NYC search is enabled (`FeatureFlags.liveSearch`, Debug builds only today, off in Release/TestFlight/App Store), tapping **Search NYC live with Mapbox** also sends the query text directly to Mapbox Search Box (`LivePOI`) with the app's public Mapbox token and fixed NYC-area bounds, not through Kova's proxy and without the user ID or device coordinate. Not linked to the user by Kova; Mapbox receives the request's IP address. Results are not saved. Re-check this row before turning the flag on in Release |
| Other User Content | Yes, only if user signs in | Yes | No | App Functionality | Favorites/saved places synced to Supabase |
| Crash Data | **No**: MetricKit reports stay on-device (`CrashReportingService`) | n/a | n/a | n/a | Nothing is uploaded |
| Customer Support | Yes, only when the user sends feedback | Yes if signed in, otherwise No | No | App Functionality | "Send Feedback" form / shake-to-report: report type, message, optional reply email (Supabase `feedback` table) |
| Other Diagnostic Data | Yes, only with a feedback report and its "Include diagnostics" toggle on (default on) | Yes if signed in, otherwise No | No | App Functionality | App version/build, iOS version, hardware model, renderer, map mode, locale |
| Device ID | Yes: a random install ID made on first launch (`InstallIdentity`). With Share Install Count on (default on) it goes in the hourly check-in (`report_client_hour`/`report_client`, with app version, build, iOS version and UTC offset) and as `x-kova-install` on every Google proxy call. Not the advertising ID; reset by reinstalling | **Yes, when signed in**: both requests carry the signed-in user's token, and the check-in records the account ID (Privacy & Data footer) | No | Analytics, App Functionality (proxy budgets and abuse limits) | `RemoteConfigService.installID`, `HourlyCheckIn`, `GoogleProxy` |
| Coarse Location | Yes, only if the user turns on "Include approximate location" in a feedback report (default off) | Yes if signed in, otherwise No | No | App Functionality | Location rounded to 2 decimals (~1 km) |
| Photos or Videos | Yes, only a screenshot the user attaches to feedback | Yes if signed in, otherwise No | No | App Functionality | Private `feedback-screenshots` Storage bucket |

The resolved Mapbox 11.31.0 / Common 24.31.0 SDK manifests declare **Precise Location,
Coarse Location, User ID, Product Interaction, Other Usage Data, Performance Data, and Other
Diagnostic Data**, unlinked and not tracking, for **App Functionality and Analytics**.
Include these SDK disclosures in App Store Connect in addition to the app's table above;
where the app also links a type to an account, disclose that linked use as well. Telemetry
opt-out lives in the Mapbox attribution (ⓘ) button, which must stay visible. SDK disclosures
remain in their bundled manifests rather than being duplicated in the app manifest.

Not collected: Contacts, Health, Financial, Browsing History, Purchases, Advertising Data,
Audio Data (voice search audio is processed by Apple's speech recognizer and never stored or sent to us).

## Manifest coverage

- App: `PrivacyInfo.xcprivacy` declares the data types above and the required-reason APIs actually
  used: UserDefaults (`CA92.1` app's own defaults, `1C8F.1` App Group defaults shared with the
  widget) and file timestamps (`C617.1`, cache freshness checks in `PhotoCache`/`IndoorMapService`).
- Widget extension: own manifest (UserDefaults `1C8F.1`).
- Mapbox Common/Core manifests cover SDK disk space (`E174.1`), system boot time (`35F9.1`),
  and file timestamps (`C617.1`). The app also declares elapsed time via system uptime (`35F9.1`) and available storage via DeviceCapacity (`E174.1`).
- Third-party SDKs (MapboxMaps, GoogleSignIn, supabase-swift and their dependencies) ship their
  own manifests as SwiftPM resource bundles; Xcode merges them into the archive's privacy report.
  After the first archive run *Product → Archive → Generate Privacy Report* in Organizer and
  confirm nothing there contradicts the table above.

## Permission strings (Info.plist)

- Location (when in use): "Kova Maps uses your location to center the map and show places near you."
- Location (always and when in use): "Kova Maps uses your location in the background to keep tracking your trip and reroute you if you drift off course while another app is open."
- Microphone: "Kova Maps uses the microphone for voice search."
- Speech recognition: "Kova Maps uses speech recognition to turn your voice into a search query."
- Photos: PhotosPicker runs out of process and needs no permission string. Camera, contacts, Face ID, tracking (ATT): not used, so no strings and no ATT prompt.
- Background mode: `location` and `audio` (turn-by-turn location updates and spoken guidance while locked/backgrounded). Review notes should say so.
