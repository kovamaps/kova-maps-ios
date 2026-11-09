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
