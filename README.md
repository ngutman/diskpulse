<p align="center">
  <img src="docs/assets/app-icon.png" width="88" height="88" alt="DiskPulse app icon" />
</p>

<h1 align="center">DiskPulse</h1>

<p align="center">
  <strong>Know <em>why</em> your Mac SSD just gained 30 GB — in real time, 100% locally.</strong>
</p>

<p align="center">
  <a href="https://github.com/ngutman/diskpulse/releases/latest"><img src="https://img.shields.io/github/v/release/ngutman/diskpulse?style=flat-square&color=3b82f6" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-3b82f6?style=flat-square" alt="macOS 14.0+" />
  <img src="https://img.shields.io/badge/Swift-6%20%C2%B7%20Native-1f2937?style=flat-square" alt="Swift 6 Native" />
  <img src="https://img.shields.io/badge/Privacy-100%25%20Local%20%C2%B7%20Read--Only-16a34a?style=flat-square" alt="100% Local Read-Only" />
  <img src="https://img.shields.io/badge/Dependencies-Zero-334155?style=flat-square" alt="Zero Dependencies" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-475569?style=flat-square" alt="MIT License" /></a>
</p>

<p align="center">
  <a href="#features">Features</a> &nbsp;·&nbsp;
  <a href="#how-it-compares">How It Compares</a> &nbsp;·&nbsp;
  <a href="#apfs--macos-accounting">APFS Accounting</a> &nbsp;·&nbsp;
  <a href="#quick-start">Quick Start</a> &nbsp;·&nbsp;
  <a href="#optional-setup--diagnostics">Diagnostics</a> &nbsp;·&nbsp;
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
  <sub>Native SwiftUI + AppKit · Adaptive Dark &amp; Light modes · Zero network calls · Built for macOS APFS</sub>
</p>

---

## Features

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/explore-map-dark.png" alt="DiskPulse Explore Spatial Map" />
      <br />
      <strong>🗺️ Multi-Lens Snapshot Explorer</strong>
      <br />
      <sub>Drill by Purpose, Software, Location, Cleanup, or APFS Volume across List, Spatial Map, and Disk Tree.</sub>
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
        🔒 <strong>Read-Only Handoffs</strong> — Reveal in Finder, open owning app, or copy diagnostic commands. Never deletes files.
      </p>
    </td>
  </tr>
</table>

---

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

### Download Prebuilt App (macOS 14.0+ · Universal)
1. Download `DiskPulse-0.1.0-universal.dmg` (or `.zip`) from the **[Latest GitHub Release](https://github.com/ngutman/diskpulse/releases/latest)**.
2. Drag **DiskPulse.app** to **Applications** and open it — DiskPulse appears quietly in your menu bar (signed &amp; Apple notarized).
3. *(Optional)* Verify checksums with `shasum -a 256 -c SHA256SUMS.txt`.

### Build from Source

Requires **macOS 14.0+** and **Xcode 16+ / Swift 6.0+** (zero external SwiftPM dependencies).

```bash
# Clone the repository
git clone https://github.com/ngutman/diskpulse.git
cd diskpulse

# Run the test suite (unit, integration, regression & fuzz tests)
swift test

# Build & sign standalone DiskPulse.app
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

## Architecture &amp; License

- See [ARCHITECTURE.md](ARCHITECTURE.md) for the module layout, APFS accounting model, and Phase-2 cleanup expansion boundary (`ItemActionProvider` + `CleanupPreflight`).
- Released under the [MIT License](LICENSE).
