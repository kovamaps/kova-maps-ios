# Kova Maps for Android

Kotlin + Jetpack Compose edition of Kova Maps. It shares the account and the `sync_snapshots` row with the iPhone app and app.kovamaps.com, so favorites and recents follow you across all three.

## What works

- Google Maps with light/dark styling, satellite, terrain, traffic layer, 3D buildings, indoor maps, tappable POIs
- Search with autocomplete, category shortcuts, voice search, Discover shelves, weather chip
- Place cards: photos, rating, hours status, reviews, call, website, share, save
- Directions for drive, walk, transit and bike with alternates, traffic-coloured route line, multi-stop trips
- Turn-by-turn: course-up tilted camera that zooms out with speed, spoken prompts that duck music, off-route detection and reroute, foreground notification with the next turn
- Favorites (emoji, colour, label) and recents, synced with a three-way merge identical to iOS
- Traffic reports shared with iOS drivers
- **Ask Kova**: a Gemini assistant with function calling over the app's own search, place details, directions, navigation, favorites and recents. It shows results on the map and can start navigation.
- Works with Gemini and Android intents: `geo:` and `google.navigation:` links, shared text, and launcher shortcuts open the right screen

## Build

```sh
brew install openjdk@17
sdkmanager "platforms;android-35" "build-tools;35.0.0" "platform-tools"
cp android/local.properties.example android/local.properties   # fill in keys
cd android && ./gradlew :app:assembleDebug :app:testDebugUnitTest
```

`local.properties` is git-ignored. Every key is optional; a missing key switches that feature off.

| Key | Used for |
|---|---|
| `MAPS_API_KEY` | Maps SDK for Android (the map itself) only. Restrict it to package `com.kovamaps.android` plus every signing SHA-1, and to the Maps SDK for Android API. |
| `SUPABASE_URL`, `SUPABASE_ANON_KEY` | Accounts and sync, and places, routes and Ask Kova: those go through the project's `google` edge function (kova-web `docs/google-proxy.md`), which holds the Google key. No Places, Routes or Gemini key ships in the app. |

Sign-in, session storage, backups and the App Link are described in `docs/android-app-links.md`.
Apply the shared `sync_snapshots.version` migration before shipping this Android build. Release
builds require `python3` for the archive scanner. [Release prerequisites](docs/security-hardening.md)

## Versions and releases

- `versionName` is the shared Kova version (`1.0.0`), the same number iOS, web and Tower use.
- `versionCode` is the Android build number. It starts at 1, goes up by one with every release build and never resets, even when the version changes. Settings → About shows both.
- Both live in `android/version.properties`. Don't edit them by hand: run `android/scripts/release.sh` (next build) or `android/scripts/release.sh 1.0.1` (next build under a new version). It needs a `## [version] (build N)` section in `android/CHANGELOG.md`, runs the tests, builds the signed AAB and APK into `android/release/`, commits and tags `android-v<version>-b<build>`.

## Setup notes

- Supabase Auth allows `com.kovamaps.android://login-callback` as a redirect, so Google sign-in returns to the app.
- Release builds sign with `~/.kova/keystore.properties` (outside the repo, override with `KOVA_KEYSTORE_PROPERTIES`). Both the debug and release SHA-1s are on the Maps key. Back up `~/.kova/`: losing it means you can't update the Play listing.
- Ask Kova uses a free-tier Gemini key from the "Kova Gemini" Cloud project. The client tries Gemini 3.8 Flash, then 3.5 Flash, then 3.1 Flash Lite, retrying when the free tier is busy. Gemini 3 requires thought signatures to be echoed on tool calls, which `GeminiClient` does.
