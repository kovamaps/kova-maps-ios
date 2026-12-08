#!/bin/zsh
# Builds Waypoint and publishes it for one-tap install on your iPhone from anywhere, over your
# private Tailscale network (no App Store, no TestFlight).
#
#   Scripts/remote-install.sh mapkit [checkout]   → "Waypoint"     (com.danielguzman.waypoint)
#   Scripts/remote-install.sh mapbox [checkout]   → "Waypoint MB"  (com.danielguzman.waypoint.mapbox)
#
# Then on the iPhone (Tailscale on): open https://<this-mac>.<tailnet>.ts.net/ and tap Install.
#
# How: iOS installs an app over the air from an `itms-services://` link to a manifest, but only
# over HTTPS with a trusted certificate. `tailscale serve` gives this Mac exactly that, reachable
# only by your own devices. The app is development-signed, so it installs on devices in the
# development profile — your iPhone already is. Wireless `devicectl` isn't used: it finds
# devices by local multicast, which doesn't cross Tailscale.
#
# This Mac has to be on, awake and on Tailscale while you install.
set -euo pipefail

variant=${1:?usage: remote-install.sh mapkit|mapbox [checkout]}
here=${0:A:h:h}
case $variant in
  mapkit) checkout=${2:-$here}; bundle=com.danielguzman.waypoint; title="Waypoint" ;;
  mapbox) checkout=${2:-${here:h}/waypoint-indoor-mapbox}; bundle=com.danielguzman.waypoint.mapbox; title="Waypoint MB" ;;
  *) echo "unknown variant: $variant" >&2; exit 2 ;;
esac

site=${WAYPOINT_SITE:-$HOME/WaypointBuilds}
host=${WAYPOINT_HOST:-$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))' 2>/dev/null || true)}
[[ -n $host ]] || { echo "Tailscale isn't running — open Tailscale and sign in." >&2; exit 1; }

cd $checkout
branch=$(git rev-parse --abbrev-ref HEAD); commit=$(git rev-parse --short HEAD)
echo "→ Building $title from $branch @ $commit"

# The Mapbox app is a second app beside the MapKit one: its own bundle IDs and name, applied only
# for this build and put back afterwards so they're never committed.
restore() { git checkout -- project.yml Waypoint/Info.plist 2>/dev/null; xcodegen generate -q; }
if [[ $variant == mapbox ]]; then
  trap restore EXIT
  sed -i '' 's/PRODUCT_BUNDLE_IDENTIFIER: com.danielguzman.waypoint$/PRODUCT_BUNDLE_IDENTIFIER: com.danielguzman.waypoint.mapbox/; s/PRODUCT_BUNDLE_IDENTIFIER: com.danielguzman.waypoint.widgets$/PRODUCT_BUNDLE_IDENTIFIER: com.danielguzman.waypoint.mapbox.widgets/' project.yml
  /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string 'Waypoint MB'" Waypoint/Info.plist 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName 'Waypoint MB'" Waypoint/Info.plist
fi
xcodegen generate -q

# Release by default: a Debug build of SwiftUI is unoptimised and feels sluggish on the phone,
# and what you test should be what TestFlight ships. WAYPOINT_CONFIGURATION=Debug overrides.
configuration=${WAYPOINT_CONFIGURATION:-Release}
derived=/tmp/WaypointRemote-$variant
xcodebuild -project Waypoint.xcodeproj -scheme Waypoint -configuration $configuration \
  -destination 'generic/platform=iOS' -allowProvisioningUpdates -derivedDataPath $derived \
  build -quiet

app=$derived/Build/Products/$configuration-iphoneos/Waypoint.app
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" $app/Info.plist)

# An .ipa is just the app inside a Payload folder, zipped.
out=$site/$variant
rm -rf $out && mkdir -p $out/stage/Payload
cp -R $app $out/stage/Payload/
(cd $out/stage && zip -qry ../Waypoint.ipa Payload)
rm -rf $out/stage

cat > $out/manifest.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>items</key><array><dict>
  <key>assets</key><array><dict>
    <key>kind</key><string>software-package</string>
    <key>url</key><string>https://$host/$variant/Waypoint.ipa</string>
  </dict></array>
  <key>metadata</key><dict>
    <key>bundle-identifier</key><string>$bundle</string>
    <key>bundle-version</key><string>$version</string>
    <key>kind</key><string>software</string>
    <key>title</key><string>$title</string>
  </dict>
</dict></array></dict></plist>
PLIST
echo "$title|$branch|$commit|$(date '+%b %-d, %-I:%M %p')" > $out/info.txt

# One page listing whatever builds are published.
{
  echo '<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">'
  echo '<title>Waypoint builds</title><body style="font:17px -apple-system;margin:24px;max-width:520px">'
  echo '<h1>Waypoint builds</h1>'
  for v in mapkit mapbox; do
    [[ -f $site/$v/info.txt ]] || continue
    IFS='|' read t b c d < $site/$v/info.txt
    echo "<p style=\"padding:16px;border-radius:14px;background:#f2f2f7\"><b>$t</b><br><small>$b @ $c · $d</small><br><br>"
    echo "<a style=\"display:inline-block;padding:10px 18px;border-radius:20px;background:#007aff;color:#fff;text-decoration:none\" href=\"itms-services://?action=download-manifest&url=https://$host/$v/manifest.plist\">Install</a></p>"
  done
  echo '</body>'
} > $site/index.html

# Private to your tailnet (serve, not funnel). Re-pointing it each time is harmless.
[[ -n ${WAYPOINT_HOST:-} ]] || tailscale serve --bg --https=443 $site >/dev/null
echo "✓ $title published. On your iPhone (Tailscale on): https://$host/"
