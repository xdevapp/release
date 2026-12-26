#!/usr/bin/env python3
"""Writes a build's "What to Test" in TestFlight.

    testflight-notes.py <bundle id> <version> <build> <notes file>

Run after the upload, with ASC_KEY_ID and ASC_ISSUER_ID in the environment and
the key at ~/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8, which is
where the upload itself reads it from.

An uploaded build is not in the API at once: App Store Connect takes a few
minutes to list it, so this waits for it. It writes every localisation the
build already has, because a tester reads the one in their own language, and
makes an en-US one when there is none.

Standard library and the system's openssl only: a runner has python3 and no
pip packages to count on. `--selftest` proves the token signing offline.
"""
import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com/v1"
# How long to wait for the build to be listed and to take the text.
WAIT_SECONDS = 20 * 60
# Apple's limit on the field.
MAX_NOTES = 4000


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def der_to_raw(der: bytes) -> bytes:
    """openssl's ECDSA signature (DER: SEQUENCE{INTEGER r, INTEGER s}) as r||s, 32 bytes each, which is what ES256 wants."""
    assert der[0] == 0x30, "not a DER signature"
    i = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    out = b""
    for _ in range(2):
        assert der[i] == 0x02, "not a DER signature"
        n = der[i + 1]
        out += der[i + 2 : i + 2 + n].lstrip(b"\0").rjust(32, b"\0")
        i += 2 + n
    return out


def make_token(key_path: str, key_id: str, issuer: str) -> str:
    now = int(time.time())
    head = b64url(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    body = b64url(json.dumps({"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    with tempfile.NamedTemporaryFile() as data:
        data.write(f"{head}.{body}".encode())
        data.flush()
        der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path, data.name],
                             capture_output=True, check=True).stdout
    return f"{head}.{body}.{b64url(der_to_raw(der))}"


class Refused(Exception):
    pass


def api(token: str, method: str, path: str, body=None):
    request = urllib.request.Request(
        API + path, method=method, data=json.dumps(body).encode() if body else None,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            raw = response.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as error:
        raise Refused(f"{method} {path}: HTTP {error.code}\n{error.read().decode(errors='replace')[:2000]}")
    except urllib.error.URLError as error:
        raise Refused(f"{method} {path}: {error.reason}")


def write_notes(token: str, bundle: str, version: str, build: str, notes: str) -> None:
    q = urllib.parse.quote
    # The identifier filter matches more than the exact id, so the match is checked here.
    apps = [app for app in api(token, "GET", f"/apps?filter[bundleId]={q(bundle)}&limit=200")["data"]
            if app["attributes"]["bundleId"] == bundle]
    if len(apps) != 1:
        raise Refused(f"{len(apps)} apps in App Store Connect have the bundle id {bundle}")
    found = api(token, "GET", f"/builds?filter[app]={apps[0]['id']}&filter[version]={q(build)}"
                              f"&filter[preReleaseVersion.version]={q(version)}&limit=1")["data"]
    if not found:
        raise Refused(f"build {version} ({build}) is not listed yet")
    build_id = found[0]["id"]
    existing = api(token, "GET", f"/builds/{build_id}/betaBuildLocalizations?limit=50")["data"]
    for localisation in existing:
        api(token, "PATCH", f"/betaBuildLocalizations/{localisation['id']}", {"data": {
            "type": "betaBuildLocalizations", "id": localisation["id"], "attributes": {"whatsNew": notes}}})
    if not existing:
        api(token, "POST", "/betaBuildLocalizations", {"data": {
            "type": "betaBuildLocalizations",
            "attributes": {"locale": "en-US", "whatsNew": notes},
            "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})


def selftest() -> None:
    with tempfile.TemporaryDirectory() as folder:
        key = f"{folder}/key.p8"
        subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", key],
                       capture_output=True, check=True)
        head, body, signature = make_token(key, "KID", "ISS").split(".")
        raw = base64.urlsafe_b64decode(signature + "==")
        assert len(raw) == 64, len(raw)

        def der_int(value: bytes) -> bytes:
            value = value.lstrip(b"\0") or b"\0"
            value = b"\0" + value if value[0] & 0x80 else value
            return b"\x02" + bytes([len(value)]) + value

        sequence = der_int(raw[:32]) + der_int(raw[32:])
        open(f"{folder}/sig", "wb").write(b"\x30" + bytes([len(sequence)]) + sequence)
        open(f"{folder}/data", "w").write(f"{head}.{body}")
        subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-out", f"{folder}/pub"], capture_output=True, check=True)
        verdict = subprocess.run(["openssl", "dgst", "-sha256", "-verify", f"{folder}/pub", "-signature",
                                  f"{folder}/sig", f"{folder}/data"], capture_output=True).stdout.decode()
    assert "Verified OK" in verdict, verdict
    print("selftest OK")


def main() -> None:
    if "--selftest" in sys.argv:
        return selftest()
    bundle, version, build, notes_path = sys.argv[1:5]
    notes = open(notes_path, encoding="utf-8").read().strip()
    if not notes:
        sys.exit(f"{notes_path} is empty, so there is nothing to tell testers")
    if len(notes) > MAX_NOTES:
        sys.exit(f"{notes_path} is {len(notes)} characters and TestFlight takes {MAX_NOTES}")
    key_id, issuer = os.environ["ASC_KEY_ID"], os.environ["ASC_ISSUER_ID"]
    key_path = os.path.expanduser(f"~/.appstoreconnect/private_keys/AuthKey_{key_id}.p8")
    deadline = time.time() + WAIT_SECONDS
    while True:
        try:
            # A new token each try: one lives fifteen minutes and the wait is twenty.
            write_notes(make_token(key_path, key_id, issuer), bundle, version, build, notes)
            print(f"TestFlight now says what to test in {version} ({build})")
            return
        except Refused as refusal:
            if time.time() >= deadline:
                sys.exit(f"the TestFlight notes for {version} ({build}) were not written:\n{refusal}")
            print(f"not yet: {str(refusal).splitlines()[0]}", flush=True)
            time.sleep(30)


if __name__ == "__main__":
    main()
