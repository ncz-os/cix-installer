# Advanced partitioning

`ncz/partition` defaults to `guided`. The guided installer path remains the
existing whole-disk chooser and dynamic recipe. Setting `ncz/partition=advanced`
on the kernel command line, or selecting Advanced in the method dialog, sets
partman to its standard manual method.

## Control flow

The `partman/early_command` helper reads the selected method before invoking
the guided disk chooser. In Advanced mode it records the install medium's
parent disk, selects `partman-auto/method=manual`, raises debconf priority to
`high`, and leaves partman's write confirmation questions unseen. Partman
therefore displays its own partition review and requires the operator to
confirm writing changes. The ordinary `partman/late_command` mechanism is not
used: it is not run by the pinned partman implementation.

After partman mounts `/target`, the installer invokes its NCZ debootstrap stub
before the target image is extracted. In Advanced mode the stub runs
`partition-layout-gate.sh` before writing into `/target`; failure stops the
install. On success, it restores debconf priority to `critical`, preserving
the clean finish-install reboot behavior. A layout failure aborts and does not
start image extraction or package installation.

## Layout and safety rules

- `/target` must be mounted from ext4 or btrfs.
- UEFI and arm64 installs require a vfat ESP mounted at `/target/boot/efi`.
- When the rescue component is enabled, an ext4 partition labelled
  `NCZRESCUE` with at least 4096 MB must exist.
- The install medium's parent disk must be resolved before Advanced starts;
  the layout gate rejects a target layout that mounts a partition from it.
- The operator must accept partman's own write review before d-i proceeds.
  A failed layout check aborts before the stub modifies the target filesystem.
- Advanced mode preserves existing partitions only as directed by the
  operator. rEFInd can detect other bootloaders; preserving or resizing their
  partitions is the operator's responsibility. No automatic resize is added.

## Alternatives considered

Changing the global installer priority to `high` for the whole install is
rejected because finish-install returns to the d-i menu instead of rebooting.
`partman/late_command` is rejected because the pinned partman implementation
does not execute it. Forcing manual-partition questions at critical priority
would depend on question-specific priorities and would not provide a complete
interactive partitioner. The selected approach scopes `high` to partman and
restores `critical` at the debootstrap boundary.

## Validation status

The amd64 KVM walk and the equivalent arm64 and Sky1 METAL behavior have not
been proven by this change. The KVM UI harness must be run with an installer
image containing this payload to prove the Advanced walk, partman's write
review, the layout gate, and the critical-priority finish. On arm64, the ESP
mount is required by the gate but has not been observed in a boot. Sky1 METAL
has no efivars, so its firmware-specific ESP mount at `/boot/efi` also remains
unproven. Do not treat syntax or unit checks as a substitute for those boots.
