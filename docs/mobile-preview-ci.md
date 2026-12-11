# Check the XTool Workspace preview

Run these commands from the XTool checkout at the exact revision you intend
to test. Nothing in this guide requires publishing an app, signing one, or
changing `main`.

## Local checks

With Swift 6, its IndexStore library, a C++ compiler, Bash and Python 3.9+
available on a Mac or Linux:

```bash
bash scripts/check-mobile-workspace.sh --fixtures
```

This runs the project/import/build, Quick Open, editor/symbol, compiler-profile
and recovery fixtures. It does not download an Apple SDK, build a production
Rustudio kit, or run the iPad app.

On a Mac with a full Xcode installation and its iOS SDK, also run:

```bash
bash scripts/check-mobile-workspace.sh --ios
```

If multiple Xcodes are installed, set `DEVELOPER_DIR` for this shell to the
chosen Xcode’s `Contents/Developer` directory. The check uses that Xcode without
changing system settings. It builds `XToolMobileApp` for a generic iOS device
without signing or provisioning. Xcode can fetch dependencies recorded in
`Package.resolved`. A successful compile is not an install, an IPA, or a
physical-iPad test.

## Prepare a Rustudio kit

For a local Mac build you need Xcode and Cargo installed via rustup. Use a
fresh Rustudio checkout so an existing project is left untouched:

```bash
xtool="$PWD"
work="$(mktemp -d)"
revision="$(python3 "$xtool/scripts/rustudio-kit-revision.py")"
git clone https://github.com/hazerbvisor/rustudio-tweaks.git "$work/rustudio" &&
git -C "$work/rustudio" checkout --detach "$revision" &&
(cd "$work/rustudio" && rustup target add aarch64-apple-ios) &&
python3 "$xtool/scripts/xtool-host-build.py" rustudio-kit \
  --project "$work/rustudio" --output "$work/result" &&
printf 'Import kit: %s\n' "$work/result/Rustudio-XTool.zip"
```

This uses the [committed Rustudio source revision](../.github/rustudio-kit.revision).
To use a different trusted commit containing the same import manifest, pass its
full lowercase SHA to `scripts/rustudio-kit-revision.py`. Rustup and Cargo
may download dependencies; the host helper builds the locked Rust target locally.
The .zip is a project kit, not an IPA. Keep the output folder and follow
[the import instructions](mobile-host-builds.md#rustudio).

## Explicit GitHub runs before merge

GitHub only enables [manual workflow dispatch](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/trigger-a-workflow#defining-inputs-for-manually-triggered-workflows)
once that workflow is on the default branch. Selecting a feature ref does
not make a feature-only workflow appear. There is no Actions run on an ordinary
preview-branch push. To use GitHub instead of a local Mac, a repository writer
can deliberately push the chosen XTool commit to **one** reserved branch:

| Intended job | Opt-in command from the desired XTool commit |
|---|---|
| Check XTool fixtures and compile its iOS app | `git push origin HEAD:refs/heads/xtool-ci/run-mobile-checks` |
| Build the pinned Rustudio device kit | `git push origin HEAD:refs/heads/xtool-ci/run-rustudio-kit` |

These are real macOS runner jobs and may consume Actions minutes. Neither
command merges or updates the source branch or default branch. Neither job
signs, deploys or publishes a release. Do not use a tag: this repository’s
separate release workflow listens for tags. If the reserved branch is already
at your commit, use **Re-run jobs** on its previous run. If Git rejects a
non-fast-forward update, don't force it; run locally instead. Private Rustudio
checkouts that the repository’s read-only token cannot access require the local
route or the template in the source repository.

The hosted checks save the unsigned compile log; the successful Rustudio kit
run uploads the **rustudio-xtool-device-kit** artifact with the zip and receipt.
Once the workflows also exist on the default branch, **Run workflow** is an
alternative, including an optional Rustudio revision override.
