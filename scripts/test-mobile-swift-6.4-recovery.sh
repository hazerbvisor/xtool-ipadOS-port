#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export TEST_LOG="$TMP/steps"
export XTOOL_COMPILER_WORK="$TMP/engine"
SHIMS="$XTOOL_COMPILER_WORK/src/swift/SwiftCompilerSources/CMakeLists.txt"
BRIDGE="$XTOOL_COMPILER_WORK/src/swift/lib/AST/Bridging/ASTContextBridging.cpp"
mkdir -p "$(dirname "$SHIMS")" "$(dirname "$BRIDGE")"
cat > "$SHIMS" <<'EOF'
  set(sdk_option ${SWIFT_COMPILER_SOURCES_SDK_FLAGS})
  if(CMAKE_SYSTEM_NAME STREQUAL "Windows")
    message(STATUS "Windows")
  elseif(swift_exec_bin_dir MATCHES ".*/swiftly/bin")
    message(STATUS "Swiftly")
  endif()
EOF
bash "$ROOT/scripts/patch-mobile-swift-compiler-sources-sdk.sh"
grep -F 'list(APPEND sdk_option "-I" "${sdk_path}/usr/lib" "-I" "${sdk_path}/usr/lib/swift/shims")' "$SHIMS"
cp "$SHIMS" "$TMP/patched-shims"
# Both the old repo patch and the targeted workaround must upgrade in place.
for previous in \
  'list(APPEND sdk_option "-I" "${sdk_path}/usr/lib")' \
  'list(APPEND sdk_option "-I" "${sdk_path}/usr/lib/swift/shims")'; do
  awk -v previous="$previous" '/list\(APPEND sdk_option "-I"/ {print "    " previous; next} 1' \
    "$TMP/patched-shims" > "$SHIMS"
  bash "$ROOT/scripts/patch-mobile-swift-compiler-sources-sdk.sh"
  cmp "$TMP/patched-shims" "$SHIMS"
done
bash "$ROOT/scripts/patch-mobile-swift-compiler-sources-sdk.sh"
cmp "$TMP/patched-shims" "$SHIMS"

cat > "$BRIDGE" <<'EOF'
void *BridgedASTContext_staticBuildConfiguration(BridgedASTContext cContext) {
  ASTContext &ctx = cContext.unbridged();
  void *staticBuildConfiguration = ctx.getGlobalCache().StaticBuildConfiguration;
  if (!staticBuildConfiguration) {
    staticBuildConfiguration =
        swift_Basic_createStaticBuildConfiguration(ctx.LangOpts);
    ctx.addCleanup([staticBuildConfiguration] {
      swift_Basic_freeStaticBuildConfiguration(staticBuildConfiguration);
    });
  }

  return staticBuildConfiguration;
}
EOF
bash "$ROOT/scripts/patch-mobile-compiler-ast-bridge.sh"
cp "$BRIDGE" "$TMP/patched-bridge"
bash "$ROOT/scripts/patch-mobile-compiler-ast-bridge.sh"
cmp "$TMP/patched-bridge" "$BRIDGE"
c++ -E -P "$BRIDGE" > "$TMP/compact.cpp"
c++ -E -P -DSWIFT_BUILD_SWIFT_SYNTAX "$BRIDGE" > "$TMP/full.cpp"
if grep -F 'swift_Basic_' "$TMP/compact.cpp"; then
  echo "compact build still references SwiftSyntax-only symbols" >&2
  exit 1
fi
grep -F 'swift_Basic_createStaticBuildConfiguration' "$TMP/full.cpp"
grep -F 'swift_Basic_freeStaticBuildConfiguration' "$TMP/full.cpp"

# Exercise the real profile orchestration, faking only its expensive tools.
PROJECT="$TMP/project"
export DARWIN_SDK_ROOT="$TMP/sdks/darwin.artifactbundle"
export XTOOL_HOST_SWIFTC="$TMP/bin/swiftc"
SDK="$DARWIN_SDK_ROOT/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS27.2.sdk"
mkdir -p "$PROJECT/scripts" "$TMP/bin" "$SDK/System/Library/Frameworks" "$SDK/usr/lib/swift" \
  "$DARWIN_SDK_ROOT/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos"
cp "$ROOT/scripts/build-mobile-swift-6.4.sh" "$PROJECT/scripts/"
printf '{"Version":"27.2","BuildVersion":"first"}\n' > "$SDK/SDKSettings.json"
cat > "$XTOOL_HOST_SWIFTC" <<'EOF'
#!/bin/bash
printf 'Swift version 6.4.3 (swift-6.4.3-RELEASE)\n'
EOF
cat > "$TMP/bin/clang" <<'EOF'
#!/bin/bash
set -e
cat >/dev/null
printf 'object\n' > "${!#}"
EOF
cat > "$TMP/bin/swift" <<'EOF'
#!/bin/bash
set -eu
if [[ "$*" == 'build --help' ]]; then printf -- '--swift-sdks-path\n'; exit; fi
[[ " $* " == *' --build-system native '* ]]
if [[ " $* " == *' --show-bin-path '* ]]; then printf '%s/app\n' "$TMPDIR_XTOOL"; exit; fi
[[ " $* " == *" -ld-path=$XTOOL_COMPILER_WORK/host-tblgen/bin/ld64.lld "* ]]
mkdir -p "$TMPDIR_XTOOL/app"
printf 'app\n' > "$TMPDIR_XTOOL/app/XToolMobileApp"
EOF
chmod +x "$TMP/bin/"{swiftc,swift,clang}
for tool in clang++ llvm-ar llvm-ranlib; do ln -s /bin/true "$TMP/bin/$tool"; done
cat > "$PROJECT/scripts/prepare-mobile-runtime.sh" <<'EOF'
set -eu
printf 'runtime\n' >> "$TEST_LOG"
sdk_dir="$1/${XTOOL_IOS_SDK_PATH#"$DARWIN_SDK_ROOT"/}"
mkdir -p "$sdk_dir/usr/lib/swift/shims"
cp "$XTOOL_IOS_SDK_PATH/SDKSettings.json" "$sdk_dir/"
printf 'shim\n' > "$sdk_dir/usr/lib/swift/shims/module.modulemap"
printf 'archive\n' > "$1.tar"
EOF
cat > "$PROJECT/scripts/run-mobile-compiler-engine.sh" <<'EOF'
set -eu
[[ "$XTOOL_SOURCE_MATCHED_HOST_TOOLS" == 1 ]]
[[ -s "$XTOOL_IOS_SDK_PATH/usr/lib/swift/shims/module.modulemap" ]]
if [[ "$1" == configure ]]; then
  mkdir -p "$XTOOL_COMPILER_WORK/host-tblgen/bin"
  link="$XTOOL_COMPILER_WORK/host-tblgen/bin/ld64.lld"
  cat > "$link" <<'LINK'
#!/bin/bash
set -eu
[[ " $* " == *' -platform_version ios 16.0 27.2 '* ]]
[[ " $* " == *' -lSystem '* ]]
printf 'linked\n' > "${!#}"
LINK
  chmod +x "$link"
else
  [[ -s "$XTOOL_COMPILER_WORK/link-smoke/probe.dylib" ]]
  mkdir -p "$XTOOL_COMPILER_WORK/package"
  printf 'engine\n' > "$XTOOL_COMPILER_WORK/package/libXToolCompilerEngine.dylib"
fi
EOF
printf 'exit 0\n' > "$PROJECT/scripts/patch-mobile-compiler-sdk-macro-interface.sh"
cat > "$PROJECT/scripts/package-mobile-app.sh" <<'EOF'
set -eu
[[ -s "$XTOOL_APP_BUILD_DIR/XToolMobileApp" && -s "$COMPILER_ENGINE_DYLIB" && -s "$RUNTIME_ARCHIVE" ]]
python3 - "$XTOOL_PACKAGE_IPA" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'w') as z:
    z.writestr('Payload/XToolMobileApp.app/MobileRuntime.tar', 'runtime')
    z.writestr('Payload/XToolMobileApp.app/Frameworks/libXToolCompilerEngine.dylib', 'engine')
PY
EOF
export TMPDIR_XTOOL="$TMP"
profile() { bash "$PROJECT/scripts/build-mobile-swift-6.4.sh" --build > "$TMP/profile.log"; }
profile
[[ "$(wc -l < "$TEST_LOG")" -eq 1 ]]
profile
grep -F 'Reusing validated Swift 6.4.3 / iPhoneOS 27.2 runtime.' "$TMP/profile.log"
[[ "$(wc -l < "$TEST_LOG")" -eq 1 ]]
printf '{"Version":"27.2","BuildVersion":"second"}\n' > "$SDK/SDKSettings.json"
profile
[[ "$(wc -l < "$TEST_LOG")" -eq 2 ]]
XTOOL_REFRESH_RUNTIME=1 profile
[[ "$(wc -l < "$TEST_LOG")" -eq 3 ]]
rm "$PROJECT/.build/swift-6.4.3-ios-27.2/XToolMobileRuntime-swift643.tar"
profile
[[ "$(wc -l < "$TEST_LOG")" -eq 4 ]]
echo "Swift 6.4 compiler patch and resume fixtures passed."
