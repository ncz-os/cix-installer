# NCLAWZERO → NCZ Rename Survey (cix-installer)

Request 2026-11-22:
*fix any mentions of nclawzero in the code and change to NCZ, it is in the
installer and may be in other places.*


## Classification scheme

| Class | Meaning | Action |
|---|---|---|
| **A** | Prose, comments, docs, branding strings, log messages, test names | Rename to `NCZ` / `NCZ-OS` |
| **B** | Runtime paths + unit names on installed systems | Rename producer + consumer together; add backward-compat symlink (`/etc/ncz` real, `/etc/nclawzero` → symlink) |
| **C** | URLs (`gitlab.com/nclawzero/<repo>`) | Change to `ncz-os` ONLY if `curl -sI` returns 200 for the new URL |
| **D** | External identity | Do NOT change; list under DEFERRED |

## Action summary by class

### Class B — runtime paths and units (renamed + compat)

| File | Token (before → after) | Notes |
|---|---|---|
| `post-install/46-ncz-cli.sh` | `/etc/nclawzero/*` → `/etc/ncz/*`; `/var/lib/nclawzero/*` → `/var/lib/ncz/*` | Embedded compat functions (`ncz_compat_merge`, `ncz_migrate_compat_dir`, `ncz_compat_paths`) run on every install/upgrade |
| `assets/ncz-cli.sh` | same paths; `nclawzero-load-agent-images` → `ncz-load-agent-images` (script + unit) | Added `ncz compat-paths` subcommand (also wired into `/usr/local/bin/ncz` via `post-install/46-ncz-cli.sh` `main()`); legacy unit name kept working via a SYMLINK alias `nclawzero-load-agent-images.service` → `ncz-load-agent-images.service` (a `[Unit]`-only stub is refused by systemd: no `ExecStart=`) |
| `assets/ncz-compat-paths.sh` | NEW — contract copy of the migration logic | Mirrored in the 46-ncz-cli embed; source-only (not staged) |
| `assets/agent-stack/*.container` | `EnvironmentFile=/etc/nclawzero/agent-env` → `/etc/ncz/agent-env`; `After=nclawzero-load-agent-images.service` → `ncz-load-agent-images.service`; `group nclawzero` → `ncz` | 5 container files |
| `assets/agent-stack/agent-env.sample` | `/etc/nclawzero/agent-env` → `/etc/ncz/agent-env` | — |
| `assets/agent-images/README.md` | `/var/lib/nclawzero/agent-images` → `/var/lib/ncz/agent-images`; `nclawzero-load-agent-images.service` → `ncz-load-agent-images.service` | — |
| `preseed/late.sh` | debconf namespace `nclawzero/install-progress`, `nclawzero/install-step`, `nclawzero/remove-media`, `nclawzero/remove-media-gpu` → `ncz/*` (20 refs, producer + `db_*` consumers in the same file) | — |
| `build/test-firstboot-gpu.sh` | `nclawzero/remove-media-gpu` → `ncz/remove-media-gpu` (consumer of the new template) | — |
| `build/test-progress-bar-drive.sh` | `nclawzero/remove-media` → `ncz/remove-media` (consumer) | — |
| `post-install/35-ssh.sh` | `/etc/ssh/sshd_config.d/10-nclawzero.conf` → `10-ncz.conf` | — |
| `post-install/37-ntp-hostname.sh` | `/etc/systemd/timesyncd.conf.d/10-nclawzero.conf` → `10-ncz.conf` | — |
| `post-install/33-network.sh` | unit example `nclawzero-load-agent-images` → `ncz-load-agent-images` | comment only |
| `build/test-timesync-retry.sh` | `SERVER_CONF=.../10-nclawzero.conf` → `10-ncz.conf` | — |
| `tools/hook-idempotence-check.py` | `"35-ssh": "etc/ssh/sshd_config.d/10-nclawzero.conf"` → `10-ncz.conf` | — |
| `tools/image-tree-allowlist.txt` | same sshd drop-in row | — |
| `tools/tests/test_image_tree_manifest.py` | same row + test name `test_nclawzero_sshd_allowlist_entry` → `test_ncz_sshd_allowlist_entry` | — |
| `build/build-ota-image.sh` + `post-install/90-ota-channel.sh.disabled` | container label `dev.nclawzero.repo.squashfs.sha256` → `dev.ncz.repo.squashfs.sha256`; `dev.nclawzero.repo.suite` → `dev.ncz.repo.suite` | Producer (`build-ota-image.sh`) and consumer (`90-ota-channel.sh.disabled`) changed together; tree grep confirms no remaining old labels |

**Backward-compat contract** (tested by `build/test-ncz-compat-paths.sh`):
- `/etc/ncz` and `/var/lib/ncz` are the REAL directories.
- `/etc/nclawzero` and `/var/lib/nclawzero` are RELATIVE symlinks to them.
- Upgrade with a real legacy dir: contents merged file-by-file into the real
  dir (missing entries copied — including subdirectories that do not exist
  in the destination yet — existing entries never overwritten), then the
  legacy dir is removed and replaced by the symlink.
- No data loss: any legacy entry that conflicts with an existing destination
  entry (and so cannot be merged) is preserved by moving the whole legacy
  tree aside to `<oldpath>.pre-ncz-rename` instead of deleting it.
- Dangling symlinks and symlink sources inside the legacy tree are preserved
  as symlinks (`cp -P`), never dereferenced or dropped.
- A wrong-target directory symlink is repaired WITHOUT merging its target's
  contents into the real dir (`[ -d ] && [ ! -L ]` guard).
- Idempotent; wrong/broken symlinks repaired.
- Old systemd unit name kept working via a SYMLINK alias
  (`nclawzero-load-agent-images.service` → `ncz-load-agent-images.service`).
  A `[Unit]`-only stub unit is invalid: systemd refuses a `.service` with no
  `ExecStart=`/`ExecStop=`/`SuccessAction=`.

### Class A — prose / comments / docs / branding (renamed)

| File | Examples |
|---|---|
| `README.md`, `README.zh-CN.md` | `/etc/nclawzero/` path refs; "NCZ Installer" branding |
| `post-install/46-ncz-cli.sh`, `assets/ncz-cli.sh` | comments, error messages, `NCZ_RELEASE_LABEL`-style strings |
| `assets/agent-stack/*.container` | `# NCZ defaults:`, `# NCZ agents run rootless`, `# NCZ project policy` |
| `assets/agent-images/README.md`, `docs/NCZ-AGENT-STACK.md` | path refs + prose |
| `preseed/late.sh` | `NCZ post-install complete - finalizing...`, `NCZ — apt resilience`, `Pin: release o=NCZ` |
| `preseed/sshd-watcher.sh` | `NCZ install-time DNS`, `Pin: release o=NCZ`, `NCZ pin installed` |
| `preseed/extract-rootfs.sh` | `localhost.localdomain\|debian\|ubuntu\|ncz` regex |
| `build/iso/patch-debootstrap-stub.py` | same regex |
| `build/gen-branding-assets.py` | `NCZ brand asset farm`, `WORDMARK: 'NCZ-OS'` |
| `build/test-apt-separation.sh` | `mk_repo "$CD" NCZ forky` (deb origin field) |
| `build/test-apt-sources-hook-container.sh` | `Origin: NCZ` |
| `build/test-stage-accel-overlays-pahole.sh` | sandbox build dir kept as `cixmini-nclawzero-linux` (matches Yocto `MULTIMACH_TARGET_SYS`; see fix-round note below); toolchain triple `aarch64-nclawzero-linux` unchanged |
| `build/release-kernel.sh`, `build/stage-kernel.sh` | kernel workdir kept as `tmp/work/cixmini-nclawzero-linux/...` (derived from Yocto `DISTRO`; see fix-round note below) |
| `build/stage-canonical-assets.sh` | `ncz-installer-cixmini-*.iso` ISO name |
| `build/kvm-install-gate-gpt.sh` | grep pattern `NCZ post-install complete` (matches renamed late.sh message) |
| `build/70-bootloader.sh` | EFI label `-L "NCZ-OS" -l` (matches build/test-efi-boot-label.sh expectation) |
| `build/testdata/preview4-refind-refresh.sh` | new-label `_ncz_efi_label="NCZ-OS"`; the legacy NVRAM cleanup string `_ncz_efi_old_label` stays `"nclawzero (rEFInd)"` — it matches pre-2026-10-26 NVRAM rows, a historical fact (see fix-round note). The fixture is byte-pinned: its sha256 `a1a471eb1e55857c79559e63ba71401ad4702bdc054cd7f979cc83e9a20048a8` is listed in `packaging/ncz-boot-refresh/pr4.sha256` for `/usr/local/sbin/ncz-refind-refresh` (revision `ceae9800ad0e`), and `test_adoption_keeps_edited_files` asserts that pin. Even comment-only edits break the adoption test, so rename sweeps must leave its bytes untouched; the historical-label rationale lives here, not in the fixture |
| `build/logs/2026-08-21-resume-beacon-kvm-gate.log` | build path refs |
| `build/test-installer-screens.sh` | `ncz/*` template-form comment |
| `docs/GPU-INSTALL-PROGRESS.md`, `docs/HOOK-PACKAGING-PLAN.md`, `docs/platform-inventory.tsv` | path/unit refs + new inventory rows |
| `build/test-ncz-cli-install-{mnemos-deps,zeroclaw,zoder}.sh` | path references in assertions/comments |

### Class C — URLs (verified with `curl -sI`)

| URL | Status (2026-11-22) | Action |
|---|---|---|
| `https://gitlab.com/nclawzero/cix-installer` → `https://gitlab.com/ncz-os/cix-installer` | **HTTP 200** | Changed in `post-install/50-brand.sh` (SUPPORT_URL, BUG_REPORT_URL), `post-install/88-noe-umd-venv.sh` (Documentation), `build/gen-branding-assets.py` (User-Agent) |
| `https://gitlab.com/nclawzero/meta.git` (Yocto layer) | Layer dir is `meta-nclawzero` and must match the Yocto artifact | Left unchanged; see DEFERRED (Class D) |

Note: `gitlab.com/nclawzero/cix-installer` returns HTTP 302 (redirect); the
canonical repo now lives at `gitlab.com/ncz-os/cix-installer` (HTTP 200).

### Class D — DEFERRED (do NOT change; operator action)

| Item | Files | One-line reason |
|---|---|---|
| `nczero@nclawzero.dev` (mailbox) | `build/build-kernel-debs.sh` (`MAINT=`), `tools/nightly/ncz-singularity-sync.sh` (`user.email=`) | External identity: git/deb maintainer mailbox |
| `nclawzero.dev` (domain) | (same as above via mailbox) | External identity: primary domain |
| `nclawzero.lan` (domain) | `preseed/preseed.cfg` (`d-i netcfg/get_domain`) | External identity: installer network-config domain |
| `ncz.lan` (search domain) | `preseed/sshd-watcher.sh` (2×) | Renamed from `nclawzero.lan` placeholder to lowercase `ncz.lan`; still an operator-managed DNS domain |
| `aarch64-nclawzero-linux-gcc` (toolchain triple) | `build/stage-accel-overlays.sh` (3×), `build/logs/2026-08-21-resume-beacon-{bitbake,kvm-gate-boot}.log`, `kernel-source/.../config-7.3.0-rc7-sky1-ncz.as-built` (1×), `assets/kernel/{test-73rc3,r304,r274,r273,r272,r264}*/config-*.as-built` (6×) | Must match `meta-nclawzero` Yocto layer artifact |
| `DISTRO ?= "nclawzero"` | `build/yocto/local.conf.in` | Must match Yocto DISTRO name |
| `meta-nclawzero` (layer name) | `build/yocto-layers.conf` (URL is `ncz-os/meta.git`; layer dir/name is `meta-nclawzero`) | Must match the Yocto layer directory |
| `perlowja/nclawzero-demo` (GitHub repo) | `assets/agent-stack/zeroclaw.container` | External identity: GitHub demo repo |
| Compat symlink code + test | `post-install/46-ncz-cli.sh`, `assets/ncz-cli.sh`, `assets/ncz-compat-paths.sh`, `build/test-ncz-compat-paths.sh` | Required backward-compat implementation (class B) |

## Other repositories that still contain `nclawzero`

Hit counts were read by SSH `grep -ril nclawzero` against the bare
repositories in the build store on 2026-11-22.

| Repo | Hits (files) | Note |
|---|---|---|
| `meta-nclawzero.git` | 23 | The Yocto layer itself (`meta-nclawzero/`) — must keep the name |
| `fleet-config.git` | 5 | — |
| `nclawzero-debs.git` | 4 | The Debian package tree — out of scope (packaging/) |
| `meta-cix.git` | 2 | — |
| `fleet-ops.git` | 3 | Task brief notes ~42 code uses; file-level count is 3 |
| `ncz-tools.git` | 3 | — |
| `pi-gen.git` | 2 | — |
| `graeae-hive.git` | 1 | — |
| `nclawzero-web.git` | 1 | — |
| `ncz-screensavers.git` | 0 (not found) | — |

## Final tree grep

After this change, `grep -ril nclawzero .` (case-insensitive, excluding
`.git`, `.buildkite`, and binary kernel assets) returns ONLY the DEFERRED
list above, the compat symlink code/test, the Yocto-derived kernel workdir
paths (`cixmini-nclawzero-linux`), and the historical rEFInd NVRAM label
(`nclawzero (rEFInd)`).

## Fix round (review of head 7cdd3fc9f3da → REQUEST_CHANGES)

An independent review returned 10 findings. Each was verified against the
actual source (and reproduced where possible) before fixing. All 10 were
confirmed real; none were disproved. Fixes:

1. **CRITICAL — migration data loss.** `ncz_compat_merge` skipped every
   subdirectory absent from the destination (`continue` when `$dst/$name`
   did not exist), then `ncz_migrate_compat_dir` ran `rm -rf "$oldpath"`,
   permanently deleting the unmigrated subtrees. Fixed: missing destination
   subdirectories are now created (`mkdir -p`) and merged recursively.
   Reproduced on the old code (Case 2 failed); the rewritten
   `build/test-ncz-compat-paths.sh` fails on the old code and passes on the
   fix.
2. **Wrong-target directory symlink merged.** `[ -d "$oldpath" ]` follows
   symlinks, so a wrong-target dir symlink entered the real-dir merge branch
   and copied unrelated contents into the real dir. Fixed with
   `[ -d "$oldpath" ] && [ ! -L "$oldpath" ]`. Reproduced (a `leak.txt` from
   the wrong target landed in `/etc/ncz` on the old code).
3. **`ncz compat-paths` unwired in `/usr/local/bin/ncz`.** Only the agent
   helper (`assets/ncz-cli.sh`) had the arm; the installed CLI `main()` in
   `post-install/46-ncz-cli.sh` did not. Fixed: added a root-checked
   `compat-paths)` arm to `main()`, embedded the compat functions in the
   installed-CLI heredoc, and documented it in `ncz help`.
4. **Invalid systemd alias unit.** The `[Unit]`-only
   `nclawzero-load-agent-images.service` stub has no `ExecStart=`; systemd
   refuses it (`systemd-analyze verify` → "Service has no ExecStart=,
   ExecStop=, or SuccessAction=. Refusing."). Replaced with a symlink alias
   `ln -sfn ncz-load-agent-images.service ...` (verify → exit 0).
5. **Yocto kernel workdir rename broke discovery.** `DISTRO ?= "nclawzero"`
   is intentionally unchanged, so `MULTIMACH_TARGET_SYS` stays
   `cixmini-nclawzero-linux`. Reverted `WORKROOT`/`W` (and the sandbox test +
   historical build log) to `cixmini-nclawzero-linux`.
6. **Weak test assertions.** Case 5b ran `bash -c "true"` instead of checking
   the exit status; "not lost" only checked `[ -L ]`; Case 6 checked the
   agent helper instead of the installed CLI. Rewritten to assert real exit
   status, real data preservation, and the installed-CLI dispatch.
7. **Stale config drop-ins on upgrade.** Renaming `10-nclawzero.conf` →
   `10-ncz.conf` left the old file behind (sshd first-match-wins shadows the
   new one). Added `rm -f` of the legacy sshd and timesyncd drop-ins.
8. **Character-wise relative-symlink fallback.** The non-`realpath` fallback
   stripped the common prefix by character (`etc/nc`), building `../z`
   (resolves to `/z`). Rewritten component-wise; the three copies are now
   byte-identical (parity asserted by the test). Reproduced (`../z`).
9. **Legacy NVRAM label renamed.** `_ncz_efi_old_label` was changed to
   `"NCZ-OS (rEFInd)"`, but it must match pre-2026-10-26 rows created under
   `"nclawzero (rEFInd)"`. Restored the historical string.
10. **Dangling symlinks dropped.** `[ -e "$entry" ] || continue` dereferences
    symlinks, dropping dangling ones before `cp -P`. Fixed with
    `[ -e "$entry" ] || [ -L "$entry" ] || continue`. Reproduced (a dangling
    link was dropped on the old code).

No-data-loss guarantee: conflicting legacy entries that cannot be merged are
preserved by moving the legacy tree to `<oldpath>.pre-ncz-rename` rather than
deleting it. Backward compatibility and no data loss are covered by
`build/test-ncz-compat-paths.sh` (real nested directories, existing
destination files never overwritten, dangling symlinks, symlink sources).

## Fix round 2 (review of head b837303d2db8 → REQUEST_CHANGES, 5 findings)

Each finding was verified against the actual source (and reproduced where
possible) before fixing. All 5 were confirmed real; none were disproved.
One nuance: finding 1(2) claims `systemctl disable <path>` is rejected — on
systemd 259 (this build host) it warns ("Can't execute disable on the unit
file path. Proceeding with the unit name.") and converts; older systemd
rejects paths outright. Either way the call is invalid usage, so it was
fixed to pass the unit NAME.

1. **HIGH — stale-unit removal without replacement + path-form disable.**
   `post-install/46-ncz-cli.sh` removed the real
   `nclawzero-load-agent-images.service` without installing the canonical
   loader/unit/alias, breaking active quadlets that still carry
   `Requires=nclawzero-load-agent-images.service` (verified in
   `origin/img/r3-20261120:assets/agent-stack/*.container`). Fixed: a shared
   `ncz_install_agent_loader()` (byte-identical in the hook and in
   `assets/ncz-cli.sh`, called by `agent_bootstrap()`) installs
   `/usr/local/sbin/ncz-load-agent-images`,
   `/etc/systemd/system/ncz-load-agent-images.service` and the
   `nclawzero-load-agent-images.service` SYMLINK alias. The cleanup block
   now disables by UNIT NAME, installs the replacement (alias symlink
   replaces the stale real file), and `daemon-reload`s. A healthy alias is
   left untouched; a host where an earlier rename build deleted the real
   unit but left the pre-rename loader script gets the missing canonical
   unit repaired. `NCZ_SBIN_DIR`/`NCZ_UNIT_DIR` override install roots for
   sandbox tests.
2. **HIGH — migration loses directory ownership and modes.**
   `ncz_compat_merge` used `mkdir -p` for missing destination subdirs and
   `ncz_migrate_compat_dir` used bare `install -d` for the real dir
   (root:root 0755). Reproduced in a rootless user namespace:
   `openclaw-home 0700 1000:1000` became `0755 0:0`; non-root run widened
   0700 dirs to 0775. Fixed in ALL FOUR copies (contract
   `assets/ncz-compat-paths.sh`, hook embed, installed-CLI heredoc,
   `assets/ncz-cli.sh`): missing subdirs are copied with `cp -a` (mode,
   owner, timestamps preserved); a freshly created real dir inherits the
   legacy dir's mode+owner via `chmod`/`chown --reference`; existing
   destination dirs are merged into but never re-attributed. The false
   comment claiming `chgrp` runs inside the migration was corrected: the
   migration preserves ownership VERBATIM (including the legacy
   `nclawzero` group — no access lost); `ncz agent install` re-chgrps (to the system group `_ncz`; never `ncz`, the installer's default login name)
   `/etc/ncz/agent-env` to `ncz`.
3. **MEDIUM — case 12 tested an inline duplicate.** Rewritten to EXTRACT
   and execute the real `ncz_install_agent_loader()` + cleanup block from
   the hook; the `systemctl` stub now rejects path arguments and malformed
   calls; three scenarios (stale real unit replaced, healthy alias left
   intact, missing canonical unit repaired) plus source guards asserting
   disable-by-name.
4. **MEDIUM — case 5e never reached the collision loop.** It created
   `nclawzero2` instead of recreating `nclawzero`. Rewritten: the SAME
   legacy path is recreated twice after conflicts, so backups land at
   `.pre-ncz-rename`, `.pre-ncz-rename.1`, `.pre-ncz-rename.2` with all
   generations intact.
5. **MEDIUM — case 9 non-root check used the host's real `id -u`.** Added
   a non-root `id` shim (echoes 1000 for `-u`), mirroring the root shim, so
   the case passes whether the suite runs as root or non-root.

New coverage: case 13 stats mode AND uid:gid before/after migration
(0700/0750 dirs, 0640 files, nested dirs, fresh real dir inheriting the
legacy top-level attrs, existing destination dirs never re-attributed);
under a root runner the openclaw-home tree is first chowned to 1000:1000
so ownership preservation across a uid change is proven. Case 10 now also
asserts byte-parity of the shared loader function between hook and agent
helper. `build/test-ncz-compat-paths.sh` is wired into the Makefile test
target. Suite runs green as non-root AND as root (rootless user namespace):
88 passed, 0 failed in both.

Review-driven follow-up (non-author structured review verdict
on the round-2 commit): the generated unit's `ExecStart` was hardcoded to
`/usr/local/sbin/ncz-load-agent-images` while the script install root is
overridable via `NCZ_SBIN_DIR` — a sandbox install would produce a unit
pointing at a script that is not there. Fixed: the unit heredoc now expands
`${sbin}` so `ExecStart` always references the installed script (both
copies, parity kept). Case 12 now asserts `ExecStart` equals the sandbox
script path AND the script is executable; proven to FAIL on a deliberately
hardcoded-ExecStart variant and PASS on the fix.

## Fix round 3 (case 13b: existing-destination attribute preservation)

The round-2 review accepted the ownership/mode fixes but asked for an
explicit, dedicated test that an EXISTING destination directory is merged
into yet NEVER re-attributed. Added **case 13b** to
`build/test-ncz-compat-paths.sh`: it pre-creates the destination top dir
(0710) and two subdirs (0700, 0750), stats mode+uid:gid BEFORE, runs the
real extracted migration, and asserts they are unchanged AFTER — plus a
two-way content merge (legacy-only AND dest-only files both survive). Under
a root runner the existing destination dirs are first chowned to
1000:1000 so any re-own from the legacy side is visible in the stat.

Writing case 13b surfaced a REAL latent defect the earlier tests missed:
`ncz_migrate_compat_dir()` called `install -d "$newdir"` unconditionally.
`install -d` resets the mode of an EXISTING leaf directory to 0755
(reproduced on uutils coreutils 0.10.0: a 0710 dir became 0755), so on an
upgraded host where `/etc/ncz` already existed with a restricted mode the
migration widened it before merging — even though the `newdir_existed`
guard correctly skipped the explicit `chmod/chown --reference`. Case 13b's
top-dir assertion FAILED on the pre-fix code (90 passed, 1 failed) and
PASSES after the fix. Fixed in all four byte-identical copies: create the
real dir with `install -d` ONLY when it does not already exist; a
pre-existing real dir (or symlink-to-dir) is never touched. Suite now
91 passed, 0 failed as non-root AND as root (rootless user namespace).
