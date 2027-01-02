#!/bin/bash
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -module-cache-path /tmp/td-mobtests -parse-as-library Sources/{Pairing,MobileLAN,Discovery,MacKey,ViewportTransform}.swift ../TidalDrift/LocalCast/Security/{SessionCrypto,HostPairing}.swift ../TidalDrift/LocalCast/Transport/{MobileMirror,PacketProtocol}.swift Tests/Compatibility.swift -o "$tmp/test"
"$tmp/test"

platform_dir=$(xcrun --show-sdk-platform-path)
mkdir -p "$tmp/ViewportTests.xctest/Contents/MacOS"
xcrun swiftc -module-cache-path /tmp/td-mobtests \
    -F "$platform_dir/Developer/Library/Frameworks" \
    -I "$platform_dir/Developer/usr/lib" \
    -L "$platform_dir/Developer/usr/lib" \
    -Xlinker -bundle \
    -framework XCTest \
    -lz \
    Sources/ViewportTransform.swift \
    Sources/ConnectionMode.swift \
    Sources/SavedHosts.swift \
    Sources/SessionLiveness.swift \
    Sources/SessionLivenessRFBKeys.swift \
    Sources/Pairing.swift \
    Sources/MacKey.swift \
    Sources/MobileLAN.swift \
    Sources/Discovery.swift \
    Sources/RFBCrypto.swift \
    Sources/RFBProtocol.swift \
    Sources/RFBFramebuffer.swift \
    Sources/RFBKeyMap.swift \
    ../TidalDrift/LocalCast/Core/IdlePicture.swift \
    ../TidalDrift/LocalCast/Client/ViewerPictureRefresh.swift \
    ../TidalDrift/LocalCast/Security/SessionCrypto.swift \
    ../TidalDrift/LocalCast/Transport/PacketProtocol.swift \
    Tests/ViewportTransformTests.swift \
    Tests/RFBTests.swift \
    Tests/HeartbeatTests.swift \
    Tests/RoutePolicyTests.swift \
    Tests/SavedHostsTests.swift \
    Tests/InputTests.swift \
    Tests/SessionLivenessTests.swift \
    -o "$tmp/ViewportTests.xctest/Contents/MacOS/ViewportTests"
xcrun xctest "$tmp/ViewportTests.xctest"
