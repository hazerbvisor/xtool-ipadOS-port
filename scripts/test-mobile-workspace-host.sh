#!/usr/bin/env bash
# Real host tools + real Apple SDK. Does not sign or launch the resulting IPA.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
: "${XTOOL_QA_RUNTIME:?Point to a prepared XToolMobileRuntime-swift643}"
: "${XTOOL_QA_HOST_BIN:?Point to the Swift 6.4.3 Linux toolchain bin directory}"
: "${XTOOL_QA_MACHO_LINKER:?Point to a host ld64.lld that supports the supplied SDK}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cd "$ROOT"
profile="$ROOT/Sources/XToolMobileCore/PreparedToolchain.swift"
case "$(cat "$XTOOL_QA_RUNTIME/XToolRuntimeRevision.txt")" in
  swift-sdk-v8-swift643-ios271)
    sed 's/swift-sdk-v8-swift643-ios272/swift-sdk-v8-swift643-ios271/' "$profile" > "$TMP/PreparedToolchain.swift"
    profile="$TMP/PreparedToolchain.swift" ;;
  swift-sdk-v8-swift643-ios272) ;;
  *) echo "Unexpected runtime revision" >&2; exit 1 ;;
esac
core=()
while IFS= read -r source; do
  [[ "$source" == Sources/XToolMobileCore/PreparedToolchain.swift ]] && continue
  core+=("$source")
done < <(sed -n 's/^  \(Sources\/XToolMobileCore\/[^[:space:]]*\.swift\).*$/\1/p' scripts/test-mobile-project.sh)
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$TMP/host-module-cache}"
"$XTOOL_QA_HOST_BIN/swiftc" -swift-version 6 -D XTOOL_SWIFT_643_RUNTIME \
  -o "$TMP/workspace-host" "${core[@]}" "$profile" Tests/WorkspaceAcceptance/HostBuild.swift
"$TMP/workspace-host" "$ROOT/Tests/WorkspaceAcceptance/DayPlan" "$XTOOL_QA_RUNTIME" "$TMP/results" \
  "$XTOOL_QA_HOST_BIN/swift-frontend" "$XTOOL_QA_HOST_BIN/clang" "$XTOOL_QA_MACHO_LINKER"
python3 - "$TMP/results" <<'PY'
from pathlib import Path
import json, plistlib, sys, zipfile
files = list(Path(sys.argv[1]).glob("DayPlan-*/DayPlan-unsigned.ipa"))
assert len(files) == 1, files
with zipfile.ZipFile(files[0]) as ipa:
    root = "Payload/DayPlan.app/"
    assert ipa.read(root + "DayPlan")[:4] == b'\xcf\xfa\xed\xfe'
    assert plistlib.loads(ipa.read(root + "Info.plist"))["CFBundleIdentifier"] == "sh.xtool.dayplan"
    assert len(json.loads(ipa.read(root + "tasks.json"))) == 3
print("PASS: DayPlan produced a real arm64 unsigned IPA with bundled data")
PY
