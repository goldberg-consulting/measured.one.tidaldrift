# File transfer

[Documentation](README.md) · [Clipboard sync](CLIPBOARD_SYNC.md)

Use **Tidal Transfer** for batches of files and folders. TidalDrop, Finder file sharing, and LocalCast clipboard transfer are also available.

## Tidal Transfer

Open **Tidal Transfer…** from the menu-bar app, choose a destination, and drop Finder items into the window. You can add more drops while a copy runs. Each queued batch keeps the destination selected for that drop.

### Copy to another Mac

Both Macs need a version that supports encrypted Tidal Transfer batches. Version 1.9.0 used the older plaintext format. If the connection fails, update both Macs. Tidal Transfer never falls back to the plaintext format.

1. On the receiving Mac, open Tidal Transfer and turn on **Allow incoming Tidal Transfer batches**.
2. On the sending Mac, choose the nearby Mac, check its displayed address and drop your files.
3. Compare **all eight digits** on the two screens. If the codes match, choose **Codes Match** on each Mac within 75 seconds. If you cannot compare the codes, if they differ, or if you weren’t expecting a transfer, choose **Decline**.
4. Find the saved batch in a dated folder under the receiver’s **Settings → General → TidalDrop** destination. The sender reports completion after the receiver verifies and saves the batch. If the receipt is lost, check the receiver before retrying.

Each batch gets a new comparison code. Device names and IP addresses alone cannot establish trust. The other Mac can see the item count and total byte count before you approve. The sender waits for both approvals before sending the file list or file contents. Closing the window turns off receiving. Outgoing copies continue while TidalDrift runs. Reopen the window to compare codes, check progress or cancel.

### Copy to a network folder or NAS

Mount the share in Finder and choose the destination folder in Tidal Transfer. The other computer does not need TidalDrift. The mounted share provides its own transport security. Up to four files copy concurrently. A name collision gets a numbered name. On compatible local volumes, macOS can clone an ordinary file without copying all of its data immediately.

### Retry a copy

**Retry Batch** starts a new attempt using the current contents of the original files and the same destination. Each Mac-to-Mac retry requires a fresh code comparison. A retry is unavailable when a mounted share might already have published part of the selection, when staging cleanup failed, or when the final receipt is missing. Check the destination before copying again in those cases.

After a successful local or mounted-folder copy, **Reveal in Finder** selects the destination folder.

### Direct batch details

Small files share one TCP connection and one manifest. Tidal Transfer packs their contents into writes of up to 1 MiB without building a temporary archive. The receiver verifies a SHA-256 digest before publishing the directory.

**What a direct batch preserves:** ordinary file contents, names, folder structure (including empty folders), executable status and modification times to the second. It does not reproduce ownership, ACLs, Finder tags, general extended attributes or hard-link identity. Links, special files and resource forks are refused. Use a mounted folder for Mac metadata or bundles that need these features. Limits per direct batch: 50,000 entries, 64 GiB of file contents and an 8 MiB manifest. Incoming files carry macOS quarantine and use private permissions.

Direct batches use TCP port 5902. The TTB2 protocol commits to the sender’s fresh X25519 public key before exchanging keys. HKDF-SHA256 derives the comparison code and separate AES-256-GCM keys for each direction. Encrypted records authenticate their operation and order, including the final receipt. Trust lasts for one batch. The receiving toggle applies only to Tidal Transfer batches. Legacy incoming files from older apps have a separate opt-in switch.

## Send with TidalDrop

1. On each receiving Mac, open Tidal Transfer and enable incoming batches.
2. Drag files or folders from Finder onto TidalDrift’s Dock icon. To keep it there, drag the app from **Applications** to the apps area of the Dock.
3. Select the destination Macs and click **Send**. The transfer window queues a separate batch for each Mac. Compare the eight digits on each pair of screens before approving.
4. For a NAS or a mounted share, click **Choose a Folder or Mounted Share…** in the Dock picker and select the destination directly. TidalDrift no longer guesses which volume belongs to a device from a partial name match.

### Where files go

Direct batches use dated folders under **Settings → General → TidalDrop**. The default location is `~/Public/Drop Box`. Mounted copies use the folder you picked.

### Direct transfer behavior

New senders always use encrypted batches on TCP port 5902. The Dock picker and transfer window preserve directory structure and share the same activity queue.

**Receive legacy TidalDrop files** is off by default. Enable it only to receive individual files from an older app on a trusted network. This separate listener mode accepts unencrypted, unauthenticated incoming files from local network addresses without a confirmation. Turn it off after receiving. It does not enable older plaintext batch transfers.

## Browse a shared folder

Enable **File Sharing** on the target and configure the folders and accounts allowed to access them.

Hover over the device in TidalDrift and click **File Share**. Finder opens the SMB connection and handles sign-in and share selection. After mounting a share, use Finder to copy, move, and organize its files.

The target does not need TidalDrift for ordinary SMB access. A discovered Linux peer needs an SMB server if you want to use this path; the Pi companion does not configure one.

## Copy and paste in LocalCast

During a password-authenticated LocalCast session, enable **Clipboard Sync** on both Macs, copy files in Finder on one Mac, and paste on the other. The destination app chooses where the pasted files go.

This is separate from the TidalDrop receiving folder. Read [Clipboard sync](CLIPBOARD_SYNC.md) for file limits, supported formats, and how large transfers work.

## If a transfer fails

- **No receiving device:** choose **Settings → Network → Rescan Nearby Devices**, then confirm the target’s app is running.
- **Direct transfer cannot connect:** check the receiver’s **Drop** status indicator and firewall access for TidalDrift. Direct transfers use TCP 5902.
- **Files are not in the expected folder:** check the receiver’s TidalDrop destination or the mounted folder selected by the sender.
- **Cannot write to the destination:** choose a writable folder on the receiver; for mounted shares, check the remote account’s write access.
- **A folder will not send via the Dock:** check that both Macs support encrypted batches and that the selection meets the direct batch limits above.
- **A Pi is visible but does not receive:** the companion advertises VNC and SSH, not a TidalDrop receiver. Use SSH-based file transfer or configure a shared folder.

See [Troubleshooting](TROUBLESHOOTING.md) for discovery and permission checks.
