# Installer timing

## Earlier measurements and expected savings

These measurements predate the PR5 move of several hooks into packages.
They came from an arm64 server install on a 12-CPU, 49 GB board using USB
install media and a btrfs target on NVMe.

| Stage | Observed time |
|---|---:|
| Installer boot to done | ~14.5 min |
| Boot and setup | ~1.5 min |
| Payload download (network-bound) | ~2.2 min |
| Base unpack and package install | ~1.0 min |
| `preseed/late.sh` | ~9.7 min |
| 60 post-install hooks, summed | ~8.8 min |
| Before the first hook, from log timestamps | 154 s |
| `25-cix-proprietary` | 68 s |
| `40-claude-code` | 58 s |
| `10-our-kernel` | 32 s |
| `82-mali-gpu` | 32 s |
| Most hooks | 6–18 s each |

The 154 s previously attributed to `05-time-sync` preceded the first hook.
The hook reported that the clock already looked sane and skipped correction.
The preamble and hook figures came from different log measurements and exceed
the reported late.sh total when added. Use the per-phase epochs to reconcile
them on the next run.

All savings below are estimates, not measurements of these changes on O6N.

| Change | Expected savings (estimates) |
|---|---|
| Per-phase and per-hook timing | None. Records where time is spent. |
| Hard-link disposable online assets | Seconds to tens of seconds if same-filesystem writes are a substantial share of staging. Copies from removable media and offline repository setup still run. |
| Prefetch the Claude Code npm tarball | Up to the part of hook 40's 58 s spent fetching that archive. npm still installs the package and resolves its dependencies. |
| Use dpkg unsafe I/O during install | Seconds to tens of seconds, depending on package writes and the final flush. |

On the build host, the BusyBox harness staged a 128 MiB fixture in about 35 ms
by copying and 3 ms by hard-linking. This is a host filesystem measurement.
Code inspection identifies the online asset overlay as the avoidable duplicate
write on server. Media copies, asset traversal and offline apt setup can also
contribute to the preamble. Their relative cost on O6N is still unmeasured.

Set `ncz_unsafe_io=0` on the installer kernel command line or set the preseed
entry to `d-i ncz_unsafe_io string 0` to keep normal dpkg fsync behavior during
installation. Before the bootloader hook, the installer removes its dpkg
configuration and runs `sync`; late cleanup also runs a final `sync`. If an
install is interrupted, redo the install.

Claude prefetch caps each download at 180 seconds. The SHA-512 value comes
from the same registry metadata as the tarball, with the same trust as npm
install.

## O6N before and after

1. Build a baseline image with the timing instrumentation and the original
   payload copy, synchronous npm install and dpkg settings. Build the
   candidate image with the install-speed changes. Use the same PR5 image
   line and payload versions for both.
2. For each of server and desktop, repeat clean installs with each image on
   the same O6N, USB media, NVMe and btrfs layout. Keep component selection
   and network conditions the same. Record installer boot-to-done wall time
   and label every run with the variant and image revision.
3. After each run, collect `/var/log/cix-install/timing.tsv` and
   `/var/log/cix-installer-late.log` from the target. Save the baseline and
   candidate logs separately before reimaging the target.
4. Compare rows by `phase_or_hook` and occurrence if a hook runs more than
   once. Report the before and after duration and
   return code for `media-payload`, `media-assets`, `online-payload`,
   `offline-repo`, `05-time-sync.sh`, `40-claude-code.sh` and
   `late-total`. Use the first hook's start epoch minus the first preamble
   start epoch for time before hooks. Read `post-install` and `late-total`
   as elapsed intervals. Their rows already include the enclosed work.
   `late-total` ends just before the final `sync`. The wall clock comparison
   includes that flush. Compare medians across repeated runs and retain individual logs for
   failures or clock corrections.
5. Verify the installed asset inventory and representative hashes, the
   Claude version and hook log, and the absence of
   `/etc/dpkg/dpkg.cfg.d/ncz-install-unsafe-io` after reboot. Run one opt-out
   install and confirm the file is absent during hooks as well.
