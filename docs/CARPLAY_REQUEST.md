# CarPlay entitlement request (Kova Maps)

CarPlay navigation apps need the `com.apple.developer.carplay-maps` entitlement, which Apple grants
per app after a request. Until it is granted, the entitlement is only in the simulator build
(`WaypointCarPlay.entitlements`); a device build carrying it would fail to sign.

Submit at: https://developer.apple.com/contact/carplay/ (sign in as the account holder).

Suggested answers:

- **App name:** Kova Maps
- **Bundle ID:** com.danielguzman.waypoint.mapbox
- **Team:** Daniel Lantigua (Q9AGJR7SC5)
- **CarPlay app category:** Navigation (turn-by-turn)
- **Description:** Kova Maps is a turn-by-turn navigation app for iPhone. On CarPlay it shows the
  map, the user's saved destinations and recent searches, and live guidance for a trip started on
  the phone: a maneuver banner, distance to the next turn, arrival time, and spoken directions.
  Driving routes and ETAs come from Apple's MapKit; the map is rendered with the Mapbox Maps SDK;
  live traffic colouring, speed limits, lane guidance and speed-camera alerts are shown on the
  phone and on the car display. The CarPlay scene uses CPMapTemplate with trip previews and
  navigation sessions, and never shows content unrelated to driving.
- **Does the app use CarPlay only while navigating?** No, it also shows the map and saved
  destinations so a trip can be started from the car.
- **App Store status:** In TestFlight; App Store listing prepared (app id 6827830148).
- **Demo:** TestFlight public link available on request.

After approval: in the developer portal enable "CarPlay Navigation" on the App ID, regenerate the
App Store provisioning profile, move the `com.apple.developer.carplay-maps` key from
`WaypointCarPlay.entitlements` into `Waypoint.entitlements`, and delete the
`CODE_SIGN_ENTITLEMENTS[sdk=iphonesimulator*]` override in `project.yml`.

## Status

**Granted 2026-11-11.** CarPlay Navigation is enabled on the App ID, the "Kova Maps App Store"
profile was regenerated with `com.apple.developer.carplay-maps` (UUID
`fbe2ebfe-4d0c-4825-875a-5ad599ddc19b`), the entitlement is in `Waypoint/Waypoint.entitlements`,
and build 7 is the first to carry it. The checklist below is kept for the record.

## Test script for a real car or CarPlay head unit

Nothing here has been seen on a CarPlay screen yet, so the first run is the real test. Plug the
phone in (or connect wireless CarPlay) with Kova Maps build 7 installed.

1. **It appears.** Kova Maps is on the CarPlay home screen. Open it: a map centred on the car,
   with Favorites, Recents and Search along the top.
2. **Start on the phone.** On the phone, get driving directions somewhere a few minutes away
   and tap Go. The car screen should switch to guidance within a second or two: next turn at
   the top, time and distance left, the route drawn.
3. **End from the car.** Tap End on the car screen. Guidance stops in the car and the phone
   returns to the plain map.
4. **Start from the car.** On the car screen tap Favorites or Recents, pick a place, tap Go.
   The phone should show the same trip.
5. **End from the phone.** On the phone, pull up the trip card and tap End Route. The car
   screen returns to the plain map.
6. **Reroute.** Start a trip and deliberately miss a turn. Both screens should draw the new
   route and the turn at the top should change.
7. **Direction.** While driving, the car map should point the way the road goes, and stay
   steady at a red light.
8. **Night.** Turn the headlights on, or wait for dark, so the car's screen goes dark. The map
   should switch to the dark style.
9. **Phone locked.** Lock the phone mid-trip. Guidance and spoken turns should carry on.
10. **Phone never opened.** Force-close Kova Maps on the phone, then open it from the car
    screen only and start a trip from Favorites. Turns should still be spoken.
11. **Music.** Play music and listen for it dipping for each spoken turn and coming back.

If anything fails, note which step, what the car screen showed, and the car or head unit model.

Tower's `carplay` switch is on. Switched off, the car screen shows "Kova is unavailable in the
car right now" the next time it connects.

Request submitted 2026-11-09 through developer.apple.com/contact/carplay by the account holder
(Daniel Lantigua, team Q9AGJR7SC5, category Navigation). Apple replies by email to the account
holder's address. Nothing in the app changes until that email arrives.

## The day Apple approves: checklist

Do these in order. Until step 3, device builds must not carry the entitlement, or they fail to
sign.

Steps 3 and 4 are already done on the branch `ios/carplay-entitlement` (one commit on top of
`ios/kova-ios-1.0`, simulator build checked). On approval day, do steps 1 and 2 in the browser,
then `git merge ios/carplay-entitlement` (or cherry-pick its one commit onto the current
release branch) and carry on from step 5. Do not merge it before then.

1. **Enable the capability on the App ID.** developer.apple.com, Certificates, Identifiers and
   Profiles, Identifiers, `com.danielguzman.waypoint.mapbox`. Tick **CarPlay Navigation** (it
   only appears after approval; look under "Additional Capabilities" too). Save. The widget
   App ID does not need it.
2. **Regenerate the App Store profile.** Profiles, "Kova Maps App Store": Edit, Save (this
   re-issues it with the new entitlement), Download. Install it by double-clicking or copying
   into `~/Library/MobileDevice/Provisioning Profiles/`. Check it carries the key:
   `security cms -D -i <profile> | grep -A1 carplay-maps` must print `<true/>`.
   The widget profile "Kova Maps Widgets App Store" is unchanged. If a development profile is
   used for device runs, Xcode's automatic signing re-issues it on the next build.
3. **Move the entitlement key.** Add to `Waypoint/Waypoint.entitlements`:
   ```xml
   <key>com.apple.developer.carplay-maps</key>
   <true/>
   ```
4. **Remove the simulator-only override** in `project.yml`: delete the line
   `CODE_SIGN_ENTITLEMENTS[sdk=iphonesimulator*]: Waypoint/WaypointCarPlay.entitlements` and
   the comment above it, then delete `Waypoint/WaypointCarPlay.entitlements` (it is then a
   copy of the main file). Run `xcodegen generate`.
5. **Check nothing else needs adding.** Already in place: the CarPlay scene in `Info.plist`
   (`CPTemplateApplicationSceneSessionRoleApplication`, delegate `CarPlaySceneDelegate`), and
   the `location` and `audio` background modes for guidance with the phone locked.
6. **Bump the build number** in `project.yml` to the next unused one (6, or higher if 6 has
   been uploaded), add the changelog heading, run the full test suite.
7. **Archive, export, upload** as in docs/VERSIONING.md. The export options plist is unchanged;
   the profile name is the same. A signing error naming `carplay-maps` here means step 2's
   profile is not the one installed.
8. **Test in a real car or a CarPlay head unit** before sending the build to external testers:
   start a trip on the phone and see it on the car screen; start one from the car and see it
   on the phone; end from each side; reroute by leaving the route; drive after dark for the
   night map; lock the phone and confirm guidance and voice continue.
9. **Tag** `ios-v<version>-b<N>` after Apple accepts the upload, and add "CarPlay" to the
   App Store description and the "What to Test" notes.

## How CarPlay is built (for whoever picks this up)

- `Waypoint/CarPlay/CarPlaySceneDelegate.swift`: the entry point iOS creates when a car connects.
- `Waypoint/CarPlay/CarPlayController.swift`: buttons, lists, trip preview, guidance card.
- `Waypoint/CarPlay/CarPlayMapViewController.swift`: the Mapbox map under the templates.
- The phone and the car share one trip, `NavigationViewModel.shared`. A drive started on the
  phone is adopted by the car; one started in the car sets the phone up to guide; ending on
  either ends both; a reroute redraws the car's route. Walking and transit trips stay on the
  phone. The decision is `CarPlayTripSync.action`, covered by tests.
- Both screens listen to location. The shared trip takes each fix once.
- The car map points along the matched route first, then a moving GPS course (1.5 m/s or
  faster), and the phone's compass only as a last resort.
- The map uses Mapbox's navigation day style, and the night style when the car's interface
  is dark.
- Voice comes from the phone screen's guidance when it is running; the car controller speaks
  itself when it is not.

Still not verified as of build 7: any of the above on a CarPlay screen. Xcode 27.2 on the build Mac has no
Simulator.app, so the simulator's CarPlay window (I/O, External Displays, CarPlay) could not be
opened; the logic is covered by unit tests only.
