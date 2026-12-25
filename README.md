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
- **Encrypted, Resilient & Flexible Sharing:** Password-authenticated AES-256-GCM encryption for media, input, and clipboard gated by **Trusted Networks** (gateway fingerprinting and UniFi/WiFiman VPN subnet support), bounded mid-stream settings updates and clean host reconnects, full-desktop or per-app/per-window streaming, bidirectional **Clipboard Sync**, and direct drag-and-drop file delivery into open remote Finder folders.

### Instant Menu Bar Discovery & Sharing

- **Expandable Nearby Devices List:** Discover Macs, Linux hosts, and NAS shares immediately from the menu bar with a compact preview that expands into a scrollable full list (`Expand` / `Show all`), live count badge, one-click connect, device pinning, search by name/IP/service, and Add by IP.
- **Built-In Keep Mac Awake:** Toggle **Keep Mac Awake** directly from the menu bar or **Settings → General** to hold macOS IOKit power assertions that prevent idle system sleep (with an optional toggle to also prevent display sleep) so Macs stay reachable for remote connections.
- **Guided Setup Wizard & Permissions:** First-launch setup wizard and **Settings → Permissions** diagnostics stay at normal window level so macOS **Grant** prompts and System Settings open cleanly in front, automatically refreshing permission status when returning to TidalDrift.
- **Multi-Homed Discovery & Native Connections:** Combines Bonjour browsing across active interfaces with active IPv4 subnet and ARP table scanning, launching macOS Screen Sharing (VNC), Finder file sharing (SMB), and Terminal (SSH) with remembered per-device usernames stored in Keychain.
- **Wake-on-LAN & LAN Speed Test:** Wake sleeping hosts via magic packets or Bonjour sleep-proxy wake, and measure TCP throughput plus paced UDP loss and jitter using the built-in peer-restricted `iperf3` speed test.

### Tidal Transfer

- **Encrypted Direct Batches:** Drag files and folders into **Tidal Transfer…** to stream whole directory trees over a single TCP connection with preserved structure, executable flags, and timestamps.
- **Per-Batch Cryptographic Verification:** Ephemeral X25519 key agreement, HKDF-SHA256, an out-of-band 8-digit visual comparison code, per-direction AES-256-GCM encryption, and SHA-256 batch digest verification. Never falls back to plaintext.
- **Mounted Shares & Legacy TidalDrop:** Copy concurrently to mounted NAS/SMB volumes in Finder, with optional opt-in support for legacy Dock-icon TidalDrop receivers.

### TidalDrift Mobile (iOS & iPadOS)

- **Native Companion App ([`Mobile/`](Mobile/README.md)):** iOS and iPadOS 17+ Metal viewer for encrypted LocalCast hosts with touch pointer input, Mac modifier/shortcut keyboard bar, and adaptive window/multitasking layout.
- **iPhone & iPad Screen Mirroring:** Stream your iOS/iPadOS screen directly to a Mac running TidalDrift via a one-time 12-character pairing code—no Screen Recording permission required on the receiving Mac.
- **WiFiman VPN Routing:** Detects active L3 VPN tunnels (`utun*`/`ipsec*`), surfaces reachable Macs across the tunnel, and connects directly to private home LAN IPv4 addresses when paired with a trusted VPN client pool on the host.

### Linux & Raspberry Pi Companion (`tidaldrift-pi`)

- **Lightweight Debian Package ([`linux/tidaldrift-pi/`](linux/tidaldrift-pi)):** Configures Avahi/Bonjour discovery for VNC (`_rfb._tcp`), SSH (`_ssh._tcp`), and TidalDrift peer metadata (`_tidaldrift._tcp`), giving Linux and Raspberry Pi machines dedicated badges and one-click Screen Share / SSH actions in the macOS menu bar alongside a managed TigerVNC virtual desktop.

---

## Architecture & Security at a Glance

| Service | Bonjour Type | Port | Security Model |
| --- | --- | --- | --- |
| **LocalCast (Metal Streaming)** | `_tidaldrift-cast._udp` | `UDP 5904` | Password-authenticated v2 pairing, AES-256-GCM media & control, Trusted Networks policy |
| **LocalCast Bulk Clipboard** | — *(session-scoped)* | `TCP 5906` | HKDF-SHA256 session subkey (`LocalCast-Clipboard-v1`), AES-256-GCM frames, SHA-256 digest |
| **iOS / iPadOS Screen Receiver** | — *(one-time code)* | `TCP 5907` | 12-character ephemeral pairing code, LocalCast v2 encrypted frames, Trusted LAN only |
| **Tidal Transfer / TidalDrop** | `_tidaldrop._tcp` | `TCP 5902` | X25519 + HKDF-SHA256 + 8-digit code verification, AES-256-GCM + SHA-256 (legacy plaintext receiver off by default) |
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
