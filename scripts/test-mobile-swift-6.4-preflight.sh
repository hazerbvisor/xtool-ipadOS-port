#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export DARWIN_SDK_ROOT="$TMP/sdks/darwin.artifactbundle"
export XTOOL_HOST_SWIFTC="$TMP/bin/swiftc"
SDK_ROOT="$DARWIN_SDK_ROOT/Developer/Platforms/iPhoneOS.platform/Developer/SDKs"
SDK="$SDK_ROOT/iPhoneOS.sdk"
mkdir -p "$SDK/System/Library/Frameworks" "$SDK/usr/lib/swift" "$TMP/bin" \
  "$DARWIN_SDK_ROOT/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos"
ln -s iPhoneOS.sdk "$SDK_ROOT/iPhoneOS27.2.sdk"
for tool in swift clang clang++ llvm-ar llvm-ranlib; do ln -s /bin/true "$TMP/bin/$tool"; done

swift_version() {
  printf '#!/bin/sh\necho "%s"\n' "$1" > "$XTOOL_HOST_SWIFTC"
  chmod +x "$XTOOL_HOST_SWIFTC"
}
preflight() { bash "$ROOT/scripts/build-mobile-swift-6.4.sh" --preflight; }
expect_failure() {
  if preflight > "$TMP/log" 2>&1; then
    echo "preflight unexpectedly passed: $1" >&2
    exit 1
  fi
  grep -F "$1" "$TMP/log"
}

swift_version "Swift version 6.4.3 (swift-6.4.3-RELEASE)"
printf '{"Version":"27.2"}\n' > "$SDK/SDKSettings.json"
preflight | grep -F "Preflight passed"

swift_version "Swift version 6.4.30 (swift-6.4.30-RELEASE)"
expect_failure "required Swift 6.4.3, found 6.4.30"
swift_version "Swift version 6.4.3 (swift-6.4.3-RELEASE)"
printf '{"Version":"27.1"}\n' > "$SDK/SDKSettings.json"
expect_failure "expected iPhoneOS 27.2, found 27.1"
printf '{"Version":"27.2"}\n' > "$SDK/SDKSettings.json"
mkdir "$SDK_ROOT/iPhoneOS27.3.sdk"
expect_failure "the artifact bundle must expose only the selected iPhoneOS SDK"
echo "Swift 6.4 profile preflight checks passed."
