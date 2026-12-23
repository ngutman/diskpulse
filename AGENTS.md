# AGENTS.md — DiskPulse

Native macOS 14+ real-time storage monitor and interactive APFS snapshot explorer.
**Stack:** Swift 6 (strict concurrency), `SwiftUI`, `AppKit`, `Charts`, `SQLite3`, `FSEvents`, `getattrlistbulk`, `libproc`, `ServiceManagement`. **Zero external SwiftPM dependencies.**
Deep architecture and accounting notes live in `ARCHITECTURE.md` — read it before touching scanning, APFS reconciliation, or persistence.

## Repo Layout & Boundaries

- `Sources/DiskPulseCore/` — Pure monitoring engine, collectors (`APFSVolumeCollector`, `FastFileScanner`, `FSEventsWatcher`, `ProcessAttributionSampler`), `RuleEngine`, `DeltaEngine`, `AlertEngine`, `StorageDatabase`, `DiskPulseCoordinator`, `DiagnosticsRecorder`. **Never import `SwiftUI` or `AppKit` here.**
- `Sources/DiskPulse/` — Native Tahoe Glass UI (`Dashboard/`, `Components/`, `MenuBar/`, `Theme/`, `App/`). Menu-bar-only by default (`LSUIElement = true`, optional Dock toggle in Settings).
- `Tests/DiskPulseTests/` — Unit, integration, regression, Bombadil stateful fuzz (`BombadilFuzzTests.swift`), and Settings fuzz (`SettingsFuzzTests.swift`).
- `scripts/check.sh` — Canonical pre-commit and release verification gate.
- `scripts/changelog.sh` — Changelog CLI (`draft`, `release`, `read`, `check`) managing `CHANGELOG.md` and `Resources/Info.plist` version bumps.
- `scripts/bundle-app.sh` — Builds, generates `AppIcon.icns`, assembles `dist/DiskPulse.app`, and signs with Keychain `Developer ID Application` (supports `--notarize-sign`).
- `scripts/release.sh` — Validates `CHANGELOG.md` + `Info.plist`, runs gates, builds Apple Silicon `DiskPulse.app`, signs, notarizes & staples `.app` + `.dmg` + `.zip`, and writes `SHA256SUMS.txt` + `RELEASE_NOTES.md` (supports `--dry-run`).
- `docs/RELEASING.md` — End-to-end changelog and release runbook.
- `Resources/Info.plist` — Bundle metadata (`LSUIElement`, usage descriptions).

## Canonical Commands

```bash
# 1. Activate repo git hooks (once per clone)
git config core.hooksPath .githooks

# 2. Inner-loop filtered test
swift test --filter SettingsFuzzTests

# 3. Standard gate (required before EVERY commit: hygiene + safety + full tests + TSan)
./scripts/check.sh

# 4. Fast gate (used automatically by .githooks/pre-commit)
./scripts/check.sh --fast

# 5. Full release gate (required before UI/app/entitlement handoffs & releases)
./scripts/check.sh --release

# 6. Prepare changelog + bump Info.plist for a release (required before release.sh)
./scripts/changelog.sh draft 0.4.0 > /tmp/dp-notes.md
./scripts/changelog.sh release 0.4.0 --notes-file /tmp/dp-notes.md

# 7. Signed & notarized release artifacts (.dmg, .zip, SHA256SUMS.txt, RELEASE_NOTES.md)
./scripts/release.sh 0.4.0 --dry-run
./scripts/release.sh 0.4.0

# 8. Headless demo / screenshot verification (no live disk scan)
./dist/DiskPulse.app/Contents/MacOS/DiskPulse --demo
./dist/DiskPulse.app/Contents/MacOS/DiskPulse --render-screenshots /tmp/dp-screens
```

> **Terminal token hygiene:** If `tokenjuice` is on `PATH`, wrap verbose build/test runs (`tokenjuice wrap -- ./scripts/check.sh`), falling back to `--raw` only when exact compiler/crash output is needed.

## Mandatory Pre-Commit & Handoff Gates

1. **Never commit without passing `./scripts/check.sh`.** For UI, AppKit, Info.plist, packaging, or signing changes, `./scripts/check.sh --release` must pass too.
2. **Never bypass `.githooks/pre-commit`** (`git commit --no-verify` is forbidden).
3. **Inspect `git status` and `git diff --stat` before committing.** Do not commit untracked scratch files, debug dumps, `.sqlite` files, `dist/`, `screenshots/`, or unrelated edits.
4. **Never claim tests pass unless you ran them after your final edit.** Quote exact test counts and command outcomes.
5. **Clean up processes and temp artifacts.** Kill stray test/demo `DiskPulse` processes and remove `/tmp/dp-*` scratch outputs if created.
6. **Never use `swift run` to test app-bundle-only APIs** (`UNUserNotificationCenter`, `SMAppService`, TCC signing). Always bundle via `./scripts/bundle-app.sh`.
7. **Always update `CHANGELOG.md` when releasing a version.** Run `./scripts/changelog.sh release <version>` (or finalize a dated `## [X.Y.Z] — YYYY-MM-DD` section with no `## [Unreleased]` remaining and verify with `./scripts/changelog.sh check --version <version>`) before running `./scripts/release.sh` or tagging `v<version>`. See `docs/RELEASING.md`.

## Non-Negotiable Invariants

- **Strictly read-only & zero network:** Never add `URLSession`, `NWConnection`, or destructive filesystem deletion APIs (`removeItem`, `trashItem`, `unlink`, `rmdir`) to `Sources/`. Cleanup stays safe handoff-only unless explicitly architected behind an opt-in preflight flow.
- **Zero cloud hydration:** Default scans are strictly metadata-only (`getattrlistbulk` / `lstat` / `fstatat` with `AT_SYMLINK_NOFOLLOW`). Never open regular-file contents by default; skip `SF_DATALESS` placeholders; keep `.git/HEAD` inspection strictly opt-in (`enableGitInspection == false` by default).
- **SSD endurance & `<1%` idle CPU:**
  - Never weaken SQLite write coalescing (`bucket_history` 5m / 500 MB shift; `current_items` 60m + `stop()`) or incremental FSEvent pacing.
  - Never trigger recursive scans from mega-parent boundaries (`~`, `~/Library`, `~/projects`) — keep `shallowDirectFilesOnly` + `BurstCoalescer.isProtectedBoundary` intact.
  - Keep unit and fuzz tests in memory (`:memory:` SQLite + virtual world doubles). Never hammer the real SSD in tests or fuzzers.
- **APFS accounting honesty:** Derive physical net change, burn alerts, and runway from container telemetry (`APFSContainerSnapshot`), preserve signed APFS shared-block overlap, preserve `(device, inode)` hard-link ownership across incremental rescans, and never cross mount/symlink boundaries (`expectedRootDevice`).
- **Settings & concurrency safety:**
  - Serialize async UI → coordinator syncs (`syncMonitoringSettings`, `syncDiagnosticsLogging`) so rapid clicks never race out of order.
  - Sanitize all `UserDefaults` values on load and write (reject `NaN`, `Infinity`, overflowable `Int64` thresholds, non-toolbar windows, `/`, `~`, `..`, control chars, and canonical duplicates).
  - Keep Developer Diagnostics (`diskpulse.diagnostics.enabled`) **off by default** with zero extra disk writes when disabled.
  - Never leave `print()` or `debugPrint()` in `Sources/`; use `DiagnosticsRecorder` / gated `os.Logger`.
- **Public-repo privacy hygiene:** Never commit personal usernames, real `/Users/<name>/` paths, personal emails, signing Team IDs, or real disk snapshots. Use `--demo` fixtures and `/Users/demo/` or `~/` in tests, docs, and screenshots.

## Testing & Fuzzing Standards

- Any bug fix must include a deterministic regression test before committing.
- Fuzz suites (`BombadilFuzzTests`, `SettingsFuzzTests`) must use deterministic seeded PRNGs (`FUZZ_SEED` / `SETTINGS_FUZZ_SEED`) and run in RAM with zero real-disk churn.
- Concurrency, actor, watcher, or SQLite changes require a Thread Sanitizer pass (`./scripts/check.sh` runs TSan automatically).
- Keep `AppViewModel.applyDockPolicy()` guarded against mutating `NSApp.setActivationPolicy` under `XCTest`.
