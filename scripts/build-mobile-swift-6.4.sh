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
export XTOOL_SOURCE_MATCHED_HOST_TOOLS=1
# The pinned LLVM release contains an older minimum for some CMake subprojects.
export CMAKE_POLICY_VERSION_MINIMUM="${CMAKE_POLICY_VERSION_MINIMUM:-3.5}"
BUILD_PROFILE="$ROOT/.build/$PROFILE"
export XTOOL_COMPILER_WORK="$BUILD_PROFILE/engine"
RUNTIME="$BUILD_PROFILE/XToolMobileRuntime-swift643"
APP_BUILD="$BUILD_PROFILE/app"
IPA="$BUILD_PROFILE/XToolMobileApp-unsigned.ipa"

cd "$ROOT"
mkdir -p "$BUILD_PROFILE"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$BUILD_PROFILE/.build.lock"
  flock -n 9 || die "another build is already running for $PROFILE"
fi

RUNTIME_SDK="$RUNTIME/${SDK#"$DARWIN_SDK_ROOT"/}"
RUNTIME_INPUTS="$BUILD_PROFILE/runtime.inputs"
# The SDK build metadata, selected compiler and prep code identify this derived
# runtime. Use XTOOL_REFRESH_RUNTIME=1 when editing headers in place.
RUNTIME_KEY="$(python3 - "$ROOT" "$DARWIN_SDK_ROOT" "$SDK" "$HOST_BIN" "$XTOOL_RUNTIME_REVISION" <<'PY'
from pathlib import Path
import hashlib
import sys

root, bundle, sdk, host = map(Path, sys.argv[1:5])
key = hashlib.sha256()
for value in (sys.argv[5], str(bundle), str(sdk.resolve()), str(host)):
    key.update(value.encode() + b'\0')
for path in (
    root / 'scripts/prepare-mobile-runtime.sh',
    root / 'scripts/repair-mobile-swift-shims.py',
    bundle / 'info.json',
    bundle / 'swift-sdk.json',
    bundle / 'toolset.json',
    bundle / 'darwin-sdk-version.txt',
    sdk / 'SDKSettings.json',
    sdk / 'System/Library/CoreServices/SystemVersion.plist',
):
    key.update(str(path).encode() + b'\0')
    if path.exists():
        key.update(path.read_bytes())
    key.update(b'\0')
for name in ('swiftc', 'swift-frontend', 'clang'):
    binary = (host / name).resolve()
    if binary.exists():
        st = binary.stat()
        key.update(f'{binary}:{st.st_size}:{st.st_mtime_ns}\n'.encode())
print(key.hexdigest())
PY
)"
if [[ "${XTOOL_REFRESH_RUNTIME:-0}" != 1 && -s "$RUNTIME.tar" &&
      -s "$RUNTIME_SDK/SDKSettings.json" && -s "$RUNTIME_SDK/usr/lib/swift/shims/module.modulemap" &&
      -f "$RUNTIME_INPUTS" && "$(cat "$RUNTIME_INPUTS")" == "$RUNTIME_KEY" ]]; then
  echo "Reusing validated Swift $SWIFT_VERSION / iPhoneOS $SDK_VERSION runtime."
else
  # Only publish a checkpoint after SDK imports were validated and tar finished.
  rm -f "$RUNTIME_INPUTS"
  bash scripts/prepare-mobile-runtime.sh "$RUNTIME"
  printf '%s\n' "$RUNTIME_KEY" > "$RUNTIME_INPUTS"
fi

# Compiler CMake must see the same repaired shims and Clang headers as the
# validated runtime; do not cross-build it against an unbound SDK source.
MACHO_LINKER="$XTOOL_COMPILER_WORK/host-tblgen/bin/ld64.lld"
(
  export DARWIN_SDK_ROOT="$RUNTIME"
  export XTOOL_IOS_SDK_PATH="$RUNTIME_SDK"
  bash scripts/run-mobile-compiler-engine.sh configure
  # Catch a wrong host linker or an incompatible SDK before hours of compiling.
  LINK_CHECK="$XTOOL_COMPILER_WORK/link-smoke"
  DEPLOYMENT="${XTOOL_IOS_DEPLOYMENT_TARGET:-16.0}"
  mkdir -p "$LINK_CHECK"
  printf 'int xtool_link_probe(void) { return 0; }\n' |
    "$HOST_BIN/clang" --target="arm64-apple-ios$DEPLOYMENT" -x c -c - -o "$LINK_CHECK/probe.o"
  "$MACHO_LINKER" -dylib -arch arm64 -platform_version ios "$DEPLOYMENT" "$SDK_VERSION" \
    -syslibroot "$RUNTIME_SDK" "$LINK_CHECK/probe.o" -lSystem -o "$LINK_CHECK/probe.dylib"
  bash scripts/patch-mobile-compiler-sdk-macro-interface.sh
  bash scripts/run-mobile-compiler-engine.sh build
)
# On Linux a minimal Darwin Swift SDK can be used by the native build system,
# even though the default Swift Build backend expects Xcode platform metadata.
APP_BUILD_FLAGS=(--build-system "${XTOOL_SWIFTPM_BUILD_SYSTEM:-native}"
  --scratch-path "$APP_BUILD" --swift-sdks-path "$SDK_COLLECTION"
  --swift-sdk "$TRIPLE" -c "$CONFIGURATION")
"$HOST_BIN/swift" build "${APP_BUILD_FLAGS[@]}" --product XToolMobileApp \
  -Xswiftc -DXTOOL_SWIFT_643_RUNTIME -Xswiftc "-ld-path=$MACHO_LINKER"
APP_BIN="$("$HOST_BIN/swift" build "${APP_BUILD_FLAGS[@]}" --show-bin-path)"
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
