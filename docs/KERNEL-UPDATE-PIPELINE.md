# Kernel update pipeline

A kernel update has two checkpoints: pin agreement before new debs exist, then
artifact and ledger agreement before an image build. The operator chooses the
line, architecture, new KVER, unique revision and reproducible epoch; scripts
cannot decide that policy. Keep the other line and the independent rescue path.

1. **Port and build.** A human selects the source, patches, KVER and revision;
   build the kernel and matching modules on the appropriate build host. Record
   provenance and ABI evidence. Do not replace a working rescue kernel.
2. **Stage.** Stage the matching kernel assets and exact-KVER accelerator
   overlays using the architecture's staging workflow. Sky1's
   `build/stage-kernel.sh` includes KVM boot and DKMS ABI gates; preserve their
   results and resolve failures. Set `NCZ_SKIP_PACKAGING=1` when staging before
   the bump: otherwise mainline staging invokes deb packaging. Set
   `NCZ_INSTALLER_DIR` to the intended checkout and `BUILD_REV` to the new
   revision. The script repoints its selected channel: prereleases require
   `NCZ_KERNEL_CHANNEL=edge`; final releases use `mainline`. Review that pointer
   change. The staging directory supplied to the bump must identify the intended
   release. `release-kernel.sh` combines kernel,
   overlay, staging, gates and packaging steps, so arranging inputs for a
   pre-packaging pin update requires staging first; it may run staging again.
3. **Update pins.** Run `build/kernel-bump.sh --line <stable|next> --arch
   <arm64|amd64> --kver <KVER> --rev <rNNN> --staging <dir> --check` and review
   the exact plan. Supply `--epoch <unix>` where required, then use `--apply`
   with the same arguments. For arm64, choose and record
   the intended reproducible epoch. For final Sky1 releases from 7.4.0,
   the epoch must equal the arm64 snapshot in `manifests/base.pin`; omitting
   `--epoch` derives it there. Its staged directory must be named
   `rN-KVER-YYYYMMDD`, using the image revision (including a restarted `r1`),
   and contain a matching `KVER` sidecar; without
   `--staging`, exactly one matching directory under `assets/kernel` is required.
   Nonempty `.ko` overlays must already exist under each of
   `assets/kernel/{mali,npu,vpu}/<KVER>/`. For amd64, staging defaults to
   `assets/kernel/amd64-<line>` and requires matching `KVER` and `PKGVERSION`
   sidecars. These sidecars are staging outputs, not rewritten by the bump. From
   the 7.4.0 final onward the amd64 producer must set the package version and
   `PKGVERSION` sidecar to `<KVER>+rN`, for example `7.4.0-t2-ncz+r1`.
   Sky1 final releases from 7.4.0 onward use the same `<KVER>+rN`
   convention as amd64, starting at `r1` for each new KVER and increasing
   for that KVER. RCs and 7.3.x retain the legacy global counter. Because
   both Sky1 schemes have the same spelling, a new final KVER starts at
   `r1`; using the legacy global sequence for it requires `--legacy-revision`.
   Historical pins, staging names and records remain unchanged. The independent
   `BOOT_REV_arm64` in both identical KERNEL-LINES files versions the single
   cixmini-boot package, and the bump increments it on every Sky1 pin change.
   Thus rc7 image `+r321` and boot `1.9+r321` can advance to final image
   `+r1` and boot `1.9+r322`; a subsequent image `+r2` uses boot `1.9+r323`.
   The image/headers dependency uses the full image package version. The
   existing historical epoch cases remain frozen; modern finals use the
   pinned snapshot even when their revision matches a historical number.
   The published legacy pins remain valid. A legacy `<upstream>-N` bump is
   accepted only when the current pin is legacy and `--legacy-revision` is
   explicitly supplied. The revision must increase for the same KVER; it may
   restart for a new KVER. Debian compares `7.4.0-1` below `7.4.0-rc7-1`,
   so that legacy final cannot follow the published rc. The tool
   updates derived pins and any existing next-line `mainline.deb-revision`, and
   leaves artifact manifests and ledger rows untouched. For a KVER transition,
   a human must review `assets/kernel/KERNEL-LIFECYCLE`: previous, retired and
   minimum-version policy may need adjustment so historical ledger rows are
   recognized correctly. The bump does not choose lifecycle policy. Check the repin with
   `bash build/check-pin-coherence.sh --arch <arch> --phase pin`; this still
   checks unrelated pin rules but does not require new kernel ledger rows. The
   normal repin gate remains strict by default. When the substrate repin
   workflow is also needed, `build/repin.sh --pin-coherence-phase pin` opts its
   scratch-tree coherence gate into this phase; it does not perform the kernel
   bump. Rerun strict checks after ledger refresh.
4. **Package and gate.** For Sky1, use `build/release-kernel.sh` or its
   established deb build workflow, including the KVM boot gate, DKMS/overlay
   ABI checks, and strict kernel-manifest verification. The release script can
   skip a previously completed kernel build with `--skip-kernel`; it also
   stages assets and generates the kernel manifest. Use the architecture's
   matching deb build and qualification workflow for amd64. KVM evidence does
   not replace physical hardware qualification.
5. **Refresh and verify artifact records.** After the final deb bytes exist,
   generate/update `assets/sky1-manifest.json`, `assets/kernel-manifest.json`,
   and the appropriate `manifests/ncz-packages.tsv` rows through their owning
   build/publish workflows, recording package versions and hashes. Review the
   resulting records. `build/refresh-ncz-ledger.sh` refreshes hashes for its
   supported existing package rows; it is not a general new-kernel-row generator.
   Run `bash build/check-pin-coherence.sh --arch <arch> --phase ledger` and the
   applicable lifecycle, deb pin and default-kernel checks. The strict ledger
   phase is also the default: existing image-build preflight calls use it and
   must pass before an image build. A new pin with old artifact records is
   expected to fail strict checks until those records are refreshed.
6. **Review and merge.** A human reviews the source, pin and artifact changes,
   provenance, test results, KVM and physical qualification evidence, then
   follows the project's review and merge process.
7. **Publish apt packages.** An operator explicitly approves apt publication;
   use the established repository and signing workflow and verify the published
   versions and hashes. Staging artifacts is not apt publication.
8. **Refresh hosts.** After the approved package update, run or verify
   `ncz-boot-refresh` on each applicable host as described in [ESP refresh](ESP-REFRESH.md).
   Check its result and retain the rescue entry.
9. **Reboot by policy.** A human checks service readiness and the rescue path;
   non-builder host reboots require operator authorization. Reboot only approved
   hosts and verify the running kernel and devices afterwards.
