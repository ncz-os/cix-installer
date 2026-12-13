# Singularity carry branches

NCZ-OS ships Singularity Desktop from upstream commits pinned in
`assets/singularity/upstream-pins.tsv`, plus the downstream patch queue in
`assets/singularity/patches/<repo>/*.patch`.

Each carry branch is that pin plus the full patch queue, as commits:

- Remote: `singularity-carry/<repo>.git`, branch `ncz/carry`
- Tag `ncz-carry-<pin12>` marks the pin the queue was built on
- Built by `build/singularity-carry.sh` (clone upstream at the pin,
  `git am --3way` the patches in filename order, push)

Carry branches track the **pinned upstream commit**, not upstream main.
They move only when the pin moves.

## Fork them

```sh
git clone --branch ncz/carry <carry-remote>/<repo>.git
```

The branch already contains upstream pin + our patches; work on top.
(Ask the operator for the carry remote URL; it is not stored in this repo.)

## Rebuild

```sh
./build/singularity-carry.sh                    # rebuild all, push
SINGULARITY_CARRY_REMOTE=<url> ./build/singularity-carry.sh <repo>...
./build/singularity-carry.sh --check            # rebuild, compare, push nothing
```

A patch that does not apply is a hard error naming the patch and the pin.
A missing pin row is a hard error. `--check` exits 1 on tree drift.

## When a patch retires

Once an upstream PR merges and the pin moves past it, delete its patch
file(s) here in the same commit. The next carry rebuild then matches the
new pin without them. (The nightly reconcile script already retires
patches whose PR links show MERGED.)

## Patch -> upstream PR

NOT FILED = carried only; no upstream PR exists.

singularity-shell: 0003 PR #41 (open); 0005 PR #44 (open); 0013 PR #40 (open);
  0013-keyboard-diagnostics NOT FILED (remainder kept when #40 merges);
  0014-0016 NOT FILED; 0017 NOT FILED; 0018 NOT FILED; 0019 NOT FILED;
  0020 NOT FILED; 0021 PR #38 (open); 0022 PR #39
  (open); 0023 NOT FILED; 0024 NOT FILED; 0025 PR #46 (open).
libsingularity: 0002 PR #18 (open); 0003 PR #16 (open);
  0004 PR #17 (open). PRs #19 and #20 have no patch file;
  no branches are carried for them.
singularity-greeter: 0001 PR #2 (open); 0002 PR #3 (open);
  0003 PR #4 (open).
singularity-loginui: 0001 NOT FILED; 0002 NOT FILED; 0003 NOT FILED.
singularity-boot-splash: 0001 NOT FILED.
singularity-plugins: 0002 PR #3 (upstream repo PR, open);
  0004 PR #8 (open, stacked on 0002); 0007 NOT FILED.
singularity-session: 0001 NOT FILED; 0002 PR #9 (open).
singularity-leafs: 0001 PR #6 (open).
singularity-nearby: 0002 PR #2 (open).
singularity-write: 0001 PR #2 (open).
