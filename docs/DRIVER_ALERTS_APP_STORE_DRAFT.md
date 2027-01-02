# Kova Maps driver alerts · App Store draft

English (US) · iOS · For review only

## Promotional text

Get a heads-up for speed cameras, red-light cameras and tolls. Your iPhone checks what's ahead without you having to file a report. Coverage varies, and camera warnings are off where the law forbids them.

## Description excerpt

Choose the warnings you want in Navigation & Voice under Driver Alerts. See alerts on the map as you approach, and hear them when Voice Guidance is on. Prefer a quieter drive? Keep camera alerts on and turn off toll warnings.

With location access, your iPhone compares your position and direction with nearby camera and toll data. To find that data, Kova Maps sends the surrounding area to OpenStreetMap and to Kova's server. Map and routing services may receive your precise location. Reporting is optional. If you submit a traffic or speed trap report, other drivers may see the incident type and location.

Where warning drivers about speed cameras is illegal, including France, Germany and Switzerland, speed camera and speed trap warnings are switched off and hidden. Toll warnings still work.

Coverage varies by area and data source. Always follow posted signs.

## Internal notes for review

- CameraAlertCenter and SpeedCameraAlertEvaluator select warnings locally. SpeedCameraService requests OpenStreetMap data by area (a box about 6 km across) through Overpass and supplements it with regional feeds (city and state open data) hosted on Kova's server, the `cameras_in_box` function on Kova's Supabase project. Live traffic cameras (`LiveCamerasModel`) are a separate layer, off by default, with pictures only and no warnings. Data can be missing or stale, and toll warnings also depend on a remote switch.
- Country gate: `CameraWarningLaw` lists FR (and GP, MQ, GF, RE, YT), DE, CH, AT, BE, LU, SK, TR, CY and BA, with the legal basis in code comments. `CameraWarningRegion` decides from the current fix (coarse country rectangles, confirmed by Apple's reverse geocoder near them), and from the device region only when there's no fix; never from the App Store storefront. There, the Speed Cameras switch is hidden, enforcement camera and speed trap warnings and markers are off, other drivers' speed trap reports are hidden, and the report card omits Speed Trap. Have the list checked by counsel before launching in a new market.
- LocationManager requests When In Use access. Navigation can request Always access and enable background updates. Mapbox and routing services can receive location data. Avoid promises of offline operation or device-only location use.
- MapScreen.reportSpeedTrap saves a local marker and shares the report through TrafficReportsService. SupabaseBackend.postTrafficReport sends the signed-in user ID, kind and coordinates when sharing succeeds. Shared speed traps follow the `traffic_reports` timing (hidden after two hours) and retention (swept after about a day). Check that published privacy disclosures match docs/privacy.md and PRIVACY_LABEL.md before submission.
- Privacy & Data has separate Share Install Count and Help Improve Mapbox Maps controls. Install counting can include an account ID and associates an installation ID with searches and directions, so Device ID is declared linked. Alert preferences do not control telemetry. Check the release configuration and privacy disclosures before submission.
