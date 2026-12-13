#!/usr/bin/env bash
# The hosted check and a local Mac use the same two entry points.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
usage() { printf 'Usage: bash scripts/check-mobile-workspace.sh --fixtures | --ios\n'; }
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --fixtures|--ios) [[ $# == 1 ]] || { usage >&2; exit 2; } ;;
  *) usage >&2; exit 2 ;;
esac
cd "$root"
if [[ "$(uname -s)" == Darwin && -z "${DEVELOPER_DIR:-}" ]]; then
  export DEVELOPER_DIR
  DEVELOPER_DIR="$(xcode-select -p)"
fi
if [[ "$1" == --fixtures ]]; then
  export PYTHONDONTWRITEBYTECODE=1
  for suite in project quick-open editor-preview swift-6.4-preflight swift-6.4-recovery; do
    printf '\n== XTool: %s ==\n' "$suite"
    bash "scripts/test-mobile-$suite.sh"
  done
else
  if ! command -v xcodebuild >/dev/null || ! xcrun --sdk iphoneos --show-sdk-path >/dev/null; then
    printf 'Select a full Xcode with an iPhoneOS SDK on your Mac; --fixtures can also run on Linux.\n' >&2
    exit 1
  fi
  # No simulator boot, app launch, signing, packaging, or publication.
  xcodebuild -version
  xcodebuild build -scheme XToolMobileApp -destination 'generic/platform=iOS' \
    -disableAutomaticPackageResolution CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
fi
