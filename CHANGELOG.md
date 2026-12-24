# Changelog

All notable changes to DiskPulse are documented in this file.

## [0.4.2] — 2026-12-24

### Added
- Zoom and pan the Trends chart to inspect individual readings while keeping the selected time period (#16).

### Changed
- Updated the storage engine to Blood 0.0.22. In paired benchmarks, rule classification and change calculations ran faster, with matching results across all six tested engine operations (#17).

### Fixed
- Prevented parallel tests from overwriting each other’s settings and added checks for outdated engine builds (#17).
- Fixed Homebrew release verification by trusting the DiskPulse tap before auditing the cask.

## [0.4.1] — 2026-12-24

### Added
- **Expanded Cleanup Queue:** Allow queuing protected locations, folders, and outside-home items for cleanup with explicit caution warnings and directory safety preflight checks (#14).
- **Automated Homebrew Cask Release & Verification:** Added `.github/workflows/homebrew-cask.yml` and `scripts/verify-cask.sh` to automatically update `ngutman/homebrew-tap` and verify `brew audit` + `brew install` on every published GitHub Release.

### Changed
- **Verification & CI Performance:** Sped up `scripts/check.sh` gates by ~5× via parallel test execution, fast fixture FD checks, and cached bundle artifacts (#15).
- **Documentation:** Streamlined the README layout (moving Install up and making the Blood benchmark table compact and collapsible) and updated Apple Silicon / Homebrew install instructions.

## [0.4.0] — 2026-12-23

### Added
- **Direct File Cleanup from What Changed & Explore:** Queue eligible user-owned regular files (such as VM disk images, archives, ISOs, and large files under `~`) directly from row `+` controls, context menus, Spacebar shortcut, or the inspector into a new **Added by you** cleanup category with a live staging tray, colliding parent-folder hints, mounted disk-image and open-handle preflight checks, and both **Move to Trash** (with Put Back) and **Delete permanently…** (#13).
- **Changelog & Release Flow (`scripts/changelog.sh`, `docs/RELEASING.md`):** Added `draft`, `release`, `read`, and `check` commands to draft notes from Conventional Commits, finalize dated release sections, bump `Resources/Info.plist`, validate `CHANGELOG.md` in `scripts/check.sh` and `scripts/release.sh`, and generate `RELEASE_NOTES.md` with `--dry-run` support (#12).

### Changed
- **BloodCore & AlertEngine:** Simplified the BloodCore C-ABI and `AlertEngine` batching, and renamed `BloodParityTests` to `BloodCoreTests` (#8).

### Fixed
- **Top Movers & Scanner:** Surface new large movers, stop `ENOTDIR` probe rescan loops, and clarify Top Movers copy (#11).
- **Trends:** Anchored net storage change to the opening baseline median for more accurate trend deltas (#10).
- **What Changed & Menu Bar:** Show "Not in latest scan" for absent baseline movers instead of stale/misleading sizes (#9).

## [0.3.0] — 2026-12-23

### Changed
- **Pure Blood Core Engine (`BloodCore`):** Migrated the core APFS metadata scanner, rule classification engine, delta computation engine, and alert evaluation engine to [Blood](https://github.com/anomalyco/blood) (`libdiskpulse_blood.a`), keeping DiskPulse's native macOS Tahoe Glass SwiftUI/AppKit UI and `libsqlite3` persistence.
- **Performance & Memory (Apple Silicon `arm64`):** ~14× faster rule classification (9.5× less RAM), ~10× faster delta computation (~3.4× less RAM), ~2× faster in-app APFS scans, and ~34–40% lower user CPU / ~30% lower peak RSS on full `/System/Volumes/Data` scans.
- **Apple Silicon (`arm64`) Release Packaging:** `bundle-app.sh` now automatically builds `BloodCore/build/libdiskpulse_blood.a` and packages native `arm64` builds.

### Fixed
- Emit opaque `.app` / `.framework` / `.photoslibrary` / `.xcarchive` bundles as single top-level nodes and attribute depth-1 expanded parent remainders (`Applications · other`, `Library · other`, `Users · other`) instead of rolling them into `Data · other`.
- Preserve descendant FSEvents when a protected mega-parent boundary (`~`, `~/Library`, `/System/Volumes/Data`) receives a simultaneous direct-file event, preventing missed live deltas under shallow boundary scans.
- Handle `SIGTERM` cleanly in the menu-bar (`LSUIElement`) app delegate so coalesced SQLite state (`current_items`, `lastFSEventId`) flushes cleanly on shutdown.

## [0.2.0] — 2026-12-22

### Added
- Select downloaded installers, cached Homebrew bottles and Xcode build logs from Explore or Clean up. Review the exact files before moving them to Trash or confirming permanent deletion.
- Put files back during the same cleanup session. If a new file occupies the original path, DiskPulse preserves it and lets you retry after you resolve the conflict.
- Inspect storage changes in Trends and see recent activity and history for each alert rule.

### Changed
- Full scans can share work inside large folders. Worker counts adapt to available processors and the process limit for open files. Incremental scans keep their existing pacing.
- Added a local scanner benchmark for comparing elapsed time, CPU time, peak memory, and accounting totals against a Git revision.

### Fixed
- Select Explore rows and map tiles on the first click.
- Retry interrupted directory opens and metadata calls while respecting cancellation.

## [0.1.0] — 2026-12-22

First public release of **DiskPulse** — a 100% local, zero-network, read-only-by-default native macOS storage radar and interactive APFS snapshot explorer.

### Highlights
- **Real-Time What Changed (`15m` / `2h` / `24h` / `7d`):** Live delta tracking with sparse deltas, separated accounting/permission-shift reconciliation, and one-click `Reset Baseline`.
- **Multi-Lens Snapshot Explorer:** Drill down by **Purpose**, **Software**, **Location**, **Cleanup**, or **APFS Volume** across **List**, **Spatial Map**, and **Disk Tree** views with full keyboard navigation.
- **Trends, Spikes & Runway:** 30-day Swift Charts history with surge/cleanup markers, APFS volume breakdown, and pace-based runway estimates.
- **Menu-Bar Native (`LSUIElement`):** Lives quietly in the menu bar with a Retina **Minimalist Sector Pie** (`Icon Only`, `Icon + Free`, `Stacked 2-Line`), live Top 5 movers popover, and optional **Show in Dock** toggle.
- **4-Tab Tahoe Glass Settings (`⌘,`):** Configure Dock visibility, Launch at Login, Appearance, default window, Menu Bar readout & purgeable-space mode, incremental scan pacing (`5s` / `12s` / `30s`), custom folder exclusions, opt-in Git worktree metadata inspection, export redaction, and Developer Diagnostics.
- **Honest APFS Accounting & Zero Cloud Hydration:** Accurate physical allocation via `getattrlistbulk` (`ATTR_FILE_ALLOCSIZE`), sparse file cap vs allocated display, `(dev, ino)` hard-link deduplication, signed shared-block overlap reporting, and `SF_DATALESS` cloud placeholder detection with **0 bytes hydrated**.
- **Low-Impact Engine:** `IOPOL_THROTTLE`, bounded parallel initial scan, paced single-threaded incremental FSEvent scans, mega-directory boundary protection, and coalesced SQLite WAL persistence.
- **Smart Alerts & Read-Only Handoffs:** Low free space, burn-rate spike, and path watchlist rules with hysteresis, snooze, macOS notifications, and safe Finder/app handoffs.
- **Developer Diagnostics (`⌘⌥D`):** Off by default with zero extra disk writes; inspect live CPU/RSS/scan/SQLite telemetry and export path-redacted JSON.
- **Universal macOS Binary:** Native `arm64` + `x86_64` Swift 6 build, Developer ID signed and Apple notarized for macOS 14.0+.
