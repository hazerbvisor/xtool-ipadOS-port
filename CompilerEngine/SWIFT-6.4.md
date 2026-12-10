# Swift 6.4.3 + iPhoneOS 27.2 build profile

The default bootstrap and existing Swift 6.3.2 artifacts are unchanged.
The separate profile builds an unsigned app with an embedded Swift 6.4.3 frontend, Clang and Mach-O LLD from the matching upstream release tags.

On a Linux build host, prepare a SwiftPM Darwin artifact bundle from your Xcode 27.2 SDK and put it alone in a dedicated SDK directory. Select the upstream Swift 6.4.3 Linux toolchain with PATH or pass its `swiftc` path explicitly. As for the baseline, you'll also need native LLVM/Clang tablegen and Darwin-compatible LLVM libtool/install-name-tool, CMake and Ninja. Use `XTOOL_HOST_LLVM_TBLGEN` and `XTOOL_HOST_CLANG_TBLGEN` if needed.

```sh
export DARWIN_SDK_ROOT="$HOME/xtool-27.2-sdks/darwin.artifactbundle"
export XTOOL_HOST_SWIFTC=/path/to/swift-6.4.3/usr/bin/swiftc
bash scripts/build-mobile-swift-6.4.sh --preflight
bash scripts/build-mobile-swift-6.4.sh --build
```

Preflight checks the local SDK's recorded version and Swift toolchain without changing files. The build first tries generating and validating SDK modules using the chosen Linux compiler, then patches and cross-builds the engine for arm64 iPhoneOS. The app, runtime and engine are built and packaged together under `.build/swift-6.4.3-ios-27.2/`. The app expects this profile's runtime stamp to prevent reuse of the previously extracted 6.3.2 bundled runtime/module caches. It does not download or replace the running compiler on an iPad.

Treat this lane as experimental until the full cross-build and a signed on-device smoke build (at least SwiftUI plus Clang) pass. New SDK imports are not guaranteed solely because the headers exist or preflight passed.
