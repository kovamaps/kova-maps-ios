# TestFlight / App Store readiness audit — 2026-11-08

Base: `origin/improve/mapbox-combined`, `3b7cf5e`. Branch: `audit/testflight-readiness`.
Xcode 27.2 (27B52), iPhoneOS 27.2 SDK; minimum deployment iOS 26.0, iPhone only.
Secrets copied from the requested local checkout; never staged or printed.

## Upload and review decision

- Signed Release archive succeeds with the configured team Q9AGJR7SC5. No compiler error or upload-blocking build warning found. App Store distribution export also succeeds, with no export warnings/errors. IPA is `/tmp/waypoint-export-audit/Waypoint.ipa` (1.0.0, build 3), Store provisioning profile, `get-task-allow=false`.
- No upload was performed. App Store Connect app registration, availability of build 3, agreements, privacy/test metadata and server-side validation are not established by an archive.
- **App Review blocker:** account creation/sign-in exists, but only Sign Out is offered (`Waypoint/Views/Account/ProfileSheet.swift:69`, `:88`; `Waypoint/Services/SupabaseBackend.swift:69`). No account deletion API/flow found. Implement account/data deletion and Apple token revocation on the backend; this is not a mechanical audit fix. [Apple requirement](https://developer.apple.com/support/offering-account-deletion-in-your-app/).
- **App Review blocker:** no easily accessible in-app privacy policy link found in the profile/settings UI (`Waypoint/Views/Account/ProfileSheet.swift:1`). Owner must supply a real published policy and add its link in-app and in App Store Connect. [Guideline 5.1.1](https://developer.apple.com/app-store/review/guidelines/#privacy).
- **Release quality failure:** `WaypointTests/MTARealtimeTests.swift:13`, `testDecodesLiveDeparturesForTheJTrain`, returns no live J departures for Flushing Av → Fulton St. Reproduced in both full unit runs. This is a live-service test, so the assertion alone does not distinguish feed/service changes from decoder problems. No test was weakened or disabled.
- **Credential follow-up:** no matching API-key literals in the current tracked tree or this branch's ancestry. An all-ref history search found Google key literals in local checkpoint commits `ad7dacc` and `b014459`, in `test_google_api.swift`, `test_google_api2.swift`, `test_google_api3.swift`. Neither commit is an ancestor of HEAD. Check exposure and rotate/restrict those credentials if still live; history was not rewritten. No key values are reproduced here.

## Safe fixes

- `ci_scripts/ci_post_clone.sh:19`: require a public Mapbox `pk.` token, reject missing/secret tokens, emit all seven app settings including empty optional values, protect generated file permissions, and escape literal `//` using an empty xcconfig expansion. HTTPS Supabase URLs previously became comments. Stubbed CI tests passed for HTTPS, all seven keys, missing token, and secret token rejection.
- `Scripts/archive.sh:27`: preserve version/build from project.yml instead of overriding build 3 with the git commit count. Updated stale release instructions in `TESTFLIGHT.md`.
- `Waypoint/Info.plist:62`: add background `audio` for the existing `.playback` / `.voicePrompt` navigation synthesizer (`Waypoint/Services/VoiceGuidanceService.swift:35`). Background location stays enabled. Locked-device guidance still requires a physical-device smoke test.
- `Waypoint/Views/Map/MapScreen.swift:876`: restrict the audit-only `-WaypointAuditHidesMap` accessibility bypass to DEBUG. All `-WaypointDebug*` paths were already DEBUG-only.
- `Waypoint/Services/GooglePlacesService.swift:129`: replace the force-unwrapped URL built from a remote place ID with a throwing guard. Remaining service unwraps are literal URLs or guarded nonempty/minimum-value paths, not unguarded decoded payload fields.
- `PRIVACY_LABEL.md:25`: replace incomplete Mapbox telemetry guidance with the resolved SDK manifests' actual categories/purposes, and document required-reason API coverage.

## Configuration audit

- `project.yml:23`: app and widget both archive as **1.0.0 (3)**. App ID `com.danielguzman.waypoint.mapbox`, widget `.widgets`. Built archive confirms both, not just source settings.
- `Waypoint/Info.plist:33`: when-in-use and always-and-when-in-use location strings, microphone and speech recognition strings present. No app camera, direct photo-library, motion, Bluetooth or local-network discovery access found. PhotosPicker selection needs no broad photo-library permission; no speculative permission strings added. Legacy NSLocationAlwaysUsageDescription is unnecessary for the iOS 26 floor.
- `Waypoint/Info.plist:67`: launch-screen dictionary, arm64 capability, portrait and both landscape orientations present; iPhone-only target means no iPad orientation requirement. `ITSAppUsesNonExemptEncryption=false` is present. No app `canOpenURL` queries found; no LSApplicationQueriesSchemes additions required. Google callback scheme is supplied through the secrets configuration.
- `Waypoint/Resources/Assets.xcassets/AppIcon.appiconset/Contents.json:1`: default/dark/tinted universal 1024 icons all exist and are 1024×1024; default marketing icon has no alpha. Xcode single-size catalogs generate smaller sizes; no missing-icon build warnings. [Apple single-size icon support](https://developer.apple.com/documentation/xcode/configuring-your-app-icon).
- `Waypoint/Resources/PrivacyInfo.xcprivacy:136`: app defaults CA92.1, App Group defaults 1C8F.1, file timestamps C617.1 match usage. Widget manifest declares shared defaults 1C8F.1 and no off-device collection. App manifest covers location, account fields, recents, saved content, support reports, screenshots and diagnostics. Its conservative linked disclosures encompass signed-in collection.
- Archive contains **12 PrivacyInfo.xcprivacy files**, including app and extension manifests and SDK resource/framework manifests. Mapbox Common/Core declare disk space E174.1 and boot time 35F9.1. No direct app/widget use of those APIs found; duplicating SDK reasons into the app manifest is unnecessary. SDK analytics must be reflected in the final App Store Connect answers, as now documented in PRIVACY_LABEL.md. [Required-reason guidance](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api).
- `project.yml:48`: simulator-only CarPlay entitlement override verified against the signed device app. Device signed entitlements contain **no CarPlay, Siri, or aps-environment**. They contain Sign in with Apple, WeatherKit, iCloud key-value and the correct App Group. Embedded development profiles authorize these capabilities; both expire 2027-10-27. Distribution signing is a separate export step.
- `WaypointWidgets/Info.plist:23`: WidgetKit extension point correct, extension embedded, App Group matches, versions match. Extension needs no independent app icon, location/audio modes, permission strings, or main-app launch/orientation keys. Live Activities are enabled on the host (`Waypoint/Info.plist:41`) and provided by `WaypointWidgets/NavigationLiveActivityWidget.swift:7`. Local ActivityKit use does not require push entitlement.
- `Waypoint/Services/WaypointIntents.swift:121`: AppShortcutsProvider present and compiled `Metadata.appintents` appears in the archive. AppIntents does not require the old Siri entitlement.
- Secret readers and CI match: MAPBOX_ACCESS_TOKEN, GOOGLE_PLACES_API_KEY, MTA_BUS_TIME_API_KEY, SUPABASE_URL, SUPABASE_ANON_KEY, GOOGLE_IOS_CLIENT_ID, GOOGLE_IOS_URL_SCHEME. All seven local values present without placeholders; runtime provider restrictions/auth configuration still need real-device checks. `supabase` matches in tracked code are imports, docs, schema and tests, not embedded keys.
- No stale inline/probe/DuoStatusBar error logs, print calls, TODO or FIXME markers found. DuoStatusBar is functional runtime layout code, not a diagnostic log: it swizzles UIKit getters (`Waypoint/Views/ReservedRegionAvoidance.swift:121`). The getter is public, but global swizzling of SwiftUI controller classes remains a compatibility risk; changing it would alter features and was intentionally left alone.
- Mapbox wordmark and attribution control remain enabled (`Waypoint/Views/Map/MapboxMapSurface.swift:350`), preserving telemetry opt-out access. Verify visibility on physical devices with cards/navigation open.

## Validation

Commands used (no WaypointUITests executed):

```sh
xcodegen generate
xcodebuild archive -project Waypoint.xcodeproj -scheme Waypoint -destination 'generic/platform=iOS' -archivePath /tmp/waypoint.xcarchive -packageAuthorizationProvider netrc -allowProvisioningUpdates
xcodebuild -exportArchive -archivePath /tmp/waypoint.xcarchive -exportPath /tmp/waypoint-export-audit -exportOptionsPlist exportOptions.plist -allowProvisioningUpdates
xcodebuild test -project Waypoint.xcodeproj -scheme Waypoint -destination 'platform=iOS Simulator,name=iPhone Duo' -packageAuthorizationProvider netrc -only-testing:WaypointTests
```

Final signed archive and `codesign --verify --deep --strict` both passed. Release binary contains no WaypointDebug or WaypointAuditHidesMap strings. Built service settings are resolved, and both app/widget plists and privacy manifests pass plutil validation.

Both unit runs: 292 executed, 9 skipped (existing live-test opt-ins), 1 failure (live J departures above). Initial and final archive logs: `/tmp/waypoint-archive.log`, `/tmp/waypoint-archive-final.log`; export log: `/tmp/waypoint-export.log`; test logs: `/tmp/waypoint-tests.log`, `/tmp/waypoint-tests-final.log`. Simulator WeatherKit JWT/location diagnostics occurred; simulator execution does not prove device WeatherKit authorization.

Host had only ~1.2 GiB free during validation: free disk space before the next archive/export. Do not delete arbitrary user files to resolve it.

Before release: physical-device checks for locked navigation/voice, permission denial, sign-in, widget/Live Activity, and provider authorization; App Store Connect privacy answers including SDKs; privacy-policy link; account deletion; live transit failure triage. No feature behavior was redesigned.

## Nonblocking archive warnings

The compiler emitted the following unique source warnings. They did not prevent a signed archive; concurrency warnings deserve follow-up, but changing isolation throughout the app is outside a mechanical readiness fix.

- `Waypoint/Services/AppleRoutesService.swift:40:26: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Services/AppleRoutesService.swift:40:47: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Services/AppleRoutesService.swift:284:26: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Services/AppleRoutesService.swift:284:47: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Services/AppleTrafficEstimator.swift:175:26: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Services/AppleTrafficEstimator.swift:175:47: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Services/AppleTrafficEstimator.swift:176:31: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Services/AppleTrafficEstimator.swift:176:52: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Services/BicycleRoutesService.swift:28:43: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/Services/BicycleRoutesService.swift:31:38: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/Services/BicycleRoutesService.swift:58:29: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/CarPlay/CarPlayController.swift:174:27: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/CarPlay/CarPlayController.swift:174:48: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/CarPlay/CarPlayController.swift:204:26: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/CarPlay/CarPlayController.swift:204:47: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/CarPlay/CarPlayController.swift:243:48: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/CarPlay/CarPlayController.swift:365:73: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/Models/DetailedPlace.swift:212:33: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/ViewModels/DirectionsViewModel.swift:137:31: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/ViewModels/DirectionsViewModel.swift:317:37: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/Services/DiskCache.swift:43:63: warning: capture of non-Sendable type 'Value.Type' in an isolated closure [#SendableMetatypes]`
- `Waypoint/Services/DiskCache.swift:43:65: warning: conformance of 'Value' to protocol 'Decodable' may be isolated and cannot be passed to actor-isolated context [#IsolatedConformances]`
- `Waypoint/Services/DiskCache.swift:43:65: warning: conformance of 'Value' to protocol 'Encodable' may be isolated and cannot be passed to actor-isolated context [#IsolatedConformances]`
- `Waypoint/Services/DiskCache.swift:90:23: warning: capture of non-Sendable type 'Value.Type' in an isolated closure [#SendableMetatypes]`
- `Waypoint/Services/DiskCache.swift:90:25: warning: conformance of 'Value' to protocol 'Decodable' may be isolated and cannot be passed to actor-isolated context [#IsolatedConformances]`
- `Waypoint/Services/DiskCache.swift:90:25: warning: conformance of 'Value' to protocol 'Encodable' may be isolated and cannot be passed to actor-isolated context [#IsolatedConformances]`
- `Waypoint/Views/Account/FeedbackForm.swift:138:23: warning: main actor-isolated property 'screenshot' can not be referenced from a Sendable closure`
- `Waypoint/Services/Formatters.swift:27:5: warning: 'nonisolated(unsafe)' is unnecessary for a constant with 'Sendable' type 'DateFormatter', consider removing it`
- `Waypoint/Services/Formatters.swift:35:5: warning: 'nonisolated(unsafe)' is unnecessary for a constant with 'Sendable' type 'DateFormatter', consider removing it`
- `Waypoint/Services/Formatters.swift:42:5: warning: 'nonisolated(unsafe)' is unnecessary for a constant with 'Sendable' type 'DateComponentsFormatter', consider removing it`
- `Waypoint/Services/Formatters.swift:50:5: warning: 'nonisolated(unsafe)' is unnecessary for a constant with 'Sendable' type 'DateComponentsFormatter', consider removing it`
- `Waypoint/Views/Map/IndoorMapLayers.swift:62:89: warning: main actor-isolated static property 'plain' can not be referenced from a nonisolated context`
- `Waypoint/Views/Map/IndoorMapLayers.swift:69:94: warning: main actor-isolated static property 'plain' can not be referenced from a nonisolated context`
- `Waypoint/Views/Map/MapScreen.swift:189:24: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:189:45: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1488:35: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1488:56: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1489:70: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1489:91: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1597:31: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1597:52: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1598:66: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:1598:87: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapScreen.swift:2505:54: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapboxMapSurface.swift:71:22: warning: conformance of underlying type of 'some View' to protocol 'View' may be isolated and cannot be passed to main actor-isolated context [#IsolatedConformances]`
- `Waypoint/Views/Map/MapboxMapSurface.swift:386:27: warning: 'camera(for:padding:bearing:pitch:maxZoom:offset:)' is deprecated: Use camera(for:camera:coordinatesPadding:maxZoom:offset:) instead. [#DeprecatedDeclaration]`
- `Waypoint/Views/Map/MapboxMapSurface.swift:391:27: warning: 'camera(for:padding:bearing:pitch:maxZoom:offset:)' is deprecated: Use camera(for:camera:coordinatesPadding:maxZoom:offset:) instead. [#DeprecatedDeclaration]`
- `Waypoint/Models/RouteOption.swift:341:54: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/Models/SearchResult.swift:17:33: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/Models/SearchResult.swift:31:17: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/ViewModels/SearchViewModel.swift:334:25: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/ViewModels/SearchViewModel.swift:335:23: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/ViewModels/SearchViewModel.swift:351:54: warning: 'placemark' was deprecated in iOS 26.0: Use location, address and addressRepresentations instead [#DeprecatedDeclaration]`
- `Waypoint/ViewModels/SearchViewModel.swift:357:20: warning: 'init(placemark:)' was deprecated in iOS 26.0: Use init(location:address:) [#DeprecatedDeclaration]`
- `Waypoint/ViewModels/SearchViewModel.swift:357:41: warning: 'MKPlacemark' was deprecated in iOS 26.0: Use MKMapItem's location, address and addressRepresentations properties instead. Use MKAddressRepresentations for formatted address strings for MapKit provided MKMapItems [#DeprecatedDeclaration]`
- `Waypoint/Services/SpotlightIndexer.swift:40:20: warning: capture of 'items' with non-Sendable type '[CSSearchableItem]' in a '@Sendable' closure [#SendableClosureCaptures]`
- `Waypoint/Services/SpotlightIndexer.swift:2:1: warning: add '@preconcurrency' to treat 'Sendable'-related errors from module 'CoreSpotlight' as warnings [#AddPreconcurrencyImport]`
