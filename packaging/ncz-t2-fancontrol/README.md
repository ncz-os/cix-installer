# NCZ T2 Fan Control

This package combines the fan-control daemon and GTK app from
[KaiT2en-Fedora](https://github.com/kaiT2en/KaiT2en-Fedora), under
GPL-3.0-or-later. The upstream source is `apps/t2-fan-control` at
`1cda9f9dd576accd71a20a077f04daf7d9f30f8b`. This directory contains the
pinned source archive, its SHA-256, and the patch that limits the daemon
socket to root and the `ncz-t2-fancontrol` group.

## Build and corresponding source

Build in a native amd64 Debian Forky environment from snapshot
`20261220T144540Z`. Install `cargo`, `rustc`, `gcc`, `libc6-dev`,
`libgtk-4-dev`, `libadwaita-1-dev`, `libglib2.0-dev-bin`, `pkg-config`,
`patch`, `binutils`, `xz-utils` and `dpkg-dev`. Run
`bash build/build-ncz-t2-fancontrol-deb.sh` from the repository root.
The build stages the crates from the locked registry checksums and compiles
offline. Use the same Debian toolchain and libraries for byte comparisons.
Build twice in separate temporary directories and compare both output hashes
before recording the binary's SHA-256 in `manifests/ncz-packages.tsv`.

Publish `ncz-t2-fancontrol_<version>.source.tar.xz` alongside the release
for anyone receiving the deb or an image that contains it. The archive
contains the application source, Cargo.lock, vendored crates, carried patch,
build recipe, and package files. From an extracted source archive, the
same recipe builds with the included crates. For a fully offline rebuild,
set `NCZ_PUBLISHED_INDEX` to a local copy of the published Packages index.
The NCZ source release index also gives contact details for requesting
source for a specific version.
[NCZ source release index](https://gitlab.com/ncz-os/cix-installer/-/blob/main/docs/SOURCE-RELEASES.md)

The installer grants the first local account access to the desktop app
through the `ncz-t2-fancontrol` group. To grant access to another local user,
an administrator can add that user to the same group. Group changes take
effect at the user's next login.
