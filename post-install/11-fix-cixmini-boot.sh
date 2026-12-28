#!/bin/bash
# ARCH GATE (dual-arch parity): legacy Sky1 hook slot.
set -e
[ "${NCZ_TARGET_ARCH:-$(dpkg --print-architecture)}" = arm64 ] || exit 0
# The kernel package dependency now installs the boot refresh.
exit 0
