![NCZ-OS 26.10 Cygnus desktop](https://gitlab.com/ncz-os/cix-installer/-/raw/main/docs/screenshots/26.10/00-hero.jpg)

# NCZ-OS 26.10 "Cygnus" — Preview 6

> **Preview 6 is not yet confirmed on real hardware.** No Preview 6 image has been installed or booted on a physical machine. It passed the virtual-machine checks listed below. [Preview 5](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview5.md) stays available, and is the build to use if you need one that has run on hardware.

Preview 6 uses Debian Testing (Forky), package snapshot of December 26, 2026. Choose arm64 for CIX Sky1 or amd64 for Intel/AMD PCs and Apple T2 Macs. There is one installer image per architecture. You choose **Desktop** (the Singularity desktop) or **Server** (Magnetar, console only) in the first installer dialog.

**Builds:** amd64 and arm64 `2026.12.27-51052b87c`. Release date: December 27, 2026.

Preview 6 is a test release. Back up your data before installing. **No upgrade from an earlier preview to these images is supported or tested: install fresh.**

## Download

Each image is larger than the 2 GiB file limit of a forge release page, so the files are not attached to this release. They are single compressed files (`.img.zst`) on the project's public storage:

| Architecture | Download | Size | sha256 of the download |
|---|---|---|---|
| amd64 (Intel/AMD PCs, Apple T2 Macs) | [`ncz-os-amd64-20261227-51052b87c-converged.img.zst`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview6-20261227/ncz-os-amd64-20261227-51052b87c-converged.img.zst) | 2,814,860,641 bytes | `ddab4cf635edfe5bb85d67c738bd8ed321f2b1383a2f5f01a199f47fe533d3d3` |
| arm64 (CIX Sky1) | [`ncz-os-arm64-20261227-51052b87c-converged.img.zst`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview6-20261227/ncz-os-arm64-20261227-51052b87c-converged.img.zst) | 2,660,634,507 bytes | `a4c7f65ce0c2a1676ee257e25d4679804494ffdbb71f7453dd2cc6b4f1b69bf4` |

After you unpack a download (see Installing), the image is:

| Image | Size | sha256 of the `.img` |
|---|---|---|
| `ncz-os-amd64-20261227-51052b87c-converged.img` | 3,760,193,536 bytes | `b2c3691f7c22f922f0bcf959fc6dd208f35df1ff6288634177a58188e6a6ff3f` |
| `ncz-os-arm64-20261227-51052b87c-converged.img` | 4,498,391,040 bytes | `64ecbd1fb43a5fe6fbf641d2e6e7028039a64ca0f5e2074e84ef0336217e6a85` |

Checksum files: [`SHA256SUMS`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview6-20261227/SHA256SUMS) (the downloads) and [`SHA256SUMS-images-uncompressed`](https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview6-20261227/SHA256SUMS-images-uncompressed) (the unpacked images).

## An online installer: you need an internet connection

The Preview 6 image is a small installer that fetches the system from the network while it installs. During installation it downloads the base system and the files for the profile you choose from the project's public storage (`https://pub-d7b784e01679403d9c70fcd23fff5b96.r2.dev`) over HTTPS. It checks every file against a SHA-256 hash and a size that are recorded on the image, and it stops if a file does not match.

- **Connect wired Ethernet before powering on.** Wi-Fi is not available in the installer.
- The files the installer draws on total about 4.8 GB (amd64) and 4.0 GB (arm64); a profile downloads no more than that.
- An image installed from this medium is not an offline install. Keep the network connected for the whole installation.

## Linux kernels: two lines on every image

Each image carries two kernels. The first row is the kernel the machine boots by default.

| Edition | Default kernel | Extra boot entry | Rescue and installer kernel |
|---|---|---|---|
| Desktop | Linux 7.4.0 | "Stable": Linux 7.3.10 | Linux 7.3.10 |
| Server | Linux 7.3.10 | "Edge": Linux 7.4.0 | Linux 7.3.10 |

- **amd64:** `7.3.10-t2-ncz` (package `7.3.10-3`) and `7.4.0-t2-ncz` (package `7.4.0-t2-ncz+r3`). One kernel line serves Apple T2 MacBooks and generic Intel/AMD PCs.
- **arm64 (CIX Sky1):** `7.3.10-sky1-ncz` (`+r322`) and `7.4.0-sky1-ncz` (`+r1`).
- **arm64 graphics:** the default boot entry uses the Mali GPU driver (`cix-gpu-kmd-dkms 1.0+ncz8`). Panthor is not offered on this image.

## What's new in Preview 6

- Both kernel lines move to final upstream releases: Linux 7.3.10 and 7.4.0.
- A newer package base, including glibc 2.44, XWayland 26.1.0 and current WebKitGTK.
- **Desktop:** fixes to the desktop menu, the Settings panel, desktop icons, the file chooser and accent-colored icons; all wallpaper pictures stay selectable.
- **NCZ Screensavers 0.8.46** with the 0.3.32 settings plugin. It fixes five shader screensavers that did not draw and a black screen on the first launch of the wormhole scene.
- **Installer:** the remote access choice is on the components screen; the clock is checked against a network time source; disk and erase pages are numbered in order.
- **Apple T2 Macs:** system sleep is off by default because resume is not reliable with these kernels (`sudo ncz-t2-sleep allow` turns it on). The built-in trackpad uses the multitouch driver. A fan control app is included.

## How this preview was checked

- **Virtual machines:** both images passed the automated virtual-machine gate, including the installer walk-through, installs on ext4 and btrfs, and a reinstall. The SBOM, secret-scan, provenance and layer checks also passed.
- **Hardware:** **no Preview 6 image has been tried on a physical machine.** The NCZ Screensavers 0.8.46 package on its own was run on a Radxa Orion O6N with the Mali driver, where six screensavers drew and animated; that was not a Preview 6 installation.

## Known issues and limits

- Not confirmed on hardware (see above).
- Apple T2 MacBooks: system sleep is off by default.

## Not in this release

- **In-place upgrade from an earlier preview.** Not offered. Reinstall.
- **Rollback and power-loss safety of updates.** No claim is made.
- **Panthor.** Not shipped.

## Installing

Boot the installer from USB. Connect wired Ethernet before booting. Wi-Fi is unavailable during installation, and the installer downloads its system files, so the connection must stay up.

1. Download the `.img.zst` file for your architecture from the table above and check it against its sha256, then unpack it. The unpacked `.img` must match the second sha256 in the table.
   - Linux and macOS: `sha256sum ncz-os-<arch>-<date>-<build>-converged.img.zst` (macOS: `shasum -a 256`), then `zstd -d ncz-os-<arch>-<date>-<build>-converged.img.zst`. This needs `zstd` (Debian/Ubuntu: `apt install zstd`; macOS: `brew install zstd`; Fedora: `dnf install zstd`).
   - Windows: `zstd` is not included. Install it once: open PowerShell, run `winget install --id Meta.Zstandard`, then close and reopen PowerShell and check it with `zstd --version`. Without winget, download `zstd-v1.5.7-win64.zip` from <https://github.com/facebook/zstd/releases>, unzip it and put `zstd.exe` in a folder on your PATH. Check the download with `Get-FileHash -Algorithm SHA256 <file>.img.zst` and unpack it with `zstd -d <file>.img.zst`.
2. Write the resulting `.img` to a USB drive of at least 16 GB (this erases the drive), then boot it. Review the target disk before confirming. The installer erases that disk. Balena Etcher works on any OS; on Linux you can use `dd` (see the [README quick start](https://gitlab.com/ncz-os/cix-installer/-/blob/main/README.md#quick-start-install-on-hardware)).
3. In the installer choose Desktop or Server, then answer the region, user, option and disk dialogs.

Each image is about 3.8 GB (amd64) or 4.5 GB (arm64) as written to the drive.

## Source

The git tag `v26.10-preview6` holds the source of the installer and image build for these images. Canonical source and issues: <https://gitlab.com/ncz-os/cix-installer>. Corresponding source for what we compile is indexed in [`docs/SOURCE-RELEASES.md`](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/SOURCE-RELEASES.md). The amd64 kernel source trees for `7.3.10-3` and `7.4.0-t2-ncz+r3` are not yet published there; they are available on request under the written offer in that file.

Earlier notes: [Preview 5](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview5.md) · [Preview 1](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview1.md).

Why the name: see [`26.10-cygnus.md`](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus.md).
