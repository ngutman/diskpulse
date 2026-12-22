# DiskPulse Architecture & Implementation Contract

DiskPulse is a local-only, read-only-by-default macOS storage monitor and explorer built in native Swift (`SwiftUI` + `AppKit` + `Charts` + `SQLite3` + `FSEvents` + `getattrlistbulk` + `libproc`).

## Monitoring data flow

APFS tells DiskPulse how much space the container uses. File scans help explain where that space went. The coordinator keeps any difference visible, even when shared blocks make the sum of file allocations larger than the container reading.

```mermaid
flowchart TD
    events(FSEvents) -->|Changed paths| core[DiskPulseCoordinator]
    core <-->|Scan requests and results| scan[FastFileScanner]
    apfs[APFSVolumeCollector] -->|Container and volume usage| core
    core -->|Publish snapshots| ui[Dashboard and menu bar]
    core -->|Batch writes| db[(SQLite history and inventory)]
```

## Scanner

`DiskPulseCoordinator` chooses the scan scope. A full scan builds a fresh index. After an FSEvents batch, the coordinator selects affected paths and updates the existing index. For example, if a file changes directly under `~/Library` and its subfolders are already indexed, DiskPulse can refresh the direct files without walking every subfolder again.

```mermaid
flowchart TD
    full(Full scan) --> parallel[Share directories across workers]
    update(Targeted directory scan) -->|Protected, already indexed| shallow[Read direct files only]
    update -->|Recursive target| serial[Walk one subtree serially]
    parallel --> metadata[Collect file metadata]
    shallow --> metadata
    serial --> metadata
    metadata --> links[Reconcile hard links]
    links --> summary[ScanSummary]
```

`FastFileScanner` reads directory entries in batches with `getattrlistbulk`. By default it measures files without opening their contents, skips dataless cloud content and stays on the root device. The returned `ScanSummary` includes allocated and logical bytes, placeholder counts and paths where permissions limited coverage.

## Core Product Guarantees
- **100% local:** Zero outbound network calls, zero telemetry, zero path uploads.
- **Read-only monitoring by default.** Only the dedicated, opt-in cleanup sheet can request changes to selected files. Snapshot classifications, alerts, settings, diagnostics and background work grant no authority to remove a file.
- **Session-scoped cleanup.** The first explicit queue action or opening the picker creates one live `CleanupExecutor`. Demo and screenshot views use a separate in-memory actor. See [In-app cleanup](#in-app-cleanup) for the operation boundary.
- **Low-impact SSD & CPU design:**
  - Parallel `getattrlistbulk` traversal throttled with `IOPOL_THROTTLE` and thermal-state backpressure.
  - Incremental `FSEvents` updates use shallow direct-file scans on protected top-level boundaries (`~`, `~/Library`, `~/projects`, `/System/Volumes/Data`, `/nix/store`) and adaptive per-target cooldowns for heavy directories.
  - In production, changed bucket history is normally written every five minutes or after a 500 MB shift in container usage. Current items are normally written hourly. Full reconciliation and clean shutdown flush both.
- **Honest APFS & macOS accounting:**
  - Primary metric is physical allocated bytes (`ATTR_FILE_ALLOCSIZE` / `st_blocks * 512`), with logical bytes (`ATTR_FILE_DATALENGTH`) shown as secondary context for sparse files (`Docker.raw`, `.pvm`).
  - Hard links (`st_nlink > 1`) deduplicated by `(st_dev, st_ino)`.
  - APFS clone-heavy areas (`pnpm/store`, `~/.cache/uv`, Xcode) flagged with shared-block caveats.
  - Dataless cloud placeholders (`SF_DATALESS` or `allocSize == 0 && logicalSize > 0` in CloudStorage/Mobile Documents) are detected via metadata only—never opening file contents (0 hydration).
  - `EACCES`/`EPERM` directories are tracked in `CoverageReport.permissionLimitedPaths` (graceful degradation without Full Disk Access).
  - Unattributed gap between APFS container usage and readable folder totals is surfaced explicitly as `Data volume difference` (or signed `APFS shared-block overlap` when clones cause summed allocations to exceed physical container usage).
  - Process attribution combines structural path ownership with spike-triggered same-user `libproc` open-FD sampling, with explicit confidence levels (`observedOpen`, `pathOwner`, `volumeTelemetry`, `shortLivedUnknown`).

## In-app cleanup

`CleanupSession` serializes the picker, preflight, confirmation, per-file execution and results on the main actor. Approval is specific to a selection and action. Stop prevents the next operation. Trash only acts on files from this session, with no automatic purge or scheduled retry. After file changes the coordinator refreshes affected folders and APFS telemetry through its existing worker. Unrelated FSEvents retain their ordinary cooldowns. A fresh APFS measurement before and after permanent removal provides an independent, signed container delta.

`CleanupExecutor` owns the file identities behind opaque IDs. It inspects direct children of Downloads and the Homebrew downloads cache, plus individual Xcode project build-log directories. Browsing is limited to 200 matching Xcode projects and 12,000 entries per category. Explicit selections receive separate identity checks even beyond these limits. Metadata checks exclude unsafe file types, placeholders, symlinks, hard links and device changes. Review and execution use fresh process checks and mounted-image metadata. These are point-in-time checks. The app cannot prevent every concurrent write or guarantee visibility into inaccessible processes.

An injectable store backs each cleanup draft. Dismissing an unused picker preserves only the still-selected Explore picks. A new review is required every time. An Explore selection captures the file fingerprint and parent identity. Discovery must match both to reuse its opaque ID. Adding a file gives no execution authority. Review checks up to four files concurrently and preserves selection order. Concurrent disk-image checks share an in-flight probe. Execution always rechecks mounts. Writes remain serial. On macOS 27 with a supporting SDK, permanent removal uses the atomic kernel busy check at unlink. Other systems and all moves repeat the process check after claiming the file.

Settings changes revoke the open review and stop the batch. The executor synchronizes both the original and current path exclusions with each move and permanent removal. Normal quit waits for the active operation and any rollback. Failed or stopped Trash actions retain the unresolved IDs for explicit rechecking. Permanent removal always requires fresh confirmation after a retry.

Review checks write and search access to Trash. Cleanup opens the Trash directory with `O_SEARCH` and addresses only specific names. It never enumerates Trash. A colliding Trash name receives a UUID suffix and the executor tracks the exact new name for subsequent checks, restore and deletion. Restore never chooses a different destination. A failed verification after a completed move requires manual recovery and leaves the retry list.

macOS may update status-change time (ctime) after a move into Trash. For a file moved by this session, cleanup accepts a ctime difference only when the APFS write generation (`ATTR_CMN_GEN_COUNT`) on the pinned file and all other fingerprint fields still match. Without a recorded counter, the full timestamp must match. A counter that becomes unavailable blocks the operation. Original selections always require exact timestamps. The final claim check repeats the generation check when available.

Moves use open directory descriptors and exclusive destinations. Every operation first claims the entry in a private sibling directory, checks the captured identity against the pinned file and repeats the open-file check. Only a verified entry can be moved to its destination or removed. A failure while the file is held triggers a non-overwriting return attempt. A collision leaves the file in place and reports its location. Once a move succeeds, DiskPulse never rolls a public path back because it may already contain another file. An abrupt process or system failure during the claim can leave a hidden `.diskpulse-<UUID>` folder beside the source. No startup task deletes these folders. An adversarial process with the same user privileges can interfere with the private directory.

Run `swift test --filter Cleanup` for the in-memory state machine, seeded fuzzing (`FUZZ_SEED`) and isolated filesystem end-to-end tests. Only debug tests have the fixture initializer. The gate confines filesystem operations to the executor, runs cleanup under TSan and renders synthetic Explore, picker and confirmation views. Run `CLEANUP_BENCHMARK=1 swift test --filter CleanupE2ETests.testFourFileBenchmark` to time seven four-file batches per extension. This measures review and confirmed deletion separately, including live APFS readings and disk image checks on tiny disposable fixtures.

## Full-scan scheduling and measurement

### Work sharing and resource limits

`FastFileScanner` reads metadata on utility-priority tasks. The initial worker count is half the active CPU count, rounded down and clamped to 2–6. The process soft limit for open files caps this further at one worker per 64 descriptors, with a minimum of one. For example, a 256-descriptor limit allows at most four workers. This heuristic leaves headroom for recursive walks and other app activity. Extremely deep trees or unrelated descriptor use can still exhaust the process limit.

Each worker reuses a 128 KiB buffer and restores the thread’s I/O policy before suspending. A shared queue lets idle workers pick up child directories through depth seven. The scheduler counts pending directories, limits queued batches separately, and keeps top levels and partition boundaries eligible to split when the queue is busy. Workers walk deeper trees and opaque packages locally. Sibling jobs share one open directory descriptor. Parent bookkeeping retains only metadata once the jobs finish. Interrupted opens and metadata calls retry after checking cancellation.

The coordinator keeps incremental scans serial. Protected boundaries with indexed descendants use a shallow scan of direct files. A recursive scan with zero detail depth also stays serial so all files share one inode budget.

### Accounting across jobs

The task-group consumer joins each directory after its last child finishes. A parent’s `· other` row contains only files that did not get a separate row. Where inode retention is enabled, top-level directories and top-level folders in each Data-volume home have independent budgets of 100,000 single-link inodes. Splitting a partition into jobs does not multiply its budget.

After the walk, the scanner reconciles hard links across rows on the same device. It visits direct links in path order before links rolled up from small child folders. If removing duplicate charges puts a file or folder below the display threshold, the scanner rebuilds parent remainders from saved metadata, moving the corresponding inode records with the bytes. Logical size and file count still include every link. The regression fixtures compare serial and parallel row placement and ownership.

### Reproducing measurements

Run `./scripts/benchmark-scanner.sh` for one optimized scan of Data and, when present, Nix. Run `./scripts/benchmark-scanner.sh --warmup <revision>` to compare the scanner from a compatible Git revision with the working tree. Both builds use the current models, rules, and driver. The labeled warmup uses the baseline build. Exclude it when averaging the next four passes, which run in baseline/current/current/baseline order.

Each root runs in a fresh process. The driver enables progress callbacks and inode retention, checks for duplicate paths, and verifies that row counts and byte totals add up. It reports elapsed seconds, user and system CPU seconds, peak resident memory in MiB, and aggregate coverage and ownership counts. CPU time is the sum of user and system time across threads. Compare both time and resource use under similar system load. Live files, permissions, and cache state can change between passes. The benchmark excludes the app UI, classification, and database writes.

## Visual Design System ("Tahoe Glass")
Key UI decisions:
- **Navigation:** Unified macOS toolbar with clean top segmented bar: `What Changed` (default) · `Explore` · `Trends` · `Alerts`.
- **Time window switcher:** `15m` · `2h` · `24h` · `7d` in toolbar.
- **Persistent Capacity Bar:** Segmented by `PurposeCategory`, hatched overlay on categories that grew in the active window, clickable segments jump directly into `Explore` filtered to that purpose.
- **`What Changed` (default):** Top movers list + Right Contextual Inspector.
- **`Explore` (on-demand current snapshot):** 6 grouping pills (`Purpose`, `Software`, `Location`, `Items`, `Advice`, `Volumes`) + search filter + 3 visual modes (`List`, `Map`, `Tree`) + drill-down breadcrumbs & cross-filtering + Group/Item Inspector.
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
