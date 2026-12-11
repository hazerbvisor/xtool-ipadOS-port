#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
"${XTOOL_HOST_SWIFTC:-swiftc}" -swift-version 6 -o "$WORK/quick-open-checks" \
  "$ROOT/Sources/XToolMobileCore/MobileQuickOpen.swift" \
  "$ROOT/Tests/MobileQuickOpenTests/QuickOpenChecks.swift"
"$WORK/quick-open-checks"
