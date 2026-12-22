# DiskPulse Architecture & Implementation Contract

DiskPulse is a local-only, read-only-by-default macOS storage monitor and explorer built in native Swift (`SwiftUI` + `AppKit` + `Charts` + `SQLite3` + `FSEvents` + `getattrlistbulk` + `libproc`).

## Core Product Guarantees
- **100% local:** Zero outbound network calls, zero telemetry, zero path uploads.
- **Read-only by default:** Only writes app state inside `~/Library/Application Support/DiskPulse/` (and user-chosen export destinations). Never deletes or modifies user files in MVP.
- **Easy Phase-2 cleanup expansion:** Every item resolves through `ItemActionProvider` + `CleanupPreflight`. MVP exposes safe handoffs (`Reveal in Finder`, `Open Owning App`, `Copy Path`, `Copy Diagnostic Command`) and surfaces a visible read-only slot (`Stage clear (Read-Only)`) wired to preflight models so opt-in Trash/prune actions plug in cleanly later.
- **Low-impact SSD & CPU design:**
  - Parallel `getattrlistbulk` traversal throttled with `IOPOL_THROTTLE` and thermal-state backpressure.
  - Incremental `FSEvents` updates use shallow direct-file scans on protected top-level boundaries (`~`, `~/Library`, `~/projects`, `/System/Volumes/Data`, `/nix/store`) and adaptive per-target cooldowns for heavy directories.
  - SQLite WAL persistence coalesces on-disk writes to 5-minute intervals (flushing immediately on full reconciliation, `>= 50 MB` shifts, or clean shutdown) with `PRAGMA temp_store=MEMORY`.
- **Honest APFS & macOS accounting:**
  - Primary metric is physical allocated bytes (`ATTR_FILE_ALLOCSIZE` / `st_blocks * 512`), with logical bytes (`ATTR_FILE_DATALENGTH`) shown as secondary context for sparse files (`Docker.raw`, `.pvm`).
  - Hard links (`st_nlink > 1`) deduplicated by `(st_dev, st_ino)`.
  - APFS clone-heavy areas (`pnpm/store`, `~/.cache/uv`, Xcode) flagged with shared-block caveats.
  - Dataless cloud placeholders (`SF_DATALESS` or `allocSize == 0 && logicalSize > 0` in CloudStorage/Mobile Documents) are detected via metadata only—never opening file contents (0 hydration).
  - `EACCES`/`EPERM` directories are tracked in `CoverageReport.permissionLimitedPaths` (graceful degradation without Full Disk Access).
  - Unattributed gap between APFS container usage and readable folder totals is surfaced explicitly as `Data volume difference` (or signed `APFS shared-block overlap` when clones cause summed allocations to exceed physical container usage).
  - Process attribution combines structural path ownership with spike-triggered same-user `libproc` open-FD sampling, with explicit confidence levels (`observedOpen`, `pathOwner`, `volumeTelemetry`, `shortLivedUnknown`).

## Visual Design System ("Tahoe Glass")
Key UI decisions:
- **Navigation:** Unified macOS toolbar with clean top segmented bar: `What Changed` (default) · `Explore` · `Trends` · `Alerts`.
- **Time window switcher:** `15m` · `2h` · `24h` · `7d` in toolbar.
- **Persistent Capacity Bar:** Segmented by `PurposeCategory`, hatched overlay on categories that grew in the active window, clickable segments jump directly into `Explore` filtered to that purpose.
- **`What Changed` (default):** Top movers list + Right Contextual Inspector.
- **`Explore` (on-demand current snapshot):** 6 grouping pills (`Purpose`, `Software`, `Location`, `Items`, `Cleanup`, `Volumes`) + search filter + 3 visual modes (`List`, `Map`, `Tree`) + drill-down breadcrumbs & cross-filtering + Group/Item Inspector.
- **`Trends`:** Native `Swift Charts` area+line storage history chart with cleanup/spike annotations + 7-day net, fastest grower, and runway cards + APFS volume breakdown.
- **`Alerts`:** Configurable free-space floor, burn-rate spike, and path/software watchlists (`Docker.raw`, `~/Library/Developer/Xcode/DerivedData`, or custom paths) with toggles, threshold controls, cooldowns, and alert history.
- **`MenuBarExtra`:** Compact status readout + Popover with mini capacity bar, time switcher, Top 5 movers, watcher status, and dual jump buttons (`What Changed ↗` + `Explore Snapshot`).
- **Off-by-default Developer Diagnostics:** Zero-disk-write 200-event in-memory flight recorder + live memory/CPU/scan/FSEvents/SQLite telemetry sheet toggled via `⌘⌥D`, the Coverage sheet, or `--diagnostics`.
- **Aesthetic:** Quiet, refined macOS utility craft. Tabular numbers everywhere, hairline borders, adaptive Dark & Light modes, warm amber/terracotta reserved strictly for storage growth & active alerts, calm emerald for reclaimed space, muted slate/indigo/teal/sandstone for categories.

## Target Layout
- `Sources/DiskPulseCore/Models/`: `StorageModels.swift`, `ItemAction.swift`, `Protocols.swift`
- `Sources/DiskPulseCore/Telemetry/`: `APFSVolumeCollector.swift`
- `Sources/DiskPulseCore/Scanner/`: `FastFileScanner.swift`
- `Sources/DiskPulseCore/Watcher/`: `FSEventsWatcher.swift`, `ProcessAttributionSampler.swift`
- `Sources/DiskPulseCore/Classification/`: `RuleEngine.swift`, `DefaultRulePack.swift`
- `Sources/DiskPulseCore/Persistence/`: `StorageDatabase.swift`
- `Sources/DiskPulseCore/Engine/`: `DeltaEngine.swift`, `AlertEngine.swift`, `ReportExporter.swift`, `DiagnosticsRecorder.swift`, `DiskPulseCoordinator.swift`
- `Sources/DiskPulse/`: `App/`, `Theme/`, `MenuBar/`, `Dashboard/`, `Components/`
- `Tests/DiskPulseTests/`: Unit, integration, regression, and property-based fuzz tests
