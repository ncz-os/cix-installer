# Singularity PR sync, 2026-11-19

Method: for each open PR, the PR's own commit was applied onto the pinned
commit from `assets/singularity/upstream-pins.tsv`, the matching patch
file was applied onto the same pin, and the touched files were compared.
SAME = identical file content. PR-BEHIND = shipped has changes the PR
lacks. PR-AHEAD = PR has changes the shipped patch lacks. DIFFERENT =
both sides changed the same files in different ways. "main" = current
upstream main tip.

The first set of `*-sync-20261119` branches (upstream main + one commit
with the shipped file content) was wrong: it replaced whole files and
deleted upstream work. All 21 were deleted. The replacement
`<orig>-rebased-20261119` branches (originally seven PRs, listed below)
are upstream main + the PR's own commit cherry-picked with a 3-way merge,
resolved by hand so upstream's newer code survives and only the PR's
change is applied. Each keeps exactly the PR's original subject, body
and its original Assisted-by + AI-Scope trailers, nothing else.

Carry round 2 (2026-11-19, independent review): shell #40
(`pr/lockscreen-output-scale-20261014-rebased-20261119`) and greeter #4
(`pr/output-scale-20261017-rebased-20261119`) re-cut as empty diffs
because upstream main already renders at the output scale
(`wl_surface_set_buffer_scale`, buffer-scale + `cairo_scale`, output
listener `.scale`; verified against current main tips shell `cf6c07a`
and greeter `08ba5f4`, where the scale work arrived via the later
swipe/keypad commits). Both empty branches were deleted; no branch is
needed. Shell #41 was re-cut as the PR's own three-commit change
(scrim removal + wrap/justify) on top of current main. Shell #45 keeps
the keypad fallback hunk (required, see below). Shell #38, shell #46
and greeter #2 verified IDENTICAL to the PR's own change and left alone.

| Upstream PR | Fork branch | Patch file | Relation |
|---|---|---|---|
| shell #38 | pr/overview-dock-clearance-20261014 | 0021-overview-keep-the-app-grid-clear-of-the-dock.patch | DIFFERENT (shipped keeps the shared-shell insets; PR uses its own extent helper) |
| shell #39 | pr/logind-lock-and-sleep-20261014 | 0022-core-follow-logind-lock-and-prepareforsleep.patch | SAME |
| shell #40 | pr/lockscreen-output-scale-20261014 | 0013-lockscreen-honour-output-scale.patch | SAME (upstream main already carries the equivalent change; empty re-cut deleted, obsolete: already upstream) |
| shell #41 | pr/attribution-plain-text-20261014 | 0003-plain-contrast-live-quadrant-and-wrap.patch | PR-BEHIND (shipped adds the plain-text restyle, live-quadrant move and two-line wrap; PR is three commits: scrim removal 507c018 + quadrant move 6519057 + wrap 6607490; branch re-cut as all three on current main) |
| shell #43 | pr/plugin-extension-for-enabled-plugin-20261017 | none | PR-AHEAD (PR-only change; shipped tree equals the pin here; upstream main already contains it, no branch) |
| shell #44 | pr/lock-plugin-category-20261017 | 0005-plugins-add-a-screensaver-and-lock-category.patch | SAME |
| shell #45 | pr/lock-keymap-failure-20261025 | none (shipped split: 0013-keyboard-diagnostics carries the remainder) | DIFFERENT (shipped has the diagnostics + prompt scaffolding the later lock patches are written against; PR has the xkb-state fix + log lines) |
| shell #46 | pr/about-logo-aspect-20261025 | 0025-about-keep-the-distro-logo-aspect-ratio.patch | PR-BEHIND (shipped adds the artwork-vs-glyph comments and the HiDPI paintable note) |
| shell #48 | fix-idle-restore-before-rearm | none | PR-AHEAD (PR-only change, applies cleanly to main; no branch: the other 14 PRs get none) |
| libsingularity #16 | pr/cups-without-vala-package-20261014 | 0003-build-cups-flags-not-a-vala-package.patch | SAME |
| libsingularity #17 | pr/drag-lift-unowned-20261014 | 0004-drag-lift-bind-drag-icon-unowned.patch | PR-BEHIND (shipped adds the vapi comment block only; code identical) |
| libsingularity #18 | pr/user-theme-above-base-20261014 | 0002-user-theme-loads-above-base.patch | DIFFERENT (same priorities, different doc comment wording) |
| libsingularity #19 | pr/lockscreen-single-instance-20261017 | none | PR-AHEAD (PR-only change; PR commit conflicts with the pin but applies to main) |
| libsingularity #20 | pr/system-core-baseline-cpu-20261118 | none | PR-AHEAD (PR-only change; applies to main; conflicts with the pin) |
| greeter #2 | pr/cancel-before-recreate-20261017 | 0001-greeter-cancel-session-before-recreate.patch | SAME (functionally; rebased with hand resolution, see below) |
| greeter #3 | pr/answer-info-error-messages-20261017 | 0002-greeter-answer-info-error-messages.patch | PR-BEHIND (shipped adds the explanatory comment only; code identical) |
| greeter #4 | pr/output-scale-20261017 | 0003-greeter-match-the-lock-login-card.patch | DIFFERENT (shipped also folds in the shared login-card work; upstream main already scales these buffers; empty re-cut deleted, obsolete: already upstream) |
| plugins #8 | pr/bing-prefetch-20261025 | 0004-wallpapers-bing-prefetch.patch | PR-AHEAD (shipped queue stacks the prefetch on the preferred-market patch 0002, which the PR lacks) |
| session #9 | pr/supervisor-run-logs-20261014 | 0002-supervisor-per-run-logs-signals-core.patch | PR-BEHIND (shipped adds comment blocks only; code identical) |
| leafs #6 | pr/classic-titlebar-buttons-20261014 | 0001-window-keep-the-toolbar-in-classic-titlebar-and-ssd-modes.patch | PR-BEHIND (shipped adds the comment line only; code identical) |
| nearby #2 | pr/keep-open-link-20261014 | 0002-fix-keep-an-open-link-when-the-peer-announces-itself.patch | DIFFERENT (same guard, different comments; shipped patch conflicts with upstream main) |
| write #2 | pr/accessibletext-vfuncs-20261014 | 0001-write-implement-accessibletext-vfuncs-added-in-gtk-4-22.patch | PR-BEHIND (shipped adds the comment block only; code identical) |

Rebased branches pushed (five PRs: shell 38, shell 41, shell 45, shell 46,
greeter 2), each as `<orig>-rebased-20261119` in
`singularity-carry/<repo>.git`. Shell #40 and greeter #4 resolve to an
empty diff because upstream main already carries the equivalent change
(the branches were deleted as obsolete; no branch needed). The other 14 PRs get no branch (their
differences are comment-only or they merge as they are). The 21 old
`*-sync-20261119` branches were deleted from the carry bare repos.

## Rebase check

Base references (verified 2026-11-19 with read-only fetches):
shell main `cf6c07a`, greeter main `08ba5f4`.
PR heads: shell #38 `3cdec81`, #40 `f57b404`, #41 `6607490` (tip of a
3-commit chain `507c018 6519057 6607490` off base `5430ce1`, which is in
main), #45 `6aaf43f`, #46 `f054d2a`; greeter #2 `a95e5ab`, #4 `d699030`.
Shell #40 is one commit; shell #41 is three commits; the rest are single
commits. Each rebased branch is upstream main + the PR's own commit(s)
cherry-picked (3-way merge, hand-resolved).

(a) `git diff upstream-main..branch --stat` touches only the files the
PR touched, with the hunk counts shown below next to the PR's own
`git diff PR-parent..PR-head --stat`:

- shell #38 `pr/overview-dock-clearance-20261014-rebased-20261119`:
  PR own `dock.vala | 16 +- / overview.vala | 28 ++++--- / main.vala | 2 ++`
  (3 files, 39+/7-, 12 hunks); rebased: same 3 files, same 39+/7-,
  12 hunks. Only offsets differ.
- shell #40 `pr/lockscreen-output-scale-20261014-rebased-20261119`:
  DELETED as obsolete: already upstream. PR own `lock_main.c | 37
  ++++---` (35+/2-, 7 hunks); upstream main already carries the
  equivalent change (buffer-scale + cairo scale + output listener, via
  the swipe/keypad work ending in `cf6c07a`). Verified by comparing
  main's `lock_main.c` (`wl_surface_set_buffer_scale`, `cairo_scale`,
  `wl_output_listener` with `.scale`) against the PR's hunks.
- shell #41 `pr/attribution-plain-text-20261014-rebased-20261119`:
  re-cut as the PR's own 3-commit change on current main: `507c018`
  (scrim removal: -29 incl. comments/border-radius/padding/backgrounds,
  upstream main still has the scrim at background.vala lines 56/112/223/
  231/242-256) + `6519057` (quadrant move: `wp_overlay.queue_allocate`)
  + `6607490` (wrap/justify +9). Rebased `diff(main..branch)` is
  `background.vala | 43 +++---` (14+/29-, 3 hunks), whose +/- lines are
  identical to the PR's own `diff(5430ce1..6607490)` apart from hunk
  offsets (verified by sorting and diffing the +/- line sets).
- shell #45 `pr/lock-keymap-failure-20261025-rebased-20261119`:
  PR own `lock_main.c | 27 ++++----` (23+/4-, 6 hunks); rebased: same
  file, 31+/6-, 8 hunks. The extra hunks are the forced adaptation
  described in (b); the code change is the PR's own fix against the
  newer keypad-aware `kb_keymap`.
- shell #46 `pr/about-logo-aspect-20261025-rebased-20261119`:
  PR own `system_page.vala | 26 ++++---` (21+/5-, 2 hunks); rebased:
  same file, same 21+/5-, 2 hunks. Only line offsets differ.
- greeter #2 `pr/cancel-before-recreate-20261017-rebased-20261119`:
  PR own `greeter_main.c | 20 +++++----` (18+/2-, 5 hunks); rebased:
  same file, same 18+/2-, 5 hunks. One hunk hand-adapted as in (b).
- greeter #4 `pr/output-scale-20261017-rebased-20261119`:
  DELETED as obsolete: already upstream. PR own `greeter_main.c | 19
  +++++-----` (13+/6-, 10 hunks); upstream main already scales these
  buffers (pool buffers + `cairo_scale` + `set_buffer_scale`, via the
  swipe work ending in `08ba5f4`). Verified by comparing main's
  `greeter_main.c` against the PR's hunks.

(b) `git diff PR-parent..PR-head` vs `git diff upstream-main..branch`
differ only by context lines/offsets except for these adapted hunks,
each forced by upstream's newer code:

- shell #45, `kb_keymap` tail: upstream's newer code calls
  `loginui_keypad_set_keymap(&keypad, xkb_keymap)` and `render_all()`
  inside the success path, which the PR's parent lacks. The adapted
  hunk keeps the PR's failure logging and its `xkb_state = NULL`
  clearing, routes the compile-failure path through the same keypad
  call with a NULL keymap (which `load_keymap` in loginui handles by
  building the default layout) so the touch keypad keeps working, and
  clears the global `xkb_state` again after the newer ref/unref dance
  so a later failed compile cannot leave a stale state behind.
- greeter #2, error branch: upstream's newer Sinty Key badge handling
  (`badge_session`, `requested_restart`, `failed` preservation) sits
  in the same `error` arm. The adapted hunk keeps all of it and
  replaces only the PR's buggy line (`begin_authentication()` on a
  still-configured session) with the PR's own fix (`auth_restart_pending
  = true; greetd_cancel_session()`), preserving the `status_error =
  failed` ordering upstream added.
- shell #40 / greeter #4: branches deleted as obsolete (already
  upstream, commits `cf6c07a` / `08ba5f4` carry the equivalent change;
  no adapted hunks, no branch needed).

(c) Compile check: NOT compiled. The workspace has `gcc` and
`pkg-config` but no `valac`, no `meson`, no wayland/xkb/gtk headers, so
neither the Vala file touched by shell #38/#41 (`dock.vala`,
`background.vala`) nor the C files touched by the other re-cuts
(`lock_main.c`, `greeter_main.c`) can be parsed here — a bare
`gcc -fsyntax-only` fails at the first `#include <wayland-client.h>`.
No `gcc -fsyntax-only` pass is claimed. `meson setup` was not attempted
(no `meson` binary). No hardware (greetd, HiDPI, suspend) confirmation;
upstream PR numbers/states taken from the task list and re-verified as
open heads via ls-remote.

Unverified: no hardware (greetd, HiDPI, suspend) confirmation; upstream
PR numbers/states taken from the task list, re-queried read-only via
ls-remote on 2026-11-19.
