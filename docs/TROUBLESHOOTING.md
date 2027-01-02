# Troubleshooting

[Documentation](README.md) · [Getting started](GETTING_STARTED.md)

Start with the section that matches what you see. Most connection problems come down to the target service, network reachability, the credential for that service, or macOS permissions.

## TidalDrift opens without a main window

This is expected. Click the menu-bar icon for **Nearby Devices**, hosting controls, and **Settings…**. Clicking the Dock icon activates the app.

## A device is missing

1. Confirm the target is awake and connected to the same local network.
2. Leave **Peer Discovery** enabled and choose **Settings → Network → Rescan Nearby Devices**.
3. Allow TidalDrift local network access on macOS versions that request it.
4. Check that the target advertises or runs the service you want: TidalDrift, VNC, SMB, or SSH.
5. Check whether guest Wi-Fi, network isolation, or a VPN prevents the two computers from reaching each other.

Bonjour discovery usually stays on the local network segment. **Settings → Network → Rescan Nearby Devices** also probes the local IPv4 /24 subnet, which does not cover every address on larger networks. See [Discovery and networking](BONJOUR_DISCOVERY.md) for service details and diagnostics.

## LocalCast hosting is blocked or paused

The status under **LocalCast Host** in the menu bar explains what is wrong. For details, choose **Network Check…** from that status, from the **⋯** menu beside LocalCast Host, or from **Settings → Diagnostics → Permissions**.

| Status | What to do |
| --- | --- |
| **No Wi-Fi or Ethernet connection** | Connect this Mac to your local network. |
| **Can’t find this network’s router** | Wait a moment and click **Retry**. If a VPN is connected, check whether it allows local network access. |
| **VPN is routing your local network** | Turn on the local network access option in your VPN app, or ask whoever manages the VPN. TidalDrift can detect this but cannot override it. |
| **Paused, waiting for …** | Hosting resumes when that trusted network returns. Click **Cancel** to leave hosting off. |
| **LocalCast Host ran into a problem** | Follow the message shown, then turn hosting on again. |
| **Hosting, but not visible to nearby devices** | Bonjour registration failed. Connect by IP address, or turn hosting off and on. |

Network Check shows the active interface, the gateway, whether your local subnet is routed through a VPN, Bonjour registration, Local Network permission, and the most recent LocalCast UDP send error. macOS has no direct way to read Local Network permission, so TidalDrift briefly browses for Bonjour services while the window is open and reports the result. It does not advertise anything for this check.

**Copy Diagnostics** copies these results as text. The text includes local IP addresses. It leaves out passwords, keys, network names, and MAC addresses.

When a connection fails, the alert offers a related action such as **Open Network Check**, **Open Settings**, or **Open Device Details**.

To connect from another device by IP address, click the address under this Mac’s name in the menu bar to copy it. The address refreshes each time the menu opens and is the one LocalCast uses on a trusted network.

## The viewer says “Disconnected”

After a connection drops, the viewer tries to recover for about 30 seconds. If that fails, or if a host never answers a new connection within a minute, the viewer explains why and offers **Reconnect** and **Close**.

**Reconnect** starts a new session the same way the menu bar does. It checks that you are on a trusted network and asks for the host password if it isn’t saved in Keychain. If the trusted network is still unavailable, the window stays open and shows the reason.

## “Metal Stream Unavailable”

On the target Mac:

1. Confirm TidalDrift is running.
2. Open **Settings → Metal Streaming** and check the displayed error, if any.
3. To replace a forgotten password, stop hosting and click **Set Host Password…** with authentication enabled.
4. Grant Screen Recording and enable **Host this Mac**.

On the viewer, refresh discovery and retry **Start Cast**. Enter the Metal Streaming password set on the host. If it fails, correct the password and click **Try Again**. Select **Remember in Keychain** to update the saved password after successful authentication. **Details → Saved Credentials → Forget Metal Streaming Password** removes the saved entry. Both Macs need [LocalCast](LOCALCAST.md) builds supporting v2 authentication.

A working VNC connection does not establish that LocalCast is enabled. LocalCast uses UDP port 5904; its bulk clipboard channel uses TCP 5906.

## The picture works, but mouse or keyboard control does not

Stop hosting, set a password in Security, then restart hosting. On the host, grant TidalDrift **Accessibility** permission. In the viewer, enable remote input and make the viewer window active. **Command–Shift–I** toggles remote input capture.

If ordinary keys work but system shortcuts stay local, check Accessibility on the viewer too. Some shortcuts are intentionally kept local, including **Command–Tab** and **Command–Option–Escape**.

Reconnect after changing permissions if input still does not work. See [LocalCast](LOCALCAST.md) for input behavior.

## The stream is blurry, delayed, or stutters

Open the viewer’s **Stream Controls → Quality** and try a lower resolution or bitrate. Adjust **Transport profile** on the host under **Settings → Metal Streaming**. A stable wired connection can help distinguish a network problem from a host or viewer limit.

For a TidalDrift peer, open **Details → Network Speed Test → Run Test** to measure latency and UDP throughput. Both Macs need a version with the speed-test responder.

The [LocalCast guide](LOCALCAST.md) explains which controls apply live and which rebuild capture. Keep both apps updated when comparing behavior.

## Screen Sharing refuses the connection

Confirm **Screen Sharing** is enabled on the target and the account is allowed to connect. If Screen Sharing prompts for a password after an update, enter the remote account’s password there. TidalDrift can suggest a username but no longer forwards a saved password. Metal Streaming uses its own password.

If macOS reports that access is “not permitted,” review the allowed users and try turning Screen Sharing off and back on at the target. Check that the target’s firewall permits the service.

For Linux targets, confirm the VNC server is listening and use its VNC password. The [Pi guide](RASPBERRY_PI.md) includes service and port checks.

## The controlled Mac's physical display goes black

If you chose **Screen Share (VNC)** and the remote picture still works, check the connection type in Apple's Screen Sharing app. **High Performance** blanks the controlled Mac's physical displays when you connect as its logged-in user. Disconnect from the viewer, or press **Esc** on a keyboard connected to the controlled Mac to end the session. The Esc shortcut works with **Screen Sharing** enabled, but not with **Remote Management**. See [Apple's screen sharing type guide](https://support.apple.com/guide/mac-help/mchl1883115d/mac).

To keep the physical display visible, select **Standard** when connecting. For a saved, editable connection, open **Window → Connections → All Connections** on the viewer, click the connection's **Info** button, and change **Screen Sharing Type** to **Standard**. See [Apple's connection settings](https://support.apple.com/guide/mac-help/change-screen-sharing-connection-settings-mac-mchl67d5398b/mac).

If the viewer also stops responding and the Mac remains inaccessible after disconnecting, display blanking alone does not explain the failure. Record the time, which Mac went black, whether you used **Screen Share (VNC)** or **Start Cast**, and whether a previously working SSH connection could still reach it. Those details help distinguish a display issue from a system or network failure.

## SSH signs in as the wrong user

The menu-bar SSH shortcut uses the username of your current Mac account. When the target has a different username, open Terminal and specify it:

```bash
ssh remote-user@computer.local
```

Terminal handles SSH authentication. Changing a LocalCast password does not change the SSH account.

## Clipboard content or files do not arrive

Enable **Clipboard Sync** on both Macs and keep a password-authenticated LocalCast session open. Files and bulk content also require TCP 5906.

Content marked confidential or transient is intentionally skipped. See [Clipboard sync](CLIPBOARD_SYNC.md) for supported formats and limits, or [File transfer](FILE_TRANSFER.md) for a TidalDrop problem.

## Permissions stopped working after a development build

The development build script resets TidalDrift’s Screen Recording, Accessibility, Input Monitoring, and Local Network grants. Reopen the app and grant the permissions it needs.

First check the individual settings from **Settings → Permissions**. If grants remain stuck, **Fix All Permission Issues** attempts to reset those four permission categories; you will need to grant them again. Despite older explanatory text in the app, that combined action does not restart the Screen Sharing service.

If you have multiple copies installed, use **Settings → Maintenance → Scan & Cleanup…** to review them. Run the intended copy from Applications. See [Contributing](../CONTRIBUTING.md) for development-install details.

## A sleeping device does not wake

Check **Settings → Network → Enable Wake-on-LAN** and the target’s Wake for network access setting. Open **Details** to review or discover its MAC address and use **Wake Device**.

Wake-on-LAN depends on the target’s hardware, power state, and network. A successful wake-packet send does not guarantee that the computer has woken or that its services are ready.

### LocalCast works with the lid closed only while Screen Sharing is connected

A network wake can leave the Mac in **DarkWake**, where network services can run before a usable desktop is available. LocalCast must recover its listener, request remote user activity, and obtain a capturable display. An active macOS Screen Sharing session can mask a failure in that recovery path.

Keep the host connected to power for this test, enable **Wake for network access**, and enable **Wake-on-LAN** and **Auto-wake before connecting** in TidalDrift on the viewer. [Apple’s sleep and wake settings guide](https://support.apple.com/guide/mac-help/mchle41a6ccd/mac) explains the host setting. Leave TidalDrift hosting before closing the lid. Give the connection up to a minute to recover; a device listed as online may still be asleep.

If the viewer reports no response, record whether the host woke and whether the same connection works with the lid open. If it connects but shows no video, record that separately: the network is responding, but capture or display recovery may have failed. LocalCast normally waits for an existing display. For an intentionally headless host, enable **Settings → Metal Streaming → Allow a virtual display on a headless Mac**, then restart hosting. If macOS lists a sleeping or mirrored monitor, LocalCast does not add a virtual display. Closed-lid behavior depends on the Mac and macOS version.

If macOS stops capture or several capture attempts fail in a minute, LocalCast pauses that viewer and releases its wake assertions. When the display is available again, close the viewer window and reconnect. You do not need to restart TidalDrift.

## Report a reproducible problem

Open an [issue](https://github.com/goldberg-consulting/measured.one.tidaldrift/issues) with:

- TidalDrift versions on both computers, macOS/Linux versions, and computer models.
- The action you used: Start Cast, Screen Share, File Share, SSH, TidalDrop, or clipboard sync.
- Steps to reproduce, expected result, actual result, and the exact error.
- Whether the connection uses Wi-Fi, Ethernet, a VPN, or separate network segments.
- The output of **Network Check → Copy Diagnostics**.
- Relevant results from **Settings → Tests**, and whether you were hosting during those tests.

For logs, use Console on macOS and filter by the TidalDrift process or subsystem `com.tidaldrift`. Review excerpts before posting: logs can include device names, addresses, usernames, and file paths.
