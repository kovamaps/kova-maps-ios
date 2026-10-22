# Releasing Waypoint

How a change gets from a branch into people's hands, and what's left before 1.0 can go on the
App Store. For the one-time TestFlight account setup, see [TESTFLIGHT.md](TESTFLIGHT.md).

**Launch plan:** free app, United States only, published under Daniel Lantigua's individual Apple
Developer account.

---

## The process

### Versions and build numbers
- **Version** (`MARKETING_VERSION` in `project.yml`) is what users see in the App Store. It follows
  [Semantic Versioning](https://semver.org): `MAJOR.MINOR.PATCH`.
  - **PATCH** (1.0.0 → 1.0.1): bug fixes only.
  - **MINOR** (1.0 → 1.1): new features that don't break anything.
  - **MAJOR** (1.x → 2.0): big redesigns, or changes that drop old iOS versions.
  - Bump it in its own commit: `Bump version to 1.1.0`.
- **Build number** (`CFBundleVersion`) tells uploads apart. It's set automatically by
  `Scripts/archive.sh` to the number of commits on `main`, so it always goes up. Never edit it by hand.
- Every archive is tagged `v<version>-build<number>` (for example `v1.0.0-build412`), so any crash
  report or bug report ("v1.0.0 (412)", shown at the bottom of Profile) points to the exact code.

### Branches
- `main` is always releasable. App Store builds only come from `main`; the archive script refuses
  other branches unless you pass `ALLOW_BRANCH=1` for a one-off TestFlight build.
- Every change goes on its own branch, pushed to GitHub, and merges through a pull request.
- Experiments that may never ship (like `argon/…`) still get pushed, so they're backed up.
- Fixes that affect the map go to both renderers: MapKit (`main`) and Mapbox (`experiment/mapbox-2`).

### Changelog
- Every PR adds a line to `## [Unreleased]` in [CHANGELOG.md](CHANGELOG.md), under **Added**,
  **Changed**, **Fixed**, or **Removed**, written for users ("Directions no longer…"), not
  developers.
- At release time, rename `[Unreleased]` to `## [1.0.0] - YYYY-MM-DD` and start a fresh
  `[Unreleased]` above it. The new section becomes the App Store "What's New" text.

### Cutting a release
1. On `main`: make sure the full test suite passes (once, before the release).
2. Bump `MARKETING_VERSION` if this is a new version, and date the changelog section. Commit both.
3. `./Scripts/archive.sh`. This needs a clean tree on `main`, then archives, exports, and tags the commit.
4. Upload `build/export/Waypoint.ipa` (Xcode Organizer or Transporter), then `git push origin <tag>`.
5. In TestFlight, install the build on a real iPhone and run the smoke test below.
6. In App Store Connect: attach the build to the version, paste "What's New" from the changelog,
   and submit for review.
7. After approval: release it, then create a GitHub Release for the tag with the same notes.

### Smoke test (real device, every release)
- [ ] Fresh install: location permission prompt appears with the right text; the map centers on you.
- [ ] Search for a place, open it, get driving directions, and start navigation; voice guidance speaks.
- [ ] Background the app mid-trip; turn notifications still arrive; ending the trip stops location use.
- [ ] Transit and walking directions load.
- [ ] Sign in with Apple, sign out, sign in with Google, then **Delete Account** and confirm it's gone.
- [ ] Profile shows the right version and build, and the Privacy / Terms / Support links open.
- [ ] Airplane mode: the app doesn't crash and shows offline states.

---

## Launch checklist (1.0)

Status: ✅ done · 🟡 started / needs you · ⛔ not started

### App Review blockers
| | Item | Notes |
|---|---|---|
| ✅ | In-app account deletion (guideline 5.1.1(v)) | Profile → Delete Account. Database function live in Supabase since 2026-10-21. |
| 🟡 | Privacy policy URL | Drafted in `docs/privacy.md`. Fill in `[SUPPORT EMAIL]` and `[EFFECTIVE DATE]`, then publish (see "Publishing the legal pages"). |
| 🟡 | Support URL | Drafted in `docs/support.md`. Same placeholders. |
| 🟡 | Terms of use | Drafted in `docs/terms.md`. Also fill in `[STATE]`. Apple's standard EULA covers the basics, but the driving-safety and speed camera disclaimers matter for a navigation app. |
| 🟡 | Revoke Sign in with Apple tokens on deletion | Built: `supabase/functions/delete-account` plus a fresh Apple confirmation in the app. To switch it on: create a Sign in with Apple key (developer.apple.com → Keys), deploy the function, and set its four `APPLE_*` secrets. Until then, deletion falls back to the database function and still removes all data. |
| 🟡 | User-generated content rules (guideline 1.2) | Built: tapping an incident pin lets you flag it (two flags remove it), hide that driver, or remove your own. Accounts in `blocked_reporters` can't file reports. Live in Supabase since 2026-10-21. |
| 🟡 | Version 1.0.0 | Currently `0.2.0`. Bump it when the release candidate is ready. |

### Launch risks (won't block review, but can break the app after launch)
- **OpenStreetMap Overpass API.** *Partly handled:* every request now goes through `OverpassClient`, which identifies the app, backs off when refused, and falls back to two mirror servers. Still to do: speed limits, lanes, and speed cameras call free public servers. Its [usage policy](https://dev.overpass-api.de/overpass-doc/en/preface/commons.html)
  asks for fewer than about 10,000 requests a day *in total*, and it rate-limits heavy users. With
  real users, Waypoint will hit that. Before launch: cache much more aggressively, run our own
  Overpass instance, or use a paid provider.
- **Google Maps Platform billing.** Set a budget alert and per-API daily quotas in Google Cloud
  Console, so a traffic spike (or a leaked key) can't produce a surprise bill. The key is already
  restricted to the bundle ID.
- **CarPlay.** The `carplay-maps` entitlement is only applied to Simulator builds. CarPlay won't
  work on real devices until Apple approves the entitlement request
  (developer.apple.com/contact/carplay). Leave CarPlay out of 1.0 marketing until it's approved.
- **Speed cameras are legal in the US, but not everywhere.** The terms say US-only. Keep
  availability set to the United States in App Store Connect until camera alerts can be switched
  off by country.

### App Store Connect (account side)
| | Item | Notes |
|---|---|---|
| 🟡 | Developer Program, App ID capabilities, app record | App record exists on the **personal** team (Daniel Lantigua, `Q9AGJR7SC5`, app ID 6807999765, SKU waypoint001). Not the Civic Politics Co. team. You still need to accept the updated Developer Program License Agreement and declare EU trader status. |
| ✅ | Availability: **United States only** | Set 2026-10-21: 1 available, 174 not available. |
| ✅ | Price: Free | Set 2026-10-21 (base country United States, $0.00). |
| ✅ | Category | Navigation, with Travel as secondary. |
| 🟡 | App name **Waypoint** | The record is still named "Waypoint iOS". Renaming it to "Waypoint" failed twice with Apple's generic "something went wrong" error, most likely because another developer already uses the name. Alternatives: "Waypoint Maps", "Waypoint: Maps & Transit". |
| ⛔ | App Privacy ("nutrition label") | Answer to match `PrivacyInfo.xcprivacy`. **Collected, linked to you, not used for tracking, purpose App Functionality:** Precise Location, Email Address, User ID, Search History, Other User Content. No data used for tracking. |
| ⛔ | Age rating questionnaire | Answer "None" throughout. Expected result: 4+. |
| ✅ | Export compliance | `ITSAppUsesNonExemptEncryption = false` is in Info.plist (standard HTTPS only). |
| ⛔ | Screenshots | 6.9" iPhone (1320 × 2868) is required; 6.5" is optional. Show search, directions, navigation, transit, and drive mode. |
| ⛔ | Description, keywords, subtitle, promotional text | Keywords: 100 characters max, comma-separated, no spaces after commas. |
| ⛔ | URLs | Privacy Policy and Support from `AppInfo.swift` (`https://xdaniel1.github.io/waypoint/...`). |
| ⛔ | App Review notes | See the template below. |

### App Review notes template
> Waypoint is a maps and navigation app. No login is required to use it; accounts (Sign in with
> Apple or Google) are optional and only sync Favorites/Recents. Account deletion: Profile → Delete
> Account.
>
> **Background location** is used only during active turn-by-turn navigation, to keep rerouting and
> spoken guidance working when another app is in the foreground. It's requested when the first
> trip starts, not at launch, and stops when the trip ends.
>
> **Speed camera alerts** (Drive mode) use public OpenStreetMap data, and the app is distributed in
> the United States only.
>
> To test navigation in Simulator: Features → Location → Freeway Drive, then search for any
> destination and tap Go.

### Publishing the legal pages
The repo is private, and GitHub Pages needs a paid plan for private repos. The free route:
1. Create a **public** repo named `waypoint` (it only holds the website).
2. Copy the contents of `docs/` into it, and enable Settings → Pages → Deploy from branch `main`, folder `/` (root).
3. The pages go live at `https://xdaniel1.github.io/waypoint/privacy`, `/terms`, and `/support`,
   which match `AppInfo.swift`. If you use a different repo name or domain, update `AppInfo.siteBase`.

*These documents are careful, good-faith drafts based on what the code actually does. They aren't
legal advice. If Waypoint grows (paid features, more countries, a company), have a lawyer review them.*
