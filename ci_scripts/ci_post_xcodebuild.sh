#!/bin/sh
set -e

# Xcode Cloud runs this after each xcodebuild action. After an archive, refuse to go on to
# TestFlight if the app carries a secret (see Scripts/check-release-secrets.sh).
if [ "${CI_XCODEBUILD_ACTION:-}" = "archive" ] && [ -n "${CI_ARCHIVE_PATH:-}" ]; then
    cd "$CI_PRIMARY_REPOSITORY_PATH"
    for app in "$CI_ARCHIVE_PATH"/Products/Applications/*.app; do
        sh Scripts/check-release-secrets.sh --app "$app"
    done
fi
