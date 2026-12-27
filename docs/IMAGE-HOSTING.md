# Release image hosting

NCZ-OS release images are published in more than one place so a download
never depends on a single host.

| Where | Role | What is there |
|---|---|---|
| GitHub Releases (`github.com/ncz-os/cix-installer/releases`) | Main download page; the README and release notes link here | The current release as release files: per architecture the desktop and server parts and checksum files, followed by `SHA256SUMS-<arch>`; then `ncz-join-image.sh`, `SHA256SUMS` and `NOTES.md` |
| GitLab release + generic package registry (`gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest`) | Second download location; GitLab is the canonical project | The same release: the same files, stored in one generic package per architecture plus a common package, and linked from the GitLab release of the same tag in an `amd64/` and an `arm64/` folder |
| Object storage | Fallback for heavy download traffic | The same files, linked from the release notes when used |

The files are byte-identical in every location, so the same checksum files
check a download from any of them, and `ncz-join-image.sh` works
the same way on files from any source (see the release notes for the steps).

## Release pages

**One release page per forge, always.** Each of GitHub and GitLab has exactly
one release object: the current release. When a new release is published,
the previous release pages are removed on both forges. Git tags are kept for
every release, so the source of any release stays at its tag.

The two pages are at parity: the same tag, the same title, the same notes,
the same files (names, sizes, sha256, in the same order), the same checksum
files and join script, and the same status wording. GitHub hosts the files
as release assets; GitLab hosts them in the generic package registry and
links them from the release. Apart from the release files, the GitHub
repository is a mirror of GitLab.

A preview release (a tag matching `*-preview*`, such as `v26.10-preview2`)
is a **pre-release on GitHub**. GitHub never treats a pre-release as the
"latest" release: `/releases/latest` and `/releases/latest/download/<file>`
skip it and reach the last full release, or nothing once that page is
retired. So the GitHub links below do not use `/releases/latest`: the
releases page itself (`/releases`) lists the one release, and file links name
the current tag.

GitLab has no pre-release flag. The GitLab release of a preview is a normal
release with "Preview" in its title and notes. It is never published as an
"upcoming" release (a `released_at` date in the future), because
`-/releases/permalink/latest` skips upcoming releases.

The source offer for the GPL code in an image lives in the release notes,
in [SOURCE-RELEASES.md](SOURCE-RELEASES.md) and in the git tags; it does not
depend on older release pages.

### Preview 5: converged online images

Preview 5 has one converged image per architecture
(`ncz-os-<arch>-<date>-<build>-converged.img`, `docs/converged-image.md`)
instead of a Desktop and a Server image. The image carries pins; the system
files are fetched from the public payload base at install time
(`<base>/payload/<date>-<short>-converged-<arch>/`), so that prefix must be
uploaded and return 200 with the receipt sizes before the image is released.
Its downloads are single `.img.zst` files on the project's public image
storage (`https://pub-137df3df91234616955cd2dcdfac74ac.r2.dev/preview5-20261212/`) (the Preview 5 files were removed on December 27, 2026), because each is over the 2 GiB
release-file limit of GitHub. They are not release assets: the release pages
carry `NOTES.md`/`SHA256SUMS` only and link to the storage URLs. Stage this
with `tools/stage-remote-release.sh` (see "Remote-image releases" below).

There is exactly one release page per forge. `tools/sync-release-pages.sh`
publishes the new page and retires every other release page; see the script
usage text for the order of operations.

### Remote-image releases

```sh
tools/stage-remote-release.sh --out staged-preview5 --images REMOTE-IMAGES.tsv \
  --notes NOTES.md --title 'NCZ-OS 26.10 "Cygnus" Preview 5'          # dry run
```

`REMOTE-IMAGES.tsv` has one tab-separated row per image: architecture,
`.img.zst` name, its bytes and sha256, raw `.img` name, its bytes and sha256,
and the https download URL. The tool checks the notes show every URL and both
checksums and stages `REMOTE-IMAGES.tsv`, `SHA256SUMS` (the raw images),
`NOTES.md`, `TITLE` and `PRERELEASE`. `tools/sync-release-pages.sh` accepts
such a folder (no parts, no join script) and publishes the same notes to both
forges. Nothing is uploaded to the storage by these tools.

### Release layout

Releases made of split parts (before Preview 5) include desktop and server
images for amd64 and arm64 on one release page per forge. GitHub lists flat assets. GitLab uses
`<arch>/<file>` link names and stores both flavors in `ncz-os-image-<arch>`.
The parity check compares GitLab names with the folder removed.

Both pages use the same order. Within amd64, list the desktop parts,
`PARTS-amd64-desktop.sha256` and `SHA256SUMS-amd64-desktop`, then the same
files for server, then `SHA256SUMS-amd64`. Repeat the order for arm64.
Finish with `ncz-join-image.sh`, `SHA256SUMS` and `NOTES.md` from
`ncz-os-image-common`. Each architecture package also contains a copy
of the join script. The release page links the common copy.

`SHA256SUMS-<arch>` concatenates that architecture's flavor files in
desktop, server order. `SHA256SUMS` concatenates the architecture files
in amd64, arm64 order. Each flavor file has two standard sha256sum entries
in staging order, the raw `.img` and the unsplit `.img.zst`. The image audit
uses the raw image hashes. A release requires all four images and their
checksum files. The join script also reads older layouts with unflavored
part and checksum names.

Stage into a new directory with GNU coreutils and zstd:

```sh
tools/stage-release.sh --out staged-parts \
  --amd64-desktop amd64-desktop.img --amd64-server amd64-server.img \
  --arm64-desktop arm64-desktop.img --arm64-server arm64-server.img
```

Each input requires a sibling `<image>.sha256` file. Staging verifies the
first field against the input image and ignores the build path in the
sidecar. By default the command prints the planned files and verified
hashes. Add `--apply` to write them. Use `--allow-partial` to stage a subset
for testing. The script uses zstd with all
available threads and defaults to level 10 (`--level`) and 1900 MiB parts
(`--part-size-mib`). It takes the date and build from an input named
`ncz-os-<arch>-<date>-<build>[-<flavor>].img`. Other names use the UTC
staging date and the first 12 hex digits of the raw image SHA-256.

    <staged>/<arch>/ncz-os-<arch>-<date>-<build>-<flavor>.img.zst.part-NN
    <staged>/<arch>/PARTS-<arch>-<flavor>.sha256
    <staged>/<arch>/SHA256SUMS-<arch>-<flavor>
    <staged>/<arch>/SHA256SUMS-<arch>
    <staged>/ncz-join-image.sh
    <staged>/SHA256SUMS

Add `NOTES.md`, `TITLE` and, where needed, `PRERELEASE` after staging.
To join a download, put the desired parts and both flavor checksum files
with the join script in one directory. Run `sh ncz-join-image.sh [arch] [flavor]`.
A single architecture or flavor is auto-detected.

### Stable addresses

Documentation, the README, the website and release notes link only to
these addresses:

| What | GitHub | GitLab |
|---|---|---|
| Release page | `https://github.com/ncz-os/cix-installer/releases` (lists the one release) | `https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest` |
| A small file | `https://github.com/ncz-os/cix-installer/releases/download/<current tag>/<file>` | `https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest/downloads/<file>` |
| A flavor's checksum files | `https://github.com/ncz-os/cix-installer/releases/download/<current tag>/PARTS-<arch>-<flavor>.sha256` (and `SHA256SUMS-<arch>-<flavor>`) | `https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest/downloads/<arch>/PARTS-<arch>-<flavor>.sha256` (and `<arch>/SHA256SUMS-<arch>-<flavor>`) |
| An image part | take the name from `PARTS-<arch>-<flavor>.sha256` or the page | `https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest/downloads/<arch>/ncz-os-<arch>-<flavor>.img.zst.part-NN` |
| Screenshots | `https://raw.githubusercontent.com/ncz-os/cix-installer/main/docs/screenshots/...` | `https://gitlab.com/ncz-os/cix-installer/-/raw/main/docs/screenshots/...` |
| Source of a release | `https://github.com/ncz-os/cix-installer/tree/<tag>` | `https://gitlab.com/ncz-os/cix-installer/-/tree/<tag>` |

The GitLab addresses never change. The GitHub file addresses carry the
current tag, recorded in `docs/releases/current-tag`; at release time
`tools/refresh-release-links.sh --tag <tag> --apply` rewrites every GitHub
`/releases/tag/<tag>` and `/releases/download/<tag>/` link in `README*.md` and
`docs/` to the new tag and updates that file, and the result is committed
with the release. In the release notes the tag is filled in when the notes
are published (below), so `NOTES.md` itself has no tag.

`<file>` is one of `SHA256SUMS`, `ncz-join-image.sh` and `NOTES.md`; those
names and the checksum names above are stable. GitLab also keeps the
combined alias `/<arch>/SHA256SUMS-<arch>`. The image parts carry the build in their names
(`ncz-os-<arch>-<date>-<build>-<flavor>.img.zst.part-NN`). On GitLab each part link
also has a stable direct path without the build
(`<arch>/ncz-os-<arch>-<flavor>.img.zst.part-NN`), so the GitLab address above never
changes. GitHub has no aliases for release files: a second, stable-named copy
of every part would double the stored bytes, so on GitHub users take the
part names from `PARTS-<arch>-<flavor>.sha256` or from the page.

`tools/check-release-links.sh` (run by `make lint-platform`) fails, in
`README*.md` and `docs/`, on:

* GitHub `/releases/latest` and `/releases/latest/download/...`;
* a GitHub `/releases/tag/<tag>` or `/releases/download/<tag>/...` link, or a
  GitLab `/-/releases/<tag>` link, for any tag but the current one;
* a release file address whose name is not one of the stable names above;
* a package file link (the kernel source packages linked from
  `kernel-source/` are not release files and are not affected).

### Release notes and screenshots

The staged release folder holds the notes as `NOTES.md` (start from
[releases/release-page-template.md](releases/release-page-template.md)),
with one section per architecture and a Desktop or Server subsection for
each included image. Each subsection includes its raw image SHA-256 and
`sh ncz-join-image.sh <arch> <flavor>` command. Store the title as `TITLE`
(one line) and the GitHub pre-release flag as
`PRERELEASE` (`yes` or `no`; optional for a preview tag, which is always a
pre-release). `NOTES.md` uses the GitLab forms of the links above; the
GitHub page gets the same text with those links in their GitHub form (the
release page as `/releases`, files as `/releases/download/<tag>/<file>` with
the part aliases resolved to the real part names), and the parity check
compares the two with the link forms normalised.
`NOTES.md` is also attached as a release file.

Screenshots shown on the release page are files in `docs/screenshots/<release>/`
on `main`, referenced by their absolute raw URL (a relative image path does
not render on a release page). Both forges render the other's raw URLs
too, through their image proxies, but each page uses its own forge's URL.
Before a screenshot is committed:

* the name says what it shows, numbered for order: `NN-what-it-shows.png`;
* nothing on screen names a host, an IP address, a user name, an e-mail
  address, a serial number, a MAC address or a network name (check terminal
  prompts, window titles, notifications, the login screen user list,
  network and Bluetooth menus, file paths and `About` pages);
* no private wallpaper, document or browser tab is visible;
* metadata is stripped (`exiftool -all= file` or equivalent).

### Retention

* **GitLab** keeps the image files of the current release only: publishing
  runs `tools/publish-release-gitlab.sh --prune-old` (keep 1), which deletes
  older versions of each of `ncz-os-image-amd64`, `ncz-os-image-arm64` and
  `ncz-os-image-common` separately (the version just published is always
  kept), every version of the older single `ncz-os-image` package, and the
  release links that pointed at a deleted version. Other packages (the
  kernel source packages) are never touched.
* **GitHub** keeps the files of the current release, which are exactly the
  staged set; removing the previous release page removes its files. A file
  that must stay reachable after its release is replaced is linked from the
  current release notes to a permanent home (the tag's source tree, the
  kernel source packages), not kept on an old release page.
* Git tags are kept on both forges unless the operator decides otherwise.

### Tools

`tools/check-release-parity.sh` (read-only) compares the two release pages:

    tools/check-release-parity.sh --tag v26.10-preview2
    tools/check-release-parity.sh --tag v26.10-preview2 --quick       # names and sizes only
    tools/check-release-parity.sh --tag v26.10-preview2 --release-dir <staged-folder>

It fails (exit 1, with a readable difference) when either forge has more
than one release page or none for the tag; when the files are not in the
release layout (per-architecture groups in the canonical order, the GitLab
folder names, link types, packages and stable paths); when the title, the notes
(link forms normalised), the GitHub draft/pre-release state or the stable
addresses differ from what is expected (the GitHub releases list must hold
only the tag; GitLab `permalink/latest` must resolve to it); when either
body links to another release; when the file lists, sizes
or sha256 differ (GitHub API digests, GitLab registry checksums; a file
without an API digest is downloaded and hashed); when a GitLab link is not
a package file of the project or its direct path is not the stable alias;
when any file other than the parts differs byte for byte between the two
pages, `SHA256SUMS` is not `SHA256SUMS-amd64` followed by `SHA256SUMS-arm64`,
or a `PARTS-<arch>-<flavor>.sha256` does not list exactly that flavor's parts on
the page; when the notes lack a section per architecture (amd64 first) with
the raw image sha256 and join command in each flavor subsection; or when
the screenshot sets differ or a screenshot does not answer HTTP 200 with the sha256 of the repository file.

`tools/sync-release-pages.sh` publishes a staged release folder to both
pages and retires every other release page. It is a dry run unless given
`--apply`, and `--apply` also needs `--operator-approved <file>` (a file
naming the tag) and `--audit-ok <file>` (a `PASS <sha256>` line for every
raw image in `SHA256SUMS`, no `FAIL` line), so it cannot publish unattended or
publish an image that did not pass the image audit. It never creates, moves
or deletes git tags; the tag must exist on both forges first. A preview tag
is published as a GitHub pre-release (`PRERELEASE` may be omitted; `no` is
refused); any other tag needs `--allow-prerelease` to be a pre-release.
After retiring, it reads both release lists back and requires exactly one
release, the tag, on each, the GitHub pre-release flag as staged and the
GitLab release not "upcoming".

    tools/sync-release-pages.sh --dir <staged-folder> --tag v26.10-preview2
    tools/sync-release-pages.sh --dir <staged-folder> --tag v26.10-preview2 --apply \
        --operator-approved <approval-file> --audit-ok <audit-file>

Order of work: local checks (the release layout, parts, names, size limits,
the architecture sections of the notes, notes links, screenshots present), the gates, GitLab (`publish-release-gitlab.sh
--prune-old`), GitHub (release, then files in the canonical order, each
verified by size and sha256), a parity check that ignores the other
releases, retirement of every other release object on both forges, and a
final full parity check. The dry run prints every upload, update, deletion
and each release page that would be retired.

### Cutover to a new release

The new release tag is named by the operator and created at the final
image source commit before publishing. Then:

1. Upload the new files: `sync-release-pages.sh --apply` publishes the new
   release on GitLab and on GitHub.
2. Parity: the tool checks the two new pages (other releases ignored).
3. Retire: the tool removes every other release page on both forges, with
   their files on GitHub and their links on GitLab. Tags are kept, so
   `/tree/<tag>` source links keep working.
4. Final parity: the tool checks again, now including "one release page per
   forge" and the stable addresses (GitHub: the releases list holds only the
   tag; GitLab: `permalink/latest` resolves to it).
5. Refresh the documentation links:
   `tools/refresh-release-links.sh --tag <tag> --apply`, check with
   `make lint-platform`, and commit (GitLab first, then the GitHub mirror
   sync).

Run `check-release-parity.sh --tag <tag>` again afterwards from any machine.

### Release checklist

1. Images built, gated and audited; the audit result is written as
   `PASS <sha256> <image>` lines.
2. The operator names the tag; the tag is pushed to GitLab at the image
   source commit. The filtered GitHub sync (`tools/sync-github-mirror.sh`,
   [GITHUB-SYNC.md](GITHUB-SYNC.md)) then pushes the tag to GitHub, where it
   points at the filtered copy of that commit. Check that the tag is on GitHub
   before any GitHub release step: a release created for a tag GitHub does
   not have yet makes GitHub create the tag itself, at the wrong commit.
3. Staged folder in the release layout: `amd64/` and `arm64/` with their
   parts, `PARTS-<arch>-<flavor>.sha256`, `SHA256SUMS-<arch>-<flavor>` and the combined `SHA256SUMS-<arch>`; `ncz-join-image.sh`,
   `SHA256SUMS`, `NOTES.md` (one section per architecture) (from the template, screenshots committed on `main` and
   checked against the privacy list), `TITLE`, `PRERELEASE`.
4. `tools/check-release-links.sh --current-tag <tag> --files <staged-folder>/NOTES.md`
5. `tools/sync-release-pages.sh --dir <staged-folder> --tag <tag>` (dry run);
   read the plan, including the release pages it will retire.
6. The operator writes the approval file; run again with `--apply`.
7. `tools/check-release-parity.sh --tag <tag>` passes.
8. `tools/refresh-release-links.sh --tag <tag> --apply`; commit the changed
   README/docs links and `docs/releases/current-tag`.

## Downloading from GitLab

Open <https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest>
and download the files in the folder of your architecture (`amd64/` or
`arm64/`: the parts, `PARTS-<arch>-<flavor>.sha256`, `SHA256SUMS-<arch>-<flavor>` and the combined `SHA256SUMS-<arch>`) plus
`ncz-join-image.sh`. Each file also has a stable direct
address (see [Stable addresses](#stable-addresses)):

    https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest/downloads/<file>
    https://gitlab.com/ncz-os/cix-installer/-/releases/permalink/latest/downloads/<arch>/<file>

which redirect to the release of the current tag and then to the package
file in the registry. One architecture's whole folder is also the generic
package `ncz-os-image-<arch>` (with a copy of the join script) on the
project's package registry page. No account or token is needed to download from the
public project.

## Publishing a release to GitLab

`tools/sync-release-pages.sh` runs this step for a release; it can also be
run on its own. `tools/publish-release-gitlab.sh` takes a staged release
folder in the release layout and an existing tag:

    tools/publish-release-gitlab.sh --dir <staged-folder> --tag <tag> --dry-run
    tools/publish-release-gitlab.sh --dir <staged-folder> --tag <tag> --notes <notes.md> --prune-old

What it does, in order:

1. Checks the folder against the release layout: every part against its
   `PARTS-<arch>-<flavor>.sha256`, no unlisted or misplaced part, `SHA256SUMS` equal
   to the per-architecture files, and no file over the registry's per-file
   limit (5 GiB on GitLab.com; override with `NCZ_GITLAB_MAX_FILE_BYTES`).
   Nothing is sent if a check fails.
2. Confirms the tag exists. The tool never creates tags; push the tag first.
3. Uploads the files to the generic packages `ncz-os-image-amd64`,
   `ncz-os-image-arm64` (each with a copy of `ncz-join-image.sh`) and
   `ncz-os-image-common`, version = the tag without a leading `v` (override
   with `--package` / `--version`). The sha256 the registry reports for each
   upload must equal the local one (up to three attempts). Files already
   present with the same sha256 are skipped, so a re-run only sends what
   changed; older copies of a re-uploaded file name are removed so each name
   resolves to exactly one verified file.
4. Creates the GitLab release for the tag, or updates its title and notes,
   and adds or updates one asset link per file in the canonical order: the
   `amd64/` and `arm64/` folders (type package), then the common files (type
   other), each with the stable direct path from [Release layout](#release-layout).
   Links of the release that are not in the staged set are removed.
5. With `--prune-old`, deletes older versions of each package separately,
   keeping the newest `--keep N` (default 1, so only the release just
   published stays on GitLab), deletes the older single `ncz-os-image`
   package, and removes the asset links of older releases that pointed at a
   deleted version.

`--dry-run` makes no change: it runs the local checks and, when a token is
available, reads the current registry and release state and prints every
upload, release change, link change and deletion it would make.

### Token

The token needs the `api` scope on the project. It is never passed on a
command line and never printed. The tools read it, in this order, from:

* `NCZ_GITLAB_TOKEN_HELPER` - a command run with no arguments that prints the
  token on stdout (the same idea as `GIT_ASKPASS`);
* the environment variable whose name is in `NCZ_GITLAB_TOKEN_VAR` (default
  `GITLAB_TOKEN`).

The GitHub token of `check-release-parity.sh` and `sync-release-pages.sh`
is read the same way from `NCZ_GITHUB_TOKEN_HELPER` or the variable named in
`NCZ_GITHUB_TOKEN_VAR` (default `GITHUB_TOKEN`); it needs write access to the
repository's releases (`contents: write`) for `--apply`. Without tokens the
parity check reads both public projects anonymously.

Tokens reach `curl` on stdin as a config file, so they are not visible in
the process list. Files are always downloaded without a token.

### Other settings

| Variable | Default | Meaning |
|---|---|---|
| `NCZ_GITLAB_API` | `https://gitlab.com/api/v4` | GitLab API base |
| `NCZ_GITLAB_PROJECT` | `ncz-os/cix-installer` | project path or numeric id |
| `NCZ_GITLAB_MAX_FILE_BYTES` | `5368709120` | per-file size limit checked before upload |
| `NCZ_GITHUB_REPO` | `ncz-os/cix-installer` | GitHub repository |
| `NCZ_GITHUB_API` | `https://api.github.com` | GitHub API base |
| `NCZ_GITHUB_MAX_FILE_BYTES` | `2147483648` | GitHub release file limit (files must be smaller) |
| `NCZ_RELEASE_APPROVAL_FILE` | - | default for `--operator-approved` |
| `NCZ_RELEASE_AUDIT_FILE` | - | default for `--audit-ok` |

### Limits that matter for a release

* GitHub limits release assets to 2 GiB per file, which is why images are
  split into parts; the same parts are used on GitLab.
* GitLab.com accepts generic package files up to 5 GiB each. The package
  registry does not count toward the project repository size limit.
* With `--prune-old` and the
  default `--keep 1`, GitLab holds only one release's worth of image files.
* GitLab.com rate-limits package registry requests to 1,000 per minute per
  IP address; downloading one release is a handful of requests.

## Tests

`build/test-stage-release.sh` stages four small images and rejoins them,
checks both levels of combined checksums, and exercises selection,
overwrite protection and checksum failures.

`build/test-publish-release-gitlab.sh` runs the GitLab publisher against a
mocked `curl` (no network): dry runs make no change, uploads go to one
package per architecture plus the common package and are verified by
sha256, layout errors (a bad, unlisted, misplaced or wrong-architecture
part, a missing file, a combined `SHA256SUMS` that does not match), an
oversize file or a missing tag stop the run before any change, re-runs skip
unchanged files, links sit in `amd64/` and `arm64/` folders in the canonical
order with stable direct paths, stale links are removed, `--prune-old` keeps
the newest versions of each package, removes the old single package and
stale links and never touches the kernel source packages, and the token
never appears in `curl`'s arguments or in the output.

`build/test-release-parity.sh` runs `check-release-parity.sh`,
`sync-release-pages.sh` and `check-release-links.sh` against a mocked GitHub
and GitLab (no network): matching pages pass; a different title, body,
file, size, sha256, small-file content, file order, GitLab folder name,
link type or package, combined `SHA256SUMS`, `PARTS-<arch>-<flavor>.sha256`
contents, missing architecture section or join command, unexpected file,
screenshot, extra release page, missing release, pre-release flag, link to
another release or stable address fails with a readable difference; the GitHub check reads the releases list (one release), never
`/releases/latest`; links to another tag, GitHub `/releases/latest` and
changing file names fail `check-release-links.sh`;
`refresh-release-links.sh` moves every GitHub tag link to the new tag and
records it; the sync dry run changes
nothing and lists the releases it would retire; `--apply` without the
approval or audit gate, with a missing screenshot, a release-specific link,
notes without architecture sections, a folder outside the layout or a
missing tag changes nothing; a gated `--apply` publishes both pages,
retires every other release (tags kept) and ends at parity; and no token
reaches `curl`'s arguments or the output.
