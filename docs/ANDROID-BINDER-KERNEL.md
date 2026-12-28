# Android binder in NCZ kernels (porting note)

Every NCZ kernel, amd64 and arm64, must have binder, binderfs and the devices
`binder,hwbinder,vndbinder` (Waydroid needs them).

| Kernel | Driver | Options |
|---|---|---|
| up to 7.3 | C | `ANDROID_BINDER_IPC`, `ANDROID_BINDERFS` |
| 7.4 and later | Rust only | `RUST`, `ANDROID_BINDER_IPC_RUST` (binderfs is part of the driver; there is no separate symbol) |

## Where the options come from

- amd64: `build.sh` in amd64-kernel-t2 picks the driver from the source tree and
  fails the build without it (`scripts/t2-binder.sh`, `docs/ANDROID-BINDER.md`).
- arm64: the line config fragment in linux-cix
  (`arch/arm64/configs/sky1-ncz-r316.config` for 7.4). Keep the binder block
  when porting to a new release.

`build/kvm-kernel-gate.sh` rejects any kernel config without them.

## Build host requirements (Rust driver)

- `rustc`, `rust-src`, `bindgen` and libclang; `make rustavailable` must pass.
- pahole 1.24 or later, to keep BTF together with Rust.
- `GENDWARFKSYMS` when `MODVERSIONS` is on (the Sky1 kernel). Modules built
  against the headers package then run `scripts/gendwarfksyms`, so check a DKMS
  build against the installed headers after every port.

## Android networking (netd)

Every NCZ kernel also needs `INET_DIAG` with `INET_DIAG_DESTROY` (Android boot
stalls without it) and the netfilter and traffic-control options of the AOSP
`android-base.config`. In linux-cix they are in the same line fragment as the
binder block; the gate checks the core of them.
