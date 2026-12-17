#!/bin/bash
# Build a side-by-side preview. Do not install, terminate apps or reset permissions.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -eq 0 ]]; then
    swift build -c release
    products="$(swift build -c release --show-bin-path)"
else
    products="$1"
fi
test -x "$products/TidalDrift"
test -d "$products/TidalDrift_TidalDrift.bundle"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
app="$stage/TidalDrift Preview.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" dist
ditto --norsrc "$products/TidalDrift" "$contents/MacOS/TidalDrift"
ditto --norsrc "$products/TidalDrift_TidalDrift.bundle" "$contents/Resources/TidalDrift_TidalDrift.bundle"
cp Resources/AppIcon.icns "$contents/Resources/"
cp Info.plist "$contents/"
plutil -replace CFBundleIdentifier -string com.goldbergconsulting.tidaldrift.preview "$contents/Info.plist"
plutil -replace CFBundleName -string 'TidalDrift Preview' "$contents/Info.plist"
plutil -replace CFBundleDisplayName -string 'TidalDrift Preview' "$contents/Info.plist"
plutil -lint "$contents/Info.plist"
bash Scripts/bundle-iperf3.sh "$app" -
codesign --force --sign - --options runtime --entitlements TidalDrift.entitlements "$app"
codesign --verify --deep --strict "$app"
archive="TidalDrift-Preview-$(uname -m).zip"
ditto -c -k --keepParent "$app" "$stage/$archive"
mv "$stage/$archive" "dist/$archive"
shasum -a 256 "dist/$archive"
