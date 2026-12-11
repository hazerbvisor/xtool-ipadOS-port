# XTool Mobile Workspace acceptance

The shipping test is running a real, signed app built through XTool on a
physical iPad. Compiler, package, and UI source checks are prerequisites,
not substitutes for device testing. The 27.1 host harness does not execute
a downloaded project or install anything on a device.

## Local workflow

1. Open `Tests/WorkspaceAcceptance/DayPlan` from Files, then repeat with a
   ZIP of that same folder. Confirm XTool shows the selected project, not a
   blank editor or the SDK picker. Relaunch and reopen from Recents.
2. Open a second file with Quick Open; put the C header and SwiftUI source
   side by side. The active pane must remain obvious with either touch or
   a hardware keyboard.
3. Build DayPlan on the iPad. Watch the stages, export the validated IPA
   through Files, and sign it with the normal signer. Launch it and verify
   the JSON-backed tasks, the C-backed completion percentage, and persisted
   checked items.
4. In an editable copy, change `import PlanningRules` to
   `import MissingRules`. Verify the build fails visibly and the diagnostic
   jumps to the import line. Undo it and rebuild. Check object-cache reuse
   separately with an eligible pure-Swift project; mixed graphs may recompile.
5. Change an app setting in the target editor and check the result in the
   archived Info.plist. Switch SDK/target and verify the old IPA is not
   displayed under the new selection.

## GitHub and host paths

1. Inspect `hazerbvisor/rustudio-tweaks` without a full snapshot. The planner
   should identify the iOS manifest and missing host-produced archive before
   treating the repo as ready. Do not treat a matching manifest alone as
   proof of a successful native build.
2. Prepare a Rustudio host package from the same revision, then verify the
   packaged archive and handoff metadata. Rebuild the launcher with that
   package before reporting Rustudio support as verified.
3. Return an unsigned host IPA and log through the host artifacts workflow.
   Do not start a remote build, install an app, sign code, or publish a
   release merely by viewing a checkout or Build Doctor report.
4. Validate one nontrivial Xcode project on a real host before declaring a
   new project format fully supported. Split compatibility into local,
   prepared, and host-only routes instead of advertising parser recognition
   as compilation support.

## Reproducible host check

With the prepared SDK, official Swift host binaries and an iOS-capable
Mach-O linker available, set `XTOOL_QA_RUNTIME`, `XTOOL_QA_HOST_BIN`,
and `XTOOL_QA_MACHO_LINKER`, then run:

```sh
bash scripts/test-mobile-workspace-host.sh
```

The check uses XTool's project builder and IPA packager with actual host
compiler processes. It verifies the executable architecture and package
contents. It does not run the embedded engine or launch a signed app.
