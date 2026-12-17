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

# Allowlisted restricted keys (Scripts/allowed-client-keys.txt): exactly those values, under
# exactly those names, pass; anything else still fails.
allowed_google="AIza$(printf 'a%.0s' $(seq 1 35))"
allowed_mta="0123abcd-0000-4000-8000-000000000000"
sha() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }
printf 'GOOGLE_PLACES_API_KEY sha256:%s\nMTA_BUS_TIME_API_KEY sha256:%s\n' "$(sha "$allowed_google")" "$(sha "$allowed_mta")" > "$dir/allowed.txt"
export KOVA_ALLOWED_KEYS="$dir/allowed.txt"
expect pass "allowlisted Google and MTA keys" "GOOGLE_PLACES_API_KEY = $allowed_google
MTA_BUS_TIME_API_KEY = $allowed_mta
KOVA_SERVICE_ROUTE = direct"
expect fail "another Google key under the allowed name" "GOOGLE_PLACES_API_KEY = $fake_google"
expect fail "another MTA key under the allowed name" "MTA_BUS_TIME_API_KEY = real-looking-key"
expect fail "allowed Google key under another name" "OTHER_API_KEY = $allowed_google"
expect fail "allowed key next to a second Google key" "GOOGLE_PLACES_API_KEY = $allowed_google
SOMETHING = $fake_google"
expect fail "allowlist doesn't excuse a service role key" "SUPABASE_SERVICE_ROLE_KEY = $allowed_mta"
mkdir -p "$dir/Direct.app" "$dir/DirectLeaky.app"
cp "$dir/Clean.app/Info.plist" "$dir/Direct.app/Info.plist"
plutil -insert GOOGLE_PLACES_API_KEY -string "$allowed_google" "$dir/Direct.app/Info.plist"
plutil -insert MTA_BUS_TIME_API_KEY -string "$allowed_mta" "$dir/Direct.app/Info.plist"
cp "$dir/Direct.app/Info.plist" "$dir/DirectLeaky.app/Info.plist"
printf '%s' "$fake_google" > "$dir/DirectLeaky.app/config.txt"
for app in Direct DirectLeaky; do
    if sh "$check" --app "$dir/$app.app" >/dev/null 2>&1; then got=pass; else got=fail; fi
    want=fail; [ "$app" = Direct ] && want=pass
    if [ "$got" = "$want" ]; then echo "ok   $app.app"; else echo "FAIL $app.app (expected $want, got $got)"; failures=$((failures + 1)); fi
done
unset KOVA_ALLOWED_KEYS

[ "$failures" -eq 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
