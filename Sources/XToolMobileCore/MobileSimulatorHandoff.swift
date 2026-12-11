import Foundation

public enum MobileSimulatorHandoff {
    /// An inert, user-exported file. Building the project is an explicit action on the
    /// user's own Mac and simctl only operates on the simulator UDID they supply.
    public static let script = #"""
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ $# -ne 3 ]]; then
      echo 'Usage: bash xtool-simulator.sh path/to/App.xcodeproj SCHEME SIMULATOR_UDID' >&2
      echo 'List schemes: xcodebuild -list -project path/to/App.xcodeproj' >&2
      echo 'List simulators: xcrun simctl list devices available' >&2
      exit 2
    fi
    project=$1; scheme=$2; device=$3
    [[ -d "$project" && -n "$scheme" ]] || { echo 'Pass an existing project/workspace and a scheme.' >&2; exit 2; }
    [[ "$device" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || { echo 'Choose a simulator UUID from simctl.' >&2; exit 2; }
    case "$project" in
      *.xcodeproj) container=(-project "$project");;
      *.xcworkspace) container=(-workspace "$project");;
      *) echo 'Expected a .xcodeproj or .xcworkspace.' >&2; exit 2;;
    esac
    command -v xcodebuild >/dev/null; command -v xcrun >/dev/null; command -v python3 >/dev/null
    # Build for the simulator SDK. An iPad device IPA cannot be run by CoreSimulator.
    dd=$(mktemp -d "${TMPDIR:-/tmp}/xtool-simulator.XXXXXXXX")
    trap 'printf "Simulator build products retained in %s\n" "$dd"' EXIT
    args=("${container[@]}" -scheme "$scheme" -configuration Debug -sdk iphonesimulator -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$dd")
    xcodebuild "${args[@]}" build
    xcodebuild "${args[@]}" -showBuildSettings -json > "$dd/settings.json"
    python3 - "$dd/settings.json" "$scheme" "$dd" > "$dd/app-path" <<'PY'
    import json,os,sys
    rows=json.load(open(sys.argv[1]))
    root=os.path.realpath(sys.argv[3])+os.sep
    apps=[]
    for row in rows:
        s=row.get("buildSettings",{})
        if s.get("PRODUCT_TYPE")!="com.apple.product-type.application": continue
        path=os.path.realpath(os.path.join(s.get("TARGET_BUILD_DIR",""),s.get("FULL_PRODUCT_NAME","")))
        if path.startswith(root) and path.endswith(".app") and os.path.isdir(path):
            apps.append((row.get("target"),path))
    matches=[p for t,p in apps if t==sys.argv[2]] or list(dict.fromkeys(p for _,p in apps))
    if len(matches)!=1: raise SystemExit("No unique simulator app for this scheme; inspect the retained build products.")
    print(matches[0])
    PY
    app=$(cat "$dd/app-path")
    bundle=$(python3 - "$app/Info.plist" <<'PYPLIST'
    import plistlib,sys
    with open(sys.argv[1],"rb") as stream:
        bundle=plistlib.load(stream).get("CFBundleIdentifier")
    if not isinstance(bundle,str) or not bundle: raise SystemExit("Simulator app lacks a bundle identifier.")
    print(bundle)
    PYPLIST
    )
    xcrun simctl bootstatus "$device" -b
    xcrun simctl install "$device" "$app"
    xcrun simctl launch "$device" "$bundle"
    """#
}
