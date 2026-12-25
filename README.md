<div align="center">

<img src="TidalDrift/PressKit/Screenshots/TidalDrift-Icon-256.png" alt="TidalDrift logo" width="128" height="128">

# TidalDrift

**Ultra-low-latency Metal screen streaming, instant menu bar discovery, and encrypted LAN file transfer for macOS, iOS, and Linux.**

[![Release](https://img.shields.io/github/v/release/goldberg-consulting/measured.one.tidaldrift?label=release&style=flat-square)](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-0A84FF?style=flat-square)](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest)
[![Apple Silicon & Intel](https://img.shields.io/badge/arch-Apple%20Silicon%20%26%20Intel-1D1D1F?style=flat-square)](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest)
[![Zero SwiftPM Dependencies](https://img.shields.io/badge/SwiftPM%20deps-0-34C759?style=flat-square)](TidalDrift/Package.swift)
[![MIT License](https://img.shields.io/badge/license-MIT-5856D6?style=flat-square)](LICENSE)

[Download](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest) · [Getting Started](docs/GETTING_STARTED.md) · [Documentation](docs/README.md) · [iOS & iPadOS](Mobile/README.md) · [Report an Issue](https://github.com/goldberg-consulting/measured.one.tidaldrift/issues)

</div>

---

TidalDrift brings every computer on your local network into a single macOS menu bar popover. Stream a Mac desktop or single app window at up to 120 Hz over native Metal, mirror an iPhone or iPad screen to your Mac, open VNC, SMB, or SSH sessions in one click, or send encrypted file batches across your LAN—built in Swift and SwiftUI on Apple frameworks with zero third-party Swift package dependencies.

## Install

Current release: **[v1.12.2](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.12.2)** · Requires **macOS 13 Ventura or later** on Apple Silicon or Intel.

### Homebrew (recommended)

```bash
brew install --cask goldberg-consulting/tap/tidaldrift
```

Upgrade to the latest release (`v1.12.2`):

```bash
brew update && brew upgrade --cask tidaldrift
```

If Homebrew prompts for tap trust, run `brew trust --cask goldberg-consulting/tap/tidaldrift` and re-run the install command.

### Direct Download

Download the latest signed DMG (and optional `tidaldrift-pi` Linux `.deb` companion) from [GitHub Releases](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest), drag **TidalDrift** to **Applications**, and click the wave icon in your menu bar.

---

## What TidalDrift Does

### LocalCast (Metal Streaming)

TidalDrift's native streaming engine—labeled **Metal Streaming** in the app—delivers ultra-low-latency Mac-to-Mac and Mac-to-iOS streaming over a direct Apple pipeline: `ScreenCaptureKit` → hardware `VideoToolbox` → UDP → `VideoToolbox` → `Metal`.

- **120 Hz Metal Display-Link Renderer & Pipelined Decode:** Dedicated render thread driven by `CAMetalDisplayLink` on macOS 14+ (`CVDisplayLink` fallback on macOS 13) with a double-buffered swapchain, display-harmonic capture rates (30 / 60 / 120 Hz), bounded asynchronous pipelined `VideoToolbox` decoding, and zero-copy flat fragment reassembly.
- **Zero-Copy 10-bit HEVC Low Latency & Color:** Auto-negotiated zero-copy 10-bit HEVC (`Main10`) with hardware low-latency rate control and speed-prioritized encoding, optional 10-bit 4:2:2 (`Main42210`) and H.264, Display P3 wide color, and opt-in macOS 15 HDR10/EDR capture and presentation.
- **Sharpness & HiDPI Scaling:** Ratio-aware Metal resampling (1:1 native, precomputed Lanczos-2, and fast 5-tap bilinear Catmull-Rom with Contrast-Adaptive Sharpening), viewer-matched HiDPI `CGVirtualDisplay` up to 120 Hz (with 60 Hz fallback), and progressive multi-wave lossless text refinement after motion.
- **10 GbE Transport & Adaptive FEC Bypass:** Path-MTU jumbo frame probing (up to 8900 B payloads on 2.5 GbE/10 GbE LANs), automatic GF(256) FEC bypass on clean Fast LAN links with loss-triggered re-arm (plus 4-block interleaved burst-resilient FEC on Wi-Fi), RTT-adaptive reorder timeouts (down to 4 ms on 10 GbE), and a recoverable adaptive bitrate capacity ladder.
- **500 Hz Input, Native Scroll Physics & Remote Cursors:** 500 Hz (`2 ms`) client-side input coalescing with smooth token-bucket pacing and unstarved discrete clicks/keys, native macOS trackpad scroll `phase` and `momentumPhase` forwarding, and host-to-client `NSCursor` shape sync (32-entry LRU cache, 5-byte cache hits) while keeping local pointer movement at 0 ms latency.
- **Encrypted, Resilient & Flexible Sharing:** Password-authenticated AES-256-GCM encryption for media, input, and clipboard gated by **Trusted Networks** (gateway fingerprinting and UniFi/WiFiman VPN subnet support), bounded mid-stream updates and sleep/wake/lid-close host recovery (including dynamic zero-usable-display headless fallback), full-desktop or per-app/per-window streaming, bidirectional **Clipboard Sync**, and pipelined drag-and-drop file & folder delivery onto open remote Finder folders or the unobstructed **Desktop** (up to 1 GiB / 512 entries with APFS `fclonefileat`).

### Instant Menu Bar Discovery & Sharing

- **Expandable Nearby Devices List:** Discover Macs, Linux hosts, and NAS shares immediately from the menu bar with a compact preview that expands into a scrollable full list (`Expand` / `Show all`), live count badge, one-click connect, device pinning, search by name/IP/service, and Add by IP.
- **Built-In Keep Mac Awake:** Toggle **Keep Mac Awake** directly from the menu bar or **Settings → General** to hold macOS IOKit power assertions that prevent idle system sleep (with an optional toggle to also prevent display sleep) so Macs stay reachable for remote connections.
- **Guided Setup Wizard & Permissions:** First-launch setup wizard and **Settings → Permissions** diagnostics stay at normal window level so macOS **Grant** prompts and System Settings open cleanly in front, automatically refreshing permission status when returning to TidalDrift.
- **Multi-Homed Discovery & Native Connections:** Combines Bonjour browsing across active interfaces with active IPv4 subnet and ARP table scanning, launching macOS Screen Sharing (VNC), Finder file sharing (SMB), and Terminal (SSH) with remembered per-device usernames stored in Keychain.
- **Wake-on-LAN & LAN Speed Test:** Wake sleeping hosts via magic packets or Bonjour sleep-proxy wake, and measure TCP throughput plus paced UDP loss and jitter using the built-in peer-restricted `iperf3` speed test.

### Tidal Transfer

- **10 GbE Pipelined Encrypted Batches (`TTB2`):** Drag files and folders onto **Tidal Transfer…**, the **TidalDrift Dock icon**, or a Dashboard device card (multi-file drops coalesce into a single batch) to stream whole directory trees over a `TCP_NODELAY` 4-chunk pipelined connection with `1 MiB` chunks, off-pool POSIX `F_RDAHEAD` read-ahead / write-behind disk I/O, and preserved directory structure, executable flags, and timestamps.
- **Per-Batch Cryptographic Verification:** Ephemeral X25519 key agreement, HKDF-SHA256, an out-of-band 8-digit visual comparison code, per-direction AES-256-GCM encryption, and SHA-256 batch digest verification. Never falls back to plaintext.
- **Mounted Shares & Legacy TidalDrop:** Copy concurrently to mounted NAS/SMB volumes in Finder, with optional opt-in support for legacy Dock-icon TidalDrop receivers.

### TidalDrift Mobile (iOS & iPadOS)

- **Native Companion App ([`Mobile/`](Mobile/README.md)):** iOS and iPadOS 17+ Metal viewer for encrypted LocalCast hosts with touch pointer input, Mac modifier/shortcut keyboard bar, and adaptive window/multitasking layout.
- **iPhone & iPad Screen Mirroring:** Stream your iOS/iPadOS screen directly to a Mac running TidalDrift via a one-time 12-character pairing code—no Screen Recording permission required on the receiving Mac.
- **WiFiman VPN Routing:** Detects active L3 VPN tunnels (`utun*`/`ipsec*`), surfaces reachable Macs across the tunnel, and connects directly to private home LAN IPv4 addresses when paired with a trusted VPN client pool on the host.

### Linux & Raspberry Pi Companion (`tidaldrift-pi`)

- **Lightweight Debian Package ([`linux/tidaldrift-pi/`](linux/tidaldrift-pi)):** Configures Avahi/Bonjour discovery for VNC (`_rfb._tcp`), SSH (`_ssh._tcp`), and TidalDrift peer metadata (`_tidaldrift._tcp`), giving Linux and Raspberry Pi machines dedicated badges and one-click Screen Share / SSH actions in the macOS menu bar alongside a managed TigerVNC virtual desktop.

---

## How the LocalCast Engine Works

LocalCast is built end-to-end on native Apple frameworks with zero third-party SwiftPM dependencies. Every stage from host capture to viewer scanout is engineered to keep pixels on GPU-backed IOSurfaces, avoid main-thread contention, and saturate 2.5 GbE / 10 GbE LANs without sacrificing Wi-Fi resilience.

```text
HOST MAC                                                    VIEWER MAC / iOS
┌─────────────────────────────┐                            ┌─────────────────────────────┐
│ 1. Capture & Virtual Disp.  │                            │ 4. Off-Main-Thread Display  │
│  ScreenCaptureKit 30/60/120 │                            │  VideoToolbox Async Decode  │
│  CGVirtualDisplay (HiDPI)   │                            │  (2-frame bounded pipeline) │
│  Zero-copy NV12 / 10-bit    │                            │              │              │
│              │              │                            │              ▼              │
│              ▼              │    3. Encrypted 10 GbE     │  MetalDisplayDriver         │
│ 2. Hardware Encode          │       UDP 5904 Transport   │  CAMetalDisplayLink (14+)   │
│  VideoToolbox Main10 HEVC   │ ─────────────────────────► │  2-buffer CAMetalLayer      │
│  Low-Latency RC + QP Floor  │  AES-256-GCM · Path-MTU    │  1:1 / Lanczos-2 / 5-tap    │
│  4-Wave Text Refinement     │  Auto FEC Bypass · 4 ms    │  Catmull-Rom + CAS Shaders  │
│                             │  Reorder · Flat Reassembly │                             │
├─────────────────────────────┤                            ├─────────────────────────────┤
│ 5. Input & Cursor Host      │ ◄───────────────────────── │ 5. 500 Hz Input & Cursor    │
│  50 ms Token + Click Bucket │  Input & Scroll Phases     │  ViewerInputCoalescer 2 ms  │
│  CGScrollPhase / Momentum   │ ─────────────────────────► │  0 ms Local Pointer +       │
│  HostCursorMonitor (32 LRU) │  5-byte NSCursor Hit Sync  │  Remote NSCursor Sync       │
├─────────────────────────────┤                            ├─────────────────────────────┤
│ 6. Pipelined Bulk Receiver  │ ◄────────────────────────► │ 6. Pipelined 10 GbE Drops   │
│  TTB2 (5902) / Bulk (5906)  │  TCP_NODELAY · 4-Chunk Win │  Finder / Desktop / Folders │
│  APFS fclonefileat · Disk   │  1 MiB Chunks · AES-GCM    │  Dock Icon & Card Batching  │
│  Write-Behind · SHA-256     │  F_RDAHEAD Read-Ahead      │  Isolated Drop Lane         │
└─────────────────────────────┘                            └─────────────────────────────┘
```

### 1. Capture, Virtual Displays & Lifecycle Recovery

- **Harmonic `ScreenCaptureKit` Pacing:** `StreamingTuning` snaps target frame rates to display-harmonic divisors (`30` / `60` / `120 Hz`) so capture cadence never beats against 60 Hz or 120 Hz ProMotion scanout, setting `minimumFrameInterval` slightly under `1/fps` (`9 / (fps × 10)`) with `queueDepth = 6` to prevent WindowServer delivery stalls.
- **Viewer-Matched & Headless `CGVirtualDisplay`:** Opt-in viewer matching attaches a HiDPI `CGVirtualDisplay` sized 1:1 to the connecting viewer's backing pixels and refresh rate (requesting up to `120 Hz` with automatic `60 Hz` fallback if rejected). For deliberately headless or clamshelled MacBooks, `HeadlessDisplayPolicy` dynamically checks for zero *usable* (active and awake) displays before attaching a temporary virtual display and automatically releases it when a physical display wakes.
- **Zero-Allocation Hot-Path Change Detection:** When region-aware tiling is off, `ScreenCaptureManager` reads `SCStreamFrameInfo.status` directly from the `CFDictionary` on the 120 fps capture queue without bridging `dirtyRects` or allocating `[CGRect]`, skipping idle/non-complete frames immediately.
- **Bounded XPC & Sleep/Wake/Lid-Close Recovery:** `SCShareableContent` lookups (`fetchShareableContent`), `CaptureTransitionQueue` transitions, capture queue drains, and `HostSession.stop()` are all timeout-bounded so stalled WindowServer or VideoToolbox XPC calls cannot wedge hosting. Pre-sleep teardown (`SystemPowerMonitor`), `NSWorkspace` display sleep/wake notifications, `CGDisplayRegisterReconfigurationCallback`, transient offline suspension in `TrustedNetworks`, and exponential-backoff `WakeRestartRetryPolicy` restore hosting automatically after sleep or lid-close.

### 2. Zero-Copy Hardware Encode & Text Refinement

- **Auto-Negotiated 10-bit HEVC (`Main10`):** When both peers support hardware 10-bit HEVC, `VideoColorProfile` negotiates zero-copy 10-bit 4:2:0 biplanar YCbCr (`Main10`) straight from `ScreenCaptureKit` into `VTCompressionSession`—with optional 10-bit 4:2:2 (`Main42210`), H.264 fallback, Display P3 wide color, and opt-in macOS 15 HDR10 (BT.2020 PQ).
- **Low-Latency Single-Pass Rate Control:** `VideoEncoder` enables `EnableLowLatencyRateControl`, `MaxFrameDelayCount = 0`, `AllowFrameReordering = false`, `MaximizePowerEfficiency = false`, and (on macOS 14+) `PrioritizeEncodingSpeedOverQuality`. Quality maps to `MaxAllowedFrameQP` down to a `QP 22` floor on Fast LAN (`QP 30` on Resilient/Wi-Fi), omitting `DataRateLimits` under low-latency Fast LAN so complex 4K/5K updates never trigger encoder-induced drops. Fatal VideoToolbox errors (`kVTInvalidSessionErr`, malfunction, unavailable) rebuild the hardware session off the VT callback thread and escalate to capture recovery if needed.
- **Progressive Multi-Wave Text Refinement:** When region-aware mode is active and a frame settles for `100 ms`, `SettledPictureRefiner` (`PictureRefinement`) ranks high-contrast edge regions and streams up to `4` waves (`60 ms` apart, up to `12` lossless `192 × 96` BGRA patches per wave, capped at `240 KiB`) for crisp static UI and code, canceling immediately on new motion.

### 3. 10 GbE LAN Transport, Adaptive FEC & Security

- **Zero-Copy AES-256-GCM Framing:** Sessions authenticate with v2 password-stretched pairing (`600,000`-iteration PBKDF2-HMAC-SHA256 + HKDF-SHA256) and encrypt all post-auth UDP media and control packets via `SessionCrypto` directly into a single pre-sized `[0x01] + nonce + ciphertext + tag` buffer, scoped by **Trusted Networks**.
- **Path-MTU Probing & Adaptive FEC Bypass:** `PathMTUProber` probes `4000 B → 8900 B` end-to-end to unlock jumbo datagrams on 2.5 GbE/10 GbE LANs while staying `1400 B` MTU-safe everywhere else. Clean Fast LAN links automatically bypass scalar GF(256) P+Q FEC (`shouldEnableFEC`) to eliminate parity CPU/bandwidth overhead, re-arming automatically on sustained loss; Wi-Fi/Resilient links use 4-block interleaved burst-resilient FEC (including final short-fragment recovery via Q-parity length trailers).
- **Idle Scheduler Bypass, Flat Slab Reassembly & Direct Recovery:** When custom `NetworkTuning` is off and a connection is idle, `MediaSendScheduler.canBypassIfIdle` transmits immediate frames straight from `sendQueue` via `NWConnection.batch` and `.idempotent` completions with zero extra queue hop. On receive, `FragmentReassemblySlab` writes fragments directly into one flat buffer tracked by a `[UInt64]` bitset (zero per-fragment dictionary allocations or final concatenation copy), `MediaReorderBuffer` adapts its timeout down to `4 ms` on sub-ms 10 GbE LANs (`30 ms` on Wi-Fi), and abandoned frames trigger direct off-main-thread `keyframeRequest` recovery (`80 ms` minimum interval on Fast LAN).

### 4. Off-Main-Thread Metal Display Pipeline

- **Bounded Async Hardware Decode:** `VideoDecoder` runs mandatory hardware `VTDecompressionSession` with `_EnableAsynchronousDecompression` (bounded by a 2-frame in-flight semaphore, `MaximizePowerEfficiency = false`) so access-unit parsing and `CMBlockBuffer` prep overlap Apple Silicon AVE execution in strict submission order.
- **Dedicated Display-Link Driver & Double-Buffered Swapchain:** `MetalDisplayDriver` drives a direct `CAMetalLayer` (`LocalCastMetalView`, `maximumDrawableCount = 2`) entirely off the main thread—using `CAMetalDisplayLink` (`preferredFrameLatency = 1`) on a `.userInteractive` RunLoop thread on macOS 14+, and `CVDisplayLink` plus a dedicated render queue on macOS 13. Presentation receipts (`MetalPresentation`) are lock-based with zero per-frame main-thread hops.
- **Zero-`sin()` Resampling & CAS Metal Shaders:** `MetalRenderer` selects ratio-aware inline shaders (`MetalScalingMode`): bit-exact `1:1` nearest luma for native Retina, 8-tap precomputed Lanczos-2 downscaling (`< 0.85×`, eliminating per-pixel trig calls), and 5-tap hardware-bilinear Catmull-Rom upscaling, reusing cardinal taps for Contrast-Adaptive Sharpening (CAS).

### 5. 500 Hz Input, Native Scroll Physics & Remote Cursor Sync

- **500 Hz Coalescing & Unstarved Discrete Events:** `ViewerInputCoalescer` coalesces continuous pointer motion and sums scroll deltas on a `2 ms` (`500 Hz`) cadence, flushing synchronously before any discrete click, key, or scroll-phase boundary. On the host, `InputRateLimiter` separates a smooth `50 ms` token bucket for pointer/scroll streams from an independent discrete bucket (with a release reserve) so 1000 Hz mice never starve clicks or key releases.
- **Native Trackpad Scroll Physics:** `RemoteScrollPhase` and `RemoteScrollEventBuilder` translate `NSEvent.Phase` into `CGScrollPhase` and `CGMomentumScrollPhase` with fractional-delta accumulation, preserving macOS rubber-banding and inertia.
- **0 ms Local Pointer with Cached `NSCursor` Sync:** The host omits its cursor from captured video by default so local pointer motion has `0 ms` latency, while `HostCursorMonitor` hashes `NSCursor.currentSystem` (FNV-1a) and syncs shape changes through a 32-entry LRU cache (`CursorShapeMessage`, 5-byte cache hits).

### 6. Pipelined 10 GbE File Drops (`Tidal Transfer` & LocalCast Drop)

- **Shared 4-Chunk TCP Pipeline & Off-Pool Disk I/O:** Both **Tidal Transfer** (`TTB2`, `TCP 5902`) and **LocalCast** bulk drops (`TCP 5906`) run on `TransferTCPParameters` (`TCP_NODELAY`, `.responsiveData` service class) and `PipelinedTCPConnection` (bounded 4-chunk in-flight write window, reusable `TCPDeadlineWatchdog` timer), moving blocking POSIX disk I/O (`F_RDAHEAD` read-ahead and write-behind) onto dedicated queues off Swift's cooperative pool.
- **`1 MiB` Chunks & O(1) APFS Cloning:** LocalCast bulk drops negotiate `1 MiB` chunks (falling back to `256 KiB` for older peers), seal directly into length-prefixed AES-256-GCM frames, raise transfer caps to `1 GiB` / `512` entries, and commit same-volume drops via O(1) APFS `fclonefileat` (with automatic `fcopyfile` fallback).
- **Desktop, Folder & Dock Drop Ergonomics:** Targeted LocalCast drops run in an isolated lane unaffected by concurrent clipboard changes, support open Finder folders, the unobstructed **Desktop**, and symlink-safe recursive **folders** (atomic `RENAME_EXCL`) with live progress and auto-clearing status. Across macOS, TidalDrift also accepts **Dock icon** drops (`CFBundleDocumentTypes`) and coalesces multi-file Dashboard card drops into a single encrypted batch.

---

## Architecture & Security at a Glance

| Service | Bonjour Type | Port | Security Model |
| --- | --- | --- | --- |
| **LocalCast (Metal Streaming)** | `_tidaldrift-cast._udp` | `UDP 5904` | Password-authenticated v2 pairing, AES-256-GCM media & control, Trusted Networks policy |
| **LocalCast Bulk Clipboard & File Drops** | — *(session-scoped)* | `TCP 5906` | HKDF-SHA256 session subkey (`LocalCast-Clipboard-v1`), 1 MiB pipelined AES-256-GCM frames, SHA-256 digest |
| **iOS / iPadOS Screen Receiver** | — *(one-time code)* | `TCP 5907` | 12-character ephemeral pairing code, LocalCast v2 encrypted frames, Trusted LAN only |
| **Tidal Transfer (`TTB2`) / TidalDrop** | `_tidaldrop._tcp` | `TCP 5902` | X25519 + HKDF-SHA256 + 8-digit code verification, 4-chunk pipelined AES-256-GCM + SHA-256 (legacy plaintext receiver off by default) |
| **LAN Speed Test (`iperf3`)** | — *(LAN peer)* | `TCP 5905` + ephemeral | Private/link-local LAN only; bundled patched `iperf3` locked to initiating peer IPv4 with bounded lease |
| **Peer Discovery Beacon** | `_tidaldrift._tcp` | `5959` *(metadata)* | Unauthenticated discovery hint (model, OS, `peerId`); no remote-control listener |
| **VNC / SMB / SSH** | `_rfb._tcp`, `_smb._tcp`, `_ssh._tcp` | `TCP 5900` / `445` / `22` | Handled natively by macOS Screen Sharing, Finder, and Terminal |

All saved usernames and Metal Streaming passwords are stored in the macOS or iOS Keychain. LocalCast hosting and incoming Tidal Transfer batches are opt-in and scoped to trusted networks.

---

## Documentation

- [Getting Started](docs/GETTING_STARTED.md) — installation, permissions, setup wizard, and first connection
- [LocalCast (Metal Streaming)](docs/LOCALCAST.md) — hosting, codecs, quality tuning, Trusted Networks, and validation
- [Clipboard Sync](docs/CLIPBOARD_SYNC.md) — bidirectional copy/paste, file promises, remote Finder drops, and limits
- [File Transfer](docs/FILE_TRANSFER.md) — Tidal Transfer batches, mounted NAS/SMB shares, and TidalDrop
- [Discovery & Networking](docs/BONJOUR_DISCOVERY.md) — Bonjour browsing, subnet scanning, and `dns-sd` diagnostics
- [TidalDrift Mobile (iOS & iPadOS)](Mobile/README.md) — Metal viewer, iOS screen mirroring, WiFiman VPN, and TestFlight
- [Raspberry Pi & Linux](docs/RASPBERRY_PI.md) — installing and configuring `tidaldrift-pi`
- [Troubleshooting](docs/TROUBLESHOOTING.md) — permissions, Wake-on-LAN, connection recovery, and logs
- [Documentation Index](docs/README.md) — full index, [LocalCast source map](TidalDrift/LocalCast/README.md), [Contributing](CONTRIBUTING.md), and [Release Guide](RELEASE.md)

---

## Building from Source

Requires macOS with Xcode and Swift 5.9 or later. The macOS Swift package has no third-party dependencies:

```bash
cd TidalDrift
swift build
swift test
```

For a runnable `.app` bundle (with menu bar integration, permissions identity, and the bundled `iperf3` helper), see [Contributing](CONTRIBUTING.md). To build the iOS/iPadOS companion or Linux `.deb` package, see [`Mobile/README.md`](Mobile/README.md) and [`docs/RASPBERRY_PI.md`](docs/RASPBERRY_PI.md).

## License

[MIT](LICENSE) — Copyright © Goldberg Consulting, LLC d/b/a [Measured.One](https://measured.one).
