#!/bin/bash
# Run from any directory on an unlocked Mac. The display test opens a small window.
set -euo pipefail
cd "$(dirname "$0")/.."

printf 'LocalCast hardware verification on %s, macOS %s (%s)\n' \
    "$(sysctl -n hw.model)" "$(sw_vers -productVersion)" "$(sw_vers -buildVersion)"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    printf 'Revision %s\n' "$(git describe --always --dirty)"
fi
swift --version
if [[ -n "${LOCALCAST_MIN_4K_FPS:-}" ]]; then
    printf 'Minimum synthetic 4K throughput %s fps\n' "$LOCALCAST_MIN_4K_FPS"
fi

export LOCALCAST_REQUIRE_HARDWARE_TESTS=1
swift test --configuration release
printf 'Local hardware checks passed. Complete the two-Mac checks in docs/LOCALCAST.md before shipping.\n'
