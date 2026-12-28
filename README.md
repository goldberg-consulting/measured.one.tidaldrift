<div align="center">

<img src="TidalDrift/PressKit/Screenshots/TidalDrift-Icon-256.png" alt="TidalDrift logo" width="128" height="128">

# TidalDrift

**Fast Metal screen streaming, menu bar device discovery, and encrypted LAN file transfer for macOS, iOS, and Linux.**

[![Release](https://img.shields.io/github/v/release/goldberg-consulting/measured.one.tidaldrift?label=release&style=flat-square)](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-0A84FF?style=flat-square)](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest)
[![Apple Silicon & Intel](https://img.shields.io/badge/arch-Apple%20Silicon%20%26%20Intel-1D1D1F?style=flat-square)](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest)
[![Zero SwiftPM Dependencies](https://img.shields.io/badge/SwiftPM%20deps-0-34C759?style=flat-square)](TidalDrift/Package.swift)
[![MIT License](https://img.shields.io/badge/license-MIT-5856D6?style=flat-square)](LICENSE)

[Download](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest) · [Getting Started](docs/GETTING_STARTED.md) · [Documentation](docs/README.md) · [iOS & iPadOS](Mobile/README.md) · [Report an Issue](https://github.com/goldberg-consulting/measured.one.tidaldrift/issues)

</div>

---

TidalDrift puts every computer on your local network in one macOS menu bar popover. Stream and control another Mac at up to 120 Hz over Metal, mirror an iPhone or iPad screen to your Mac, open Screen Sharing (VNC), Finder (SMB), or Terminal (SSH) in one click, and send encrypted files across your LAN.

Discovery is **strictly LAN-only** (Bonjour `local.` and local subnet scanning), with opt-in hosting, Keychain-stored credentials, and Trusted Networks protection.

## Install

Current release: **[v1.12.6](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/tag/v1.12.6)** · Requires **macOS 13 Ventura or later** on Apple Silicon or Intel.

### Homebrew (recommended)

```bash
brew install --cask goldberg-consulting/tap/tidaldrift
```

Upgrade to the latest release (`v1.12.6`):

```bash
brew update && brew upgrade --cask tidaldrift
```

If Homebrew prompts for tap trust, run `brew trust --cask goldberg-consulting/tap/tidaldrift` and re-run the install command.

### Direct Download

Download the latest signed DMG from [GitHub Releases](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest), drag **TidalDrift** to **Applications**, and click the wave icon in your menu bar.

### Companion Apps

- **iOS & iPadOS (17+):** View and control a Mac or mirror your iPhone/iPad screen to a Mac — see [TidalDrift Mobile](Mobile/README.md).
- **Linux & Raspberry Pi:** Download the `tidaldrift-pi` `.deb` package from [GitHub Releases](https://github.com/goldberg-consulting/measured.one.tidaldrift/releases/latest) for one-click VNC and SSH discovery — see the [Raspberry Pi & Linux guide](docs/RASPBERRY_PI.md).

---

## What You Can Do

- **Instant menu bar discovery:** See Macs, Linux machines, and NAS shares on your local network in an expandable **Nearby Devices** list. Search by name, IP, or service, pin favorites, add hosts by IP, wake sleeping Macs with Wake-on-LAN, keep a Mac awake with **Keep Mac Awake**, run a built-in LAN speed test, or launch VNC, SMB, and SSH in one click.
- **Metal Streaming (LocalCast):** Stream another Mac's full desktop, a single app, or an individual window at up to 120 Hz with hardware-accelerated video, remote mouse and keyboard control, bidirectional clipboard sync, and drag-and-drop file delivery into remote Finder folders or the Desktop.
- **Encrypted file transfer (Tidal Transfer):** Drag files or entire folders onto **Tidal Transfer…**, the TidalDrift Dock icon, or a device card to send encrypted batches to another Mac (verified with an 8-digit code) or copy directly to mounted NAS/SMB shares.
- **iPhone, iPad & Linux support:** Control your Mac from iOS/iPadOS (including direct private-IP connections over WiFiman VPN), mirror an iOS/iPadOS screen to your Mac using a one-time code, and access Linux/Raspberry Pi desktops from the same menu bar list.

---

## Everyday Use

1. **Launch TidalDrift:** Open TidalDrift from **Applications** and click the wave icon in your menu bar. The first-launch Setup Wizard walks through optional macOS Screen Sharing, File Sharing, and SSH settings.
2. **Connect to a nearby computer:** Open the menu bar popover, hover over a device under **Nearby Devices**, and choose **Start Cast** (Metal Streaming), **Screen Share (VNC)**, **File Share (SMB)**, or **SSH**.
3. **Host Metal Streaming on a Mac:** Open **Settings → Security**, trust your local network, and set a host password. Grant **Screen Recording** (and **Accessibility** for remote control) in **Settings → Permissions**, then turn on **Metal Streaming Host**.
4. **Send files across your LAN:** Open **Tidal Transfer…** from the menu bar (or drop files onto the TidalDrift Dock icon), pick a receiving Mac with incoming transfers enabled, and confirm the 8-digit code on both screens.

See [Getting Started](docs/GETTING_STARTED.md) for the full step-by-step walkthrough.

---

## Documentation & Technical Details

### User Guides

- [Getting Started](docs/GETTING_STARTED.md) — installation, permissions, setup wizard, and first connection
- [LocalCast (Metal Streaming)](docs/LOCALCAST.md) — hosting, quality tuning, Trusted Networks, and diagnostics
- [Clipboard Sync](docs/CLIPBOARD_SYNC.md) — bidirectional copy/paste, file promises, and remote Finder drops
- [File Transfer](docs/FILE_TRANSFER.md) — Tidal Transfer batches, mounted NAS/SMB shares, and TidalDrop
- [Discovery & Networking](docs/BONJOUR_DISCOVERY.md) — LAN-only Bonjour (`local.`), subnet scanning, and `dns-sd` diagnostics
- [TidalDrift Mobile (iOS & iPadOS)](Mobile/README.md) — Metal viewer, iOS screen mirroring, WiFiman VPN, and TestFlight
- [Raspberry Pi & Linux](docs/RASPBERRY_PI.md) — installing and configuring `tidaldrift-pi`
- [Troubleshooting](docs/TROUBLESHOOTING.md) — permissions, Wake-on-LAN, connection recovery, and logs

### Architecture & Development

- [Architecture & Engine Internals](docs/ARCHITECTURE.md) — LocalCast capture/codec/Metal/transport pipeline, ports, and security model
- [LocalCast Source Map](TidalDrift/LocalCast/README.md) — source map for capture, transport, rendering, and clipboard code
- [Contributing & Building from Source](CONTRIBUTING.md) — SwiftPM/Xcode builds, tests, preview packaging, and pull requests
- [Release Guide](RELEASE.md) — versioning, signing, notarization, and release automation
- [Documentation Index](docs/README.md) — complete guide index

## License

[MIT](LICENSE) — Copyright © Goldberg Consulting, LLC d/b/a [Measured.One](https://measured.one).
