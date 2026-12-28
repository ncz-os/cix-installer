![NCZ-OS 26.10 Cygnus desktop](https://gitlab.com/ncz-os/cix-installer/-/raw/main/docs/screenshots/26.10/00-hero.jpg)

# NCZ-OS 26.10 "Cygnus" — Preview 6

> **Preview 6 is the current release. Its images were updated on December 28, 2026** and checked on hardware: the December 28 images were written and installed on two Apple T2 Macs (amd64) and a Radxa Orion O6N (arm64): boot, desktop and drivers were OK. We did not check the screen, sound or suspend. It supersedes [Preview 5](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview5.md).

Preview 6 uses Debian Testing (Forky), package snapshot of December 26, 2026. Choose arm64 for CIX Sky1 or amd64 for Intel/AMD PCs and Apple T2 Macs. There is one installer image per architecture. You choose **Desktop** (the Singularity desktop) or **Server** (Magnetar, console only) in the first installer dialog.

**Builds:** amd64 `2026.12.27-993d6e35f`, arm64 `2026.12.28-993d6e35f`. First released December 27, 2026; images updated December 28, 2026. These images replace the December 27 images (`51052b87c`), whose downloads have been removed.

Preview 6 is a test release. Back up your data before installing. **No upgrade from an earlier preview to these images is supported or tested: install fresh.**

## Download

Each image is larger than the 2 GiB file limit of a forge release page, so the files are not attached to this release. They are single compressed files (`.img.zst`) on the project's public storage:

| Architecture | Download | Size | sha256 of the download |
|---|---|---|---|
| amd64 (Intel/AMD PCs, Apple T2 Macs) | [`ncz-os-amd64-20261227-993d6e35f-converged.img.zst`](https://cdn.ncz-os.com/ncz-os/preview6r2-20261228/ncz-os-amd64-20261227-993d6e35f-converged.img.zst) | 2,829,920,531 bytes | `aa5d2106cbc08d1a8fb4e0f754087c3419b0c561a383909e3005e642c5bd3c53` |
| arm64 (CIX Sky1) | [`ncz-os-arm64-20261228-993d6e35f-converged.img.zst`](https://cdn.ncz-os.com/ncz-os/preview6r2-20261228/ncz-os-arm64-20261228-993d6e35f-converged.img.zst) | 2,937,343,361 bytes | `75eea5f4702716923afc3c08a08229d0cc28eb9b1e2709e8bd6ae34673c15426` |

After you unpack a download (see Installing), the image is:

| Image | Size | sha256 of the `.img` |
|---|---|---|
| `ncz-os-amd64-20261227-993d6e35f-converged.img` | 3,760,193,536 bytes | `404c0a5b08166f4d86b5878a45b75be5886d58e5b72c4db487889d972fe1e474` |
| `ncz-os-arm64-20261228-993d6e35f-converged.img` | 5,370,806,272 bytes | `88b4d4163cc5b0fc2780cd4dbb8a7ca63145706d8247ffd219dafc82e86bfcc8` |

Checksum files: [`SHA256SUMS`](https://cdn.ncz-os.com/ncz-os/preview6r2-20261228/SHA256SUMS) (the downloads) and [`SHA256SUMS-images-uncompressed`](https://cdn.ncz-os.com/ncz-os/preview6r2-20261228/SHA256SUMS-images-uncompressed) (the unpacked images).

## An online installer: you need an internet connection

The Preview 6 image is a small installer that fetches the system from the network while it installs. During installation it downloads the base system and the files for the profile you choose from the project's public storage (`https://cdn.ncz-os.com`) over HTTPS. It checks every file against a SHA-256 hash and a size that are recorded on the image, and it stops if a file does not match.

- **Connect wired Ethernet before powering on.** Wi-Fi is not available in the installer.
- The files the installer draws on total about 4.8 GB (amd64) and 4.4 GB (arm64); a profile downloads no more than that.
- An image installed from this medium is not an offline install. Keep the network connected for the whole installation.

## Linux kernels: two lines on every image

Each image carries two kernels. The first row is the kernel the machine boots by default.

| Edition | Default kernel | Extra boot entry | Rescue and installer kernel |
|---|---|---|---|
| Desktop | Linux 7.4.0 | "Stable": Linux 7.3.11 | Linux 7.3.11 |
| Server | Linux 7.3.11 | "Edge": Linux 7.4.0 | Linux 7.3.11 |

- **amd64:** `7.3.11-t2-ncz` (package `7.3.11-3`) and `7.4.0-t2-ncz` (package `7.4.0-t2-ncz+r5`). One kernel line serves Apple T2 MacBooks and generic Intel/AMD PCs.
- **arm64 (CIX Sky1):** `7.3.11-sky1-ncz` (`+r327`) and `7.4.0-sky1-ncz` (`+r4`).
- **arm64 graphics:** the default boot entry uses the Mali GPU driver (`cix-gpu-kmd-dkms 1.0+ncz8`). Panthor is not offered on this image.

## What's new in Preview 6

Changed in the December 28 images:

- Kernels rebuilt: Linux 7.3.11 (was 7.3.10) and new builds of 7.4.0. The 7.4 kernels include Android binder and binderfs; the Sky1 kernels also include Bluetooth network (BNEP) support and the network options Android needs.
- A fix to console font sizing at boot.
- `cdn.ncz-os.com` is a second address for the NCZ apt repository.

New in Preview 6:

- Both kernel lines are final upstream releases: Linux 7.3.11 and 7.4.0.
- A newer package base, including glibc 2.44, XWayland 26.1.0 and current WebKitGTK.
- **Desktop:** fixes to the desktop menu, the Settings panel, desktop icons, the file chooser and accent-colored icons; all wallpaper pictures stay selectable.
- **NCZ Screensavers 0.8.46** with the 0.3.32 settings plugin. It fixes five shader screensavers that did not draw and a black screen on the first launch of the wormhole scene.
- **Installer:** the remote access choice is on the components screen; the clock is checked against a network time source; disk and erase pages are numbered in order.
- **Apple T2 Macs:** system sleep is off by default because resume is not reliable with these kernels (`sudo ncz-t2-sleep allow` turns it on). The built-in trackpad uses the multitouch driver. A fan control app is included.

## How this preview was checked

- **Virtual machines:** both images passed the automated virtual-machine gate, including the installer walk-through, installs on ext4 and btrfs, and a reinstall. The SBOM, secret-scan, provenance and layer checks also passed.
- **Hardware:** the December 28 images were written and installed on two Apple T2 Macs (amd64) and a Radxa Orion O6N (arm64): boot, desktop and drivers were OK. We did not check the screen, sound or suspend. These images have not been tried on a non-Apple PC (the December 27 build was also checked on an Intel laptop with NVIDIA graphics).

## Known issues and limits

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

The source of these images is the `main` snapshot of development commit `993d6e35f`. The git tag `v26.10-preview6` has not been moved: it marks the source of the first Preview 6 build of December 27. Canonical source and issues: <https://gitlab.com/ncz-os/cix-installer>. Corresponding source for what we compile is indexed in [`docs/SOURCE-RELEASES.md`](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/SOURCE-RELEASES.md). Kernel source for the shipped kernels: amd64 tags `v7.3.11-t2-ncz-3` and `v7.4.0-t2-ncz-r5` in [`ncz-os/amd64-kernel-t2`](https://gitlab.com/ncz-os/amd64-kernel-t2); arm64 tags `kernel-sky1-7.3.11-ncz-r327-src` and `kernel-sky1-7.4.0-ncz-r4-src` in [`ncz-os/linux-cix`](https://gitlab.com/ncz-os/linux-cix).

Earlier notes: [Preview 5](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview5.md) · [Preview 1](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus-preview1.md).

Why the name: see [`26.10-cygnus.md`](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/releases/26.10-cygnus.md).
