# Development

## Build

Requires macOS 14+ and the Swift toolchain (Xcode Command Line Tools are enough).

```bash
./scripts/make-app.sh            # release build, packaged as build/Flo.app
open build/Flo.app
./scripts/make-dmg.sh            # wrap the built app in dist/Flo-<version>.dmg
```

`make-app.sh` signs with the stable `Talix Dev Signing` identity when it's
present, otherwise with a pinned ad-hoc requirement. `swift run` works for quick
iteration, but then Microphone and Accessibility attach to your terminal app
instead of Flo. Use the app bundle for real testing.

If the hotkey stops working after a rebuild, macOS is holding a stale
Accessibility grant. Remove Flo in System Settings > Accessibility and
add the new build back (or toggle it off and on).

## Local test channel

`scripts/local-app.sh` installs a second copy next to production so you can
test without touching the release build:

```bash
./scripts/local-app.sh install     # build, install Flo Local, wait until the model is ready
./scripts/local-app.sh production  # quit local and open production
./scripts/local-app.sh local       # switch back without rebuilding
```

- Production stays at `/Applications/Flo.app`. The local copy is
  `/Applications/Flo Local.app` with bundle ID `app.talix.localflow.local`.
  Grant it Microphone and Accessibility on first launch.
- Switching to production also supports existing `/Applications/Walkie.app`
  and `/Applications/LocalFlow.app` installs.
- Run one app at a time. The switch commands quit both before opening the
  target, and refuse to switch while a dictation is active.
- Both installers find running copies by bundle ID, including legacy names
  and relative executable launches. They request normal Quit and refuse to
  replace an app that remains running or whose idle state cannot be verified.
- The local copy builds from the working tree, uncommitted changes included.
  It has no auto-update and no login item. The previous local bundle is kept in
  a hidden `/Applications/.flo-local.*` directory. Installing also archives
  older Walkie Local and LocalFlow Local bundles with the same bundle ID.
- Settings are copied from production on first install, then drift apart.
  History, diagnostics, and the personal voice archive live under
  `~/Library/Application Support/LocalFlow Local/`. Downloaded models and Ollama
  are shared.
- `install` waits up to 330 seconds for Core ML to prepare the model and prints
  the load time. If preparation fails or times out, it exits non-zero and
  leaves the app open so you can look.

## App naming and upgrades

Flo was called LocalFlow before 1.8.0 and Walkie in 1.8.0. It became Flo in
1.10.0. Existing installs update in place and keep their settings,
permissions, and data. The data folder and log file still use the LocalFlow
name. Sparkle updates can keep the old `/Applications/Walkie.app` or
`/Applications/LocalFlow.app` path until you reinstall from the DMG.

Owner: Flo maintainers. The October 8, 2026 request renames the application
from Walkie to Flo. It follows the LocalFlow-to-Walkie rename in `ad726e1`.
The visible names are Flo and Flo Local. App bundles, DMG/ZIP filenames,
release metadata, settings help, error messages, and diagnostic export labels
use those names. The GitHub repository moved to `NikAtNight/flo`, then the
same day to the `dev-talix` org as `dev-talix/flo`, and the update feed
follows it. GitHub redirects the `NikAtNight/walkie`, `NikAtNight/localflow`
and `NikAtNight/flo` feed URLs baked into older builds. The app icon and menu
bar icon became a dot wave in the same release. Dictation behavior is unchanged.

`AppIdentity` separates display names from bundle IDs and storage paths.
The executable remains `LocalFlow`, bundle IDs remain `app.talix.localflow`
and `app.talix.localflow.local`, and existing preferences, logs, history,
models, and launch-agent registration keep their current locations.
`scripts/local-app.sh` recognizes all three generations of app names,
checks each running copy for active dictation before switching, and archives
older local bundles during installation. Production switching prefers Flo,
then Walkie, then LocalFlow. Local switching follows the same preference
for Flo Local, Walkie Local, and LocalFlow Local. The production development
installer uses the same bundle-identity and normal Quit checks.

Acceptance checks cover Flo display names with stable IDs and data paths,
idle guards for current and legacy app names, and matching release asset
names through packaging, signing, checksums, appcast validation, and publication.
Use the test commands below and `SKIP_PREWARM=1 ./scripts/make-app.sh` to
check production packaging. Add `LOCAL_BUILD=1 UPDATER_ENABLED=false` to check
the local bundle. Build commands do not install or launch an app.

Verified on macOS 27.0.1, arm64, Swift 6.4, against base
`8df9fe0f8575cbd1f3320f106d64e09e4ce589e5` plus the Flo rename diff.
Evidence: `/tmp/localflow-flo-rename.diff` and `/tmp/localflow-flo-*.log`.

- PASS: `swift test --disable-automatic-resolution`, 381 tests, zero failures.
  One optional HUD render test was skipped.
- PASS: `bash Tests/ReleaseContractTests.sh`, 63 checks. An initial run before
  SwiftPM resolution lacked Sparkle's signing tool; the final run passed.
- PASS: the three Python test commands below, 15 tests total. The new channel
  and process tests reproduced both compatibility gaps before their fixes.
- PASS: shell syntax, ASCII checks, and `git diff --check`.
- PASS: production and local release builds, correct bundle display names,
  stable IDs, versions, updater policy, unchanged icon assets, and signatures.
- PASS: `./scripts/make-dmg.sh` and image inspection of its Flo-named output.
- NOT RUN: installation, live dictation, notarization, publishing, or an actual
  Sparkle upgrade. These commands built artifacts without changing installed
  apps. The maintainer owns live upgrade verification before release.

## Diagnostics

Settings > Diagnostics shows retained dictation and model-load timings, with
an event timeline per entry. It reads structured metrics only, never
transcripts or raw log lines. **Export diagnostics** writes a text report with
the same scope. Production keeps 30 days of traces in
`~/Library/Application Support/LocalFlow/Diagnostics`. Local builds keep them
indefinitely. The debug log at `~/Library/Logs/LocalFlow-diag.log` rotates at
5 MB on launch.

For missing-word investigations, turn on **Settings > History > Save audio and
transcript stages for diagnostics**. It keeps audio and every transcript stage
for 7 days, capped at 1 GB. See
[diagnostic recording and replay](flows/diagnostic-recordings.md).

## Benchmarking

`--replay` feeds a recording through the real session pipeline (incremental
transcription, formatting, snippets, cleanup) without the mic, paste, or
history:

```bash
build/Flo.app/Contents/MacOS/LocalFlow --replay /path/to/test.wav --runs 5 --no-cleanup
build/Flo.app/Contents/MacOS/LocalFlow --replay /path/to/test.wav --runs 5 --cleanup
```

Text goes to stdout, timing events to stderr. `--transcribe <file>` does a
single full-file pass with coarse timings. Record hardware, build, model, and
warm state with every run. See [measuring dictation latency](dictation-timings.md)
for the protocol.

## Tests

```bash
swift test
bash Tests/ReleaseContractTests.sh
python3 Tests/LocalAppIdleTests.py
python3 Tests/TranscribeCLITests.py
python3 -B Tests/CaptureFailureBoundaryTests.py   # inert capture and UI
python3 -B Tests/StartupReadinessTests.py   # no mic or model download needed
python3 -B Tests/CommandAbandonmentBoundaryTests.py   # inert command caller, no app or clipboard
```

CI runs all of these except the startup readiness check.

## Releases

Release Please maintains the version PR. Merging it updates the release
manifest, and that main push automatically calls
`.github/workflows/release.yml`. The workflow tests, signs, notarizes, and
packages the app, validates the DMG, Sparkle feed, and checksums, then
publishes the tag and GitHub Release. A failed run can leave a private draft,
never a partial public release. It also fails if `FoundationModels` didn't
link, since that build would ship without command mode or on-device cleanup.

Required repository secrets:

| Secret | What it is |
|---|---|
| `MAC_CERT_P12_BASE64` | Developer ID Application certificate + key, as base64 .p12 |
| `MAC_CERT_PASSWORD` | Password for that .p12 |
| `APPLE_ID` | Apple ID for notarization |
| `APPLE_APP_SPECIFIC_PASSWORD` | App-specific password for that Apple ID |
| `APPLE_TEAM_ID` | Developer team ID |
| `SPARKLE_PRIVATE_KEY` | EdDSA key matching the public key in `Info.plist` |

## CodeQL scans

[The CodeQL workflow](../.github/workflows/codeql.yml) scans the weekly
schedule and pull requests targeting main that change `Sources/`,
`Package.swift`, `Package@swift-6.2.swift`, or the workflow itself. A main push runs the scan only when
it changes those paths or `Package.resolved`, so release, docs, and test-only
merges skip it. Lockfile-only PRs (Dependabot) skip the scan; the main push
after merge covers them. A newer run cancels an older run for the same Git
ref, so separate PRs do not cancel each other.

SwiftPM resolves packages and builds the WhisperKit and FluidAudio dependency
targets before CodeQL tracing starts (skipped on an exact dependency cache hit). Sparkle arrives as a binary dependency.
The workflow saves the dependency cache at this point, before compiling
LocalFlow. This lets a restored cache reuse dependencies while all app sources
still compile between CodeQL initialization and analysis, even on an unchanged
rerun. Keep the dependency target list in sync with `Package.swift`.

Cache keys include the OS, architecture, macOS version, Xcode and Swift versions,
and the package manifest and lockfile. A dependency update may restore an older cache for
the same toolchain; SwiftPM then resolves and rebuilds what changed. Toolchain
changes start a fresh cache. The separate `codeql-deps-v4` namespace excludes
older caches containing compiled app code or full FluidAudio traits. Do not move the save step after the
app build or replace it with an action that saves at job completion. Only main
pushes and scheduled runs save; PRs restore main's cache, because a PR-scoped
cache can't be restored by any other ref.

The CodeQL tracer runs traced steps under Rosetta, where the runner's SwiftPM
defaults to an x86_64 build in a separate `.build/x86_64-apple-macosx`
directory. Before October 2026 that recompiled and extracted every dependency
for about 40 minutes per scan. The workflow pins `SWIFT_TRIPLE` for both the
dependency prebuild and the traced build so they share one build directory.
Keep the `--triple` flag on every `swift build` in that workflow.

With `actionlint` installed, validate workflow edits with
`actionlint .github/workflows/codeql.yml`.
Local SwiftPM checks can verify that the dependency cache excludes app objects,
but runtime savings and extracted-file coverage need a GitHub CodeQL run.
Compare a cold run and an unchanged warm run, including their dependency-build,
app-build, and analysis timings. The workflow maintainer owns that check when
these changes reach GitHub.

## R5: installer process identity and Quit safety

Requirement: the October 15, 2026 codebase review batch requests bundle-based
process discovery and normal Quit across both development installers. Owner:
Flo maintainers. Installing or relaunching an app was outside this change's
validation scope.

`scripts/app-lifecycle.py` is shared by `local-app.sh` and the production
`make-app.sh --install` path. NSWorkspace supplies bundle IDs and PIDs rather
than command-line paths. The helper checks both channels' current PID-anchored
diagnostic sessions before requesting any Quit. It calls NSRunningApplication's
normal `terminate`, rechecking PID and bundle ID, then waits up to five seconds
for both channels to disappear. An unreadable or malformed session, active
recording/processing/paste, refused Quit, or a respawn stops installation before
bundle replacement. Legacy Flo, Walkie, and LocalFlow names retain their existing
channel and installed-path selection. No force-quit fallback remains.

Verification on macOS arm64, Python 3 and the installed AppKit SDK:

- PASS: `python3 Tests/LocalAppIdleTests.py`, 16 tests, exit 0. Includes active
  dictation, clipboard wait, stale session, missing/corrupt log, current/legacy
  names, both channels, native JavaScript bundle filtering and PID matching,
  Quit refusal/respawn, and both installer entry points. Native Quit tests use
  fake application objects. Evidence: `/tmp/flo-r5-idle-tests.log`.
- PASS: `bash -n scripts/local-app.sh scripts/make-app.sh` and `git diff --check`.
- PASS: `bash Tests/ReleaseContractTests.sh`, 63 checks, exit 0. An initial
  run failed two legacy-key cases because this new worktree lacked the pinned
  Sparkle `sign_update` artifact. Reusing the existing checkout's pinned
  artifact resolved both. Evidence: `/tmp/flo-r5-release-contract.log` and
  `/tmp/flo-r5-release-contract-with-artifacts.log`.
- PASS: read-only native `running_apps()` lookup found one matching app. No
  termination was requested.
- NOT RUN: actual installation, normal Quit against a running app, launch-agent
  behavior, or a live dictation. Swift behavior did not change.
