# tidaldrift-pi

Make a Raspberry Pi or Debian-family Linux machine discoverable in TidalDrift on a Mac. This package advertises SSH through Bonjour, publishes Screen Sharing only while the TigerVNC desktop is running, and provides the `tidaldrift-vnc@` service.

The desktop is independent of the physical display: display `:1`, TCP port 5900. Default geometry is **1920 × 1080**; override with `TIDALDRIFT_PI_GEOMETRY` in `/etc/default/tidaldrift-pi` (for example `1280x720`). It can run headless once a compatible desktop environment is installed and configured. The package does not install a desktop environment, LocalCast, a TidalDrop receiver, or a file server.

## Set up

Use a systemd-based machine and an existing non-root account. The VNC unit resolves the home directory with `getent passwd`, not only `/home/<username>`. Replace `youruser` below with that account.

The package depends on `avahi-daemon` and `tigervnc-standalone-server`. SSH is a recommended package, so ensure it is installed and enabled:

```bash
sudo apt install openssh-server
sudo systemctl enable --now ssh avahi-daemon
```

Check for another VNC server before starting this one:

```bash
sudo ss -ltnp 'sport = :5900'
```

Stop any competing server. For a system `wayvnc.service`, use `sudo systemctl disable --now wayvnc.service`. The setup helper can offer to stop another listener on port 5900 when you run it interactively, but it ignores its own `tidaldrift-vnc@` instance. Only one `tidaldrift-vnc` user instance can run because every instance uses the same display and port.

Set the VNC password, then start and enable the desktop:

```bash
sudo tidaldrift-pi-setup youruser
systemctl status tidaldrift-vnc@youruser.service
```

The helper restarts the service (so a password change takes effect), waits for TCP 5900, prints service logs and exits with an error if the desktop does not start, and prints the machine's IPv4 address for manual connect on iPhone or iPad.

The password belongs to VNC and is separate from the Linux login password. Classic VNC authentication uses at most eight password characters. This server uses `VncAuth` for macOS Screen Sharing compatibility; its traffic is not encrypted. Keep TCP 5900 on a trusted local network.

## Connect from a Mac

Open TidalDrift's **menu bar panel**, choose **Settings → Network → Rescan Nearby Devices**, and find the machine under **Nearby Devices**. Hover over its row and select **Screen Share (VNC)**. Enter the VNC password when macOS Screen Sharing prompts.

The **SSH** shortcut uses the current Mac account name. When the Linux username differs, open **Details** for the device and set **Username**; TidalDrift uses that saved name for Screen Share, File Share, and SSH from the menu bar and Details. You can also open Terminal explicitly:

```bash
ssh youruser@raspberrypi.local
```

Use the machine's real hostname or IP in place of `raspberrypi.local`. To connect directly to its desktop:

```bash
open 'vnc://raspberrypi.local:5900'
```

Use the VNC password for Screen Sharing and SSH keys or the Linux account password for SSH. LocalCast requires a Mac host and is not provided by this package.

## VPN and Avahi

By default Avahi may advertise on every interface, including a VPN tunnel. To restrict discovery to local Ethernet or Wi‑Fi, set `allow-interfaces=` in `/etc/avahi/avahi-daemon.conf` to those interface names (comma-separated), then run `sudo systemctl restart avahi-daemon`.

## Maintain and troubleshoot

Read service state and logs:

```bash
systemctl status tidaldrift-vnc@youruser.service
journalctl -u tidaldrift-vnc@youruser.service -n 80 --no-pager
sudo ss -ltnp 'sport = :5900'
```

- **Missing password:** run the setup helper for the same user as the service instance. The unit checks `~/.config/tigervnc/passwd` and `~/.vnc/passwd` under the user's home from `getent`.
- **Port already in use:** stop the other VNC server or user instance; rerun setup if the helper reported a conflict.
- **Blank desktop or session exits:** install and configure a compatible desktop environment; check the user's TigerVNC logs as well as the service journal.
- **Incompatible server error:** the packaged unit requires `-SecurityTypes VncAuth`. Use a `vnc://` URL without a username for password-only VNC.
- **Not discovered:** check `systemctl status avahi-daemon`, then run `sudo systemctl reload-or-restart avahi-daemon`. Verify both machines can communicate on the local network.

To change the VNC password, run `tigervncpasswd` while signed in as the desktop user, then restart the service (or rerun `sudo tidaldrift-pi-setup youruser`):

```bash
sudo systemctl restart tidaldrift-vnc@youruser.service
```

To stop hosting:

```bash
sudo systemctl disable --now tidaldrift-vnc@youruser.service
```

Stopping the service withdraws the Screen Sharing Bonjour record (`_rfb._tcp` and `screen=1` in the peer beacon).

## Installed files and removal

- `/etc/avahi/services/tidaldrift-ssh.service`: SSH advertisement on TCP 22.
- `/etc/avahi/services/tidaldrift-rfb.service`: created when VNC is running; VNC on TCP 5900.
- `/etc/avahi/services/tidaldrift-peer.service`: generated TidalDrift peer metadata (`screen=1` only while VNC runs).
- `/etc/default/tidaldrift-pi`: geometry defaults.
- `/etc/tidaldrift/peer-id`: stable ID used to associate device records and saved credentials across address changes. It is not an authentication secret.
- `/lib/systemd/system/tidaldrift-vnc@.service`: the virtual desktop service.
- `/usr/bin/tidaldrift-pi-setup`, `/usr/bin/tidaldrift-pi-avahi`, `/usr/bin/tidaldrift-pi-vnc-start`: setup and lifecycle helpers.

The peer advertisement's port 5959 is metadata only; no server listens there. Its **TD** badge does not imply support for all Mac features.

`apt remove tidaldrift-pi` stops VNC instances and removes generated Avahi files, but retains the peer ID and packaged configuration files. `apt purge tidaldrift-pi` also removes the peer ID and package configuration. Neither deletes user-owned VNC files from home directories.

For installation, build instructions, and additional diagnostics, see the [Raspberry Pi and Linux guide](https://github.com/goldberg-consulting/measured.one.tidaldrift/blob/main/docs/RASPBERRY_PI.md).