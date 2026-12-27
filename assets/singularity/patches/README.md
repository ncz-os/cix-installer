# Singularity Desktop downstream patches

Patches carried against `singularityos-lab/singularity-desktop` (and its
bundled `labwc` subproject) for NCZ-OS on CIX Sky1, applied automatically by
`build/build-singularity.sh` from `assets/singularity/patches/<subproject>/`
after the upstream tree is cloned and every submodule is checked out at its
pinned commit in `assets/singularity/upstream-pins.tsv` (since 2026-10-06;
before that, every submodule was re-pinned to its tracked branch tip, and an
upstream push broke the r199 respin the same day). `build/preflight-freshness-gate.sh`
check [2] and `build/singularity-pins.sh check-patches` verify each queue
against those pinned commits. A new or rebased patch must apply to the pinned
commit; moving to newer upstream is a deliberate pin bump
(`build/singularity-pins.sh propose`, then `check-patches`, then a build). A patch that fails to apply is a hard build failure, not a warning —
see the script for why. **The one exception:** a patch directory named after
the root `singularity-desktop` repo itself (not a subproject/submodule)
applies at the top level instead of `subprojects/<name>/`.

Every patch here corresponds to an **open, unmerged upstream PR**. Once a PR
merges, delete its patch(es) from here in the same commit that bumps past it
— an applied-but-redundant patch is relatively harmless (the idempotency
check just reports "already present"), but a stale README entry claiming a
patch is still needed when it is not is actively misleading.

**This is now automated, not just a manual convention** (2026-09-21).
`build/singularity-patch-reconcile.py` queries each `**Upstream PR:**` link's
real GitHub state (`gh pr view --json state`) and, for anything MERGED,
deletes the patch file(s) and rewrites this section into a retired entry —
same shape as the retired entries below. `build/singularity-nightly-track.sh`
runs it nightly (systemd timer, `build/systemd/ncz-singularity-patch-*`,
03:15, the same cadence as the existing `ncz-singularity-sync`) and
commits+pushes if anything changed. It retires a merged PR's patch only once
the pinned upstream commit contains the merge; until the pin is bumped past
it, the patch stays (the pinned build still needs it) and the script says so. A human editing this file by hand is
still fine — the script only ever removes, never re-adds — but the nightly
run means a merged PR's patch won't sit stale for days between manual passes.

## xdg-desktop-portal-singularity — active

**Not yet filed upstream** (2026-12-24):

- `0001-portal-find-bundled-programs-in-the-prefix-bindir.patch`: the portal is in `libexec`, the file picker and the
  screenshot tools are in `bin`, and it only looked next to itself, in `/opt/local/bin` and on PATH. The session
  imports its PATH into the user manager after the portal has started, so every file chooser request (Settings,
  Desktop, Select Picture, and any application's Open dialog) failed without a window.

## singularity-shell — active

**Not yet filed upstream** (2026-12-23), applied after `0033`:

- `0034-settings-keep-saving-after-a-grouped-write.patch`: choosing a wallpaper put the Desktop settings page's
  settings object into delay mode for good, so later changes were only written by the next wallpaper click. Grouped
  writes in the Desktop page, the panel and the dock now go through a separate, short-lived settings object.
- `0035-desktop-keep-a-closed-icons-window-closed.patch`: turning Show Desktop Icons off and on brought back the old,
  closed icons window, whose Change Background and Settings menu entries did nothing.
- `0036-settings-open-the-wallpaper-page-from-the-desktop-menu.patch`: Set Background and Change Background asked for
  a page that does not exist and got the Settings list. They now open Desktop, Wallpapers.
- `0037-sidebar-stay-open-when-workspaces-per-display-changes.patch`: labwc moves the focus when that switch changes, and
  the Settings panel took it for a click outside and closed.
- `0038-settings-do-not-choose-a-wallpaper-pack-by-opening.patch`: opening the Desktop page stored a wallpaper pack when
  none was chosen, which could change what the rotation uses.
- `0039-tests-cover-the-desktop-settings-pages.patch`: source contracts, and a click drill for a disposable session.

Source commits: singularity-shell branch `fix/desktop-settings-save-20261223` (from the pin `da25158e0`), with tests
`settings-safety`, `settings-batch`, `desktop-icons` and `desktop-settings-contract`. Upstream still has both defects in its `legacy/` tree.

**Carried from upstream, retire with the pin bump** (2026-12-01). `0033-dock-launcher-and-settings-icon-motion.patch`
is the union of upstream singularity-shell `cf4a0cd` (animate dock and Settings icons and preview Iride files) and
`bbe2ff1` (animate overview icons and give settings pages live headers), rebased onto the pin `da25158e0` and the queue
below. The pin predates both, so the dock, the app launcher grid and the Settings page headers never called the icon motion code
(`IconHover`, `IconMotion`) that libsingularity already ships: no icon moved on a fresh install although the
Animated Icons switch was on and libiride was staged. The system page distro logo box is dropped as in `bbe2ff1`.

**Not yet filed upstream** (2026-10-11). Patches
`0013-lockscreen-honour-output-scale.patch`,
`0014-lockscreen-host-an-out-of-process-frame-source.patch`,
`0015-lockscreen-overlay-unlock-prompt-on-screensaver.patch`,
`0016-lockscreen-no-prompt-on-pointer-enter.patch` and
`0018-lockscreen-share-the-login-card-field-label.patch`, applied in that order
(0014 depends on the `struct lock_output.scale` field that 0013 adds; 0015
extends 0014's frame-source hook to also hold the source during input, so the
unlock prompt composites over the live saver rather than a flat background;
0016 fixes the raise-on-lock defect described below).

- `0013` makes the session-lock client render at the output's scale instead of
  letting the compositor upscale (the lock screen and its prompt were blurry on a
  HiDPI output), and logs the configured surface geometry. Generic; the
  scale-only part is the upstreamable change.
- `0014` adds an optional, build-flagged (`-Dlock_framesrc=enabled`) host that
  lets a **separate process** render a screensaver off-screen and hand the lock
  client a buffer fd over an AF_UNIX socket, which the lock imports and presents
  on its lock surface. While a session is locked, `ext-session-lock-v1` presents
  only the lock surface, so a second process cannot draw underneath it; this is
  how a screensaver can be shown over the lock. The lock never executes
  frame-source code, so a crash/hang/GPU error/bad fd degrades to the lock's own
  Cairo prompt (fail-closed). Default off: the upstream locker is unchanged.
- `0015` keeps the 0014 frame source running on input instead of stopping it,
  and composites the clock and password card over the live saver behind a light
  scrim (the prompt hides again after the idle delay and the raw frames return).
  Same build flag (`-Dlock_framesrc=enabled`); no upstream PR link on purpose;
  nothing filed upstream for this part either.
- `0016` fixes a defect in `0015`: the prompt was raised from the pointer ENTER
  handler, so on a host where the full-screen lock surface maps under the
  (stationary) cursor the compositor's enter (no user action) painted the
  password card at lock time instead of the raw saver frames. The prompt now
  raises only on a real key press, pointer button or pointer movement; a motion
  delivered at the entered position (an initial motion some compositors send)
  is ignored because the position did not change. Same build flag; no upstream
  PR link (nothing filed upstream for this part either). The regression is
  pinned by `tests/lockscreen-framesrc/test-framesrc.sh` cases 7-9
  (`idle -> lock, no prompt before input`).

- `0018` derives the unlock card's credential-field label through the shared
  `loginui_field_label()` helper added by `singularity-loginui/0003`, so the
  lock's card and the greeter's card are built from ONE code path instead of
  two hand-kept copies (the greeter had drifted: a duplicate status/prompt row
  under the field and no output-scale render). No behaviour change on the lock
  (still `Password`, or `PIN` when the `sock` broker is present). It edits
  `src/lockscreen/lock_main.c` -- the SAME file the thermals `0017` patch
  edits -- so `0017` must land first and the queue order must stay
  `...0016, 0017, 0018`; the two changes are at different sites and were
  verified to apply in that order (`0017` then `0018`).

None of 0013-0016 nor 0018 has a `**Upstream PR:**` link on purpose (nothing is filed; the
mirkoprs task owns the upstream offer). Delete them if/when the corresponding
change lands
upstream.

## singularity-greeter — active

**Not yet filed upstream** (2026-10-11). Patches
`0001-greeter-cancel-session-before-recreate.patch`,
`0002-greeter-answer-info-error-messages.patch` and
`0003-greeter-match-the-lock-login-card.patch`, applied in order.

- `0001` fixes "a session is already being configured": after a rejected password
  the greeter called `create_session` again while greetd still held the session
  under configuration. It now cancels first and re-creates only once greetd
  acknowledges the cancel.
- `0002` fixes a stuck "Authenticating…": greetd's PAM conversation blocks on
  every `auth_message` including the `info`/`error` kinds, and the greeter
  displayed them without replying. It now replies with a null response.

- `0003` makes the greeter paint the SAME login card as the session lock
  (2026-10-12: the greeter should match the lock visually). Two
  drifts were removed: (a) the greetd/PAM prompt was drawn as a SECOND row
  under the field (so the greeter card showed both a placeholder and a
  `Password:` row while the lock showed one field) -- the prompt is now
  resolved into the single shared field label via `loginui_field_label()`
  (`singularity-loginui/0003`) and the auth message is still handled and shown
  in that one field; (b) the greeter rendered a logical-size buffer the
  compositor upscaled, so on a HiDPI panel its card landed a fraction of a
  pixel off the lock's natively-rendered one -- it now renders at the output's
  `wl_output.scale` exactly as the lock does (0013). The greeter's own extras
  (user dots, power button, brand footer, session pill) are kept and do not
  move or restyle the shared card. Verified pixel-for-pixel against the lock
  at 1920x1080@1x, 3840x2160@2x and 3072x1920@2x.

No `**Upstream PR:**` link on purpose (nothing is filed). Real-greetd
confirmation on hardware is still to be done.

## singularity-desktop — retired 2026-11-06 (landed upstream)

Checked against `data/dev.sinty.desktop.gschema.xml` at the pin `6427e9c`,
fetched from the superproject itself:

* PR [#267](https://github.com/singularityos-lab/singularity-desktop/pull/267),
  patch `0002-sensors-settings-keys.patch`: all 31 added lines are present.
* PR [#262](https://github.com/singularityos-lab/singularity-desktop/pull/262),
  patch `0001-wallpaper-attribution-position-schema.patch`: the
  `wallpaper-attribution-position` key is present and upstream's version is
  stronger than ours - it declares `<choices>` for the four corners and keeps
  the same `bottom-left` default. The only absent lines are this patch's longer
  summary/description prose, which upstream wrote its own way.



## singularity-plugins — retired 2026-11-06 (landed upstream)

  patch `0001-sensors-dpi-columns-bordered-sections.patch` (retired 2026-11-06):
  upstream carries the structure it introduced - `MAX_DETAIL_COLUMNS`,
  `Box[] detail_columns`, `detail_column_count`, `detail_column_rows` are all
  present at the pin, which is why all eight of its hunks reject rather than just
  drifting. What it asked for beyond that, recorded here so it can be re-proposed
  deliberately if wanted: `MAX_ROWS_PER_GROUP` 6 -> 12, and a column count derived
  from available width (slot = 2 x 340 + 18, so ~1400 px for two columns) instead of
  upstream's fixed 1280/1920 thresholds. Adopted upstream's layout; geometry favours
  its thresholds anyway (two 340 px columns need 698 px and fit inside 1184 at 1280).


  patch `0005-sensors-adaptive-contrast.patch` (retired 2026-11-06): upstream
  ships `sensors/contrast.vala` with a fuller WCAG implementation than the patch
  added - relative_luminance, contrast_ratio, composite, mix, near_black,
  near_white, neutral_for, ensure_contrast, best_contrast, muted_for,
  median_by_luminance and a Palette class derived from the background luminance.
  The patch created that same file and failed with "already exists in working
  directory", so it could not apply at all. Retired rather than rebased: there is
  nothing of ours left to preserve.


Measured at the pin `ace60db`, in context rather than by ratio. Each of these
patches adds exactly one line and that line is present inside the function the
patch targets:

* PR [#4](https://github.com/singularityos-lab/singularity-plugins/pull/4),
  patch `0003-ocs-fetch-index.patch`: inside `Provider.choices()`,
  `return WallpaperOcs.categories(yield command({helper, "index"}, cancel, 90), id);`
* PR [#6](https://github.com/singularityos-lab/singularity-plugins/pull/6),
  patch `0006-ocs-import-owner-id.patch`: on the items path after
  `result.items = WallpaperOcs.items(...)`,
  `foreach (var item in result.items) item.owner_id = id;`

Still in review at the pin and NOT retired: 0001 (90 % of added lines present,
needs a per-line pass), 0005 (85 %, same), 0002, 0004 and 0007 (real rebases).

## singularity-plugins — active

All six patches are the heads of our upstream PRs, applied in order to the pinned commit
(7bc0e598), except 0004. The 2026-10-07 convergence replaced the earlier private variants
that had drifted from what the maintainer reviewed.

**Upstream PR:** [singularityos-lab/singularity-plugins#3](https://github.com/singularityos-lab/singularity-plugins/pull/3)
— open. Patch `0002-wallpapers-bing-preferred-market.patch`. Preferred Region row:
the market list comes from the helper `markets` command and the choice is read and
saved through the helper `market` command (added to `assets/wallpaper/ncz-wallpaper-bing`,
covered by `build/test-wallpaper-market.sh`). Delete this patch once PR #3 merges.

**Not yet filed upstream.** Patch `0004-wallpapers-bing-prefetch.patch`, stacked on #3:
runs the helper `fetch --if-stale` on activation, when the network returns and daily,
skipping metered links, with backoff. It has no PR link on purpose: it must not be
retired when #3 merges.

**Not yet filed upstream** (draft in the r200 upstream-drafts folder). Patch
`0007-sensors-popover-tabs-per-category.patch`, on top of #2 and #5. The sensors popover
stacked every category in one tall column that reached the dock on a 16 inch panel. It now
has tabs (CPU, Processor, Memory & Storage, Hardware; empty tabs are left out)
using `Singularity.Widgets.SegmentedControl` over a `Gtk.Stack`. Grouped/Ungrouped works
inside each tab, the logical-width column count from #2 is unchanged, the per-group row cap
is 12 (was 6) and a height cap (monitor - chip bottom - dock - gap) stays as a safety net.
No `**Upstream PR:**` link on purpose.

## libsingularity — retired 2026-11-25 (landed upstream), plus 0005 active

The 2026-11-25 repin moved the libsingularity pin `41f8d9d0b` → `b315e5f`.
Four queued fixes are now upstream at that pin and were retired:

- `0002-user-theme-loads-above-base.patch` — upstream `e8c3310`
  `fix: load user themes above the built-in base`
- `0003-build-cups-flags-not-a-vala-package.patch` — upstream `c1bbb91`
  `build: keep libcups out of the Vala target`
- `0004-drag-lift-construct-drag-icon-with-new.patch` — upstream `0b138db`
  `fix: bind the drag icon as unowned`
- `0006-vapi-upower-device-removed-takes-the-object-path-as-a-string.patch` —
  upstream `f1bb519` `fix: declare the UPower device-removed signal with its
  object path`

Still active at `b315e5f`:

**Not filed upstream.** Patch
`0005-compat-vala-0.56-brightness-primary-owned.patch`. Vala 0.56 requires the
nullable `primary` getter in `brightness_manager.vala` to declare ownership;
return it as `owned get`. Still required: `b315e5f` keeps the unowned form.
Delete it when upstream declares the getter owned or the distribution valac no
longer requires it.

## singularity-write — active

**Not filed upstream** (2026-10-07). Patch
`0001-write-implement-accessibletext-vfuncs-added-in-gtk-4-22.patch`.
`WriteDocView` implements `Gtk.AccessibleText` but not the five vfuncs GTK 4.22
added, which Vala 0.56's gtk4.vapi declares abstract. Each reports "not
supported". Delete it when upstream implements them.

## singularity-shell — settings quick-jump / lock tile / animated-icons (2026-11-25)

The 2026-11-25 second repin carries the three settings changes as additive
patches on the existing `da25158e0` queue (the shell pin itself did not move;
see PINS.md for why):

- `0005-plugins-add-a-screensaver-and-lock-category.patch` already adds the
  Screensaver and Lock tile; it is byte-identical to upstream `8d6a29c` (#44).
  The deployed image missed the tile because the pinned payload was built
  without this patch, not because the source lacked it.
- `0031-desktop-add-an-animated-icons-switch.patch` (from upstream `f49e188`,
  #50) adds the Animated Icons switch to the desktop settings page.
- `0032-desktop-bind-the-animated-icons-switch-to-its-setting.patch` (from
  upstream `da3cdab`, #50) binds the switch to the `animated-icons` key.

Both 0031 and 0032 apply cleanly on top of the existing queue; `check-patches`
passes.

## singularity-desktop — active (2026-11-25)

The superproject's own queue: patches against the ROOT repo's
`data/dev.sinty.desktop.gschema.xml`, applied at the top level by the same
generic patch step in `build/build-singularity.sh` (the root-repo exception
above), covered by `build/singularity-pins.sh check-patches` against the
pinned superproject `10fe7c5f5387`.

The pinned superproject predates both schema keys the second repin's features
read, and the pin set keeps the operator-approved `10fe7c5f5387`, so the keys
are carried downstream with the upstream types and defaults:

- `0001-desktop-schema-add-the-settings-page-usage-key.patch` (from upstream
  `08b2412`, schema-only): `settings-page-usage`, type `a{si}`, default `{}` —
  how often each Settings page was opened, the settings quick-jump tiles'
  data. Inserted after `developer-mode`, as upstream defines it.
- `0002-desktop-schema-add-the-animated-icons-key.patch` (from upstream
  `d9c1f60`, schema-only): `animated-icons`, type `b`, default `true` — the
  key the shell's Animated Icons switch (shell queue 0031/0032) binds to and
  libsingularity's icon motion reads. Inserted after `reduce-motion`, as
  upstream defines it. Applies after 0001.

Without these keys the shell's `has_key` guards hide the tiles and the switch
on the deployed image, and `build/verify-singularity-payload.sh` check 6 fails
closed. `build/test-desktop-schema-queue.sh` applies the queue to a recorded
fixture of the pinned file and asserts both keys with the upstream
types/defaults. Delete each patch when the superproject pin moves past the
upstream commit that carries it (the reconcile script does not track these:
they are carried from merged upstream commits, not open PRs).


## singularity-loginui — active

**Not yet filed upstream.** Patch
`0001-splash-fit-logo-to-surface-and-scale-loading-bar.patch`.
`loginui_render_splash()` sized the logo from the surface height alone
(16 %), so the 696x52 Cygnus wordmark came out about 2.1x the screen height
wide and was cropped on every landscape display (about 4100 px wide on the
3072x1920 MacBookPro16,1 panel, about 2300 px on 1920x1080), and the loading
bar was a fixed 220x4 px. The patch fits the logo inside 60 % of the width
and 16 % of the height and grows the bar with the surface height. Square
emblem logos are unchanged.

This one patch reaches two binaries: the session splash, through the
desktop tree's `subprojects/singularity-loginui` (the generic loop in
`build/build-singularity.sh`), and the native KMS boot splash, whose separate
repository bundles its own loginui copy (the dedicated loop in the
boot-splash section of the same script). Policy and render evidence:
`docs/HIDPI-SCALING.md`.

Deliberately has no `**Upstream PR:**` link, so
`build/singularity-patch-reconcile.py` will not auto-retire it. Filing it
upstream needs the singularityos-lab AI-disclosure trailers that the
project's CI enforces. When it merges upstream, delete the patch and this
block.

**Not yet filed upstream.** Patch `0002-brand-splash-keep-logo-aspect-session-only.patch`.
`loginui_render_brand()` (the splash `singularity-splash` shows after greeter login) scaled
the logo with `cairo_scale(size / lw, size / lh)`, forcing every logo into a 256x256 square.
`singularity-splash` loads the OS wordmark with `loginui_load_image(path, -1, 256)`, a wide
image, so the 13:1 Cygnus wordmark came out squeezed horizontally and stretched vertically.
The patch fits the logo inside a box (256 tall, up to 768 or half the surface wide) with one
scale factor, centred, and puts the loading bar 48 px under the drawn logo; square emblems
are unchanged. The file name carries `session-only`: the boot splash's bundled loginui copy
has no `brand.c`, so the build and `singularity-pins.sh check-patches` skip such patches there.
Separate from 0001, which fixes `loginui_render_splash()` (the boot splash).
Covered by `build/test-splash-brand-aspect.sh` (manual, like `test-splash-logo-fit.sh`, which
is a known environment-only failure on some build hosts). No `**Upstream PR:**` link on purpose.

**Not yet filed upstream** (2026-10-12). Patch
`0003-loginui-share-the-login-card-field-label-session-only.patch` adds
`loginui_field_label()`: the one derivation of the login card's credential-field
label, used by BOTH login surfaces (the greeter and the session lock) so the
shared card cannot drift between them again. It normalises a greetd/PAM prompt
(strips a trailing `:` and surrounding whitespace) so a PAM `Password: ` renders
identically to the lock's own `Password`, and falls back to the credential kind
(`PIN`/`Password`) when there is no prompt. The file name carries `session-only`:
the boot splash's bundled loginui copy is a different commit and has no session
surface, so `build-singularity.sh` and `singularity-pins.sh check-patches` skip
it there (it is applied to the desktop `subprojects/singularity-loginui`).
Parity evidence: `greetmatch` -- card-region pixel diff 0 px at all three target
geometries. No `**Upstream PR:**` link on purpose.

## singularity-session — active

**Not filed upstream.** Patch `0001-session-no-software-fallback-with-gpu.patch` is the
NCZ never-software-render policy (refuses the software compositor retry when a render
device exists) and stays downstream; a neutral opt-out env var is drafted separately.
Patch `0002-supervisor-per-run-logs-signals-core.patch`: per-run shell logs, named crash
signals, core limit; drafted for upstream, not yet filed. Neither has an
`**Upstream PR:**` link, so the reconcile script never retires them.

## singularity-shell — also carried, not filed

Patch `0003-plain-contrast-live-quadrant-and-wrap.patch` (plain attribution text, live
quadrant move, two-line wrap) sits on top of `0002` above and has no PR link; its two bug
fixes are drafted as follow-ups to #30.

Patch `0005-plugins-add-a-screensaver-and-lock-category.patch` adds the `lock` row
("Screensaver and Lock") to the Settings > Plugins hub category table, between Files
and Previews and Tools, so a plugin declaring `X-Singularity-Category=lock` (the
ncz-screensavers plugin, 0.3.20) gets its own row instead of sitting in Tools. One
table line: the rows, links, counts and search filtering are all built from the table.
A shell without the row treats the unknown id as Other. Not filed upstream yet (no PR
link, so the reconcile script never retires it); the upstream draft is
`upstream-drafts/singularity-shell/08-lock-category`.

Patch `0021-overview-keep-the-app-grid-clear-of-the-dock.patch`: the app overview is a
full-output layer surface with exclusive zone -1 and the dock stays above it (shown while
the overview is open, also in autohide/intellihide), so the dock covered the bottom row of
app icons. Adds `Dock.shown_extent()` (the dock's exclusive zone when always visible plus
its layer margin) and insets the overview content stack by it on the dock edge; the grid
viewport hint and column count use the remaining area. Not filed upstream yet (no PR link).
Regression test: `build/test-overview-dock-clearance.sh`.

Patch `0022-core-follow-logind-lock-and-prepareforsleep.patch`: `loginctl lock-session`
(logind `Session.Lock`) was ignored and a suspend started outside the shell slept
unlocked. The shell now follows its logind session's `Lock` signal through the same lock
path as the shortcut and the idle lock. It also holds a logind "sleep" delay inhibitor
(who `Singularity`) and, when `dev.sinty.lockscreen lock-on-suspend` is on, locks before
the system sleeps. `ncz-screensaver-idled` 0.8.15 sees that inhibitor and leaves the sleep
lock to the shell. Not filed upstream yet (no PR link). Regression tests:
`build/test-singularity-logind-lock.sh` and lockrig T16/T16b/T17/T17s.

Patch `0023-lockscreen-resume-the-saver-when-the-prompt-lowers.patch`: with 0017 the
saver froze when input raised the prompt and never resumed while locked. On NCZ-OS the
lock is also the idle screensaver, so after an unanswered prompt the screen stayed on a
still frame. When the prompt lowers again (`SINGULARITY_LOCK_RENDERER_DELAY_MS`, 5 min by
default) without an unlock, the lock restarts the frozen frame source. The frozen frame
stays on screen until the new source sends a frame, and a failing source still clears
(fail-closed). Applies after 0017. Not filed upstream yet (no PR link). Regression tests:
`tests/lockscreen-framesrc/test-framesrc.sh` case 1 (inside the patch) and lockrig T19.

Patch `0025-about-keep-the-distro-logo-aspect-ratio.patch`: the About page
now draws distro logo artwork through a `Picture` with `ContentFit.CONTAIN`
in a 96x96 box, preserving its aspect ratio instead of squeezing it into a
square. The generic symbolic fallback remains an accent-coloured `Image`.

`singularity-shell` `0040`-`0047`: settings menu defects found on a release
candidate. `0040` a wheel turn over a slider scrolls the page. `0041` the theme
and dark-mode writers change only their own keys in the GTK `settings.ini`
files, and the theme switch restores what it replaced. `0042` one built-in
wallpaper source, readable labels, and a mark on per-aspect copies. `0043` only
a picture that decodes becomes the wallpaper. `0044` the shell leaves its timer
off when the image ships one (`/etc/singularity/wallpaper-rotation/external-scheduler`).
`0045` the fused clock shows the time at once and a plugin row opens its page.
`0046` the panel stays open while a screensaver preview is on screen.
`0047` a color choice is drawn before it is applied, once per change.

## singularity-leafs — carried, not filed

Patch `0001-window-keep-the-toolbar-in-classic-titlebar-and-ssd-modes.patch`: Leafs hid
its window toolbar in every mode (each leaf has its own hover controls). With
`legacy-titlebar` on, which NCZ sets by default (`post-install/65-ncz-titlebar-buttons.sh`),
that toolbar is the static titlebar carrying minimize, maximize and close, so Leafs was the
only app without window buttons. The patch hides the toolbar only in floating-bubbles mode.
Not filed upstream yet (no PR link). Regression test: `build/test-titlebar-buttons.sh`.

## singularity-nearby — retired 2026-11-06 (landed upstream)

PR [#1](https://github.com/singularityos-lab/singularity-nearby/pull/1), patch
`0001-fix-release-links-when-they-close.patch`, measured at the pin `c17a12a`:
185 of 186 added lines are present across `meson.build`, `src/service.vala` and
`tests/link_test.vala`; the test file itself is present (5309 bytes) and
`meson.build` already declares the `nearby-link-test` target, so the regression
test came with the fix. The one absent line is an explanatory comment, not code.

## singularity-nearby — active

**Not yet filed upstream** (2026-10-13). Patch
`0002-fix-keep-an-open-link-when-the-peer-announces-itself.patch`, stacked on
0001 (now retired - landed upstream): `LanProvider.discovered()` no longer opens a new connection for every
announcement while a link to that device is open, so links are not torn down
and re-handshaken every 30 seconds. Incoming connections still replace the old
link. No `**Upstream PR:**` link on purpose; it must not be retired when #1
merges.

## Previously landed

**Currently no OTHER patches carried.** Everything else previously tracked
here has merged upstream:

## singularity-desktop — retired 2026-09-18

**Upstream PR:** [singularityos-lab/singularity-desktop#251](https://github.com/singularityos-lab/singularity-desktop/pull/251)
— **MERGED** (`2281b4d26a4f1fde073c799ffda175170f63adcf`, 2026-09-18).
Verified against real upstream `singularity-desktop` HEAD: all three keys
(`show-wallpaper-attribution`, `background-attribution-title`,
`background-attribution-author`) are genuinely present in
`data/dev.sinty.desktop.gschema.xml` — confirmed by cloning upstream fresh
and reading the file directly, not inferred from PR-merged status alone.
Patch `0001-fix-schema-add-the-background-attribution-keys.patch` deleted.

Fixed a real live bug: `g_settings_get_boolean()`/`g_settings_get_string()`
on a key the schema does not declare **aborts the process** (GLib fail-fast
on a schema mismatch) — this was a confirmed `singularity-desktop` SIGABRT
crash loop on Radxa Orion O6N (9 crashes in 35 seconds via `coredumpctl`) before the fix.

## labwc — retired (date unclear, inherited from `master`'s `59b48a7`)

**Upstream PR:** [singularityos-lab/labwc#5](https://github.com/singularityos-lab/labwc/pull/5)
— **MERGED** (`025808d51a32be0a18efe0c9445c7fb18ee39718`, 2026-09-18).

**Note on content drift:** this branch's history previously described the
carried patch as a two-part fix (a `power_off` tracking flag plus changes to
`handle_output_request_state()`). The commit that actually merged upstream is
narrower — a 2-line change in `src/output.c` scheduling a frame on a fresh
`wlr_scene_output` so its `needs_frame`-false short-circuit doesn't skip the
atomic commit that binds the CRTC on replug. The merge commit's own message
states this was deliberately rescoped in review: "the unverified mode-test
retry and its timer teardown are dropped entirely, leaving only the fix
confirmed on hardware" (Radxa Orion O6N + MS-R1, repeated unplug/replug). No patch file
exists in this tree to delete — it was already removed before this branch's
history begins, per the note that used to live here. Recorded now so a
future reader isn't confused by this doc having previously described
different code than what's actually upstream.

## singularity-shell — retired 2026-11-06 (landed upstream)

Both retirements were measured against the pinned commit `a175271`, not
inferred from PR state:

* PR [#30](https://github.com/singularityos-lab/singularity-shell/pull/30),
  patch `0002-choose-attribution-quadrant.patch`: all 65 added lines are
  present in `background.vala` and `desktop_page.vala` at the pin, including
  the `CORNER_SAMPLE_X_LEFT` / `_RIGHT` / `_Y_TOP` / `_Y_BOTTOM` constants that
  are only introduced by that change.
* PR [#37](https://github.com/singularityos-lab/singularity-shell/pull/37),
  patch `0006-dock-launch-feedback-owned-timer-captures.patch`: all 6 added
  lines are present - `stretch_dot()` already holds an owned
  `Gtk.Widget wrapper_ref` and `MotionBin bin_ref`. The widget lifetime fix is
  upstream; only our explanatory comment is not, which ships no behaviour.

## singularity-shell — retired (date unclear, inherited from `master`'s `59b48a7`)

**Upstream PRs:** [#25](https://github.com/singularityos-lab/singularity-shell/pull/25)
and [#26](https://github.com/singularityos-lab/singularity-shell/pull/26) —
both **MERGED** (2026-09-14 and 2026-09-17 respectively, per `gh pr list
--state merged`). No patch files exist in this tree — already removed
before this branch's history begins.

## libsingularity — retired 2026-10-07 (closed, not merged)

**Upstream PR:** [libsingularity#15](https://github.com/singularityos-lab/libsingularity/pull/15) was closed by the
maintainer ("plugin-specific styles belong in the plugin"). Patch
`0001-sensors-resource-section-outline.patch` deleted: the class now lives in
`singularity-plugins/0001`, and nothing else in the pinned shell, libsingularity or
plugins reads `sensors-resource-section`.

## Artist Packs

Contributed wallpaper art (currently Brandon Perlow and Alex Jay Brady,
`build/build-wallpaper-contrib-deb.sh`) ships as separate `.deb`s staged at
`assets/wallpaper-debs/*.deb` (gitignored, like `assets/cix-debs` — rebuild
with that script rather than committing the blob), installed by
`post-install/45-wallpaper-rotator.sh` alongside the built-in `ncz` and
`bing` collections. See [`docs/WALLPAPER-PACKS.md`](../../../docs/WALLPAPER-PACKS.md) for the
`.collection` format these packs, and any future third-party one, use.

## singularity-boot-splash — active

Patch `0001-guard-cairo-surfaces.patch`.
The native KMS boot splash creates two Cairo surfaces and never checks their
status: the firmware-framebuffer surface in `create_fb()` and the loop surface on
the DRM-fallback path. A nil surface (allocation failure, or a 0-sized mode)
reaches `cairo_create()` and the draw dereferences through it -- DELL's 7.3.1
boot logged a SIGSEGV in libcairo while the unit still reported
"deactivated successfully". The patch guards all four sites: surface status in
`create_fb()`, a NULL/status guard in `render()`, status plus `munmap` cleanup on
the loop surface, and break-and-destroy when the loop context cannot be made.

This queue patches the boot splash's OWN sources; the `singularity-loginui` queue
is applied separately to the renderer copy that repository bundles.

Patch `0026-idle-restore-the-screens-before-re-arming-the-idle-watches.patch`:
`IdleManager.rearm()` drops every idle watch, including the resume events that
undo a dim or blank. If any idle, blank or lock setting changed (or the charger
state changed) while the screens were dimmed, the backlight stayed at the dim
level (30 %) and the display stayed off; the level also survived reboots because
systemd restores the last backlight value. `rearm()` now undoes the dim and
the blank first. Found on two test laptops and O6N after the pool awake-enforcer
rewrote the idle settings during an idle dim.
