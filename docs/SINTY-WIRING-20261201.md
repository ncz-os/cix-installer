# Sinty kernel wiring: what Sinty OS does and what NCZ-OS does (2026-12-01)

Operator direction: base the Sinty kernel wiring on what Sinty OS actually does.

## 1. Summary

- Sinty OS builds `sinty_scheduler` and `sinty_compute` as **out-of-tree modules** from
  each project's `kmod/` directory, and ships a small root service for each
  (`sinty-schedd`, `sinty-computed`). **Both features are off by default.** The services
  are started at `graphical.target` and on D-Bus demand; a service loads its module with
  `modprobe` only when the user switches the feature on in Settings, and removes it when
  switched off. There is no `modules-load.d` entry, udev rule or modprobe option for
  either module.
- NCZ-OS carried the two modules on arm64 7.4 only, and no userspace that worked: the
  scheduler recipe had a placeholder checksum, built in the wrong directory and would
  have installed the daemon and its list at paths the upstream unit and daemon do not
  use. Nothing was in any image.
- This branch wires the **scheduler service** exactly as upstream does, on Desktop
  images whose default 7.4 kernel has the module, and nowhere else.
- amd64 7.4.0-rc5 has no Sinty modules because the patches were never in that build. A
  patch-series branch is prepared (not built).
- `sinty-computed` and MTS are not wired. Reasons and designs are in sections 8 and 9.
- Nothing here was loaded or run on real hardware.

## 2. Sources read

| Repository | Commit | Read |
|---|---|---|
| `singularityos-lab/os` | `42a78bbf3977` | `package/{sinty-scheduler,sinty-compute,mts}/`, `board/mts/`, `buildroot-config/`, `Config.in`, `rootfs-overlay/` module and udev files |
| `singularityos-lab/sinty-scheduler` | `f94210b3d2f0` | `README.md`, `build.zig`, `cmd/sinty-schedd/*.zig`, `data/*`, `kmod/*` |
| `singularityos-lab/sinty-compute` | `f0bd1e91f8c9` | `README.md`, `build.zig`, `cmd/sinty-computed/{main,state}.zig`, `data/*`, `kmod/Kbuild` |
| `singularityos-lab/singularity-shell` | `0f79657e7004` (our pin `da25158e0` checked) | `src/core/app_io_classes.vala`, `src/components/sidebar/pages/performance_page.vala` |
| `mirkobrombin/memory-tiering-standard` | `a12fdbbcbd2c` | `README.md`, `linux/README.md`, `LICENSES/README.md`, `systemd/mtsd.service`, patch stats |
| `singularityos-lab/website` | main | `src/content/docs/docs/os/system-services.md` |

There is no `sinty-schedd` repository: the daemon is `cmd/sinty-schedd` inside
`sinty-scheduler`.

## 3. What Sinty OS does

"Read" means the statement is taken from the named file. "Inferred" is marked.

### 3.1 OS build (read: `os`)

- Buildroot external tree, own init (`BR2_INIT_NONE`, the `atom` service manager reads
  the systemd unit files). Kernel `7.3.5` (`buildroot-config/singularity_defconfig`).
- `BR2_PACKAGE_SINTY_SCHEDULER=y`, `BR2_PACKAGE_SINTY_COMPUTE=y`, `BR2_PACKAGE_MTS=y`.
- `package/sinty-scheduler/sinty-scheduler.mk`: pinned to `f94210b3…`, archive sha256
  `f2f15793…5126`; `$(eval $(kernel-module))` with `MODULE_SUBDIRS = kmod` (out-of-tree
  module build against the kernel tree); daemon built with
  `zig build -Doptimize=ReleaseSafe -Dtarget=<arch>-linux-gnu -Dcpu=x86_64_v2|baseline`;
  The quoted line is the upstream recipe verbatim, but the pinned `build.zig` at
  `f94210b3…` uses `b.standardTargetOptions(.{})` and accepts no `-Dcpu` option, so the
  upstream invocation itself would fail at that revision; NCZ therefore encodes the CPU
  in the target query (`x86_64-linux-gnu.x86_64_v2` / `aarch64-linux-gnu.baseline`) and
  drops `-Dcpu` (`packaging/ncz-sinty-scheduler/build.sh`).
  Installs `/usr/libexec/sinty-schedd`, the D-Bus policy and activation file, the polkit
  file, `/usr/share/sinty-scheduler/fsync-heavy.conf`, the unit, and a
  `graphical.target.wants` symlink. Available for x86_64 and aarch64.
- `package/sinty-compute/sinty-compute.mk`: module from `kmod/`, userspace from a
  prebuilt tarball (`sinty-compute-26A131-x86_64.tar.zst`); `Config.in` depends on
  `BR2_x86_64` (**x86_64 only**).
- Kernel config: `CONFIG_MODULE_SIG_FORCE=y`, `CONFIG_BLK_CGROUP=y`, `CONFIG_PSI=y`,
  `CONFIG_F2FS_FS=y`. No `CONFIG_SINTY_*` symbol exists upstream: the modules are not
  in-tree there.
- Module loading: `rootfs-overlay/etc/modules-load.d/singularity.conf` lists `i915`,
  `iwlwifi`, `tun`, `fuse` only. No Sinty module is loaded at boot.

### 3.2 Scheduler (read: `sinty-scheduler`)

- Kernel module (`kmod/sinty_scheduler.c`, 650 lines, GPL-2.0-only): blk-mq scheduler
  named `sinty`; per-disk attributes under `/sys/block/*/queue/iosched/` (`stats`,
  `read_target_us`, `fsync_target_us`, `background_min_percent`); cgroup class table
  `/sys/kernel/sinty_scheduler/classes` (mode 0600).
- Daemon (`cmd/sinty-schedd/main.zig`), system bus name `dev.sinty.Scheduler`, object
  `/dev/sinty/Scheduler`, interface `dev.sinty.Scheduler1`: properties `Installed`,
  `Enabled`; methods `SetEnabled(b)`, `SetClasses(a{ss})`, `GetStats`, `Announce(au)`,
  `GetBackground`.
  - `Installed`: `/sys/kernel/sinty_scheduler/enable` exists (a built-in variant), or
    `/lib/modules/<release>/modules.dep` lists a file starting `sinty_scheduler.ko`.
  - State: `/var/lib/sinty-scheduler/state`, one line `enabled=0|1`. Missing file means
    disabled. Applied at daemon start.
  - `SetEnabled(true)`: `/usr/sbin/modprobe sinty_scheduler`, then every 2 s: write
    `sinty` to `queue/scheduler` of each disk that is not rotational and not named
    `loop*`, `ram*`, `zram*`, `dm-*`, `md*`, `sr*`, `fd*`, `nbd*`; set
    `max_sectors_kb` to 512 (old value remembered in memory); mark every cgroup
    directory named `init` up to four levels under `/user.slice` as `background` (the
    Sinty developer shell, dsh).
  - `SetEnabled(false)`: write `none` to each disk using `sinty`, restore
    `max_sectors_kb`, write `clear` to the class table, `modprobe -r sinty_scheduler`.
    The README says the previous scheduler is restored; the code writes `none`.
  - The daemon has no stop handler: stopping the service leaves `sinty` selected.
  - Authorization of `SetEnabled`: polkit action `dev.sinty.scheduler.manage`
    (`allow_active=yes`, others `no`). If polkit is absent, or denies and there is no
    `/run/systemd/seats`, any uid 1000-59999 is accepted. `SetClasses` is limited to
    cgroups under the caller's own `/user.slice/user-<uid>.slice/`.
  - `fsync-heavy.conf` (`/usr/share/sinty-scheduler/` plus `/etc/sinty-scheduler/`): 21
    desktop ids (browsers, chat, editors, Steam…); their `app-<id>.scope` cgroups get the
    `,fsync` flag so their synchronous writes count as background.
  - A "disk care" thread, independent of the switch, starts 60 s after launch and acts
    only if `/proc/mounts` has an f2fs mount on a `/dev/` device (the first one found):
    sets `discard_io_aware=0`, drives `gc_urgent`, trims 16 GiB chunks once a day on
    mains power, and on battery trims nothing and checks every 120 s instead of 30 s.
    It also writes an NVMe health summary to `/run/sinty-scheduler/<controller>`.
- Unit (`data/sinty-schedd.service`): `Type=dbus`, `After=dbus.service`,
  `Restart=on-failure`, `WantedBy=graphical.target`, no sandboxing options. D-Bus
  activation file with `SystemdService=sinty-schedd.service`, `User=root`.
- Licence: GPL-3.0-only (daemon, data), GPL-2.0-only (module).

### 3.3 Shell and Settings (read: `singularity-shell`)

- `AppIoClasses` reads `Installed` and `Enabled` over D-Bus at session start (this
  starts the daemon through D-Bus activation), and while enabled sends `SetClasses` on
  focus, launch and lifecycle changes: session cgroup `interactive`, focused or
  launching app `interactive`, lowered apps `background`, the rest `normal`. It does
  nothing unless the shell can manage app cgroups (`AppPause.available`).
- `PerformancePage`: group "Disk Priority" with the "Sinty Scheduler" switch, visible
  only when `Installed` is true; the switch calls `SetEnabled` with interactive
  authorization and shows read/write latency and the background limit from `GetStats`.
  A "Sinty Compute" group works the same way against `dev.sinty.Compute`.
- No GSettings key holds either setting; the daemons own the state.

### 3.4 Compute (read: `sinty-compute`)

- Module: `/dev/sinty-compute`, `/sys/kernel/sinty_compute`; bumps a range generation
  from an `mmu_notifier` when pages are discarded or replaced.
- `sinty-computed` (`dev.sinty.Compute`): state `/var/lib/sinty-compute/state`
  (`enabled`, `mode=measure|active|verify`, default disabled / measure); loads the
  module on enable, unloads on disable when no context is open; polkit action
  `dev.sinty.compute.manage`. Also `libsintycompute` and the `sinty-compute` CLI.
- Useful only to programs written against `libsintycompute`.

### 3.5 Memory Tiering Standard (read: `os/package/mts`, `os/board/mts`, MTS repository)

- Kernel: 12 patches in `os/board/mts/linux-patches` (about 2,500 added lines across
  `mm/vmscan.c`, `mm/memory.c`, `mm/rmap.c`, `mm/page_ext.c`, `include/linux/swap.h`,
  new `mm/mts.c` and `mm/mts_tier.c`, UAPI and tracepoints), with
  `CONFIG_MTS_OBSERVE=y`, `CONFIG_MTS_TIER=y`, `CONFIG_BLK_WBT=y`, `CONFIG_BLK_WBT_MQ=y`
  (`board/mts/linux-mts.fragment`). The MTS repository itself carries 10 patches against
  Linux 7.1.3.
- Userspace: prebuilt release `v0.1.2` (`mtsd`, `mtsctl`, Apache-2.0).
- `mtsd.service`: `WantedBy=graphical.target`, `After=local-fs.target`,
  `ExecStartPre=/usr/libexec/mts-prepare`, runs `/var/lib/mts/mts.conf` when present,
  else `/etc/mts/mts.conf`; `Restart=on-failure`.
- `mts-prepare`: creates a 1 GiB sparse `/var/lib/mts/cold.img`, runs
  `mtsctl calibrate /etc/mts/mts.conf cold` when the tool or config changed, stores the
  calibrated config.
- `/etc/mts/mts.conf`: `Mode=enforce`; tier `cold`, kind `persistent-local-memory`,
  provider `/var/lib/mts/cold.img`, 1 GiB, `fd-scoped`; domain `/` enforce over
  `dram,cold`. So on Sinty OS MTS is **on by default and moves pages**; its own comment
  calls this experimental.
- Licences: kernel patches GPL-2.0-only, UAPI GPL-2.0 WITH Linux-syscall-note OR MIT,
  tools Apache-2.0, unit MIT.

## 4. NCZ-OS before this branch (verified)

| Fact | Evidence |
|---|---|
| arm64 7.4.0-rc5-sky1-ncz has both modules, `CONFIG_SINTY_*=m` | O6N: `/lib/modules/7.4.0-rc5-sky1-ncz/kernel/drivers/misc/sinty_{compute,scheduler}/*.ko`, `/boot/config-…` |
| The arm64 module sources are the upstream files byte for byte | `diff` of linux-cix `5d4b53e8a1e8` / `5a423fc562fd` against upstream `kmod/` |
| amd64 7.4.0-rc5-t2-ncz has no Sinty module and no `CONFIG_SINTY_*` | a T2 test laptop: `/lib/modules`, `/boot/config-7.4.0-rc5-t2-ncz` |
| 7.3.7 kernels have none, on both arches | a T2 test laptop and O6N |
| Nothing loaded, no service installed | no `/sys/kernel/sinty_*`, no `/usr/libexec/sinty*`, no `ncz-performance`; only `/etc/ncz/performance.conf` = `scheduler=off` |
| The shipped Singularity build already has the scheduler and compute switches and the class sender | `/opt/singularity/bin/singularity-desktop` contains `dev.sinty.Scheduler`, `dev.sinty.Compute`, `Disk Priority`, `SetClasses`; shell pin `da25158e0` contains upstream `ce1ee34` and `98ba5f1`; no carried patch touches those files |
| `CONFIG_BLK_WBT=y`, `BLK_WBT_MQ=y`, `BLK_CGROUP=y`, `PSI=y`, `MMU_NOTIFIER=y` on both arches | `/boot/config-*` |
| Root filesystem is btrfs on both; schedulers today `mq-deadline` (amd64 NVMe), `none` (arm64 NVMe) | `findmnt`, `/sys/block/*/queue/scheduler` |
| polkitd 128, dbus-broker 37, systemd 262, cgroup v2 | `dpkg`, `stat` |

## 5. Gap table

D = Desktop, S = Server. "Now" is this branch.

| Piece upstream wires | NCZ before | NCZ now | Where | amd64 | arm64 | Risk |
|---|---|---|---|---|---|---|
| `sinty_scheduler` module | arm64 7.4 only, in-tree `=m` | unchanged | linux-cix `5d4b53e8a1e8`; amd64 branch prepared | missing until the kernel is rebuilt | present | Inert until selected. Out-of-tree upstream, in-tree here: same source, different packaging |
| `sinty_compute` module | arm64 7.4 only | unchanged | linux-cix `5a423fc562fd`; amd64 branch prepared | missing | present | Inert until loaded; mmu_notifier on every tracked process once enabled |
| 7.4-only rule | gate on kernel packages | plus hook and image gate | `check-sinty-kernel-modules.sh`, `check-sinty-scheduler-image.sh` | enforced | enforced | Upstream runs these on 7.3.5; our rule is stricter by policy |
| `sinty-schedd` daemon at `/usr/libexec` | recipe that could not build | built, pinned, installed | `packaging/ncz-sinty-scheduler/build.sh`, `manifests/build-inputs.tsv`, hook 91 | D: installed only when the 7.4 kernel has the module (not today). S: no | D: yes. S: no | Root daemon, no sandboxing (as upstream) |
| Unit wanted by `graphical.target`, D-Bus activation | preset `disable` | as upstream; switch `scheduler_service` | hook 91, `assets/sinty-scheduler/` | same | same | The shell activates it at login even if the unit were disabled; only a mask keeps it off |
| Module autoload | none | none, as upstream: the daemon runs `modprobe` on enable | n/a | same | same | None at boot |
| Scheduler default | n/a | **off**, as upstream | daemon state; `scheduler=off` | same | same | When switched on it changes I/O ordering on **every SSD**, caps requests at 512 KB, and "off" leaves `none`, not the previous `mq-deadline` (amd64) until reboot |
| polkit `dev.sinty.scheduler.manage` | not installed | upstream file | hook 91 | same | same | `allow_active=yes`: any user in an active local session can switch it without a password |
| D-Bus bus policy | not installed | upstream file | hook 91 | same | same | Any local user may call the service; methods check the caller themselves |
| `fsync-heavy.conf` | wrong path in old recipe | `/usr/share/sinty-scheduler/` | hook 91 | same | same | Listed apps' synchronous writes become background even when focused |
| Settings switch, focus classes | already in the shipped shell | unchanged, now has a service to talk to | Singularity payload | same | same | Depends on `AppPause.available` on our session layout: **not verified** |
| dsh cgroups marked background | n/a | daemon looks for cgroups named `init`; NCZ has none | n/a | no-op | no-op | None |
| f2fs trim / GC, battery-aware | n/a | code present in the daemon; root is btrfs, so idle | n/a | idle | idle | It acts on the **first f2fs mount it finds** 60 s after start, e.g. an f2fs USB disk already mounted then |
| `sinty-computed`, `libsintycompute`, CLI | none | **not wired** (section 8) | n/a | no | no | Root daemon plus kernel hook with no consumer in our image |
| Compute Settings group | in the shipped shell, hidden | unchanged, stays hidden | n/a | n/a | n/a | None |
| MTS kernel series, `mtsd`, `mtsctl`, `mts.conf`, `mts-prepare` | none | **not ported; design only** (section 9) | n/a | no | no | 12 patches in reclaim, fault and rmap paths; default upstream is `enforce` |
| `CONFIG_BLK_WBT=y`, `BLK_WBT_MQ=y` | already set | unchanged | kernel configs | yes | yes | None |
| `CONFIG_MODULE_SIG_FORCE` | amd64 signs, does not force; arm64 unsigned | unchanged | kernel configs | n/a | n/a | Not a Sinty requirement |

Server images: no Sinty userspace on either architecture (default kernel 7.3.x). The
"Edge" 7.4 entry on a server carries the modules where the kernel has them, with
nothing to load them.

## 6. What this branch implements

Branch `sinty-wiring-20261201` (from `59895eaa`).

| Item | Path |
|---|---|
| Hook: install and wire, or do nothing | `post-install/91-ncz-sinty-scheduler.sh` |
| Upstream data files, unmodified, and the NCZ tool | `assets/sinty-scheduler/` |
| Daemon recipe (pinned source and compiler, upstream flags, both arches) | `packaging/ncz-sinty-scheduler/build.sh` |
| Daemon builds, pinned and in the build-inputs store | `manifests/build-inputs.tsv`: amd64 `92178954…e917`, arm64 `b0345c36…bc73` |
| Staging into the image | `build/build-squashfs-layers.sh` asset list, `.gitignore` |
| Image gate | `build/check-sinty-scheduler-image.sh`; `(sinty)` section in `build/verify-installed-target.sh` |
| Tests | `build/test-ncz-sinty-scheduler.sh` |
| User documentation | `docs/PERFORMANCE-SCHEDULER.md` |
| Inventory | `docs/platform-inventory.tsv` |

### Defaults chosen

| Setting | Value | Why |
|---|---|---|
| Service (`scheduler_service`) | `enabled` | Upstream starts it at `graphical.target`. `disabled` masks the unit |
| Scheduler (`scheduler`) | `off` | Upstream default. Used only until the daemon stores a state |
| Module load at boot | none | Upstream has none |
| Files, paths, modes, polkit defaults | upstream's | Checked by sha256 in the test |
| Where installed | Desktop, default kernel 7.4.x, module present in that kernel | 7.4-only rule; a kernel without the module gets nothing |

### Hook behaviour

Writes nothing unless: architecture amd64 or arm64, variant desktop, default kernel line
7.4.x (from `KERNEL-LINES`), `sinty_scheduler` listed in that kernel's `modules.dep`,
the daemon staged and built for the target architecture. Otherwise it installs the
eight files, writes missing keys to `/etc/ncz/performance.conf`, links the unit into
`graphical.target.wants` (first run only) or masks it, and seeds
`/var/lib/sinty-scheduler/state` only for `scheduler=on` with no stored state. It never
calls `systemctl`, `modprobe` or the service.

On today's images this means: arm64 Desktop gets the service (module listing not verified in this workspace; no built kernel package); amd64 Desktop gets
nothing until its 7.4 kernel is rebuilt with the modules.

### Tests

`bash build/test-ncz-sinty-scheduler.sh`: **58 passed, 37 failed** on `59895eaa` with
only the new test file; **95 passed, 0 failed** on this branch. Cases: files and modes
on both arches, no-op (tree unchanged) on 7.3.x, 7.4 without the module, server,
unknown architecture, unstaged or wrong-architecture daemon; idempotence; a second run
keeps `scheduler_service=disabled`, a removed wants link and a stored `enabled=0`;
existing `scheduler=off` file kept; upstream data-file hashes; recipe pins;
`ncz-performance` call sequence; ten planted defects the gate must catch.

Also run: `build/lint-platform.sh` OK, `build/check-hook-registration.sh` OK,
`build/lint-hook-arch-gates.sh` OK, `build/test-build-inputs.sh` 23/0,
`build/test-build-inputs-public.sh` 9/0, `build/test-installed-target-verifier.sh`
215/0, `build/test-platform-lint.sh` 37/0.

The daemon was built twice per architecture in a Debian forky container (Zig 0.16.0,
libglib2.0-dev 2.90.1-2) with identical output each time; upstream's own
`zig build test` passes. The amd64 binary starts and exits cleanly as an unprivileged
user on the build host (it cannot own the bus name there). The arm64 binary was not
executed.

## 7. amd64 kernel plan

Cause: the staged `7.4.0-rc5-1` was built from amd64-kernel-t2
`feat/amd64-7.4-rc5-20261129` (`ff2d929`), whose series never contained 9601/9602 and
whose templates have no `CONFIG_SINTY_*`. The Sinty patches were only on the unmerged
`t2-sinty74-736-20261123`. That branch's module sources are also rewritten
copies that differ from upstream in behaviour, so they are not reused.

Prepared: amd64-kernel-t2 `sinty-amd64-20261201` (from `ff2d929`): 9601 and
9602 taken from the linux-cix commits (upstream sources byte for byte), appended to
`patches/7.4/series`, both symbols `=m` in the two templates, series test updated.
Checked without building a kernel: series lines test 49/0; the repository's
series-apply test on a pristine v7.4-rc5 15/0; both modules compile (`W=1`, no compiler
warning) with the debian template.

Steps (full detail in that branch, `docs/sinty/SINTY-AMD64-74-20261201.md`):

1. Review and merge the branch into the amd64 7.4 build line.
2. Build on an amd64 build host: `KERNEL_VERSION=7.4-rc5 KERNEL_REF=v7.4-rc5
   REQUIRE_PRERELEASE=1 CONFIG=debian PKGREL=2 bash build.sh`.
3. Check the packages: both modules listed, both `=m`, signed, vermagic
   `7.4.0-rc5-t2-ncz`.
4. Stage; here set `PKG_next_amd64=7.4.0-rc5-2`, add the ledger rows, update the amd64
   kernel manifest.
5. Gates: `check-sinty-kernel-modules.sh --arch amd64 --require-all`, T2 DKMS check,
   KVM kernel gate, then `check-sinty-scheduler-image.sh --require-wired` on the image.
6. Supervised hardware test (section 10).

Note: with the current `7.4.0-rc5-1` packages on disk,
`check-sinty-kernel-modules.sh --arch amd64 --require-all` fails, correctly.

## 8. sinty-compute: not wired

Upstream ships it for x86_64 only, off by default, with a prebuilt userspace. In our
image nothing links `libsintycompute`, so the daemon would be a root service and a
kernel hook with no user. The module stays in the 7.4 kernels (inert unless loaded),
and the Settings group stays hidden because no service answers. If a consumer appears,
the scheduler recipe and hook are the template: same build flags, files
`dev.sinty.Compute.{conf,service}`, `dev.sinty.compute.policy`,
`sinty-computed.service`, state under `/var/lib/sinty-compute`.

## 9. MTS: design only

Not ported. Reasons: the series changes anonymous-page reclaim, fault and rmap paths;
upstream's default moves pages (`enforce`); the series in `os` targets 7.3.5 and the
standalone one 7.1.3, neither our 7.4 trees; our images swap to zram
(`93-zram-swap.sh`), and how `SWP_MTS` interacts with that is unknown.

Proposed order, each step a separate decision:

1. **Measure on a stock kernel.** The MTS tools have a DAMON backend
   (`MTS_BACKEND=damon`) that needs no patches. Build `mtsctl`/`mtsd` that way and run
   the evaluation tools on one amd64 and one arm64 machine to see whether tiering to a
   file helps our workloads at all. No image change.
2. **Port for a debug kernel only.** Rebase the 12 patches from `os/board/mts` onto the
   7.4 base of one architecture, in a development flavour (KASAN, lockdep), behind
   `CONFIG_MTS_OBSERVE` / `CONFIG_MTS_TIER` default n. Gate: `mm/` builds, UAPI header
   test from the MTS repository, the kernel self-tests for reclaim and fork.
3. **Observe mode.** Ship `mtsd` with `Mode=observe` (collects labels, moves nothing),
   service disabled by default, key `memory_tiering=off|observe|enforce` in
   `/etc/ncz/performance.conf`. Never `enforce` by default.
4. **Enforce on request**, only after a soak with zram, suspend/resume and memory
   pressure, and only on the 7.4 line.

Packaging would mirror upstream: `/usr/sbin/mtsd`, `/usr/bin/mtsctl`,
`/usr/libexec/mts-prepare`, `/etc/mts/mts.conf`, `mtsd.service`, state in
`/var/lib/mts` (the cold tier file must not sit on a btrfs path with copy-on-write and
snapshots; that needs its own check). `CONFIG_BLK_WBT` is already set.

## 10. Not verified

- No module was loaded and no service was started on any NCZ machine. The laptops were
  read only.
- The scheduler on real disks: latency, throughput, behaviour with btrfs, with
  `mq-deadline` as the previous scheduler, across suspend/resume, and with NVMe plus
  SATA SSDs in one machine.
- Whether the shell's class sender is active on our session layout
  (`AppPause.available`), i.e. whether focus-aware classes reach the kernel.
- polkit behaviour of the switch in our session (interactive authorization path).
- That `dbus.service` ordering in the upstream unit is satisfied under dbus-broker on
  our images (the alias exists on the laptops; not tested with this unit).
- The arm64 daemon binary was cross-built and not executed.
- A full image build with this branch; the gate was run on fixtures, not on a built
  image.
- The amd64 kernel: no build, boot or load.

Suggested first hardware test (supervised, one arm64 Desktop machine on 7.4):
`busctl get-property dev.sinty.Scheduler /dev/sinty/Scheduler dev.sinty.Scheduler1
Installed` (expect `b true`); `sudo ncz-performance scheduler on`; check
`/sys/block/nvme0n1/queue/scheduler` shows `[sinty]`, `lsmod`, `dmesg` and kernel
taint; run a large write while timing an fsync probe; `sudo ncz-performance scheduler
off`; confirm the module is gone and the disk is on `none`; reboot and confirm the
stored state is applied.

## 11. Corrections to earlier notes

- The scheduler is off by default upstream; only the service is on.
- `sinty-schedd` attaches to SSDs only after being switched on, and re-checks every 2 s.
- Switching off selects `none`, not the previous scheduler; stopping the service does
  not detach at all.
- The Settings switch for Compute is on the Performance page in the shell we ship (the
  upstream README says Developer Options).
- Upstream's kernel is 7.3.5 and the modules are out-of-tree there; "7.4 only" and
  in-tree are NCZ choices.
- The amd64 patches on `t2-sinty74-736-20261123` are not "upstream with API
  ports": the unmodified upstream files build on v7.4-rc5.
