# Third-party notices

The GNU GPL v2 in [`LICENSE`](LICENSE) covers the code written for this
repository. It does not cover third-party software that NCZ-OS images and the
NCZ apt repository carry or fetch. Each of those components stays under its
owner's terms. This file records the ones where those terms are unclear.

## CIX proprietary NPU toolchain: `cix-npu-onnxruntime`

| | |
|---|---|
| Package | `cix-npu-onnxruntime` 1.2.0, `arm64` |
| Contents | Binary-only Zhouyi NPU compiler and runtime libraries (`libaiputoolchain.so`, `libaipu_toolchain_core.so`, `libaipu_buildtool.so`, `libaipu_driver.so`, `libaipu_runtime.so`, ONNX Runtime 1.22 build) under `/usr/share/cix/lib/onnxruntime/` |
| Built by | CIX (the package lists "Cix OS team" as maintainer) |
| Source | None published. NCZ has no source for these libraries. |
| Obtained from | The public `radxa-pkg/cix-prebuilt` GitHub release `26Q2-2607` |
| sha256 | `e46305fb6b3e3d77917e0a832b7721df75a3c9b37f62a57498e16a0105039f95` |

**Licensing is not stated.** The package ships no copyright or licence file.
Radxa, the party that publishes it, does not state a licence for it either.
NCZ has not obtained a licence from CIX. Treat the status of these binaries as
unknown, not as open source and not as cleared for redistribution.

**What NCZ does with it.** NCZ republishes the package unmodified, byte for
byte (same sha256), in its apt repository so that NPU tools such as the TriPi
bundle builder (`tripi-build-tnpu`) can run on Sky1 hardware, and so that a
build can be reproduced from a distro package instead of a loose download.
This is done for interoperability with CIX hardware that users already own.

**What NCZ does not claim.** NCZ claims no rights in this software and grants
none. The GPL in this repository does not apply to it. Nothing here is legal
advice or a licence grant from CIX or Radxa.

**If you redistribute or build on it,** confirm the terms with CIX yourself
first. It is a normal apt package (`apt install cix-npu-onnxruntime`); install
it only if you accept that uncertainty.

**Takedown.** If you are the rights holder and want the package withdrawn from
the NCZ apt repository, open an issue on this repository and it will be
removed.

## Other CIX userspace components

The same caution applies to the other CIX userspace packages the Sky1 image
uses (for example `cix-noe-umd`, the Mali userspace and VPU firmware). They
are CIX or vendor binaries under their own terms, not covered by this
repository's licence, and NCZ does not claim rights in them.
