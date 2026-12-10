# Android changelog

Kova Maps for Android. Versions follow the shared Kova version used by iOS, web and Tower. Every
release build gets the next build number (the Android versionCode, which never resets) and a tag
`android-v<version>-b<build>`.
Loosely follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Security

- Tapping a second Ask Kova card while the first is still running no longer makes it disappear: it stays on screen for another tap. Starting a new chat as Kova finishes answering no longer leaves the old chat's cards behind.
- Asking for directions and navigation to the same place, or naming it in different ways, now shows one card (navigation, when both were asked for) instead of two.
- When Kova offers to save a place you didn't ask it to save, it now decides whether to show the **Save** card before it answers. It says a card is waiting only when one is shown. When it can't tell which place was meant, it asks which place to save. When your message said not to do something, Kova says you can ignore the card or tap **Cancel**.

- Ask Kova now shows the card it says is waiting. A directions or navigation request always gets its **Start** card, including messages like "Take me to the airport, avoid tolls" and turns that read your favorites. Asking for several places shows one card per destination, up to three. When Kova can't tell which place is meant, it shows no card and asks you to name the destination again instead of pointing at a card that isn't there.
- The prompt for places from an earlier version of Kova now says where they go. Signed in, they're added to the account you're signed in to (named by its email) and synced to your other devices. Signed out, they stay in this phone's places only.
- Ask Kova no longer guesses from the wording of a message what it may do with your location. Directions and navigation always show a card in the chat first, "Get directions from your current location to X?", with **Start** and **Cancel**. Your exact position goes to the route only when you tap **Start**. A message that just mentions a bus or a drive grants nothing.
- Ask Kova sends no location at all unless you turn on the new **Use my location** chip under the message box. It is off by default, is highlighted with a pin while on, and stays on for the session; signing in or out turns it off. While it is on, a nearby search gets only the area rounded to about 11 km. Kova tells you to turn the chip on when you ask for something nearby with it off.
- On the update, set aside every guest batch an earlier build left as unowned, with no exception for phones that show no sign of a sign-in, because signing out erases those signs. An earlier build's shared list now goes only to an account that provably owns it. Otherwise it waits in the earlier places, where whoever holds the phone can recover it.
- Keep a copy restored by **Try again** marked for recovery until the merged lists are pushed and the base is saved. A retry after the server's copy moved on (40001) merges it as a recovery again, so a place another device deleted between the pull and the push stays deleted.
- Never send Ask Kova searches the exact location. A search gets the area rounded to about 11 km only when Gemini marks it as nearby and the message itself asks for something close by ("near me", "nearby", "nearest", "closest", "around me", "close to me") without refusing location ("don't use my location", "not near me"). Otherwise, a bare "Coffee" included, it gets no location. Looking up a destination by name for directions also sends only the area.
- Re-tag, once on update, places an earlier build set aside under the guest's keys as unowned, so **Try again** while signed out no longer puts an earlier shared list into the guest's favorites. Unless an account's last sync matches them exactly, they join the places set aside at the update. On a phone where nobody ever signed in or synced, they stay the guest's.
- Update an open place card's heart when its favorite is removed elsewhere, such as on another device.
- Send an Ask Kova search the exact location only when the person's own words refer to themselves ("near me", "around me", "my location", "where I am", "close to me"). A bare "nearest", "closest" or "nearby" sends an area rounded to about 11 km, and a message that names another place ("the nearest pharmacy to Union Station") sends no location.
- Set aside an earlier build's shared list that can't be opened at the update with its owner unknown, not as the guest's. If it opens later, **Try again** gives it to the account whose last sync matches it exactly, and otherwise keeps it set aside for whoever holds the phone to recover or discard. It never goes into the guest's favorites by default.
- Keep a restored copy marked for recovery until the first server pull after **Try again**. That pull matches places by title and address as well as ID, so a place deleted on another device doesn't come back under the new ID this phone saved it with.
- Offer **Try again** and **Discard** for set-aside places from the update to whoever holds the phone, signed in or not. Set aside only the earlier list that can't be opened, so the readable one stays available to recover. In a batch that an earlier build set aside whole, restore each list that opens.
- Send Ask Kova searches the exact location only when the message asks for nearby places and the search is about the person's surroundings. If only Gemini marks a search as nearby, send an area rounded to about 11 km. A search about another city sends no location.
- Keep a place deleted on another device from coming back through **Try again** when the recovered copy re-saved it under a new ID. Recovery now matches places by title and address, ignoring case and spacing.
- Keep the place card's heart on the stored state when a favorite toggle is rejected during sign-out.
- Offer and discard unreadable saved places only for the current account or the signed-out guest.
- Keep current coordinates out of Gemini requests. Nearby search and directions use precise location through their own tools.
- Keep current favorites and recents when recovery finds the same title and address under a recreated ID.
- Show a sign-out message when a favorite toggle is rejected while the account's lists are frozen.

- Keep unreadable account, guest, and set-aside lists separate. Preserve the unreadable ciphertext until it is discarded or the account is removed. Restore a damaged signed-in account from the server without uploading its local copy.
- Report saved-trip errors, and remove the saved trip if a stop update fails so navigation cannot resume with stale stops.
- Bind guest imports and recovery of set-aside places to the account and session shown when the person taps.
- Redact earlier favorites and recents turns from later Gemini requests. A turn whose own words ask for the same list again can see them. The visible Ask Kova transcript is unchanged.
- Retry a sync check violation as clock skew only when it supplies a valid server timestamp.
- Set saved places aside only when their ciphertext is corrupt (a failed GCM tag or a malformed envelope). A Keystore error now fails the read and is retried later.
- Add **Try again** for unreadable places. A batch that opens again is restored, and an account already restored from the server gets back only its unsynced edits.
- Remove a saved trip that can't be read, and remove a plaintext trip even when its migration fails.
- Scan every release archive Gradle writes (`packageRelease`, `packageReleaseBundle`, `packageReleaseUniversalApk`, signed bundles), and scan the APK before `installRelease`.
- Show no confirmation button after a negated Ask Kova message, and treat apostrophe look-alikes (such as ʼ, ‘ and `) as apostrophes when checking for negation.
- Ask for confirmation before deleting set-aside places, and bind the deletion to the account and sign-in shown when the person taps.
- Treat an Ask Kova turn as private when its request carried an earlier private list. Its calls and answer are redacted from later requests unless the same lists are granted again.
- Ask before signing out when data set aside as unreadable belongs to the account, and say that it will be deleted. It may hold the only copy of unsynced edits.
- Let the current lists win every conflict when **Try again** restores an account after the server restore. An item changed since the recovered copy's base keeps its current value.
- Recognise every common negative contraction (any word ending in n't, with or without the apostrophe) when checking Ask Kova messages for negation.
- Report a stop update as failed when no saved trip record is left to update, and warn about each trip only once.
- Make the account's lists read-only from the sign-out check until they leave the phone, so no edit lands between being counted and being deleted. A confirmation given before a later edit is asked again.
- Keep the current recent when a restored recent names the same place, whatever its timestamp. Duplicates are removed before sorting by time.
- Treat an Ask Kova turn that looked up a saved favorite by name (home, work, or another) as private for favorites, including its route, distance, and arrival time.
- Match negative contractions typed without an apostrophe by auxiliary stem (darent, oughtnt, maynt, cant, wont, and others), without catching words such as restaurant or want.
- Ask Kova requires an explicit request for favorites or recents. Negation holds across punctuation, and place names such as History Museum do not grant access to private lists.
- Seal favorites, recents, sync bases, and saved trips with Android Keystore-backed AES-GCM. Replace existing plaintext when first read.
- Align the standalone database schema with the shared version and clock contract, and withhold reporter IDs through column grants. The version migration is required before this build ships.
- The Android standalone schema is replaced by the canonical `supabase/schema.sql` shared with iOS (merge into the Mapbox mainline, PR #32): reporter IDs are masked by a security-barrier view rather than column grants, and on a Tower database it is applied only after Tower 0027. `docs/security-hardening.md` B2/B3 updated to match.
- Check that Python can start before a release build and remove unverified archives if the scanner cannot launch.

- Ask Kova respects negated requests, matches favorite names against the full requested destination, and offers a one-time in-app button naming the action and destination. A typed reply cannot accept the offer.
- Android Auto ignores favorites and recents tapped from a previous sign-in. Active trips end when the account epoch changes, including while the next account’s lists are loading.
- Apply merged lists and their base in one DataStore transaction. Sync writes use the shared snapshot version, re-merge on a conflict, and retry clock errors using the server timestamp.
- Release scans discard unverified APKs and bundles when scanning fails.

- No Google REST or Gemini key ships in the app any more. Places, Routes and Ask Kova go through Kova's Supabase `google` function, which holds the key and keeps per-person, per-install and per-network daily budgets; when one is spent the app says so (and suggests signing in when that would lift it). The only Google key left is the Maps SDK key for the map itself, restricted to this app.
- Sign-in uses PKCE and returns to a verified App Link (`https://app.kovamaps.com/auth/android`) once Android has verified it, the custom scheme until then; only those two exact addresses are accepted. The session, the PKCE verifier, Tower state and the install id are stored encrypted with a key kept in the Android Keystore, and are left out of backups along with favorites, recents and trips.
- Favorites and recents belong to the account they were saved under. Signing in no longer mixes in what was saved while signed out; the Account sheet offers to add those places to the account. Signing out or deleting the account removes that account's places from the phone, and so does another account signing in. A session that ends without the person signing out (a revoked or expired token) only hides the account's places until it signs in again, so edits not yet synced are not lost.
- Nothing of an account is shown (map, widget, Android Auto) until the app has confirmed whose session it holds; an offline launch shows the lists of the session it still keeps. The owner and the lists change together, writes stay in order, and the lists and their sync base are saved together, so an interrupted sync cannot read a pulled place as a deletion.
- Signing out with unsynced changes asks for confirmation for that session. On an offline launch, the saved account can still sign out. The app finishes interrupted removals before restoring a session, and token refreshes belong to the sign-in that started them.
- Deleting an account deletes the account the person confirmed and no other: if a different session took over while the dialog was open, nothing is deleted.
- Ask Kova's conversation belongs to one session: signing in, out or as someone else starts a new one, and a reply still on its way for the old one is dropped. Long conversations are sent as their newest whole turns within the proxy's limits (30 entries, 80 KB), and a failed turn is taken back whole.
- A sign-in link nobody asked for is ignored, and a failed one shows fixed wording, never text from the link. A Keystore error that may pass no longer deletes the stored session; only a value that can never open is removed. The record of the reports you filed is named by a hash of the account id and leaves with the account.
- Signed out, once this network's daily share of live-traffic routes is used, a drive is routed without live traffic instead of failing, and a failed reroute says so. Routes are limited to 10 stops and searches to 200 characters, as the proxy requires. The name of the app that asked for a drive is shown only when Android vouches for it.
- Traffic reports are read without anyone's account id; the app knows its own reports from the ids it filed.
- A sign-out or account deletion now notes the removal on disk before the session leaves; if the app dies part-way, the next launch finishes it (the kept session is signed out and the account's places removed) before anything is shown. Signing in again later is never undone by it.
- A token refresh is fetched without being saved and saved only if the session it was made for is still the one held, so a late refresh can never put an earlier account back after someone else signs in. Account deletion sends the confirmed session's own token, read once under the same lock.
- On upgrade, a shared list moves into an account only when it matches that account's last synced list. Ambiguous places stay off the map and out of sync until the person explicitly recovers them from Settings.
- An edit made while a sync merges is no longer overwritten: the merge is applied only if the lists have not changed since it was worked out, and is worked out again otherwise. A merged list and its sync base are always written to disk together, even when it matches the screen, and adding the guest's places to an account is one write.
- The home-screen widget follows the lists from the app itself (not only from the map), and reads them live, so a signed-out account's favorites leave it at once.
- Ask Kova: a session change cancels the turn in the air, every tool step checks the conversation is still current before it touches the map or the conversation, and the map ignores an action from an ended conversation.
- Routes that avoid tolls, highways or ferries are no longer retried without live traffic when a signed-out network's allowance is spent (the retry would be billed the same); the app says why and how to get a route.
- The app that asked for a drive is named per request: on Android 15 and later from the caller of that very intent, and not at all for a later intent when Android does not say who sent it.
- Places results and photos are held by the open screen. Only the hashed place-ID index is kept on disk. Clearing search cancels the pending autocomplete lookup and ends its session.
- A traffic report or removal that completes after a sign-out no longer writes the signed-out account's record back.
- External navigation and direction previews ask before looking up a destination or using the phone's location. A favorite tapped in Kova's widget still opens a route preview directly when it belongs to the current account.
- Ask Kova's tools are allowed by what the person asked, checked in the app, not by the model: favorites and recents are read only when the message is about them, saving only when it asks to save, directions and navigation only when it asks how to get somewhere or to go. Text in a review or summary can no longer get the person's places sent to Gemini or start anything. A question makes at most 4 billed lookups. Place names and addresses reach the model fenced as third-party text too, and the Start / Add prompt shows the address and the route's distance and time, not only a name.
- A place the assistant opens is not added to recent searches.
- A drive, a route on its way, a saved trip and a pending prompt belong to the account they began under: signing out or another account signing in ends the drive, drops the saved trip, cancels the route still on its way and closes the prompts. A saved trip is resumed only by the account that saved it (one saved by an earlier build is not resumed). A drive another app asked for starts only for the account whose lists were on screen when Start was tapped.
- Only one prompt at a time: another app's request waits while Ask Kova's is answered. Messages from Kova's map service in a reroute toast pass through the same error wording as the rest.
- Links that opened the app are taken only from a View intent, and not replayed when the app is reopened from Recents.
- Account removal hooks: one failing no longer stops the others, and a cancellation is passed on instead of being taken for a failure.
- Release builds are scanned before they are tagged: `scripts/check_release_secrets.py` (run by `scripts/release.sh`, and in CI on an unsigned release build) fails if the AAB or APK carries a Google API key outside the manifest's Maps SDK key, a Gemini key, a Supabase secret or `service_role` key, or a Mapbox secret token, in DEX, resources or assets; matches are reported masked. It finds the two keys in the old b2/b3 builds. The steps to retire those keys (deploy the proxy, new keys held only by it, delete the old ones, check they are refused, raise the minimum version) are in `docs/security-hardening.md` as release blocker B1.
- Synced places: a push the server refuses because another device's copy is newer (`40001`, from the newest-wins trigger) is pulled, merged and pushed again, up to 3 times. A push is stamped just after the server's copy when the phone's clock is behind it. One refused for a clock more than 5 minutes fast (`23514`) is retried once stamped just after the server's copy; refused again, the Account sheet says to set the phone's date and time to automatic. Nothing is lost on the phone either way.
- Error messages never show what a library put in its own: Supabase's errors carry the request's headers, including the sign-in token, so sync, sign-in, sign-out, account deletion, the map and Ask Kova now show fixed wording ("Your session has expired. Sign in again.", "You're offline", ...), and the few warnings still logged have tokens, keys and codes removed.
- Ask Kova only proposes: "take me there" and "save this place" show a prompt on the map (Start / Add, or Cancel), and nothing starts or is saved until it is tapped, and only while that conversation is still current. Reviews and summaries reach the model fenced and labelled as third-party text, and it is told never to act on instructions in tool results.
- A name shared from another app (shared text, or a `geo:` link with only a query) is shown first and searched only after "Search" is tapped, so other apps cannot spend Kova's place-search budget. `geo:` queries with `+` for spaces read correctly.
- A link that opened the app is handled once: rotating the screen or restoring the app no longer replays it. Unknown `kova://` panels are ignored.
- Signing out or deleting the account also removes the on-disk place index and the saved trip in progress. A sign-in left unfinished in the browser expires after 10 minutes: a code that turns up later is not redeemed.
- The build's key check lives in `buildSrc` with its own tests (`./gradlew -p buildSrc test`); a bare Supabase host is made `https://`, any other scheme stops the build.
- Plain http is refused for every address, including ones that arrive in data, and only the system's certificate authorities are trusted (a user-added CA is trusted in debug builds only), set by a network security config. Certificates are not pinned: Supabase, Google and Kova's CDN rotate them without notice.
- The build stops if a server credential is put where the app's keys go: a Supabase secret or `service_role` key, a Mapbox secret (`sk.`) token, or a Supabase address that is not https.
- Synced places are written only over the copy they were merged with: an update names the `version` it pulled and a first copy is only inserted, so a write from another device in between is a conflict (pulled, merged, pushed again), never overwritten.
- A place deleted on another device stays deleted when this phone's push is refused and retried: the sync base moves to each pulled copy before the local edits are merged into it, and that survives the app being closed between attempts.
- Ask Kova: "take me home" looks up the one favorite named Home without reading out the whole list (the list needs "my favorites" or similar).
- Android Auto: a route preview and a trip on the car screen end when another account signs in, the account signs out, or the same person signs in afresh; the car's home list shows no favorites or recents while the lists change hands. The phone's trip and a saved trip being resumed end on a fresh sign-in of the same account too; an offline launch coming back online is the same sign-in and keeps the drive.
- The release secret scan is part of the Gradle release tasks (an APK or AAB that fails it is deleted and the build fails), allows the Maps SDK key only in its one manifest field, uses the same key Gradle does, and names no archive or entry in its output.
- Release builds drop verbose, debug and info logging. Tower links must be `https` on kovamaps.com, or Kova's own Play Store listing. Deleting an account uses the `delete_my_account` database function (the old Edge Function did not exist).

### Added
- Share install count now also covers searches, directions and Ask Kova: turned off, or before the saved setting has been read, Places, Routes and Ask Kova calls carry no `x-kova-install` header and no install ID is created for them (Kova's proxy then budgets them by network alone). A settings file that can't be read no longer leaves check-ins waiting for the rest of the process; the switch counts as off then. The switch's description now names the UTC offset (not the time zone or location), the foreground check-ins and the search, directions and Ask Kova calls. A failed check-in, including a permanent 4xx, is deliberately tried again at every return to the foreground (still at most one success per UTC hour).
- Settings → Privacy & Data → **Share install count**, on by default as on the iPhone. Turned off, the app sends Tower no check-in at all, at launch or on returning to it; Tower's switches and messages still load. Kept across restarts.
- Kova Tower's usage heatmap: the app now checks in at launch and each time it comes back to the foreground, at most once per UTC clock hour per install (the last hour Tower confirmed is kept on the device; a failed check-in is tried again on the next return). It calls `report_client_hour` with the same body as before plus `utc_offset_minutes` (minutes east of UTC; New York in winter is -300). A Tower without that function (404, `PGRST202`) gets `report_client` with the old body for the rest of the process, with its existing fallback to the five documented fields. Two triggers at once send one request.
- Indoor maps: floor plans now come from Kova's own CDN (`tiles.kovamaps.com/indoor/v1/`, every built cell, about 1,250), the same place iOS reads, so venues not carried in the app open without waiting on OpenStreetMap's public servers. The older copy on kovamaps.com is asked next, then Overpass. Plans saved by an earlier build are refreshed the next time the map is over them, and are still drawn until then, including with no signal.
- Cameras on a driving trip: speed, red-light and average-speed cameras from OpenStreetMap near the drive, with a warning under the turn banner ("Fixed Radar ahead · 500 ft"), spoken once per camera, and red once the car is inside the camera's zone. A new "Camera alerts" setting turns them off.
- Toll points: cashless gantries and toll plazas from OpenStreetMap (`highway=toll_gantry`, `barrier=toll_booth` as a node or a way, and the device of an `enforcement=toll` relation). A gantry mapped lane by lane is one toll (points of the same kind within 150 m are merged), so "Toll Camera ahead" is said once. Inside the zone the bar shows the toll's name or "Billed by tag or plate"; a toll never shows a speed limit or asks you to hold your speed.
- NYC DOT traffic cameras near a drive in New York: tap one for its live picture, refreshed every 4 seconds. They are never warned about.
- Camera warnings on Android Auto: the same warning as a banner over the car's map and in the car's voice. The phone and the car share one warning, so with both running it is spoken once, by the car.
- Traffic lights and stop signs along the route on the driving map, the stop sign as a red octagon with STOP on it.
- Kova Tower switch `toll_traffic_cameras` (on unless Tower says false): off, toll points and NYC traffic cameras are neither asked for nor shown.
- Toll gantries mapped as a way across the lanes (`highway=toll_gantry` on a way) are found too, not only gantries mapped as a node.
- Official camera lists: speed, red-light and average-speed cameras from city and state open data (Washington DC, Arlington VA, Baltimore, Lakeland and Osceola County FL, Chicago so far) join OpenStreetMap's on a drive, read from Kova's own table (`cameras_in_box`): the agency's exact spot, and the direction it enforces where the agency gives one. Where OpenStreetMap has the same kind of camera within 40 m, only the agency's is shown and warned about. With every Overpass server down the agencies' cameras still show, and OpenStreetMap is asked again 90 seconds later.
- Two new camera kinds from those lists, each with its own tile and warning: bus-lane cameras ("Bus Lane Camera ahead", then "Keep out of the bus lane") and stop-sign cameras ("Stop Sign Camera ahead", then "Come to a full stop"). Neither shows a speed limit.
- Lane tiles: lanes painted on the road in New York, New Jersey, Florida, Rhode Island and Massachusetts are read from Kova's own files (`tiles.kovamaps.com/lanes/v1`) before any shared OpenStreetMap server is asked, so a junction there gets its arrows from one small download.
- A daily limit on place photos per phone (800 unless Tower's `google.daily_photo_budget` says otherwise), an off switch for them (`google.enabled`), and an hour's pause after Google reports its quota used up. Photos already on the phone are never counted or refused.
- Indoor maps: the list of venues that ships with the app is iOS build 83's, 151 airports, malls and stations instead of 19 (Atlanta, Los Angeles, O'Hare, Denver, Seattle, Boston, San Francisco, Philadelphia, Mall of America, King of Prussia and more), with wider circles for LaGuardia, Newark and Orlando. Floor plans for the new ones are downloaded, not bundled.

### Changed
- Camera warnings are spoken with their distance ("Toll Camera ahead, 500 feet"), and every toll, plaza or gantry, is called a "Toll Camera" in the warning: "Toll Camera ahead · 500 ft", then "Passing toll camera".
- Android Auto shows a second banner when the car enters a camera's zone: for a toll, its name or "Billed by tag or plate" (never "Now").
- A camera warning that the next spoken prompt cut out of the voice's queue before it was heard is said again at the next fix instead of being lost.
- Camera lookups on a fast road: a lookup already out is left to finish before the next area is asked for, and an Overpass server that failed or timed out is asked last for five minutes. One toll held by two overlapping areas is shown and announced once.
- Traffic lights and stop signs in a dense city: a reply that fills the 6,000-element limit is asked for again in quarters instead of being kept for a month as the whole area.
- Camera markers are small road signs (a rounded tile with a camera, a corner badge for the kind, the enforced limit underneath), drawn to read on the dark map.
- OpenStreetMap lookups (cameras, speed limits, lanes, indoor plans) now try four Overpass servers in turn (overpass-api.de, overpass.kumi.systems, overpass.private.coffee, maps.mail.ru) and identify the app as `KovaMaps-Android/<version>`. A server that answers 200 with something other than its JSON counts as a miss and the next one is asked. Cameras are kept in a new cache (`speed-cameras-v2`).
- Place cards load all of a place's photos (up to ten) as the card opens, instead of each one as it is swiped to.
- Lane lookups from OpenStreetMap try three Overpass servers instead of four and give up after 8 seconds in all (4 at most for one server), as on iOS: a junction a few hundred metres off is no use answered after it.
- Cameras are kept in a new cache (`speed-cameras-v3`), so the agencies' cameras show at once instead of after a stored area turns a week old.

## [1.0.0] (build 3) — November 22, 2026

### Added
- Speed limits on a driving trip: a road sign with the posted limit and your own speed beside it (red when over), on the phone and on the Android Auto map. Limits come from Kova's database, NYC DOT, OpenStreetMap and Mapbox, never guessed; the road ahead is fetched at the start of the trip and kept on the phone, so the sign survives a tunnel.
- Lane guidance: the lanes at the next turn, with the ones to be in highlighted, under the turn banner and on Android Auto.
- Transit map: a fourth map style (the layers button steps to it) that draws New York's subway lines, stations, route roundels and bus stops from the MTA's data, and the stops and lines Kova holds for other cities.
- Indoor maps: floor plans for stations and for airports without a Google plan, one floor button for our plans and Google's, a "Browse" button with a directory of the places inside, and a zoom-in when you arrive at a listed venue.
- Kova Tower controls: maintenance and update-required screens, an update nudge, announcements, messages, remote switches for sync, traffic reports, speed limits, transit, indoor maps, voice guidance, traffic colouring and Android Auto, and a version report back to Tower.

### Fixed
- Turn instructions counted down to the first point after each turn instead of the turn itself, so a turn could be announced and cleared a few metres late.
- A reroute or added stop that answered after the trip had ended could bring the trip back, and a failed reroute was retried at once instead of after its wait.
- Sync failed for every signed-in account with "Field 'user_id' is required": the read asked for three columns and decoded four. Favorites and recents now sync with iOS and web.
- Transit map: stations and bus stops just across the edge of a map square from the middle of the screen were missing (in Washington, everything east of 77°W while the camera sat west of it). Every square the drawn area reaches is now loaded and shown together, each stop and line once.
- Transit map: a square with more stops or lines than one request returns was cut off at the first 1,000 stops (200 lines), in no fixed order, and kept that way for a week. Requests are now ordered and read page by page, up to five pages; a square still cut off after that is asked for again within the hour.
- Indoor maps: a floor plan downloaded more than 14 days ago was not shown at all with no signal or when the download failed. The old copy is now drawn and replaced when a new one arrives.

### Changed
- `scripts/release.sh` refuses to build with uncommitted changes and gives the build number back if the build fails.

## [1.0.0] (build 2) — November 9, 2026

### Added
- Settings → About shows the version and build number.

### Changed
- The build number is now the Android versionCode itself: it goes up by one with every release build and never resets. Build 1 was built with versionCode 1000001 under an earlier scheme and was never published.
- Location updates stop when the app is in the background unless a trip is running.
- Photo thumbnails download at the size they are shown (200 px in lists, 480 px in Discover, 660 px on place cards) and are cached instead of re-downloaded.
- Panning the map no longer redraws the whole screen; the dark map style is built once; markers keep stable identities.
- The search sheet redraws for location only after moving about 100 m.
- Services are created on first use, and a baseline profile precompiles the app's code at install.
- Sync on returning to the app runs at most once a minute.

### Fixed
- A slow autocomplete reply could replace newer suggestions.
- Opening hours: places with split hours showed the lunch closing time all evening, places closing after midnight showed "Open till 11:59 PM", and closed places could show the wrong next opening. A next opening on another day now names the day ("Opens 5:30 PM Tue").
- Android Auto release builds use the app's own list of allowed car hosts instead of a private sample resource from the car library.

## [1.0.0] (build 1) — November 9, 2026

First Android release.

### Added
- Google Maps with light and dark styling, satellite, terrain, traffic, 3D buildings and indoor floors.
- Search with autocomplete, category shortcuts, voice search, Discover shelves and weather.
- Place cards with photos, ratings, hours, reviews, call, website, share and save.
- Directions for drive, walk, transit and bike, with alternates, traffic-coloured lines, transit legs in line colours, multi-stop trips, and leave-at / arrive-by times.
- Turn-by-turn navigation: course-up camera, spoken prompts that duck music, rerouting, search along the route, mid-trip stops, a notification with the next turn, and trips that survive the app being killed.
- Favorites and recents synced with iOS and web through the shared account, using the same three-way merge.
- Traffic reports shared with iOS drivers.
- Ask Kova, a Gemini assistant that searches, routes, navigates and saves places using the app's own data.
- Settings for units, preferred mode, voice, avoid tolls / highways / ferries, and traffic.
- Home-screen favorites widget, Android Auto, `geo:` / `google.navigation:` links, and launcher shortcuts.
- Dropped pins with street addresses, and offline access to places you've opened before.
