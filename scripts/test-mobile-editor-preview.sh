#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc=$(command -v "${XTOOL_HOST_SWIFTC:-swiftc}")
src="$work/fixture"; mkdir -p "$src/store"
printf '%s\n' 'struct LeftWheel { func rotate() -> Int { 1 } }' 'struct RightWheel { func rotate() -> Int { 2 } }' > "$src/Types.swift"
printf '%s\n' 'func turn() -> Int { let a = "🚲"; _ = a; return LeftWheel().rotate() }' > "$src/Action.swift"
printf '%s\n' 'struct OutsideFile {}' > "$work/Outside.swift"; ln -s "$work/Outside.swift" "$src/Link.swift"
(cd "$src"; "$swiftc" -module-name Wheel -index-store-path "$src/store" -c "$src/Types.swift" "$src/Action.swift")
export PATH="$(dirname "$swiftc"):$PATH"
python3 "$repo/scripts/export-mobile-symbol-index.py" --root "$src" --store "$src/store"
"$swiftc" -swift-version 6 -o "$work/checks" "$repo"/Sources/XToolMobileCore/{MobileEditorCompletion,MobileSourceIndex,MobileSourcePreview,MobileSimulatorHandoff}.swift \
  "$repo/Sources/XToolMobileApp/IDEWorkspaceModels.swift" "$repo/Tests/MobileProjectTests/EditorPreviewChecks.swift"
"$work/checks" "$src"
bash -n "$src/xtool-simulator.sh"
python3 "$repo/Tests/MobileProjectTests/simulator_handoff_fixture.py" "$src/xtool-simulator.sh"
if bash "$src/xtool-simulator.sh" "$src" Foo invalid > /dev/null 2>&1; then echo "Simulator helper accepted invalid input" >&2; exit 1; fi
printf '\n' >> "$src/Types.swift"
if python3 "$repo/scripts/export-mobile-symbol-index.py" --root "$src" --store "$src/store"; then echo "Stale build unexpectedly accepted" >&2; exit 1; fi
echo "PASS: stale host index rejected; exported simulator runner syntax and bad-input paths checked (no Mac launch claimed)"
