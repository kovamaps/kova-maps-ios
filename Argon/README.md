# Argon build (Gemini)

This is Gemini "Argon"'s answer to the driving HUD benchmark prompt
(https://share.gemini.google/8vWM3JEKZfEf). It isn't part of the Waypoint
target. It's kept here to compare against `feature/driving-hud-speed-cameras`.

- `argon-raw-output.txt` is the transcript as Gemini produced it.
- `DrivingMap/` holds the files split out of that transcript.

## Scorecard
- Strict Swift 6 type-check for iOS 26: 1 error (non-exhaustive switch in
  `CameraAlertEngine`, fixed with one line in a separate commit) and
  2 warnings (`MKMapItem.placemark`, deprecated in iOS 26).
- Its own test assertions (geometry, alerts, OSM parsing) all pass.

## Known bugs (left unfixed)
- A negative OSM `direction` such as "-45" parses as 0°, because the parser
  splits on "-".
- Cameras with no direction get a 0° (north) cone instead of being drawn
  without a direction.
- Tracking mode resets to free-roam on the second frame of any animated
  camera move. `isProgrammaticCameraUpdate` is cleared after the first
  `.continuous` camera-change callback.
- The demo cameras are flagged `isUserReported`, so they show a "Local"
  badge, and "Reset" adds them back.
- The Overpass cache keeps growing and never drops old entries.
