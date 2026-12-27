# Remote access and recovery — what is enabled, and how to turn it off

NCZ-OS is built for **home users, hobbyists and lab benches** — single-board
machines on a home LAN behind a router. The defaults are set for that: several
remote-access paths are enabled, including **telnet**, so that a board you have
just broken is still reachable.

On a home network behind NAT, telnet is a convenience rather than a meaningful
exposure, and we treat it as such. **In an enterprise, on a shared network, on
a VPS, or on anything with a routable address, turn it off.** This page says
exactly what is enabled, why, and how to disable each part.

---

> **Installer without a USB drive.** NCZ-OS installs from a USB drive only. If
> the installer finds no USB installation drive it stops on a screen that says
> so; the installer diagnostics console (Alt-F3, and SSH/telnet when the network
> is up) stays available there, and **S** opens a local shell; its login is in
> [RECOVERY-LOGINS.md](RECOVERY-LOGINS.md). See the README section
> *Troubleshooting the install*.

## What is enabled by default

The `ncz-recovery` container is installed only when the **ncz-recovery
management container** option is ticked in the installer's optional-components
screen, the failsafe console only when its own box is ticked; the rescue partition only when the **NCZRESCUE
partition** option is ticked. OpenSSH and telnetd are on every install.

| Service | Port | Auth | Notes |
|---|---|---|---|
| **OpenSSH** | 22 | password, or a key **you** install | `PermitRootLogin yes`, `PasswordAuthentication yes`; no vendor key installed |
| **telnetd** | 23 | password | via `openbsd-inetd`, runs as root, **plaintext** |
| **ncz-failsafe** | 2323 | published break-glass default (set in `post-install/37-failsafe-access.sh`), **change it** | static busybox telnetd → root recovery shell |
| **ncz-recovery** container | 22 *(its own IP)* | published break-glass default (set in `build/build-mgmt-rootfs.sh`), **change it** | `systemd-nspawn`, MACVLAN — appears as a **separate host** on your LAN |

### The nspawn entry is present on every install (and that is not a selection)

The `ncz-boot-fixes` package ships a *default* machine file for the recovery
container and links it into `/etc` when it is activated
(`/etc/systemd/nspawn/ncz-recovery.nspawn` →
`/usr/share/ncz-boot-fixes/defaults/systemd/nspawn/ncz-recovery.nspawn`). The
package is on every image, so **that symlink exists on every install**,
including the ones where the management-container option was left unticked.

The link is the package's default, not the selection. What the option actually
installs is the rest of the tier: the failsafe console on :2323
(`/opt/ncz-failsafe`, `ncz-failsafe.service`) and the container payload itself
(the `ncz-recovery` machine tree under `/var/lib/machines/`, prepared by
`ncz-recovery-init.service`). The packaged units gate all of it on the
recorded selection (`/usr/lib/ncz/ncz-recovery-selected` reads
`/etc/cix-installer/COMPONENTS`), so an install without the option simply
never starts the container.

The installed-target verifier (`build/verify-installed-target.sh`) follows the
same rule: for `/etc/systemd/nspawn/ncz-recovery.nspawn` it treats the
package-default symlink as "not a signal" in either direction, and only a
real entry (a regular file, or a link to something else) counts as the
selection. With the option ticked the entry must still resolve to a real
file, so a missing or dangling entry still fails the gate. The other two
recovery paths (`ncz-failsafe.service`, `/opt/ncz-failsafe/bin/busybox`) are
only installed by the option, so for those the plain presence check is the
right one.

### About the default logins

The installer diagnostics login and the rescue partition login are listed,
with how to connect, change and reset them, in
[RECOVERY-LOGINS.md](RECOVERY-LOGINS.md).

The failsafe console and the recovery container ship with **published
break-glass defaults** — the values are in the source files named in the
table, on purpose. The installer diagnostics account and the rescue partition
make the same choice: a home-hobbyist image
that cannot be recovered is worse than one with a known break-glass credential
on a LAN with no public route.

Change them on any network you do not control. If you build your own image,
two variables set a different one:

- `NCZ_FAILSAFE_PASS` is read by `post-install/37-failsafe-access.sh` when the
  hook runs: a passphrase, or `random` for a unique value per install. With
  `random` the generated value is written to `/etc/ncz/failsafe-password`
  (0600) and printed in the install log. The image build (`make image`) does
  not forward this variable on its own, so set it in the environment the
  post-install hooks run in.
- `NCZ_MGMT_PASS` is read by `build/build-mgmt-rootfs.sh` when the recovery
  container rootfs is built: a passphrase, or `random` for a unique value per
  build.

```bash
NCZ_MGMT_PASS='<your passphrase>' bash build/build-mgmt-rootfs.sh   # recovery container
```

On an installed system, change the recovery container's password with `passwd`
inside the container. The failsafe console's passphrase is stored in
`/etc/ncz/failsafe-password`; if you do not need the console, disable it as
shown below.

### No vendor SSH keys

The image installs **no SSH public key of ours** — not for root, not for the
account you create, not in the recovery container, not in the installer, not
in the rescue partition. Nobody but you can log in with a key. Every
`authorized_keys` file starts absent; out of the box, SSH logins use the
passwords set at install time.

To log in with your own key, copy it from the machine you connect from:

```bash
ssh-copy-id you@<the-machine-ip>          # your account
ssh-copy-id root@<the-machine-ip>         # root, if you want key login there too
```

or append your public key to `~/.ssh/authorized_keys` (directory `0700`,
file `0600`) by hand. For the recovery container, add it to
`/root/.ssh/authorized_keys` inside the container.

### What each one actually is

- **Telnet is unencrypted.** Credentials and session content cross the wire in
  cleartext, so anyone who can observe your traffic can read them. On a home
  LAN that means someone already inside your network; that is the risk you are
  accepting, and for most home setups it is a small one.
- **`ncz-failsafe` on :2323 is a root shell.** It exists to survive a system
  broken badly enough that SSH will not start, so it deliberately depends on
  almost nothing.
- **The recovery container takes its own DHCP lease.** With `MACVLAN` it is a
  second machine on your network, with its own IP and its own SSH daemon, and
  it runs `PrivateUsers=no` so there is no user-namespace isolation from the
  host. Worth knowing if you are counting devices on your LAN.

**Rule of thumb:** home LAN behind a router — fine, leave it. Anything an
employer, a customer, or the public internet can reach — disable it.

## Why it ships this way

These boards are frequently headless, and several models have **no usable
serial console** — on Sky1, `ttyAMA2` is the board's port, and it is neither
present on every model nor reachable on every chassis. A kernel or driver
change that breaks the display or the network stack can otherwise leave a
machine with no way in at all, and this distribution changes kernels and GPU
drivers often.

Telnet and the failsafe console are the lockout path of last resort: they
depend on almost nothing, so they keep working when the things SSH needs are
broken. For a hobbyist with one board on a desk and no serial adapter, that is
the difference between a five-minute fix and a reflash.

It is an availability decision for home and lab hardware. It is not a security
posture, and we do not pretend otherwise.

---

## Changing installed access

Use the installed root-only control. Choices are stored in
`/etc/ncz/remote-access.conf` and setup hooks preserve them across reruns.

```sh
sudo ncz-remote-access telnet off
sudo ncz-remote-access ssh off
sudo ncz-remote-access failsafe off
sudo ncz-remote-access status
```

Each service accepts `on`, `off`, or `status`; `--dry-run` previews changes.
SSH refuses to disable itself from an SSH session unless `--force` is supplied.
Turning off both SSH and telnet leaves access through the local console, the
optional :2323 failsafe, or the recovery container. The failsafe console is
the break-glass path; turning it off removes that lockout recovery.

### Choosing at install time

The **optional components** screen has one box each for SSH (port 22,
encrypted), telnet (port 23) and the failsafe console (port 2323). There is no
separate remote access screen.

| Box | Desktop | Server |
|---|---|---|
| SSH | ticked | ticked |
| Telnet | ticked | ticked |
| Failsafe console | ticked | not ticked |

Telnet and the failsafe console send passwords as plain text: untick them on
shared or untrusted networks. Ticking the failsafe console installs it, with or
without the recovery container. Unticking it leaves it out even when the
container is ticked. A box is not shown when the kernel command line already
decides it.

For each of the three, the first value that is set wins:

1. the kernel command line (`ncz_ssh=`, `ncz_telnet=`, `ncz_failsafe=`)
2. the answer on the screen
3. a d-i preseed value (`d-i ncz_ssh string off`, and so on); `off` also makes
   the box start unticked
4. on

An unattended `ncz_components=` list shows no screen and never changes these
settings; the failsafe console then comes with `mgmt-container` or with
`ncz_failsafe=on` on the kernel command line.

The result is written to `/etc/ncz/remote-access.conf` (`ssh=`, `telnet=`,
`failsafe=`, each `on` or `off`) and the setup hooks honor it. A missing file
or any value other than `on`/`off` means on. The rescue partition is a
recovery tool and keeps its own telnet console regardless of this setting.

### One switch for the live installer (`ncz_remote_access`)

The per-service choice above is about the **installed system**. A separate,
single toggle governs remote access **while the installer itself is running**:
SSH into the live installer, the diagnostic telnet, and the diag http pull port.
It defaults to **on** (the previous behaviour, LAN-only). Turn it off to install
with no remote listener — local console and serial diagnostics only:

| Set it by | How |
|---|---|
| Boot parameter | `ncz_remote_access=off` (or `on`) on the kernel command line |
| Preseed | `d-i ncz_remote_access string off` |

Synonyms `0/1`, `no/yes`, `false/true`, `disable/enable`, `disabled/enabled` are
accepted; the last valid token on the cmdline wins. Precedence is kernel
cmdline > d-i preseed > on, resolved identically by
the diag console (`preseed/diag-console.sh`), the sshd watcher
(`preseed/sshd-watcher.sh`) and `preseed/late.sh` (one shared parser, drift-checked
by `build/test-installer-remote-toggle.sh`). An explicit setting is recorded once and
re-read on every respawn tick, so a setting recorded later in the flow takes effect
without a reboot, and an **off** choice stops any listener another stage started.

The same setting forces the installed system's **SSH** off in
`/etc/ncz/remote-access.conf`; an explicit `ncz_ssh=` on the cmdline still wins
over the toggle. The installed system's telnet and failsafe console keep their
own per-service choice (above). The toggle only ever removes listeners — it
never weakens the LAN-only binding.

## Other access choices

### Everything at once

```bash
sudo systemctl disable --now openbsd-inetd telnetd.socket ncz-failsafe.service \
                              systemd-nspawn@ncz-recovery.service
sudo systemctl mask telnetd.socket ncz-failsafe.service \
                    systemd-nspawn@ncz-recovery.service
```

`telnetd.socket` is in that list because telnet on :23 ships two ways. If
`inetutils-telnetd` / `openbsd-inetd` were unavailable at install time, the
installer falls back to a busybox `telnetd.socket` unit instead
(`post-install/36-telemetry.sh`). Disabling only `openbsd-inetd` on such an
image leaves a plaintext root telnet running. Do not trust either command to
have worked -- confirm with the `ss` check at the end of this page, which is
the authoritative test.

Then harden SSH (see below). Verify with the checks at the end of this page.

### The recovery container

```bash
sudo systemctl disable --now systemd-nspawn@ncz-recovery.service
sudo systemctl mask systemd-nspawn@ncz-recovery.service
```

To remove it entirely and free the disk it occupies:

```bash
sudo machinectl remove ncz-recovery
```

### Harden SSH

The defaults permit root login and password authentication. To require keys
and forbid direct root login:

```bash
sudo tee /etc/ssh/sshd_config.d/99-harden.conf >/dev/null <<'EOF'
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF
sudo systemctl restart ssh
```

> **Install your SSH key first and confirm it works in a second session.**
> Applying this with no working key is exactly the lockout these recovery
> paths exist for — and you may have just disabled them.

---

## Verifying

```bash
# Nothing should be listening on 23 or 2323
sudo ss -tlnp | grep -E ':(23|2323)\b' || echo "telnet paths closed"

# The recovery container should be gone from the machine list
machinectl list

# Confirm the SSH policy actually in effect
sudo sshd -T | grep -iE '^(permitrootlogin|passwordauthentication)'
```

Check from **another machine** as well — a service can be bound to an
interface you did not expect:

```bash
nmap -p 22,23,2323 <the-machine-ip>
```

---

## If you lock yourself out anyway

That is what the rescue partition is for, and it is independent of everything
above. Select **NCZRESCUE** from the boot menu: it carries a full toolset and
is validated as a release gate on every build. Mount the root filesystem from
there and undo whatever went wrong.

The rescue system offers telnet on 23, OpenSSH on 22 and dropbear on 2222,
all with its own root password (the published break-glass default in
`build/build-rescue-rootfs.sh`; change it after first use), plus the local and
serial consoles. Like the installed system it trusts **no vendor SSH key**.

**Rescue networking is DHCP only.** At boot it asks for a DHCP lease on every
wired port that has a link. There is no static or fallback address of ours:
if no DHCP server answers, the rescue system gets no routable IPv4 address,
and you use the local screen and keyboard or the serial console instead. (The
stock DHCP client, `dhcpcd`, may still self-assign a `169.254.x.x` link-local
address, and the kernel always adds an IPv6 link-local address, plus an IPv6
address if your router advertises one.) Find its
address in your router's DHCP lease list; its hostname is
`ncz-rescue-<last six hex digits of the MAC>`.

## See also

- [`docs/releases/`](releases/) — per-release notes
- [`DESIGN-RATIONALE.md`](DESIGN-RATIONALE.md) — the reasoning behind
  distribution-level choices, tagged MEASURED / DECIDED / OPEN
