# Host builds, prebuilt libraries, and toolchain profiles

Use the on-device path for compatible projects. Use an authorized Mac checkout for Xcode workspaces, build phases, Flutter, or React Native. XTool Mobile does not start remote commands, request a tunnel, or send your signing credentials to a host.

## Mac / GitHub Actions handoff

- On a Mac, run XTool's `scripts/xtool-host-build.py` in your trusted project checkout. For Xcode:
  ```bash
  python3 /path/to/xtool/scripts/xtool-host-build.py xcode \
    --container MyApp.xcworkspace --scheme MyApp --app-name MyApp \
    --output /path/to/HostResult
  ```
- For React Native, install the dependencies the project documents, then use `react-native` with its iOS workspace; a common example is `--container ios/MyApp.xcworkspace`. For Flutter, install the version pinned by the project, then invoke the helper as `python3 /path/to/xtool/scripts/xtool-host-build.py flutter --app-name Runner --app-directory . --output /path/to/HostResult` from that checkout. The helper does not provision Flutter, Node, packages, Pods, signing, or credentials.
- For CI, copy [the manual workflow](templates/xtool-host-build.yml) to `.github/workflows/xtool-host-build.yml` and the [host helper](../scripts/xtool-host-build.py) to `scripts/` on the source repository’s default branch to enable manual dispatch. Add your existing pinned Flutter/React Native preparation steps if needed, commit them, then trigger **XTool host build** in that repo yourself. It does not build on pushes or PRs.
- Download **xtool-device-result** from the run's Artifacts section. Unzip it in Files and open the result folder containing `xtool-artifacts.json`. It contains the device `.ipa`, build log and SHA-256 checksums. The new build is **unsigned**. Sign and install it with your existing workflow. Failure returns the build log (if one was created) without claiming an IPA.
- To wrap an IPA from your current CI without running the compiler again, use `xcode --from-ipa path/to/App.ipa --log path/to/build.log --output ...`. A matching source checkout should be selected with `--project`. Checksums detect corrupt or incomplete transfers, not provenance or signing.

## Rustudio

Follow the [preview instructions](mobile-preview-ci.md#prepare-a-rustudio-kit) for a local Mac build or an explicit CI run of **Rustudio device import kit** in the XTool repository for an accessible Rustudio fork revision, or use the same **XTool host build** template with **rustudio-kit** in the Rustudio fork if it is private. Select a clean revision containing its `xtool-mobile.json`. It runs the repo's locked `rustudio-ios` compilation for `aarch64-apple-ios`, then checks that every archive object is iOS device arm64 and meets the manifest's minimum OS. Download **rustudio-xtool-device-kit** (or **xtool-device-result** on the template), extract the inner `Rustudio-XTool.zip`, and open the **Rustudio-XTool** folder. The matching `target/aarch64-apple-ios/release/librustudio_ios.a` and its commit, byte-count and digest receipt travel with the Swift/Objective-C bridge and app resources, so there is no manual library path edit. You can also extract that exact library from the kit for the matching checkout.

New kits can be opened directly as a ZIP up to 200 MiB. For a larger ZIP or an older kit with a compressed library over 64 MiB, use Files to extract it first and open the resulting project folder. XTool accepts the Rustudio device library at its exact manifest path up to 384 MiB, while other files still have a 64 MiB limit and the project has a 512 MiB total limit. If the library exceeds 384 MiB, build the device IPA on your Mac or CI instead.

An import-only Rustudio kit without that archive cannot produce a full IPA. There is no upstream Rust static library automatically fetched by XTool, published by this change, or built on iPad. The compatibility report checks binary shape, not symbols, dependencies or runtime behavior. The host Xcode build remains the fallback for app icons, storyboards and unsupported features.

## SwiftPM pins and cache

Run `prepare-mobile-project.py` on a host that can build your iOS SwiftPM target:

```bash
python3 scripts/prepare-mobile-project.py --project /path/to/App \
  --product App --bundle-id com.example.app \
  --swift-sdks-path /path/to/SDKs \
  --cache-directory /path/to/stable/SwiftPM-cache \
  --output /path/to/App-Mobile --zip
```

The default keeps the existing `Package.resolved` pinned. Opt in to a dependency update with `--update-pins` after reviewing the manifest. The export contains a pin receipt and frozen graph, reuses SwiftPM's scratch directory on the host, and can be built without package fetching on the iPad. If the exported lock file changes, re-prepare the project instead of assuming the frozen sources changed. Re-export after manifest, source-generator, or native dependency changes. `--skip-build` is for an existing successful build; a written cache receipt catches later lock/manifest changes. Compiler plugins/macros that require executables stay on the host.

## Prebuilt engine release and SDK rollback

The compiler is embedded in the XTool app. For a release whose engine, runtime and app are already built:
```bash
python3 scripts/xtool-host-build.py compiler-release --profile swift-6.4.3-ios-27.2 \
  --from-ipa /path/to/XToolMobile.ipa --output /path/to/ReleaseArtifacts
```
The helper checks the device architecture, embedded engine and matching SDK/runtime revision before generating an update receipt and reusable engine binary. Package and sign a new XTool app to update the executable; do not copy a downloaded dylib into the running app. Keep your prior signed build for rollback. The supplied command labels signing as unverified and publishes nothing. Only use SDKs you obtained through an authorized Apple/Xcode channel; this repo does not add a public SDK mirror.

Per-project SDK pins use installed, compiler-compatible SDK data, not a different compiler executable. A pin does not change other projects' defaults. Rollback restores the previous project choice while keeping both installed SDKs. If the previously selected SDK was removed or does not match this compiler, reinstall it or return to the default instead of silently building against a different SDK.
