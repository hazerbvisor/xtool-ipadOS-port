# XTool Mobile Workspace preview

A feature listed as a host handoff is not an on-device implementation of
Apple's build tools. Physical iPad verification is tracked separately in
[the acceptance gates](mobile-workspace-acceptance.md).

| # | Feature | Preview behavior and limits |
|---|---|---|
| 1 | Unified import | Open Files folders and ZIPs or inspect GitHub from Workspace. Files projects are copied into a managed workspace. |
| 2 | Selective GitHub import | Review candidate targets, then choose a full snapshot or bounded selected inputs. Verified blob downloads can be reused after a failure. |
| 3 | Project library | Managed recent projects retain target and toolchain preferences. |
| 4 | Git | Browse branches, view text diffs and review a staged change before explicitly publishing without force. No live write test was run. |
| 5 | Xcode compatibility | Import supported app targets and host-precompiled assets; independent test targets do not block import. Raw asset catalogs, local SwiftPM evaluation, and multi-product Xcode graphs still need a host. |
| 6 | Build Doctor | Inspects the selected target and toolchain and presents readiness, missing inputs, or a host requirement with a next action. |
| 7 | Build timeline | Stages and progress are shown during compile, link and package; stage events survive closing the app. |
| 8 | Diagnostics | Project-scoped compiler diagnostics link to source; logs can be reopened and shared. |
| 9 | Incremental builds | Eligible pure-Swift projects reuse unchanged objects and modules. Fresh Build bypasses cache, and complex native or external-toolchain projects recompile conservatively. |
| 10 | Export | Validate the IPA receipt, show identity and size, then share an explicitly unsigned archive to Files or a signer. |
| 11 | Rustudio kit | A manually opted-in Mac/CI workflow builds a matching iOS static archive and prepared kit. The production Rustudio archive has not been built in this preview. |
| 12 | Host builds | Xcode, React Native and Flutter host templates return IPA and log artifacts. Connecting or running a remote build service is not part of the release. |
| 13 | Native library checks | Validate supported prebuilt libraries and show architecture, device platform and deployment issues. This does not compile Rust or Zig source. |
| 14 | SwiftPM | Inspect and reuse a host-prepared frozen dependency graph and its pins. Arbitrary on-device resolution, build plugins and macros are not supported. |
| 15 | Prebuilt engine and SDKs | Build tools can validate releases with a prebuilt engine; target-specific SDK pin and rollback are wired. No binary update service is deployed. |
| 16 | Quick Open | Search files and workspace actions with keyboard or touch. |
| 17 | Split editor | Independently select and focus panes; compact layouts keep key actions available. |
| 18 | Symbols and completion | A fresh host compiler index enables semantic references. Offline suggestions are labeled lexical. Rename shows impact; it doesn't apply bulk edits. |
| 19 | Run and Preview | Preview supported SwiftUI source layouts without running user code. For execution, export to a signer or a compatible Mac simulator. No native iPad simulator. |
| 20 | Target editor | Change supported portable manifest settings and PNG icons. Original Xcode-only projects are read-only in the editor. |
