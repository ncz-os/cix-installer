# STATIC-GATES — the pre-build static gate runner

`build/static-gates.sh` runs every static check the image build performs from
stage 03 (`refresh-substrate` / preflight) onward that can run against the
repository tree alone. It needs **no build, no container, and no network**.
Each check prints one `PASS` / `FAIL` / `SKIP` line; the runner never stops at
the first failure and exits non-zero when any check fails.

## What it checks

| Check | Source in the build | What it catches |
|---|---|---|
| `ncz-packages.tsv-shape` | provenance-predict (`build/check-inputs-provenance.sh`); logic from `build/test-ncz-packages-columns.sh` | ledger rows with 6 instead of 7 columns; malformed (non-64-hex) sha256 |
| `gen-base-pin-fresh` | preflight + provenance-inputs (`build/gen-base-pin.sh --check`) | `manifests/determinism.pin` stale after a manifest or pin change |
| `pin-coherence` | preflight (`build/check-pin-coherence.sh`) | snapshot drift across `release.conf` / `base.pin` / `forky-snapshot.tsv`; sid-exception rows at the wrong snapshot; rootfs rows not built at the pin; kernel-revision drift (`mainline.release` vs `kernel-manifest.json` vs the ledger); tracked debs without a ledger row |
| `kernel-default-policy(arch)` | installer-image stage 09 (`build/verify-kernel-default-policy.sh`) | `assets/kernel/KERNEL-LINES` contract violations: wrong defaults, missing recovery line, PENDING pins in strict mode |
| `kernel-lifecycle(arch)` | `build/check-kernel-lifecycle.py --strict` | retired / too-old / unpromoted kernel pins; drifted `default-kernel.json` / amd64 line manifests / sky1 manifest |
| `kernel-manifest-strict` | kernel-deb build (`build/kernel-manifest.py check --strict`) | NPU vermagic mismatch; accelerator built into the kernel config; live-asset sha drift vs `assets/kernel-manifest.json` (needs the kernel assets on disk; warns on a fresh clone) |
| `kernel-manifest-shape` | direct JSON check | `kernel_debs` empty or missing (a regenerated manifest must keep the staged pins); arm64 variant hashes null |
| `installer-kernel-gate(amd64)` | installer-image stage 09 (`build/build-installer-image.sh`) | `assets/kernel/amd64-stable-manifest.json` missing `identity.vmlinuz_sha256` or `required_source.t2_cyclops_patch` |
| `installer-kernel-gate(arm64)` | installer-image stage 09 | the `INSTALLER_LINE` Sky1 pointer (`sky1-installer` / `sky1-stable` / `mainline` / `r*-<kver>-*`) missing its `Image-cixmini.bin` (SKIP when nothing is staged) |
| `lint-platform` | stage 09 (`build/lint-platform.sh`) | tracked files without a `docs/platform-inventory.tsv` row; stale rows; hooks missing the `NCZ-PLATFORM-GUARD` block; COMMON hooks with platform tokens; generated hook lists out of date |
| `hook-registration` | `make test` (`build/check-hook-registration.sh`) | a `post-install/NN-*.sh` hook not registered in `run-all.sh` `MACHINE_HOOKS_RE` |
| `hooks-lists-current` | `build/gen-hooks-lists.sh --check` | `post-install/hooks.list.<platform>` files not current vs the inventory |
| `amd64-manifest-pool` | stage 09 (`build/check-amd64-manifest.sh`) | the staged `assets/kernel/amd64-{stable,next}` pool debs do not match the ledger / `KERNEL-LINES` (SKIP when nothing is staged; `--fast` skips the re-hash) |
| `payload-deb(arch)` | provenance-inputs (`build/check-singularity-shaders.sh`, `build/check-payload-ships-patches.sh`) | the staged `assets/cix-debs/ncz-singularity-desktop_*<arch>.deb` missing `opt/singularity/bin/labwc`, carrying an unpatched SceneFX shader, missing the `loginui_field_label` patch symbol, or missing `singularity-boot-splash` (SKIP with a clear reason when no deb is on this host) |
| `substrate-pin(arch)` | preflight (`build/check-substrate-pin.sh`) | missing `manifests/base.pin` row; `release.conf` snapshot ≠ derived snapshot; coverage < required (SKIP only when the failure is purely "substrate is Nd old" — that needs `build/refresh-substrate.sh`, a network/pipeline action) |
| `screensaver-version-floor` | `build/screensavers-version.env` | `NCZ_SCREENSAVERS_MIN_VERSION` missing or empty |
| `ncz-fixes-version-floor` | `build/components.py check` | `manifests/components.tsv` registry shape violations and `version_floor` invariants for the ncz-fixes / staged-deb rows |

## What it cannot do

* **Build or stage anything.** It reads the tree. Staged kernel debs, payload
  debs and Sky1 kernel assets that are not on this host produce a `SKIP` with
  the reason, never a silent pass.
* **Run the mandatory gate suites.** The build's `static-gates` *stage*
  (`build/test-amd64-cuda-gates.sh`, `build/test-no-lan-urls.sh`, etc.) is run
  by `build/build-image.sh`; this script is the pre-build ledger/pin/lint
  runner that complements it.
* **Refresh the substrate.** When `manifests/base.pin` is older than
  `NCZ_SUBSTRATE_MAX_AGE_DAYS` (default 8) the check is a `SKIP` telling you to
  run `build/refresh-substrate.sh --arch <a>`; the runner does not do that.
* **Rebuild the deterministic packages.** Use `build/refresh-ncz-ledger.sh`
  for that (see below).
* **Check the live snapshot index.** Provenance against `snapshot.debian.org`
  needs network and is left to the build's provenance stages.

## How to run it before a push

```bash
# from the repository root (works on any host; nothing is downloaded)
build/static-gates.sh                      # both arches
build/static-gates.sh --arch arm64         # one arch
build/static-gates.sh --fast               # skip the amd64 pool deb re-hash
build/static-gates.sh --root /path/to/repo # run against another checkout
```

Every `FAIL` line names the check and the failing file/line. Fix the tree,
rerun until only `PASS` and `SKIP` lines remain, then push.

## The ledger refresh tool

`build/refresh-ncz-ledger.sh` rebuilds the deterministic packages this tree
produces (`build/build-ncz-fixes-debs.sh` default set, `build/ncz-boot-refresh`
for both arches, and the patched `debootstrap-udeb` when its pinned snapshot
source is reachable), compares each sha256 with `manifests/ncz-packages.tsv`,
and with `--apply` rewrites **only** the sha256 field of rows whose
`(name, version, arch)` already exist — never adding rows, never touching any
other column, and appending only a dated reason to that row's note. It refuses
`--apply` when `build/lib/deb-version-gate.sh` says the version is already
published with different bytes (that is a version-bump problem, not a ledger
problem). Default is report-only.
