<p align="center">
  <img src="docs/assets/app-icon.png" width="88" height="88" alt="DiskPulse app icon" />
</p>

<h1 align="center">DiskPulse</h1>

<p align="center">
  <strong>Know <em>why</em> your Mac SSD just gained 30 GB — in real time, 100% locally.</strong>
</p>

<p align="center">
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

Most disk utilities only tell you **what is big right now**. DiskPulse starts with **What Changed** — continuously tracking your internal APFS container with `FSEvents`, `getattrlistbulk`, and same-user `libproc` so you can trace sudden storage spikes directly to a growing `Docker.raw`, Xcode `DerivedData`, git worktree, or cache.

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/assets/explore-map-dark.png" alt="DiskPulse Explore Spatial Map" />
      <br />
      <strong>Multi-Lens Snapshot Explorer</strong>
      <br />
      <sub>Switch from <strong>What Changed</strong> to <strong>Explore</strong> anytime. Drill into your full snapshot by Purpose, Software, Location, Items, Cleanup tier, or APFS Volume across List, Spatial Map, and Disk Tree views with keyboard navigation.</sub>
    </td>
    <td width="50%" valign="top">
      <img src="docs/assets/trends-dark.png" alt="DiskPulse Storage Trends" />
      <br />
      <strong>Storage Trends &amp; Runway</strong>
      <br />
      <sub>Native Swift Charts history with surge and cleanup annotations, per-APFS-volume breakdown, and pace-based runway estimates backed by a coalesced local SQLite WAL database.</sub>
    </td>
  </tr>
</table>

<table>
  <tr>
    <td width="38%" align="center" valign="middle">
      <img src="docs/assets/menubar-dark.png" width="270" alt="DiskPulse Menu Bar Popover" />
    </td>
    <td width="62%" valign="middle">
      <h3>Menu-Bar Glance &amp; Live Alerts</h3>
      <ul>
        <li><strong>Always-available free-space readout</strong> in the macOS menu bar with a live popover showing capacity split and Top 5 movers across <code>15m</code>, <code>2h</code>, <code>24h</code>, and <code>7d</code>.</li>
        <li><strong>Spike-triggered process attribution</strong> via same-user <code>libproc</code> open-descriptor sampling with explicit confidence labels (<code>Observed open</code>, <code>Path owner</code>, <code>APFS telemetry</code>).</li>
        <li><strong>Configurable alerts</strong> with hysteresis and snoozing for low free space, rapid burn-rate spikes, and custom path/software watchlists (e.g. <code>Docker.raw</code>, <code>DerivedData</code>).</li>
        <li><strong>Read-only by default:</strong> safe handoffs only (<em>Reveal in Finder</em>, <em>Open Owning App</em>, <em>Copy Path</em>, <em>Copy Diagnostic Command</em>) — never deletes user files.</li>
      </ul>
    </td>
  </tr>
</table>

---

## How It Compares

| Capability | DiskPulse | DaisyDisk | macOS Storage | CleanMyMac |
| --- | :---: | :---: | :---: | :---: |
| Tracks **what changed** over `15m / 2h / 24h / 7d` | **✓ Real-time** | ✗ Static scan | ✗ | ✗ |
| Menu-bar free-space &amp; burn-rate alerts | **✓ Native** | ✗ | ✗ | Partial |
| Honest APFS sparse, clone, hard-link &amp; zero cloud hydration | **✓ Explicit** | ✓ Good | Opaque "System Data" | Opaque |
| 100% local, open-source, read-only by default | **✓ MIT** | Paid closed | Built-in | Subscription |

---

## APFS &amp; macOS Accounting

| Guarantee | How DiskPulse Handles It |
| --- | --- |
| **Physical vs. Logical** | Measures physical allocated blocks (`ATTR_FILE_ALLOCSIZE` / `st_blocks * 512`) alongside logical ceiling for sparse files (`Docker.raw`, `.pvm`). |
| **Zero Cloud Hydration** | Detects `SF_DATALESS` cloud placeholders from metadata only — never opens regular file contents. |
| **Hard Links &amp; APFS Clones** | Deduplicates hard links by `(st_dev, st_ino)` and flags clone-heavy stores (`pnpm/store`, `~/.cache/uv`, Xcode) with signed shared-block overlap reporting. |
| **Honest Coverage** | Unreadable `EACCES`/`EPERM` paths and permission shifts are surfaced transparently under **Coverage** instead of showing fake deletions or hiding inside "System Data". |
| **Low-Impact SSD &amp; CPU** | `IOPOL_THROTTLE` + thermal backoff, paced single-threaded incremental scans, shallow direct-file checks on top-level roots, sparse deltas, and coalesced SQLite WAL writes. |

---

## Quick Start

### Requirements
- **macOS 14.0 (Sonoma)** or later
- **Xcode 16+** / **Swift 6.0+** toolchain (zero external SwiftPM dependencies)

### Build &amp; Run

```bash
# Clone the repository
git clone https://github.com/ngutman/diskpulse.git
cd diskpulse

# Run the test suite (67 unit, integration, regression & fuzz tests)
swift test

# Build & sign standalone DiskPulse.app
./scripts/bundle-app.sh release
open dist/DiskPulse.app

# Optional: launch with synthetic 1 TB demo data (instant preview, no disk scan)
./dist/DiskPulse.app/Contents/MacOS/DiskPulse --demo
```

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
  <li>Press <code>⌘⌥D</code> (or open <strong>Coverage</strong> → toggle <strong>Developer diagnostics</strong>) to open the <strong>Diagnostics</strong> sheet and export path-redacted JSON telemetry.</li>
  <li>Launch with <code>--diagnostics</code> to start with diagnostics enabled, or <code>--verbose-diagnostics</code> to stream redacted events to Console.app via <code>log stream --info --predicate 'subsystem == "com.diskpulse.app"'</code>.</li>
</ul>
</details>

---

## Architecture &amp; License

- See [ARCHITECTURE.md](ARCHITECTURE.md) for the module layout, APFS accounting model, and Phase-2 cleanup expansion boundary (`ItemActionProvider` + `CleanupPreflight`).
- Released under the [MIT License](LICENSE).
