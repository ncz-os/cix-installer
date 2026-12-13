# Online Desktop Installer (NCZ_DESKTOP_PAYLOAD=online)

Preview 4 feasibility for the r2h desktop image.

Today the desktop medium is self-contained: `base.squashfs`,
`desktop.squashfs` and `desktop.overlay-manifest` ride on the medium under
`/ncz-payload` (the amd64 image is ~7.2 GB). The Magnetar server medium already
has an ONLINE mode (`NCZ_SERVER_PAYLOAD=online`): the medium pins published
payload files in `ncz-fetch-payload.manifest` and the installer stub fetches
and sha256-verifies them at install time.

This document describes the desktop twin: `NCZ_DESKTOP_PAYLOAD=online`.

## What is fetched

The medium pins up to five published files (all in `file` mode):

| File | Role |
|------|------|
| `base.squashfs` | The root filesystem layer |
| `desktop.squashfs` | The desktop overlay layer |
| `desktop.overlay-manifest` | Whiteout/opaque manifest for the desktop layer |
| `desktop-hotfix.squashfs` | Optional hotfix delta over the desktop layer (pinned when the build produces it) |
| `desktop-hotfix.overlay-manifest` | Whiteout/opaque manifest for the hotfix layer (pinned with the hotfix) |

They are fetched into the writable staging root (`$TARGET/ncz-online/ncz-payload`)
exactly as the server `base.squashfs` is fetched, then extracted by the r159
debootstrap stub with the same bundled `sqtools` unsquashfs that still rides on
the medium. The hotfix applies in the same order (base, then desktop, then
hotfix) and with the same failure behaviour.

## What stays on the medium

Everything else is unchanged from the default desktop medium:

- `sqtools/` (the arch-matched static unsquashfs and its loader)
- `busybox-<arch>`
- `post-install/`, `preseed/`, `assets/` (all runtime assets)
- The offline apt closure (`dists/` + `pool/`)
- The patched debootstrap udeb

The medium saves the space of the root layers it publishes (~5–6 GB for amd64).

## Size saved

The published squashfs layers leave the medium. For amd64 Preview 4 (r2h) this
reduces the data partition from ~7.2 GB to ~1.5 GB, matching the server
medium's shape. When `desktop-hotfix.squashfs` is present it leaves the medium
with the others; when absent the medium is unchanged (it was never there).

## Failure modes

The failure behaviour is identical to the server ONLINE mode:

- **sha256 mismatch**: the fetched file is discarded, never installed.
- **Fetch failure**: bounded retries (10 attempts, exponential backoff up to
  30 s, 30-minute overall timeout), HTTP Range resume.
- **DNS/network failure**: loud `[FETCH]` lines on the serial console; the
  stub exits non-zero and no rootfs is installed.
- **Missing layer in the published set**: the build refuses at staging time
  (`build_ncz_payload_tree` checks all pinned files exist in the payload node:
  base, desktop and its manifest always; the hotfix and its manifest when the
  build produces them).

## Why https-only for releases

Release media never pin LAN or loopback URLs. The wrapper
(`build/build-desktop-online.sh`) refuses `--base-url` values that are not
`https://` and that match LAN patterns (`10.x`, `192.168.x`, `172.16–31.x`,
`127.x`, `localhost`, `.local`). The writer applies the same `_refuse_lan_url`
rule to every layer pin, so a build accidentally pointed at a gate alias or
build-host address fails with `FATAL` rather than shipping a medium that
installs nowhere.

## What is NOT done

- **Nothing uploads.** The build never publishes or uploads files. The
  `--base-url` must point to an operator-published location; the build only
  pins and verifies.
- **Nothing is published by the build tooling.** The release/publish pipeline
  is untouched.
- **No secrets.** No credentials are embedded in the manifest or the image.
- **No network in tests.** All tests run offline: unit tests use temporary
  fixtures, the shell test exercises argument parsing only, and the writer
  never contacts the pinned URL.

## Installer side

The r159 debootstrap stub needs no change. It already probes for
`base.squashfs` in four mount points; when absent, it finds the
`ncz-fetch-payload.sh` helper on the medium, runs it with the pinned manifest,
and sets `SQDIR` to the fetched staging directory. The stub then extracts
`base.squashfs` and applies `desktop.squashfs` with its overlay manifest from
`$SQDIR`, exactly as it does from `/cdrom/ncz-payload`. It applies the hotfix
from `$SQDIR` too (`HOTFIX_ROLE="$ROLE-hotfix"`, lines 394-437 of
`build/iso/patch-debootstrap-stub.py`), so `desktop-hotfix.squashfs` and
`desktop-hotfix.overlay-manifest` fetched into the same staging tree are found
and applied with the same extraction order (desktop, then hotfix) and the same
failure behaviour (`FATAL` on a missing manifest or extraction error). The
`ncz-fetch-payload.sh` helper downloads every manifest row into `$DEST_DIR`,
so all pinned files land beside it for the stub to read.

## Tests

- `build/test-desktop-online-release.sh` — wrapper argument checks (https-only,
  no publish, correct env vars).
- `build/iso/tests/test_desktop_online_payload.py` — plan/manifest unit tests
  (sha256 pins, LAN URL refusal, missing-layer refusal, deterministic manifest,
  hotfix pinned when present and absent when not).
- `build/iso/tests/test_stage_payload_desktop_guard.py` — extended with the
  online pairing guard (all three layers required together; missing any one
  refuses the build; hotfix present pins all five, absent keeps three).
- `build/iso/tests/test_forky_provenance_desktop_hotfix.py` — the desktop
  online medium layer rule: hotfix pinned and absent from the medium passes,
  hotfix on the medium fails, hotfix absent passes, hotfix pinned but missing
  from the payload dir fails.
- `build/test-no-lan-urls.sh` — extended to cover the desktop refusal path.

Run:

```bash
bash build/test-desktop-online-release.sh
python3 -m pytest build/iso/tests/test_desktop_online_payload.py -q
python3 -m pytest build/iso/tests/test_stage_payload_desktop_guard.py -q
python3 -m pytest build/iso/tests/test_forky_provenance_desktop_hotfix.py -q
bash build/test-no-lan-urls.sh
```
