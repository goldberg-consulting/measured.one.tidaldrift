#!/bin/bash
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -module-cache-path /tmp/td-mobtests -parse-as-library \
    Sources/Pairing.swift Sharing/MirrorSender.swift Tests/MirrorLoopback.swift \
    ../TidalDrift/LocalCast/{Security/{SessionCrypto,HostPairing},Transport/MobileMirror,Views/MobileReceiver}.swift \
    -o "$tmp/test"
"$tmp/test"
