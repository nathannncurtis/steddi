"""App Store Connect steps for a TestFlight build: `profiles` and `wait <build number>`."""
import base64
import os
import pathlib
import plistlib
import sys
import time

import jwt
import requests

API = "https://api.appstoreconnect.apple.com/v1"
APP = "to.nathancurtis.steddi"
BUNDLES = [APP, APP + ".widget", APP + ".live-activity"]


def call(method, path, **kwargs):
    now = int(time.time())
    claims = {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}
    token = jwt.encode(claims, os.environ["ASC_KEY_P8"], algorithm="ES256", headers={"kid": os.environ["ASC_KEY_ID"]})
    r = requests.request(method, API + path, headers={"Authorization": "Bearer " + token}, timeout=60, **kwargs)
    if r.status_code >= 300:
        sys.exit(f"{method} {path}: {r.status_code} {r.text}")
    return r.json() if r.text else None


def create_profile(name, bundle):
    ids = call("GET", "/bundleIds", params={"filter[identifier]": bundle, "limit": 200})["data"]
    match = [b["id"] for b in ids if b["attributes"]["identifier"] == bundle]
    if not match:
        sys.exit(f"{bundle} is not registered with Apple.")
    return call("POST", "/profiles", json={"data": {
        "type": "profiles",
        "attributes": {"name": name, "profileType": "IOS_APP_STORE"},
        "relationships": {
            "bundleId": {"data": {"type": "bundleIds", "id": match[0]}},
            "certificates": {"data": [{"type": "certificates", "id": os.environ["IOS_DIST_CERT_ID"]}]},
        },
    }})["data"]


def profiles():
    folder = pathlib.Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles"
    folder.mkdir(parents=True, exist_ok=True)
    names = {}
    for bundle in BUNDLES:
        name = f"Steddi App Store {bundle}"
        profile = None
        for found in call("GET", "/profiles", params={"filter[name]": name, "limit": 200})["data"]:
            if found["attributes"]["name"] != name:
                continue
            if found["attributes"]["profileState"] == "ACTIVE":
                profile = found
            else:
                call("DELETE", f"/profiles/{found['id']}")
        profile = profile or create_profile(name, bundle)
        path = folder / f"{profile['attributes']['uuid']}.mobileprovision"
        path.write_bytes(base64.b64decode(profile["attributes"]["profileContent"]))
        names[bundle] = name
        print(name, profile["attributes"]["expirationDate"])
    with open("ExportOptions.plist", "wb") as f:
        plistlib.dump({
            "method": "app-store-connect",
            "destination": "export",
            "signingStyle": "manual",
            "signingCertificate": "Apple Distribution",
            "teamID": "Z46423B3U9",
            "provisioningProfiles": names,
            "manageAppVersionAndBuildNumber": False,
        }, f)


def wait(number):
    app = [a["id"] for a in call("GET", "/apps", params={"filter[bundleId]": APP})["data"]
           if a["attributes"]["bundleId"] == APP][0]
    deadline = time.time() + 1800
    while time.time() < deadline:
        for build in call("GET", "/builds", params={"filter[app]": app, "filter[version]": number})["data"]:
            state = build["attributes"]["processingState"]
            if state == "VALID":
                print("Ready in TestFlight.")
                return
            if state in ("FAILED", "INVALID"):
                sys.exit(f"Apple rejected the build: {state}")
        time.sleep(30)
    sys.exit("Apple did not finish processing the build in 30 minutes.")


if __name__ == "__main__":
    if sys.argv[1] == "profiles":
        profiles()
    else:
        wait(sys.argv[2])
