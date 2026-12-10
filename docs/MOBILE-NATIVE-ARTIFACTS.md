# Using prebuilt native libraries in XTool Mobile

The on-device compiler handles Swift, C, C++, Objective-C and Objective-C++. For other compiled languages, build an iOS device object or static archive off-device, check in or import the artifact, and expose a C ABI. XTool Mobile does not run Cargo, Zig, a build script, or a foreign language runtime automatically.

Add the artifact to the app's `xtool-mobile.json`:

```json
"nativeArtifacts": [
  { "language": "rust", "path": "Vendor/libhelper.a" },
  { "language": "zig", "path": "Vendor/checksum.o" }
]
```

For an embedded app extension, put the same list inside that extension's manifest entry. The host app and extension link separately. Use `"language": "other"` for any C-ABI language without a dedicated label; the label does not change how LLD links the artifact. Paths are relative to the project; absolute paths and symlinks escaping the project are rejected.

- For Rust, build the crate as a `staticlib` for `aarch64-apple-ios` using an external toolchain. Export unmangled `extern "C"` functions and provide a matching C header. Do not supply an `.rlib`.
- For Zig, cross-compile for the `aarch64-ios` device target and export C-callable functions. Provide an iOS SDK to the external build where its dependencies require one.
- Use ordinary arm64, not arm64e, simulator, Catalyst, ELF, universal archives, or thin archives. Every object must carry iOS device metadata and target no newer iOS version than the app.
- Expose the header to Swift with a Clang module map (using `moduleMap` on a target in the dependency graph), or include it from a C-family target via `headerSearchPaths`. Keep transitive Apple frameworks and system libraries in the existing `frameworks` / `libraries` declarations. Do not declare the same artifact again in `linkFiles`.

The feature validates architecture, platform and minimum OS, not whether an artifact's code is trustworthy or API-compatible. Inspect its provenance before linking it into an app.
