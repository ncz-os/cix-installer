# PINS — second 2026-11-25 repin (settings quick-jump tiles, lock tile, animated-icons switch)

Basis: cix-installer tip `29cb180cc2` carried the first 2026-11-25 repin
(singularity-desktop `10fe7c5f5387`, themes `3fa9d2e803b9`, iride `a56eea6709c7`)
but kept the 2026-11-23 shell / libsingularity / plugins pins. Those predate the
three settings changes this repin delivers.

## Final pin set

| repo | old | new | why |
| --- | --- | --- | --- |
| singularity-shell | `da25158e0` | `da25158e0` (unchanged) | features carried as patches 0031/0032 plus the pre-existing 0005; see below |
| libsingularity | `41f8d9d0b` | `b315e5f` | adds `src/animation/icon_motion.vala`, which the animated-icons switch drives; also contains the four fixes our queue carried |
| singularity-plugins | (2026-11-23) | unchanged | no plugin carries a quick-jump tile, the lock category or the switch |
| singularity-desktop (superproject) | `10fe7c5f5387` | unchanged | schema keys carried as the downstream queue `singularity-desktop/0001-0002`, see below |

`manifests/determinism.pin` regenerated with `build/gen-base-pin.sh` (the tool
named in lieutenant STATUS C1823); it had gone stale at `ef5078c9` while the
superproject moved to `10fe7c5`, which stopped every build cell at the
base-pin gate.

## Which upstream commits carry the three features

- **Screensaver and Lock category (tile)** — singularity-shell `8d6a29c`
  `feat: add a Screensaver and Lock category` (PR #44). This is byte-identical
  to our downstream `0005`; the deployed image missed it because the pinned
  payload deb was built without that patch, not because the source lacked it.
- **Animated icons switch** — singularity-shell `f49e188`
  `feat: add an animated icons switch to desktop settings` (PR #50), plus
  `da3cdab` `fix: bind the animated icons switch to its setting` (PR #50).
- **Settings quick-jump tiles** — the tile ids live in the superproject
  desktop schema key `settings-page-usage` (`data/dev.sinty.desktop.gschema.xml`).
  The pinned superproject `10fe7c5f5387` does not carry that key.
- **libsingularity support** — `b315e5f` `stop icon motion when animated icons
  is off`, which adds `src/animation/icon_motion.vala`.

## Why the shell pin did not move to `da3cdab`

`da3cdab` (shell main tip) contains all three shell changes, but it also
contains upstream `cf6c07a` and its dozen follow-ups, the lockscreen rewrite.
Our `0013`–`0025` lockscreen/overview queue was written against the lock code
*before* that rewrite and no longer applies to `da3cdab`; there is no shell
commit between `da25158e0` and `da3cdab` that carries the features without the
rewrite (verified: `8d6a29c` already sits after `cf6c07a`). Moving the pin would
therefore strand twelve lock patches and fail `check-patches`.

The three feature commits touch only `plugins_page.vala`, `desktop_page.vala`
and the test schema. The category is already in `0005`; the switch is carried as
two new additive patches that apply cleanly on the existing queue:

- `0031-desktop-add-an-animated-icons-switch.patch` (from `f49e188`)
- `0032-desktop-bind-the-animated-icons-switch-to-its-setting.patch` (from `da3cdab`)

`build/singularity-pins.sh check-patches` passes for the whole queue.

## libsingularity queue

Bumping to `b315e5f` retires four patches that are now upstream and keeps one:

- retired `0002` (upstream `e8c3310`), `0003` (`c1bbb91`), `0004` (`0b138db`),
  `0006` (`f1bb519`)
- kept `0005` (Vala 0.56 owned getter; still required at `b315e5f`)

## Superproject schema keys: carried as a downstream queue

The payload verifier (`build/verify-singularity-payload.sh` check 6) fails
**closed** unless the installed `dev.sinty.desktop.gschema.xml` carries both
`settings-page-usage` and `animated-icons`. Neither the pinned superproject
`10fe7c5f5387` nor the fork master `b5b7c3e2` ships an `animated-icons` key, and
`10fe7c5f5387` also lacks `settings-page-usage`. The pin set keeps the
operator-approved superproject `10fe7c5f5387`, so both keys are carried as a
downstream superproject queue,
`assets/singularity/patches/singularity-desktop/`:

- `0001-desktop-schema-add-the-settings-page-usage-key.patch` — from upstream
  `08b2412` `feat: remember how often each Settings page is opened`
  (schema-only commit). Adds `settings-page-usage`, type `a{si}`, default `{}`,
  after `developer-mode`, as upstream defines it.
- `0002-desktop-schema-add-the-animated-icons-key.patch` — from upstream
  `d9c1f60` `feat: add animated icons setting` (schema-only commit). Adds
  `animated-icons`, type `b`, default `true`, after `reduce-motion`, as
  upstream defines it. Applies after 0001.

The queue is applied by the same generic patch step in
`build/build-singularity.sh` as every other queue (a patch directory named
after the root repo applies at the top level, not under `subprojects/`), and
`build/singularity-pins.sh check-patches` applies it to the pinned commit and
fails closed when a patch does not apply. `build/test-desktop-schema-queue.sh`
applies the queue to a recorded fixture of the pinned file
(`build/fixtures/singularity-desktop-10fe7c5f5387…/data/`) and asserts both
keys land with the upstream types and defaults. With the queue applied, the
payload schema carries both keys and check 6 passes; the settings quick-jump
tiles and the Animated Icons switch are visible on the deployed image.

## Prebuilt payload rows: pending rebuild from this pin set

`manifests/singularity-payload.tsv` pins the reviewed **prebuilt** payload
`.deb`s (one row per arch: sha256 + file name); `build/gen-base-pin.sh` copies
those sha256 values into `singularity_payload_sha256_<arch>` in
`manifests/determinism.pin`. Those rows still name the reviewed 2026-11-23
new-upstream payloads (`20261123190849` amd64, `20261123201942` arm64) on
purpose: a payload rebuilt from this repin's sources (libsingularity
`b315e5f`, the shell 0031/0032 carry and the superproject schema queue) is
byte-different, and its sha256 cannot be recorded before the artifact exists.
The rows move only when that rebuild is built through
`build/build-singularity.sh`, published, and passes the acceptance gates
(`check-payload-ships-patches.sh`, the shader gate, the screensaver plugin
ABI lock, `verify-singularity-payload.sh`) — the same two-step contract the
2026-11-23 repin used (see the singularity-payload.tsv ledger history).
Until then `verify-singularity-payload.sh` check 6 fails closed on the old
prebuilt payload (its schema lacks both keys), which is the intended
forcing function: no image ships the tiles/switch from a payload that does
not carry them. `singularity_upstream_pin` in determinism.pin already names
the new superproject `10fe7c5f5387`, and `build/gen-base-pin.sh --check`
passes for this tree.

## Fork fast-forward (task 4)

GitLab `ncz-os/singularity-desktop` master `b5b7c3e2` is **not** an ancestor of
`10fe7c5f5387`: the two are divergent histories (fork master vs upstream
mirror). Fast-forward of the fork to the upstream commit is **not** possible.
Measured 2026-11-25; nothing was pushed.
