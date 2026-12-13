# Accretion punch list

Accretion delivers a finished, package-owned image. The installer lays down the image, writes per-install state and invokes the package-owned bootloader tool. Fixes live in packages. Target PR7 or the next major version for Phases 2 to 6; the Phase 2 ESP refresh is included in PR5 behind its gate. Preserve PR5 and PR6 scope. This list uses the phases and evidence gates in [the roadmap](ROADMAP-IMAGE-FIRST.md). Save gate artifacts with the release record. All items below are pending unless stated otherwise.

## Principles (settled)
- The installer applies no fixes. Fixes are package versions; a fresh install and an apt upgrade end with the same files.
- Units, drop-ins and defaults live under `/usr/lib`; `/etc` holds only what an administrator edits.
- Hardware-dependent behaviour is a boot-time conditional unit shipped by a package, not an install-time decision.
- A hook is retired only when a package owns its output and the image file-tree diff is empty or fully explained.
- Kernel upgrades through apt are required on every architecture; an ESP rewrite is accepted if it is staged, verified and keeps the rescue entry.
- Release claims never say rollback, in-place upgrade to release, or tested power-loss safety until the matching gate has passed.

## Phase 0: baseline and tooling

- [x] Draft the architecture decision and roadmap.
- [x] Add the file-tree manifest and diff tool with a per-install-state allowlist.
- [x] Add the hook packaging plan and two-pass idempotence harness.
- [ ] Complete the ownership ledger and dependency map. Record idempotence results in the inventory and replace each unverified entry with a measured result or a reason.
- [ ] Capture checksummed baselines for all four Preview 4 images and real-install per-hook timing from `timing.tsv`.
- [ ] Gate: save tool fixtures covering additions, removals, metadata and allowlist failures, plus baseline manifests and timing logs.

- [ ] Gate (before the PR5 image build): the image-line tests are green, or each remaining failure is listed with a reason and accepted by the review lane. Fifteen tests that pass on the development line failed on this line after the fix packages and the ESP refresh landed; they are adapted in this series and `lint-platform` is green. The remaining failures close with the follow-up commit in this series: test-pin-coherence and test-build-image (a stray kernel revision file is removed), test-build-determinism (the determinism pin is regenerated), test-forky-inrelease-fixture (the InRelease fixture is regenerated from the pinned snapshot with its signature checked) and test-install-feedback (the installer bootloader hook prints its progress line again). The older failures are triaged separately and must be fixed or listed with a reason before the image build: about-logo-mark, build-inputs, fresh-clone-inputs, installer-ui-wrapper, layers-hardening, native-apt-overrides, no-ubuntu, pipefail-grep, rescue-network-owner, server-branding, singularity-carry and supply-chain.

## Phase 0.5: repository and trust

- [ ] Assign publisher, reviewer and signer roles. Publisher uploads to an incoming queue without the key; reviewer approves after gates; signer operates outside CI. The operator holds the signer role until another owner is named.
- [ ] Keep root and keyring keys offline on touch-operated tokens with a signer present, used only for root and keyring operations. The offline root authorises a delegated signing key for routine InRelease signing. Proposed values for the signer to confirm: the delegated key is valid for 14 days and rotated every 7 days, with overlap so two delegated keys are always valid; InRelease Valid-Until is 28 days after signing and InRelease is re-signed at least every 7 days; root and keyring keys overlap for one full release when rotated. The delegated key can sign repository release metadata only, not root or keyring operations; revoke it by publishing a new ncz-archive-keyring package. Document escrow, signer absence and the lost-key runbook.
- [ ] Run reprepro include and export on the signer host, not CI, or sign unsigned Release files into InRelease. Automate re-signing with the delegated key and alert when less than seven days remain before Valid-Until.
- [ ] Keep the Buildkite suite permanently. Deliver ncz-archive-keyring and ncz-apt-policy through that suite; test the move and reversal from a clean PR4 VM. Add a CI check rejecting the same package version with different bytes across repositories.
- [ ] Provide by-hash and Acquire-By-Hash, a second origin, TLS, domain and certificate renewal. Retain versions for supported hops and dated release records; withdraw from the static repository by flipping the suite pointer. Retain payloads while their images are downloadable.
- [ ] Record the operator’s R2 budget, purchase and Buildkite quota decisions when confirmed. Include retained packages, by-hash copies and image and payload mirrors in the storage plan. Separate the apt bucket and scoped token from payload storage. Create the bucket before the incoming and signer flow. Until the trust test passes, use staging publication only. In a clean PR4 VM, install the keyring and policy through Buildkite, verify apt accepts signed staging-suite metadata and installs the test package, and test reversal; save the logs before production publication.
- [ ] Test Buildkite in a throwaway registry: signing key, Valid-Until, withdrawal, retention, storage and transfer limits, and open-source terms. Record results and written service answers. Use Buildkite for preview where qualified; the own signed static repository remains the second origin and stable channel unless those conditions are demonstrated.
- [ ] Gate: save signed Release and clean-client verification, bootstrap and reversal logs, version-byte check, storage plan and repository and signer records. This gate and the [Phase 2 ESP gate](ROADMAP-IMAGE-FIRST.md#repository-trust-and-esp-gates) precede any PR5 apt upgrade claim.

## Phase 1: package shared defaults

- [ ] Boot and greeter fixes landed on this image line in commit `850c4cbe` through `ncz-boot-fixes`, `ncz-console-banner`, `ncz-efi-repair` and `ncz-fixes`. `ncz-apt-policy` 1.0.7~preview05 is present and inert until its enable file exists; keep it inert until the trust gate passes. Track the kernel and boot group in Phase 2.
- [ ] Package network, access, system defaults, desktop defaults, curation and artwork in the order in the [packaging plan](HOOK-PACKAGING-PLAN.md).
- [ ] Record adoption digests for every Preview 4 variant of each hook-written file. Extend the table as each group lands and rebuild affected layers. Each retired hook has one package owner and no duplicate writer.
- [ ] Pin every package to an exact version in the image manifest. Compare the fresh-image tree with package ownership: record each file as owned, per-install state, or a tracked legacy write with a reason.
- [ ] Report hook writes to /etc or /usr/local against one tracked legacy allowlist. Review and shrink that file in each phase; block unlisted writes only at Phase 4 exit, when it contains only per-install state.
- [ ] Gate: save package lists, exact-version manifest, conffile and trigger tests, clean and edited predecessor fixtures, explained tree diffs and a fixture showing an unlisted hook write is reported.

- [ ] Package the server variant and console saver. Ship the read-only release stamp and doctor in PR5 through `ncz-release`. Use a migration runner only for one-time state changes.

## Phase 2: move hardware policy

- [ ] Inventory hardware decisions and package conditional units, device policy, firmware and kernel-stage assets for generic amd64, T2, Sky1 and NVIDIA laptops. Include Mali and firmware decisions. Use kernel command line, DMI or firmware conditions as applicable and cover positive, negative and missing inputs.
- [ ] Deliver package `ncz-boot-refresh` and its tool `/usr/lib/ncz/boot-refresh` for every architecture, with staged writes, sync, hash verification, DKMS before default switch, preservation of the running kernel and rescue entry, and no installer-time sidecars. Review [ESP-REFRESH.md](ESP-REFRESH.md) before code merges.
- [ ] PR5 apt claims additionally require Phase 0.5 and the Phase 2 ESP gate, a clean PR4 amd64 VM upgrade and drift report against fresh PR5, apt -s output, and supervised arm64 board hashes before and after. Otherwise PR5 ships image-only. Do not claim rollback or upgrade to release before the matching gate passes.
- [ ] Gate: save unit and initramfs checks and physical boot, device and resume results. For any kernel-via-apt or PR5 apt upgrade claim, meet the [Phase 2 ESP gate](ROADMAP-IMAGE-FIRST.md#repository-trust-and-esp-gates), including its supervised arm64 hardware cell. Kernel upgrades through apt are required on every architecture.

- [ ] After the units are ready, qualify hardware conditions on a Sky1 board, T2 MacBook, NVIDIA laptop and generic amd64 hardware.

## Phase 3: move delivered trees

- [ ] Audit the licence of each tree before packaging, including NPU venv vendor wheels. Package redistributable python311, embedkit, llm-stack and NPU inputs with source checksums; use an opt-in fetcher for anything that cannot be redistributed.
- [ ] Keep python311 in a versioned namespace under /opt/ncz without Conflicts or Replaces on Debian packages. Never redistribute claude-code; its package-owned opt-in fetcher uses a pinned version and a checksum from a signed manifest on a different host. It is off by default on servers and uses the network only when the user runs it.
- [ ] Provide update paths, SOURCE_DATE_EPOCH reproducible builds and an SBOM. Define offline behavior, bounded retries and readiness after install and upgrade.
- [ ] Gate: save per-tree audit decisions, checksums, SBOM, reproducibility results, online and offline boot logs, interrupted retry, functional checks and upgrade results.

- [ ] Record the delivery choice per tree. Prefer CI-built packages with vendored, pinned inputs when redistribution is allowed. Use package-owned deferred setup where needed and keep restricted downloads opt-in.

## Phase 4: switch installer path

- [ ] Reduce late.sh to orchestration: unpack the image, run one declarative state writer, invoke the package-owned ESP tool, log and clean up. The installer applies no fixes.
- [ ] Retire hooks in small batches only after ownership, tree diff, idempotence, hardware, upgrade and recovery checks pass.
- [ ] Reduce the tracked legacy allowlist to per-install state and make unlisted hook writes blocking; save a negative test proving the build fails.
- [ ] Gate: save real image install logs, state and retry checks, boot and rescue results, before/after manifests, install time measured before and after, and ESP failure and recovery trials.

- [ ] Identify hooks that can run unchanged in the image build chroot and hooks that need the target machine. After Phase 0 baselines are saved, move eligible legacy hooks into the layer build as a transition until packages own their outputs. Remove the installer call for each moved hook once its batch gate passes.
- [ ] Compare the baked image with the approved Preview 5 baseline. Explain every tree difference and measure install time before and after.
- [ ] Include hostname, user, locale, timezone, fstab, disk identifiers, machine ID and SSH host keys in the declarative state writer (queued).
- [ ] Gate each hook retirement batch with the manifest diff and a full install plus first-boot validation (queued).

## Phase 5: qualify parity and rollback

- [ ] Exercise supported apt hops and fresh controls with the same release closure, including conffile, maintainer-script and DKMS fixtures, edited systems and paired root/ESP recovery.
- [ ] Gate: save four-profile image and upgrade matrix, apt solver plans, drift reports, interruption and rollback logs, and physical T2 and Sky1 results. Require zero unexplained drift and preserved local edits.
- [ ] See the [PR5 apt claim conditions](#phase-2-move-hardware-policy).

## Phase 6: release gate

- [ ] Install all four candidate images in VMs and run physical install and boot checks on at least one system per architecture. Keep the required T2 and Sky1 results. Compare install time against the Preview 4 baseline.
- [ ] Review retirement records, supported hops, recovery instructions, image digests, manifests and timing against the real baseline.
- [ ] Document the signer and GTK owner roles, escrow, a named second person or handover, and what stops when the signer is away. The operator owns both roles until another owner is named.
- [ ] Gate: save and accept image, upgrade, hardware, boot and recovery evidence, timing report, handover plan and operator decision. Real images and physical systems remain necessary for those results.

## Cross-cutting
- [ ] Upgrade path design, round 2 delivered. Round 3 adds the gated PR5 packages-only scope and apt history pairing. Qualification is pending.
- [ ] Apt history and rollback test with conffile, maintainer-script and DKMS packages against a two-version mirror (queued).
- [ ] KVM upgrade gate: published Preview 4 image to candidate, drift report against a fresh install (queued; amd64 first, arm64 on a 4 KiB-page host).
- [ ] Debian forky tracking: dated snapshot pins per preview while Testing; relax at freeze; follow forky plus security after release (decision recorded in the upgrade design).
- [ ] Upstream opportunities list (hooks before unpack, transaction id to hooks) filed only after PR6.
- [ ] Naming and wording: public text says what it does, no host or tool names, no wording about security findings.

## Decisions (made on best practice, 2026-11-20; the operator may overrule any of them)
1. **PR5 scope.** PR5 carries the read-only release package. Announce a best-effort PR4-to-PR5 packages-only upgrade only after the repository and ESP gates pass and the published PR4 amd64 VM and supervised arm64 board results are saved with the apt simulation and fresh PR5 drift report. If the gate is incomplete at release, ship images only. Claims of rollback, upgrade to release or tested power-loss safety each require their own evidence.
2. **Release authority.** The publisher uploads without signing keys. The reviewer approves after the gates pass. The signer signs approved releases outside CI. If one person fills multiple roles, keep approval and signing as separate steps. Phase 0.5 defines offline root and keyring custody and delegated metadata signing. Keep development-suite signing separate. The operator owns archive signing and GTK-fork maintenance until successors are named.
3. **Apt hosting.** Keep the existing Buildkite suite for Preview 4 and PR5 clients. Qualify Buildkite as the primary preview origin. Use the signed static R2 repository as the second origin and stable channel unless Buildkite meets the requirements below. Any client move uses the reversible Phase 0.5 trust bootstrap.
4. **Network-installed trees.** Follow the Phase 3 delivery choice and licence audit for each tree. Drop software without an owner or update path from the default image.

## Conditions added by the review lane (2026-11-20; all adopted)
- **Evidence means saved artifacts**, attached to the release record: the VM drift report, the supervised board hash check before and after, and the `apt -s` output. Every phase has its own evidence gate like PR5's; a phase without one is a claim, not a deliverable.
- **ESP refresh gate:** the design note `docs/ESP-REFRESH.md` is reviewed before any code merges. The tool must prove, with a fault-injection test on a loop-mounted FAT image that kills the writer at every step, that the ESP always boots (old or new set), stage writes with sync and hash verification before the default switches, never touch the rescue entry, never remove the running kernel, build DKMS for the new kernel before the new default is written, and no longer read installer-time sidecars.
- **Enforce "the installer applies no fixes":** Report hook writes into `/etc` or `/usr/local` against the tracked legacy allowlist; at Phase 4 exit it contains only per-install state and the build fails on unlisted writes. A fresh-image manifest (file-tree tool) is compared with the package-owned file list: record every file as package-owned, per-install state, or a tracked legacy write with a reason. Every package in the image is pinned to an exact version in the image manifest.
- **Signing:** the publisher uploads `.deb` files to an incoming queue and never holds the key. The signer host (not CI) runs `reprepro include` and export, or signs unsigned Release files into `InRelease`. Use the proposed signing lifetimes and re-signing schedule in Phase 0.5, subject to signer confirmation. Document key escrow (sealed second token or paper backup kept elsewhere) and what happens if the signer is unavailable. Ship the archive keyring as `ncz-archive-keyring` carrying old and new keys with overlapping validity, rotate a full release before expiry, and write the lost-key runbook now.
- **Trust bootstrap:** Preview 4 clients trust only the Buildkite key. The move to the own repository travels through the Buildkite suite as packages (`ncz-archive-keyring`, `ncz-apt-policy`); the Buildkite suite is never removed; the sources change is reversible and tested from a clean Preview 4 in a VM. Never serve the same package version with different bytes from two repositories.
- **Repository operations:** TLS, domain and certificate renewal; a second origin or mirror; by-hash and `Acquire-By-Hash`; a retention policy for old versions (needed for the dirty-system and PR5-to-PR6 hops); withdrawal by flipping the suite pointer, not by deleting. Storage: use a separate object-storage bucket for the apt repository; the storage budget remains an operator decision.
- **Packaging the network trees:** a licence audit per tree before packaging (the NPU venv likely holds vendor wheels with restricted redistribution: anything not redistributable becomes an opt-in fetcher); no collision with Debian's `python3` (install under `/opt/ncz` or versioned names, no Conflicts or Replaces on Debian packages); vendored inputs as source packages with checksums, `SOURCE_DATE_EPOCH` reproducible builds and an SBOM; the opt-in fetcher takes its checksum from a signed manifest on a different host than the download, is off by default on servers and uses no network unless the user runs it.
- **Bus factor:** the single-signer and GTK-owner roles are overloaded; write down a bus-factor plan (escrow, a named second person or documented handover, what stops if the signer is away).

## Storage (R2)
- R2 capacity: the lane reports that the operator said on 2026-11-20 (in the lane session) that capacity can be bought on the existing R2 account. This is a status line reported by the lane and not verified by the review lane. The amount, the purchase and the Buildkite quota are not decided or recorded; the budget is an operator decision (owner: operator). Plan for: the signed static apt repository in its own bucket with a scoped token behind our domain, the retained closure of every preview needed for upgrade hops, dated records of what each preview contained, by-hash copies, and image and payload mirrors.
- Keep a retention policy anyway (cost control and clarity): keep every package version referenced by a supported release; keep payloads for as long as an image that fetches them is downloadable (a Preview 4 server image needs its payload until that release page is retired); delete by policy, not by hand.
- Order of work: decide the budget and bucket layout, create the apt bucket with a scoped token, then build the incoming-queue and signer flow. Until the trust test passes, use staging publication only; save the test logs before production publication.

## Apt hosting: Buildkite Packages capabilities (observations from 2026-11-20)
Operator: Use Buildkite's apt registry where qualified; the R2 budget and Buildkite quota remain operator decisions.

The earlier review recorded these observations for the public Debian registry. Current service terms and limits are unverified.
- One fixed suite and codename `any`, one component `main`, architectures including amd64 and arm64, `Acquire-By-Hash: yes`, signed with `InRelease` and `Release.gpg`. The repository is served by a packagecloud-style backend (the Origin field says so).
- Channels cannot be suites. Use one registry per channel (for example `ncz` for previews today, a second registry for the stable channel), each with its own URL and signing key.
- Publishing is by API or the `bk package push` CLI with a write token or an OIDC policy, so CI can publish without holding any signing key.
- Not stated in the documentation and not yet tested: whether we can bring our own signing key (the registry signing key comes from its `gpgkey` endpoint), a `Valid-Until` field (none seen in the Release file), deleting or yanking a version, storage and transfer limits, retention, open-source plan terms.

Stable-channel qualification requires a project-controlled signing key, Valid-Until or equivalent freshness protection, withdrawal without breaking clients and written limits covering the retained package set.

Tests to run before relying on it (use a throwaway registry, never the live one): create a registry; push two versions of a test package; yank one and confirm apt behaviour; read the Release file for Valid-Until and signing key details; ask Buildkite support, in writing, about custom signing keys, retention, storage and transfer limits, and open-source terms; record the answers in the release record.

## Placement decisions (2026-11-20)

- [x] Use `img/r3-20261120` from `img/r2h-20261119` for PR5 and preserve the PR4 line. Land the fix packages, ESP refresh and roadmap in that order.
- [x] The first-boot fix (EFI entry repair, single login banner) lives on
  the image line as the packages `ncz-efi-repair` and `ncz-console-banner`.
  The hook-installed form merged on the development line is not ported: one
  implementation on the image line.
- [x] The per-hook timing, bounded prefetch and relaxed fsync work is ported
  onto the image line from the development line.
- [ ] Later: bring the development line (`main`) onto the image line.
- [ ] Later: regenerate the components registry and the allowlist rows on the
  merged image line so the platform lint passes.

## Resolved disagreements between the two earlier lists

The earlier 96-line list and the roadmap-aligned list disagreed on these points. The newer (roadmap-aligned) fact was kept in each case.

1. Phase numbering and names: the roadmap's 0, 0.5 and 1 to 6 replace the earlier measure, bake, package, hardware, network trees, retire and collapse phases (see the mapping table).
2. Signing: root and keyring keys stay offline; routine re-signing uses a delegated short-lived key. The earlier list required an offline touch token for every signature. The key lifetimes are proposals for the signer.
3. Storage: the R2 budget and the Buildkite quota are undecided operator decisions; the earlier list carried capacity figures that are removed.
4. Publication before the trust test: only a staging suite or a test package is published until the trust test passes there.
5. Hook-write build check: report-only from Phase 1 with a shrinking allowlist; blocking only when Phase 4 ends (the earlier list made it fail in Phase 1).
6. Apt storage: the apt bucket and scoped token are kept separate from payload storage.
7. Network-installed trees: a licence audit comes before packaging them; the vendor coding CLI is never redistributed and is installed by an opt-in fetcher.
8. PR5 scope: one scope (Phases 0, 0.5 and 1 plus the Phase 2 ESP refresh behind its gate); the PR5 apt claim and the image-only fallback are stated once, in Phase 2.

## Old phase mapping

| Old phase | Roadmap phase |
|---|---|
| 0: measure | 0: baseline and tooling |
| 1: bake the hooks into the image build | 1: package shared defaults; 4: switch installer path |
| 2: package the baked behaviour | 1: package shared defaults; 2: move hardware policy |
| 3: hardware conditions become boot-time units | 2: move hardware policy |
| 4: network-installed trees | 3: move delivered trees |
| 5: retire the hooks | 4: switch installer path |
| 6: collapse late.sh | 4: switch installer path; 5: qualify parity and rollback; 6: release gate |
