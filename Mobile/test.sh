#!/bin/bash
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -module-cache-path /tmp/td-mobtests -parse-as-library Sources/{Pairing,MobileLAN,Discovery,MacKey}.swift ../TidalDrift/LocalCast/Security/{SessionCrypto,HostPairing}.swift ../TidalDrift/LocalCast/Transport/MobileMirror.swift Tests/Compatibility.swift -o "$tmp/test"
"$tmp/test"
