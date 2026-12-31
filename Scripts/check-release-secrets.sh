#!/bin/sh
# Refuses a build that would put a secret in the app. Everything compiled into an iOS app can be
# read out of the .ipa, so only public values may go in: the Supabase publishable key (or the
# legacy `anon` JWT), a Mapbox `pk.` token, the Google Sign-In client id, and the specific
# restricted keys fingerprinted in Scripts/allowed-client-keys.txt (the Google Maps Platform key
# locked to this app's bundle IDs and to Places + Routes, and the MTA Bus Time key) that a
# `KOVA_SERVICE_ROUTE = direct` build calls Google and MTA with. Any other key still fails.
# The allowlist is always the file next to this script: there is no way to point a build at
# another one, and it may only name GOOGLE_PLACES_API_KEY and MTA_BUS_TIME_API_KEY.
#
#   Scripts/check-release-secrets.sh --config Secrets.xcconfig   before building (archive.sh, Xcode Cloud post-clone)
#   Scripts/check-release-secrets.sh --app path/to/Waypoint.app  after archiving (archive.sh, Xcode Cloud post-xcodebuild)
#
# Exits non-zero, naming what it found (never printing the value), when:
#   - a setting named like a server key (*_API_KEY, *SECRET*, *SERVICE_ROLE*) has a value, unless
#     it is GOOGLE_PLACES_API_KEY or MTA_BUS_TIME_API_KEY and its value's fingerprint is listed
#     for that name in the allowlist;
#   - a proxy config sets either key, even conditionally or in a comment, or any config sets
#     KOVA_SERVICE_ROUTE conditionally to another route than its unconditional one;
#   - (--config) an `#include`d file breaks any of these rules (they are read as Xcode reads them),
#     or a file named by an `#include` without a `?` isn't there;
#   - the app's Info.plist selects proxy and any file contains either approved key in its bytes,
#     as plain text or UTF-16,
#     or any Info.plist sets either name at the top level, including conditional names. Blank
#     values and YOUR_ placeholders don't count as settings;
#   - (--config) KOVA_SERVICE_ROUTE is anything but `direct`, `proxy` or blank, or is `direct`
#     or blank (also: not set at all, as when Xcode Cloud never had the variable) without the
#     allowlisted GOOGLE_PLACES_API_KEY: the app would quietly fall back to Kova's proxy, which
#     build 88 shipped against before the server had the routes (every Google call a 404). A
#     proxy build says so with `KOVA_SERVICE_ROUTE = proxy`;
#   - the allowlist names any other setting, or has a line it can't read;
#   - SUPABASE_ANON_KEY is a `sb_secret_` key, a JWT whose role isn't `anon`, or anything else
#     that isn't a publishable key;
#   - the app holds a Google API key (AIza…) that isn't the allowlisted one, a Supabase secret key, a Mapbox secret token (sk.…),
#     a JWT whose role isn't `anon`, or a private key (a PEM `BEGIN … PRIVATE KEY` block, such as
#     a Sign in with Apple `.p8`, or any `.p8`/`.pem`/`.key` file), anywhere in the bundle.
set -eu

if [ $# -ne 2 ] || { [ "$1" != "--config" ] && [ "$1" != "--app" ]; }; then
    echo "usage: $0 --config Secrets.xcconfig | --app Waypoint.app" >&2
    exit 2
fi
[ -e "$2" ] || { echo "error: $2 not found" >&2; exit 2; }

# Deliberately not overridable (no environment variable, no argument): a build can't swap in a
# list of its own. Scripts/test-check-release-secrets.sh tests a copy of this script instead.
allowlist="$(dirname "$0")/allowed-client-keys.txt"

exec /usr/bin/env python3 -I - "$1" "$2" "$allowlist" <<'PY'
import base64, hashlib, json, os, plistlib, re, sys

mode, target, allowlist_path = sys.argv[1], sys.argv[2], sys.argv[3]
problems = []

# The only settings a restricted key may ship under. Nothing in the allowlist can add another.
GOOGLE_KEY_SETTING = 'GOOGLE_PLACES_API_KEY'
MTA_KEY_SETTING = 'MTA_BUS_TIME_API_KEY'
ALLOWED_NAMES = (GOOGLE_KEY_SETTING, MTA_KEY_SETTING)
ROUTE_SETTING = 'KOVA_SERVICE_ROUTE'

# name -> fingerprints of the restricted keys allowed in the app under that name.
ALLOWED = {}
if os.path.exists(allowlist_path):
    for number, line in enumerate(open(allowlist_path, encoding='utf-8'), 1):
        fields = line.split('#', 1)[0].split()
        if not fields:
            continue
        where = f'{os.path.basename(allowlist_path)}:{number}'
        if len(fields) != 2 or not re.fullmatch(r'sha256:[0-9a-f]{64}', fields[1]):
            problems.append(f'{where}: not a `<setting> sha256:<hex>` line')
        elif fields[0] not in ALLOWED_NAMES:
            problems.append(f'{where}: {fields[0]} may not be allowlisted (only {" and ".join(ALLOWED_NAMES)})')
        else:
            ALLOWED.setdefault(fields[0], set()).add(fields[1][7:])

def fingerprint(value):
    if isinstance(value, str):
        value = value.encode('utf-8')
    return hashlib.sha256(value).hexdigest()

def allowed(name, value):
    return name in ALLOWED_NAMES and bool(value) and fingerprint(value) in ALLOWED.get(name, ())

# Google keys anywhere in the bundle are fine only when they are the allowlisted Places key.
ALLOWED_GOOGLE = ALLOWED.get(GOOGLE_KEY_SETTING, set())

SERVER_KEY_NAME = re.compile(r'(_API_KEY$|SECRET|SERVICE_ROLE)', re.I)
GOOGLE_KEY = re.compile(rb'AIza[0-9A-Za-z_\-]{35}')
# Start at a literal dash so the regex can skip unrelated bytes. Consume only that dash
# so a second UUID starting inside the first one's last group is still checked.
UUID_DASH = re.compile(rb'-(?<=[0-9a-fA-F]{8}-)(?=(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12})')
CONDITIONS = r'(?:\s*\[[^\]]*\])+'
ASSIGNMENT = re.compile(r'^\s*([A-Za-z_][A-Za-z0-9_]*)(' + CONDITIONS + r')?\s*=\s*(.*?)\s*$')
SUPABASE_SECRET = re.compile(rb'sb_secret_[0-9A-Za-z_\-]{8,}')
MAPBOX_SECRET = re.compile(rb'\bsk\.eyJ[0-9A-Za-z_\-]{10,}')
JWT = re.compile(rb'eyJ[0-9A-Za-z_\-]{8,}\.eyJ[0-9A-Za-z_\-]{8,}\.[0-9A-Za-z_\-]{8,}')
PRIVATE_KEY = re.compile(rb'-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----')
# A PKCS#8 EC key's DER as base64 (what a .p8 holds between its PEM lines), in case the lines
# were stripped: the ASN.1 header of a P-256 private key.
P8_BODY = re.compile(rb'MIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQg')
PRIVATE_KEY_FILE = re.compile(r'\.(p8|pem|key|p12)$', re.I)

# Text stored as UTF-16, little and big endian (a binary plist keeps a string with an accent or an
# emoji in it that way). Long enough for the shortest key looked for.
# One pattern per byte order: a big-endian string's length byte can look like the start of a
# little-endian one, which would then take the string and lose its last character.
UTF16_TEXT = (re.compile(rb'(?:[\x20-\x7e]\x00){16,}'), re.compile(rb'(?:\x00[\x20-\x7e]){16,}'))
# Xcode follows `# include "x"` too. Whether it follows `#include"x"` may depend on its version, so that is read as well.
INCLUDE = re.compile(r'^\s*#\s*include(\?)?\s*"([^"]+)"')

def jwt_role(token):
    try:
        payload = token.split('.')[1]
        payload += '=' * (-len(payload) % 4)
        return json.loads(base64.urlsafe_b64decode(payload)).get('role')
    except Exception:
        return None

def unescape(value):
    # ci_post_clone.sh (and the README's instructions) break `//` with an empty expansion,
    # `/$()/`, so xcconfig doesn't read the rest as a comment. Xcode expands `$()` to nothing, so
    # the value checked is the one the app gets. A real reference (`$(OTHER)`) is left in, and
    # then counts as a value: it can't be shown to be public.
    return value.replace('$()', '').strip()

def plist_settings(data):
    try:
        plist = plistlib.loads(data)
    except Exception:
        return {}
    return plist if isinstance(plist, dict) else {}

def route_name(value):
    return unescape(value).lower() if isinstance(value, str) else ''

def service_route(settings):
    return route_name(settings.get(ROUTE_SETTING))

def config_lines(path, name, root, open_files=()):
    """(file name, line) for every line of a config, an `#include` replaced by the file it names, as
    Xcode does it: looked for beside the including file, then in the project's folder; `.xcconfig` may
    be left off; a file already being read isn't read again inside itself."""
    config_files[os.path.realpath(path)] = name
    # -sig: Xcode skips a byte order mark, which would otherwise hide what the first line says.
    with open(path, encoding='utf-8-sig') as f:
        lines = f.read().splitlines()
    for line in lines:
        m = INCLUDE.match(line)
        if not m:
            yield name, line
            continue
        optional, wanted = m.groups()
        found = next((p for folder in (os.path.dirname(path), root) for p in
                      (os.path.join(folder, wanted), os.path.join(folder, wanted + '.xcconfig')) if os.path.isfile(p)), None)
        if found is None:
            if not optional:
                problems.append(f'{name}: includes {wanted}, which isn\'t there to check')
        elif os.path.realpath(found) not in (*open_files, os.path.realpath(path)):
            yield from config_lines(found, wanted, root, (*open_files, os.path.realpath(path)))

def reject_proxy_key(where, name):
    problems.append(f'{where}: holds {name}, which a proxy build never uses; delete it')

def check_proxy_setting(name, value, where):
    if name in ALLOWED_NAMES and value and not value.startswith('YOUR_'):
        reject_proxy_key(where, name)

def check_anon_key(value, where):
    value = unescape(value)
    if not value or value.startswith('YOUR_'):
        return
    if value.startswith('sb_publishable_'):
        return
    if value.startswith('sb_secret_'):
        problems.append(f'{where}: SUPABASE_ANON_KEY is a Supabase secret key')
    elif value.count('.') == 2 and value.startswith('eyJ'):
        role = jwt_role(value)
        if role != 'anon':
            problems.append(f'{where}: SUPABASE_ANON_KEY is a JWT with role {role!r}, not anon')
    else:
        problems.append(f'{where}: SUPABASE_ANON_KEY is not a publishable key or anon JWT')

def check_settings(settings, where):
    for name, value in settings.items():
        base = name.partition('[')[0].strip()
        if not isinstance(value, str):
            if route == 'proxy' and base in ALLOWED_NAMES:
                reject_proxy_key(where, base)
            continue
        value = unescape(value)
        if name == 'SUPABASE_ANON_KEY':
            check_anon_key(value, where)
        elif route == 'proxy' and base in ALLOWED_NAMES:
            check_proxy_setting(base, value, where)
        elif allowed(name, value):
            continue
        elif SERVER_KEY_NAME.search(name) and value and not value.startswith('YOUR_'):
            problems.append(f'{where}: {name} has a value; server keys belong on the server')
        elif name == 'MAPBOX_ACCESS_TOKEN' and value.startswith('sk.'):
            problems.append(f'{where}: MAPBOX_ACCESS_TOKEN is a secret sk. token')

def scan_bytes(data, where):
    google_keys = GOOGLE_KEY.findall(data)
    if any(fingerprint(m) not in ALLOWED_GOOGLE for m in google_keys):
        problems.append(f'{where}: contains a Google API key (AIza…)')
    elif route == 'proxy' and google_keys:
        reject_proxy_key(where, GOOGLE_KEY_SETTING)
    if route == 'proxy' and ALLOWED.get(MTA_KEY_SETTING):
        candidates = {data[m.start()-8:m.start()+28] for m in UUID_DASH.finditer(data)}
        if any(allowed(MTA_KEY_SETTING, candidate) for candidate in candidates):
            reject_proxy_key(where, MTA_KEY_SETTING)
    if SUPABASE_SECRET.search(data):
        problems.append(f'{where}: contains a Supabase secret key (sb_secret_…)')
    if MAPBOX_SECRET.search(data):
        problems.append(f'{where}: contains a Mapbox secret token (sk.…)')
    if PRIVATE_KEY.search(data) or P8_BODY.search(data):
        problems.append(f'{where}: contains a private key (PEM / .p8)')
    for match in set(JWT.findall(data)):
        role = jwt_role(match.decode('ascii', 'ignore'))
        if role != 'anon':
            problems.append(f'{where}: contains a JWT with role {role!r}')

def scan_utf16(data, where):
    for pattern in UTF16_TEXT:
        for match in pattern.finditer(data):
            scan_bytes(match.group().replace(b'\x00', b''), where)

if mode == '--config':
    settings = {}
    settings_from = {}  # which file set each one
    extra_settings = []
    conditional_routes = []
    config_files = {}
    for where, line in config_lines(target, os.path.basename(target), os.path.dirname(target)):
        code, *comments = line.split('//')
        m = ASSIGNMENT.match(code)
        if m:
            name, conditions, value = m.groups()
            if not conditions:
                settings[name] = value
                settings_from[name] = where
            elif name == ROUTE_SETTING:
                conditional_routes.append((where, value))
            else:
                extra_settings.append((where, name, value))
        # Every part of a comment, however many slashes come before it.
        for comment in comments:
            m = ASSIGNMENT.match(comment.lstrip('/ \t'))
            if m:
                extra_settings.append((where, m.group(1), m.group(3)))
    host = unescape(settings.get('SUPABASE_URL', ''))
    key = unescape(settings.get('SUPABASE_ANON_KEY', ''))
    placeholder = re.compile(r'your[_-]|_here|placeholder|example[.]|changeme|replace[_-]?me', re.I)
    if not re.fullmatch(r'(https://)?[a-zA-Z0-9-]+(?:[.][a-zA-Z0-9-]+)+/?', host) or placeholder.search(host):
        problems.append('Required SUPABASE_URL is missing, invalid or a placeholder')
    token = unescape(settings.get('MAPBOX_ACCESS_TOKEN', ''))
    if not re.fullmatch(r'pk[.][A-Za-z0-9_-]+[.][A-Za-z0-9_-]+', token) or placeholder.search(token):
        problems.append('Required MAPBOX_ACCESS_TOKEN is missing, invalid or a placeholder')
    if not key or key == 'sb_publishable_' or placeholder.search(key):
        problems.append('Required SUPABASE_ANON_KEY is missing or a placeholder')
    # Same reading as GoogleProxy.route(info:): trimmed, case ignored, blank = direct when a
    # Google key is set. Anything the app would turn into the proxy without being told to fails.
    route = service_route(settings)
    # A condition may repeat the route, blank meaning direct, but not change it for some builds.
    for where, value in conditional_routes:
        if (route_name(value) or 'direct') != (route or 'direct'):
            problems.append(f'{where}: {ROUTE_SETTING} is conditionally set to another route than its unconditional one')
    if route == 'proxy':
        for where, name, value in extra_settings:
            check_proxy_setting(name, unescape(value), where)
    if route not in ('', 'direct', 'proxy'):
        problems.append(f'{ROUTE_SETTING} must be direct, proxy or blank (blank means direct)')
    elif route != 'proxy' and not allowed(GOOGLE_KEY_SETTING, unescape(settings.get(GOOGLE_KEY_SETTING, ''))):
        problems.append(f'{ROUTE_SETTING} is {route or "blank (direct)"} but {GOOGLE_KEY_SETTING} is missing, a '
                        'placeholder or not the allowlisted key: the app would fall back to Kova\'s proxy. '
                        f'Set the restricted key, or {ROUTE_SETTING} = proxy once the server has the routes')
    for name, value in settings.items():
        check_settings({name: value}, settings_from[name])
    for path, where in config_files.items():
        with open(path, 'rb') as f:
            raw = f.read()
        scan_bytes(raw, where)
        # A key split by an empty expansion (`AIza$()…`) is whole again once Xcode expands it.
        scan_bytes(raw.replace(b'$()', b''), where)
else:
    # Read the app's route before scanning any file, regardless of walk order.
    try:
        with open(os.path.join(target, 'Info.plist'), 'rb') as f:
            route = service_route(plist_settings(f.read()))
    except FileNotFoundError:
        route = ''
    files = 0
    for root, dirs, names in os.walk(target):
        for name in names:
            path = os.path.join(root, name)
            if os.path.islink(path):
                continue
            rel = os.path.relpath(path, target)
            files += 1
            if PRIVATE_KEY_FILE.search(name):
                problems.append(f'{rel}: a key file has no place in the app')
            with open(path, 'rb') as f:
                data = f.read()
            scan_bytes(data, rel)
            if route == 'proxy':
                scan_utf16(data, rel)
            if name == 'Info.plist':
                check_settings(plist_settings(data), rel)
    if files == 0:
        problems.append(f'{target}: no files to check')

if problems:
    print('error: secrets check failed:', file=sys.stderr)
    for p in sorted(set(problems)):
        print('  - ' + p, file=sys.stderr)
    sys.exit(1)
print(f'Secrets check passed ({mode[2:]}: {os.path.basename(target)})')
PY
