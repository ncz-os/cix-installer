![NCZ-OS 26.10 Cygnus desktop](https://gitlab.com/ncz-os/cix-installer/-/raw/main/docs/screenshots/26.10/00-hero.jpg)

# NCZ-OS 26.10 "Cygnus" — Preview 5

> **Superseded by [Preview 6](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview6.md).** These notes describe the images of 2026-12-12.

Preview 5 uses Debian Testing (Forky). Choose arm64 for CIX Sky1 or amd64 for Intel/AMD PCs and Apple T2 Macs. There is one installer image per architecture. You choose **Desktop** (the Singularity desktop) or **Server** (Magnetar, console only) in the first installer dialog.

**Builds:** amd64 `2026.12.12-f44e5d7d4`, arm64 `2026.12.12-5c4b67605`. Release date: December 12, 2026.

Preview 5 is a test release. Back up your data before installing. **There is no in-place upgrade from an earlier preview: install Preview 5 fresh.** Preview 5 systems are built so that later updates arrive through apt, but no upgrade from any earlier preview is supported or tested.

## Download

Each image is larger than the 2 GiB file limit of a forge release page, so the files are not attached to this release. They are single compressed files (`.img.zst`) on the project's public storage:

| Architecture | Download | Size | sha256 of the download |
|---|---|---|---|
| amd64 (Intel/AMD PCs, Apple T2 Macs) | [`ncz-os-amd64-20261212-f44e5d7d4-converged.img.zst`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview5-20261212/ncz-os-amd64-20261212-f44e5d7d4-converged.img.zst) | 2,790,228,628 bytes | `f25d78e9c1388b74019dd1e936b9f88ddf5b80341bf5c87ef5f4e8a464706e8e` |
| arm64 (CIX Sky1) | [`ncz-os-arm64-20261212-5c4b67605-converged.img.zst`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview5-20261212/ncz-os-arm64-20261212-5c4b67605-converged.img.zst) | 2,755,912,121 bytes | `85a914dec2aa44991fe49efbf3a53702892660318bc44921a82480b4cf868d3b` |

After you unpack a download (see Installing), the image is:

| Image | Size | sha256 of the `.img` |
|---|---|---|
| `ncz-os-amd64-20261212-f44e5d7d4-converged.img` | 3,693,084,672 bytes | `fb99851ff454f8dc9c67c13c14824fa19a1f26d6684fdf5821ebec1a081e2a46` |
| `ncz-os-arm64-20261212-5c4b67605-converged.img` | 4,766,826,496 bytes | `b8fdff572a32428c7f5855269d3c7527695ee625b24ac2ff8f3a8eebc47c6279` |

Checksum files: [`SHA256SUMS`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview5-20261212/SHA256SUMS) (the downloads) and [`SHA256SUMS-images-uncompressed`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview5-20261212/SHA256SUMS-images-uncompressed) (the unpacked images).

## An online installer: you need an internet connection

The Preview 5 image is a small installer that fetches the system from the network while it installs. It carries the installer and the information needed to verify the download, not the system itself. During installation it downloads the base system and the files for the profile you choose from the project's public storage (`https://pub-d7b784e01679403d9c70fcd23fff5b96.r2.dev`) over HTTPS. It checks every file against a SHA-256 hash and a size that are recorded on the image, and it stops if a file does not match.

- **Connect wired Ethernet before powering on.** Wi-Fi is not available in the installer. The installer says when no wired link is found and shows the cable status of each network adapter.
- **Expect to download about 3.4 to 3.7 GB**, depending on architecture and profile:

| Profile | amd64 download | arm64 download |
|---|---|---|
| Desktop | 3,695,739,467 bytes (3.70 GB) | 3,448,508,940 bytes (3.45 GB) |
| Server | 3,671,567,302 bytes (3.67 GB) | 3,477,464,644 bytes (3.48 GB) |

- The download resumes after an interruption and uses several connections when it can.
- An image installed from this medium is not an offline install. Keep the network connected for the whole installation. Both profiles download their system.

## Linux kernels: two lines on every image

Each image carries two kernels. The first row is the kernel the machine boots by default.

| Edition | Default kernel | Extra boot entry | Rescue and installer kernel |
|---|---|---|---|
| Desktop | Linux 7.4.0-rc6 (release candidate) | "Stable": Linux 7.3.8 | Linux 7.3.8 |
| Server | Linux 7.3.8 | "Edge": Linux 7.4.0-rc6 | Linux 7.3.8 |

- **amd64:** `7.3.8-t2-ncz` (package `7.3.8-1`) and `7.4.0-rc6-t2-ncz` (package `7.4.0-rc6-1`). One kernel line serves Apple T2 MacBooks and generic Intel/AMD PCs.
- **arm64 (CIX Sky1):** `7.3.8-sky1-ncz` (`+r315`) and `7.4.0-rc6-sky1-ncz` (`+r316`).

"Edge" is only the name of a boot menu entry. The kernels are separate packages, so both stay installed side by side. The rescue entry and the rescue partition boot the 7.3.8 kernel with the accelerator drivers turned off, whichever kernel is the default.

## What's new in Preview 5

Preview 5 went through substantial CVE remediation: packages were updated to the latest available versions, using a mix of tooling and SBOM scanning.

**Installer**

- One installer image per architecture. The first dialog asks for Desktop or Server; the choice can be preset with `ncz_profile=desktop|server` on the kernel command line. Both profiles share one base system. The options dialog offers the management container and the rescue partition.
- A "Remote access" dialog lets you choose which of SSH, telnet and the failsafe console are enabled (all on by default). See [Remote access](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/REMOTE-ACCESS.md).
- The default login is `nczos`. The installer refuses user names that the image itself uses and creates the account if the standard step did not.
- Clearer disk pages: one consistent label (model, size, device, serial) on every page and a mandatory erase review.
- Faster installs: each install step is timed, the download of the optional coding assistant is bounded, and file-system syncing is relaxed during the install.
- The installer checks the disk layout before it writes anything, including mount points with spaces and the rescue partition.

**Boot and recovery**

- A graphical boot menu on the installed system, with the Cygnus theme, the NCZ icon on every entry and a larger resolution. It is maintained by the `ncz-boot-refresh` package, which keeps the default kernel, the previous kernel and the rescue entries current when kernels change. It never removes the rescue entry or the kernel that is running.
- First boot repairs missing NCZ-OS boot entries in the firmware and prints a single login banner instead of two.
- The boot splash hands over to the login screen instead of waiting for it, and the login screen no longer waits for the USB and device-settle step.
- The rescue entry and the rescue partition boot a separate recovery kernel (7.3.8).
- On Apple T2 Macs with Broadcom Wi-Fi the Intel IOMMU stays off.

**Kernels and drivers**

- Both lines are rebuilt on newer upstream releases (7.3.8 and 7.4.0-rc6) on both architectures.
- Sky1: the Mali GPU driver is rebuilt for each kernel and installed for every installed kernel through DKMS; the NPU and VPU drivers are registered for every kernel too. The CPU governor defaults to performance on Sky1.
- amd64: the T2 drivers (`t2smc`, `t2gmux`) are built for every shipped kernel.

**Desktop**

- Singularity desktop packages `20261201075509+bk0+git10fe7c5f` (amd64) and `20261201073707+bk0+git10fe7c5f` (arm64), built from a 2026-12-01 snapshot of upstream Singularity with the NCZ-OS patch set. This is the GTK4-based Singularity; it is the same toolkit family as the earlier previews. The newer Singularity toolkit work (SIT) is not part of Preview 5.
- Animated Iride icons, a shared display scale for the whole desktop session (including on login) and fixes to the backlight and to the login screen.
- NCZ Screensavers 0.8.27 with the 0.3.30 settings plugin, including Black Hole 0.1.9.
- `qt6-wayland` is installed with the desktop, so Qt applications start; the login session reads the system locale.
- Chromium for Sky1 is updated to 159.0.8154.58.

**Packaging**

- Boot, console and release fixes are delivered as packages (`ncz-boot-fixes`, `ncz-boot-refresh`, `ncz-fixes`) so that they can be updated through apt. The image carries a read-only release stamp package.

## How this preview was checked

- **Virtual machines:** both images passed the automated virtual-machine gate for the Desktop and Server profiles, including the installer walk-through and a desktop check. The SBOM, secret-scan, provenance and layer checks also passed. Details are in the build receipt for each image.
- **Hardware, amd64:** the Desktop profile installed and reached the desktop on two laptops.
- **Hardware, arm64 (CIX Sky1):** the Desktop profile was installed on a Radxa Orion O6N and reached the desktop. Video playback with audio worked, and after boot the GPU ran at 1000 MHz (the boot-time performance setting took effect).

Machines that ran earlier 26.10 images are listed in the [2026-10-13 notes](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-20261013.md#supported-gpus-and-hardware); they have not all been re-tested on Preview 5.

## Known issues

- **Apple T2 MacBooks: the screensaver behind the lock screen runs at 15 frames per second.** This limit is deliberate: it protects the machine's power delivery.
- **Apple T2 MacBooks: the Black Hole screensaver can appear zoomed in** on the 3072x1920 panel. This was reported on Preview 4 and has not been re-checked on Preview 5.
- **Release-candidate kernel.** The Desktop default is a 7.4 release candidate. If it gives you trouble, pick the "Stable" entry (7.3.8) in the boot menu.

## Not in this release

- **In-place upgrade from an earlier preview.** Not offered. Reinstall.
- **Rollback and power-loss safety of updates.** No claim is made.
- **Panthor.** Not shipped; no date is set.
- **A desktop control for GPU throttling on Sky1.** Not included; it is planned for a later preview.

## Installing

Boot the installer from USB. Connect wired Ethernet before booting. Wi-Fi is unavailable during installation, and the installer downloads its system files, so the connection must stay up.

1. Download the `.img.zst` file for your architecture from the table above and check it against its sha256, then unpack it. The unpacked `.img` must match the second sha256 in the table.
   - Linux and macOS: `sha256sum ncz-os-<arch>-<date>-<build>-converged.img.zst` (macOS: `shasum -a 256`), then `zstd -d ncz-os-<arch>-<date>-<build>-converged.img.zst`. This needs `zstd` (Debian/Ubuntu: `apt install zstd`; macOS: `brew install zstd`; Fedora: `dnf install zstd`).
   - Windows: `zstd` is not included. Install it once: open PowerShell, run `winget install --id Meta.Zstandard`, then close and reopen PowerShell and check it with `zstd --version`. Without winget, download `zstd-v1.5.7-win64.zip` from <https://github.com/facebook/zstd/releases>, unzip it and put `zstd.exe` in a folder on your PATH. Check the download with `Get-FileHash -Algorithm SHA256 <file>.img.zst` and unpack it with `zstd -d <file>.img.zst`.
2. Write the resulting `.img` to a USB drive of at least 16 GB (this erases the drive), then boot it. Review the target disk before confirming. The installer erases that disk. Balena Etcher works on any OS; on Linux you can use `dd` (see the [README quick start](https://gitlab.com/ncz-os/cix-installer/-/blob/main/README.md#quick-start-install-on-hardware)).
3. In the installer choose Desktop or Server, then answer the region, user, option and disk dialogs.

Each image is about 3.7 GB (amd64) or 4.8 GB (arm64) as written to the drive.

## Source

The amd64 image is built from `cix-installer` commit `f44e5d7d4` (build `2026.12.12-f44e5d7d4`) and the arm64 image from commit `5c4b67605` (build `2026.12.12-5c4b67605`). Canonical source and issues: <https://gitlab.com/ncz-os/cix-installer>. Corresponding source for what we compile is indexed in [`docs/SOURCE-RELEASES.md`](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/SOURCE-RELEASES.md).

Earlier 26.10 notes: [2026-10-13 images](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-20261013.md) · [Preview 1](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview1.md).

Why the name: see [`26.10-cygnus.md`](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus.md).
