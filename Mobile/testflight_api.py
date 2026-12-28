"""TidalDrift TestFlight distribution. Requires macOS, Xcode and Python 3.9+."""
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
EXTERNAL_GROUP = "a552f2b2-4ba8-402c-91dc-a86fcee63695"
EXTERNAL_GROUP_NAME = "iOS Pilot"
ISSUER = "69a6de83-8baa-47e3-e053-5b8c7c11a4d1"
BUNDLE = "com.goldbergconsulting.tidaldrift.mobile"
BASE = "https://api.appstoreconnect.apple.com/v1/"
KEYS = Path.home() / ".appstoreconnect" / "tidaldrift"
EXTERNAL_ASSIGNABLE_STATES = {
    "READY_FOR_BETA_SUBMISSION",
    "WAITING_FOR_BETA_REVIEW",
    "IN_BETA_REVIEW",
    "READY_FOR_BETA_TESTING",
    "IN_BETA_TESTING",
}
TERMINAL_BUILD_STATES = {"MISSING_EXPORT_COMPLIANCE", "EXPIRED", "PROCESSING_EXCEPTION"}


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

    def call(self, path, query=None, body=None, method=None):
        if time.monotonic() >= self.refresh:
            self.token = subprocess.check_output(
                ["xcrun", "swift", "-module-cache-path", str(ROOT / "dist" / "ModuleCache"), str(ROOT / "TestFlightToken.swift"), str(self.key), self.kid, ISSUER],
                text=True).strip()
            self.refresh = time.monotonic() + 480
        url = path if path.startswith(BASE) else BASE + path
        if query:
            url += "?" + urlencode(query)
        req_method = method or ("POST" if body is not None else "GET")
        req = Request(url, data=json.dumps(body).encode() if body is not None else None,
                      headers={"Authorization": "Bearer " + self.token, "Content-Type": "application/json"},
                      method=req_method)
        for attempt in range(4):
            try:
                with self.http.open(req, timeout=45) as response:
                    return json.loads(response.read() or b"{}")
            except HTTPError as err:
                if body is not None or attempt == 3 or err.code not in (429, 500, 502, 503, 504):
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


def preflight(api, include_external=False):
    if api.call(f"apps/{APP}")["data"]["attributes"]["bundleId"] != BUNDLE:
        raise RuntimeError("Wrong app")
    groups = {g["id"]: g for g in api.rows(f"apps/{APP}/betaGroups")}
    group = groups.get(GROUP)
    if not group or group["attributes"]["name"] != "Eli" or not group["attributes"]["isInternalGroup"]:
        raise RuntimeError("Expected the private Eli group")
    if include_external:
        ext = groups.get(EXTERNAL_GROUP)
        if not ext or ext["attributes"]["name"] != EXTERNAL_GROUP_NAME or ext["attributes"]["isInternalGroup"]:
            raise RuntimeError(f"Expected the external {EXTERNAL_GROUP_NAME} group")
        print(f"Verified TidalDrift, internal group Eli, and external group {EXTERNAL_GROUP_NAME}.", flush=True)
    else:
        print("Verified TidalDrift and internal group Eli.", flush=True)


def builds(api, version, number=None):
    query = {"filter[app]": APP, "filter[preReleaseVersion.platform]": "IOS",
             "filter[preReleaseVersion.version]": version, "limit": 200}
    if number:
        query["filter[version]"] = str(number)
    return api.rows("builds", query)


def set_whats_new(api, build_id, text, locale="en-US"):
    existing = next(
        (loc for loc in api.rows(f"builds/{build_id}/betaBuildLocalizations")
         if loc["attributes"].get("locale") == locale),
        None,
    )
    if existing:
        if existing["attributes"].get("whatsNew") == text:
            return
        api.call(
            f"betaBuildLocalizations/{existing['id']}",
            body={"data": {"type": "betaBuildLocalizations", "id": existing["id"],
                           "attributes": {"whatsNew": text}}},
            method="PATCH",
        )
    else:
        api.call(
            "betaBuildLocalizations",
            body={"data": {"type": "betaBuildLocalizations",
                           "attributes": {"locale": locale, "whatsNew": text},
                           "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}},
        )


def distribute(api, version, number, read_only=False, include_external=False, whats_new=None):
    end = time.monotonic() + 1800
    requested_internal = False
    requested_external = False
    updated_notes = False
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
                audience = attrs.get("buildAudienceType")
                detail = api.call(f"builds/{bid}/buildBetaDetail")["data"]["attributes"]
                state = detail["internalBuildState"]
                ext_state = detail.get("externalBuildState")
                assigned = any(b["id"] == bid for b in api.rows(f"betaGroups/{GROUP}/relationships/builds"))
                ext_assigned = True
                if include_external:
                    if audience == "INTERNAL_ONLY" or ext_state == "NOT_APPLICABLE":
                        raise RuntimeError(
                            f"Build {version} ({number}) is internal-only ({audience}/{ext_state}) "
                            f"and cannot be assigned to {EXTERNAL_GROUP_NAME}."
                        )
                    ext_assigned = any(
                        b["id"] == bid for b in api.rows(f"betaGroups/{EXTERNAL_GROUP}/relationships/builds")
                    )
                    print(
                        f"{version} ({number}) internal={state} (Eli={assigned}), "
                        f"external={ext_state} ({EXTERNAL_GROUP_NAME}={ext_assigned})",
                        flush=True,
                    )
                else:
                    print(f"{version} ({number}) {state}, Eli assigned = {assigned}", flush=True)

                if whats_new and not read_only and not updated_notes:
                    set_whats_new(api, bid, whats_new)
                    updated_notes = True

                internal_ready = assigned and state == "IN_BETA_TESTING"
                external_ready = (not include_external) or ext_assigned
                if internal_ready and external_ready:
                    return
                if read_only or state in TERMINAL_BUILD_STATES or (include_external and ext_state in TERMINAL_BUILD_STATES):
                    raise RuntimeError(
                        f"Build is not ready in target groups (internal={state}, external={ext_state}). Check App Store Connect."
                    )
                if not assigned and not requested_internal and state in ("READY_FOR_BETA_TESTING", "IN_BETA_TESTING"):
                    api.call(f"betaGroups/{GROUP}/relationships/builds",
                             body={"data": [{"type": "builds", "id": bid}]})
                    requested_internal = True
                if include_external and not ext_assigned and not requested_external and ext_state in EXTERNAL_ASSIGNABLE_STATES:
                    api.call(f"betaGroups/{EXTERNAL_GROUP}/relationships/builds",
                             body={"data": [{"type": "builds", "id": bid}]})
                    requested_external = True
        if read_only:
            raise RuntimeError(state)
        print(f"Waiting for Apple ({state})", flush=True)
        time.sleep(20)
    raise RuntimeError(f"Timed out. Resume with ./testflight.sh resume {number}")


def release(api, version, number, internal_only=False):
    with tempfile.TemporaryDirectory(dir=ROOT / "dist") as tmp:
        work = Path(tmp)
        options = plistlib.loads((ROOT / "TestFlight.plist").read_bytes())
        if options.get("teamID") != "97UY84BV45":
            raise RuntimeError("Unexpected export settings")
        if internal_only:
            options["testFlightInternalTestingOnly"] = True
        elif options.get("testFlightInternalTestingOnly"):
            raise RuntimeError("TestFlight.plist has testFlightInternalTestingOnly enabled; pass --internal-only or disable it")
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
    parser.add_argument("--external", action="store_true",
                        help=f"Also verify and assign the external {EXTERNAL_GROUP_NAME} beta group")
    parser.add_argument("--internal-only", action="store_true",
                        help="Upload as internal-testing-only (not eligible for external TestFlight)")
    parser.add_argument("--whats-new", dest="whats_new", default=None,
                        help="Set en-US TestFlight 'What to Test' release notes for the build")
    args = parser.parse_args()
    if (args.command in ("resume", "status")) != (args.number is not None) or (args.number is not None and args.number < 1):
        parser.error("Only resume and status require a positive build number")
    if args.external and args.internal_only:
        parser.error("--external cannot be combined with --internal-only")
    os.chdir(ROOT)
    api = Apple()
    preflight(api, include_external=args.external)
    info = plistlib.loads(Path("Info.plist").read_bytes())
    version = info["CFBundleShortVersionString"]
    number = args.number
    if number is None:
        latest = max((int(b["attributes"]["version"].split(".")[0]) for b in builds(api, version)), default=0)
        number = latest + 1
        kind = "internal-only" if args.internal_only else "external-eligible"
        print(f"Next {kind} build {version} ({number})", flush=True)
        if args.command == "check":
            return
        Path("dist").mkdir(exist_ok=True)
        release(api, version, number, internal_only=args.internal_only)
    distribute(api, version, number, read_only=args.command == "status",
               include_external=args.external, whats_new=args.whats_new)


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, URLError, subprocess.CalledProcessError, ValueError, KeyError) as exc:
        sys.exit(str(exc))
