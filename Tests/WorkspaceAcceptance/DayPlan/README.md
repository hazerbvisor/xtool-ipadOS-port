# DayPlan workspace smoke test

DayPlan is a small working checklist, not a mock screen. It exercises a Swift
app over a local C module, a bundled JSON resource, and persisted task state.

1. Open this folder on a real iPad and confirm Build Doctor identifies DayPlan.
2. Build, export and sign the resulting IPA through your normal signer.
3. Launch DayPlan. The checklist must show three tasks. Completing one should
   show 33%; closing and reopening the installed app should preserve the tick.
4. In an editable copy, temporarily change `import PlanningRules` to
   `import MissingRules`. Rebuild and verify the exact error is clickable.
   Restore the import and rebuild. This mixed Swift/C fixture may conservatively
   recompile; test promised cache reuse separately with an eligible pure-Swift graph.
5. Relaunch XTool and reopen DayPlan from Recents without reimporting the folder.

This fixture does not test Rustudio's off-device archive or host CI paths.
