#!/usr/bin/env python3
"""Fail if a release APK or AAB carries a server credential.

    scripts/check_release_secrets.py app-release.apk [app-release.aab ...]
    scripts/check_release_secrets.py --self-test
    scripts/check_release_secrets.py --remove-on-failure app-release.apk   (as Gradle runs it)

Every entry of the archive (DEX, resources.arsc, binary XML, assets, nested archives) is scanned
for Google API keys (`AIza...`, which is also the shape of Gemini keys), Supabase secret and
service_role keys, and Mapbox secret tokens, as ASCII and as UTF-16 (binary XML keeps strings
that way). The one Google key allowed is the Maps SDK key, and only as the value of
<meta-data android:name="com.google.android.geo.API_KEY"> in the app's own manifest (an APK's
root AndroidManifest.xml, an AAB's base/manifest/AndroidManifest.xml), which is parsed; anywhere
else, or a manifest it cannot read, is reported. The key is the one Gradle used: passed by the
build as KOVA_SCAN_MAPS_KEY, else MAPS_API_KEY from android/local.properties, then from the
environment. Matches are reported masked, and by kind of entry: no key, archive or entry name is
printed. Gradle runs this after every task that writes a release APK or AAB, and before
installRelease (:app:scan*ReleaseSecrets; see docs/security-hardening.md), and deletes an archive
that fails it.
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


def read_properties(path):
    """A java.util.Properties file as Gradle reads local.properties: `key=value`, `key: value` or
    `key value`, comments with # or !, surrounding whitespace dropped."""
    out = {}
    try:
        with open(path, encoding="latin-1") as f:
            for line in f:
                line = line.lstrip()
                if not line or line[0] in "#!":
                    continue
                m = re.match(r"([^=:\s]+)\s*[=:\s]\s*(.*)$", line.rstrip("\r\n"))
                if m and m.group(1) not in out:
                    out[m.group(1)] = m.group(2)
    except OSError:
        pass
    return out


def allowed_maps_key(props_path=None, env=None):
    """The Maps SDK key the build put in the manifest. From Gradle itself when it runs this check
    (KOVA_SCAN_MAPS_KEY); otherwise resolved as app/build.gradle.kts does: local.properties
    first, then the environment, trimmed."""
    env = os.environ if env is None else env
    if "KOVA_SCAN_MAPS_KEY" in env:
        return env["KOVA_SCAN_MAPS_KEY"].strip()
    props_path = props_path or os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "local.properties")
    props = read_properties(props_path)
    value = props["MAPS_API_KEY"] if "MAPS_API_KEY" in props else env.get("MAPS_API_KEY", "")
    return value.strip()


# MARK: - The one place the Maps key may be: <meta-data android:name="com.google.android.geo.API_KEY" android:value="KEY"/>

MAPS_FIELD = "com.google.android.geo.API_KEY"
# APK: the manifest at the archive's root. AAB: the base module's manifest.
MANIFESTS = {"AndroidManifest.xml", "base/manifest/AndroidManifest.xml"}


def _axml_elements(data):
    """Binary XML (an APK's manifest) as [(element, {attribute: value})], and the strings a text
    node or an unexpected place holds. Raises ValueError on anything it does not understand."""
    import struct
    if len(data) < 8 or struct.unpack_from("<HHI", data, 0)[0] != 0x0003:
        raise ValueError("not binary XML")
    pool, elements, loose = [], [], []
    off = struct.unpack_from("<H", data, 2)[0]
    while off + 8 <= len(data):
        ctype, hsize, csize = struct.unpack_from("<HHI", data, off)
        if csize < 8 or off + csize > len(data):
            raise ValueError("bad chunk")
        if ctype == 0x0001:
            count, _styles, flags, strings_start, _ = struct.unpack_from("<IIIII", data, off + 8)
            utf8 = flags & 0x100
            for i in range(count):
                at = off + strings_start + struct.unpack_from("<I", data, off + hsize + 4 * i)[0]
                if utf8:
                    n = data[at]; at += 2 if n & 0x80 else 1
                    n = data[at]
                    if n & 0x80:
                        n = ((n & 0x7F) << 8) | data[at + 1]; at += 2
                    else:
                        at += 1
                    pool.append(data[at:at + n].decode("utf-8"))
                else:
                    n = struct.unpack_from("<H", data, at)[0]; at += 2
                    if n & 0x8000:
                        n = ((n & 0x7FFF) << 16) | struct.unpack_from("<H", data, at)[0]; at += 2
                    pool.append(data[at:at + 2 * n].decode("utf-16-le"))
        elif ctype == 0x0102:
            ext = off + hsize
            _ns, name, astart, asize, acount = struct.unpack_from("<IIHHH", data, ext)
            attrs, values = {}, []
            for i in range(acount):
                a = ext + astart + i * asize
                _ans, aname, raw, _sz, _r, dtype, adata = struct.unpack_from("<IIIHBBI", data, a)
                key = pool[aname] if aname < len(pool) else ""
                for idx in {raw, adata if dtype == 0x03 else 0xFFFFFFFF}:
                    if idx != 0xFFFFFFFF:
                        values.append((key, pool[idx]))
                attrs[key] = pool[raw] if raw != 0xFFFFFFFF else (pool[adata] if dtype == 0x03 else None)
            elements.append((pool[name], attrs, values))
        elif ctype == 0x0104:
            idx = struct.unpack_from("<I", data, off + hsize)[0]
            loose.append(pool[idx] if idx < len(pool) else "")
        off += csize
    return pool, elements, loose


def _proto_fields(buf):
    """One protobuf message as [(field number, wire type, value)]."""
    out, i = [], 0
    def varint():
        nonlocal i
        shift = result = 0
        while True:
            b = buf[i]; i += 1
            result |= (b & 0x7F) << shift
            if not b & 0x80:
                return result
            shift += 7
            if shift > 63:
                raise ValueError("varint")
    while i < len(buf):
        tag = varint(); field, wire = tag >> 3, tag & 7
        if wire == 0:
            out.append((field, 0, varint()))
        elif wire == 2:
            n = varint()
            if i + n > len(buf):
                raise ValueError("length")
            out.append((field, 2, buf[i:i + n])); i += n
        elif wire == 1:
            out.append((field, 1, buf[i:i + 8])); i += 8
        elif wire == 5:
            out.append((field, 5, buf[i:i + 4])); i += 4
        else:
            raise ValueError("wire type")
    return out


def _proto_elements(data):
    """An AAB manifest (aapt2's XmlNode protobuf) as [(element, {attribute: value}, attribute bytes)]
    and the text nodes."""
    elements, texts = [], []
    def node(buf):
        for f, w, v in _proto_fields(buf):
            if f == 1 and w == 2:
                element(v)
            elif f == 2 and w == 2:
                texts.append(v)
    def element(buf):
        name, attrs, raw = "", {}, []
        for f, w, v in _proto_fields(buf):
            if f == 3 and w == 2:
                name = v.decode("utf-8")
            elif f == 4 and w == 2:
                aname, avalue = "", ""
                for af, aw, av in _proto_fields(v):
                    if af == 2 and aw == 2:
                        aname = av.decode("utf-8")
                    elif af == 3 and aw == 2:
                        avalue = av.decode("utf-8")
                attrs[aname] = avalue
                raw.append((aname, v))
            elif f == 5 and w == 2:
                node(v)
        elements.append((name, attrs, raw))
    node(data)
    return elements, texts


def maps_key_only_in_its_field(data, key):
    """True when [key] appears in this manifest only as the value of the one Maps meta-data
    element. Anything not understood, or any other mention, is False: the key is then reported."""
    if not key:
        return False
    try:
        if data[:2] == b"\x03\x00":
            pool, elements, loose = _axml_elements(data)
            holders = [i for i, s in enumerate(pool) if key in s]
            if len(holders) != 1 or pool[holders[0]] != key or any(key in s for s in loose):
                return False
            fields = 0
            for name, attrs, values in elements:
                for aname, v in values:
                    if key in v:
                        if name == "meta-data" and aname == "value" and attrs.get("name") == MAPS_FIELD:
                            fields += 1
                        else:
                            return False
            # The pool holds the string once; its bytes appear once in the file.
            raw = data.count(key.encode("utf-16-le")) + data.count(key.encode("utf-8"))
            return fields == 1 and raw == 1
        elements, texts = _proto_elements(data)
        if any(key.encode() in t for t in texts):
            return False
        inside, fields = 0, 0
        for name, attrs, raw in elements:
            for aname, abytes in raw:
                n = abytes.count(key.encode())
                if not n:
                    continue
                if name == "meta-data" and aname == "value" and attrs.get("name") == MAPS_FIELD and attrs.get("value") == key:
                    fields += 1; inside += n
                else:
                    return False
        return fields == 1 and inside == data.count(key.encode())
    except Exception:
        return False  # not understood: the key is reported


def kind(entry):
    """What an entry is, without its name: the report never names archives or entries."""
    base = entry.rsplit("/", 1)[-1]
    if base == "AndroidManifest.xml":
        return "manifest"
    if base.endswith(".dex"):
        return "dex"
    if base == "resources.arsc" or base.endswith(".pb"):
        return "resource table"
    if entry.startswith(("assets/", "base/assets/")):
        return "asset"
    if entry.startswith(("res/", "base/res/")):
        return "resource"
    if base.endswith(".so"):
        return "native library"
    return "other"


def scan_bytes(data, entry, maps_key, findings, archive):
    exempt = entry in MANIFESTS and maps_key_only_in_its_field(data, maps_key)
    for name, regex, wide in COMPILED:
        for m in regex.finditer(data):
            raw = m.group(0)
            value = raw.decode("utf-16-le" if wide else "ascii", errors="replace")
            if name == "jwt" and not is_service_role(value):
                continue  # the anon key is a JWT and belongs in the app
            if name == "google-api-key" and exempt and value == maps_key:
                continue  # the Maps SDK key, in the one field the SDK reads
            findings.append((archive, entry, name, mask(value)))


def scan_archive(data, archive, maps_key, findings, depth=0):
    with zipfile.ZipFile(io.BytesIO(data)) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            content = z.read(info)
            if depth < 2 and content[:4] == b"PK\x03\x04":
                try:
                    # A nested archive (an .apks set's APKs): its manifest is at its own root.
                    scan_archive(content, archive, maps_key, findings, depth + 1)
                    continue
                except zipfile.BadZipFile:
                    pass
            scan_bytes(content, info.filename, maps_key, findings, archive)


def check(paths, maps_key):
    findings = []
    for n, path in enumerate(paths, 1):
        with open(path, "rb") as f:
            scan_archive(f.read(), n, maps_key, findings)
    return findings


def report(findings):
    """Lines that name what was found and roughly where, never an archive's or entry's name."""
    lines = []
    for archive, entry, name, masked in findings:
        lines.append(f"SECRET {name} in archive #{archive}, a {kind(entry.rsplit('!', 1)[-1])} entry: {masked}")
    return lines


def _varint(n):
    out = b""
    while True:
        b = n & 0x7F; n >>= 7
        out += bytes([b | (0x80 if n else 0)])
        if not n:
            return out


def _pb(field, payload):
    return _varint(field << 3 | 2) + _varint(len(payload)) + payload


def proto_manifest(elements, texts=()):
    """An AAB-style manifest: <manifest><application>{elements}</application></manifest>."""
    def elem(name, attrs, children=b""):
        return _pb(3, name.encode()) + b"".join(_pb(4, _pb(2, a.encode()) + _pb(3, v.encode())) for a, v in attrs) + children
    kids = b"".join(_pb(5, _pb(1, elem(n, a))) for n, a in elements) + b"".join(_pb(5, _pb(2, t.encode())) for t in texts)
    app = elem("application", [], kids)
    return _pb(1, elem("manifest", [("package", "com.kovamaps.android")], _pb(5, _pb(1, app))))


def binary_manifest(elements, texts=()):
    """An APK-style binary XML manifest with [(element, [(attribute, value)])] and text nodes."""
    import struct
    strings = []
    def idx(v):
        if v not in strings:
            strings.append(v)
        return strings.index(v)
    chunks = []
    for name, attrs in [("manifest", [("package", "com.kovamaps.android")])] + list(elements):
        n = idx(name)
        body = b"".join(struct.pack("<IIIHBBI", 0xFFFFFFFF, idx(a), idx(v), 8, 0, 0x03, idx(v)) for a, v in attrs)
        rest = struct.pack("<II", 1, 0xFFFFFFFF) + struct.pack("<IIHHHHHH", 0xFFFFFFFF, n, 20, 20, len(attrs), 0, 0, 0) + body
        chunks.append(struct.pack("<HHI", 0x0102, 16, 8 + len(rest)) + rest)
    for t in texts:
        rest = struct.pack("<II", 1, 0xFFFFFFFF) + struct.pack("<I", idx(t)) + struct.pack("<HBBI", 8, 0, 0x03, 0)
        chunks.append(struct.pack("<HHI", 0x0104, 16, 8 + len(rest)) + rest)
    sdata, offs = b"", []
    for v in strings:
        offs.append(len(sdata)); sdata += struct.pack("<H", len(v)) + v.encode("utf-16-le") + b"\0\0"
    while len(sdata) % 4:
        sdata += b"\0"
    pool = struct.pack("<HHIIIIII", 0x0001, 28, 0, len(strings), 0, 0, 28 + 4 * len(strings), 0) + b"".join(struct.pack("<I", o) for o in offs) + sdata
    pool = pool[:4] + struct.pack("<I", len(pool)) + pool[8:]
    body = pool + b"".join(chunks)
    return struct.pack("<HHI", 0x0003, 8, 8 + len(body)) + body


def self_test():
    import tempfile
    maps = "AIza" + "M" * 35
    leaked = "AIza" + "L" * 35
    jwt_part = lambda claims: base64.urlsafe_b64encode(json.dumps(claims).encode()).decode().rstrip("=")
    anon = "eyJhbGciOiJIUzI1NiJ9." + jwt_part({"role": "anon", "iss": "supabase"}) + ".signature12"
    service = "eyJhbGciOiJIUzI1NiJ9." + jwt_part({"role": "service_role", "iss": "supabase"}) + ".signature12"
    field = ("meta-data", [("name", MAPS_FIELD), ("value", maps)])

    def apk(entries):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            for name, content in entries.items():
                z.writestr(name, content)
        return buf.getvalue()

    def run(entries):
        findings = []
        scan_archive(apk(entries), 1, maps, findings)
        return [(e, n) for _, e, n, _ in findings]

    clean = {"AndroidManifest.xml": binary_manifest([field]), "classes.dex": b"x" + anon.encode() + b"pk.eyJ1Ijoia292YSJ9.abc"}
    assert run(clean) == [], run(clean)
    assert run({"base/manifest/AndroidManifest.xml": proto_manifest([field])}) == [], "the AAB's manifest"
    # The Maps key anywhere but that one field.
    assert run({"classes2.dex": maps.encode()}) == [("classes2.dex", "google-api-key")], "outside the manifest"
    assert run({"assets/AndroidManifest.xml": binary_manifest([field])}) == [("assets/AndroidManifest.xml", "google-api-key")], "a manifest that is not the app's"
    other = ("meta-data", [("name", "com.example.SOME_KEY"), ("value", maps)])
    assert run({"AndroidManifest.xml": binary_manifest([other])}) == [("AndroidManifest.xml", "google-api-key")], "another meta-data field"
    twice = binary_manifest([field, ("activity", [("label", maps)])])
    assert run({"AndroidManifest.xml": twice}) == [("AndroidManifest.xml", "google-api-key")], "also in another attribute"
    assert run({"AndroidManifest.xml": binary_manifest([field], texts=[maps])}) != [], "also as text"
    assert run({"base/manifest/AndroidManifest.xml": proto_manifest([field, other])}) != [], "AAB: another field too"
    assert run({"base/manifest/AndroidManifest.xml": proto_manifest([field], texts=[maps])}) != [], "AAB: also as text"
    assert run({"AndroidManifest.xml": b"\x03\x00garbage" + maps.encode("utf-16-le")}) != [], "not understood: reported"
    assert run({"AndroidManifest.xml": binary_manifest([("meta-data", [("name", MAPS_FIELD), ("value", leaked)])])}) == [("AndroidManifest.xml", "google-api-key")]
    # Other credentials, wherever they are.
    assert run({"resources.arsc": b"\x00" + leaked.encode("utf-16-le")}) == [("resources.arsc", "google-api-key")]
    assert run({"base/dex/classes.dex": b"sb_secret_abcdefghijkl"}) == [("base/dex/classes.dex", "supabase-secret-key")]
    assert run({"classes.dex": service.encode()}) == [("classes.dex", "jwt")]
    assert run({"classes.dex": b"sk.eyJ1Ijoia292YSJ9.abcdefghijkl"}) == [("classes.dex", "mapbox-secret-token")]
    nested = apk({"AndroidManifest.xml": binary_manifest([field]), "classes.dex": leaked.encode()})
    assert run({"splits/base-master.apk": nested}) == [("classes.dex", "google-api-key")], "a nested APK, its own manifest allowed"
    # The report masks the key and names no archive or entry.
    findings = []
    scan_archive(apk({"secret-place/classes.dex": leaked.encode()}), 1, maps, findings)
    lines = report(findings)
    assert lines == ["SECRET google-api-key in archive #1, a dex entry: AIzaLL…(39 chars)"], lines
    assert all(leaked not in l and "secret-place" not in l for l in lines)
    # The key is the one Gradle uses: KOVA_SCAN_MAPS_KEY from the build, else local.properties, then the environment.
    with tempfile.TemporaryDirectory() as d:
        props = os.path.join(d, "local.properties")
        with open(props, "w") as f:
            f.write("# keys\nMAPS_API_KEY = " + maps + "  \n")
        assert allowed_maps_key(props, {"MAPS_API_KEY": leaked}) == maps, "local.properties wins, as in Gradle"
        assert allowed_maps_key(os.path.join(d, "none"), {"MAPS_API_KEY": " " + leaked + " "}) == leaked
        assert allowed_maps_key(props, {"KOVA_SCAN_MAPS_KEY": leaked}) == leaked
    assert mask(leaked) == "AIzaLL…(39 chars)" and leaked not in mask(leaked)
    print("check_release_secrets self-test: ok")


def main(argv):
    if argv[1:] == ["--self-test"]:
        self_test()
        return 0
    args = argv[1:]
    remove = "--remove-on-failure" in args
    paths = [a for a in args if a != "--remove-on-failure"]
    if not paths:
        print(__doc__)
        return 2
    verified = False
    try:
        missing = [n for n, p in enumerate(paths, 1) if not os.path.isfile(p)]
        if missing:
            print(f"Archive(s) #{', #'.join(map(str, missing))} not found: nothing was checked.")
            return 2
        findings = check(paths, allowed_maps_key())
        for line in report(findings):
            print(line)
        if findings:
            print(f"{len(findings)} credential(s) found; this build must not ship. See docs/security-hardening.md (B1).")
            return 1
        verified = True
        print(f"No server credentials in {len(paths)} archive(s).")
        return 0
    except Exception as error:
        # The exception text can contain archive contents or local paths.
        print(f"Release archive scan failed ({type(error).__name__}).", file=sys.stderr)
        return 2
    finally:
        if remove and not verified:
            for n, path in enumerate(paths, 1):
                try:
                    os.unlink(path)
                except FileNotFoundError:
                    pass
                except OSError:
                    print(f"Could not delete unverified archive #{n}.", file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
