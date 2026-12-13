# NCZ-OS Cygnus 26.10 Unified Installer

## Goal and scope

The converged medium installs either a Desktop or Server profile from one image
per architecture. Both profiles use the same base filesystem image. Profile
layers and profile-specific setup are selected during installation. As of
2026-11-29 the opt-in converged build produces an online medium. A real
build and installation on each profile and architecture are still required
before promotion.

The measured amd64 base contains 7,240 packages and the arm64 base contains 806.
The same base.squashfs is used by both existing profiles. Desktop adds
desktop.squashfs (about 2.2 GB) and desktop-hotfix.squashfs (about 175 MB),
with desktop.overlay-manifest. Server adds ncz-assets-<arch>.tar.gz and
ncz-pool-<arch>.tar.gz.

## Profile model

The initial profile set is desktop and server; profile identifiers are
lowercase stable values and the model allows additional profiles later.

* desktop installs the desktop layer and its matching hotfix layer, then runs
  desktop-only setup such as graphical login, desktop branding, wallpaper,
  browser, and desktop boot-entry configuration.
* server installs the server asset and package archives and runs the console
  setup. It never fetches or extracts desktop layers and never runs desktop-only
  hooks.
* Both profiles share base.squashfs and can independently select the optional
  ncz-recovery management container (mgmt-container) and NCZRESCUE partition
  (rescue-partition).

The desktop toggle is no longer an optional component: profile selection
controls the desktop overlay and desktop-only hooks. The component dialog offers
only management container and rescue partition. Keep management-container
defaulted on for Desktop to preserve today's default outcome, but do not couple
it to the profile after the operator has seen the independent toggle. Keep the
existing profile-appropriate defaults for rescue partition. ncz_components=
continues to accept comma-separated tokens; the legacy desktop token is
accepted harmlessly and profile selection remains authoritative.

## Medium and payload layout

Each architecture medium carries one shared base pin and both profile pin sets. A pin
records every profile layer's relative file path, SHA-256 digest, and byte size.
The format uses one medium index plus `desktop.manifest.json` and
`server.manifest.json`. The medium-level manifest identifies the format and
base pin; each per-profile manifest identifies the exact ordered layer set.
Installer validation checks
the pin before extracting a layer. The server profile's manifest cannot include
desktop layer paths.

In self-contained mode, the medium includes base.squashfs and all layers in
both profile pin sets. The installer reads only the chosen profile's set.
In online mode, the medium carries the base pin and both profile pin sets.
Every pin includes the HTTPS URL, digest and byte size. The installer fetches
`base.squashfs` and the files listed for the selected profile and verifies
them before extraction. The installer's extraction tools, hooks, shared
runtime assets and the desktop installation's offline apt closure remain
on the medium. The root layers and the two server tarballs are separate files.

The existing MEDIUM_VARIANT=desktop|server marker remains on legacy media.
The converged medium uses MEDIUM_VARIANT=converged; it is the explicit
signal that enables profile selection.

## Installer dialogs and state

On a converged medium, the first operator dialog asks for Desktop or Server.
The choice may be supplied as ncz_profile=desktop or
ncz_profile=server; a valid value skips the dialog. An invalid value stops
the profile chooser with an error. Unattended installs with no profile key
default to Desktop; interactive installs see Desktop preselected. The KVM UI gate can walk the dialog with
NCZ_UI_CHECK_PROFILE=desktop|server.

The subsequent sequence is: profile, region, username, password, password
confirmation, options, partitioning method, and erase review. The options
dialog contains only management-container and rescue-partition. Both profiles
offer those two optional components. The current separate target-disk dialog
is retained only when more than one eligible non-media disk exists. With one
eligible disk, the erase review identifies it by model and size and a separate
selection adds no choice. The partitioning-method dialog combines filesystem
and method selection: guided whole-disk btrfs (recommended), guided whole-disk
ext4, or Advanced manual partitioning. Advanced reserves the ncz_partition=
guided|advanced preseed value; a later slice implements its behavior.
Telnet/SSH installer access and advanced partitioning are separate future
slices.

Single-disk guided installation therefore has eight visible screens, including
the profile choice. A multi-disk installation has nine, adding target-disk
selection. The UI step counter must derive its total from the path: 8 or 9 for
these cases. If guided selection becomes conditional in a later design, the
counter must likewise count only screens actually shown. The destructive erase
review remains mandatory on every interactive path.

The profile dialog prompts to choose an install profile before and after the
choice. Its frame brand, later dialog frame branding, boot-menu/rEFInd entry
text, and review-screen identity use the on-screen install text NCZ-OS 26.10
Cygnus. Product and release strings must continue to come from release.conf
through the existing UI identity path, with no new hard-coded release or
codename. Dialog text remains ASCII-safe for newt.

Existing single-profile media do not show the profile dialog. Their medium
variant sets the implicit profile and keeps the current sequence, content,
branding, and component behavior. The chooser writes the selected profile to
the d-i state and /tmp/ncz-profile; the shared preseed/profile-state.sh
helper exposes ncz_get_profile for later component and hook consumers.

## Fetching, extraction, and hooks

The installer resolves the profile before it fetches or extracts profile
payloads. The selected profile's pin set is the complete allow-list for layer
fetch and extraction. Desktop layers are never fetched or extracted for Server.
The common base is always installed.

The chosen profile is carried into target state alongside the existing
component record. Post-install hooks query that state. Hooks that configure
desktop services, graphical login, desktop branding, or desktop boot entries
must declare and enforce a Desktop profile requirement. Shared hooks continue
to run for both profiles. Server hooks must not install desktop packages as a
side effect.

### Downloaders and slow links

Profile layers are 0.6-2.1 GB each, and the installer cannot assume a fast or
steady connection. `preseed/ncz-fetch-payload.sh` downloads every pinned file
with one of two clients and accepts the result only after the size and sha256
checks, whichever client fetched it.

| Client | When | Behaviour |
|---|---|---|
| aria2c | First choice when the pinned static binary on the medium (`ncz-payload/aria2c-<arch>`) is present and answers `--version` | 4 range connections (1 MiB minimum split), its own retry and resume, 10 s connect limit, 30 s without data counts as a stall |
| wget | Fallback for every file, and the only client when aria2c is absent or does not run | Up to 6 attempts per file; the partial file is kept between attempts and resumed (`wget -c`); same connect and stall limits. GNU wget is used; a busybox with a wget applet works too |

Any aria2c failure (missing binary, cannot execute, non-zero exit, repeated
HTTP 429/503, a result that fails its size or sha256 check) moves that file to
wget. A partial file is discarded only when it cannot be the start of the
pinned file: it is larger than the pin, a complete file failed its sha256, the
server did not honour the resume request, or aria2c wrote it with several
connections (its segments are not one contiguous prefix). The install fails,
loudly, only after the retry budget is spent.

Settings (environment of the fetch helper; the defaults are what media use):

| Variable | Default | Meaning |
|---|---|---|
| `NCZ_FETCH_DOWNLOADER` | `auto` | `auto` uses aria2c when it runs, `wget` never starts aria2c, `aria2c` is `auto` plus a warning when no runnable aria2c is found |
| `NCZ_FETCH_CONNECTIONS` | `4` | aria2c connections per file, 1 to 8 |
| `NCZ_FETCH_PIN_TRIES` | `6` | attempts per file (wget attempts; aria2c tries per run) |
| `NCZ_FETCH_READ_TIMEOUT` | `30` | seconds without data before a transfer counts as stalled |
| `NCZ_FETCH_CONNECT_TIMEOUT` | `10` | seconds to connect or resolve |
| `NCZ_FETCH_RETRY_WAIT` / `NCZ_FETCH_THROTTLE_WAIT` | `3` / `20` | base wait between attempts, and after an HTTP 429/503 |
| `NCZ_FETCH_CONSOLE_BACKOFF` | `0` | `1` also prints `[FETCH] BACKOFF` lines on the serial and VT consoles |

**The payload host.** The helper has no host of its own: every URL comes from
the pin rows on the medium, and the build writes those from one setting,
`NCZ_DESKTOP_PAYLOAD_BASE_URL` (`--base-url` of `build/build-converged-online.sh`).
Moving the payload to another host is a change of that one value at build
time. Payloads are currently published on a Cloudflare R2 public bucket URL
(`r2.dev`), which Cloudflare documents as rate limited: it can answer HTTP 429
or throttle bandwidth. Both clients treat 429 and 503 as "wait, then retry":
the helper writes a `[FETCH] BACKOFF` line to the installer log and the fetch
transcript each time, drops aria2c to one connection, and never keeps an
error page as file data. Keep the connection count modest (the default 4) on
such a host.

**Measured on a slow link (2026-12-01).** Both clients were run through a
fault-injecting proxy (`tools/slowproxy.py`) in front of a real payload file,
three runs per case, on amd64 with a distribution aria2 1.37.0 (not the static
binary) and GNU wget:

| Case | Old settings (one attempt) | wget with retry and resume | aria2c, 4 connections |
|---|---|---|---|
| Plain 2 to 25 Mbit/s link | completes | same time | same time |
| 3 connection resets | fails | completes, 60 s | completes (54 s with 1 or 8 connections) |
| One 20 s stall | fails | completes, 47 s | completes, 27 s |
| Server ignores Range | completes | completes | completes |
| 250 ms round trip, 6 Mbit/s per connection | 45 s | 45 s | 12 s |

Retry with resume is what makes an unreliable link work. Several connections
do not make a bandwidth-limited link faster; they help when one connection
cannot fill the path (high latency, per-connection limits) and they hide a
stall on one connection. aria2c cost 0.2-1.4 % extra bytes and about 20 MB of
memory. Not measured: packet loss, whole multi-gigabyte layers, arm64, and the
installer environment itself.

**The aria2c binary.** `assets/fetch/aria2c-<arch>` is aria2 1.37.0 built
statically (musl, OpenSSL, zlib; HTTP and HTTPS only) by
`build/build-aria2c-static.sh` and pinned in `manifests/fetch-aria2c.tsv`.
`build/stage-fetch-aria2c.sh --check` verifies the committed binaries, and the
image writer refuses to build a converged medium when the binary for its
architecture is missing or differs from the pin. Nothing downloads it during
a build. For HTTPS it verifies the server against the CA bundle file of the
environment it runs in (`/etc/ssl/certs/ca-certificates.crt` first); when
there is none, aria2c fails closed and wget fetches the file. Its licence
texts and source pointers are staged under `ncz-payload/licenses/aria2c/`; see
[SOURCE-RELEASES.md](SOURCE-RELEASES.md).

Tests: `build/test-converged-fetch.sh` (stub clients),
`build/iso/tests/test-ncz-fetch-payload.sh` section 9 (the real helper behind
the proxy: resets, a stall, a damaged range, Range ignored, HTTP 429, and the
static aria2c), `build/test-fetch-aria2c.sh` (the pin gate) and
`tools/tests/test_slowproxy.py`.

## Build and gate changes

Run `build/build-converged-online.sh --arch amd64 --base-url HTTPS_PREFIX --plan`
to list the payload. Omit `--plan` on the build host to assemble the image.
Use a distinct, versioned prefix for each architecture because both use the
same layer filenames. `--run-dir DIR` selects the run directory. The
wrapper uses pinned sources and substrate and passes `--no-publish`.
`DIR/image.path` identifies the `-converged.img` file. `DIR/payload/`
holds the bytes to publish separately. No publish credentials are required.

`NCZ_VARIANT=converged` in `build/build-image.sh` selects online assembly
and the desktop build's kernel default. Set `NCZ_DESKTOP_PAYLOAD_BASE_URL`
to the published prefix. For `--arch both`, set distinct
`NCZ_CONVERGED_BASE_URL_AMD64` and `NCZ_CONVERGED_BASE_URL_ARM64`. These
architecture-specific variables also drive `build/image-ci-matrix.sh --converged`.
The writer uses the staged desktop node and the Magnetar archive packer in
one image assembly. The image receipt includes all three manifests, and the
collector verifies the exported bytes against them. The secret and provenance
gates check both profile sets. Build outputs stay local through the archive stage.

The KVM gate matrix is profile x architecture: Desktop/amd64, Server/amd64,
Desktop/arm64, and Server/arm64. Each architecture's gate installs the same
image once per profile using `ncz_profile=desktop|server`, then exercises
that profile in the interactive UI check. KVM serves the run's payload over
loopback and rewrites the download locations on disposable gate copies.
The delivered image retains its published HTTPS pins. Each gate compares
the installer's verified files with the selected profile's pins.

## SBOM and package accounting

Publish one SPDX SBOM for the shared base, one SPDX SBOM for each profile's
layers, and an installed-set SPDX SBOM for each profile and architecture.
The installed-set record is the base plus precisely the selected layers and
packages. Validate that the Server installed set contains no desktop packages
or desktop-layer packages, and that both installed sets can be reconstructed
from their base and layer SBOMs.

`build/sbom-profiles.sh` implements this. It measures the converged build
outputs with syft and writes, per architecture, `base.spdx.json`, one layer
set document per profile (`desktop-layers.spdx.json`, `server-layers.spdx.json`)
and one installed set per profile (`installed-desktop-<arch>.spdx.json`,
`installed-server-<arch>.spdx.json`). The layer sets are the desktop layer
squashfs files and the server asset and pool archives; the installed set is
the base plus precisely the layers of that profile, where a layer replaces the
base's entry for a package name.

The replacement is by package name, in both the layer set and the installed
set: the layers of a profile are the layers the profile installs, in that
order, and installing a layer replaces the entry of the layer before it for a
package name. Keying on the version as well would keep two versions of one
package, and the layer set would then disagree with the installed set the
same layers compose to.

The format is SPDX 2.3 JSON only. No other SBOM format is written, and a
document that is not SPDX 2.3 is refused on read.

Two rules are checked, and each is checked on its own:

* The Server installed set carries no desktop package. A package is
  desktop-only when the desktop profile carries it and neither the shared base
  nor the server's own layer set provides it. A package the shared base
  already has is not desktop-only: it is part of both profiles. The
  desktop-layer rule and the desktop-package-list rule are separate checks so
  that a leak is caught even when only one of the two sources names it.
  The layer rule compares the full package identity, name, version and
  architecture, and matches on the name as well, so that a desktop package
  reaches the server set neither at the layer's own version nor at another
  one. The package-list rule compares on the name, because a committed
  package list names a package without a version.
* Each installed set is reconstructible from its base and its layer SBOMs: the
  package sets, compared as name, version and architecture, must be equal.

Where the base and a layer both provide a package, the layer's record wins:
installing a layer replaces the base's entry for that package, so the
installed set carries the layer's version and metadata.

When the standalone SBOM tool's store is enabled, the installed-set
document of each profile is stored under the build store
studio-ops sbom-store at `<profile>-<arch>/<YYYYMMDD>.spdx.json` and
`<profile>-<arch>/latest.spdx.json`, mode 0600. The store is used only while
it is mounted; when it is not, the documents stay in the output directory and
the run still passes. `NCZ_SBOM_STORE` overrides the store root and an
explicitly empty `NCZ_SBOM_STORE` turns the store off.

Tool checks are fail-closed: a missing syft is a FAIL, never a skip. The
tool checks, the layer unpacking and the scratch directory follow the same
rules as the sibling scan gate `build/sbom-gate.sh`: the same environment
overrides, the same `syft dir:<tree> -o spdx-json=<out>` invocation, and
scratch that is off tmpfs and removed on exit.

A layer archive may or may not wrap its content in a single top-level
directory: the pool archive stores its members under `repo/`, while the
assets archive carries several top-level members (the base image next to the
rescue, firmware, kernel and branding directories). The scan level follows
the layout: a directory that holds exactly one entry and nothing else is
descended into, and the descent is bounded, so a chain of single-directory
wrappers cannot walk the scan root away. An archive with several top-level
members has no single wrapper, so the extraction directory is the scan root
and every member is found. The package set of a layer therefore does not
depend on how the archive happened to be packed.

Every flag that takes a value must be followed by one. A flag without its
value is a usage error, not a silently empty value.

## Simplification trade-offs

Combining root filesystem selection with partitioning method removes a screen
without removing either choice. Automatically using the only eligible disk
removes a redundant screen because the mandatory review names the actual disk;
the target-disk screen remains when the choice is real. Keeping username,
password, and confirmation separate follows the current cdebconf newt
interaction and makes the password confirmation explicit. Combining those
fields would require a different frontend and would make the password less
clear to review.

The options screen is retained because both optional components have
independent effects, including the rescue partition's effect on the partition
plan. The erase review is retained because it is the last readable summary
before disk changes. The automatically generated hostname remains automatic.

## Migration and rollback

The existing Desktop and Server builds remain available. Before promoting
the converged medium, build on Linux, run the four profile/architecture KVM
paths and compare installed sets with the existing variants. Publication of
the verified payload files and a fetch from their final HTTPS prefix are
separate release steps.

Rollback selects the existing desktop or server medium and its existing build
path. The shared base and old payload layouts remain readable during the
transition; no installed system needs an in-place profile conversion.

## Open questions

* Should Server default the management container on, or remain opt-in?
* Which versioned public payload prefixes will the operator use for each architecture?
* What retention period is required for old profile pin sets and their SBOMs?

## Assembly status

The chooser, persisted profile, online writer, selected-profile fetch and
extraction, per-profile boot and UI gate wiring, and build-time SPDX stage
are implemented. Fixture tests exercise the pins and stage handoffs. There
is no release verdict until Linux builds produce real images, scan the full
payloads and boot both profiles on amd64 and arm64.

## Medium manifest format

A converged payload directory contains one `medium.manifest.json` index and
`desktop.manifest.json` plus `server.manifest.json`. The index records the
format identifier and shared base pin, and maps each profile to its manifest.
Each profile manifest repeats the base pin and lists its layers in extraction
order. Every pin contains a relative path, SHA-256 digest, and byte size.
Every online pin also contains a URL. `build/converged-manifest.py`
creates the three files and validates that both profiles use the same base and
the server layer list has no desktop paths. The USB writer emits a
`profile-desktop.tsv` and `profile-server.tsv` projection of the same JSON
pins for d-i's shell fetcher. The low-level writer continues to accept
`--profile-set desktop,server --server-payload-dir DIR` for prebuilt archives
and self-contained fixtures. The online build exports both archives and the
base and desktop layers, including the optional complete hotfix pair.

## SBOM slice status

Implemented: `build/sbom-profiles.sh` generates the SPDX documents for the
shared base, the profile layer sets and the per-profile, per-architecture
installed sets; validates that the server installed set carries no desktop
package and that both installed sets are reconstructible from their base and
layer SBOMs; stores the installed sets under the sbom-store layout with mode
0600 when the store is mounted; and fails closed when syft is missing.
`build/test-sbom-profiles.sh` proves the rules against small SPDX fixtures
and against real squashfs layers, with a stub syft.

The online build writes its SPDX documents and gate receipts under the run
directory. It invokes profile generation with the external store disabled.
Grype reviews the measured base, desktop layers and server archives using
`build/sbom-accepted-risk.tsv`. Packages available in the server apt pool
are included in its supply-chain inventory. Only installed package records
contribute to the reconstructed installed set. Package changes made by
post-install hooks still need comparison with a booted target.
Generating and reviewing SPDX documents
from a real converged payload is pending the build-host run.
