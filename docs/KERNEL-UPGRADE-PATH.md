# Kernel upgrades on installed systems

Kernel packages carry the release in their name (`linux-image-7.3.10-t2-ncz`), so apt
treats a new release as a new package and never installs it by itself. Two metapackages
per architecture connect an installed system to the two kernel lines:

| Package | Follows |
|---|---|
| `ncz-kernel-stable` | the stable line in `assets/kernel/KERNEL-LINES` |
| `ncz-kernel-next` | the next line |

Each depends on the image and the matching headers of its line and on the boot writer;
the arm64 packages also depend on the matching `cixmini-boot`. The headers are required:
without them DKMS modules are not built, and the boot writer refuses a kernel that lacks
a required module. `build/build-ncz-kernel-meta-debs.sh ARCH` builds them. The version is
derived from `KERNEL-LINES`, so a new kernel gives a new metapackage version.

## How an installed system gets them

`ncz-boot-install` is on every installed system and recommends both metapackages from
1.1.25 on. apt follows a Recommends that an upgrade adds, so one `apt full-upgrade`
installs both lines. Later kernels arrive through the metapackages. The Update Manager
backend also installs a missing metapackage before it upgrades, unless
`/etc/ncz/no-kernel-metapackages` exists.

It is a Recommends so that removing a kernel line never removes the boot setup package.
Earlier kernels stay installed; nothing is removed.

## Boot menu during the upgrade

- The default stays on its line. If the writer runs before the new default kernel is
  configured, it uses the newest installed kernel of the current default's series.
- The outgoing default becomes `Previous kernel`.
- `NCZ-OS Rescue` uses the installed root, so it moves to the new recovery kernel.
- `NCZ-OS Rescue Partition` boots a separate root that holds the modules of one kernel,
  recorded as `KVER=` in the `RESCUE_READY` marker. Its entry stays on that kernel.
- No rescue entry is removed.

The amd64 metapackages also recommend `ncz-t2-sleep` (`docs/T2-POWER-CAP.md`).

## Held Debian packages

`libcamera0.7` 0.7.2-1 recommends exactly `libcamera-ipa` 0.7.2-1, so apt holds
`libcamera-ipa` back on installed desktops while `libcamera0.8` is installed.
`libcamera0.7` 0.7.2-1+ncz1 has the same files and no Recommends; with it,
`libcamera-ipa` moves in the same upgrade and nothing is removed.
`build/build-libcamera-transition-deb.sh` builds it from the pinned Debian package. The
publisher accepts only this exact version (`ncz_deb_transition_ok`).

## Publish order

apt follows a new Recommends only in the upgrade that adds it. If `ncz-boot-install` is
published before the packages it recommends, systems that upgrade in between do not get
them. Publish in this order, and check the index after each step:

1. kernel images and headers, `cixmini-boot`, `ncz-t2-sleep`, and the `libcamera0.7`
   transition package
2. `ncz-boot-refresh`, `ncz-kernel-stable`, `ncz-kernel-next`
3. `ncz-boot-install`

`ncz-boot-install` depends on the same version of `ncz-boot-refresh`, so between steps 2
and 3 apt keeps both at the installed version.

Before step 1 the publishing host needs the current `ncz-reprepro-publish.sh` and
`deb-version-gate.sh`; the earlier copies refuse the transition package.

## Images

An image that ships `ncz-boot-install` 1.1.25 or later must also install both
metapackages, because the Recommends is then not new on that system. The package
pool carries them (`manifests/install-extra.pkgs`), with `ncz-t2-sleep` on amd64
(`manifests/install-extra-amd64.pkgs`). `post-install/70-bootloader.sh` installs
them from the medium before `ncz-boot-install`, so the installer never takes a
newer kernel from the network. `build/verify-installed-target.sh` fails an
installed system that lacks one of them. The base layer supplies the kernels.
Images that ship an earlier version need nothing.
