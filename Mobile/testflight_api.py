"""Internal TidalDrift distribution. Requires macOS, Xcode and Python 3.9+."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, build_opener, HTTPRedirectHandler

ROOT = Path(__file__).resolve().parent
APP = "6849107274"
GROUP = "f4e8ea43-8ec8-420a-b1e5-693fa58eed53"
ISSUER = "69a6de83-8baa-47e3-e053-5b8c7c11a4d1"
BUNDLE = "com.goldbergconsulting.tidaldrift.mobile"
BASE = "https://api.appstoreconnect.apple.com/v1/"
KEYS = Path.home() / ".appstoreconnect" / "tidaldrift"


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


class Apple:
    def __init__(self):
        keys = list(KEYS.glob("AuthKey_*.p8"))
        if len(keys) != 1:
            raise RuntimeError(f"Expected one AuthKey_<ID>.p8 in {KEYS}")
        self.key = keys[0]
        if not re.fullmatch(r"AuthKey_[A-Z0-9]{10}\.p8", self.key.name):
            raise RuntimeError("Unexpected Apple key filename")
        if self.key.is_symlink() or not self.key.is_file() or self.key.stat().st_mode & 0o077:
            raise RuntimeError("Use a private regular file with mode 600")
        self.kid = self.key.stem.split("_")[1]
        self.auth = ["-allowProvisioningUpdates", "-authenticationKeyPath", str(self.key),
                     "-authenticationKeyID", self.kid, "-authenticationKeyIssuerID", ISSUER]
        self.refresh = 0
        self.http = build_opener(NoRedirect())

    def call(self, path, query=None, body=None):
        if time.monotonic() >= self.refresh:
            self.token = subprocess.check_output(
                ["xcrun", "swift", "-module-cache-path", str(ROOT / "dist" / "ModuleCache"), str(ROOT / "TestFlightToken.swift"), str(self.key), self.kid, ISSUER],
                text=True).strip()
            self.refresh = time.monotonic() + 480
        url = path if path.startswith(BASE) else BASE + path
        if query:
            url += "?" + urlencode(query)
        req = Request(url, data=json.dumps(body).encode() if body else None,
                      headers={"Authorization": "Bearer " + self.token, "Content-Type": "application/json"})
        for attempt in range(4):
            try:
                with self.http.open(req, timeout=45) as response:
                    return json.loads(response.read() or b"{}")
            except HTTPError as err:
                if body or attempt == 3 or err.code not in (429, 500, 502, 503, 504):
                    raise RuntimeError(f"Apple HTTP {err.code} on {path.split('?')[0]}") from None
                time.sleep(2 ** (attempt + 2))

    def rows(self, path, query=None):
        while path:
            page = self.call(path, query)
            yield from page["data"]
            path = page.get("links", {}).get("next")
            if path and not path.startswith(BASE):
                raise RuntimeError("Unexpected Apple pagination URL")
            query = None


def preflight(api):
    if api.call(f"apps/{APP}")["data"]["attributes"]["bundleId"] != BUNDLE:
        raise RuntimeError("Wrong app")
    group = next((g for g in api.rows(f"apps/{APP}/betaGroups") if g["id"] == GROUP), None)
    if not group or group["attributes"]["name"] != "Eli" or not group["attributes"]["isInternalGroup"]:
        raise RuntimeError("Expected the private Eli group")
    print("Verified TidalDrift and internal group Eli.", flush=True)


def builds(api, version, number=None):
    query = {"filter[app]": APP, "filter[preReleaseVersion.platform]": "IOS",
             "filter[preReleaseVersion.version]": version, "limit": 200}
    if number:
        query["filter[version]"] = str(number)
    return api.rows("builds", query)


def distribute(api, version, number, read_only=False):
    end = time.monotonic() + 1800
    requested = False
    while time.monotonic() < end:
        build = next(builds(api, version, number), None)
        state = "Waiting for upload"
        if build:
            attrs = build["attributes"]
            state = attrs["processingState"]
            if attrs["version"] != str(number) or attrs["expired"] or state in ("FAILED", "INVALID"):
                raise RuntimeError(f"Unusable build {number} ({state})")
            if state == "VALID":
                bid = build["id"]
                detail = api.call(f"builds/{bid}/buildBetaDetail")["data"]["attributes"]
                state = detail["internalBuildState"]
                assigned = any(b["id"] == bid for b in api.rows(f"betaGroups/{GROUP}/relationships/builds"))
                print(f"{version} ({number}) {state}, Eli assigned = {assigned}", flush=True)
                if assigned and state == "IN_BETA_TESTING":
                    return
                if read_only or state in ("MISSING_EXPORT_COMPLIANCE", "EXPIRED", "PROCESSING_EXCEPTION"):
                    raise RuntimeError("Build is not testing in Eli. Check App Store Connect.")
                if not assigned and not requested and state in ("READY_FOR_BETA_TESTING", "IN_BETA_TESTING"):
                    api.call(f"betaGroups/{GROUP}/relationships/builds",
                             body={"data": [{"type": "builds", "id": bid}]})
                    requested = True
        if read_only:
            raise RuntimeError(state)
        print(f"Waiting for Apple ({state})", flush=True)
        time.sleep(20)
    raise RuntimeError(f"Timed out. Resume with ./testflight.sh resume {number}")


def release(api, version, number):
    with tempfile.TemporaryDirectory(dir=ROOT / "dist") as tmp:
        work = Path(tmp)
        options = plistlib.loads((ROOT / "TestFlight.plist").read_bytes())
        if not options.get("testFlightInternalTestingOnly") or options["teamID"] != "97UY84BV45":
            raise RuntimeError("Unexpected export settings")
        options["manageAppVersionAndBuildNumber"] = False
        export = work / "Export.plist"
        export.write_bytes(plistlib.dumps(options))
        archive = ROOT / "dist" / f"TidalDrift-{version}-{number}.xcarchive"
        subprocess.run(["./testflight.sh", "archive", *api.auth, f"CURRENT_PROJECT_VERSION={number}"],
                       env=dict(os.environ, TD_ARCHIVE=str(archive)), check=True)
        app = archive / "Products/Applications/TidalDriftMobile.app"
        built = plistlib.loads((app / "Info.plist").read_bytes())
        if (built["CFBundleIdentifier"], built["CFBundleShortVersionString"], built["CFBundleVersion"]) != (
                BUNDLE, version, str(number)):
            raise RuntimeError("Archive identity mismatch")
        print(f"Uploading {version} ({number}). To resume after upload use ./testflight.sh resume {number}", flush=True)
        subprocess.run(["xcodebuild", "-exportArchive", "-archivePath", archive, "-exportPath",
                        work / "Upload", "-exportOptionsPlist", export, *api.auth], check=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=["check", "release", "resume", "status"])
    parser.add_argument("number", nargs="?", type=int)
    args = parser.parse_args()
    if (args.command in ("resume", "status")) != (args.number is not None) or (args.number is not None and args.number < 1):
        parser.error("Only resume and status require a positive build number")
    os.chdir(ROOT)
    api = Apple()
    preflight(api)
    info = plistlib.loads(Path("Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    number = args.number
    if number is None:
        latest = max((int(b["attributes"]["version"].split(".")[0]) for b in builds(api, version)), default=0)
        number = latest + 1
        print(f"Next internal build {version} ({number})", flush=True)
        if args.command == "check":
            return
        Path("dist").mkdir(exist_ok=True)
        release(api, version, number)
    distribute(api, version, number, read_only=args.command == "status")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, URLError, subprocess.CalledProcessError, ValueError, KeyError) as exc:
        sys.exit(str(exc))
