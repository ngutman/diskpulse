# DiskPulse

Local-only, read-only-by-default macOS storage radar and interactive snapshot explorer built in native Swift (`SwiftUI`, `AppKit`, `Charts`, `SQLite3`, `FSEvents`, `getattrlistbulk`, and `libproc`).

## Highlights
- **Menu-Bar Glance + Native Dashboard:** Real-time free/used SSD readout in the macOS menu bar paired with a quiet native Dark/Light dashboard.
- **Delta-First (`What Changed`) Default Mode:** Surfaces what grew or shrank across `15m`, `2h`, `24h`, and `7d`, with spike-triggered same-user `libproc` process attribution and explicit confidence labels.
- **Multi-Lens Snapshot Explorer (`Explore`):** Drill into the current storage snapshot by **Purpose**, **Software**, **Location**, **Items**, **Cleanup**, and **Volumes**, switching between **List**, **Spatial Map**, and **Disk Tree** views with cross-filtering breadcrumbs and keyboard navigation.
- **Trends & Alerts:** Native Swift Charts storage history with surge/cleanup annotations, APFS volume breakdown, runway estimates, and configurable free-space, burn-rate, and path/software watchlist alerts.
- **Honest macOS & APFS Accounting:** Physical allocated blocks (`ATTR_FILE_ALLOCSIZE`) vs. logical ceiling for sparse files (`Docker.raw`, `.pvm`), hard-link deduplication by `(dev, ino)`, clone-heavy shared-block caveats (`pnpm/store`, `uv`), zero-hydration cloud placeholder detection (`SF_DATALESS`), local APFS snapshot awareness, and transparent `Coverage` / `Unattributed` reconciliation.
- **100% Local, Low-Impact & Read-Only by Default:** Zero network calls, coalesced SQLite WAL writes to protect SSD endurance, and safe handoffs only (`Reveal in Finder`, `Open Owning App`, `Copy Path`, `Copy Diagnostic Command`), structured around `ItemActionProvider` + `CleanupPreflight` for future opt-in cleanup flows.

## Requirements
- macOS 14.0 (Sonoma) or later
- Xcode 16+ / Swift 6.0+ toolchain (zero external SwiftPM dependencies)

## Quick Start

```bash
# Run the test suite (unit, integration, regression & fuzz tests)
swift test

# Build & sign standalone macOS app bundle (dist/DiskPulse.app)
./scripts/bundle-app.sh release
open dist/DiskPulse.app

# Launch with synthetic demo data (no disk scan required)
./dist/DiskPulse.app/Contents/MacOS/DiskPulse --demo
```

## Code Signing & Folder Permissions (TCC)
`scripts/bundle-app.sh` automatically signs `dist/DiskPulse.app` with your first available `Developer ID Application` or `Apple Development` certificate in Keychain (or specify one via `DISKPULSE_CODESIGN_IDENTITY`), falling back to ad-hoc signing (`-`) if none is installed. Signing with a stable certificate lets macOS remember folder permissions across rebuilds instead of re-prompting on every build.

## Optional: Full Disk Access
DiskPulse works immediately without Full Disk Access—showing APFS container/volume totals, developer workspaces, caches, Docker disk images, and applications. Granting Full Disk Access in **System Settings → Privacy & Security → Full Disk Access** unlocks protected directories (`Mail`, `Messages`, `Photos Library` internals, etc.) and narrows the `Unattributed` reconciliation bucket.

## Developer Diagnostics (Off by Default)
DiskPulse includes an off-by-default diagnostics mode for inspecting live memory footprint, CPU usage, scan timings, FSEvents batches, and SQLite write volume without adding disk writes:
- Press **`⌘⌥D`** (or open **Coverage** → toggle **Developer diagnostics**) to show the **Diagnostics** sheet and export redacted JSON diagnostics.
- Launch with `--diagnostics` to open with diagnostics enabled, or `--verbose-diagnostics` to also stream redacted events to Console.app (`log stream --info --predicate 'subsystem == "com.diskpulse.app"'`).

## Architecture
See [ARCHITECTURE.md](ARCHITECTURE.md) for the module breakdown, APFS accounting model, and design contracts.

## License
MIT License — see [LICENSE](LICENSE).
