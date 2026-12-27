# Installed rEFInd ESP refresh

`ncz-boot-refresh` owns the writer, its event helper and the EFI fallback binary.
The installer installs `ncz-boot-install` at finalization, after the root and
optional rescue partition are ready. On an installed system the boot, kernel
and initramfs packages queue one named dpkg trigger. The trigger returns the
writer's exit status to dpkg. The package contains no apt Post-Invoke hook.
A transaction unrelated to boot does not queue an ESP refresh.
The image build selects the local boot refresh and boot fixes packages by version.
The arm64 kernel packages use the cixmini transition package.

On arm64, `cixmini-boot` 1.9 retires the package's old writer. The matching headers
postinst queues without awaiting the trigger after its DKMS and initramfs
steps. This lets dpkg configure the dependent image before the refresh.
The image postinst queues and awaits the trigger. The dracut and
update-initramfs file triggers also queue without waiting. The image package contains a SHA-256 record for its versioned
kernel file. On amd64 the existing Linux packages run the Debian kernel hooks.
The writer checks their dpkg checksum and then uses SHA-256 for the staged
copies and final comparisons. The existing amd64 packages supply MD5 as the
independent package checksum. The first arm64 adoption can use the Preview 4
ESP kernel as a comparison baseline if the installed package supplies no
checksum. A new arm64 kernel upgrade uses the image package's SHA-256 record.

The tool reads the two-line contract from `assets/kernel/KERNEL-LINES`
(installed at `/usr/share/ncz-boot-refresh/KERNEL-LINES`, overridable with
`NCZ_KERNEL_LINES_FILE`). The flavour is the first line of `/etc/ncz/flavour`
(desktop when absent). The default entry follows the flavour default: desktop
boots the `next` line and offers the stable line as an extra `Stable` entry;
server boots `stable` and offers the next line as an extra `Edge` entry. An
image without the contract kernel keeps the highest installed release of its
current default's series (or the highest installed release) as its
default, sorting Linux release candidates before the corresponding final
release. It uses dpkg's installed file records and the versioned images and
initramfs files under `/boot`. It does not read kernel version sidecars. A
package event maps to one line by KVER: an event for the extra line refreshes
only that line's staged pair and entry and leaves the default in place.
Rescue and recovery entries keep their payloads byte-for-byte across every
refresh. It checks for missing DKMS modules
already deployed on the machine or registered for automatic DKMS builds before staging. Sky1's matching headers
postinst also fails on a required rebuild or initramfs error. On amd64 the
Debian kernel and DKMS hooks are responsible for the build and initramfs;
the writer checks the installed status for the target release.

On arm64 the cixmini package record pins the kernel as shipped. An in-place
same-KVER upgrade replaces the `/boot` bytes; the writer adopts the new bytes
through a durable expectation ledger (`ncz-boot-refresh.kernels` beside the
dpkg records) measured against the last published baseline
(`ncz-boot-refresh.published`). A byte change after an adopted-but-unpublished
upgrade is a corrupted package file and fails the hash gate before any menu
change.

If `/boot/vmlinuz` is missing or is a versioned symlink for an earlier
release, the writer installs a symlink to the verified package file. A
mismatching regular file fails the refresh. Before and after publishing the
menu, the expected SHA-256 must match the default kernel on the ESP and
`/boot/vmlinuz`. The same-release case uses the newly packaged bytes and
gets a distinct ESP path whenever the kernel or initramfs bytes change.

Previous kernel keeps the outgoing default pair, including an initramfs-only
change. A new install with only one pair uses that pair for Previous and Rescue.
If a second verified installed pair outside the two contract lines is available
at setup, the writer uses that pair for Previous and Rescue. The first installed
pair is a rescue baseline until a supervised boot confirms it. Later refreshes
copy existing Rescue and Rescue Partition stanzas verbatim and keep their payloads. A
Rescue entry on another release moves to the recovery kernel. The Rescue Partition entry
stays on the release recorded in the partition's readiness marker, whose modules it
holds; see [kernel upgrades](KERNEL-UPGRADE-PATH.md). On
setup the writer finds the optional partition by the `NCZRESCUE` label on the
ESP disk. Complete operator-staged rescue pairs are carried forward.
Top-level directives are preserved from the entire active menu, including an
existing `spoof_osx_version 10.9` after the entries.

When EFI variables are available, the tool registers the fallback loader in
firmware if needed. It removes a stale NCZ-OS entry only after confirming a
correct entry in BootOrder and finding that the old partition is absent.
It leaves BootCurrent, BootNext and entries with other labels alone.

Run `/usr/lib/ncz/boot-refresh --dry-run` on a configured machine to see the
plan without publishing it. The writer reports the kernel, hash and number
of writes to stderr and the journal. `/etc/ncz/no-auto-fixes` turns off
automatic refreshes on installed systems. After running dracut directly,
run `/usr/lib/ncz/boot-refresh` to publish the rebuilt files.

## Names

Use `ncz-boot-refresh` for the package and dpkg trigger and
`/usr/lib/ncz/boot-refresh` for the writer. Apply the same names in
`docs/HOOK-PACKAGING-PLAN.md` when that document is on the branch.

Bump the Debian
version in `packaging/ncz-boot-refresh/version` whenever either package changes. Keep the fixed build timestamp
for reproducibility.

## Trial boot and Secure Boot

The recovery procedure is to select Previous kernel or Rescue from the
rEFInd menu. Selection is manual and there is no boot counting or one-shot
kernel trial. With working EFI variables, an operator can use firmware
BootNext for an independently registered rescue loader. MS-R1 uses
`efi=noruntime` and cannot write NVRAM from Linux.

Secure Boot and MOK enrollment are unsupported. The shipped boot chain has
no supported signing and enrollment workflow.

## Preview 4 adoption

The path, SHA-256 and representative Git revision for each collected variant
are listed in
[pr4.sha256](../packaging/ncz-boot-refresh/pr4.sha256). The
[history script](../packaging/ncz-boot-refresh/history.py) enumerates the local
Preview 4 image refs, their relevant history since November 1 and the task base.
It extracts the installed heredoc bytes and expands the apt hook's wrapper
paths. The table includes the installed helpers, generated apt and kernel
hooks, the old initrd sync units and both rEFInd generators.

Package configuration removes only listed byte matches. The cixmini package
preinst saves edited former package files before dpkg unpacks the new version
and restores them at their original paths if dpkg removed them. Edited paths
are recorded in `/var/lib/ncz/esp-refresh-drift`. An edited legacy hook can
still run independently and needs operator review. Adoption should be checked
against the files found on the supervised Preview 4 images.

An ESP with a monolithic `refind.conf` needs a supervised migration.
The package reports this before writing to the ESP. An apt transaction
that needs to refresh such an ESP cannot complete automatically. Migration
needs an independent, verified boot path before replacing the sole firmware
configuration. This includes systems without EFI variable writes.

## Power loss

Fresh setup installs the fallback loader and slot A before publishing the
once-written `EFI/BOOT/refind.conf`. The pointer contains two includes in
order, `ncz/a/menu.conf` and `ncz/b/menu.conf`, relative to the loader.
On refresh the tool stages and flushes new payloads under SHA-256-tagged
paths. It stages and flushes the new menu before renaming it into the vacant
slot. A stale A slot can be removed while B is intact. The writer flushes and
verifies the new name before removing the outgoing slot and flushing again.
Both menus may be visible after interruption. Each menu contains a complete
default and recovery set, and the slot-qualified default titles distinguish
same-release updates. The writer uses B as its restart baseline when both
slots exist. After a completed refresh the vacant slot contains a comment-only file.
The writer stages and flushes this file before renaming it to the vacant name.
A cut between unlink and rename can leave the name absent until the next
completed refresh. The other slot remains bootable.
Before checking free space, the writer reclaims stale staging files and
generations outside the references of both slots and the protected set. An incomplete
unreferenced payload from an interrupted write is staged again and published
to a vacant name.

After `sync -f` the writer reads the staged files with `O_DIRECT` and verifies
SHA-256. It verifies the tagged kernel and initramfs references before
publication and reads the published menu with `O_DIRECT`. This skips the
Linux page cache. Controller and drive caches still depend on the storage
stack honoring flushes. An ESP that cannot perform direct reads fails
verification.

`build/test-esp-power-loss.py` kills the writer before audited ESP operations
on a workspace filesystem. It models torn copies, lost unsynced data with
dirents retained, rollback to the last sync and loss of a rename-overwrite
target. It checks both switch directions on each architecture fixture and
tests recovery on a repeat run. The model does not emulate FAT sectors,
controller caches or firmware. A blank ESP has no existing loader to recover
until setup finishes. A retained ESP pair does not retain a module tree that
apt overwrote on the root filesystem.

A dpkg fixture using a workspace administration root reached the refresh
with the image still unpacked before the header queue change. With the
new queue it reached the refresh after configuring the image. The fixture
used stand-ins for DKMS and initramfs and ran scripts outside a chroot.

## Release gates

- O_DIRECT reads on a real vfat mount
- firmware parsing of both includes
- real dpkg trigger ordering on arm64 with DKMS and initramfs
- loop-mounted FAT fault injection

## Supervised checks

Rebuild both image flavors from the new packages and refresh the reviewed
kernel and image manifests from the real build outputs. Test fresh install
and a Preview 4 apt transaction on an arm64 Sky1 board and an amd64 UEFI VM or
board. Check dpkg trigger ordering with actual dracut and DKMS, an unrelated
apt transaction, menu appearance, both kernel entries, Rescue, the installed
EFI entry and boot from the firmware fallback. Verify board-specific initial
command lines and cut power on a real VFAT ESP across the rename and flush
boundaries. Check that enough space is available for both generations and
the largest initramfs expected on each image.

## Graphical menu (1.1.7)

The installed menu is graphical on both architectures. `refresh` copies the package's `icons/` and `themes/cygnus/` trees to
`EFI/BOOT` (next to `refind.conf`, rEFInd's SelfDir), writes `use_graphics_for linux,grub` and `resolution max` into the menu
preamble (replacing any `textonly` or pinned `resolution W H`; a T2 Mac's GOP offers a single mode, so a pinned pair breaks), and
the pointer `refind.conf` includes `themes/cygnus/theme.conf` last so the theme's banner lines win. An installed system with
the older, unthemed pointer is upgraded in place by the next refresh; a pointer that is neither form is still refused as a
legacy configuration. Without rEFInd's `icons/` directory rEFInd silently forces text mode ("Icons directory doesn't exist;
setting textonly = TRUE!"), which is what the first hardware install showed (2026-11-24). `verify-installed-target.sh`
(menu-gfx) asserts all of it on the installed ESP.

## Entry icons (1.1.8)

Every generated NCZ `menuentry` names the branded icon on purpose. Before
1.1.8 no entry carried an `icon` line, so rEFInd guessed the OS from the
loader path and drew the stock set (`icons/os_linux.png`, the penguin) even
though the branded `themes/cygnus/os_ncz.png` was already on the ESP
(operator report, 2026-11-25, a T2 test laptop build `57466bb5`, ncz-boot-refresh
1.1.7).

The value is `/EFI/BOOT/themes/cygnus/os_ncz.png` on the installed system and
in the installer ESP: absolute from the ESP root, which is the form rEFInd's
`icon` keyword accepts both as an absolute path and as a path relative to its
SelfDir. The relative form is not usable here because the same `refind.conf`
is read from `EFI/BOOT/` and from the `EFI/REFIND/` fallback while the theme
tree is staged only under `EFI/BOOT/`. The icon lives inside the theme tree so
the ESP holds exactly one branded icon file.

Default `[A]`/`[B]`, the extra kernel line, Previous kernel, Console, Rescue,
Rescue Partition and each `RESCUE <suffix>` entry all use that one icon. This
is deliberate: neither `assets/refind/cygnus/` nor the package ships distinct
Rescue, Rescue Partition or Console art, and a consistent NCZ mark on every
entry beats rEFInd guessing a stock OS icon. If distinct art is added later,
the choice is a per-entry `icon` value, not a second file name convention.

The icon is only named when it is staged on the ESP (`self.icon()` in
`refresh`); an entry never points at a missing file, because rEFInd would fall
back to the stock icon anyway. `build/lib/refind-icon-gate.sh` checks a
generated `menu.conf` and an ESP listing: every enabled entry needs exactly
one absolute `icon` line, the file must be on the ESP, and it must not be a
stock `os_*.png`. `verify-installed-target.sh` (menu-icon) runs it on the installed ESP, and
`build/test-esp-refresh.py` and `build/iso/tests/test_refind_esp_theme.py`
hold the positive and negative cases (a menuentry without `icon`, a stock
`os_linux.png`, or a file absent from the ESP all fail).
