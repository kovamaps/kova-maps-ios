# Kova Maps driver alerts · App Store draft

English (US) · iOS · For review only

## Promotional text

Get a heads-up for speed cameras, red-light cameras and tolls. Your iPhone checks what’s ahead without you having to file a report. Coverage varies.

## Description excerpt

Choose the warnings you want in Navigation & Voice. See alerts on the map and hear them as you approach. Prefer a quieter drive? Keep camera alerts on and turn off toll warnings.

With location access, your iPhone compares your position and direction with nearby camera and toll data. Map and routing services may receive your precise location. Nearby camera requests use the surrounding area. Reporting is optional. If you submit a traffic report, other drivers may see the incident type and location.

Coverage varies by area and data source. Always follow posted signs.

## Internal notes for review

- CameraAlertCenter and SpeedCameraAlertEvaluator select warnings locally. SpeedCameraService requests OpenStreetMap data by area through Overpass and supplements it with regional feeds. NYC DOT traffic cameras provide map images only. Data can be missing or stale, and toll warnings also depend on a remote switch.
- LocationManager requests When In Use access. Navigation can request Always access and enable background updates. Mapbox and routing services can receive location data. Avoid promises of offline operation or device-only location use.
- MapScreen.reportSpeedTrap saves a local marker and attempts to share the report through TrafficReportsService. SupabaseBackend.postTrafficReport sends the signed-in user ID, kind and coordinates when sharing succeeds. Check that published privacy disclosures match the corrected repository draft before submission.
- Privacy & Data has separate Share Install Count and Help Improve Mapbox Maps controls. Install counting can include an account ID and associates an installation ID with searches and directions. Alert preferences do not control telemetry. Check the release configuration and privacy disclosures before submission.
