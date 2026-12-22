# Changelog

All notable changes to DiskPulse are documented in this file.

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
