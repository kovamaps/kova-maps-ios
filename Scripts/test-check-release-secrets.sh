#!/bin/sh
# Tests for Scripts/check-release-secrets.sh. Every value below is made up.
#   sh Scripts/test-check-release-secrets.sh
set -u
cd "$(dirname "$0")/.."
real_check=Scripts/check-release-secrets.sh
check=$real_check
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failures=0

jwt() { # a JWT-shaped token whose payload has the given role (unsigned: only the role is read)
    payload=$(printf '{"iss":"supabase","role":"%s","ref":"abcdefghijkl"}' "$1" | base64 | tr '+/' '-_' | tr -d '=\n')
    printf 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.%s.c2lnbmF0dXJlc2lnbmF0dXJl' "$payload"
}
fake_google="AIza$(printf 'x%.0s' $(seq 1 35))"

# Every config starts as a proxy build; a case that sets KOVA_SERVICE_ROUTE itself overrides it
# (the last setting wins, as in Xcode), and `route=` drops it.
route='KOVA_SERVICE_ROUTE = proxy'
expect() { # expect pass|fail <name> <config text> [<Mapbox line>]
    printf '%s\n' 'SUPABASE_URL = abcdefghijkl.supabase.co' 'SUPABASE_ANON_KEY = sb_publishable_abcdefghijkl' "$route" "${4-MAPBOX_ACCESS_TOKEN = pk.eyJ1IjoieCJ9.abc}" "$3" > "$dir/Secrets.xcconfig"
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

# Allowlisted restricted keys. The real script only ever reads Scripts/allowed-client-keys.txt,
# so these cases run an isolated copy of it next to an allowlist of made-up fingerprints.
allowed_google="AIza$(printf 'a%.0s' $(seq 1 35))"
allowed_mta="0123abcd-0000-4000-8000-000000000000"
sha() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }
isolated() { # isolated <name> <allowlist text>: a copy of the script beside that allowlist
    mkdir -p "$dir/$1/Scripts"
    cp "$real_check" "$dir/$1/Scripts/check-release-secrets.sh"
    printf '%s\n' "$2" > "$dir/$1/Scripts/allowed-client-keys.txt"
    printf '%s' "$dir/$1/Scripts/check-release-secrets.sh"
}
upper_mta=$(printf '%s' "$allowed_mta" | tr 'a-f' 'A-F')
test_allowlist="GOOGLE_PLACES_API_KEY sha256:$(sha "$allowed_google")
MTA_BUS_TIME_API_KEY sha256:$(sha "$allowed_mta")
MTA_BUS_TIME_API_KEY sha256:$(sha "$upper_mta")"
check=$(isolated allowed "$test_allowlist")
expect pass "allowlisted Google and MTA keys" "GOOGLE_PLACES_API_KEY = $allowed_google
MTA_BUS_TIME_API_KEY = $allowed_mta
KOVA_SERVICE_ROUTE = direct"
route='KOVA_SERVICE_ROUTE =  Pr$()OxY  '
expect fail "proxy with the allowlisted Google key" "GOOGLE_PLACES_API_KEY = $allowed_google"
expect fail "proxy with the allowlisted MTA key" "MTA_BUS_TIME_API_KEY = $allowed_mta"
expect pass "proxy with blank and placeholder keys" "GOOGLE_PLACES_API_KEY =
MTA_BUS_TIME_API_KEY = YOUR_KEY"
expect fail "conditional MTA key" "MTA_BUS_TIME_API_KEY[sdk=iphoneos*] = sample"
expect fail "multiple Google conditions" "GOOGLE_PLACES_API_KEY [ config = Release ] [arch=arm64] = sample"
expect fail "conditional proxy route" "KOVA_SERVICE_ROUTE[sdk=iphoneos*] = direct"
expect pass "conditional route that agrees with proxy" "KOVA_SERVICE_ROUTE[sdk=iphoneos*] = Proxy"
expect fail "blank conditional route in a proxy config" "KOVA_SERVICE_ROUTE[sdk=iphoneos*] ="
expect pass "blank and placeholder conditions" "MTA_BUS_TIME_API_KEY [sdk=*] =
GOOGLE_PLACES_API_KEY[arch=*] = YOUR_KEY"
expect pass "comments without keys" "// Delete GOOGLE_PLACES_API_KEY and MTA_BUS_TIME_API_KEY
// GOOGLE_PLACES_API_KEY = YOUR_KEY
// MTA_BUS_TIME_API_KEY ="
expect fail "commented Google assignment" "// GOOGLE_PLACES_API_KEY = sample"
expect fail "commented MTA assignment" "// MTA_BUS_TIME_API_KEY = sample"
expect fail "assignment behind extra slashes" "/// MTA_BUS_TIME_API_KEY = sample"
expect fail "assignment commented out twice" "// // MTA_BUS_TIME_API_KEY = sample"
expect fail "assignment commented out three times" "//  // // GOOGLE_PLACES_API_KEY = sample"
expect fail "assignment after another comment" "KOVA = 1 // was // MTA_BUS_TIME_API_KEY = sample"
expect pass "doubly commented blank and placeholder" "// // MTA_BUS_TIME_API_KEY =
// // GOOGLE_PLACES_API_KEY = YOUR_KEY"
expect fail "commented approved Google key" "// GOOGLE_PLACES_API_KEY = $allowed_google"
expect fail "commented approved MTA key" "// MTA_BUS_TIME_API_KEY = $allowed_mta"
expect fail "commented unapproved Google key" "// GOOGLE_PLACES_API_KEY = $fake_google"
expect fail "approved MTA key in config bytes" "OTHER = $allowed_mta"
route='KOVA_SERVICE_ROUTE = direct'
expect fail "another Google key under the allowed name" "GOOGLE_PLACES_API_KEY = $fake_google"
route="KOVA_SERVICE_ROUTE = direct
GOOGLE_PLACES_API_KEY = $allowed_google"
expect fail "conditional direct route" "KOVA_SERVICE_ROUTE [ config = Release ][arch=*] = proxy"
expect pass "conditional route that agrees with direct" "KOVA_SERVICE_ROUTE[sdk=iphoneos*] = Direct"
expect pass "blank conditional route means direct" "KOVA_SERVICE_ROUTE [ config = Release ][arch=*] ="
expect fail "one conditional route agrees, another doesn't" "KOVA_SERVICE_ROUTE[sdk=iphoneos*] = direct
KOVA_SERVICE_ROUTE[sdk=iphonesimulator*] = proxy"
expect fail "conditional route that can't be read" "KOVA_SERVICE_ROUTE[sdk=iphoneos*] = \$(ROUTE)"
expect pass "direct ignores conditional and commented settings" "GOOGLE_PLACES_API_KEY[sdk=*] = sample
// MTA_BUS_TIME_API_KEY = sample
// // MTA_BUS_TIME_API_KEY = sample"
expect fail "another MTA key under the allowed name" "MTA_BUS_TIME_API_KEY = real-looking-key"
expect fail "allowed Google key under another name" "OTHER_API_KEY = $allowed_google"
expect fail "allowed key next to a second Google key" "SOMETHING = $fake_google"
expect fail "allowlist doesn't excuse a service role key" "SUPABASE_SERVICE_ROLE_KEY = $allowed_mta"
route='KOVA_SERVICE_ROUTE = proxy'

# Files a config includes are read where Xcode reads them (checked against xcodebuild -showBuildSettings):
# beside the including file, then in the config's own folder, with or without `.xcconfig`.
mkdir -p "$dir/more/deep"
include() { printf '%s\n' "$2" > "$dir/more/$1.xcconfig"; }
include plain "KOVA_NOTE = 1"
include mta "MTA_BUS_TIME_API_KEY = sample"
include commented "// // GOOGLE_PLACES_API_KEY = sample"
include leaky "SOMETHING = $fake_google"
include server "SUPABASE_SERVICE_ROLE_KEY = sample"
include direct "KOVA_SERVICE_ROUTE = direct"
include conditional "KOVA_SERVICE_ROUTE[sdk=*] = direct"
include outer '#include "deep/inner"'
include deep/inner '#include "../mta.xcconfig"'
include loop '#include "loop.xcconfig"
#include "../Secrets.xcconfig"
KOVA_NOTE = 1'
include from-root '#include "at-root.xcconfig"'
printf 'MTA_BUS_TIME_API_KEY = sample\n' > "$dir/at-root.xcconfig"
expect pass "include with nothing wrong in it" '#include "more/plain.xcconfig"'
expect fail "included MTA key" '#include "more/mta.xcconfig"'
expect fail "optional include, no extension, then a comment" '  #include?  "more/mta"  // keys'
expect fail "include with no space" '#include"more/mta.xcconfig"'
expect fail "optional include with no space" '#include?"more/mta.xcconfig"'
expect fail "include with a space after the #" '# include "more/mta.xcconfig"'
printf '\357\273\277#include "mta.xcconfig"\n' > "$dir/more/marked-include.xcconfig"
expect fail "include right after a byte order mark" '#include "more/marked-include.xcconfig"'
printf '\357\273\277MTA_BUS_TIME_API_KEY = sample\n' > "$dir/more/marked.xcconfig"
expect fail "included key right after a byte order mark" '#include "more/marked.xcconfig"'
expect fail "included commented key" '#include "more/commented.xcconfig"'
expect fail "included Google key under any name" '#include "more/leaky.xcconfig"'
expect fail "included server key" '#include "more/server.xcconfig"'
expect fail "include by absolute path" "#include \"$dir/more/mta.xcconfig\""
expect fail "include inside an include" '#include "more/outer.xcconfig"'
expect fail "include found in the config's folder" '#include "more/from-root.xcconfig"'
expect fail "included route needs its Google key" '#include "more/direct.xcconfig"'
expect fail "included conditional route" '#include "more/conditional.xcconfig"'
expect fail "missing include" '#include "more/missing.xcconfig"'
expect pass "missing optional include" '#include? "more/missing.xcconfig"'
expect pass "includes that loop" '#include "more/loop.xcconfig"'
expect pass "include in a comment" '// #include "more/mta.xcconfig"'
expect pass "a setting after the include wins" '#include "more/direct.xcconfig"
KOVA_SERVICE_ROUTE = proxy'
route='#include "more/direct.xcconfig"'
include keys "GOOGLE_PLACES_API_KEY = $allowed_google
MTA_BUS_TIME_API_KEY = $allowed_mta"
expect pass "direct with its route and keys included" '#include "more/keys.xcconfig"'
expect fail "direct with an included server key" '#include "more/keys.xcconfig"
#include "more/server.xcconfig"'
route='KOVA_SERVICE_ROUTE = proxy'

expect_app() { # expect_app pass|fail <name>
    if sh "$check" --app "$dir/$2.app" >/dev/null 2>&1; then got=pass; else got=fail; fi
    if [ "$got" = "$1" ]; then echo "ok   $2.app"; else echo "FAIL $2.app (expected $1, got $got)"; failures=$((failures + 1)); fi
}
for app in Direct DirectLeaky Blank Unset; do
    mkdir -p "$dir/$app.app"
    plist="$dir/$app.app/Info.plist"
    cp "$dir/Clean.app/Info.plist" "$plist"
    plutil -insert GOOGLE_PLACES_API_KEY -string "$allowed_google" "$plist"
    plutil -insert MTA_BUS_TIME_API_KEY -string "$allowed_mta" "$plist"
    case "$app" in
        Direct*) plutil -insert KOVA_SERVICE_ROUTE -string direct "$plist" ;;
        Blank) plutil -insert KOVA_SERVICE_ROUTE -string " " "$plist" ;;
    esac
done
printf '%s' "$fake_google" > "$dir/DirectLeaky.app/config.txt"
expect_app pass Direct
expect_app pass Blank
expect_app pass Unset
expect_app fail DirectLeaky

for app in ProxyGoogle ProxyMTA ProxyEmpty ProxyExtension ProxyBytes; do
    mkdir -p "$dir/$app.app"
    plist="$dir/$app.app/Info.plist"
    cp "$dir/Clean.app/Info.plist" "$plist"
    plutil -insert KOVA_SERVICE_ROUTE -string '  Pr$()OxY  ' "$plist"
done
plutil -insert GOOGLE_PLACES_API_KEY -string "$allowed_google" "$dir/ProxyGoogle.app/Info.plist"
plutil -insert MTA_BUS_TIME_API_KEY -string "$allowed_mta" "$dir/ProxyMTA.app/Info.plist"
plutil -insert GOOGLE_PLACES_API_KEY -string YOUR_KEY "$dir/ProxyEmpty.app/Info.plist"
plutil -insert MTA_BUS_TIME_API_KEY -string " " "$dir/ProxyEmpty.app/Info.plist"
extension="$dir/ProxyExtension.app/PlugIns/Widget.appex"
mkdir -p "$extension"
cp "$dir/Clean.app/Info.plist" "$extension/Info.plist"
plutil -insert MTA_BUS_TIME_API_KEY -string sample "$extension/Info.plist"
printf '%s' "$allowed_google" > "$dir/ProxyBytes.app/config.txt"
expect_app fail ProxyGoogle
expect_app fail ProxyMTA
expect_app pass ProxyEmpty
expect_app fail ProxyExtension
expect_app fail ProxyBytes

# Change only the route to check the same files in direct builds.
for app in ConditionalGoogle ConditionalMTA NonString EmptyConditions Nested Binary Text Unrelated \
    UTF16LittleGoogle UTF16BigMTA UTF16Odd UTF16Plist UTF16DashGoogle UTF16DashMTA UTF16Emoji UTF16Unrelated; do
    bundle="$dir/$app.app"
    mkdir -p "$bundle"
    plist="$bundle/Info.plist"
    cp "$dir/Clean.app/Info.plist" "$plist"
    plutil -insert KOVA_SERVICE_ROUTE -string proxy "$plist"
    want=fail
    case "$app" in
        ConditionalGoogle) plutil -insert 'GOOGLE_PLACES_API_KEY [ config = Release ][arch=*]' -string sample "$plist" ;;
        ConditionalMTA) plutil -insert 'MTA_BUS_TIME_API_KEY[sdk=iphoneos*]' -string sample "$plist" ;;
        NonString) plutil -insert MTA_BUS_TIME_API_KEY -integer 123 "$plist" ;;
        EmptyConditions)
            plutil -insert 'GOOGLE_PLACES_API_KEY[sdk=*]' -string YOUR_KEY "$plist"
            plutil -insert 'MTA_BUS_TIME_API_KEY[arch=*]' -string " " "$plist"
            want=pass ;;
        Nested)
            plutil -insert nested -dictionary "$plist"
            plutil -insert nested.value -string "$allowed_mta" "$plist" ;;
        Binary)
            plutil -create binary1 "$bundle/Settings.plist"
            plutil -insert value -string "$upper_mta" "$bundle/Settings.plist" ;;
        Text)
            # The approved UUID overlaps the end of an unrelated one.
            printf 'aaaaaaaa-bbbb-cccc-dddd-eeee%sffff' "$allowed_mta" > "$bundle/config.txt" ;;
        UTF16LittleGoogle) printf 'key: %s.' "$allowed_google" | iconv -f UTF-8 -t UTF-16LE > "$bundle/config.txt" ;;
        UTF16BigMTA) printf '%s' "$allowed_mta" | iconv -f UTF-8 -t UTF-16BE > "$bundle/config.bin" ;;
        UTF16Odd) { printf 'x'; printf '%s' "$upper_mta" | iconv -f UTF-8 -t UTF-16LE; printf 'y'; } > "$bundle/config.bin" ;;
        UTF16Plist)
            # A binary plist stores a string as UTF-16 when any of it isn't ASCII.
            plutil -create binary1 "$bundle/Settings.plist"
            plutil -insert value -string "é $allowed_google" "$bundle/Settings.plist" ;;
        # The key first, then straight to a character that isn't ASCII.
        UTF16DashGoogle)
            plutil -create binary1 "$bundle/Settings.plist"
            plutil -insert value -string "${allowed_google}—note" "$bundle/Settings.plist" ;;
        UTF16DashMTA)
            plutil -create binary1 "$bundle/Settings.plist"
            plutil -insert value -string "${allowed_mta}—" "$bundle/Settings.plist" ;;
        UTF16Emoji)
            plutil -create binary1 "$bundle/Settings.plist"
            plutil -insert value -string "${upper_mta}🔑" "$bundle/Settings.plist" ;;
        UTF16Unrelated)
            printf 'aaaaaaaa-bbbb-cccc-dddd-eeeeffffffff' | iconv -f UTF-8 -t UTF-16LE > "$bundle/config.txt"
            want=pass ;;
        Unrelated)
            printf 'aaaaaaaa-bbbb-cccc-dddd-eeeeffffffff' > "$bundle/config.txt"
            want=pass ;;
    esac
    expect_app "$want" "$app"
    plutil -replace KOVA_SERVICE_ROUTE -string direct "$plist"
    expect_app pass "$app"
done

# The route: a direct (or blank) build must carry the allowlisted Google key, or the app quietly
# falls back to Kova's proxy (build 88's 404s). Proxy must be said out loud.
expect pass "route left blank with the allowlisted key means direct" "KOVA_SERVICE_ROUTE = 
GOOGLE_PLACES_API_KEY = $allowed_google"
route=''
expect pass "route never set, with the allowlisted key" "GOOGLE_PLACES_API_KEY = $allowed_google"
route='KOVA_SERVICE_ROUTE = proxy'
expect fail "direct with only the MTA key" "KOVA_SERVICE_ROUTE = direct
MTA_BUS_TIME_API_KEY = $allowed_mta"
expect fail "unknown route, even with the allowlisted key" "KOVA_SERVICE_ROUTE = drect
GOOGLE_PLACES_API_KEY = $allowed_google"
check=$real_check
expect pass "proxy without keys" ""
expect pass "proxy, any case and spacing" "KOVA_SERVICE_ROUTE =  Proxy "
expect fail "direct without a Google key" "KOVA_SERVICE_ROUTE = direct"
expect fail "blank route without a Google key" "KOVA_SERVICE_ROUTE = "
route=''
expect fail "route never set and no Google key" ""
route='KOVA_SERVICE_ROUTE = proxy'
expect fail "direct with a placeholder Google key" "KOVA_SERVICE_ROUTE = direct
GOOGLE_PLACES_API_KEY = YOUR_RESTRICTED_GOOGLE_MAPS_KEY"
expect fail "direct with an unexpanded Google key" "KOVA_SERVICE_ROUTE = direct
GOOGLE_PLACES_API_KEY = \$(GOOGLE_PLACES_API_KEY)"
expect fail "direct with a Google key that isn't allowlisted" "KOVA_SERVICE_ROUTE = direct
GOOGLE_PLACES_API_KEY = $fake_google"
expect fail "unknown route" "KOVA_SERVICE_ROUTE = kova"
# What ci_post_clone.sh writes when Xcode Cloud has none of the optional variables.
route=''
expect fail "Xcode Cloud with KOVA_SERVICE_ROUTE and the keys never set" "GOOGLE_IOS_CLIENT_ID = 
GOOGLE_IOS_URL_SCHEME = 
KOVA_SERVICE_ROUTE = 
GOOGLE_PLACES_API_KEY = 
MTA_BUS_TIME_API_KEY = "
route='KOVA_SERVICE_ROUTE = proxy'

# Nothing outside the committed allowlist file can widen it.
printf '%s\n' "$test_allowlist" > "$dir/substitute.txt"
printf '%s\n' 'SUPABASE_URL = abcdefghijkl.supabase.co' 'SUPABASE_ANON_KEY = sb_publishable_abcdefghijkl' \
    'MAPBOX_ACCESS_TOKEN = pk.eyJ1IjoieCJ9.abc' 'KOVA_SERVICE_ROUTE = direct' "GOOGLE_PLACES_API_KEY = $allowed_google" > "$dir/Secrets.xcconfig"
if KOVA_ALLOWED_KEYS="$dir/substitute.txt" sh "$real_check" --config "$dir/Secrets.xcconfig" >/dev/null 2>&1; then
    echo "FAIL KOVA_ALLOWED_KEYS can't substitute the allowlist (expected fail, got pass)"; failures=$((failures + 1))
else
    echo "ok   KOVA_ALLOWED_KEYS can't substitute the allowlist"
fi
route="KOVA_SERVICE_ROUTE = direct
GOOGLE_PLACES_API_KEY = $allowed_google"
secret_value="not-a-real-secret-value"
check=$(isolated other-secret "$test_allowlist
OTHER_SECRET_API_KEY sha256:$(sha "$secret_value")")
expect fail "an allowlisted *SECRET*_API_KEY name still fails" "OTHER_SECRET_API_KEY = $secret_value"
expect fail "an allowlist naming another setting fails even a clean build" ""
check=$(isolated other-google "$test_allowlist
OTHER_API_KEY sha256:$(sha "$fake_google")")
expect fail "an unapproved Google key under an allowlisted other name" "OTHER_API_KEY = $fake_google"
check=$(isolated malformed "$test_allowlist
GOOGLE_PLACES_API_KEY $allowed_google")
expect fail "an allowlist line that isn't a fingerprint" ""
check=$real_check

[ "$failures" -eq 0 ] && echo "all passed" || { echo "$failures failed"; exit 1; }
