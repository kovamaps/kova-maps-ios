#!/bin/bash
# Archives and exports a TestFlight-ready .ipa of the Mapbox app (bundle ID
# com.danielguzman.waypoint.mapbox, see project.yml). Doesn't upload — that last step
# needs an App Store Connect API key or Xcode Organizer, both account setup
# that's on you (see TESTFLIGHT.md).
set -euo pipefail

cd "$(dirname "$0")/.."

if [ ! -f Secrets.xcconfig ]; then
  echo "error: Secrets.xcconfig is missing — the Release build will ship with no Supabase project (no sync, no Google place data, no live bus times)." >&2
  exit 1
fi

# Only public values may go into the app: refuse a service-role or secret key before building.
Scripts/check-release-secrets.sh --config Secrets.xcconfig

# Secrets.xcconfig is gitignored. Missing/placeholder Mapbox token = blank map for every tester,
# so fail here rather than after a 90-day-clock TestFlight upload. Requiring a `pk.` prefix also
# rules out a secret `sk.` token, which must never be embedded in the app.
if ! grep -Eq '^MAPBOX_ACCESS_TOKEN *= *pk\.' Secrets.xcconfig; then
  echo "error: MAPBOX_ACCESS_TOKEN in Secrets.xcconfig must be a public pk. token." >&2
  exit 1
fi
if grep -Eq 'YOUR_|_HERE' Secrets.xcconfig; then
  echo "warning: Secrets.xcconfig still has placeholder values (YOUR_... / ..._HERE)." >&2
  echo "         Delete those lines for features you are not shipping, or testers get bogus config." >&2
fi

ARCHIVE_PATH="build/Waypoint.xcarchive"
EXPORT_PATH="build/export"

echo "== Regenerating Xcode project =="
xcodegen generate

echo "== Archiving (version/build from project.yml) =="
xcodebuild archive \
  -packageAuthorizationProvider netrc \
  -allowProvisioningUpdates \
  -project Waypoint.xcodeproj \
  -scheme Waypoint \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH"

echo "== Checking the archived app carries no secret =="
Scripts/check-release-secrets.sh --app "$ARCHIVE_PATH/Products/Applications/Waypoint.app"

echo "== Exporting .ipa =="
xcodebuild -exportArchive \
  -allowProvisioningUpdates \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist exportOptions.plist

echo
echo "Done: $EXPORT_PATH/Waypoint.ipa"
echo
echo "Upload with Xcode Organizer / Transporter.app, or once you have an"
echo "App Store Connect API key:"
echo "  xcrun altool --upload-app -f $EXPORT_PATH/Waypoint.ipa -t ios \\"
echo "    --apiKey <KEY_ID> --apiIssuer <ISSUER_ID>"
