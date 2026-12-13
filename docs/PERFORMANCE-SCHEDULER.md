# Sinty I/O scheduler

NCZ-OS Desktop ships the Sinty scheduler service the way Sinty OS does. The
`sinty_scheduler` kernel module (a blk-mq scheduler named `sinty`) is part of the
7.4 kernel line; the `sinty-schedd` service controls it. The scheduler is **off by
default** and is switched on per machine.

Full background, the comparison with Sinty OS and the open items are in
`docs/SINTY-WIRING-20261201.md`.

On 7.3.x, `status` reports that the scheduler is unavailable and exits 3; the
wrapper does not attempt module loading. Other kernels must expose the module
for their running release. The wrapper finds that module by reading the module
tree of the running kernel (`/lib/modules/<running kernel>/modules.dep`) and by
asking whether `/sys/kernel/sinty_scheduler` exists; it does not depend on
`modinfo` at all, because a host with no kmod would otherwise be told the
scheduler is unavailable when it is not.

`on` enables and starts `sinty-schedd`; `off` stops and disables it. Stopping
the daemon restores the elevator that was active before it selected Sinty, as
described by the upstream service behavior. Packaged defaults remain OFF.

## Where it applies

| Image | Default kernel | Scheduler service |
|---|---|---|
| Desktop, default kernel 7.4.x with `sinty_scheduler` | 7.4 | installed, scheduler off |
| Desktop booted into the 7.3.x "Stable" entry | 7.3 | service runs, reports "not installed", does nothing; CLI reports unavailable (exit 3) |
| Desktop whose 7.4 kernel has no `sinty_scheduler` | 7.4 | not installed |
| Server | 7.3 | not installed |

`post-install/91-ncz-sinty-scheduler.sh` decides this at install time from the
default kernel line in `assets/kernel/KERNEL-LINES` and that kernel's module tree.
7.3.x kernels never carry the module.

The hook runs as an optional machine hook, so it is registered in
`post-install/run-all.sh` `MACHINE_HOOKS_RE`: a hook that is on the platform
hooks list but missing from that regex is dropped by the baked install and
never runs. `build/check-hook-registration.sh` and
`build/test-run-all-baked-allowlist.sh` fail on that omission.

The package recipe fetches the pinned upstream revision during package build.
Its source archive checksum is an explicit required input and the recipe exits
until that value is supplied. No upstream source is included in this checkout.
The recipe also stops, naming the missing tool, when `curl`, `sha256sum`, `tar`,
`zig`, `pkg-config`, `llvm-strip`, `cmp` or `od` is not installed: those are
needed to produce the daemon, so a missing one is reported at the start of the
build instead of surfacing later as a failure inside one of them.

## What is installed

| Path | Mode | Source |
|---|---|---|
| `/usr/libexec/sinty-schedd` | 0755 | built from sinty-scheduler `f94210b3d2f0` |
| `/usr/lib/systemd/system/sinty-schedd.service` | 0644 | upstream, unmodified |
| `/usr/share/dbus-1/system-services/dev.sinty.Scheduler.service` | 0644 | upstream, unmodified |
| `/usr/share/dbus-1/system.d/dev.sinty.Scheduler.conf` | 0644 | upstream, unmodified |
| `/usr/share/polkit-1/actions/dev.sinty.scheduler.policy` | 0644 | upstream, unmodified |
| `/usr/share/sinty-scheduler/fsync-heavy.conf` | 0644 | upstream, unmodified |
| `/usr/sbin/ncz-performance` | 0755 | NCZ |
| `/etc/ncz/performance.conf` | 0644 | NCZ |

The unit is wanted by `graphical.target` and is also started on demand over D-Bus.
Nothing loads the kernel module at boot: the service runs `modprobe sinty_scheduler`
when the scheduler is switched on and removes the module when it is switched off.

## Switching it on and off

- **Settings > Performance > Disk Priority > Sinty Scheduler.** The group is shown
  only when the running kernel has the module. A user in an active local session may
  change it (polkit action `dev.sinty.scheduler.manage`).
- **Command line:** `sudo ncz-performance scheduler on|off|status [--dry-run]`.
  It makes the same D-Bus call as the switch. On a kernel without the module it
  prints `sinty scheduler unavailable for kernel <release>` and exits 3.

When it is on, the service selects `sinty` on every non-rotational disk (not loop,
ram, zram, dm, md, optical or nbd devices), limits requests to 512 KB, marks
Sinty developer-shell (dsh) cgroups as background (NCZ-OS has none), and receives
the focused application from the desktop shell. Switching off restores scheduler `none` and the previous request
size, then unloads the module. The choice is stored in
`/var/lib/sinty-scheduler/state` and applied again at the next boot.

Stopping the service does **not** restore the previous scheduler; only switching
off does. `ncz-performance service disable` therefore switches off first.

## Configuration: `/etc/ncz/performance.conf`

| Key | Values | Default | Meaning |
|---|---|---|---|
| `scheduler_service` | `enabled`, `disabled` | `enabled` | `disabled` masks `sinty-schedd.service`: no service, no Settings switch |
| `scheduler` | `off`, `on` | `off` | state used at first boot, before any state is stored |

Choices are written to `/etc/ncz/performance.conf`, one `key=value` row per
setting. That file is SHARED: other NCZ components are expected to add their
own keys to it. A writer therefore changes only its own key and leaves every
other row, and every comment, in place.

`post-install/lib/ncz-performance-conf.sh` is the one writer. The install hook
(`post-install/91-ncz-sinty-scheduler.sh`) sources it from `post-install/lib/`
and installs the same file at `/usr/lib/ncz/ncz-performance-conf.sh`; the
`ncz-performance` wrapper sources it from there. Both sides of the package
boundary therefore write the file the same way, and neither truncates it.

Change `scheduler_service` with `sudo ncz-performance service enable|disable`
(it updates the key and the unit together). An image builder can write either key
before the hook runs. A later run of the hook (upgrade, repair) keeps every key
already present, a wants link the administrator removed, and the stored state.

Applications that flush far more often than needed are listed, one desktop id per
line, in `/usr/share/sinty-scheduler/fsync-heavy.conf`; add local ones in
`/etc/sinty-scheduler/fsync-heavy.conf`.

## Building the daemon

`packaging/ncz-sinty-scheduler/build.sh --arch amd64|arm64` builds the pinned
source (archive checksum verified) with Zig 0.16.0 and upstream's flags, and writes
`assets/sinty-scheduler/sinty-schedd`. The header of that script has the container
command; both architectures build on an amd64 host. Byte-reproducibility is not verified
in this workspace (no Zig toolchain, no pinned glib/libc). Publish a new build with
`build/stage-build-inputs.sh --arch <arch> --only assets/sinty-scheduler --publish`
and commit `manifests/build-inputs.tsv`.

## Gates

- `build/test-ncz-sinty-scheduler.sh`: hook, tool, recipe pins and gate behaviour.
- `build/check-sinty-scheduler-image.sh --root <unpacked root> --arch <arch>`: the
  service is complete where it belongs and absent elsewhere; `--require-wired`
  for a Desktop image whose 7.4 kernel must carry the module.
- `build/verify-installed-target.sh`, section `(sinty)`: the same rule on an
  installed image.
- `build/check-sinty-kernel-modules.sh`: module present on 7.4 kernel packages,
  absent on 7.3.x.

## Before enabling it widely

The scheduler changes I/O ordering on every solid-state disk of the machine. It has
not been run on NCZ hardware yet. Measure with the service off and on (interactive
latency, throughput, fsync-heavy workloads; upstream `tests/gate.sh` runs the same
comparison in a VM) on one amd64 and one arm64 machine before changing the default.
