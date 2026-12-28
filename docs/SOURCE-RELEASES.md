<p align="center">
  <img src="../assets/branding/logo/ncz.png" alt="NCZ-OS" width="96">
</p>

# Source releases — what we build, and where its source is

> **🌐 Language:** English · [简体中文](SOURCE-RELEASES.zh-CN.md)

NCZ-OS redistributes GPL/LGPL software and builds several components from
modified source. This page is the authoritative index of **everything in the
shipped image that we compiled ourselves**, with the source location for each.

If something we ship is built from source and is not listed here, that is a
bug in this document — please open an issue.

**GitLab is canonical for source** (`gitlab.com/ncz-os/cix-installer`).
Release images are on the one release page of each forge: the GitHub
mirror (<https://github.com/ncz-os/cix-installer/releases>) and GitLab
(<https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest>), with
the same files on both; see [IMAGE-HOSTING.md](IMAGE-HOSTING.md).
The source offer for the GPL code in an image lives in that release's notes,
in this document and in the git tags, which are kept for every release; it
does not depend on older release pages, which are removed when a new
release is published.

---

## Scope: what is ours vs what is the vendor's

| Category | Source obligation |
|---|---|
| Components **we** build from source (below) | **Ours.** Source published here. |
| CIX proprietary vendor `.deb`s (current reviewed ledger: 24 vendor originals in `manifests/vendor-debs.tsv` plus 2 NCZ repacks in `manifests/ncz-packages.tsv`, the NPU DKMS and `cix-mesa 24.0.4-ncz1` (the vendor package with its second Mesa loader path commented out); older releases shipped a larger set) | **Not ours.** Vendor-proprietary binaries redistributed under vendor terms. We do not hold or republish their source. The NCZ repacks carry our packaging recipe or a member-by-member verifier (`build/verify-cix-mesa-repack.py`). |
| Stock Debian forky packages | Debian's. Available from `deb.debian.org` per Debian's own terms. |

---

## Components built from source in 26.10 "Cygnus"

Images `ncz-os-arm64-20261013-d395bb2d` and `ncz-os-amd64-20261013-d395bb2d`.
Versions are taken from the reviewed NCZ build ledger,
[`manifests/ncz-packages.tsv`](../manifests/ncz-packages.tsv), at commit
`d395bb2d`.

| Component | Shipped version | License | Source |
|---|---|---|---|
| **Linux kernel, Sky1 (arm64)** | `7.3.0-rc7-sky1-ncz` (package `linux-image-cixmini` `7.3.0-rc7-sky1-ncz+r289`) | GPL-2.0 | Mainline v7.3-rc7 plus the Sky1 port patch and 20 numbered patches. Vendored in [`kernel-source/`](../kernel-source/SOURCE.md); recipe tag `kernel-sky1-7.3.0-rc7-r289` in [`ncz-os/meta-cix`](https://gitlab.com/ncz-os/meta-cix); the complete patched tree is tag `kernel-sky1-7.3.0-rc7-r289-src` in [`ncz-os/linux-cix`](https://gitlab.com/ncz-os/linux-cix). See **Kernel corresponding source** below. |
| **Linux kernel, amd64 (T2 Macs and PCs)** | `7.3.0-rc7-t2-ncz` (package `7.3.0-rc7-2`) | GPL-2.0 | Mainline v7.3-rc7 plus the t2linux patch series and our T2 fixes (24 patches), in [`ncz-os/linux-t2-ncz`](https://gitlab.com/ncz-os/linux-t2-ncz), tag `v7.3.0-rc7-t2-ncz-2`. See **Kernel corresponding source** below. |
| **cix-installer** (installer, preseed, post-install hooks, build scripts) | commit `d395bb2d` | see repo | **This repository**, commit `d395bb2d`. |
| **cixmini-boot** | `1.3+r289` | GPL-2.0 | Boot/firmware glue for Sky1 boards, built by `build/build-kernel-debs.sh`. |
| **ncz-ffmpeg** (arm64) | `9.1-ncz2` | LGPL-2.1+/GPL-2+ | Upstream FFmpeg 9.1 with two patches: 0001, the multiplanar plane-layout fix [`docs/upstream-patches/ffmpeg-v4l2-multiplane.patch`](upstream-patches/ffmpeg-v4l2-multiplane.patch), and 0002, the `av1_v4l2m2m` AV1 decoder wrapper [`docs/upstream-patches/ffmpeg/0002-v4l2_m2m-add-AV1-decoder-wrapper.patch`](upstream-patches/ffmpeg/0002-v4l2_m2m-add-AV1-decoder-wrapper.patch); built with `--enable-v4l2-m2m` against Debian forky snapshot `20261210T000000Z`. Patch source: `chromium-ncz-sky1` `ncz-packaging/packaging/ffmpeg/patches/` (main `0399c8b5b`); recipe `run-ffmpeg91.sh` + `build-ffmpeg91.sh` in the same directory. The older cumulative AV1 patch `docs/upstream-patches/ffmpeg/0001-v4l2-m2m-av1-decoder-and-multi-fourcc.patch` is not applied. |
| **chromium-ncz-sky1** (arm64) | `154.0.8037.0-ncz20261011` | BSD-3-Clause + others | Chromium with Sky1 V4L2 decode fixes; patches under [`docs/upstream-patches/chromium/`](upstream-patches/chromium/). |
| **ncz-singularity-desktop** | built per image from pinned upstream commits | see upstream | Singularity desktop (labwc/wlroots) from `singularityos-lab`, with our packaging and the patches under [`assets/singularity/patches/`](../assets/singularity/patches/). |
| **ncz-screensavers** (engine) | `0.8.16` | see upstream | NCZ screensaver engine. Source: branch `wip/studio/2026-10-14-t2-perf` @ `a7fe5cd4ed3b3c90c74fd5efd990e922c37de5ca` (jet cadence fix `9d8` + cadence-classification correction); native rebuild both arches from this commit (amd64 766088 B, arm64 695876 B). The GTK4 reference binary (`ref26bd4a34...`, 42340 B) is unchanged and stays excluded from the NCZ image default. |
| **ncz-screensavers-plugin** | `0.3.26` | see upstream | NCZ Singularity "Screensaver and Lockscreen" settings plugin. Source: the accepted saver source `8f8433c4f90e0a3b2d80225dafee098957eea8d5` (unchanged by this repin) — the plugin keeps that source even after the engine moves to A7. Rebuilt 2026-11-08 as a version bump (same source `8f8433c4`) against the shipped payloads `20261106212410`/`20261106222540` to clear the publisher version gate. |
| **libgtk4-layer-shell0** (patched, arm64) | `1.3.0-1+ncz20261013` | MIT | gtk4-layer-shell 1.3.0 (`e8704f4`) plus the patches under [`packaging/gtk4-layer-shell/patches/`](../packaging/gtk4-layer-shell/patches/); built by `packaging/gtk4-layer-shell/make-deb.sh`. |
| **libdrm** (patched) | `2.4.134-3+ncz2` | MIT | Debian libdrm plus `libdrm-xf86drm-acpi-platform-identity.patch` (in `docs/upstream-patches/`). |
| **DKMS accelerator packages** | `cix-gpu-kmd-dkms 1.0+ncz3`, `panthor-cix-dkms 7.2.0+ncz3`, `cix-vpu-driver-dkms 1.0.2-ncz1+ncz3`, `cix-npu-driver-dkms 6.2.0-cixdeb13-260714+ncz6` | GPL-2.0 | DKMS packages ship their module source in the package itself (`/usr/src`); the same source is in `assets/kernel/{mali,panthor,vpu}/` here; the NPU package is built from `sky1-zhouyi-v3-driver` (commit `caba848`). The prebuilt `.ko` overlays for the shipped kernel are bound to that source by `assets/kernel/*/7.3.0-rc7-sky1-ncz/SOURCE.sha256`. |
| **Patched d-i udebs** | `debootstrap-udeb 1.0.145`, `apt-setup`/`partman-*`/`mdcfg`/`nobootloader` `+ncz1` | GPL | Debian sources plus the patches recorded for each row in `manifests/ncz-packages.tsv`. |

### Apple T2 fan control

`ncz-t2-fancontrol` is built from the GPL-3.0-or-later application in
KaiT2en-Fedora. The amd64 package includes a patch restricting access to the
fan daemon's Unix socket. The exact source, patch, build instructions and
matching source archive name are documented in the package recipe.
Release artifacts that distribute the binary also carry the matching
`ncz-t2-fancontrol_<version>.source.tar.xz` as a download for recipients.
[NCZ T2 fan-control source offer](../packaging/ncz-t2-fancontrol/README.md)

### Kernel corresponding source

Every part below was fetched anonymously (no account, no token) on
2026-10-13 with `git ls-remote` or `curl`.

**arm64, `7.3.0-rc7-sky1-ncz` build r289**

| Component | Where | Revision | License |
|---|---|---|---|
| Upstream base | `https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git` | tag `v7.3-rc7`: commit `24a19b953e2a3d0ea5a8c4951a0ab8f32720c907` (tag object `ec8bf828…`, the value of the recipe's `SRCREV_kernel`) | GPL-2.0 |
| Recipe, Sky1 port patch, patches 0001-0011 and 0013-0021, defconfig | [`ncz-os/meta-cix`](https://gitlab.com/ncz-os/meta-cix) `recipes-kernel/linux-cix-sky1-ncz/linux-cix-sky1-ncz_7.3-rc7.bb` | tag `kernel-sky1-7.3.0-rc7-r289` (branch `fix/sky1-r289-20261012`), commit `7e8c821f8c7b79309af815ae0ee243bc36befa5b` | GPL-2.0 (patches), Apache-2.0 (recipe) |
| The same, vendored, plus the as-built `.config` (sha256 `67bb7109…`) | [`kernel-source/`](../kernel-source/SOURCE.md) in this repository | this commit | GPL-2.0 |
| Complete patched source tree as one commit | [`ncz-os/linux-cix`](https://gitlab.com/ncz-os/linux-cix) | tag `kernel-sky1-7.3.0-rc7-r289-src`, commit `b275222cfc5703fb5595398a216b495ca7d6ee7a` (branch `release/sky1-7.3.0-rc7-r289`) | GPL-2.0 |
| Debian packaging (`linux-image-cixmini`, `linux-headers-cixmini`, `cixmini-boot`) | `build/build-kernel-debs.sh` in this repository | commit `d395bb2d` | see repo |
| Out-of-tree modules `mali_kbase`, `memory_group_manager`, `protected_memory_allocator` | `assets/kernel/mali/src` (CIX `cix_opensource__gpu_kernel`) | commit `d395bb2d` | GPL-2.0 |
| Out-of-tree module `panthor` (Sky1 fork) | `assets/kernel/panthor/` | commit `d395bb2d` | GPL-2.0 OR MIT |
| Out-of-tree module `amvx` (VPU) | `assets/kernel/vpu/src` (CIX `cix_opensource__vpu_driver`) | commit `d395bb2d` | GPL-2.0 |
| Out-of-tree module `aipu` (NPU) | `assets/kernel/npu/src` (CIX `cix_opensource__npu_driver`) | commit `d395bb2d` | GPL-2.0 |

The recipe's `SRC_URI` fetches the port tree from a local mirror; the public
copy is `ncz-os/linux-cix` branch `kernel-73rc7-port-20261011`
(`e53244ff…`). Applying the port patch to the base gives exactly that branch's
tree; applying all 21 patches in `SRC_URI` order gives exactly the tree of the
`kernel-sky1-7.3.0-rc7-r289-src` commit.

**amd64, `7.3.0-rc7-t2-ncz` package `7.3.0-rc7-2`**

| Component | Where | Revision | License |
|---|---|---|---|
| Upstream base | `https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git` | tag `v7.3-rc7`: commit `24a19b953e2a3d0ea5a8c4951a0ab8f32720c907` | GPL-2.0 |
| Patch series (24: t2linux apple-bce, applesmc, HID, APFS and Touch Bar patches plus our T2 fixes), resolved config, build and packaging script, `verify.sh` | [`ncz-os/linux-t2-ncz`](https://gitlab.com/ncz-os/linux-t2-ncz) | tag `v7.3.0-rc7-t2-ncz-2`, commit `35249a98c7ad2f07cf2d0055a3be3c0c40f5b506` | GPL-2.0 |
| T2 DKMS modules `t2smc`, `t2gmux` (built by default), `t2thunderbolt` (opt-in), `t2smp` (shipped, never built) | `assets/kernel/t2smc/`, `t2gmux/`, `t2thunderbolt/`, `t2smp/` in this repository | commit `d395bb2d` | GPL-2.0 |

`linux-t2-ncz` is a clean export of the development repository. Applying its
`patches/series` to the base gives git tree `451b5dfe…`, and its config is
byte-identical (sha256 `e88c4505…`) to `/boot/config-7.3.0-rc7-t2-ncz` in the
shipped package. The shipped `linux-image` and `linux-headers` packages are
also in the public NCZ apt repository with the same sha256 as the build
record (`36ed84e7…`, `81f18202…`).

### Installer initrd and other GPL binaries

* The installer is Debian's d-i from the pinned Debian snapshot. The amd64
  installer initrd gets our kernel and modules (`build/iso/patch-initrd-t2-kernel.py`,
  source as above) and firmware files (`build/iso/patch-initrd-firmware.py`).
* `debootstrap-udeb 1.0.145` is patched by `build/iso/patch-debootstrap-stub.py`
  (the patch is that script). The `+ncz1` udebs (`apt-setup`, `mdcfg`,
  `nobootloader`, `partman-*`) are unmodified Debian sid sources rebuilt with a
  version suffix by `build/rebuild-sid-udeb.sh`; their sources are on
  `snapshot.debian.org` at `20261005T120000Z`.
* `assets/diag/busybox-amd64` and `busybox-arm64` (the installer's diagnostic
  console, staged by `build/iso/stage-ncz-payload.py` and, on amd64, baked into
  the installer initrd) are the unmodified `usr/bin/busybox` of Debian forky
  `busybox-static` `1:1.38.0-3+b1` (amd64 and arm64) from the pinned snapshot
  `20261018T082309Z`; deb and binary sha256 are pinned in
  `manifests/diag-busybox.tsv` and checked by `build/stage-diag-busybox.sh`.
  Source: <https://snapshot.debian.org/package/busybox/1%3A1.38.0-3/>.
* `assets/fetch/aria2c-amd64` and `aria2c-arm64` (the payload downloader of
  converged installer media, staged beside `ncz-fetch-payload.sh` by
  `build/iso/write-usb-image.py`) are aria2 `1.37.0`, GPL-2.0-or-later with
  the OpenSSL linking exception, built by us as static binaries (musl libc,
  OpenSSL, zlib; HTTP and HTTPS only). Source: the unmodified upstream
  tarball
  <https://github.com/aria2/aria2/releases/download/release-1.37.0/aria2-1.37.0.tar.xz>
  (sha256 `60a420ad7085eb616cb6e2bdf0a7206d68ff3d37fb5a956dc44242eb2f79b66b`),
  the one patch in `build/aria2c/`, and the build script
  `build/build-aria2c-static.sh` (container image pinned by digest, exact
  package versions; two builds gave identical bytes). Binary sha256 and size
  are pinned in `manifests/fetch-aria2c.tsv` and checked by
  `build/stage-fetch-aria2c.sh`; `assets/fetch/aria2c-<arch>.buildinfo` lists
  the version of every linked library package. The licence texts (GPL-2.0,
  the OpenSSL exception, Apache-2.0 for OpenSSL, the musl copyright notice)
  and these source pointers travel on the medium in
  `ncz-payload/licenses/aria2c/`.

### Rebuilding an image: what you can fetch

The GPL source above is complete. Rebuilding a byte-identical image is a
different matter: `build/build-image.sh` also consumes 48 pre-staged inputs
pinned by sha256 in [`manifests/build-inputs.tsv`](../manifests/build-inputs.tsv),
and most of them are not downloadable.

| Inputs (rows in `build-inputs.tsv`) | Count | Can a stranger fetch the exact bytes? |
|---|---|---|
| CPython 3.11 and `uv`, both arches | 4 | **Yes.** GitHub release URLs in [`manifests/build-inputs-public.tsv`](../manifests/build-inputs-public.tsv); sha256 checked. |
| `ncz-screensavers` 0.8.16, both arches | 2 | **Staged locally.** Native rebuilds off accepted source `a7fe5cd4ed3b3c90c74fd5efd990e922c37de5ca`; exact digests verified (amd64 `bedad82cac22bd0017fe551655c558bdddfec59b4bd1ad680cb407d6a94d5671`, arm64 `35ad90bac8af12a63c2ed03295fabc21e02574eafc8b4509d2bb0563a03e9896`); public publication is pending. |
| Recovery and rescue root filesystems | 4 | No. Rebuild with `build/build-mgmt-rootfs.sh` / `build/build-rescue-rootfs.sh` at the pinned snapshot; the output is not byte-reproducible. |
| Artist Pack wallpaper packages | 8 | **Yes.** Version `1.2` is byte-reproducible (`build/build-wallpaper-contrib-deb.sh`, in-repo ArtistPack manifests) and is in the public NCZ apt repository; sha256 checked. |
| Patched libdrm `2.4.134-3+ncz2` | 22 | **Partly.** The 14 runtime library packages the apt policy allows per architecture are in the public NCZ apt repository (sha256 checked). `libdrm-dev`, `libdrm-tests`, the amd64 `libdrm-freedreno1` and the two installer-only `libdrm2-udeb` files are not published: rebuild them with `build/build-libdrm-debs.sh` (Debian source plus the patch in this repository). |
| `chromium-ncz-sky1` 154.0.8037.0-ncz20261011 | 1 | **Yes.** Public NCZ apt repository; sha256 checked. Source is public in [`ncz-os/chromium-ncz-sky1`](https://gitlab.com/ncz-os/chromium-ncz-sky1). |
| Vivaldi (`vivaldi-stable`) and Google Chrome (`google-chrome-stable`), both arches | 4 | **While the vendor still serves that version.** The exact pool URL and sha256 are in [`manifests/vendor-debs.tsv`](../manifests/vendor-debs.tsv); vendors drop old versions from their pools, so these bytes are not available indefinitely. |
| CIX vendor package bundle, Sky1 firmware tree, NPU DKMS package | 3 | No. Vendor-proprietary binaries and firmware we are not able to republish as a bundle; the NPU DKMS package's GPL source is inside the package. |

Other inputs:

* **Debian Installer substrate** (`manifests/base.pin`): the pinned Debian
  testing netinst images came from `cdimage.debian.org/cdimage/weekly-builds/`,
  which replaces them every week. The pinned sha256 no longer matches what that
  URL serves, so the exact substrate cannot be fetched today.
* **Debian packages**: the pinned snapshot `20261018T082309Z` on
  `snapshot.debian.org` is public.
* **Kernels**: the amd64 kernel packages are in the public apt repository
  (same bytes). The Sky1 r289 packages are not published there; rebuild them
  from the source above.
* **Desktop payload** (`manifests/singularity-payload.tsv`): both native
  `20261014213143+bk0` packages are staged locally with the pinned sha256.
  Their actual builder source is `291821e21f168e5f980d9b2f4954fea62594a20a`;
  subsequent builder cache policy changes do not change that provenance.
* **Engine**: `0.8.16` was rebuilt from the accepted saver source
  `a7fe5cd4ed3b3c90c74fd5efd990e922c37de5ca`
  (branch `wip/studio/2026-10-14-t2-perf`, includes the jet cadence fix
  `9d8` and the cadence-classification correction). Each arch was built with
  the canonical `dpkg-buildpackage -us -uc -b` flow: 4773 targets, 56 PASS,
  0 FAIL, 3 SKIP hardware-only cases (the same three compiled-hardware SKIPs
  appear separately on a fresh Forky image; on an actual GPU all three
  pass, so the runs cover 59 of the 59 hardware cases without claiming 59
  PASS). Signed normal APT, exact candidate stack `0 Remv`, `apt check`,
  `audit`, and `dpkgV0` pass; the GTK4 reference binary (`ref26bd4a3...`,
  42340 B) is unchanged and remains excluded from the NCZ image default.
  Native AMD64 byte SHA `bedad82cac22bd0017fe551655c558bdddfec59b4bd1ad680cb407d6a94d5671`
  (766088 B); native ARM64 byte SHA `35ad90bac8af12a63c2ed03295fabc21e02574eafc8b4509d2bb0563a03e9896`
  (695876 B). Gemma (artifact review) APPROVED the native ARM artifact.
* **Settings plugin** (separate row, NOT being rebuilt as part of the A7
  repin): `0.3.23` keeps its accepted source `8f8433c4f90e0a3b2d80225dafee098957eea8d5`
  (`wip/studio/2026-10-14-resume-saver`), built against the actual payload
  builder `291821e21f168e5f980d9b2f4954fea62594a20a` and the same
  `20261014213143+bk0` libsingularity payload that the existing `0.3.23`
  binary was linked against; the lock file pins its ABI to that byte.
  The `ncz-screensavers-plugin` rows of `manifests/ncz-packages.tsv` and
  `post-install/lib/ncz-screensavers-plugin.lock` are deliberately
  unchanged. Native plugin, normal APT, ABI, settings-pane and lock tests
  pass on both architectures.
* **Publication gate**: 0.8.16 (engine) and 0.3.23 (plugin) are HELD
  UNPUSHED to the public NCZ apt repository; only the canonical internal
  the build store build-inputs store carries the new A7 engine bytes today. The
  current reviewed wayshade export candidate `2920b9f5` is also HELD
  UNPUSHED: root-user acceptance and public availability of both
  artifacts remain pending gates, and the package build source for that
  export is the A7 canonical source (NOT `8f8433c4f`). The public-input
  URL rows in `manifests/build-inputs-public.tsv` name the expected
  publication locations; they do not assert that the new bytes are
  public yet.

**Vendor browsers: alias for discovery, store for reproducibility.** Vivaldi and
Google Chrome are found through their vendors' stable aliases, the package names
`vivaldi-stable` and `google-chrome-stable` in each vendor's signed apt repository
([`manifests/vendor-aliases.tsv`](../manifests/vendor-aliases.tsv)). A build never
resolves an alias. `build/refresh-vendor-debs.sh` (or `build/refresh-vivaldi.sh` /
`build/refresh-google-chrome.sh` for one browser) resolves the newest version per
architecture, checks the index signature against the committed key
(`build/vivaldi-apt-keyring.asc`, `build/google-chrome-apt-keyring.asc`; primary
fingerprints pinned), then the `Packages` sha256 and size from the signed index, then
the deb sha256 and size from `Packages`, and finally the deb's own package, version and
architecture fields. It stages the deb in the build-inputs store and writes the resolved
version, URL and sha256 into `manifests/vendor-debs.tsv`, `manifests/build-inputs.tsv`
and `sbom/expected-assets.txt`. Builders then take only that staged file
(`build/lib/vendor-deb-pin.sh`), so the same commit always installs the same browser
bytes, even after the vendor has moved on or removed that version from its pool. Running
the refresh again when nothing has changed upstream downloads nothing and leaves every
file unchanged.

`build/stage-build-inputs.sh --arch <arch> --public` downloads the six public
inputs, checks them against the pins, and lists every input it cannot fetch as
`INTERNAL-ONLY`. A full image build from public sources alone is **not**
possible today; we have not tested one.

## Components built from source in 2026.08.18-v12 (26.7, historical)


| Component | Shipped version | License | Source |
|---|---|---|---|
| **Linux kernel** | `7.2.0-sky1-ncz` | GPL-2.0 | **[`kernel-source/`](../kernel-source/SOURCE.md) in this repository** — a complete corresponding-source drop: 286 patch files (176 wired into `SRC_URI`), the defconfig, and the pinned upstream SRCREVs. **See "Kernel source" below.** |
| **cix-installer** (the d-i installer, preseed, post-install hooks, build scripts) | `2026.08.18-v12` | see repo | **This repository.** Tag `v2026.08.18-v12`. The installer *is* its own source release. |
| **ncz-ffmpeg** | `6.6+20260608-2` | LGPL-2.1+/GPL-2+ | Modified FFmpeg with Sky1 V4L2 multiplane support. Patch shipped in-tree at `docs/upstream-patches/ffmpeg-v4l2-multiplane.patch`. |
| **chromium-ncz-sky1** | `151.0.7922.75-ncz20260808` | BSD-3-Clause + others | Chromium with Sky1 build/runtime fixes. |
| **ncz-singularity-desktop** | `9.0.1-ncz3` | see upstream | Singularity desktop (labwc/wlroots), upstream `singularityos-lab`, with our packaging + fixes. |
| **cixmini-boot** | `0.29-3+b1` | GPL-2.0 | Boot/firmware glue for Sky1 boards. |
| **libdrm** (patched) | in `docs/upstream-patches/` | MIT | `libdrm-xf86drm-acpi-platform-identity.patch`. |

### Kernel source

The kernel is the component with the most substantive GPL obligation, because
we ship a modified binary kernel in every image.

* Upstream pristine bases are published as generic packages
  (`linux-pristine-base-cix-sky1-ncz`), so the exact unmodified starting tree
  can be obtained and diffed.
* Our patch series is applied in `SRC_URI` order — **not** filename order —
  by `build/port-series.sh`, which validates that every patch wired in the
  recipe actually applies (176/176 for the 7.2 series).
* A prior source drop could **not** rebuild the shipped kernel: 171 of 176
  patches were wired and 5 files were absent. That is fixed; the validator
  exists specifically so it cannot regress silently.

### Where the kernel source actually is

**In this repository, under [`kernel-source/`](../kernel-source/SOURCE.md).**
That directory is the corresponding source for the shipping kernel: 300 files
(9.3 MB), 286 patch files of which **176 are wired into the recipe's
`SRC_URI`**, the 7.2 lean defconfig (`config-7.2-lean-*.defconfig`), and the pinned upstream
base revisions with their kernel.org shas. It does not depend on the GitLab
package registry.

The generic packages `linux-source-cix-sky1-ncz` (`7.0.12`, `7.2-rc5`) and the
`linux-pristine-base-*` tarballs in the package registry are **supplementary**
— they let you fetch a pristine upstream tree without cloning kernel.org, and
they cover binaries distributed by earlier releases.

> **Open item for 2026.08.18-v12 — version-string mismatch.**
> `kernel-source/SOURCE.md` documents `KERNELRELEASE = 7.2.0-rc7-sky1-ncz`,
> but the shipped ISO reports `7.2.0-sky1-ncz` (`KVER_NEXT`). The source tree
> is the right one; the recorded release string is stale. Reconcile the two so
> a recipient can match the binary they have to the source they downloaded
> without having to infer it.

---

## Kernel channels — current reality

NCZ-OS 26.10 ships **one** kernel per image (`7.3.0-rc7-sky1-ncz` on
arm64, `7.3.0-rc7-t2-ncz` on amd64); the default, installer and rescue boot
entries all use it. There is no edge channel. The paragraphs below describe
26.7, which shipped `7.2.0-sky1-ncz`.

The older `7.0.12-cix-sky1-next` channel has been **removed from the ISO**. It
is not a fallback, not a rescue kernel, and not selectable from the boot menu.
Verified on the v12 image: `assets/kernel/` contains only `edge`, there is no
`KVER_LEGACY`, and no file on the ISO references 7.0.12.

Its source and pristine base remain published only because binaries built from
them were distributed in earlier releases, and GPLv2 §3(b) obliges us to keep
that source available to anyone who received those binaries.

---

## Requesting source

Everything in the source tables above is downloadable without an account. If
you received an NCZ-OS binary and cannot find its corresponding source here,
open an issue at <https://gitlab.com/ncz-os/cix-installer/-/issues> or write to
Jason Perlow `<jperlow@gmail.com>`; we will publish it.

**Written offer.** This offer is valid for three years from the date of distribution, to any third party, for no more than the cost of physically performing source distribution: we will provide the complete corresponding machine-readable source of the GPL/LGPL components of any NCZ-OS binary we distributed. To ask, open an issue at <https://gitlab.com/ncz-os/cix-installer/-/issues> or email jperlow@gmail.com.

---

## Kernel corresponding source: Preview 6 images of 2026-12-28

| Package | Upstream base | Source |
|---|---|---|
| `linux-image-7.3.11-sky1-ncz` and headers `7.3.11-sky1-ncz+r327` | stable `v7.3.11`, commit `5e357b17c0c2` | [`ncz-os/linux-cix`](https://gitlab.com/ncz-os/linux-cix) tag `kernel-sky1-7.3.11-ncz-r327-src`, commit `57b066752ea9` |
| `linux-image-7.4.0-sky1-ncz` and headers `7.4.0-sky1-ncz+r4` | stable `v7.4`, commit `87b69755cfd3` | [`ncz-os/linux-cix`](https://gitlab.com/ncz-os/linux-cix) tag `kernel-sky1-7.4.0-ncz-r4-src`, commit `f0f4550a9ddd` |
| `linux-image-7.3.11-t2-ncz` and headers `7.3.11-3` | stable `v7.3.11`, commit `5e357b17c0c2` | [`ncz-os/amd64-kernel-t2`](https://gitlab.com/ncz-os/amd64-kernel-t2) tag `v7.3.11-t2-ncz-3`: patch series, build script and as-built config |
| `linux-image-7.4.0-t2-ncz` and headers `7.4.0-t2-ncz+r5` | stable `v7.4`, commit `87b69755cfd3` | [`ncz-os/amd64-kernel-t2`](https://gitlab.com/ncz-os/amd64-kernel-t2) tag `v7.4.0-t2-ncz-r5`: patch series, build script and as-built config |

The same tags are on the GitHub mirrors of both repositories. License: GPL-2.0.

## Kernel corresponding source: Sky1 7.3.10 and 7.4.0

| Package | Upstream base | Complete patched source tree |
|---|---|---|
| `linux-image-7.3.10-sky1-ncz` and `linux-headers-7.3.10-sky1-ncz` `7.3.10-sky1-ncz+r322` | stable `v7.3.10`, commit `ea5adf2e9e933a41805de530979d773340ee0cc0` | [`ncz-os/linux-cix`](https://gitlab.com/ncz-os/linux-cix) tag `kernel-sky1-7.3.10-ncz-r322-src`, commit `d20b6c3e2a74745922642d45bb8d67e53b6e7429` |
| `linux-image-7.4.0-sky1-ncz` and `linux-headers-7.4.0-sky1-ncz` `7.4.0-sky1-ncz+r1` | stable `v7.4`, commit `87b69755cfd30f028f8f8822a7f1ea88036f7d88` | [`ncz-os/linux-cix`](https://gitlab.com/ncz-os/linux-cix) tag `kernel-sky1-7.4.0-ncz-r1-src`, commit `85bf35bb3d49a7dee21d60093d558fec43c2a019` |

The same tags are on the [GitHub mirror](https://github.com/ncz-os/linux-cix).
The configuration of each build is installed by the image package as
`/boot/config-<kernel release>`. License: GPL-2.0.

## Requesting source

Everything in the source tables above is downloadable without an account. If
you received an NCZ-OS binary and cannot find its corresponding source here,
open an issue at <https://gitlab.com/ncz-os/cix-installer/-/issues> or write to
Jason Perlow `<jperlow@gmail.com>`; we will publish it.

**Written offer.** This offer is valid for three years from the date of distribution, to any third party, for no more than the cost of physically performing source distribution: we will provide the complete corresponding machine-readable source of the GPL/LGPL components of any NCZ-OS binary we distributed. To ask, open an issue at <https://gitlab.com/ncz-os/cix-installer/-/issues> or email jperlow@gmail.com.
