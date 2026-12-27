# Architecture & engine internals

[Documentation](README.md) · [LocalCast guide](LOCALCAST.md) · [LocalCast source map](../TidalDrift/LocalCast/README.md) · [Contributing](../CONTRIBUTING.md)

TidalDrift is built in Swift and SwiftUI directly on Apple system frameworks with zero third-party SwiftPM dependencies. Device discovery is strictly LAN-only (Bonjour `local.` combined with local IPv4 subnet and ARP scanning), and remote sessions use explicit opt-in controls, Keychain-stored credentials, and **Trusted Networks** gating.

## Services, ports, and security model

| Service | Bonjour Type (`local.`) | Port | Security Model |
| --- | --- | --- | --- |
| **LocalCast (Metal Streaming)** | `_tidaldrift-cast._udp` | `UDP 5904` | Password-authenticated v2 pairing, AES-256-GCM media & control, Trusted Networks policy |
| **LocalCast Bulk Clipboard & File Drops** | — *(session-scoped)* | `TCP 5906` | HKDF-SHA256 session subkey (`LocalCast-Clipboard-v1`), 1 MiB pipelined AES-256-GCM frames, SHA-256 digest |
| **iOS / iPadOS Screen Receiver** | — *(one-time code)* | `TCP 5907` | 12-character ephemeral pairing code, LocalCast v2 encrypted frames, Trusted LAN only |
| **Tidal Transfer (`TTB2`) / TidalDrop** | `_tidaldrop._tcp` | `TCP 5902` | X25519 + HKDF-SHA256 + 8-digit code verification, 4-chunk pipelined AES-256-GCM + SHA-256 (legacy plaintext receiver off by default) |
| **LAN Speed Test (`iperf3`)** | — *(LAN peer)* | `TCP 5905` + ephemeral | Private/link-local LAN only; bundled patched `iperf3` locked to initiating peer IPv4 with bounded lease |
| **Peer Discovery Beacon** | `_tidaldrift._tcp` | `5959` *(metadata)* | Unauthenticated discovery hint (model, OS, `peerId`); no remote-control listener |
| **VNC / SMB / SSH** | `_rfb._tcp`, `_smb._tcp`, `_ssh._tcp` | `TCP 5900` / `445` / `22` | Handled natively by macOS Screen Sharing, Finder, and Terminal |

All saved usernames and Metal Streaming passwords are stored in the macOS or iOS Keychain. LocalCast hosting and incoming Tidal Transfer batches are opt-in and scoped to trusted networks.

## How the LocalCast engine works

LocalCast — labeled **Metal Streaming** in the app — streams a Mac desktop, app, or window over a direct Apple pipeline: `ScreenCaptureKit` → hardware `VideoToolbox` → UDP → `VideoToolbox` → `Metal`. Every stage from host capture to viewer scanout keeps pixels on GPU-backed IOSurfaces, avoids main-thread contention, and scales from Wi-Fi up to 2.5 GbE / 10 GbE LANs.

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

### 1. Capture, virtual displays & lifecycle recovery

- **Harmonic `ScreenCaptureKit` pacing:** `StreamingTuning` snaps target frame rates to display-harmonic divisors (`30` / `60` / `120 Hz`) so capture cadence never beats against 60 Hz or 120 Hz ProMotion scanout, setting `minimumFrameInterval` slightly under `1/fps` (`9 / (fps × 10)`) with `queueDepth = 6` to prevent WindowServer delivery stalls.
- **Viewer-matched & headless `CGVirtualDisplay`:** Opt-in viewer matching attaches a HiDPI `CGVirtualDisplay` sized 1:1 to the connecting viewer's backing pixels and refresh rate (requesting up to `120 Hz` with automatic `60 Hz` fallback if rejected). For deliberately headless or clamshelled MacBooks, `HeadlessDisplayPolicy` dynamically checks for zero *usable* (active and awake) displays before attaching a temporary virtual display and automatically releases it when a physical display wakes.
- **Zero-allocation hot-path change detection:** When region-aware tiling is off, `ScreenCaptureManager` reads `SCStreamFrameInfo.status` directly from the `CFDictionary` on the 120 fps capture queue without bridging `dirtyRects` or allocating `[CGRect]`, skipping idle/non-complete frames immediately.
- **Bounded XPC & sleep/wake/lid-close recovery:** `SCShareableContent` lookups (`fetchShareableContent`), `CaptureTransitionQueue` transitions, capture queue drains, and `HostSession.stop()` are all timeout-bounded so stalled WindowServer or VideoToolbox XPC calls cannot wedge hosting. Pre-sleep teardown (`SystemPowerMonitor`), `NSWorkspace` display sleep/wake notifications, `CGDisplayRegisterReconfigurationCallback`, transient offline suspension in `TrustedNetworks`, and exponential-backoff `WakeRestartRetryPolicy` restore hosting automatically after sleep or lid-close.

### 2. Zero-copy hardware encode & text refinement

- **Auto-negotiated 10-bit HEVC (`Main10`):** When both peers support hardware 10-bit HEVC, `VideoColorProfile` negotiates zero-copy 10-bit 4:2:0 biplanar YCbCr (`Main10`) straight from `ScreenCaptureKit` into `VTCompressionSession` — with optional 10-bit 4:2:2 (`Main42210`), H.264 fallback, Display P3 wide color, and opt-in macOS 15 HDR10/EDR (BT.2020 PQ).
- **Low-latency single-pass rate control:** `VideoEncoder` enables `EnableLowLatencyRateControl`, `MaxFrameDelayCount = 0`, `AllowFrameReordering = false`, `MaximizePowerEfficiency = false`, and (on macOS 14+) `PrioritizeEncodingSpeedOverQuality`. Quality maps to `MaxAllowedFrameQP` down to a `QP 22` floor on Fast LAN (`QP 30` on Resilient/Wi-Fi), omitting `DataRateLimits` under low-latency Fast LAN so complex 4K/5K updates never trigger encoder-induced drops. Fatal VideoToolbox errors (`kVTInvalidSessionErr`, malfunction, unavailable) rebuild the hardware session off the VT callback thread and escalate to capture recovery if needed.
- **Progressive multi-wave text refinement:** When region-aware mode is active and a frame settles for `100 ms`, `SettledPictureRefiner` (`PictureRefinement`) ranks high-contrast edge regions and streams up to `4` waves (`60 ms` apart, up to `12` lossless `192 × 96` BGRA patches per wave, capped at `240 KiB`) for crisp static UI and code, canceling immediately on new motion.

### 3. 10 GbE LAN transport, adaptive FEC & security

- **Zero-copy AES-256-GCM framing:** Sessions authenticate with v2 password-stretched pairing (`600,000`-iteration PBKDF2-HMAC-SHA256 + HKDF-SHA256) and encrypt all post-auth UDP media and control packets via `SessionCrypto` directly into a single pre-sized `[0x01] + nonce + ciphertext + tag` buffer, scoped by **Trusted Networks** (gateway fingerprinting and UniFi/WiFiman VPN subnet support).
- **Path-MTU probing & adaptive FEC bypass:** `PathMTUProber` probes `4000 B → 8900 B` end-to-end to unlock jumbo datagrams on 2.5 GbE/10 GbE LANs while staying `1400 B` MTU-safe everywhere else. Clean Fast LAN links automatically bypass scalar GF(256) P+Q FEC (`shouldEnableFEC`) to eliminate parity CPU/bandwidth overhead, re-arming automatically on sustained loss; Wi-Fi/Resilient links use 4-block interleaved burst-resilient FEC (including final short-fragment recovery via Q-parity length trailers).
- **Idle scheduler bypass, flat slab reassembly & direct recovery:** When custom `NetworkTuning` is off and a connection is idle, `MediaSendScheduler.canBypassIfIdle` transmits immediate frames straight from `sendQueue` via `NWConnection.batch` and `.idempotent` completions with zero extra queue hop. On receive, `FragmentReassemblySlab` writes fragments directly into one flat buffer tracked by a `[UInt64]` bitset (zero per-fragment dictionary allocations or final concatenation copy), `MediaReorderBuffer` adapts its timeout down to `4 ms` on sub-ms 10 GbE LANs (`30 ms` on Wi-Fi), and abandoned frames trigger direct off-main-thread `keyframeRequest` recovery (`80 ms` minimum interval on Fast LAN) alongside a recoverable adaptive bitrate capacity ladder.

### 4. Off-main-thread Metal display pipeline

- **Bounded async hardware decode:** `VideoDecoder` runs mandatory hardware `VTDecompressionSession` with `_EnableAsynchronousDecompression` (bounded by a 2-frame in-flight semaphore, `MaximizePowerEfficiency = false`) so access-unit parsing and `CMBlockBuffer` prep overlap Apple Silicon AVE execution in strict submission order.
- **Dedicated display-link driver & double-buffered swapchain:** `MetalDisplayDriver` drives a direct `CAMetalLayer` (`LocalCastMetalView`, `maximumDrawableCount = 2`) entirely off the main thread — using `CAMetalDisplayLink` (`preferredFrameLatency = 1`) on a `.userInteractive` RunLoop thread on macOS 14+, and `CVDisplayLink` plus a dedicated render queue on macOS 13. Presentation receipts (`MetalPresentation`) are lock-based with zero per-frame main-thread hops.
- **Zero-`sin()` resampling & CAS Metal shaders:** `MetalRenderer` selects ratio-aware inline shaders (`MetalScalingMode`): bit-exact `1:1` nearest luma for native Retina, 8-tap precomputed Lanczos-2 downscaling (`< 0.85×`, eliminating per-pixel trig calls), and 5-tap hardware-bilinear Catmull-Rom upscaling, reusing cardinal taps for Contrast-Adaptive Sharpening (CAS).

### 5. 500 Hz input, native scroll physics & remote cursor sync

- **500 Hz coalescing & unstarved discrete events:** `ViewerInputCoalescer` coalesces continuous pointer motion and sums scroll deltas on a `2 ms` (`500 Hz`) cadence, flushing synchronously before any discrete click, key, or scroll-phase boundary. On the host, `InputRateLimiter` separates a smooth `50 ms` token bucket for pointer/scroll streams from an independent discrete bucket (with a release reserve) so 1000 Hz mice never starve clicks or key releases.
- **Native trackpad scroll physics:** `RemoteScrollPhase` and `RemoteScrollEventBuilder` translate `NSEvent.Phase` into `CGScrollPhase` and `CGMomentumScrollPhase` with fractional-delta accumulation, preserving macOS rubber-banding and inertia.
- **0 ms local pointer with cached `NSCursor` sync:** The host omits its cursor from captured video by default so local pointer motion has `0 ms` latency, while `HostCursorMonitor` hashes `NSCursor.currentSystem` (FNV-1a) and syncs shape changes through a 32-entry LRU cache (`CursorShapeMessage`, 5-byte cache hits).

### 6. Pipelined 10 GbE file drops (`Tidal Transfer` & LocalCast drop)

- **Shared 4-chunk TCP pipeline & off-pool disk I/O:** Both **Tidal Transfer** (`TTB2`, `TCP 5902`) and **LocalCast** bulk drops (`TCP 5906`) run on `TransferTCPParameters` (`TCP_NODELAY`, `.responsiveData` service class) and `PipelinedTCPConnection` (bounded 4-chunk in-flight write window, reusable `TCPDeadlineWatchdog` timer), moving blocking POSIX disk I/O (`F_RDAHEAD` read-ahead and write-behind) onto dedicated queues off Swift's cooperative pool.
- **`1 MiB` chunks & O(1) APFS cloning:** LocalCast bulk drops negotiate `1 MiB` chunks (falling back to `256 KiB` for older peers), seal directly into length-prefixed AES-256-GCM frames, raise transfer caps to `1 GiB` / `512` entries, and commit same-volume drops via O(1) APFS `fclonefileat` (with automatic `fcopyfile` fallback).
- **Desktop, folder & Dock drop ergonomics:** Targeted LocalCast drops run in an isolated lane unaffected by concurrent clipboard changes, support open Finder folders, the unobstructed **Desktop**, and symlink-safe recursive **folders** (atomic `RENAME_EXCL`) with live progress and auto-clearing status. Across macOS, TidalDrift also accepts **Dock icon** drops (`CFBundleDocumentTypes`) and coalesces multi-file Dashboard card drops into a single encrypted batch.
- **Tidal Transfer (`TTB2`) verification:** Uses ephemeral X25519 key agreement, HKDF-SHA256, an out-of-band 8-digit visual comparison code, per-direction AES-256-GCM encryption, and SHA-256 batch digest verification, preserving directory structure, executable flags, and modification timestamps without ever falling back to plaintext.

## Discovery, system utilities & companions

- **LAN-only discovery (`local.`):** Combines multi-homed Bonjour browsing in the `local.` domain with active IPv4 `/24` subnet and ARP table scanning, launching native macOS Screen Sharing (VNC), Finder (SMB), and Terminal (SSH) with Keychain-backed per-device usernames. See [Discovery and networking](BONJOUR_DISCOVERY.md).
- **Keep Mac Awake:** Holds macOS IOKit power assertions to prevent idle system sleep (with an optional setting to also prevent display sleep) so Macs remain reachable for remote connections.
- **Wake-on-LAN & LAN speed test:** Wakes sleeping hosts via magic packets or Bonjour sleep-proxy wake, and measures TCP throughput plus paced UDP loss and jitter via the bundled peer-restricted `iperf3` helper (`TCP 5905`). See [Network test helper](../CONTRIBUTING.md#network-test-helper).
- **TidalDrift Mobile (iOS & iPadOS):** Native iOS/iPadOS 17+ Metal viewer and ReplayKit screen-mirroring sender (`TCP 5907`). Detects active L3 VPN tunnels (`utun*`/`ipsec*`) to surface reachable Macs and connect directly to private home LAN IPv4 addresses when paired with a trusted VPN client pool on the host. See [`Mobile/README.md`](../Mobile/README.md).
- **Linux & Raspberry Pi companion (`tidaldrift-pi`):** Lightweight Debian package configuring Avahi/Bonjour advertisements (`_rfb._tcp`, `_ssh._tcp`, `_tidaldrift._tcp`) and a managed TigerVNC virtual desktop. See [Raspberry Pi and Linux](RASPBERRY_PI.md).

## Developer & build references

- [LocalCast source map](../TidalDrift/LocalCast/README.md) — module-by-module file index for capture, encoding, transport, rendering, input, and clipboard
- [LocalCast tuning & developer validation](LOCALCAST.md#developer-validation) — hardware test suite, 5K benchmarks, and two-Mac release checks
- [Clipboard protocol & security](CLIPBOARD_SYNC.md#protocol-and-security) — wire framing, key derivation, and limits
- [File transfer details](FILE_TRANSFER.md#direct-batch-details) — `TTB2` manifest limits, metadata preservation, and legacy TidalDrop notes
- [Contributing](../CONTRIBUTING.md) — SwiftPM / Xcode builds, side-by-side preview packaging, SwiftLint, pre-commit hooks, and the `iperf3` helper
- [Release guide](../RELEASE.md) — versioning, code signing, notarization, GitHub Actions release pipeline, and Homebrew tap updates

---

[Back to the repository README](../README.md) · [Documentation index](README.md)
