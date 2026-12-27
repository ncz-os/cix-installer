# Image file-tree manifests

Use Python 3 to snapshot mounted image roots or unpacked squashfs trees. Save
the manifests outside the roots being scanned.

```sh
python3 tools/image-tree-manifest.py snapshot /path/to/previous-root --out previous.jsonl
python3 tools/image-tree-manifest.py snapshot /path/to/new-root --out new.jsonl
python3 tools/image-tree-manifest.py diff previous.jsonl new.jsonl --allow tools/image-tree-allowlist.txt
```

Use the same privileges and stable, quiescent filesystems for both snapshots.
The tool records file ownership and mode, hashes regular files in chunks and
records symlinks without following them. Package status, systemd enablement
links and masks, and preset decisions have separate records. Preset decisions
use the first matching rule for each unit under `/usr/lib/systemd/system`.
Preset instance lists, extended attributes, ACLs and timestamps are out of
scope. Bootloader NVRAM state is out of scope because it is firmware state.

Allowlist rules apply to file records. Each row requires an owner category and
a reason. Separate fields with tabs.

| Section | Fields | Effect |
| --- | --- | --- |
| `[per-install]` | Glob, category, reason | Suppresses known machine-specific or runtime differences. |
| `[expected]` | Glob, category, reason | Suppresses a reviewed file difference and records its reason. |
| `[normalise]` | Glob, profile, category, reason | Compares normalised content and preserves file metadata differences. |
| `[exclude]` | Root-level path, category, reason | Suppresses differences for that path and its descendants. Requires `user-data`. |

Use `per-install-state` for installer-generated or machine-specific state,
`runtime-churn` for service logs, caches and other runtime state, and
`user-data` for users' files. A glob ending in `/*` matches descendants of a
dedicated subtree. Other wildcard components match within one path level.
Exclusions take priority, followed by normalisation, expected and per-install
rules. Within each section the first matching rule wins.

The `fstab` profile replaces disk identifiers and device names in the source
column and preserves mount targets and options. The `hosts` profile replaces
the name from `/etc/hostname` and preserves addresses, spacing and aliases.
The `refind` profile replaces disk identifiers and volume selectors in rEFInd
and ESP configuration. Other ESP files are compared by their raw hashes. The
`accounts` profile omits the first regular account by UID, its private group,
its group memberships and its subordinate ID assignments. System account
records and system group definitions remain visible.

Snapshots include normalised hashes for the bundled allowlist. For a custom
profile rule, pass the same `--allow` file to both snapshots and the diff.
Recapture older snapshots to use normalisation on both sides.

Text and JSON output list suppressed entries, the count for each matched rule
and the total. JSON has a `changes` array and a `suppressed` object with
`entries`, `rules` and `total`. Diff exits 0 when every difference is
accounted for, 1 when any difference is unexplained and 2 for input or usage
errors. A diff without `--allow` reports all differences as unexplained.

For squashfs, `squashfs-list IMAGE` runs `unsquashfs -ll`. Mount the image
read-only or unpack it to capture a manifest.

## Enforcement

**ENFORCEMENT TEST** — The manifest of a fresh image, minus package-owned files,
minus the allowlist, must be EMPTY. The Phase 1 gate runs in the image build and
fails the build with the diff printed. The rollout starts in report-only mode.
The current build produces installer media. Build wiring for the fresh
installed-image check is a later Phase 1 gate. Today only the allowlist-change
check is enforced.

Run `make lint-image-allowlist ALLOWLIST_RANGE=BASE..HEAD` locally with the
base commit you want to review. The target runs
`tools/check-image-allowlist-change.py` with that range.
GitLab checks the merge request diff base through HEAD for merge requests and
the before and after commits for default-branch pushes. When the before SHA
is missing or all zeros on the default branch, or the pipeline runs on another
branch, GitLab fetches the default branch and checks from its merge base with
HEAD. A missing merge base fails the job. Buildkite wiring is not applicable
here. The weekly Singularity pipeline is design-only.
For each changed path or glob, include a line in a commit message body in that
range.

```text
allowlist change: /path/or/glob: reason for the exact change
```

For each hook retirement, confirm that a package owns its output, compare
the previous and new image manifests, and review every difference. Keep the
allowlist and manifests with the review evidence.

# Hardware acceptance check

`ncz-hw-check.sh` checks a freshly installed machine (Apple T2 Mac, amd64 PC,
Radxa Orion O6N or CIX mini) against the hardware release criteria. Copy it to
the machine and run it in a terminal on the desktop:

```sh
bash ncz-hw-check.sh --sudo
```

It prints PASS, FAIL or CHECK-BY-HAND for each check and saves the report in the
home directory. The report is the only file it writes. `--sudo` is needed only to
read the boot menu and the logs of earlier boots; without it those checks are
left as CHECK-BY-HAND. The expected versions are pinned in the script, and
`tools/tests/test_ncz_hw_check.py` fails when they differ from the image pins.
