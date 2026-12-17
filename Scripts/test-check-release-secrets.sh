#!/bin/sh
# Tests for Scripts/check-release-secrets.sh. Every value below is made up.
#   sh Scripts/test-check-release-secrets.sh
set -u
cd "$(dirname "$0")/.."
check=Scripts/check-release-secrets.sh
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failures=0

jwt() { # a JWT-shaped token whose payload has the given role (unsigned: only the role is read)
    payload=$(printf '{"iss":"supabase","role":"%s","ref":"abcdefghijkl"}' "$1" | base64 | tr '+/' '-_' | tr -d '=\n')
    printf 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.%s.c2lnbmF0dXJlc2lnbmF0dXJl' "$payload"
}
fake_google="AIza$(printf 'x%.0s' $(seq 1 35))"

expect() { # expect pass|fail <name> <config text>
    printf '%s\n' 'SUPABASE_URL = abcdefghijkl.supabase.co' 'SUPABASE_ANON_KEY = sb_publishable_abcdefghijkl' "${4-MAPBOX_ACCESS_TOKEN = pk.eyJ1IjoieCJ9.abc}" "$3" > "$dir/Secrets.xcconfig"
    if sh "$check" --config "$dir/Secrets.xcconfig" >/dev/null 2>&1; then got=pass; else got=fail; fi
    if [ "$got" = "$1" ]; then echo "ok   $2"; else echo "FAIL $2 (expected $1, got $got)"; failures=$((failures + 1)); fi
}

expect pass "public values, URL escaped as ci_post_clone writes it" "SUPABASE_URL = https:/\$()/abcdefghijkl.supabase.co
SUPABASE_ANON_KEY = $(jwt anon)
MAPBOX_ACCESS_TOKEN = pk.eyJ1IjoieCJ9.abc"
expect pass "publishable key" "SUPABASE_ANON_KEY = sb_publishable_abcdefghijkl"
expect fail "missing Mapbox token" "" ""
expect fail "blank Mapbox token" "MAPBOX_ACCESS_TOKEN = "
expect fail "placeholder Mapbox token" "MAPBOX_ACCESS_TOKEN = pk.YOUR_TOKEN.here"
expect fail "blank URL" "SUPABASE_URL = "
expect fail "placeholder host" "SUPABASE_URL = YOUR_PROJECT_REF.supabase.co"
expect fail "blank key" "SUPABASE_ANON_KEY = "
expect fail "placeholders" "SUPABASE_ANON_KEY = YOUR_ANON_KEY
GOOGLE_PLACES_API_KEY = YOUR_KEY"
expect fail "server key with a // escape is no longer skipped" "MTA_BUS_TIME_API_KEY = abc/\$()/def"
expect fail "Google key split by an empty expansion" "GOOGLE_PLACES_API_KEY = AIza\$()$(printf 'y%.0s' $(seq 1 35))"
expect fail "Google key under any name" "SOMETHING = $fake_google"
expect fail "service_role JWT as the anon key, escaped" "SUPABASE_ANON_KEY = $(jwt service_role | sed 's/\./.$()/')"
expect fail "secret key as the anon key, escaped" "SUPABASE_ANON_KEY = sb_secret_abc\$()defghijkl"
expect fail "a reference can't be shown to be public" "SUPABASE_SERVICE_ROLE_KEY = \$(OTHER_SETTING)"
expect fail "Mapbox secret token" "MAPBOX_ACCESS_TOKEN = sk.eyJ1IjoieCJ9.abcdefghijkl"
fake_p8_body="MIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
expect fail "Apple .p8 key pasted into a setting" "APPLE_KEY = -----BEGIN PRIVATE KEY-----\$()$fake_p8_body"
expect fail "a .p8 body without its PEM lines" "SOMETHING = $fake_p8_body"

mkdir -p "$dir/Clean.app" "$dir/Leaky.app"
plutil -create xml1 "$dir/Clean.app/Info.plist" 2>/dev/null || printf '<?xml version="1.0"?><plist version="1.0"><dict/></plist>' > "$dir/Clean.app/Info.plist"
plutil -insert SUPABASE_ANON_KEY -string "$(jwt anon)" "$dir/Clean.app/Info.plist"
cp "$dir/Clean.app/Info.plist" "$dir/Leaky.app/Info.plist"
plutil -insert MTA_BUS_TIME_API_KEY -string "real-looking-key" "$dir/Leaky.app/Info.plist"
mkdir -p "$dir/KeyFile.app" "$dir/PemInside.app"
cp "$dir/Clean.app/Info.plist" "$dir/KeyFile.app/Info.plist"
cp "$dir/Clean.app/Info.plist" "$dir/PemInside.app/Info.plist"
printf 'x' > "$dir/KeyFile.app/AuthKey_ABC123.p8"
printf -- '-----BEGIN EC PRIVATE KEY-----\nMHcCAQEE\n-----END EC PRIVATE KEY-----\n' > "$dir/PemInside.app/config.txt"
for app in Clean Leaky KeyFile PemInside; do
    if sh "$check" --app "$dir/$app.app" >/dev/null 2>&1; then got=pass; else got=fail; fi
    want=fail; [ "$app" = Clean ] && want=pass
    if [ "$got" = "$want" ]; then echo "ok   $app.app"; else echo "FAIL $app.app (expected $want, got $got)"; failures=$((failures + 1)); fi
done

[ "$failures" -eq 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
