# Image-first installer architecture

Start preparation now. Target the installer cutover for PR7 or the next major version, completing Phases 2 to 6; the Phase 2 ESP refresh is included in PR5 behind its gate.

## Image and installer responsibilities

The image is the finished, atomic configuration for an architecture, profile and component set. Build and qualify the complete layer set as one release artifact. Packages own every shared file, default and service policy currently written by a post-install hook or by late.sh. Packages also own the code that generates local or runtime outputs. Use the existing package owner where possible.

Today, preseed/late.sh stages payloads, writes target configuration and calls post-install/run-all.sh. The runner selects hooks by architecture, components and baked-image state. build/build-squashfs-layers.sh already builds a base and overlays, but still runs selected hooks. Move shared configuration into the package recipes feeding those layers. Apply overlay deletions as well as additions. Rebuild dependent layers when lower-layer inputs change, particularly when a delta contains a copy of the dpkg database.

The installer has three operations.

1. Partition and format the selected disks and unpack the verified prebuilt layers into the target layout, including the prebuilt rescue payload where applicable.
2. Invoke one declarative state writer with the validated installation answers and the identifiers returned by partitioning.
3. Invoke the package-owned ESP refresh tool against the selected mounted ESP. The `ncz-boot-refresh` package provides `/usr/lib/ncz/boot-refresh`. Use the same renderer for kernel and initramfs updates. Verify the boot files before declaring success.

late.sh coordinates those operations, progress, diagnostics and cleanup. Target configuration has no installer-side apt transaction, vendor download, numbered hook dispatch, or hardware probe that selects target policy. Storage discovery serves disk selection and formatting. Image distribution may transfer verified layers without changing their contents.

## Per-install state contract

Use one versioned answer schema and one writer. Validate the inputs before applying state. Serialize retries and stage each file before replacing it. Mark completion after verification. Preserve allocated account IDs, machine ID and keys on a retry. Keep credentials and private key bytes out of logs, manifests and the image.

| Field | Target state |
|---|---|
| Hostname | /etc/hostname and the corresponding local entry in /etc/hosts. |
| Initial user | Login name, display name, account and group IDs, home, shell, selected group memberships, and authentication answer (password verifier and supplied SSH authorized keys where applicable). Create the account and home using packaged defaults. |
| Locale and regional answers | Locale, country or region, and keyboard layout or keymap. Set the corresponding locale and keyboard configuration and generate the requested locale data. |
| Timezone | Selected timezone and matching localtime link. |
| fstab and disk identifiers | Mountpoints, filesystem types, mount options, dump and fsck fields, and the UUIDs or PARTUUIDs for root, ESP, swap, data and rescue where present. Check each reference against the selected layout. |
| Machine ID | Generate a unique /etc/machine-id and keep the D-Bus reference consistent. |
| SSH host keys | Generate host key pairs locally with the packaged SSH tooling and verify their ownership and modes. |

Build and release identity, package selection, skeleton defaults, apt sources, resolver policy and service defaults come from the image. Package services own runtime enrollment and state. Any additional proposed installer answer requires an explicit contract change and a matching parity validator.

## Hardware and deferred setup

Packages ship vendor units and their enablement policy. Match model, kernel command line or firmware using systemd conditions or a bounded package-owned probe. Define positive and negative matches, including missing firmware data, and document the skip behavior. Declare dependencies and ordering against the device and consumers. Units must be bounded and safe to repeat. Write generated output only to declared locations. Package boot-critical firmware, modules and kernel inputs so they are available at the stage that needs them, including initramfs where needed. Keep firmware-dependent boot rendering in the package-owned refresh path.

Move python311, embedkit and llm-stack to CI-built packages where feasible. Never redistribute claude-code; use a package-owned opt-in fetcher with a pinned version and checksum from a signed manifest on a different host. Audit NPU venv vendor wheel licences before packaging. For a deferred tree, ship a package-owned first-boot installer with pinned inputs, a completion check and bounded retries. Give offline boots a defined outcome and report pending or failed setup. Use the same selection and readiness checks after an apt upgrade.

## Fresh installs and apt upgrades

[UPGRADE-PATH.md](UPGRADE-PATH.md) defines supported predecessor hops, exact dependency closures, migration checks and paired root/ESP rollback. Its proposed `ncz-release` metapackage carries release identity and selects the exact release-managed package versions for the architecture and profile. Build the image from that same tested closure and record its package versions and digests. The image and the apt hop use the same package defaults, triggers, hardware units and boot renderer.

Use bounded, versioned migrations to adopt known legacy outputs and remove superseded writers. Preserve operator edits, existing identities, data and enablement choices. Use dpkg conffile handling and report retained drift. Qualify pristine fresh and upgraded systems against the same package-owned state after equivalent boot and deferred setup. Account explicitly for local state, generated boot references and documented upgrade history. Exercise edited-system fixtures separately. Never replay the installer hooks as an upgrade step.

See [ROADMAP-IMAGE-FIRST.md](ROADMAP-IMAGE-FIRST.md) for the retirement gate and release sequence.

## Release authority and phase gates

The common sequence is Phase 0 baseline, Phase 0.5 repository and trust, Phase 1 shared defaults, Phase 2 hardware policy, Phase 3 delivered trees, Phase 4 installer switch, Phase 5 parity and rollback, and Phase 6 release. The [roadmap](ROADMAP-IMAGE-FIRST.md) defines deliverables and saved evidence for each gate. Phase 0.5 and the [Phase 2 ESP gate](ROADMAP-IMAGE-FIRST.md#repository-trust-and-esp-gates) precede any PR5 apt upgrade claim.

Publishers upload without signing keys. Reviewers approve after the gates pass. Signers operate outside CI. Keep the root and keyring keys offline on touch-operated tokens. Use an authorised delegated key for routine repository metadata signing. The [repository gate](ROADMAP-IMAGE-FIRST.md#repository-trust-and-esp-gates) defines the proposed signing schedule, escrow, revocation and lost-key procedure.

Keep the Buildkite suite for existing clients and qualify it as the primary preview origin. Keep the signed static R2 repository as the second origin and stable channel unless Buildkite qualifies for that role. Use the clean PR4 VM to prove reversible trust bootstrap with a staging suite and a test package before production publication. Reject identical package versions with different bytes. The operator has yet to confirm the R2 storage budget, purchase or Buildkite quota.

Pin every image package to an exact version. In Phase 1, report hook writes to /etc or /usr/local against one tracked legacy allowlist; review and shrink that file in each phase. At Phase 4 exit it contains only per-install state, and unlisted writes block the build, proven by a negative test. Phase 3 gates each delivered tree on licence audit, SBOM and SOURCE_DATE_EPOCH reproducibility; python311 uses /opt/ncz and claude-code is never redistributed. Phase 6 requires signer and GTK owner handover plans, four VM image installs, physical checks per architecture and a timing comparison against Preview 4.

Kernel upgrades through apt are required on every architecture. Any such claim requires the [Phase 2 ESP gate](ROADMAP-IMAGE-FIRST.md#repository-trust-and-esp-gates). The staged, verified refresh preserves the rescue entry. PR5 ships images only if the apt claim gates remain incomplete.
