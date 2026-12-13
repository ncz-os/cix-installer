# HiDPI scaling policy

How NCZ-OS sizes the boot splash, the login screen and the desktop on high
density displays, and where each decision lives. Applies to both
architectures: amd64 laptops with internal panels, and Sky1 boards that are
usually connected to an external monitor.

## Output scale policy

One rule, implemented once in `assets/display/ncz-display-scale` (installed
as `/usr/local/bin/ncz-display-scale` by `post-install/20-desktop.sh`):

| pixel density of the mode in use | scale |
|---|---|
| 192 ppi or more (2 x the 96 dpi baseline) | 2 |
| 144 to 191 ppi | 1.5 |
| below 144 ppi | 1 |
| physical size missing, under ~6 in, or not matching the mode's aspect ratio | 1 |

Density comes from the EDID physical size (as reported by `wlr-randr`) and
the pixel size of the mode. Missing or implausible sizes are common on
projectors, TVs, KVM switches and EDIDs that only encode an aspect ratio, so
the fallback is always 1. The helper only uses whole and half steps; finer
steps make more XWayland applications blurry.

Examples: 16 in MacBookPro16,1 panel 3072x1920 (227 ppi) is 2; 27 in 4K
monitor (163 ppi) is 1.5; 24 in 4K (184 ppi) is 1.5; 27 in QHD (109 ppi),
32 in 4K (137 ppi) and any TV are 1.

## Desktop session

The Singularity shell already gives every output that has no saved setting a
density-derived default (`DisplayManager.dpi_default_scale()` in upstream
singularity-shell; on a MacBookPro16,1 it logged
`eDP-1 has no saved scale, defaulting to 2.00 (3072x1920 px, 340x220 mm)` on
first login, 2026-10-06). NCZ does not replace that. The user unit
`ncz-display-scale.service` (wanted by `singularity-session.target`, enabled
globally for every user) runs `ncz-display-scale session` on **every** session
start, and the `ncz-singularity` launcher runs the same command behind its
Wayland-socket wait. The O6N bug (build `6d3c00da`) was a 4K DP-2 recorded as
handled at scale 1 on first login and never looked at again, so the decision
is no longer gated by a one-time record: the record is a log, not a lock.

One pure function decides everything. `policy_scale(width, height, mm_w,
mm_h)` returns the scale for one output from its current mode and EDID
physical size (96-110 effective DPI target, quantised to 1, 1.5 or 2);
`cursor_size(scale)` (always the 24 px logical baseline: the compositor multiplies it by the output scale) and `font_dpi(scale)` derive the pointer and the
Xft/DPI from that same number. The greeter, the shell's default and the
desktop session all call it, so they cannot disagree.

Two questions are answered from it, deliberately differently:

* **Desktop session** (`session_scale(outputs, for_desktop=True)`): the
  pointer, the menu and the windows live in one screen space, so the desktop
  runs at the **lowest** policy scale among the outputs in use. A 4K 27"
  (1.5x) beside a 1080p 24" (1x) gives a 1x desktop rather than a 1.5x one
  whose second monitor is cropped.
* **Greeter** (`for_desktop=False`): the login screen renders on every output
  and the shell shows the densest one, so the **highest** policy scale wins --
  the login card is then the same size as the lock screen on a HiDPI panel.

What `cmd_session` does with the answer:

* `~/.config/singularity/displays.json` (written by the shell when the user
  saves display settings) sets the **per-output** scales. Each named output
  keeps the scale the user chose and is pushed to the compositor with
  `wlr-randr --output … --scale`. A saved scale is honoured only when it is
  a finite number in **0.5–4**; an unusable value (zero, negative, NaN,
  infinity, out of range, not a number) is logged and replaced with 1
  *before* it can enter the desktop minimum or a `wlr-randr` argument. An
  output the file does not name receives the scale the policy asks for --
  that same number counts toward the desktop, so a newly attached 1080p
  monitor beside a saved 2x panel is pushed to 1x and the desktop follows it
  rather than running a 2x cursor. The number the cursor and
  font follow is the **smallest** of the saved scales and those policy scales,
  the same direction the no-saved path takes. Saving a setting changes a
  number; it does not make the other screens stop counting. That minimum never
  becomes a per-output scale: a 2x panel the user saved stays at 2x, and only
  the desktop-wide cursor/font number is pulled down to the roomiest scale.
* Cursor size, font dpi and the xsettingsd `Xft/DPI` therefore always describe
  the scale the desktop actually renders at -- in the saved path and in the
  policy path alike.
* Each output is raised to the desktop scale only when its current scale
  differs by more than 0.01; otherwise it is kept and logged as `kept`.
* The compositor and GSettings move together: `dev.sinty.desktop
  output-scale`, `org.gnome.desktop.interface cursor-size` and the xsettingsd
  `Xft/DPI` describe the scale the session is driving toward. They are written
  even if one output refused, because an output that did take the scale must
  not be left with a cursor sized for a different density; the failure is
  logged and recorded as `failed`, and the next session start retries it.
* An output the compositor reports without a connector name is still counted
  toward the desktop scale, and toward the greeter scale (`session_scale()`
  logs it via `output_name()` instead of raising `KeyError`), but is never
  addressed with `wlr-randr --output` (it has no name to address) -- in the
  saved-settings branch and in the policy branch alike; the stand-in name
  from `output_name()` is for the log lines only. The greeter and its
  `cursor` helper skip such an output entirely, so a partially initialized
  driver output cannot crash the best-effort pointer-size call; a raw
  nameless output reaching `session_scale()` is counted, never a `KeyError`.
* Text scaling (`org.gnome.desktop.interface text-scaling-factor`) stays at
  1. Output scale already enlarges text, and changing both would double it.
* `phys_mm()` always returns two ints (`0, 0` when the EDID size is missing
  or unparseable) and `apply_values()` falls back to the 1x row for any scale
  that is not a positive finite number, so a corrupt saved value or a driver
  oddity is a logged 1x session rather than a crash inside a login.
* A `GSETTINGS_SCHEMA_DIR` inherited from the session is kept and only
  prefixed with the schema dirs actually found under the prefix, so a vendor
  layout this helper does not know about is not lost.
* A missing EDID size is scale 1 **and a log line** (`no physical size
  (EDID 0x0 mm) for 3840x2160: scale 1.0 -- check 'wlr-randr --json'
  physical_size on the host`), so the O6N case is greppable in the journal.
* The per-display record lives in `$XDG_STATE_HOME/ncz/display-scale/`
  (default `~/.local/state/ncz/display-scale/`) as an audit log.
* `xsettingsd.conf` is written under the real `$HOME` (absolute; when a test
  passes a chroot prefix it is `<prefix>/home/<user>`), never a relative path.
  The user component must be a single directory name: `USER` is an environment
  variable, so an absolute value or one containing `..` or `/` collapses to
  `user` and the file stays inside the prefix. The file is in xsettingsd's
  own format -- plain `Name value` lines, not XML -- and `Xft/DPI` is in
  1024ths of a dpi (the Xft convention): 144 dpi is written as
  `Xft/DPI 147456`, 192 dpi as `Xft/DPI 196608`.

## Login screen

`post-install/55-greeter.sh` keeps the rule that the greeter never scans out
above 1920x1200 (no 4K at the login screen). The greeter autostart asks
`ncz-display-scale greeter` for the mode: the largest mode within 1920x1200
that has the panel's own aspect ratio, then the policy scale for that mode. A
16:10 3072x1920 panel therefore gets 1920x1200; a 4K monitor gets
1920x1080. If the helper is missing or cannot read the outputs, the previous
fixed 1920x1080 loop runs.

The greeter's pointer size comes from the same function: the environment file
sets `XCURSOR_SIZE` to `ncz-display-scale cursor`, which prints
`cursor_size()`, which is the 24 px logical baseline on every screen (labwc loads the
theme at XCURSOR_SIZE times each output's scale, so 24 gives 48 device px on a
2x panel; the first version passed 24 times the scale and the pointer came out at
scale squared, 96 px on a 2x panel), so the login pointer is the same size as
the one at the password prompt.

## Boot splash and session splash

Both splashes draw through the upstream singularity-loginui renderer
(`loginui_render_splash()`). Upstream sized the logo from the screen height
alone (16 %), which makes the 696x52 Cygnus wordmark about 2.1 times the
screen height wide: cropped on every landscape display (about 4100 px wide on
3072x1920, about 2300 px on 1920x1080). The loading bar was a fixed 220x4 px.

`assets/singularity/patches/singularity-loginui/0001-splash-fit-logo-to-surface-and-scale-loading-bar.patch`
fits the logo inside 60 % of the width and 16 % of the height, keeping its
aspect ratio, and scales the bar with the surface height (1080 px is 1x,
clamped 1x to 4x, never wider than 60 % of the width). `build/build-singularity.sh`
applies it to the desktop tree's loginui (session splash) and to the boot
splash's own bundled loginui copy. It takes effect when the Singularity
payload is rebuilt.

### Evidence

* `build/test-splash-logo-fit.sh` links the real loginui sources and renders
  the frame at 3072x1920, 1920x1080, 1366x768, 1024x768 and 1080x1920. It
  passes with the patch (logo about 60 % wide, fully on screen) and flags all
  five resolutions without it (`PATCH=0 EXPECT=fail`).
* `build/hidpi/kvm-splash-stage.sh` and `build/hidpi/kvm-splash-shot.sh` boot
  the real `singularity-boot-splash` binary, built with and without the patch,
  in a KVM guest on a QEMU display of each resolution, and capture the
  scanout with `screendump`. Captured at 3072x1920, 1920x1080, 1368x768,
  1360x768 and 1024x768: unpatched cropped at every size, patched fully on
  screen. A 1366-wide mode comes out sheared on both QEMU display devices
  (stdvga and virtio-gpu) for the unpatched and the patched binary alike, so
  that one width is proven by the render harness only.

## Tests

* `build/test_display_scale.py`: policy table; cursor and font dpi for the
  four calibration panels (4K 27", 4K 15" laptop, 1080p 24", missing EDID);
  the missing-EDID log line; the session rules (re-applied on every session
  start, saved settings still pushed to the compositor, compositor and
  GSettings in step, lowest-of-outputs on the desktop and highest on the
  greeter, a failed apply retried; a missing or unusable metric falls back to
  the 1x policy row instead of raising, and an unnamed output receives its
  own policy scale rather than a saved value; a named output the saved config
  omits still receives its own policy scale). A nameless output is never
  addressed by `wlr-randr` in either session branch (its density still
  counts, and `session_scale()` logs it by its stand-in name), the `cursor`
  command skips nameless outputs and prints the 1x baseline for a
  nameless-only compositor (unit and CLI shapes), and corrupt saved scales
  -- zero, negative, NaN, infinity, out of range -- fall back to a logged 1x
  before they can reach the desktop minimum or a `wlr-randr` argument; an
  explicit saved 0 or "" is logged as unusable, while an absent scale stays
  the quiet 1 default. The xsettingsd file is asserted byte for byte
  (`Xft/DPI <dpi*1024>`, plain lines). Wired into `make parity`.
* `build/kvm-display-scale-check.sh`: runs the real helper as an executable
  against a fake `wlr-randr`/`gsettings` -- the session half end to end on the
  O6N fixture (DP-2 4K at 1 -> 1.5, cursor 36, `Xft/DPI 147456` in `$HOME`), a
  saved two-output config (per-output scales kept, cursor on the lowest), no
  compositor or GPU needed, so it runs in the KVM guest.
* `build/test-greeter-output-mode.sh`: runs the real greeter autostart against
  a fake `wlr-randr`, with and without the helper.

## Boot splash -> greeter ordering contract (a Dell test laptop scanout race, 2026-10-27)

The KMS boot splash (`singularity-boot-splash.service`) and the greeter
(`greetd`) must NOT start in parallel. On the DELL Inspiron 5521 (Intel HD
4000, desktop build 4971507b) the greeter ran for 16 h with the panel black:
`seatd` logged `Could not make device fd drm master: Device or resource busy`
because `ncz-boot-splash` still owned DRM when labwc called `drmSetMaster`,
and a wlroots compositor does not retry the master after losing that race --
it lived with a dead pipeline (every plane `crtc=(null)`, `fb=0`) until a
manual `systemctl restart greetd`, after which the pipeline came up instantly
(`crtc[54] pipe A enable=1 active=1, primary fb=115`). The driver was fine;
the ordering was not.

The contract, enforced by `post-install/60-boot-splash.sh` and
`post-install/55-greeter.sh`:

* The splash's DRM ownership is bounded to a total of <= 8 s (`timeout 6s`
  + `--kill-after=2s`; `--max-life 5`). It is a `Type=oneshot` that owns DRM
  until its own cap expires; the `rc=124` timeout is a clean exit, as before.
* `greetd` is ordered `After= singularity-boot-splash.service` (a drop-in in
  `greetd.service.d`, not a splash unit rewrite) so the compositor starts
  only once DRM is released. This cannot deadlock: the splash no longer
  waits on the greeter past its cap (the greeter-ready marker is a fast
  handoff hint, the timeout is the hard bound) and the splash does not order
  itself after greetd, so the two ordering directions cannot cycle. A
  headless or splash-missing boot has nothing to wait on.
* A post-greetd gate (`ncz-greeter-scanout.service`, `After=greetd.service`)
  is the last line of defence against any other cause of a dead pipeline. Its
  predicate is the greeter itself -- labwc on the greeter config plus
  `/run/singularity/greeter-ready`, polled for up to ~12 s, with no defunct
  greetd session worker -- AND, whenever the DRM state is readable (the kernel
  debugfs `/sys/kernel/debug/dri/card*/state`: a `crtc[N]` header followed by
  an `enable=1 active=1` line, or the `/sys/class/drm/card*-*` connector
  `enabled`+`connected` sysfs attrs as the fallback), an actually scanning
  pipeline. A lit-but-dead pipeline (the Dell test laptop case: labwc alive with every
  plane `crtc=(null)`/`fb=0`) is a failure, not a pass; only an unreadable DRM
  state lets labwc + the marker stand alone. A **successful login is a pass**:
  the greeter is `-S singularity-greeter`, so on authentication labwc exits by
  design and greetd starts the user's session -- an established user session
  (a `singularity`/labwc process owned by a non-system uid, or a logind session
  of a user uid on an active seat) is recognised before any failure is
  declared, so the gate never restarts greetd under a live session. On a real
  failure it captures a diagnostic, restarts greetd (at most twice per boot),
  and if the greeter is still dead falls back to the existing text console path
  (`ncz-greeter-fallback`: message + `getty@tty1`). The gate is a oneshot:
  nothing re-triggers it, so it cannot loop.
* On a laptop, the first boot raises the backlight to >= 40 % of max (the
  a Dell test laptop panel persisted at 342/4882 = 7 %, masking a partial success as black)
  via `ncz-backlight-default.service` (`Before=greetd.service`), marked once
  in `/var/lib/ncz` so a user-set value from a later boot is never
  clobbered; desktop/VM chassis and `max<16` dummies are skipped.

Do not "optimise" the splash/greetd ordering back into parallel: the bounded
cap exists precisely so the `After=` wait terminates, and the gate exists
precisely because a compositor that loses the DRM race will not recover on
its own.
