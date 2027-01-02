# LocalCast: stream and control another Mac

LocalCast is TidalDrift’s streaming engine, called **Metal Streaming** in the app. It opens another Mac’s desktop, app, or window in a native viewer, with remote keyboard and mouse control and bidirectional clipboard sync.

It is built for responsive local-network use: hardware H.264/HEVC encoding and decoding, Metal rendering, and direct UDP transport. Password-authenticated sessions encrypt video, control, and clipboard traffic. Resolution, content, hardware, and the network determine the speed you experience.

LocalCast is under active development and can still be unstable at times. Recovery and reliability remain active work; see [Troubleshooting](TROUBLESHOOTING.md) if a session stalls or needs reconnecting.

This guide covers everyday use first, then settings and implementation details. For installation and first launch, start with [Getting started](GETTING_STARTED.md).

## Start a session

On the **host Mac**, the Mac you want to view:

1. Open **Settings → Metal Streaming** on both Macs while at home. Verify the gateway and click **Trust** next to your network.
2. Click **Set Host Password…**, enter a unique password of at least 12 characters twice, then click **Save Password**. Starting hosting for the first time also offers to set this password.
3. Grant **Screen Recording** for capture and **Accessibility (for input)** for remote control. Allow Local Network access when macOS requests it.
4. Turn on **Host this Mac**. The menu-bar **Metal Streaming Host** toggle controls the same service.

On the **viewer Mac**:

1. Open the TidalDrift menu and find the host under **Nearby Devices**.
2. Click the lightning-bolt **Start Cast** action. Enter the Metal Streaming password when prompted.
3. Optionally select **Remember in Keychain**, then click **Connect**. TidalDrift saves the password only after the host authenticates. If the password fails, enter the corrected password and click **Try Again** in the same session.
4. Click in the viewer to control the host. If control is unavailable, check host authentication and Accessibility permission.

**LocalCast + App Control** uses the same login. To remove a remembered password, open **Details → Saved Credentials → Forget Metal Streaming Password**. This leaves the Mac’s other logins unchanged.

Both Macs need a reachable network path and compatible TidalDrift builds. A host serves one active viewer at a time.

### Receive an iPhone or iPad screen

To mirror an iPhone or iPad screen onto your Mac:

1. Trust your local Wi-Fi or Ethernet network in **Settings → LocalCast** (or from the menu bar dropdown).
2. Choose **Receive iPhone or iPad Screen…** from the TidalDrift menu panel or the menu bar icon’s right-click menu.
3. On your iPhone or iPad, open TidalDrift, choose **Share My Screen**, and enter the address and one-time code shown on your Mac.

### Close and reconnect

Close the viewer window to end capture. Minimizing the window keeps the session connected. The host changes from **LIVE** to **Ready for a viewer**, releases its streaming power assertions and stays available for the next **Start Cast**. If the viewer quits abruptly or loses the network, the host checks once per second and ends the session after six seconds without a valid viewer packet.

Leave **Host this Mac** on to reconnect later. Turn it off to stop accepting connections. The menu-bar **Metal Streaming Host** toggle controls the same service. **Auto-host on launch** starts hosting when TidalDrift launches.

### Connect to a sleeping Mac

Enable TidalDrift's **Wake-on-LAN** and **Auto-wake before connecting** settings, and enable network wake on the host. A saved MAC address allows magic-packet wake requests. Bonjour sleep-proxy wake can work without a saved MAC address when the network and host support it.

The device's online badge can remain visible while a sleep proxy answers discovery requests. TidalDrift checks the requested service and retries wake requests within a bounded connection attempt. Wake requests consider remembered adapter addresses and the hostname. Connections use the current address and freshly resolved hostname addresses; a historical address alone is insufficient because DHCP may have reassigned it to another computer.

**Screen Share** waits for its Screen Sharing service to respond. **Start Cast** starts LocalCast's UDP handshake immediately and uses that response to establish readiness; macOS Screen Sharing on TCP 5900 is not a prerequisite. Screen Sharing connection attempts and magic packets are additional wake mechanisms, not proof that LocalCast is ready. A host that does not resume or start its requested service can still time out.

## Choose what to share

On the host, open the share target menu under **Metal Streaming Host** and choose **Entire Desktop**, or open an app's submenu and choose **Share App** or an individual window title. Use **Refresh App List** after opening an app or window if it is missing.

To work in just one remote window, select its title on the host, then use **Start Cast** on the client Mac. The window appears in the client's native viewer, and mouse and keyboard input operate the app on the host. The app and its files remain on the host. Both people share the host's desktop session and input; this does not create an independent session for the client.

Inside the viewer, click the top-edge chevron to open **Stream Controls**, then choose **Apps**. You can switch to **Full Display**, stream an app, expand its row to choose a window, or bring the app to the foreground. The current target also appears in the bottom status bar; clicking it opens the Apps tab.

The app list includes apps with visible, titled windows of a usable size. Hidden, minimized, untitled, background, and some system windows can be absent. Make the desired window visible on the host and refresh the list.

The host and viewer can both change the capture target. Selecting an app is a capture choice, not a restriction that prevents the connected viewer from requesting the full display. Invalid or closed app/window requests fail without automatically switching to the entire desktop.

## Keyboard, mouse, and viewer controls

The bottom status bar switches between **Remote Control** and **View Only**. Press **⌘⇧I** to toggle remote control without using the mouse.

While control is enabled and the viewer is focused, typing and pointer actions go to the host. Host Accessibility permission enables input injection. Viewer Accessibility permission enables capture of system shortcuts; without it, ordinary keys use a fallback handler.

Scroll over the streamed content to target the area beneath the viewer pointer. Mouse wheels use line scrolling; trackpads and Magic Mouse use pixel scrolling. Small deltas accumulate instead of being discarded. Scrolling over viewer controls or outside the picture does not scroll the host. Both Macs need version 1.8.6 or later for pointer-targeted scroll packets; older peers still accept the original delta-only format.

- **⌘⇧I:** release or resume remote control.
- **⌘C / ⌘X:** copy or cut in the remote app while controlling the viewer.
- **⌘V:** send the current local clipboard and wait for transfer before remote Paste. After a remote copy or cut, use that host clipboard until a new local copy replaces it.
- **⌘W while controlling:** close the remote app’s window.
- **⌘W after releasing control:** close the local viewer when Stream Controls is closed. The title-bar Close button also closes the viewer.
- **⌘Tab** and **⌘⌥Escape:** remain local so you can switch apps or open Force Quit.

The viewer supports normal macOS minimize and full-screen controls. Opening Stream Controls makes its controls local rather than forwarding clicks or keystrokes to the host.

The stream omits the host’s cursor by default so the viewer uses its local pointer. Enable **Show remote cursor in stream** on the host when you want to watch the host user’s pointer, such as during a view-only session.

## Copy, paste, and drop files

Enable **Clipboard Sync** on both Macs. You can also find it at **Settings → General → Sync clipboard during LocalCast sessions**.

Copy text, rich text, HTML, an image, or regular files on either Mac, then paste on the other. Pressing **⌘V in the viewer** explicitly sends the current local clipboard, including a copy made before connecting. The host verifies and applies the content before sending Paste. For files, it downloads the bytes first and supplies host file URLs. Automatic background file sync still uses file promises, with bytes fetched when the receiving app requests them.

If the remote app, window, or focused field changes during transfer, the host cancels the delayed Paste. The viewer shows a success or failure result. **Clipboard ready; Paste sent to the remote app** confirms that the command was sent; the app determines whether it accepts the content.

Drop regular files onto an **open Finder folder in the streamed image** to save them in that folder. The host captures the destination before downloading, preserves existing files by choosing numbered names on collision, and reports delivery only after saving. A shared app/window must be uncovered at the drop point on the host. The Desktop and arbitrary app targets are unsupported. Text/image drops continue to offer content to the host clipboard for a later paste. An offer message does not confirm completed delivery.

Install the updated build on **both Macs** for synchronized viewer Paste and file drops at a remote destination; older hosts require an upgrade. The host needs Accessibility permission. All clipboard content and viewer drops require an authenticated session.

The limit is **100 MiB total and 64 regular files**. Folders and app bundles are unsupported. [Clipboard sync](CLIPBOARD_SYNC.md) explains privacy, supported formats, file promises, and retry behavior. TidalDrop is a separate file-transfer feature; it does not use this clipboard channel.

## Tune picture quality

Start with the **Streaming Quality** slider in **Settings → Metal Streaming** or **Stream Controls → Quality**. Move toward **Fastest** to reduce the workload, or **Best Quality** for more detail. Expand **Fine-Tune Controls** to adjust frame rate, bitrate, encoder quality, and resolution individually.

Requested settings can be reduced by congestion, thermal pressure, or transport capacity. The initial quality preset is used when saved live tuning is absent; it does not overwrite existing saved tuning.

For a 5120-pixel display, start with **HEVC** and **5K / Ultrawide (5120)**. The host badge shows the requested longest edge after applying overrides and codec limits. **Stream Controls → Info** on the viewer shows the decoded dimensions. A 5120-pixel request could produce either 5120 × 1440 or 5120 × 2880, depending on the source. At 200 Mbps, the average compressed picture budget is about 208 KB at 120 fps or 417 KB at 60 fps. For small text, compare the two rates while scrolling the same document. A 100% quality setting still permits lossy video.

### Changes that apply during a session

Bitrate, frame rate, and encoder quality update live. **Video Codec**, **Streaming resolution**, and **Region-aware streaming** rebuild capture and encoding within the existing session. Changes coalesce briefly, so the picture may hold while the new stream starts; closing Settings does not cancel the change. Authentication and the clipboard channel remain in place during this rebuild.

**Adaptive bitrate**, **Forward error correction (FEC)**, **Transport profile**, **Show remote cursor in stream**, and **Thermal throttling** also apply while hosting.

- **Automatic resolution** follows quality tuning. **Native** adds no configured resolution cap. Named resolutions cap the longest edge while preserving aspect ratio. An explicit viewer resolution override takes precedence over the host’s resolution setting.
- **HEVC (Efficiency)** is the default codec. Selecting **H.264 (Compatibility)** or falling back to it during a session limits the longest edge to 3840 pixels. The host also limits frame rate by picture size. For example, 5120 × 2880 at 120 fps falls back to 3840 × 2160 at up to 60 fps. A 1920 × 1080 source can still request 120 fps. Automatic fallback leaves the saved codec and resolution unchanged.
- **Auto transport** begins conservatively and uses connection measurements to select Fast LAN behavior on a clean wired link. **Resilient (Wi-Fi)** retains pacing for uneven links. Fast LAN does not require or assume jumbo frames.
- **FEC** adds parity traffic to recover some missing video fragments. It can help on a lossy link at the cost of extra bandwidth.
- **Region-aware streaming (experimental)** captures BGRA, sends small changes as lossless tiles and uses full video for motion. For sustained motion, try turning this off to capture NV12 directly. Updated iPhone and iPad viewers automatically request full video from updated hosts.
- **Sharpen text after motion** is enabled by default within region-aware streaming. After a full picture remains unchanged for 100 ms, the host can send up to 12 lossless 192 × 96 patches for high-contrast areas. At 200 Mbps the batch is limited to 200,000 bytes. A newer picture or tile invalidates the batch. The viewer keeps the video if a patch is lost. This feature requires updated builds on both Macs.

Thermal throttling starts at **fair** pressure with a 45 fps ceiling and 75% of requested bitrate, then steps down to 30 fps / half bitrate at **serious** and 15 fps / quarter bitrate at **critical**. It never raises a lower requested frame rate. Requested quality returns when pressure clears. This reduces LocalCast work; it cannot control heat from other apps or macOS Screen Sharing.

### Changes that need reconnection or a host restart

**Latency mode**, **Drop to newest frame**, and **Loss-triggered recovery** apply to the next viewer connection.

**Balanced** measures the arriving frame interval and catches up after display stalls. For example, with six decoded pictures waiting on a clean link, Balanced can show the fifth and keep one in reserve. **Low Latency** shows the newest picture on each display tick. **Smooth** keeps a larger buffer to absorb jitter.

Stop hosting before changing the password in **Settings → Security**. Input rate changes apply to the next session.

## LocalCast + App Control

In device details, choose **Available Services → LocalCast + App Control** to open a LocalCast viewer with a floating app panel. The picture and app commands use the same connection. If a viewer is already open for that Mac, the panel uses it. The host needs password-protected LocalCast hosting enabled.

**Focus** brings an app forward. **Isolate** hides other apps on the shared desktop; it does not restrict access to one app. Closing the panel restores hidden apps and leaves the viewer open. Closing the viewer closes the panel and disconnects. You can also select a desktop, app, or window in **Stream Controls → Apps**.

To use the separate macOS Screen Sharing app, choose **Quick Connect → Screen Share** instead.

## Connection and security details

LocalCast advertises `_tidaldrift-cast._udp` and listens on **UDP 5904**. Bulk clipboard transfer uses **TCP 5906**, with connections initiated by the viewer. [Bonjour discovery](BONJOUR_DISCOVERY.md) describes discovery and address resolution; [Troubleshooting](TROUBLESHOOTING.md) covers connection failures and permissions.

Metal requires a separate Keychain password and encrypts media and control traffic with AES-256-GCM. On the viewer, choose **Remember in Keychain** to save the password after successful authentication.

### Trusted Networks

Metal starts blocked. Open the menu bar dropdown and click **Trust** next to a connected network. Connections with the same gateway fingerprint share one row. If macOS hides Wi-Fi names, choose **Show Wi-Fi names…** to request permission or verify the gateway address instead. TidalDrift does not request location updates. Use **Manage → Rename** to set a custom label. The dropdown checks the gateway each time it opens and shows the saved name when trusted. Choose **Manage → Forget** to remove it. You can also use **Settings → Security → Trust** on each Mac at home. TidalDrift remembers the IPv4 gateway, its hardware address and subnet mask. Wi-Fi and Ethernet can share a profile. The app selects the first matching physical default route. Reconnect after switching interfaces. Forgetting a profile or losing trust stops active Metal sessions when detected. Path changes trigger checks and active sessions recheck every ten seconds.

For UniFi, save the same VPN client pool on both Macs before traveling. Use the network address and prefix from UniFi, for example `192.168.55.0/24`, or a single static client address with `/32`. The pool must be private IPv4, /16 through /32, and separate from the home LAN. A remote Mac needs a utun address in that pool and a route to the saved gateway through that tunnel. Use the home Mac’s LAN IP when Bonjour does not cross the VPN. The home Mac accepts the saved LAN and VPN pool. The remote Mac accepts only the home LAN over the tunnel.

These checks identify network settings. Gateway identifiers can be spoofed and another VPN can use the same pool and route. Keep the separate Metal password. The policy covers Metal and its bulk clipboard channel. It does not disable Bonjour, SSH, macOS Screen Sharing or file sharing.

Bonjour names are discovery hints and do not prove host identity. Password pairing requires v2 on both Macs. Upgrade any v1-only peer before connecting. Clipboard bulk transfers derive their own key from the authenticated session. See [clipboard protocol and security](CLIPBOARD_SYNC.md#protocol-and-security) for its exact guarantees and remaining protocol limits.

## How the stream works

The default full-frame pipeline is:

1. **ScreenCaptureKit** supplies IOSurface-backed NV12 frames on the host.
2. **VideoToolbox** hardware encodes H.264 or HEVC.
3. **UDP transport** encrypts keyed-session packets, fragments frames, and applies pacing and optional FEC.
4. **VideoToolbox** hardware decodes complete access units on the viewer.
5. **Metal** converts YUV to display color and presents retained IOSurface textures.

Encode/decode use hardware media engines; Metal handles presentation. Packet handling, encryption, input, and clipboard work still use the CPU. Experimental region tiles add CPU copies and LZFSE compression.

Authenticated viewers can opt into length-prefixed pictures to avoid converting every compressed frame to Annex B and scanning it again. Older peers keep Annex B. The viewer acknowledges a decoded picture so the host can stop repeating startup keyframes. Video and dependent tiles share an ordered send queue in every transport profile. Optional text patches yield to new video.

The full-frame video path is **8-bit 4:2:0 SDR**. Audio, HDR, and 4:4:4 video are not implemented. Hardware codecs and Metal rendering are required; there is no software codec fallback. Initialization failures surface as connection/capture errors.

Capture transitions are serialized, including settings changes, target changes, and recovery. When macOS interrupts capture, the host stops that stream before starting its replacement. A late error from the old stream cannot stop the replacement. A failed listener or system wake triggers a host restart and client reauthentication. Recovery cancels pending clipboard transfers and Paste/drop requests; request the action again after reconnecting. Check the destination first if a file drop had already started saving. Recovery is bounded; a prolonged outage can require reconnecting.

Video loss can trigger a keyframe request. FEC can reconstruct up to two missing full-size data fragments per block, but not the short final fragment without its length. The protocol does not selectively retransmit video or acknowledge every control operation.

The receiver ignores late parity for completed pictures. Adaptive bitrate uses the viewer's incomplete-frame reports. Decoder resets and requests for a new keyframe no longer cause a separate bitrate reduction. Following a loss, clean reports allow the host to restore ten percentage points at a time, at least 2.5 seconds apart, within the transport and thermal limits.

### Diagnosing a stalled picture

If the host still answers but the picture stops changing, choose **Retry Video** or press Return when that button appears. Remote clicks pause during a video timeout. The viewer releases held buttons and keys and resumes remote control after Metal displays a picture, provided input capture and host Accessibility access are enabled. Starting another cast to the same Mac replaces a timed-out viewer.

When both Macs are updated and the viewer has authenticated, the host can confirm an unchanged desktop by sending the last picture number with its heartbeat. The viewer checks that number against the picture Metal displayed. If no picture or matching confirmation arrives for five seconds while the host keeps answering, the viewer requests a fresh keyframe. The host checks once per second and restarts capture if that request has been pending for at least two seconds. It keeps the current session and capture target. Stopping sharing in macOS still pauses the stream until you reconnect.

Open **Stream Controls → Info**. **Received** counts complete media updates, including region tiles. **Decoded** counts full pictures that VideoToolbox produced. **Displayed** counts distinct pictures after Metal completes the command and confirms presentation. Multiple tiles can appear together in one picture. A static desktop can have very low counts. Network RTT measures the heartbeat round trip and excludes capture, decoding and presentation.

Enable **Collect connection details** on the viewer before connecting. During continuous motion, compare **Decode p95** with **Display Δ p95**, the 95th percentile of time between presentations. A steady 120 Hz stream has about 8.3 ms between pictures, or 16.7 ms at 60 Hz. Intervals over 250 ms are excluded, so check stalls separately. **Queue skips** counts local decode backlog drops. **Sharpened** counts lossless patches applied in the latest reporting window.

| During visible motion | What to check |
| --- | --- |
| Received stays at zero while the host responds | Check the host’s selected display and capture state. On the host, search Console for “Restarting capture for unanswered refresh” to distinguish missing capture surfaces from missing encoder output. |
| Received advances, Decoded stays at zero in full-frame mode | The viewer requests a fresh keyframe and can restart the decoder. An authenticated viewer can request H.264 for this session if HEVC keeps failing. |
| Decoded advances, Displayed stays at zero in a visible window | The viewer retries the retained picture and can rebuild its Metal queue and texture cache. |

The viewer waits up to 30 ms for out-of-order media and discards late duplicates. If a frame is missing, it waits for an independently decodable picture. Minimized windows do not trigger display recovery. A successful login alone never enables input. When automatic recovery runs out, choose **Retry Video**. **Open macOS Screen Sharing** starts a separate connection if that service is enabled on the host.

## Developer validation

The [module source map](../TidalDrift/LocalCast/README.md) identifies implementation files. The Swift package has deterministic tests for transport, settings, capture recovery, media parsing, color conversion, and clipboard behavior. From the repository root:

```sh
cd TidalDrift
swift test
```

For release validation, run the following from `TidalDrift/` in an unlocked Mac login session. Keep the small Metal test window visible.

```sh
./Scripts/verify-localcast.sh
```

The script records the build and hardware model and runs the release test suite with `LOCALCAST_REQUIRE_HARDWARE_TESTS=1`. A missing Metal device, unavailable required codec, or unavailable system pasteboard fails the run. The window test waits for NV12 and BGRA pictures and region updates to appear, rebuilding the renderer between formats. The suite also exercises H.264/HEVC round trips, codec and resolution changes, and a synthetic IOSurface NV12 4K benchmark. The benchmark excludes capture, network, and presentation latency and uses a static image with at most three outstanding pictures. Add `LOCALCAST_MIN_4K_FPS=60` only when intentionally enforcing a 60-fps capacity threshold on controlled hardware.

To benchmark the 5K codec path on a Mac with available hardware codecs, run these from `TidalDrift/`. The first command tests 120 fps and the second tests 60 fps. Both target 200 Mbps with maximum encoder quality.

```sh
LOCALCAST_BENCHMARK_5K=1 swift test -c release --filter LocalCastMotionBenchmarkTests
LOCALCAST_BENCHMARK_5K=1 LOCALCAST_BENCHMARK_FPS=60 swift test -c release --filter LocalCastMotionBenchmarkTests
```

The benchmark uses synthetic NV12 moving bars and one-pixel strokes at 5120 × 1440 and 5120 × 2880. It reports encode and decode p50/p95, throughput with up to three pictures in flight, and luma PSNR for eight additional frames. Higher PSNR means less brightness error on this pattern. It excludes capture, network, presentation, color fidelity and text patches. Set `LOCALCAST_BENCHMARK_MBPS=150` to vary the bitrate, or `LOCALCAST_BENCHMARK_ANNEXB=1` to compare legacy framing. The optional `LOCALCAST_BENCHMARK_H264=1` test deliberately bypasses the app's H.264 resolution limit and can fail on unsupported hardware.

Before shipping streaming changes, test on **two Macs running the same revision**. Record chips, macOS versions, display resolution/scaling/refresh, codec and tuning overrides, network interfaces/MTU, and power/thermal state.

1. **Connect and control:** authenticate; switch focus, minimize, and enter full screen; type and scroll; toggle ⌘⇧I twice; verify remote ⌘W and local Close behavior; revoke host Accessibility and verify the warning.
2. **Change targets and settings:** switch desktop/app/window, close the shared window, and edit codec, resolution, region mode, and quality while streaming. Close Settings immediately after an edit. Confirm the target, input mapping, authentication, and clipboard remain correct.
3. **Exercise recovery:** test Wi-Fi and standard-MTU Ethernet, packet loss/bursts, interface changes, sleep/wake, and listener failure. Record recovery time and failures, including any needed reconnect. Confirm pending Paste requests cannot fire after reauthentication.
4. **Check clipboard:** use the [clipboard verification cases](CLIPBOARD_SYNC.md#developer-verification), including newer copies during transfers and sync disabled mid-transfer.
5. **Measure performance:** test small text, gradients, photos, and motion over a sustained session. Measure actual displayed frame intervals, input-to-photon latency, wire bitrate, memory, and thermal load. For comparisons with macOS Screen Sharing, match resolution/frame rate, warm up, repeat runs, and report raw results plus median, p95, worst case, and failures.
6. **Verify display recovery.** Connect to an idle desktop. Confirm the first picture appears before the viewer reports streaming. Minimize for 30 seconds, change the desktop while hidden, and restore. Confirm the viewer shows the new picture and the hidden interval triggered no reconnect. Repeat during motion with region updates enabled. Record any instance of a healthy connection indicator over a frozen picture.

7. **Verify session cleanup.** Close the viewer during motion. Check that the macOS screen capture indicator clears for TidalDrift and its streaming assertions disappear from `pmset -g assertions`. Reopen immediately and verify the new picture responds to input. Repeat with the viewer force-quit, allowing seven seconds for the host to detect the missing viewer. Let the host sleep, then start another cast without toggling hosting.

For the wake regressions, enable auto-wake in TidalDrift and network wake on the host, then test these cases:

1. Sleep the host and launch **Screen Share** while its Bonjour entry still looks online. Repeat after it looks offline, with a saved MAC address and with only the sleep-proxy path available. Verify the Screen Sharing service becomes usable, not merely discoverable.
2. Leave a stale Wi-Fi address among the device's candidates while Ethernet remains reachable. Repeat Screen Share and Start Cast using the hostname and alternate adapter. Record timeouts and the address that succeeds.
3. Disable macOS Screen Sharing, leave LocalCast hosting enabled, and sleep the host. **Start Cast** must attempt its UDP handshake without waiting for TCP 5900. Verify authentication, first video, and keyboard/mouse control.
4. For closed-lid behavior, connect the host to AC power and test both with a connected display and with no display. **Allow a virtual display on a headless Mac** is enabled by default in Metal Streaming settings; when a physical display is connected, LocalCast must never add a virtual display during wake, a Screen Sharing connection, or a display mode switch. Only when both ScreenCaptureKit and Core Graphics report zero usable displays twice may LocalCast attempt one temporary display for the viewer. Close the viewer and confirm its power assertions and any temporary display are released.

Capture `pmset -g log` and TidalDrift log timestamps to distinguish network DarkWake, full wake, listener recovery, and first video; the system's full-wake notification alone does not identify every network wake ([Apple DTS explanation](https://developer.apple.com/forums/thread/770517)). These steps are a manual validation plan; they do not establish that hardware wake testing has passed.

Unit tests and the synthetic benchmark complement these checks; they do not replace two-Mac validation or certify a particular resolution/frame-rate target.

[Documentation index](README.md)

### Optional network tuning

In **Settings → Metal Streaming → Network tuning**, enable **Smooth outgoing
traffic** to set a shared byte budget for video and region updates. With the
setting off, the transport profile determines the spacing of each frame's bursts.

- **Sending limit** sets the maximum paced media rate (100–10,000 Mbps). Start
  above your video bitrate and below your measured connection speed. It does not
  raise or lower the encoder's quality setting.
- **Burst size** controls how much data is handed to the network at once
  (8–64 KB, default 16 KB). Smaller bursts spread traffic more evenly; larger
  bursts reduce scheduling work.
- **Backlog allowance** limits waiting media to a time-based budget (50–500 ms,
  default 100 ms). A single large frame is allowed to finish even if it takes
  longer; the hard queue limit is still 8 MB.
- **Adjust sending speed automatically** reduces the pacing rate when the viewer
  reports incomplete frames and restores it gradually during clean periods,
  within 25–100% of your chosen sending limit. This does not determine whether
  the cause was the network or either Mac.
- **Collect connection details** is independently optional and enabled by default.
  Host settings show cumulative observed sends, local send failures, and media
  skipped to keep the sending queue bounded. Viewer Stream Controls → Info adds
  decoding retries and deliberate playback skips. These counters have different
  meanings and are not combined into a packet-loss percentage. Diagnostics add
  completion callbacks, so you can turn them off if you want to minimize
  per-packet overhead.

Restart hosting to apply sender settings; reconnect the viewer to apply its
extra counters. **Reset network tuning** restores the defaults (traffic
smoothing off, connection details on) for next start. No diagnostic pop-ups are
added. Keyboard, mouse, and heartbeat messages retain their immediate send path.

The optional scheduler preserves media order across frame boundaries, caps each
connection's accepted media queue at 8 MB, and requests a fresh picture after
skipping media under overload. Pending delta frames and tiles wait for a fresh
video keyframe before normal delivery resumes. For comparison, the device's **Network Speed
Test** now offers UDP delivery-test limits of 100, 250, 500, and 1000 Mbps. It caps
the requested rate at half the measured TCP speed and displays the actual
sending rate alongside the target. Loss describes packets sent at the actual rate.
Use the same picture settings and content for tuning-on/tuning-off comparisons;
a clean iperf test alone does not establish an improvement to streaming.
