# Iride icons: why only Chrome had one and nothing moved (2026-12-01)

Image: converged desktop 20261201-59895eaa, payload `ncz-singularity-desktop 20261201075509+bk0+git10fe7c5f`,
inspected read-only on two fresh T2 MacBook installs (two test laptops; both at output scale 2).
No display was available for this work: everything below was measured from files, from the pinned
sources and from GTK run without a window. What needs eyes is listed under "NOT verified".

## Summary

1. **Root cause (first-party apps).** Upstream added an Iride source of every app icon
   (`data/icons/iride/`), an `iride` meson option (default **disabled**) and a target that compiles
   `<app-id>.iride` next to the installed SVG, in each app repository, on 2026-11-22/23. Our app pins
   are the 2026-11-17/18 commits (the 2026-11-25 bump moved only the superproject, the themes and
   iride), so the pinned trees had no Iride source; and `build/build-singularity.sh` enabled the
   option only for libsingularity and singularity-themes, so it would not have been compiled anyway.
   The payload shipped 62 `dev.sinty.*` app icons as SVG only. The payload gate counted the theme
   icons only (248 sources, 248 files), so the miss was silent.
2. **The dock and the launcher only animate an icon that has `<name>.iride` next to the SVG the theme
   lookup returns.** With no such file for `dev.sinty.files`, `.leafs`, `.write`, `.store` and
   `.calculator` there was nothing to play, although the setting was on and the code was present.
3. **Chrome and Vivaldi** carry real motion, but in hicolor the browser's own sized PNG wins the
   lookup at the sizes it matches. At the default 48 px dock that is scale 1 (48x48 PNG): the stock
   icon is shown and nothing can move. At scale 2 (the two MacBooks) the lookup is 96 px, no PNG
   matches, and our SVG with its Iride file is used. That is why Chrome showed our icon there.
4. Settings, libiride and the motion code are not the cause (evidence below).

## Evidence

### (a) How an app icon is resolved and where the motion is played

- libsingularity pin b315e5fa, `src/animation/icon_motion.vala`:
  `IconPlayback.sibling_of()` runs the GTK lookup for the image (`lookup_icon` for an icon name,
  `lookup_by_gicon` for a GIcon, or the file recorded with `IconMotion.set_source()`), takes the
  **file path of the result**, requires it to end in `.svg` and not `-symbolic.svg`, replaces the
  extension by `.iride` and requires a regular file there. `IconPlayback.open()` then needs
  size x scale <= 256 device pixels, `iride_look`, `iride_motion` and `iride_prepare` to succeed.
  `IconMotion.play()` also requires the image to be mapped, `animated-icons` true, reduced motion
  off and no power-saver profile.
- A `.iride` file is never a theme lookup result: GTK 4 only indexes `.png`, `.svg`, `.xpm` and
  `.symbolic.png` (`suffix_from_name()` in gtkicontheme.c). The still icon on screen is always the
  SVG (or PNG); the Iride file is only read when a motion is played.
- Callers (singularity-shell pin da25158e0 plus the carried
  `singularity-shell/0033-dock-launcher-and-settings-icon-motion.patch`, which is in this payload):
  dock `DockIconMotion.entered/left/activated/opened` -> `IconHover` -> `IconMotion.play`
  (`dock.vala`, `dock_launch_feedback.vala`); launcher grid `IconHover.attach(btn, img)` and
  `IconMotion.set_source(img, file)` (`app_launcher_grid.vala`); Settings page headers and other
  rows `IconMotion.play_when_shown`. The dock sets `img.icon_name` from the `.desktop` Icon name
  (`load_app_icon`), so the rule above applies unchanged.
- Installed binaries contain the wiring: `singularity-desktop` has `singularity_dock_icon_motion_*`,
  `libsingularity.so.0` has `singularity_animation_icon_hover_*` and references `iride_motion`;
  `libiride.so` exports 9 `iride_*` functions (both hosts).
- GTK 4.24.1 on the install, run as the desktop user with the session environment
  (`XDG_DATA_DIRS=/opt/singularity/share:...:/usr/local/share:/usr/share`, theme `Singularity-pink`,
  theme order Singularity-pink > Singularity > Adwaita > hicolor), dock size 48, monitor scale 2:

  | name | 44@1 | 48@1 | 48@2 | 56@2 | 64@1 | 64@2 | 96@2 |
  |---|---|---|---|---|---|---|---|
  | google-chrome, vivaldi | svg+iride | **png** | svg+iride | svg+iride | **png** | **png** | svg+iride |
  | dev.sinty.files, .leafs, .write, .store, .calculator | svg | svg | svg | svg | svg | svg | svg |
  | dev.sinty.Nearby, singularity-settings, sinty | svg+iride | svg+iride | svg+iride | svg+iride | svg+iride | svg+iride | svg+iride |

  `dev.sinty.files` resolves to `/opt/singularity/share/icons/hicolor/scalable/apps/dev.sinty.files.svg`
  at every size; an Iride file placed next to it would be found (that directory is where upstream
  installs it). The PNG results come from `compare_dir_size_matches()`: an exact sized directory
  beats a scalable one, and Chrome and Vivaldi install 16/24/32/48/64/128/256 px PNGs.

### (b) Who produces the dev.sinty.* Iride artwork, and why 4 reached the image

- The four that exist (`dev.sinty.IT`, `.Nearby`, `.Printers`, `.workspaces`) come from the
  singularity-themes repository (`iride/apps/`, compiled by its `tools/iride-icons.py`); upstream
  main (569a3639) still has only those four. The themes are not where the app icons live.
- Each app repository owns its icon. At upstream main, 57 app repositories (and singularity-accounts
  and singularity-media-plugins for two non-app icons) have `data/icons/iride/iride.json` with layers,
  `option('iride', type: 'feature', value: 'disabled')` and a `custom_target('iride-icon', ...)` that
  installs `<app-id>.iride` into `icons/hicolor/scalable/apps`. At our pins: 0 of them
  (`pin_iride_json=0 pin_opt=0` for every row; e.g. singularity-files pin 91e05d1d is 2026-11-17, the
  icon commits cf62ab5 and f11b1d4 are 2026-11-22).
- The compiler is not missing: `iride` (pin a56eea67, which is also upstream main) is built in the
  payload container and `libiride.so` is staged. No Artist Pack or other artwork source is involved.
- `build/build-singularity.sh` passed `-Dlibsingularity:iride=enabled` and
  `-Dsingularity-themes:iride=enabled` only.
- `build/check-iride-app-icons.py` on the install (108 `.desktop` files, 83 shown: the 6 pinned and
  77 others). Pinned: at scale 2 Chrome animated and 5 SVG-only; at scale 1 Chrome a PNG and 5
  SVG-only. The other 77: at scale 2, 4 resolve to an animated Iride, 62 to an SVG without one, 6 to
  a PNG and 5 to no icon file; at scale 1, 3 / 56 / 13 / 5.

### (c) What a motion-carrying file looks like; Chrome and Vivaldi

Layout from the pinned iride `SPEC.md` and `libiride/*.zig`: `IRIDE\0`, u16 version (1 still, 3 with
motion), image table of PNGs by side; version 3 adds offset/length/CRC of a motion block (u16
duration, u8 pieces, u8 tracks, u16 levels; 24 byte piece and track records; per level and piece a
zlib BGRA image). Light/dark/accent variants are complete Iride files appended behind an `IRVAR\0`
table. `build/iride-inspect.py` prints all of it.

- `chrome-ncz.iride`, `vivaldi-ncz.iride`, `chromium-ncz-sky1.iride`: version 3, 36 still images
  16..512 px, motion 980 ms, 9 pieces, 24 tracks (opacity, rotate, scale, tilt), 25 levels 32..256.
  They carry motion (the earlier strings scan could not see it: the motion is binary).
- Installed files: 250 regular `.iride` files (248 theme + Chrome + Vivaldi) and 59 alias symlinks;
  249 are version 3 with tracks, 1 is a still version 1 file (`dev.sinty.IT.iride`, upstream source
  without motion); 14 carry two variants.
- Decoded on the install with the shipped `libiride.so` (ctypes, no display): `iride_look`,
  `iride_motion`, `iride_prepare` and `iride_frame` succeed for Chrome, Vivaldi, computer-embedded
  and dev.sinty.Nearby at 48 and 96 px and return different frames over time; `iride_motion` returns
  -61 for the still dev.sinty.IT file, as specified.

### Settings

`dev.sinty.desktop`: animated-icons=true, reduce-motion=false, dock-icon-size=48,
dock-magnification=false, motion-duration-scale=1.0; gtk-enable-animations true; no power profile
daemon (so no power-saver profile). Not the cause; unchanged by this work, as are the dock pinned
list and the themes.

## What changed in this repository

- `assets/singularity/patches/<app>/0090-icons-carry-the-upstream-iride-app-icon.patch` for 57 app
  repositories: the upstream Iride source of the app icon, the static SVG of the same drawing, the
  `iride` option and the compile target, applied to the pinned commit. No application code. Generated
  by `build/gen-iride-app-icon-patches.py`; each header names the upstream commit and the pin.
- `build/singularity-iride-app-icons.sh` and `build/build-singularity.sh`: every app of `apps.txt`
  that defines the option gets `-D<app>:iride=enabled`; an empty list stops the build; after install
  each `<app-id>.iride` must be staged as a version 3 file next to its SVG, by name.
- `post-install/61-chromium-icon.sh`: the SVG and the Iride file of Chrome, Vivaldi and NCZ Chromium
  are also linked into `/usr/share/icons/Singularity/scalable/apps`. The Singularity theme (and its
  accent variants) is searched before hicolor and GTK merges a theme's directories over every data
  dir, so the packaged PNGs no longer win at 48 px scale 1 (or 64 px). Checked with GTK 4.24.1 on the
  install against a private copy of that layout: the lookup returned the theme SVG at 22, 44, 48, 64
  and 128 px at scale 1 and at 48 and 64 px at scale 2.
- `build/verify-installed-target.sh`: the installed image must have `<app-id>.iride` next to the SVG
  for the five first-party apps of the default dock, and the browser links in the Singularity theme.
- `build/iride-inspect.py` (inspector) and `build/check-iride-app-icons.py` (gate: for the dock
  pinned apps and the launcher apps, the file each Icon name resolves to at a size and scale, and
  whether libsingularity can animate it; `--require-pinned` fails otherwise). The gate's lookup model
  reproduces all the GTK results in the table above.
- Tests: `build/test-iride-app-icons.sh` (new), `build/test-chromium-icon.sh`,
  `build/test-installed-target-verifier.sh`.

Checked against the real pins: with the pinned `meson.build` and `meson_options.txt` of every
`apps.txt` app and the patch queue applied, the helper enables the option for 56 of the 59 apps
(singularity-demo, -nearby-app and -printers have no Iride source upstream) and expects 56 files, each
named after one of the 62 `dev.sinty.*` SVGs the payload installs. The six left without a hicolor
Iride file: `dev.sinty.Nearby`, `.Printers` and `.workspaces` (their icon comes from the Singularity
theme, which is searched first and has the Iride file), and `dev.sinty.demo`, `.browser-private` and
`.machines-snapshot`, for which upstream has no artwork. `singularity-pins.sh check-patches`: all 98
queue patches apply to their pins, the 57 icon patches included.

Running the gate on an installed machine:

    python3 build/check-iride-app-icons.py --theme Singularity-pink --scales 1,2 --require-pinned

On the 20261201 image this fails for all six installed pinned apps (five SVG-only, Chrome a PNG at
scale 1).

## What it takes to reach an image

The payload has to be rebuilt (`build/build-singularity.sh`, both architectures) and the new package
pinned in `manifests/singularity-payload.tsv`; the image gate added here fails on the current payload
by design. The rebuilt payload was not produced in this work.

## What remains upstream

Nothing has to be filed: the icon commits are on upstream main. The 0090 patches retire when the
app pins move to or past the commits named in their headers (a full app pin bump was not done here
because the newer app heads also carry code that expects a newer libsingularity, and that could not
be build-tested in this work). Two non-app icons (singularity-account-listening, singularity-lyrics)
are left to their own pin bumps. `dev.sinty.IT` is a still file upstream. Upstream could also make
the app `iride` options follow one superproject option; today each one must be enabled by name.

## NOT verified

- **Nothing was seen on a screen.** After an image with a rebuilt payload is installed, a person
  should: (1) hover each dock icon for a moment and click one: Files, Leafs, Write, Store and
  Calculator should each play a short motion (under 0.5 s) and settle on the still icon; (2) hover
  and launch Chrome in the dock and see whether its icon moves; (3) open the app launcher and hover
  app icons: first-party apps should move, third-party apps without an Iride file should not;
  (4) open Settings and watch the page header icons.
- Whether Chrome's icon moves on hover on the **current** 20261201 image at scale 2. The files, the
  lookup and the decode path say it can; the operator reported no motion anywhere. If Chrome does not
  move there, there is a further cause in the shell that this work did not find.
- That the 57 carried sources compile with the pinned iride compiler and that the payload build
  passes with the new options. No payload build was run (the build host for this work had no
  Zig 0.16 or GTK 4.22). `singularity-pins.sh check-patches` proves the patches apply to the pins;
  upstream builds the same sources with the same compiler commit.
- That each compiled app icon carries tracks (the build gate requires version 3; run
  `build/iride-inspect.py --summary <stage>/share/icons/hicolor/scalable/apps/dev.sinty.*.iride`
  on the rebuilt payload).
- The browser links on a scale 1 display: on a machine at 100% scale with the default 48 px dock,
  Chrome and Vivaldi should show the NCZ palette icon (not the stock one) and move on hover. Also
  check that Settings > Appearance lists each icon theme once (the new directory has no index.theme,
  and the shell and libsingularity only list directories that have one).
- arm64 (Sky1): nothing was inspected on an arm64 install. The NCZ Chromium icon gets the same link.
- Icon sizes above 256 device pixels never animate (libsingularity limit); not exercised on hardware.
