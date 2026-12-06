#!/bin/bash
# Archives and exports a TestFlight-ready .ipa. Doesn't upload — that last step
# needs an App Store Connect API key or Xcode Organizer, both account setup
# that's on you (see TESTFLIGHT.md).
set -euo pipefail

cd "$(dirname "$0")/.."

if [ ! -f Secrets.xcconfig ]; then
  echo "error: Secrets.xcconfig is missing — the Release build will ship with no Supabase project (no sync, no Google place data)." >&2
  exit 1
fi

# A build has to be traceable to exactly one commit, or a crash report from it can't be read
# against the right code. So: nothing uncommitted, and every archive gets a tag (below).
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "error: uncommitted changes — commit or stash them so this build matches a commit." >&2
  exit 1
fi

BRANCH=$(git rev-parse --abbrev-ref HEAD)
if [ "$BRANCH" != "main" ] && [ "${ALLOW_BRANCH:-0}" != "1" ]; then
  echo "error: on '$BRANCH', not main. App Store builds come from main; for a one-off" >&2
  echo "TestFlight build of this branch, rerun with ALLOW_BRANCH=1." >&2
  exit 1
fi

# Build number = commits on this lineage. Always increases along main, which is what App Store
# Connect requires within a version. (A side branch can be shorter than main and produce a lower
# number that Connect rejects — another reason releases come from main.)
BUILD_NUMBER=$(git rev-list --count HEAD)
VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([0-9.]*\)"\{0,1\}/\1/p' project.yml | head -1)
TAG="v$VERSION-build$BUILD_NUMBER"
ARCHIVE_PATH="build/Waypoint.xcarchive"
EXPORT_PATH="build/export"

echo "== Regenerating Xcode project =="
xcodegen generate

echo "== Archiving $VERSION (build $BUILD_NUMBER) from $BRANCH =="
xcodebuild archive \
  -project Waypoint.xcodeproj \
  -scheme Waypoint \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

echo "== Exporting .ipa =="
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist exportOptions.plist

git tag -f "$TAG" >/dev/null
echo
echo "Done: $EXPORT_PATH/Waypoint.ipa ($VERSION build $BUILD_NUMBER), tagged $TAG"
echo "Push the tag once the upload succeeds:  git push origin $TAG"
echo
echo "Upload with Xcode Organizer / Transporter.app, or once you have an"
echo "App Store Connect API key:"
echo "  xcrun altool --upload-app -f $EXPORT_PATH/Waypoint.ipa -t ios \\"
echo "    --apiKey <KEY_ID> --apiIssuer <ISSUER_ID>"
