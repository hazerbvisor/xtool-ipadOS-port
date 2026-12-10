#!/usr/bin/env bash
set -euo pipefail

# This lane deliberately does not write the 6.3.2 engine, runtime or IPA.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:---preflight}"
case "$MODE" in
  --preflight|--build) ;;
  *) echo "Usage: $0 [--preflight|--build]" >&2; exit 2 ;;
esac

die() { echo "error: $*" >&2; exit 1; }
SWIFT_VERSION=6.4.3
SDK_VERSION=27.2
PROFILE=swift-6.4.3-ios-27.2
TRIPLE="${TRIPLE:-arm64-apple-ios}"
CONFIGURATION="${CONFIGURATION:-debug}"
[[ "$CONFIGURATION" == debug || "$CONFIGURATION" == release ]] || die "CONFIGURATION must be debug or release"
[[ "$TRIPLE" == arm64-apple-ios ]] || die "the embedded engine requires an arm64 iPhoneOS application"

DARWIN_SDK_ROOT="${DARWIN_SDK_ROOT:-$HOME/.swiftpm/swift-sdks/darwin.artifactbundle}"
[[ -d "$DARWIN_SDK_ROOT" ]] || die "set DARWIN_SDK_ROOT to a prepared artifact bundle from Xcode 27.2"
DARWIN_SDK_ROOT="$(cd "$DARWIN_SDK_ROOT" && pwd -P)"
export DARWIN_SDK_ROOT
SDK_ROOT="$DARWIN_SDK_ROOT/Developer/Platforms/iPhoneOS.platform/Developer/SDKs"
SDK="$SDK_ROOT/iPhoneOS$SDK_VERSION.sdk"
if [[ ! -d "$SDK" ]]; then SDK="$SDK_ROOT/iPhoneOS.sdk"; fi
[[ -d "$SDK" && -s "$SDK/SDKSettings.json" ]] || die "Xcode 27.2 iPhoneOS SDK not found in $SDK_ROOT"
python3 - "$SDK" "$SDK_ROOT" "$SDK_VERSION" <<'PY'
from pathlib import Path
import json
import sys
sdk, sdk_root = map(Path, sys.argv[1:3])
expected = sys.argv[3]
try:
    if not sdk.resolve().is_relative_to(sdk_root.resolve()):
        raise ValueError("SDK link resolves outside the iPhoneOS SDK directory")
    other_sdks = {entry.resolve() for entry in sdk_root.glob("iPhoneOS*.sdk") if entry.is_dir()}
    if other_sdks != {sdk.resolve()}:
        raise ValueError("the artifact bundle must expose only the selected iPhoneOS SDK")
    settings = json.loads((sdk / "SDKSettings.json").read_text())
    actual = settings.get("Version") if isinstance(settings, dict) else None
    if actual != expected:
        raise ValueError(f"expected iPhoneOS {expected}, found {actual}")
except (OSError, ValueError) as exc:
    sys.exit(f"error: {sdk}: {exc}")
PY
[[ -d "$SDK/System/Library/Frameworks" && -d "$SDK/usr/lib/swift" ]] ||
  die "iPhoneOS SDK is incomplete: $SDK"
[[ -d "$DARWIN_SDK_ROOT/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos" ]] ||
  die "the artifact bundle does not include Darwin target Swift resources"

HOST_SWIFTC="${XTOOL_HOST_SWIFTC:-$(command -v swiftc || true)}"
[[ -n "$HOST_SWIFTC" && -x "$HOST_SWIFTC" ]] ||
  die "select Swift $SWIFT_VERSION with PATH or XTOOL_HOST_SWIFTC"
HOST_BIN="$(cd "$(dirname "$HOST_SWIFTC")" && pwd -P)"
HOST_SWIFTC="$HOST_BIN/$(basename "$HOST_SWIFTC")"
HOST_VERSION_OUTPUT="$("$HOST_SWIFTC" --version)"
HOST_VERSION="$(sed -nE '1s/.*Swift version ([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/p' <<<"$HOST_VERSION_OUTPUT")"
[[ "$HOST_VERSION" == "$SWIFT_VERSION" ]] || die "required Swift $SWIFT_VERSION, found ${HOST_VERSION:-unknown} at $HOST_SWIFTC"
[[ "$HOST_VERSION_OUTPUT" == *"(swift-$SWIFT_VERSION-RELEASE)"* ]] ||
  die "select the swift.org $SWIFT_VERSION release, not a development or Apple toolchain"
for tool in swift clang clang++ llvm-ar llvm-ranlib; do
  [[ -x "$HOST_BIN/$tool" ]] || die "Swift $SWIFT_VERSION toolchain is missing $HOST_BIN/$tool"
done

echo "Profile: $PROFILE"
echo "Swift frontend: $HOST_SWIFTC"
echo "iPhoneOS SDK: $SDK"
echo "Darwin bundle: $DARWIN_SDK_ROOT"
if [[ "$MODE" == --preflight ]]; then
  echo "Preflight passed. No runtime, compiler engine or IPA was built."
  exit 0
fi

# SwiftPM should use the same artifact bundle whose SDK we validated rather
# than a different SDK installed under the same target triple.
"$HOST_BIN/swift" build --help | grep -- '--swift-sdks-path' >/dev/null ||
  die "this SwiftPM lacks --swift-sdks-path"
SDK_PARENT="$(dirname "$DARWIN_SDK_ROOT")"
SDK_BUNDLES=("$SDK_PARENT"/*.artifactbundle)
[[ "${#SDK_BUNDLES[@]}" == 1 && "${SDK_BUNDLES[0]}" == "$DARWIN_SDK_ROOT" ]] ||
  die "put the prepared Darwin artifact bundle alone in a dedicated Swift SDK directory"
SDK_COLLECTION="$SDK_PARENT"
export PATH="$HOST_BIN:$PATH"
export XTOOL_HOST_SWIFTC="$HOST_SWIFTC"
export XTOOL_HOST_CLANG="$HOST_BIN/clang"
export XTOOL_HOST_CLANGXX="$HOST_BIN/clang++"
export XTOOL_HOST_LLVM_AR="$HOST_BIN/llvm-ar"
export XTOOL_HOST_LLVM_RANLIB="$HOST_BIN/llvm-ranlib"
export SWIFT_COMPILER_TAG="swift-$SWIFT_VERSION-RELEASE"
export XTOOL_REQUIRED_HOST_SWIFT="$SWIFT_VERSION"
export XTOOL_REQUIRED_IOS_SDK="$SDK_VERSION"
export XTOOL_IOS_SDK_PATH="$SDK"
export XTOOL_RUNTIME_REVISION="swift-sdk-v8-swift643-ios272"
BUILD_PROFILE="$ROOT/.build/$PROFILE"
export XTOOL_COMPILER_WORK="$BUILD_PROFILE/engine"
RUNTIME="$BUILD_PROFILE/XToolMobileRuntime-swift643"
APP_BUILD="$BUILD_PROFILE/app"
IPA="$BUILD_PROFILE/XToolMobileApp-unsigned.ipa"

cd "$ROOT"
mkdir -p "$BUILD_PROFILE"
# Validate SDK module serialization/import before the much larger engine build.
bash scripts/prepare-mobile-runtime.sh "$RUNTIME"
# Compiler CMake must see the same repaired shims and Clang headers as the
# validated runtime; do not cross-build it against an unbound SDK source.
(
  export DARWIN_SDK_ROOT="$RUNTIME"
  export XTOOL_IOS_SDK_PATH="$RUNTIME/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/$(basename "$SDK")"
  bash scripts/run-mobile-compiler-engine.sh configure
  bash scripts/patch-mobile-compiler-sdk-macro-interface.sh
  bash scripts/run-mobile-compiler-engine.sh build
)
"$HOST_BIN/swift" build --scratch-path "$APP_BUILD" --swift-sdks-path "$SDK_COLLECTION" \
  --swift-sdk "$TRIPLE" --product XToolMobileApp -c "$CONFIGURATION" \
  -Xswiftc -DXTOOL_SWIFT_643_RUNTIME
APP_BIN="$("$HOST_BIN/swift" build --scratch-path "$APP_BUILD" --swift-sdks-path "$SDK_COLLECTION" \
  --swift-sdk "$TRIPLE" -c "$CONFIGURATION" --show-bin-path)"
CONFIGURATION="$CONFIGURATION" TRIPLE="$TRIPLE" \
XTOOL_APP_BUILD_DIR="$APP_BIN" \
XTOOL_PACKAGE_STAGE="$BUILD_PROFILE/package" XTOOL_PACKAGE_IPA="$IPA" \
RUNTIME_ARCHIVE="$RUNTIME.tar" BUNDLE_RUNTIME_ARCHIVE=1 EMBED_RUNTIME_EXPANDED=0 \
COMPILER_ENGINE_DYLIB="$XTOOL_COMPILER_WORK/package/libXToolCompilerEngine.dylib" \
WINDOWS_BACKEND_DYLIB=/dev/null WINDOWS_TCC_DYLIB=/dev/null REQUIRE_COMPILER_ENGINE=1 \
  bash scripts/package-mobile-app.sh
python3 - "$IPA" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    for name in ("MobileRuntime.tar", "Frameworks/libXToolCompilerEngine.dylib"):
        if z.getinfo("Payload/XToolMobileApp.app/" + name).file_size == 0:
            sys.exit(f"error: IPA contains empty {name}")
PY
echo "Unsigned IPA: $IPA"
