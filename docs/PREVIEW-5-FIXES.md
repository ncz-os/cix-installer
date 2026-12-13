# Preview 5 fix packaging

`ncz-boot-fixes` is the single fix payload. `ncz-fixes` is a compatibility
package with an exact dependency on it. The arm64 `ncz-usb-recovery`
transition preserves the dependency used by `cixmini-boot`. The fix payload
declares Breaks and Replaces for USB recovery before 1.4 and for the old
console banner and EFI packages. The recorded USB 1.3 archive placed its
unit and helper in legacy paths. The cixmini boot builder owns separate
bootloader and kernel-hook paths.

Both base image builds configure the payload before sealing the image.
Installing it on an existing system leaves its services and static defaults
inactive until `/usr/lib/ncz-boot-fixes/activate` is run. That command sets
`/etc/ncz/enable-fixes`, adopts known legacy files, and links packaged
defaults into `/etc`. It reloads the running systemd manager and udev rules
without starting repair services. The next boot runs eligible services
through the shipped vendor wants links. `/etc/ncz/no-auto-fixes` blocks
adoption, activation and future starts of the fix services.

The legacy tables record hashes of known file contents and symlink targets.
Other variants stay in place and their paths are recorded under
`/var/lib/ncz/`. Edited units in `/etc/systemd/system` keep precedence.

Linking the defaults into `/etc` happens on every activated install, so a
path under `/etc` that points into `/usr/share/ncz-boot-fixes/defaults/` is
the package default and not evidence that an option was selected. The
recovery container is the case that matters:
`/etc/systemd/nspawn/ncz-recovery.nspawn` is such a link in every install,
while the management-container option is what installs the failsafe console
and the container payload. Checks that read the installed target therefore
judge that one path on its own terms — the link is neither a "selected" nor
an "not selected" signal — and still require it to resolve to a real file
when the option was ticked. `docs/REMOTE-ACCESS.md` describes the tier.

`ncz-apt-policy` maintains the origin pin and owns the source selector and
policy library. APT can install or upgrade it independently of the fixes.

Preview versions use a zero-padded suffix such as `1.0.1~preview05`.
Changed bytes require a version bump. The builder checks the published
index and any same-version artifact already in the output directory. A
successful build removes earlier versions of that package from its output.
Offline tests point the gate at a local index.

Build desktop and server images on both architectures to check package
closure and baked configuration. Use Preview 4 VMs to verify kernel upgrades
through APT and boot entry behavior. Use a Sky1 board for EFI writes, rescue
boot, USB enumeration, splash, greeter handoff, and backlight.

The udev-settle dependency was removed only from `ncz-recovery-netparent`,
the boot splash, and performance mode. Three greeter predecessors retain
udev-settle ordering.

- `cix-detect-display.service` runs before greetd and needs settled DRM
  coldplug to identify the connected card before the compositor starts.
- `ncz-usb2-rescan.service` recovers the Sky1 keyboard before greetd and
  needs settled USB enumeration to identify controllers that failed to
  enumerate input devices.
- `ncz-console-font-autosize.service` runs before greetd on all
  architectures while the console is in text mode. It needs settled coldplug
  for the framebuffer to report the negotiated display mode.

## PR5 hardware gate (human supervised)

- On amd64 hardware, confirm the boot splash, which no longer waits for
  udev settle, detects the DRM connector in time and does not treat the
  machine as headless.
