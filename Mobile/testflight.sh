#!/bin/bash
set -euo pipefail
start_dir="$PWD"
cd "$(dirname "$0")"
archive="${TD_ARCHIVE:-$PWD/dist/TidalDriftMobile.xcarchive}"
case "${1:-archive}" in
    setup)
        if [[ $# == 2 && "$2" != /* ]]; then set -- setup "$start_dir/$2"; fi
        if [[ $# != 2 || ! -f "$2" || -L "$2" || ! "${2##*/}" =~ ^AuthKey_[A-Z0-9]{10}\.p8$ ]]; then
            echo "Supply the downloaded TidalDrift AuthKey_<ID>.p8 path" >&2
            exit 2
        fi
        umask 077
        keys="$HOME/.appstoreconnect/tidaldrift"
        mkdir -p "$keys"
        if compgen -G "$keys/AuthKey_*.p8" >/dev/null; then
            echo "A key already exists in $keys. Check it before replacing it." >&2
            exit 1
        fi
        install -m 600 "$2" "$keys/"
        exec ./testflight.sh check
        ;;
    check|release|resume|status) exec /usr/bin/python3 -B testflight_api.py "$@" ;;
    archive)
        shift || true
        ./test.sh
        xcodebuild -project TidalDriftMobile.xcodeproj -scheme TidalDriftMobile \
            -configuration Release -destination 'generic/platform=iOS' \
            -derivedDataPath "$PWD/dist/DerivedData" -archivePath "$archive" "$@" archive
        codesign --verify --deep --strict "$archive/Products/Applications/TidalDriftMobile.app"
        ;;
    upload)
        xcodebuild -exportArchive -archivePath "$archive" -exportPath "$PWD/dist/TestFlight" \
            -exportOptionsPlist TestFlight.plist -allowProvisioningUpdates
        ;;
    *) echo "Usage: $0 archive|upload|setup KEY|check|release|status N|resume N [--external] [--whats-new TEXT]" >&2; exit 2 ;;
esac
