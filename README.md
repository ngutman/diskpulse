<p align="center">
  <img src="docs/assets/app-icon.png" width="88" height="88" alt="DiskPulse app icon" />
</p>

<h1 align="center">DiskPulse</h1>

<p align="center">
  <strong>Know <em>why</em> your Mac SSD just gained 30 GB — in real time, 100% locally.</strong>
</p>

<p align="center">
  <a href="https://github.com/ngutman/diskpulse/releases/latest"><img src="https://img.shields.io/github/v/release/ngutman/diskpulse?style=flat-square&color=3b82f6" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-15.0%2B%20%C2%B7%20Apple%20Silicon-3b82f6?style=flat-square" alt="macOS 15.0+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Engine-Blood%200.0.19-dc2626?style=flat-square" alt="Powered by Blood" />
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-1f2937?style=flat-square" alt="SwiftUI + AppKit" />
  <img src="https://img.shields.io/badge/Privacy-100%25%20Local%20%C2%B7%20Opt--in%20Cleanup-16a34a?style=flat-square" alt="100% Local · Opt-in cleanup" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-475569?style=flat-square" alt="MIT License" /></a>
</p>

<p align="center">
  <a href="#powered-by-blood">Powered by Blood</a> &nbsp;·&nbsp;
  <a href="#features">Features</a> &nbsp;·&nbsp;
  <a href="#how-it-compares">How It Compares</a> &nbsp;·&nbsp;
  <a href="#apfs--macos-accounting">APFS Accounting</a> &nbsp;·&nbsp;
  <a href="#quick-start">Quick Start</a> &nbsp;·&nbsp;
  <a href="ARCHITECTURE.md">Architecture</a>
</p>

<br />

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.png" />
    <img src="docs/assets/hero-dark.png" width="100%" alt="DiskPulse What Changed dashboard" />
  </picture>
</p>

<p align="center">
  <sub>Powered by <a href="https://blood-lang.org">Blood</a> core engine · Native SwiftUI + AppKit Tahoe Glass UI · Zero network calls · Built for macOS APFS</sub>
</p>

---

## Powered by Blood

DiskPulse's core monitoring engine ([`BloodCore/`](BloodCore/)) is written in **[Blood](https://blood-lang.org)** ([`anomalyco/blood`](https://github.com/anomalyco/blood)) — a memory-safe, zero-GC, zero-`unsafe` systems programming language with typed algebraic effects and structured concurrency — compiled to a native ARM64 static library (`libdiskpulse_blood.a`) linked into the macOS Tahoe Glass UI over Blood's `@export` C ABI.

Benchmarked head-to-head against the original Swift 6 (`-O -wmo`) engine inside an isolated **macOS 15.7.7 (Apple Silicon, 4 vCPU, 8 GiB RAM) Tart VM** with 100% byte, hard-link, sparse-file, and UI parity:

| Workload | Swift 6 (`-O -wmo`) | Blood 0.0.19 (`--release`) | Improvement |
| :--- | ---: | ---: | :--- |
| **Rule Classification** (100,000 macOS paths) | 765.7 ms · 15.1 MiB | **54.0 ms · 1.6 MiB** | **14.2× faster · 9.3× less RAM** |
| **Delta Computation** (50 × 2,000 items) | 138.5 ms · 13.6 MiB | **13.8 ms · 4.3 MiB** | **10.1× faster · 3.1× less RAM** |
| **In-App APFS Scanner** (40,200 files via C ABI) | 33.4 ms | **17.0 ms** | **1.96× faster** |
| **Real `/System/Volumes/Data`** (193,470 files) | 2.31 s · 161 ms user · 6.1 MiB | **1.91 s · 97 ms user · 4.3 MiB** | **1.21× faster · −40% user CPU · −29% RAM** |
| **Live App Idle RSS** | 82.0 MiB | **71.9 MiB** | **−12% footprint** |

Huge credit to Kit Langton and the **[Blood](https://blood-lang.org)** / **[Anomaly](https://github.com/anomalyco/blood)** team for building a systems language where zero-allocation work-stealing traversal, typed effect capabilities, and clean C-ABI interop work out of the box.

---

## Features

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/explore-map-dark.png" alt="DiskPulse Explore Spatial Map" />
      <br />
      <strong>🗺️ Multi-Lens Snapshot Explorer</strong>
      <br />
      <sub>Drill by Purpose, Software, Location, Advice, or APFS Volume across List, Spatial Map, and Disk Tree.</sub>
    </td>
    <td width="50%" valign="top">
      <img src="docs/assets/trends-dark.png" alt="DiskPulse Storage Trends" />
      <br />
      <strong>📈 Trends, Spikes &amp; Runway</strong>
      <br />
      <sub>30-day Swift Charts history with surge/cleanup markers, volume breakdown, and pace-based runway.</sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td width="34%" align="center" valign="middle">
      <img src="docs/assets/menubar-dark.png" width="230" alt="DiskPulse Menu Bar Popover" />
    </td>
    <td width="66%" valign="middle">
      <h3>Menu-Bar Native · Zero Dock Clutter</h3>
      <p>
        🥧 <strong>Minimalist Sector Pie</strong> — Lives quietly in your menu bar (hidden from Dock by default) with live Top 5 movers across <code>15m / 2h / 24h / 7d</code>.<br /><br />
        🎯 <strong>Process Attribution</strong> — Spike-triggered <code>libproc</code> checks flag active writers like <code>Docker</code> with explicit confidence badges.<br /><br />
        🔔 <strong>Smart Alerts</strong> — Low free space, burn-rate spikes, and custom path watchlists with hysteresis and snooze.<br /><br />
        🔒 <strong>Opt-in space cleanup</strong> — Select local files, review their paths and move them to Trash or confirm permanent deletion.
      </p>
    </td>
  </tr>
</table>

---

## Clean up space

Select a file in **Explore → Items** and click **Add to cleanup** in the inspector. Keep browsing to add more, or click **Remove from cleanup** to undo a selection. The dashboard’s **Clean up** button shows the count and opens the picker. Only files you queued and DiskPulse can still verify start checked. Closing before any file action keeps your Explore selections. Uncheck files or use **Clear selection** to remove them from the queue. The **Advice** view groups storage by general guidance.

You can also open **Clean up** directly. It lists local disk images and flat installer packages directly in Downloads, Homebrew bottle downloads and Xcode build activity logs. System-managed simulator images stay protected. Check the full paths in **Review cleanup** before continuing.

- **Move to Trash** keeps the files on disk. Use **Put back** in the same session to restore them, or delete only this batch permanently. After closing the sheet, restore files manually by dragging them out of Trash in Finder. If a name already exists in Trash, DiskPulse uses a unique name and shows its location. Put back always requires the original name to be free. DiskPulse never empties your entire Trash.
- If you stop a batch or a file cannot be restored or deleted from Trash, use **Review remaining…** before closing. DiskPulse rechecks unresolved files and requires a new confirmation for permanent deletion.
- **Delete permanently** bypasses Trash when used directly. This requires a separate confirmation and cannot be undone. The results show net free-space change across the APFS container. Snapshots, shared blocks and other disk activity can affect the reading.
- Review checks whether DiskPulse can write to Trash without listing its contents. If it is unavailable, DiskPulse disables **Move to Trash** and explains how to check permissions. DiskPulse never switches from a failed move to permanent deletion. Files in use, changed targets, links and cloud placeholders are excluded or skipped.

Try the workflow with synthetic data using `--demo`. Demo cleanup never touches your files.

## How It Compares

| Capability | DiskPulse | DaisyDisk | macOS Storage | CleanMyMac |
| --- | :---: | :---: | :---: | :---: |
| Real-time **What Changed** (`15m–7d`) | ✅ | ❌ | ❌ | ❌ |
| Menu-bar radar &amp; burn-rate alerts | ✅ | ❌ | ❌ | 🟡 |
| Honest APFS sparse, clones &amp; zero cloud hydration | ✅ | ✅ | ❌ | ❌ |
| 100% local, open-source, read-only by default | ✅ MIT | 💲 Paid | 🍎 Built-in | 💲 Sub |

---

## APFS &amp; macOS Accounting

<table>
  <tbody>
    <tr>
      <td nowrap><strong>📦 Sparse Files</strong></td>
      <td>Reports real allocated blocks (<code>ATTR_FILE_ALLOCSIZE</code>) alongside logical cap for <code>Docker.raw</code> and <code>.pvm</code> images.</td>
    </tr>
    <tr>
      <td nowrap><strong>☁️ Cloud Files</strong></td>
      <td>Detects <code>SF_DATALESS</code> placeholders from metadata only — <strong>0 bytes hydrated</strong>.</td>
    </tr>
    <tr>
      <td nowrap><strong>🔗 Clones &amp; Links</strong></td>
      <td>Deduplicates hard links by <code>(dev, ino)</code> and surfaces APFS shared-block overlap on <code>pnpm</code>, <code>uv</code>, and Xcode.</td>
    </tr>
    <tr>
      <td nowrap><strong>🛡️ Coverage</strong></td>
      <td>Tracks <code>EPERM</code> folders &amp; permission shifts transparently instead of showing fake deletions or hiding in "System Data".</td>
    </tr>
    <tr>
      <td nowrap><strong>⚡ Low Impact</strong></td>
      <td>Full scans share directory work across a bounded pool with <code>IOPOL_THROTTLE</code>. Incremental scans stay serial and paced. SQLite writes are coalesced.</td>
    </tr>
  </tbody>
</table>

---

## Quick Start

### Install (macOS 15.0+ · Apple Silicon)

With Homebrew:

```bash
brew install --cask ngutman/tap/diskpulse
```

Or download the signed and notarized `arm64` DMG from the [latest GitHub release](https://github.com/ngutman/diskpulse/releases/latest).
To verify the download, compare `shasum -a 256 DiskPulse-*-arm64.dmg` with the matching entry in `SHA256SUMS.txt`.
Open the DMG and drag **DiskPulse.app** to **Applications**.

Launch **DiskPulse** from Applications to see it in your menu bar.

### Build from Source

Requires **macOS 15.0+ (Apple Silicon)**, **Xcode 16+ / Swift 6.0+**, and the **[Blood](https://blood-lang.org) toolchain** (`anomalyco/blood`).

```bash
# 1. Install the Blood toolchain (once)
curl -fsSL https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh | sh
export PATH="$HOME/.blood/bin:$PATH"

# 2. Clone the repository
git clone https://github.com/ngutman/diskpulse.git
cd diskpulse

# 3. Test & build the Blood core static library
(cd BloodCore && blood test && mkdir -p build && \
  blood build diskpulse_blood --release --emit staticlib --emit-header build/diskpulse_blood.h -o build/libdiskpulse_blood.a)

# 4. Run the full test suite (unit, integration, regression & fuzz tests)
swift test

# 5. Build & sign standalone DiskPulse.app
./scripts/bundle-app.sh release
open dist/DiskPulse.app

# Optional: launch with synthetic 1 TB demo data (instant preview, no disk scan)
./dist/DiskPulse.app/Contents/MacOS/DiskPulse --demo
```

---

## Benchmark the scanner

From a source checkout on macOS, run `./scripts/benchmark-scanner.sh` to time a metadata-only walk of the Data volume and Nix, if mounted. This uses the terminal’s permissions and the default exclusions. It prints aggregate measurements and leaves the app database alone.

To compare against a compatible revision, run `./scripts/benchmark-scanner.sh --warmup origin/main`. This performs five full passes, including a labeled warmup that you can exclude from the comparison. Compare elapsed time alongside CPU time and peak memory. [Measurement details](ARCHITECTURE.md#full-scan-scheduling-and-measurement) explain how to interpret the results.

## Optional Setup &amp; Diagnostics

<details>
<summary><strong>Full Disk Access (optional)</strong></summary>
<br />
DiskPulse works immediately without Full Disk Access — showing APFS container/volume totals, developer workspaces, worktrees, caches, Docker disk images, and applications. Granting Full Disk Access in <strong>System Settings → Privacy &amp; Security → Full Disk Access</strong> unlocks protected directories (<code>Mail</code>, <code>Messages</code>, <code>Photos Library</code> internals) and narrows the <em>Unattributed</em> reconciliation bucket.
</details>

<details>
<summary><strong>Stable Code Signing (avoid repeated folder prompts across rebuilds)</strong></summary>
<br />
<code>scripts/bundle-app.sh</code> automatically signs <code>dist/DiskPulse.app</code> using your first available <code>Developer ID Application</code> or <code>Apple Development</code> certificate in Keychain (or specify one via <code>DISKPULSE_CODESIGN_IDENTITY</code>), falling back to ad-hoc signing (<code>-</code>) if none is installed. Signing with a stable certificate lets macOS TCC remember folder approvals across rebuilds.
</details>

<details>
<summary><strong>Developer Diagnostics (off by default · ⌘⌥D)</strong></summary>
<br />
DiskPulse ships with an off-by-default diagnostics flight recorder for inspecting live memory footprint, CPU usage, scan timings, FSEvents batches, and SQLite write volume without adding extra disk writes:
<ul>
  <li>Press <code>⌘⌥D</code> (or open <strong>Settings → Privacy &amp; Diagnostics</strong>) to open the <strong>Diagnostics</strong> sheet and export path-redacted JSON telemetry.</li>
  <li>Launch with <code>--diagnostics</code> to start with diagnostics enabled, or <code>--verbose-diagnostics</code> to stream redacted events to Console.app via <code>log stream --info --predicate 'subsystem == "com.diskpulse.app"'</code>.</li>
</ul>
</details>

---

## Credits, Architecture &amp; License

- Core storage scanning, classification, delta, and alert engines are built with **[Blood](https://blood-lang.org)** ([`anomalyco/blood`](https://github.com/anomalyco/blood)).
- See [ARCHITECTURE.md](ARCHITECTURE.md) for the module layout, APFS accounting model, and the opt-in cleanup boundary (`CleanupSession` + `CleanupExecutor`).
- Released under the [MIT License](LICENSE).
