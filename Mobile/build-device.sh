#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="$PWD/dist"
xcodebuild -project TidalDriftMobile.xcodeproj -scheme TidalDriftMobile -configuration Release -destination 'generic/platform=iOS' -derivedDataPath "$out/DerivedData" "$@" build
app="$out/DerivedData/Build/Products/Release-iphoneos/TidalDriftMobile.app"
codesign --verify --deep --strict --verbose=2 "$app"
test -f "$app/embedded.mobileprovision"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/Payload"
ditto "$app" "$tmp/Payload/TidalDriftMobile.app"
(cd "$tmp" && zip -qry TidalDrift-Mobile.ipa Payload)
mv "$tmp/TidalDrift-Mobile.ipa" "$out/"
