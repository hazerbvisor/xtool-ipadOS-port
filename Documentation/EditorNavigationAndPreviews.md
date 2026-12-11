# Symbols and Run & Preview on iPad

**Symbols** searches declarations in the project. In the editor, select a name and choose **Look Up Symbol** in the iPadOS text menu. Open its definition or tap a reference to jump to the line and column. Keyboard suggestions prioritize project declarations, then the current language's keywords; they are offline suggestions, not SourceKit type inference.

- **Offline source index:** works immediately, including unsaved editor buffers. Ignores comments and string literals; Swift declarations are recognized more broadly than C/C++. Name matches can include a different overload, type, or scope. Implicit calls, interpolation and some declarations can be missing.
- **Compiler index:** optionally put a file named `xtool-symbols.json` in the imported project root. This is a portable export of actual Swift/Clang IndexStore records produced by a trusted host build. Definition and reference jumps use compiler identities and UIKit-compatible UTF-16 columns. Names associated with compiler records also offer a read-only **Rename impact** preview; the app does not rewrite files or assume it has seen all targets. Same-name symbols are only treated as identical when their compiler identifiers match. When the source-file roster, an indexed source, or an unsaved buffer changes, semantic results are disabled until the snapshot matches again.
- **Limits:** up to 240 source files, 384 KB per file, 3 MB total source and 95,000 occurrences; the list marks a partial index. The compiler snapshot is capped at 8 MB and covers only the original build configuration, not other architectures or inactive conditions. A source fingerprint detects edits, not a change of SDK, flags or external dependencies; refresh after those changes as well.

To generate a portable index on a Mac or Linux host, first build the project normally using the toolchain/configuration you want to index, then run the repository's script. For a SwiftPM package:

```sh
swift build --enable-index-store
find .build -type d -path '*/index/store'
python3 /path/to/xtool/scripts/export-mobile-symbol-index.py --root "$PWD" --store /path/to/index/store
```

For Xcode, pass the `Index.noindex/DataStore` directory containing `v5` inside that build's DerivedData. Use a fresh index store when switching configurations. `--library` can point at your toolchain's libIndexStore.dylib or .so. The exporter reads the existing compiler records without running project scripts; it omits SDK sources and rejects staler or conflicting project records. Copy the visible JSON alongside the matching source files. Exact semantic completion, module inference for unindexed files, and automated project-wide rename are not provided.

**Run & Preview → This iPad** inspects the active view's current Swift source, including unsaved text. It renders a static subset: common stacks, SF Symbols, literal labels, text/buttons, spacing, padding, and selected font/color modifiers. Dynamic components are labeled. Editing the file and reopening Preview refreshes it. This is not the SwiftUI runtime and it never runs submitted code.

**Run & Preview → Run app** offers two separate routes:

1. After a successful device build, export the unsigned IPA to your existing authorized signing/provisioning workflow. Install the signed app, then open it from the Home Screen.
2. On a Mac with Xcode installed, copy the Xcode project/workspace sources to that Mac, export the simulator runner, and run:

   ```sh
   xcodebuild -list -project MyApp.xcodeproj
   xcrun simctl list devices available
   bash xtool-simulator.sh MyApp.xcodeproj MyScheme YOUR_SIMULATOR_UDID
   ```

   The runner builds a Debug app for the selected **simulator SDK**, boots the chosen simulator, installs and launches the product via simctl. It never tries to run a device IPA in the simulator. It requires Xcode, command-line tools and Python 3 on that Mac. No Mac is contacted automatically, and simulator/signing handoffs do not grant new privileges on the iPad.

Regression tests: `scripts/test-mobile-editor-preview.sh` compiles an actual two-file Swift project, exports its index, differentiates identically named symbols and verifies navigation across Unicode. It also exercises stale draft handling, completion, the source parser and the simulator runner’s boot/install/launch command routing with a fake Xcode toolchain. It doesn't claim physical iPad UI interaction or a real Mac simulator launch.
