#!/usr/bin/env python3
"""Fail if a release APK or AAB carries a server credential.

    scripts/check_release_secrets.py app-release.apk [app-release.aab ...]
    scripts/check_release_secrets.py --self-test

Every entry of the archive (DEX, resources.arsc, binary XML, assets, nested archives) is scanned
for Google API keys (`AIza...`, which is also the shape of Gemini keys), Supabase secret and
service_role keys, and Mapbox secret tokens, as ASCII and as UTF-16 (binary XML keeps strings
that way). The one Google key allowed is the Maps SDK key (MAPS_API_KEY from the environment or
android/local.properties), and only in AndroidManifest.xml, where the Maps SDK reads it. Matches
are reported masked; a key is never printed.
"""
import base64
import io
import json
import os
import re
import sys
import zipfile

GOOGLE = r"AIza[0-9A-Za-z_\-]{35}"
SUPABASE_SECRET = r"sb_secret_[0-9A-Za-z_\-]{10,}"
MAPBOX_SECRET = r"sk\.eyJ[0-9A-Za-z_\-]{10,}\.[0-9A-Za-z_\-]{10,}"
JWT = r"eyJ[0-9A-Za-z_\-]{8,}\.(eyJ[0-9A-Za-z_\-]{8,})\.[0-9A-Za-z_\-]{8,}"
PATTERNS = {"google-api-key": GOOGLE, "supabase-secret-key": SUPABASE_SECRET, "mapbox-secret-token": MAPBOX_SECRET, "jwt": JWT}


def utf16(pattern):
    """The same pattern over UTF-16LE text: every character followed by a NUL byte."""
    out, i = [], 0
    while i < len(pattern):
        c = pattern[i]
        if c == "\\" and pattern[i + 1] == ".":
            out.append(r"\.\x00"); i += 2; continue
        if c == "[":
            j = pattern.index("]", i)
            out.append("(?:" + pattern[i:j + 1] + r"\x00)"); i = j + 1; continue
        if c in "{(":
            j = pattern.index("}" if c == "{" else ")", i)
            if c == "(":
                out.append("(" + utf16(pattern[i + 1:j]) + ")")
            else:
                out.append(pattern[i:j + 1])
            i = j + 1; continue
        out.append(re.escape(c) + r"\x00"); i += 1
    return "".join(out)


COMPILED = [(name, re.compile(p.encode()), False) for name, p in PATTERNS.items()] + \
           [(name, re.compile(utf16(p).encode()), True) for name, p in PATTERNS.items()]


def mask(value):
    return value[:6] + "…(" + str(len(value)) + " chars)"


def is_service_role(token):
    try:
        payload = token.split(".")[1]
        claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        return claims.get("role") == "service_role"
    except Exception:
        return False


def allowed_maps_key():
    key = os.environ.get("MAPS_API_KEY", "").strip()
    if key:
        return key
    props = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "local.properties")
    try:
        with open(props, encoding="utf-8") as f:
            for line in f:
                if line.startswith("MAPS_API_KEY="):
                    return line.split("=", 1)[1].strip()
    except OSError:
        pass
    return ""


def scan_bytes(data, where, maps_key, findings):
    manifest = where.endswith("AndroidManifest.xml")
    for name, regex, wide in COMPILED:
        for m in regex.finditer(data):
            raw = m.group(0)
            value = raw.decode("utf-16-le" if wide else "ascii", errors="replace")
            if name == "jwt" and not is_service_role(value):
                continue  # the anon key is a JWT and belongs in the app
            if name == "google-api-key" and manifest and maps_key and value == maps_key:
                continue  # the Maps SDK key, where the SDK reads it
            findings.append((where, name, mask(value)))


def scan_archive(data, label, maps_key, findings, depth=0):
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            content = z.read(info)
            where = f"{label}!{info.filename}"
            if depth < 2 and content[:4] == b"PK\x03\x04":
                try:
                    scan_archive(content, where, maps_key, findings, depth + 1)
                    continue
                except zipfile.BadZipFile:
                    pass
            scan_bytes(content, where, maps_key, findings)


def check(paths, maps_key):
    findings = []
    for path in paths:
        with open(path, "rb") as f:
            scan_archive(f.read(), os.path.basename(path), maps_key, findings)
    return findings


def self_test():
    maps = "AIza" + "M" * 35
    leaked = "AIza" + "L" * 35
    jwt_part = lambda claims: base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    anon = "eyJhbGciOiJIUzI1NiJ9." + jwt_part({"role": "anon", "iss": "supabase"}) + ".signature12"
    service = "eyJhbGciOiJIUzI1NiJ9." + jwt_part({"role": "service_role", "iss": "supabase"}) + ".signature12"

    def apk(entries):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            for name, content in entries.items():
                z.writestr(name, content)
        return buf.getvalue()

    def run(entries):
        findings = []
        scan_archive(apk(entries), "t.apk", maps, findings)
        return [(w.split("!", 1)[1], n) for w, n, _ in findings]

    clean = {"AndroidManifest.xml": maps.encode("utf-16-le"), "classes.dex": b"x" + anon.encode() + b"pk.eyJ1Ijoia292YSJ9.abc"}
    assert run(clean) == [], run(clean)
    assert run({"classes.dex": leaked.encode()}) == [("classes.dex", "google-api-key")]
    assert run({"classes2.dex": maps.encode()}) == [("classes2.dex", "google-api-key")], "the Maps key outside the manifest"
    assert run({"AndroidManifest.xml": leaked.encode("utf-16-le")}) == [("AndroidManifest.xml", "google-api-key")]
    assert run({"resources.arsc": b"\x00" + leaked.encode("utf-16-le")}) == [("resources.arsc", "google-api-key")]
    assert run({"base/dex/classes.dex": b"sb_secret_abcdefghijkl"}) == [("base/dex/classes.dex", "supabase-secret-key")]
    assert run({"classes.dex": service.encode()}) == [("classes.dex", "jwt")]
    assert run({"classes.dex": b"sk.eyJ1Ijoia292YSJ9.abcdefghijkl"}) == [("classes.dex", "mapbox-secret-token")]
    nested = apk({"classes.dex": leaked.encode()})
    assert run({"base.apk": nested}) == [("base.apk!classes.dex", "google-api-key")]
    assert mask(leaked) == "AIzaLL…(39 chars)" and leaked not in mask(leaked)
    print("check_release_secrets self-test: ok")


def main(argv):
    if argv[1:] == ["--self-test"]:
        self_test()
        return 0
    paths = argv[1:]
    if not paths:
        print(__doc__)
        return 2
    maps_key = allowed_maps_key()
    findings = check(paths, maps_key)
    for where, name, masked in findings:
        print(f"SECRET {name} in {where}: {masked}")
    if findings:
        print(f"{len(findings)} credential(s) found; this build must not ship. See docs/security-hardening.md (B1).")
        return 1
    print(f"No server credentials in {', '.join(os.path.basename(p) for p in paths)}.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
