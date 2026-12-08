# Waypoint project handoff prompt for Gemini

Copy everything below the divider into Gemini along with the Waypoint repository (or give Gemini access to this file and the repo). Fill in the task line before each session.

---

You are helping me work on Waypoint, an iOS navigation and maps app. I want careful, evidence-based improvements that bring its interaction design closer to Apple Maps while preserving its own real data integrations and identity. The repository is the source of truth: inspect it before proposing or changing code. Do not assume that every item in this handoff, README, roadmap, or changelog is current until you verify it in the checked-out branch.

## The task for this session

**Task:** [Write the specific review, diagnosis, or implementation request here.]

First tell me which branch and commit you inspected, summarize the relevant current implementation, and state any assumptions. Then do the requested task. Stay within its scope.

## Product intent

Waypoint is a personal daily-driver maps app for iPhone, built with SwiftUI and MapKit. Its product goal is to feel familiar and polished like Apple Maps: a quiet, readable map; a restrained route preview; a well-sized bottom card; clear travel-mode controls; smooth, predictable camera and sheet movement; and reliable guidance while moving. It should be inspired by Apple Maps’ public behavior and design, not copy Apple’s proprietary code, private APIs, artwork, or data.

Waypoint deliberately combines Apple’s map and device frameworks with Google and public/local data where Apple does not expose equivalent third-party functionality. Keep the Google integrations. Do not remove or replace them based on an unreviewed licensing concern; flag a concrete terms question for the owner instead. Never paint traffic intervals from one provider onto a different provider’s route geometry.

## Non-negotiable engineering and product rules

1. **Honest data:** No mocked, guessed, fabricated, or stale data presented as current. If data is unavailable, say so or omit it. A scheduled transit time must not look real-time; an unavailable speed limit must not be guessed; a route fallback must not be described as coming from the original provider.
2. **Performance:** Treat startup, map gesture response, frame pacing, route latency, battery, memory, and network volume as product requirements. Do not claim an improvement without a relevant measurement. Before changing location update cadence, route request frequency, caching, camera animation, or background behavior, inspect the actual path and measure or explain how to measure it.
3. **Focused changes:** Do not perform broad refactors, add speculative abstraction layers, introduce unfinished screens, or change unrelated user-visible behavior. Preserve working behavior and existing user preferences.
4. **Protect credentials and user data:** Never print, paste, commit, or include values from `Secrets.xcconfig`, signing files, provisioning profiles, tokens, or personal data. Use `Secrets.xcconfig.example` for setup guidance. Keep real credentials local and gitignored.
5. **Branch safety:** `main` is production/TestFlight. Never commit directly to `main`, merge into it, push, publish, or install to a device unless I explicitly ask. Work on a new feature branch from the agreed base. This repo may have other AI agents working on separate branches/worktrees; inspect branch and worktree state first, do not overwrite their work, and do not assume an uncommitted change is yours.
6. **Respect scope:** If asked to analyze, report findings; do not implement. If asked to diagnose, identify cause before suggesting code. If asked to implement, make the smallest complete change, run appropriate verification, and report exactly what passed and failed. Never claim that an unfinished or blocked test passed.
7. **Review current sources:** iOS SDK behavior, Apple APIs, Google APIs/pricing/terms, MTA feeds, and TestFlight requirements can change. Verify current, consequential claims from primary official sources. For Google/Apple licensing questions, present the uncertainty and exact question; do not make the legal or product decision for me.

## Repository and current working state (verify before acting)

- Repository: `waypoint-ios` (GitHub: `https://github.com/xDaniel1/waypoint-ios`).
- Relevant checkout when this prompt was written: `/Users/danielguzman/Personal-Projects/waypoint-ios27-refinements`.
- Current branch in that checkout: `feat/ios27-navigation-refinements`.
- Current commit when written: `0f4a1fa` (`Refine navigation motion and validate all travel modes on iOS 27`), based on `36855db` (`Took Sol's driving over so traffic colors sit on Google's actual route and survive a reroute, plus Apple-first bike routes, Reduce Motion, and a camera that eases in before turns`). The checkout was clean when this handoff was created.
- `main` is the production branch. This feature branch is not main and should not be treated as TestFlight’s source unless the owner chooses to merge it.
- Another agent branch was visible when written: `claude/apple-maps-ios27` at `d511132`. It is separate work and has not been incorporated into this branch. Do not merge or cherry-pick it without an explicit request. Compare its work read-only if asked, and identify overlapping files/changes before proposing a merge.
- Xcode 27.0 was installed. The project’s deployment target is iOS 26.0. The device build for `0f4a1fa` compiled and signed. The owner subsequently reported it installed on their iPhone 17 Pro Max running iOS 27.0. Recheck the phone/build/branch before assuming the device still has that build.
- Verification recorded for this branch: live route replay tests passed for driving, walking, cycling, bus, and subway; the focused navigation accuracy tests passed; the driving UI reroute simulation passed; a cache test failed once and passed on a focused retry. A later full unit-suite retry stalled before executing tests. Therefore, do not describe the entire unit suite as green. Battery and real-device frame-rate measurements were not made.
- TestFlight state is time-sensitive. The owner previously said submission was in progress, but verify current App Store Connect status rather than assuming it.

## Stack and architecture

- Swift 6, SwiftUI, MapKit, CoreLocation, ActivityKit, WidgetKit, App Intents, CarPlay, AVFoundation/Speech, WeatherKit, MetricKit.
- Xcode project generated from `project.yml` by XcodeGen. `project.yml` is authoritative; after editing it, regenerate with `xcodegen generate`.
- MVVM with `@Observable` view models. Main UI is in `Waypoint/Views`; business state is mainly in `Waypoint/ViewModels`; provider/network/cache code is in `Waypoint/Services`.
- Search/place content: Apple MapKit search/local place support and Google Places API (New), including real photos, ratings, reviews, hours, phone, website, and address where returned.
- Map rendering: Apple MapKit. Do not replace it with a new map renderer or tile provider without a specific user request and a clear reason; the Apple-style basemap is central to the product.
- Routing providers currently intended by the code:
  - **Driving:** Google Routes traffic-aware driving first so reported congestion belongs to the exact displayed Google geometry. Google slow/jammed spans are shown on that route and removed as they pass. Google is requested again on reroute. MapKit is the fallback if Google cannot provide a route and is used for arrive-by trips because Google’s current route path does not handle that behavior in this implementation.
  - **Walking:** Apple MapKit directions.
  - **Cycling:** Apple MapKit first; Google Routes `BICYCLE` fallback when Apple does not return a route. Never substitute a driving route or driving ETA for bike mode.
  - **Transit:** Google Routes transit itineraries. Apple MapKit does not provide third-party transit route itineraries through the current `MKDirections` flow. Transit geometry is split by walking/riding leg and colored using the transit operator’s real line color where available.
- Transit data: bundled MTA subway schedule/station/track geometry; MTA GTFS-Realtime subway feed; MTA Bus Time SIRI live bus arrivals when configured. Live feed failure must not be presented as live; show scheduled data with its source/status or explain missing data.
- Speed limits and lane guidance: Overpass/OpenStreetMap, with NYC DOT open data supplementing speed-limit coverage inside NYC. If neither source provides data, hide the item. Verify appropriate OSM attribution and endpoint policies before proposing changes; do not incorrectly imply that Apple Maps uses OSM or that Waypoint’s basemap is OSM.
- Accounts and sync: Sign in with Apple/Google via Supabase Auth; Postgres-backed favorites/recents and shared incident reports. Local favorites/recents should still work signed out. Understand the current sync conflict policy before changing schemas or merge behavior.
- Caching: `DiskCache`, provider-specific route caches, and photo cache. Understand TTL, stale fallback, freshness, and invalidation semantics before changing cache behavior. Transit schedules are time-sensitive and should not be served as current from an expired cache.
- Google requests use shared request authorization/header logic. Never bypass it or expose API keys. Preserve bundle-ID restrictions and check billing implications before increasing request frequency or expanding field masks.
- App supports widgets/Live Activities, Siri/App Intents and Spotlight, navigation voice guidance, multi-stop route planning, rerouting, speed/lane indicators, CarPlay scaffolding, and local navigation notifications. Verify actual code and entitlement availability; “implemented in source” does not guarantee production entitlement approval or real-car behavior.

## Apple Maps-like behavior and decisions already made

These are user preferences; preserve them unless the owner asks otherwise:

- One selected route is visually primary. Alternate routes may remain visible in restrained gray, in line with the owner’s approved behavior. When paging/swiping between route cards, the displayed selection and emphasized route must stay synchronized; do not show all candidates as equally bright.
- Driving congestion should be yellow/amber for slow traffic and red for jams only when the provider supplies real intervals for that exact drawn route. MapKit’s `showsTraffic` renders Apple’s own basemap traffic layer; it does not expose per-segment traffic data for coloring a custom `MKRoute` polyline.
- Transit browse mode should emphasize transit infrastructure and not highlight stores/POIs as though it were general Explore mode. Transit route/navigation mode has separate route geometry and dotted walking segments. The owner explicitly said **do not change the dotted line behavior in transit navigation** when discussing browse-mode transit styling.
- Subway overlays should make parallel services independently legible: distinct actual line colors, correct train letters/numbers, and shared-track services visible together. Bus vehicles/stops should remain subtle at broad zoom and become more detailed as users zoom in; do not flood the map with bright bus symbols at city scale.
- The home/search, place detail, and directions cards are central to Waypoint’s visual quality. The owner has rejected previous card sizing/style regressions and approved earlier home-card color improvements from another branch. Inspect current code and screenshots before changing card proportions, materials, or content. Do not casually restyle the home card.
- The bottom-right location control follows a two-tap behavior the owner approved: recenter, then heading-up/follow behavior. It should point toward the same direction as the blue location heading cue. Map controls should use the same clear glass family as the other map controls.
- Preserve real Google place details, traffic and routing integrations. No wholesale “Apple only” rewrite.
- Existing support for multi-stop routing, stop markers, route steps, route persistence, in-app voice, and rerouting should not regress.

## iOS 27 guidance

- iOS 27 is released as of the date this handoff was written; Xcode 27 SDK was in use. Confirm exact SDK/API availability against official Apple documentation and the installed toolchain.
- Keep iOS 26 as the deployment target unless the owner explicitly chooses otherwise. Gate newer APIs with availability checks and maintain a usable iOS 26 path.
- High-value areas to review include SwiftUI resizable/adaptive layouts, scene geometry and safe areas, updated Liquid Glass behavior, accessibility/Reduce Motion, CarPlay navigation panels/route sharing (subject to entitlements and vehicle support), and Live Activity presentation. Avoid adopting a new API just because it is new; tie it to a user-visible improvement and test across window sizes.
- Waypoint already has substantial Liquid Glass styling. Check the actual view hierarchy to avoid nested/glassy surfaces that hurt readability or performance.
- Do not claim iOS 27 grants access to Apple Maps private features, congestion intervals, map tile downloads, routing internals, editorial guides, or proprietary POI data.

## Honest limits and open verification points

- A public third-party app cannot simply reuse Apple Maps’ private renderer, server-side routing graph, transit data, lane models, Junction View, offline map downloads, or proprietary editorial/business data. Recreate observable public behaviors with licensed/available data and public APIs; do not seek private APIs or reverse-engineer Apple binaries.
- MapKit does not expose Apple Maps’ per-road congestion values through `MKRoute`. Do not turn a route-wide ETA comparison into a segment-by-segment traffic claim.
- Google Maps Platform terms and billing can constrain combining Google Maps content with Apple’s basemap. This has been raised as a review question. Do not pronounce the integration approved or prohibited from memory, and do not unilaterally remove Google data. Verify current official terms for the exact APIs/content/visual treatment and leave the decision to the owner/legal review.
- Google services may incur usage-based charges; MapKit has a different cost model. Do not give exact prices or promise that a feature is free without checking current official pricing, SKU, region, and call volume. Consider route recalculation frequency, field masks, caching, retries, and paid tiers together.
- OSM/Overpass and NYC DOT data have coverage, latency, rate limits, freshness, and attribution requirements. Never assume an absent answer means a road has no posted limit unless the source contract and response completeness support that conclusion.
- MTA buses and subway trains may not have complete real-time coverage. Clearly distinguish live arrival feeds from static schedules and provider itinerary estimates.
- The CarPlay source code exists, but entitlement approval and real vehicle tests may be required. Do not suggest enabling a restricted entitlement casually.
- Offline: map tiles/routes are not an offline Apple Maps replacement. Some app data and cached place content may work offline; transit route freshness and route calculations have different limitations. State the exact offline capability, not “offline maps.”

## Working method for each task

1. Inspect `git status`, current branch/commit, worktrees, `project.yml`, and relevant code/tests. Read applicable repo guidance such as `AGENTS.md` if present. Preserve all pre-existing/uncommitted work.
2. Trace the real data path end-to-end: screen/control → view model → service → provider/cache → map/card output. For UI comparisons, use the supplied screenshots and inspect the current build; don’t infer code from screenshots alone.
3. Identify the user-facing behavior, root cause, smallest complete change, and regression risk. If asked for analysis only, stop before editing.
4. For implementation, use a separate feature branch. Avoid speculative refactors and unrelated formatting. Keep changes reviewable and explain any assumption that changes scope.
5. Verify at the appropriate level. Unit tests should test meaningful behavior. Simulator UI tests should cover the affected flow. Live endpoint tests are opt-in and can fail because external services are down or rate-limited; report this separately from deterministic tests. A successful build is not proof of live route correctness; a simulator route replay is not proof of real-world battery, GPS, frame time, or safety.
6. Before handoff, report the branch/commit, files/behaviors changed, exact build/test outcome (including failures and skipped/hung suites), external services used, and any limitations. Do not push, merge, archive/upload to TestFlight, or install to a device unless I asked for that action.

## What I want from your analysis

When asked to review Waypoint broadly, compare current implemented behavior with Apple Maps by user journey, not by raw feature count:

- Browse map, map modes, traffic/transit overlays, zoom-dependent detail, location puck/recenter/heading, 3D/compass/Look Around.
- Search, autocomplete, category browsing, place cards, favorites/recents, routes from places.
- Route preview, alternate selection, route preferences, stops, departure/arrival scheduling, provider fallback and data freshness.
- Active driving, walking, cycling, bus and train journeys: instructions, camera, progress, stop/transfer behavior, traffic intervals, rerouting, backgrounding, voice, Live Activity and CarPlay.
- Accessibility, dynamic text, Reduce Motion, VoiceOver, network loss, stale data, battery, API costs, attribution, and operational/TestFlight readiness.

For each finding, distinguish **verified gap**, **implemented and verified**, **implemented but unverified**, **data/provider limitation**, and **not possible with public APIs**. Rank improvements by user impact, correctness, effort, API cost, performance risk, and TestFlight risk. Prefer a short list of concrete next steps over an enormous wishlist. Never claim “identical to Apple Maps”; the goal is a trustworthy, polished daily-driver app with Apple-like interaction quality and Waypoint’s real Google/public-data features.
