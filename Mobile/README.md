# TidalDrift Mobile

Native viewer for encrypted TidalDrift LocalCast streams and Screen Sharing (VNC). Requires iOS or iPadOS 17 or later. The adaptive grid and video surface resize with the window, including when folding, rotating or using iPad multitasking.

## Share an iPhone or iPad screen with a Mac

Install builds containing this feature on both devices. Allow Local Network access and connect to the same IPv4 subnet. Screen sharing from iPhone or iPad requires a direct local network connection (VPN routes are rejected).

1. On the Mac, trust your local network in TidalDrift’s LocalCast settings. Click the wave menu and choose **Receive iPhone or iPad Screen…**. Keep the receiver window open. The Mac can receive without enabling LocalCast Host or granting Screen Recording or Accessibility.
2. On the phone or tablet, tap **Share My Screen**. Pick a discovered Mac on your local network or enter its displayed IPv4 address manually, enter the 12-character one-time code within three minutes, and tap **Continue**.
3. On iOS or iPadOS 27 or later, approve the system sharing picker. On versions 17 through 26, tap the broadcast button within two minutes, then **Start Broadcast**. The system recording indicator stays visible when switching apps. Notifications may appear on the Mac.
4. Stop from the system sharing or recording controls, or close the Mac receiver window. Generate a fresh code for each new session. If pairing fails, check the address, local network permissions and inbound TCP 5907 on the Mac.

The Mac receives video only. The mobile device sends encrypted JPEG frames up to 1440 pixels on the long edge at roughly 12 fps, with one frame in flight. Both sides use LocalCast v2 pairing. The ReplayKit extension consumes its invitation from a separate shared Keychain group. The receiver accepts one device on the trusted LAN and clears the picture on disconnect. No recording is saved.

Run `./test-mirror.sh` on macOS to test the sender and receiver over loopback with synthetic frames. On real devices, check pairing failure, orientation, switching apps, stopping from either end, and loss of network trust. Use Xcode 27 or newer to compile both capture paths. The app and extension use automatic signing and must share the same team and build number.

## TestFlight, Bonjour and WiFiman VPN

Accept the private TestFlight invitation and install TidalDrift on your iPhone or iPad. Allow Local Network access. Pull down to refresh. With more than five computers, search by name, IPv4 address, or advertised service. Multiple services at one address appear on one card. TidalDrift lists LocalCast, TidalDrift, TidalDrop, Screen Sharing, SMB, AFP and SSH advertisements. Discovery does not enable those protocols on the phone.

Tap a card to connect using the last successful mode and saved login. For Screen Sharing, if a Mac that previously identified itself isn’t advertising that identity, TidalDrift opens the login sheet so you can check the address first. Long-press for **Connection options**, **Rename**, or **Pin**. Pinned computers stay alongside the five most recent unpinned computers. In Connection options, use **Advanced** for a different Screen Sharing port. **Remember in Keychain** starts off and keeps your last choice. To remove an existing login, choose **Forget saved login**.

If the same peer appears at another address, check the new address on the Mac before choosing **Move and Connect**. Discovery cannot verify the Mac’s identity. If another peer appears at a saved address, verify the address and enter a fresh login. Signing in without **Remember in Keychain** does not transfer the old login to the new peer.

To send the Mac download page to another device, choose **Share Mac App Link** in Help & About or the setup card.

When connected over **WiFiman VPN** (or another L3 VPN tunnel on `utun*`/`ipsec*`), Bonjour mDNS discovery is not forwarded across the VPN. TidalDrift shows a VPN status banner, surfaces recent Macs that are reachable over the tunnel, and lets you connect by entering your Mac’s private home LAN IPv4 address (public internet IPs are still blocked). On the host Mac, add your UniFi/WiFiman VPN client pool CIDR (for example, `192.168.2.0/24`) to your Trusted Network in **Settings → Security** so the Mac accepts routed UDP 5904 traffic from the VPN subnet.

For a computer marked **LocalCast & Screen Sharing not advertised**, open the wave menu on the host Mac. Choose **Set Host Password**, trust the local network and enable **LocalCast Host**. If the host is already running, **Change Host Password** restarts hosting and disconnects current viewers. Use **Try LocalCast Anyway** if the host is running but its LocalCast advertisement is missing.

## Control a Mac with gestures

A gesture guide appears the first time you control a Mac. Reopen it from the connection stats in the viewer toolbar.

- Tap to click. Tap with two fingers to right-click.
- In Touch mode, holding also right-clicks and dragging moves items. A two-finger drag scrolls at Fit and pans when zoomed in. Drag with three fingers to scroll while zoomed in.
- In Trackpad mode, drag to move the cursor and hold, then drag, to move items. A two-finger drag scrolls and a three-finger drag pans.
- Pinch to zoom, or double-tap with two fingers to switch between Fit and 2x.

## Type on a Mac

Tap a remote field, then tap the keyboard icon. Tap other fields without closing the keyboard. The desktop resizes above the docked keyboard. Swipe the shortcut strip sideways for more keys, including ⌘C, ⌘V, ⌘Tab and ⌘Space. Hold an arrow key to repeat it. Command, Control, Option and Shift apply to the next key. For example, tap ⌘ then A to select all. Double-tap a modifier to lock it and tap it again to unlock. Return and Esc go to the Mac. Done hides the keyboard without disconnecting.

The Paste button beside Done types text copied on your iPhone or iPad, up to 1,000 bytes. TidalDrift reads the clipboard only when you tap that button and sends nothing if any character is unsupported. Tap Stop or type any key to cancel. ⌘V pastes from the Mac’s own clipboard.

A hardware keyboard types on the Mac without opening the on-screen keyboard, including arrows, Esc, function keys and ⌘ shortcuts. iOS and iPadOS keep some system shortcuts, such as ⌘Tab, ⌘Space, ⌘H and ⌘Q, for themselves. Use the on-screen ⌘Tab and ⌘Space shortcuts for the first two. A mouse or trackpad moves the cursor, drags, right-clicks with a secondary click and scrolls.

The Mac must allow remote control through Accessibility. The keyboard closes when the app leaves the foreground or control is revoked. Typing uses US English Mac key positions. Emoji, composed input and other keyboard layouts are not supported.

## Direct development install

1. Connect a registered device to the Mac, pair it and enable Developer Mode under Settings → Privacy & Security.
2. Open Xcode → Open Developer Tool → Device Hub. Select the device and add `dist/TidalDrift-Mobile.ipa` in Apps. For a new device, open `TidalDriftMobile.xcodeproj`, select your development team and the connected device, and run the app with ⌘R.
3. On the Mac, trust the local network in TidalDrift, set a LocalCast password and enable hosting. Grant Screen Recording access. Updated hosts honor the viewer's request for full video automatically. On older hosts, turn off region-aware tile updates. Grant Accessibility only if you want remote clicks.
4. Join the same IPv4 subnet over Wi-Fi or Ethernet. Allow Local Network access, choose the Mac or enter its local address, verify the address and enter the password. The viewer uses UDP 5904. Saved credentials are tied to the IP address and stored in this device’s Keychain.
5. Tap for a click. Hold or tap with two fingers for a right-click. Backgrounding ends the session. If no picture appears, check Mac permissions and try H.264.

The Mac viewer supports full frames, clicks and keyboard input. Tile composition, audio, file transfer and clipboard sync are outside this build. Subnet checks restrict routing. They do not authenticate a physical network. Keep Mac network trust and password protection enabled.

## Build from this directory

Run `./test.sh` for pairing and subnet checks and `./build-device.sh` for a signed development package. Xcode must have a matching signing identity and device profile. Run `xcodegen generate` after changing project.yml. Keep dist private because the embedded profile contains device identifiers.

Before distributing, test discovery, wrong and correct passwords, video, click accuracy after resizing, background disconnect and network changes on real devices.

## TestFlight Distribution

Run these commands from Mobile on the signing Mac. The API workflow uses Xcode for signing and upload, and Apple’s REST API for build numbers, processing and distribution. Keep the Mac's signing identities available and its login keychain unlocked.

1. In [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api), create a dedicated Developer team key named TidalDrift TestFlight. Apple team keys cover all team apps. Download the key once and keep it private.
2. Run `./testflight.sh setup ~/Downloads/AuthKey_XXXXXXXXXX.p8` with the actual filename. This copies it into `~/.appstoreconnect/tidaldrift` with owner-only permissions and checks access. Secure the original separately. Never commit it.
3. Run `./testflight.sh status 4` to check the existing build without writing anything.
4. Run `./testflight.sh release` once per release. It selects the next build number for the current iOS version, runs tests, signs, uploads an externally eligible build (`testFlightInternalTestingOnly = false`), and waits up to 30 minutes for Testing in the Eli group. Pass `--external` to also assign the build to the external `iOS Pilot` group (and optional `--whats-new "..."` to set `en-US` TestFlight release notes), or `--internal-only` for an internal-only upload. Run one release at a time.

`./testflight.sh check` reports the next build without uploading. If processing times out or group assignment fails, check the upload in Apple and run `./testflight.sh resume 5` (with `--external` if targeting `iOS Pilot`) with the uploaded number. This retries distribution without uploading again. A 403 can mean the role lacks permission. Check the failed operation before changing access. The script never changes compliance answers or adds testers.

The original Xcode account workflow remains available via `./testflight.sh archive` and `./testflight.sh upload`. It requires manual group assignment.

## Export compliance

The approved declaration in Info.plist sets ITSAppUsesNonExemptEncryption to false. This build uses Apple CryptoKit and CommonCrypto for encrypted streaming. Reassess the declaration before changing cryptography or adding dependencies that implement their own encryption.
