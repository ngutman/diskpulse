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
  <img src="https://img.shields.io/badge/Engine-Blood-dc2626?style=flat-square" alt="Powered by Blood" />
  <img src="https://img.shields.io/badge/UI-SwiftUI%20%2B%20AppKit-1f2937?style=flat-square" alt="SwiftUI + AppKit" />
  <img src="https://img.shields.io/badge/Privacy-100%25%20Local%20%C2%B7%20Opt--in%20Cleanup-16a34a?style=flat-square" alt="100% Local · Opt-in cleanup" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-475569?style=flat-square" alt="MIT License" /></a>
</p>

<p align="center">
  <a href="#install">Install</a> &nbsp;·&nbsp;
  <a href="#features">Features</a> &nbsp;·&nbsp;
  <a href="#how-it-compares">How It Compares</a> &nbsp;·&nbsp;
  <a href="#powered-by-blood">Powered by Blood</a> &nbsp;·&nbsp;
  <a href="#apfs--macos-accounting">APFS Accounting</a> &nbsp;·&nbsp;
  <a href="#build-from-source">Build from Source</a> &nbsp;·&nbsp;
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

## Install

Requires **macOS 15.0+ (Apple Silicon)**.

```bash
brew install --cask ngutman/tap/diskpulse
```

Or download the signed and notarized `arm64` DMG from the [latest GitHub release](https://github.com/ngutman/diskpulse/releases/latest) (verify with `shasum -a 256 DiskPulse-*-arm64.dmg` against `SHA256SUMS.txt`), drag **DiskPulse.app** to **Applications**, and launch it to see it in your menu bar.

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

DiskPulse is **read-only by default**; cleanup is strictly opt-in and reviewed before any file is touched:

- **Queue from Explore or quick-picks** — Add files from **Explore → Items** (or open **Clean up** directly for Downloads `.dmg`/`.pkg` installers, Homebrew bottles, and Xcode build logs; system-managed simulator images stay protected).
- **Move to Trash (reversible)** — Keeps files on disk with in-session **Put back** or batch-only permanent deletion. DiskPulse never empties your entire Trash.
- **Delete permanently (explicit)** — Bypasses Trash only after a separate confirmation and reports net APFS container free-space change.
- **Safe by default** — Re-verifies every queued file before acting; files in use, changed targets, symlinks, and cloud placeholders are excluded or skipped. Test safely with `--demo` (never touches real files).

<details>
<summary><strong>Cleanup safety &amp; edge-case details</strong></summary>
<br />
<ul>
  <li><strong>Queue persistence:</strong> Only files you queued and DiskPulse can still verify start checked. Closing the sheet before any action keeps your Explore selections; uncheck items or use <strong>Clear selection</strong> to remove them. The <strong>Advice</strong> view groups storage by general guidance.</li>
  <li><strong>Trash naming &amp; restore:</strong> After closing the sheet, restore files manually from Trash in Finder. If a name already exists in Trash, DiskPulse uses a unique name and shows its location; <strong>Put back</strong> requires the original name to be free.</li>
  <li><strong>Interrupted batches:</strong> If you stop a batch or a file cannot be restored or deleted from Trash, use <strong>Review remaining…</strong> before closing. DiskPulse rechecks unresolved files and requires a new confirmation for permanent deletion.</li>
  <li><strong>Permissions &amp; APFS readings:</strong> Review checks whether DiskPulse can write to Trash without listing its contents. If unavailable, <strong>Move to Trash</strong> is disabled with instructions and DiskPulse never falls back to permanent deletion. Snapshots, shared blocks, and concurrent disk activity can affect net free-space readings.</li>
</ul>
</details>

---

## How It Compares

| Capability | DiskPulse | DaisyDisk | macOS Storage | CleanMyMac |
| --- | :---: | :---: | :---: | :---: |
| Real-time **What Changed** (`15m–7d`) | ✅ | ❌ | ❌ | ❌ |
| Menu-bar radar &amp; burn-rate alerts | ✅ | ❌ | ❌ | 🟡 |
| Honest APFS sparse, clones &amp; zero cloud hydration | ✅ | ✅ | ❌ | ❌ |
| 100% local, open-source, read-only by default | ✅ MIT | 💲 Paid | 🍎 Built-in | 💲 Sub |

---

## Powered by Blood

DiskPulse's core monitoring engine ([`BloodCore/`](BloodCore/)) is written in **[Blood](https://blood-lang.org)** ([`anomalyco/blood`](https://github.com/anomalyco/blood)) — a memory-safe, zero-GC, zero-`unsafe` systems programming language with typed algebraic effects and structured concurrency — compiled to a native ARM64 static library (`libdiskpulse_blood.a`) linked into the macOS Tahoe Glass UI over Blood's `@export` C ABI.

| Rule Classification | Delta Engine | APFS Scanner | Idle Footprint |
| :---: | :---: | :---: | :---: |
| **14.2× faster**<br><sub>9.3× less RAM</sub> | **10.1× faster**<br><sub>3.1× less RAM</sub> | **1.96× faster**<br><sub>−40% user CPU on Data vol</sub> | **71.9 MiB RSS**<br><sub>−12% vs Swift 6</sub> |

<details>
<summary><strong>Full benchmark vs Swift 6 (macOS 15.7.7 Apple Silicon VM)</strong></summary>
<br />

Benchmarked head-to-head against the original Swift 6 (`-O -wmo`) engine vs Blood 0.0.19 (`--release`) inside an isolated **macOS 15.7.7 (Apple Silicon, 4 vCPU, 8 GiB RAM) Tart VM** with 100% byte, hard-link, sparse-file, and UI parity:

| Workload | Swift 6 | Blood 0.0.19 | Gain |
| :--- | ---: | ---: | :--- |
| **Rule Classification**<br><sub>100,000 macOS paths</sub> | 765.7 ms<br><sub>15.1 MiB</sub> | **54.0 ms**<br><sub>1.6 MiB</sub> | **14.2× faster**<br><sub>9.3× less RAM</sub> |
| **Delta Computation**<br><sub>50 × 2,000 items</sub> | 138.5 ms<br><sub>13.6 MiB</sub> | **13.8 ms**<br><sub>4.3 MiB</sub> | **10.1× faster**<br><sub>3.1× less RAM</sub> |
| **In-App APFS Scanner**<br><sub>40,200 files via C ABI</sub> | 33.4 ms | **17.0 ms** | **1.96× faster** |
| **Data Volume Walk**<br><sub>193,470 files</sub> | 2.31 s<br><sub>161 ms CPU · 6.1 MiB</sub> | **1.91 s**<br><sub>97 ms CPU · 4.3 MiB</sub> | **1.21× faster**<br><sub>−40% CPU · −29% RAM</sub> |
| **Live App Idle RSS** | 82.0 MiB | **71.9 MiB** | **−12% RAM** |

</details>

<br />

Huge credit to Kit Langton and the **[Blood](https://blood-lang.org)** / **[Anomaly](https://github.com/anomalyco/blood)** team for building a systems language where zero-allocation work-stealing traversal, typed effect capabilities, and clean C-ABI interop work out of the box.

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

## Build from Source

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

### Benchmark the scanner

From a source checkout on macOS, run `./scripts/benchmark-scanner.sh` to time a metadata-only walk of the Data volume and Nix, if mounted. This uses the terminal's permissions and default exclusions, prints aggregate measurements, and leaves the app database alone.

To compare against another revision, run `./scripts/benchmark-scanner.sh --warmup origin/main` (five full passes including a labeled warmup). See [measurement details](ARCHITECTURE.md#full-scan-scheduling-and-measurement) for how to interpret elapsed time, CPU time, and peak memory.

---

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

## Architecture &amp; License

- See [ARCHITECTURE.md](ARCHITECTURE.md) for the module layout, APFS accounting model, and the opt-in cleanup boundary (`CleanupSession` + `CleanupExecutor`).
- Released under the [MIT License](LICENSE).
