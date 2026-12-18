# Two kernel lines: design and gap inventory

The standard update procedure is in [Kernel update pipeline](KERNEL-UPDATE-PIPELINE.md).

## Target behavior

This is a design inventory only. It records the requested model: 7.3.5 stable plus the 7.4 edge entry, with recovery fixed to 7.3.5. “Edge” is a boot-menu label only; it must not create or imply an apt edge channel. Both architectures need both lines: amd64 `7.x-t2-ncz`, arm64 `7.x-sky1-ncz`.

Proposed entry and package names (entry titles are human-facing; package names encode the full KVER):

| Arch | Desktop default | Extra desktop entry | Server default | Extra server entry | Recovery and installer |
|---|---|---|---|---|---|
| amd64 | `NCZ-OS (t2) — kernel <7.4 KVER>`; `linux-image-<7.4 KVER>` / `linux-headers-<7.4 KVER>` | `Stable` -> 7.3.5; `linux-image-7.3.5-t2-ncz` / matching headers | `NCZ-OS (t2) — kernel 7.3.5`; 7.3.5 image/headers | `Edge` -> 7.4.x; 7.4 image/headers | Installer and recovery use 7.3.5 only |
| arm64 | `NCZ-OS (Sky1) — kernel <7.4 KVER>`; retain `linux-image-cixmini` only if compatibility demands it, otherwise name versioned image/headers consistently | `Stable` -> 7.3.5 Sky1; versioned image and headers | `NCZ-OS (Sky1) — kernel 7.3.5` | `Edge` -> 7.4.x Sky1 | Installer and recovery use 7.3.5 only |

Use distinct, versioned kernel image package names on both lines where feasible so apt can install both at once. If the existing Sky1 `linux-image-cixmini` name is retained, define whether it is a metapackage or a versioned payload package and ensure installing/upgrading it does not replace/remove the other line. Package versions must include the staging/build revision; exact 7.3.5 and future 7.4 final revisions are not present in this checkout and cannot be named here. Entry ids should be stable, e.g. `cixmini-default` plus `cixmini-stable` or `cixmini-edge`; do not use the existing generic “next” identifier to mean a different line by flavour.

“Default” has a flavour-specific meaning after installation: desktop chooses 7.4.x; server chooses 7.3.5. The installation environment itself boots the 7.3.5 installer kernel on every image. Recovery partition kernel, recovery boot entry, and recovery initramfs also remain 7.3.5 on every image. Rescue/recovery must be an independent pinned artifact and must never be moved by a normal kernel refresh.

## Repository gaps and required changes

Line numbers below refer to the checked-in state inspected for this document. Read adjacent code when changing a cited block; lists include central encoding points and tests, not every historical version string in release notes.

### Policy, pins, lifecycle and gates

- `assets/kernel/KERNEL-POLICY:5-16,19-26,31-61,77-108` encodes one kernel, same installer/rescue/default, only 7.4, retired 7.3 and disabled edge. Replace it with explicit per-flavour defaults, two available lines per architecture, separate installer/recovery KVER, and boot-label/channel distinction. Retired lists must retire only genuinely unsupported revisions, not the active 7.3.5 line.
- `assets/kernel/KERNEL-LIFECYCLE:13-22,24-50` has one CURRENT KVER and package per architecture, MIN_VERSION 7.4.0-rc3, and retires 7.3. Add line/flavour promotion state (stable and 7.4) and keep recovery/installer pin independent. Do not assume a single “current” can represent desktop and server defaults.
- `assets/kernel/default-kernel.json:3-11` is a two-arch single-default map and hard-codes one 7.4 line. Replace with explicit desktop/server defaults plus stable and edge candidate pins and a separate recovery/installer pin. `NCZ_KERNEL_KVER` override must not collapse the matrix.
- `build/verify-kernel-default-policy.sh:7-18,28-48,170-220,220-318` asserts one default, one mainline manifest, one amd64-stable directory, 7.3 retired, and rescue same as default; checks 9-11 cover rescue/default/lifecycle. Turn this into matrix validation: both line artifacts and hashes exist; defaults match flavour; recovery equals 7.3.5; entry titles are not apt-channel names.
- `build/check-default-kernel.sh` (policy check and `default-kernel.json` reads; see `build/verify-kernel-default-policy.sh:61-66` callers) currently rejects anything but the one global pin. Check flavour selection and recovery pin separately.
- `build/build-kernel-debs.sh:233-283,347-359,561-602` resolves and packages one Sky1 KVER under the single `linux-image-cixmini` name; introduce explicit line inputs and co-installable image/header packages. `build/build-image.sh:595-628,682-750` resolves a single global default and later sets one `KVER`; change this to accept image flavour and line pins, while installer and recovery consumers explicitly request stable. Do not copy a single `KVER_NEXT` sidecar as if it described the whole image.
- `build/preflight-freshness-gate.sh:190-246,337-453,540-548` checks staging against legacy mainline/default channel assumptions. Make freshness per line and architecture, and avoid treating the recovery pin as a moving channel.
- `assets/kernel/amd64-stable/KVER:1`, `PKGVERSION:1`, `assets/kernel/amd64-stable-manifest.json:4-55`, `assets/kernel/mainline.release:1`, `assets/kernel/sky1-manifest.json:4-41` and `assets/kernel/default-kernel.json:6-11` are current single-line pins/manifests. Add a distinct amd64 7.4 line pointer and Sky1 7.3.5 pointer, or use explicit stable/edge naming consistently. Each manifest must pin image, headers, modules, config, provenance, hashes and package revisions for its line. `mainline.release` currently names 7.4 Sky1; do not silently repoint it while installer/recovery still consume it.
- `build/check-kernel-lifecycle.py`, `build/check-amd64-manifest.sh`, `build/kernel-manifest.py`, `build/check-kernel-deb-pin.sh`, `build/check-pin-coherence.sh`, and `build/test-kernel-lifecycle.sh`, `build/test-kernel-revision-pin.sh`, `build/test-kernel-deb-pin.sh`, `build/test-kernel-default-policy.sh`, `build/test-pin-coherence.sh` validate one committed pin/channel. Extend their data model and fixtures to assert all line/flavour/recovery pins, package pairs and manifest-to-payload coherence.

### Boot entries, selection, ESP refresh and recovery

- `assets/refind` is the bundled rEFInd binary/theme and platform-detection assets; generated entry templates and menu policy are in build/install scripts rather than these static assets. Search `git grep -n -Ei 'Stable|Edge|next.conf|rescue.conf|default' -- assets/refind build post-install packaging` before implementation. Add distinct stable/edge entries and select the default from image flavour.
- `build/70-bootloader.sh:67-71,83-90,179,219-259,265-369` writes a one-kernel menu; `KVER_NEXT` supplies default and rescue, current titles contain `[edge, default]`, and loader default is `cixmini-next` (or console). Generate both line entries; choose desktop/server default; write rescue/recovery entry against the separate 7.3.5 pin.
- `packaging/ncz-boot-refresh/refresh:134-159,289-292,393-437` is the apt-triggered ESP refresh and currently discovers/publishes the default and Previous entry while sparing rescue. Its one-current/previous assumptions must become two named line entries and flavour-aware default selection. On a 7.3.6 promotion, move/update only the `Stable` entry (and server default if stable is default); on 7.4.0 final, move/update only `Edge` (and desktop default if edge is default). Preserve the other line and the rescue/recovery entry byte-for-byte. Do not derive “Edge” from an apt component.
- `build/test-esp-refresh.py`, `build/test-rescue-kernel-channel.sh`, `build/test-kernel-line-switch-74.sh`, `build/test-one-kernel-strip.sh`, `build/test-refind-image-install.sh`, and `build/testdata/preview4-refind-refresh.sh` encode old one-kernel, strip, rescue-same-kernel, and refresh behavior. Replace or split assertions to verify dual entries, flavour defaults, independent stable/edge promotion, and rescue immutability.
- `build/build-installer-image.sh`, `build/iso/build-refind-esp.py:135-160,305-333,401-402,727-750`, `build/iso/patch-initrd-t2-kernel.py`, `build/iso/write-usb-image.py`, `build/build-squashfs-layers.sh`, and `build/resolve-sky1-kernel-inputs.sh` stage the installer kernel and/or single `KVER_NEXT`. Make the installer ESP and initrd select 7.3.5 regardless of target flavour; stage both installed kernel lines into payload and preserve an explicit recovery pin. `build/resolve-sky1-kernel-inputs.sh` currently audits consumers of one mainline pointer and must report each consumer/line.
- `post-install/72-rescue-partition.sh:2-28,36-37` builds rescue partition/root filesystem. It must install and boot pinned 7.3.5, independent of installed system defaults/upgrades. `assets/rescue/AGENTS.md` is local guidance for rescue changes; inspect before implementation.
- `build/build-rescue-rootfs.sh`, `build/build-image.sh` recovery partition assembly, and rescue entry generation need explicit stable pin and tests that demonstrate later ESP refreshes do not change rescue contents or entry.

### Kernel modules, initramfs and package lifecycle

- `post-install/10-amd64-kernel.sh:1-28` and `post-install/10-our-kernel.sh:2-30,85-99,188-267,278-320` install one line/sidecar per architecture. Install both image/header/module sets, record the selected flavour default separately, and create initramfs for each. The recovery root uses only the recovery pin.
- `build/build-accel-overlays.sh:3-32,44-44,80-132` accepts one build tree/KVER per invocation and stores overlays under KVER, which is a useful per-version layout. Build and stage overlays independently for each kernel where needed; never reuse a `.ko` based only on major/minor line. `build/stage-accel-overlays.sh`, `build/verify-overlay-modversions.py`, `build/verify-module-abi.py`, `build/verify-overlays.py`, and related ABI tests must require exact KVER/build ABI for each line.
- `post-install/80-npu.sh:59-90,118-204,446-463` finds the sidecar plus installed Sky1 module trees and performs NPU setup/initrd updates per KVER. Ensure both kernel trees receive matching NPU module/SSDT and regenerated initramfs. Confirm support for 7.3.5 and 7.4 from actual builds; source does not prove ABI compatibility.
- `post-install/81-vpu.sh:58-129` applies a per-KVER staged VPU overlay. Stage/test `amvx` against both exact Sky1 kernels or document verified in-tree module. `post-install/82-mali-gpu.sh:51-76,124-170` explicitly builds Mali for only `KVER_NEXT`; extend to each supported kernel, with independent headers and ABI checks.
- `post-install/79-dkms-prep.sh`, `build/build-dkms-debs.sh`, `build/verify-dkms-modules.sh`, `post-install/56-t2-dkms.sh`, `build/check-t2-dkms-modules.sh`, `build/test-t2-dkms-hook.sh`, `build/test-nvidia-dkms-patch-build.sh`, and NVIDIA DKMS packaging currently rely on installed kernel headers / one shipping target at install/build time. Ensure NVIDIA and T2 modules build for both amd64 kernel releases; ensure Mali, NPU and VPU modules build or are supplied for both Sky1 releases. DKMS status and initramfs hooks must cover both installed versions, not just `uname -r` or the selected default.
- `build/build-kernel-debs.sh`, `build/verify-base-kernel-assets.sh:74-107,144-197`, `build/stage-amd64-kernel.sh`, `build/stage-kernel.sh`, `post-install/10-amd64-kernel.sh`, `manifests/ncz-packages.tsv`, and `build/check-amd64-manifest.sh` assume one image/header pair per arch or per line. Stage both pairs, embed both in the offline mirror/payload, and validate exact package/version/hash pairing. Avoid the current verifier's “exactly one” expectation if it applies across lines.
- `packaging/ncz-boot-refresh/refresh`, `packaging/ncz-boot-refresh/queue`, `build/build-ncz-boot-refresh-debs.sh`, and `build/deb-retention.py`/retention tests govern refresh triggers and retained package sets. Kernel upgrades must install/update the corresponding line, regenerate its initramfs and boot assets, update only its entry, and preserve both kernel lines. Retired-kernel lists in `assets/kernel/KERNEL-POLICY`, `assets/kernel/KERNEL-LIFECYCLE`, `build/deb-retention.py`, apt components and apt policy tests must no longer classify active 7.3.5 or active 7.4.x as retired.
- `build/audit-dpkg-state.sh`, `build/verify-installed-target.sh`, `build/verify-installed-target-arm64.sh`, `build/verify-dkms-modules.sh`, `build/verify-no-debian-kernel.sh`, `build/verify-assets.sh`, package mirror gates and relevant tests must assert two intended NCZ kernel packages, both module trees/headers/initramfs, and no unexpected Debian kernel package.

### KVM and manifest gates

- `build/kvm-kernel-gate.sh:29-40,63-66,179-212` and `build/kvm-install-gate-gpt.sh:359-385,1604-1682` currently gate a selected/single kernel and image path. Run install/boot gates for both KVERs on both architectures where KVM supports them; make the gate report per-line pass/fail and test each boot-entry target. KVM cannot validate all physical hardware paths.
- `build/test-default-kernel-gate.sh`, `build/test-kernel-registry-resolve.sh`, `build/test-sky1-kernel-discovery.sh`, `build/test-kernel-purity-guards.sh`, `build/test-kernel-purity-pin.sh`, `build/test-release-kernel-manifest-order.sh`, `build/test-sky1-mali-only-74.sh`, `build/test-verify-drivers.sh`, and `build/test-esp-refresh.py` include one-default or one-line fixtures; update fixtures and expected results to test the matrix and independent recovery pin.

## Upgrade behavior

The ESP refresh and apt path must map a package event to a line, not to an abstract global current kernel. When a newer stable patch arrives (example 7.3.6), install image/modules/headers/initramfs for that KVER, move the `Stable` entry and any server default that points to stable, and leave `Edge` and recovery alone. When 7.4.0 final arrives, update the `Edge` entry and any desktop default that points to edge, leaving `Stable` and recovery alone. On rollback/removal, keep the other line bootable. Recovery partition, installer boot assets, and recovery entry are pinned to 7.3.5; neither refresh path may regenerate or retarget them. Confirm whether rescue means the recovery partition menu entry or the installed-system rescue.target entry; repository terminology covers both.

## Risks and unresolved repository facts

- The repository does not contain a confirmed 7.3.5 artifact, package revision, manifest, header set, or provenance record. Names above are proposals, not evidence that such packages exist.
- The repository currently describes 7.4.0-rc3 as current on both architectures. No 7.4.0 final package or stable/edge dual-line payload is pinned here.
- No verified dual-line ABI/build evidence is present. In particular, compatibility of NVIDIA/T2, Mali, NPU and VPU modules with both requested kernels must be established from builds and tests; do not infer it from source names or neighboring releases.
- Sky1 `linux-image-cixmini` naming and its multi-version coexistence semantics need a packaging decision. The current build emits one package set; the repository does not establish whether multiple versioned payloads coexist safely under that package name.
- Current rescue wording mixes a rescue boot entry with the separate recovery partition/container. The user’s requested 7.3.5 recovery behavior needs explicit mapping to both paths.
- rEFInd assets are present, but the inspected active one-kernel emitter is systemd-boot (`build/70-bootloader.sh`). Determine any additional rEFInd entry generator from `git grep` during implementation; static rEFInd binaries/themes do not themselves encode kernel choice.
- The correct source, patch sets, package versions and support status for 7.3.5 on each architecture are not inferable here. No kernel patch facts are asserted by this plan.

## Ordered work breakdown

1. Define the stable/7.4/recovery pin schema, package naming, flavour metadata and lifecycle transitions; update policy docs and verifier contract. **No build host.**
2. Stage/pin 7.3.5 and 7.4 artifacts, headers, modules, configs, symbols and provenance for amd64 and Sky1; produce per-line manifests. **Build host required.**
3. Build/check all in-tree and out-of-tree modules and exact ABI overlays for each kernel; generate initramfs inputs and verify DKMS. **Build host required.**
4. Refactor image/install payload resolution and freshness/preflight gates to carry both kernels while fixing installer/recovery to stable. **Build host required for image validation.**
5. Generate Stable/Edge entries and flavour-specific default; update ESP refresh and apt trigger to update only the matching line and preserve recovery. **Build host required for image; supervised hardware for firmware/menu boot behavior.**
6. Update recovery partition builder and installer ESP/initrd to use the pinned 7.3.5 recovery/installer kernel; prove refresh immutability. **Build host required; supervised hardware for recovery boot.**
7. Update package, retention, mirror, installed-target and manifest gates/tests for two lines and exact artifact provenance. **Build host required.**
8. Run KVM install/boot gates for both lines and both flavours, then upgrade/rollback simulations for 7.3.6 and 7.4.0 final. **Build host required.**
9. Supervised hardware matrix: amd64 generic PC, Apple T2, and Sky1 boards; test desktop/server menu defaults, Stable/Edge boots, accelerator/module behavior, rescue/recovery and apt refresh. **Supervised hardware required.**
10. Release checklist and operator docs: explain flavour defaults, installer/recovery stable pin, entry labels, upgrade mapping and known hardware coverage. **No build host.**

## Per-kernel release checklist

For every architecture and each of the stable and 7.4 lines, require a single declared KVER/build revision shared by the image package, headers package, modules archive/tree, module symbols/config, initramfs, boot image/EFI assets and manifest. Record package versions and SHA-256 for every artifact, source/base reference and patch-series provenance without inferring unrecorded patch facts, build toolchain/host class, vermagic and ABI results, DKMS/overlay build results, and KVM boot-gate evidence. Verify the kernel release string is identical across artifacts; headers and `Module.symvers` correspond to the same build; every module's vermagic/ABI matches that KVER; initramfs and boot entry reference that KVER; package and manifest hashes match staged files. Separately pin and record the 7.3.5 installer/recovery build and prove normal line promotions do not change its partition or boot entry.

## Package revision policy (2026-12-16)

Both architectures use `<KVER>+rN` for final releases from 7.4.0, restarting
at r1 per KVER and increasing within that KVER. Sky1 release candidates and
7.3.x retain the historical global sequence, and all published pins and
records remain valid. Sky1 staging directories use the image revision, for
example `r1-7.4.0-sky1-ncz-20261216`.

The shared cixmini-boot package has an independent monotonic revision in
`BOOT_REV_arm64`, mirrored in the boot-refresh KERNEL-LINES copy. The image
transition from rc7 r321 to final r1 advances boot from 1.9+r321 to 1.9+r322;
the next image revision r2 advances it to 1.9+r323. Modern Sky1 final debs
use the arm64 base.pin snapshot epoch; historical frozen cases remain intact.
See [Kernel update pipeline](KERNEL-UPDATE-PIPELINE.md) for the bump workflow.
