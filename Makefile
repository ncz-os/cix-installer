# cix-installer Makefile — builds the NCZ-OS raw GPT install image (.img)
# for arm64 (CIX Sky1) and amd64, on the stock Debian Installer.
#
# Targets:
#   make release-image    — the whole pipeline via build/build-image.sh (preflight, substrate,
#                           inputs, mirrors, layers, image, provenance + KVM gates, receipt)
#   make download         — fetch the pinned Debian Testing netinst substrate for ARCH
#   make image            — assemble the raw GPT image (default target; fast for dev iteration)
#   make image-verified   — make image, then run build/kvm-install-gate-gpt.sh against the result.
#                           This is the "safe to ship to hardware" path: the gate installs the
#                           image in KVM and boots what it installed. Anything intended for real
#                           hardware should go through `image-verified` (or `release-image`).
#   make verify           — write the sha256 of the built image
#   make clean            — wipe build/
#   make distclean        — wipe build/ + downloads/
#   make parity           — static dual-arch parity checks + installer/registry gates
#   make secretscan       — scan built artifact for credentials
#   make npu-ssdt-check   — verify NPU SSDT CPIO is present + well-formed
#   make npu-ssdt-selftest — self-test the npu-ssdt-gate.sh (5 isolated cases)

ROOT          := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
VERSION       := $(shell date -u +%Y.%m.%d)
ARCH          ?= $(shell dpkg --print-architecture 2>/dev/null || uname -m | sed 's/aarch64/arm64/;s/x86_64/amd64/')
MODE          ?= full
VARIANT       ?= desktop

# LATEST_SINGULARITY_DEB / desktop-hotfix.squashfs -- 2026-08-27. The image
# target used to have NO dependency link to assets/squashfs/desktop-hotfix
# .squashfs or assets/cix-debs/*.deb at all: that squashfs layer was staged
# by a completely separate, unlinked script (build/build-squashfs-layers.sh)
# that nothing forced anyone to re-run. Result, confirmed the hard way: a
# real ISO build shipped a desktop-hotfix.squashfs (and therefore Singularity
# Desktop) from HOURS before the actual latest vendored .deb, silently,
# because the stale file already existed on disk and make had no reason to
# touch it. This is the same "silent skip is how the payload went stale"
# failure class this repo has hit more than once -- fixed here the same way,
# by making it a real Make dependency instead of a step someone has to
# remember.
LATEST_SINGULARITY_DEB := $(shell ls -1 $(ROOT)/assets/cix-debs/ncz-singularity-desktop_*.deb 2>/dev/null | sort -V | tail -1)
# SUBSTRATE ISO -- the debian-installer environment we build on top of. This
# is NOT cosmetic: build/iso/import-substrate.py harvests the substrate's udebs
# (kernel module packages, fonts, GTK) and merges them into the image's own
# pool, so the substrate decides which d-i runs the install.
#
# It MUST match NCZ_BASE_CODENAME in release.conf, which is forky. Measured
# 2026-08-13, building the same tree both ways:
#
#   debian-testing (forky)  -> 249 udebs, 38x *-7.1.4+deb14-arm64-di
#                              unattended install reaches "Finish the installation"
#   debian-12.13.0 (bookworm) -> 279 udebs, 0x 7.1.4, 38x *-6.1.0-42-arm64-di
#                              plus ~30 stray bookworm font/GTK udebs, and the
#                              install stops at the interactive user prompt --
#                              the cmdline preseed is no longer honoured
#
# The bookworm build does not fail loudly. It writes 11.7 GB to the target and
# looks like a healthy run right up until it asks a question it should never
# have asked. Three ISOs were built that way before a control run against a
# known-good image showed the substrate was the variable.
#
# The old pin below existed because Cix's proprietary .debs were built against
# Bookworm glibc 2.36. That predates the FORKY migration; the shipped images
# have been forky-based since, and the vendor .debs come from the CIX debian13
# SDK. To build on a point release anyway, override on the command line:
#   make image UPSTREAM_ISO=debian-12.13.0-arm64-netinst.iso
# Substrate = the NETINST, not netboot/mini.iso. The netinst carries its own
# /pool (285 udebs) and /dists/<codename>/Release, so anna and choose-mirror
# are satisfied from the medium. mini.iso carries neither, which makes the
# live archive a hard boot-time dependency and puts the install on the
# DHCP/DNS settling race (see build/iso/import-substrate.py, which supports
# BOTH layouts). Forky is testing and rotates under us; an on-media closure
# is the only stable target until it releases.
UPSTREAM_ISO  ?= debian-testing-$(ARCH)-netinst.iso
UPSTREAM_URL  := https://cdimage.debian.org/cdimage/weekly-builds/$(ARCH)/iso-cd/$(UPSTREAM_ISO)
UPSTREAM_SHA  := https://cdimage.debian.org/cdimage/weekly-builds/$(ARCH)/iso-cd/SHA256SUMS
UPSTREAM_SHA_NAME := $(UPSTREAM_ISO)

# The weekly-builds FILENAME is stable but its CONTENT rotates: upstream
# republishes debian-testing-arm64-netinst.iso every week and drops the old
# one. Verifying only against upstream's own SHA256SUMS therefore proves the
# download was not corrupted while proving nothing about WHICH installer you
# got -- `make download` on a fresh checkout would silently pull a substrate
# nobody has tested, and the substrate decides which d-i runs the install.
#
# So pin the one that was actually validated end to end. Measured 2026-08-13:
# upstream had already moved to 69c4f9fce002... while the validated local copy
# was 07aa61fb3843..., i.e. the drift is not hypothetical.
#
# To adopt a newer substrate, do it deliberately: download it, run
# the KVM install gate against an image built on it, and only then update
# this hash in the same commit as the evidence.
# Substrate rotated 2026-08-21: upstream serves
# 4aae4d12acc0c71b7eaf2d03deae48098f84596e6806d3cf78ada53ba0c649a0
# (last-modified 2026-08-17, +4 days since the prior pin 69c4f9fce0...).
# Adopted in this commit because the prior pin was preventing
# `make download` outright. Validation: install-gate
# (build/kvm-install-gate.sh) PASS against the ISO built on this substrate —
# (validated on an arm64 build host, 2026-08-21).
# Substrate rotated again 2026-09-25. The replacement below passed the native
# arm64 build/kvm-install-gate.sh install-and-detached-boot gate on a native arm64 build host.
# Validated substrate pins. arm64 is pinned to the Debian weekly netinst with
# installer build 20260921 (sha256 below): the substrate every arm64 image that
# passed the KVM install gate was built on, including ncz-os-arm64-20260929-18e8a14.
# Debian republishes the filename weekly and drops the old build, so a fresh
# worktree (empty downloads/) used to float silently to whatever was current.
# The pinned file is kept in the substrate cache (SUBSTRATE_CACHE_DIRS, from
# NCZ_SUBSTRATE_CACHE_DIRS or ~/.config/ncz/substrate-cache-dir) and the download rule copies it from there and verifies the
# sha256; if it cannot, it FAILS rather than floating.
# Adopting a newer installer is a deliberate act: build on it, run the KVM gate,
# store the ISO in the cache directory as <name>-<yyyymmdd>-<sha8>.iso, then
# change the pin below. Override on the command line for an experiment:
#   make image SUBSTRATE_SHA=<sha256-of-the-new-iso>
#
# The pin is SINGLE-SOURCED from manifests/base.pin: build/refresh-substrate.sh
# fetches the newest Debian testing netinst, verifies its sha256 + SHA256SUMS GPG
# signature against the committed CD key, measures the substrate against the
# snapshot's indexes, and rewrites base.pin (substrate sha256 + archive date +
# derived snapshot + coverage).  The substrate must be refreshed for EVERY build
# (`make refresh-substrate ARCH=<a>`; `check-substrate-pin` fails a stale pin or
# an uncovered substrate).  The literal fallback below is the last
# validated substrate ISO, used only if base.pin has no row for ARCH.  Override
# for an experiment with `make image SUBSTRATE_SHA=<sha256-of-the-new-iso>`.
SUBSTRATE_FROM_PIN := $(shell awk -F'\t' -v a="$(ARCH)" '$$1==a{print $$2; exit}' $(ROOT)/manifests/base.pin 2>/dev/null)
ifeq ($(ARCH),arm64)
SUBSTRATE_SHA ?= $(if $(SUBSTRATE_FROM_PIN),$(SUBSTRATE_FROM_PIN),bcdea12698a4c643fbbc68c69fb8be96a3f292bdfa1b5c41c8fdaeaae6944f67)
else ifeq ($(ARCH),amd64)
SUBSTRATE_SHA ?= $(if $(SUBSTRATE_FROM_PIN),$(SUBSTRATE_FROM_PIN),c517f8fffadbaca4d3b07a4268591f4250fd35034988d3113623dc340ed635db)
endif
SUBSTRATE_SHA ?=
SUBSTRATE_CACHE_DIRS ?= $(or $(NCZ_SUBSTRATE_CACHE_DIRS),$(shell head -n1 "$${XDG_CONFIG_HOME:-$$HOME/.config}/ncz/substrate-cache-dir" 2>/dev/null))

DOWNLOADS     := $(ROOT)/downloads
BUILD         := $(ROOT)/build
ASSETS        := $(ROOT)/assets
PRESEED       := $(ROOT)/preseed
POST          := $(ROOT)/post-install

# The artifact name has to identify the MEDIUM, not only the build mode. A full
# server medium and a full desktop medium are both MODE=full, so they used to
# share `ncz-os-<arch>-<date>-<sha>.img` and the second build silently overwrote
# the first (2026-10-29: a 7.2 GB desktop image replaced the 555 MB self-
# contained server medium, which then failed its own gate on the wrong file).
NCZ_VARIANT   ?= desktop
IMAGE_HOTFIX := $(ROOT)/assets/squashfs/desktop-hotfix.squashfs
ifeq ($(NCZ_VARIANT),converged)
IMAGE_HOTFIX := $(wildcard $(IMAGE_HOTFIX))
endif
MODE_SUFFIX   := $(if $(filter full,$(MODE)),,-$(MODE))-$(NCZ_VARIANT)
BUILD_DATE    := $(shell date -u +%Y%m%d)
# BUILD_SHA used to silently fall back to empty when git rev-parse failed
# (dubious-ownership inside the rootful imagebuild container, missing git,
# shallow clone with --depth=0, etc.), producing artifacts named
# `ncz-os-<arch>-<date>-.img` -- the 2026-09-28 arm64 incident. The release
# rule requires the commit SHA be stamped into the artifact; an unstamped one is
# not a real artifact. Fail LOUD here instead, and let the operator either
# fix git ownership (`git config --global --add safe.directory '*'`) or pass
# BUILD_SHA explicitly on the make command line. The check is a real shell
# exit, not a $(if) test, so `make` itself stops with a clear diagnostic.
BUILD_SHA     := $(shell git rev-parse --short HEAD 2>/dev/null)
ifneq ($(filter image image-verified all,$(or $(MAKECMDGOALS),all)),)
ifeq ($(strip $(BUILD_SHA)),)
$(error BUILD_SHA is empty: git rev-parse failed (dubious-ownership, missing git, or detached HEAD?). Run `git config --global --add safe.directory '*'` and retry, or set BUILD_SHA=<sha> on the make command line. An unstamped `ncz-os-<arch>-<date>-.img` is not a valid artifact.)
endif
endif
OUTPUT_IMAGE  := $(BUILD)/ncz-os-$(ARCH)-$(BUILD_DATE)-$(BUILD_SHA)$(MODE_SUFFIX).img

.PHONY: parity all download image image-verified iso iso-verified verify clean distclean qemu help secretscan npu-ssdt-check test-npu-ssdt-delivery test-amd64-boot-noise kernel-debs usb-recovery-deb libdrm-debs apt-policy-deb boot-refresh-debs vendor-mirror desktop-mirror offline-mirror lint-platform gen-hooks-lists test-platform test-cygnus-branding test-boot-speed test-timesync-retry test-boot-sequence ssplugin-stage refresh-substrate check-substrate-pin sid-exceptions release-image print-substrate-sha test-build-determinism test-build-image test-layers-hardening test-build compare-images gen-base-pin

all: image

help:
	@grep -E '^# (Targets|  make )' $(MAKEFILE_LIST) | sed 's/^# //'

# -----------------------------------------------------------------------
# Step 1 — fetch the pinned Debian Installer substrate ISO
# -----------------------------------------------------------------------
download: $(DOWNLOADS)/$(UPSTREAM_ISO)

$(DOWNLOADS)/$(UPSTREAM_ISO):
	@mkdir -p $(DOWNLOADS)
	@if [ -z "$(SUBSTRATE_SHA)" ]; then \
	    echo "[download] WARNING: no substrate pin for $(ARCH); this floats to whatever Debian serves today (set SUBSTRATE_SHA)"; \
	fi
	@if [ -n "$(SUBSTRATE_SHA)" ]; then \
	    short=$$(printf '%s' "$(SUBSTRATE_SHA)" | cut -c1-8); \
	    for d in $(SUBSTRATE_CACHE_DIRS); do \
	        for f in $$d/*-$$short.iso; do \
	            [ -f "$$f" ] || continue; \
	            actual=$$(sha256sum "$$f" | awk '{print $$1}'); \
	            if [ "$$actual" = "$(SUBSTRATE_SHA)" ]; then \
	                echo "[download] pinned substrate $(SUBSTRATE_SHA) from $$f"; \
	                if cp "$$f" $@.tmp && mv $@.tmp $@; then break 2; fi; \
	                echo "[download] WARNING: copying the pinned substrate from $$f failed; will not accept anything but the pin"; \
	                rm -f $@.tmp; \
	            fi; \
	            echo "[download] WARNING: $$f does not match the pin (sha256 $$actual); ignoring it"; \
	        done; \
	    done; \
	fi
	@if [ ! -f $@ ]; then \
	    echo "[download] $(UPSTREAM_URL)"; \
	    curl -fL -o $@.tmp $(UPSTREAM_URL) && \
	    curl -fL -o $(DOWNLOADS)/SHA256SUMS $(UPSTREAM_SHA) || { rm -f $@.tmp; exit 1; }; \
	    expected=$$(grep '$(UPSTREAM_SHA_NAME)$$' $(DOWNLOADS)/SHA256SUMS | awk '{print $$1}'); \
	    actual=$$(sha256sum $@.tmp | awk '{print $$1}'); \
	    if [ "$$expected" != "$$actual" ]; then \
	        echo "[download] SHA256 MISMATCH: expected=$$expected actual=$$actual"; \
	        rm -f $@.tmp; exit 1; \
	    fi; \
	    if [ -n "$(SUBSTRATE_SHA)" ] && [ "$$actual" != "$(SUBSTRATE_SHA)" ]; then \
	        echo "[download] SUBSTRATE ROTATED"; \
	        echo "           pinned (validated)  : $(SUBSTRATE_SHA)"; \
	        echo "           upstream now serves : $$actual"; \
	        echo "           and the pinned ISO was not found in: $(SUBSTRATE_CACHE_DIRS)"; \
	        echo "           Upstream republishes this filename weekly. Restore the pinned ISO"; \
	        echo "           into one of those directories (name it <anything>-$$(printf '%s' $(SUBSTRATE_SHA) | cut -c1-8).iso),"; \
	        echo "           or adopt the new installer deliberately: build an image on it, run"; \
	        echo "           make image-verified (build/kvm-install-gate-gpt.sh), then update the pin."; \
	        rm -f $@.tmp; exit 1; \
	    fi; \
	    mv $@.tmp $@; \
	fi
	@echo "[download] OK ($$(du -h $@ 2>/dev/null | cut -f1))"

# -----------------------------------------------------------------------
# Step 2 — assemble the raw GPT install image.
# -----------------------------------------------------------------------
# One-kernel policy (docs/ONE-KERNEL.md, design rule 2026-10-10): drop the
# substrate's Debian kernel/module/binary udebs from the merged /cdrom pool so
# the image carries only OUR kernel (provenance one-kernel flag 0).  Step 1 of
# the documented mechanism; step 2 (installer initrd on our kernel) is validated
# by the KVM install gate.
NCZ_ONE_KERNEL ?= 1
export NCZ_ONE_KERNEL

image: $(OUTPUT_IMAGE)

# There is no ISO target. The deliverable is the raw GPT disk image above;
# the retired `iso` / `iso-verified` names fail loudly instead of aliasing.
iso iso-verified:
	@echo "make $@: there is no ISO build. The deliverable is a raw GPT .img: use 'make image' or 'make image-verified'." >&2; exit 2

# Bug 1 fix (2026-09-28, arm64/Sky1 freshness). The previous shape -- "reuse
# whatever .debs already sit in $(BUILD)/kernel-debs/" -- silently shipped a
# stale kernel when a previous build run had been started against a newer
# assets/kernel/mainline symlink target, the new run switched the symlink back
# to an older one (the staged dated dir pool is rotated independently of
# any in-flight ISO build), and the existing build/kernel-debs/ directory
# still held the newer .debs. The vendor mirror therefore published the
# newer kernel while KVER said the older one, and post-install/10-our-
# kernel.sh then aborted the whole base layer:
#     WARN: edge kernel unavailable -- Phase 1 cannot continue.
#     ERROR: no kernel installed (edge failed) -- Phase 1 cannot continue.
#     [sqfs] ERROR: required base hook 10-our-kernel failed
# Exactly the class of staleness already gated on the amd64 side by
# build/preflight-freshness-gate.sh -- mirror its shape here: compare the
# version carried by the existing .debs (extracted from the .deb
# filename -- the same key the post-install hook resolves) against
# assets/kernel/mainline/KVER (following the symlink, since mainline IS a
# symlink), and rebuild -- rotating the stale set aside, never deleting
# it, the same convention build-squashfs-layers.sh uses for stale
# base.squashfs layers -- when they disagree. The freshness comparison
# is purely a Makefile-side invariant: build-kernel-debs.sh itself
# (resolve_kver) already hard-fails on a stale sidecar KVER inside its
# own scope, and we want the same guarantee at the wrapper level so the
# wrapper never silently publishes a stale set.
#
# arm64-only: this target is the Sky1 kernel package target. The amd64
# kernel lives under assets/kernel/amd64-stable and is
# staged via build/stage-amd64-kernel.sh, never via this target. $(ARCH)
# is the build host's dpkg architecture, not the target image's --
# NCZ_TARGET_ARCH on the build invocation distinguishes the two; the
# existing arm64-only `using existing debs` path is preserved exactly
# for ARCH=arm64 hosts. For ARCH!=arm64 (i.e. amd64 build hosts, the
# usual case), this target is a no-op as before.
#
# 2026-09-29: the freshness key is now the SHIPPING pointer
# assets/kernel/mainline (was assets/kernel/edge), and reuse additionally
# requires build/check-kernel-deb-pin.sh to pass. Before this the parser
# compared "<KVER>+r<N>" (the filename version) with bare KVER, which never
# matched, so every run rebuilt; fixing only the parser would have made a
# stale +r258 build of 7.2.8 reusable while the pointer names r277. The pin
# checks KVER, the revision floor, and one version per package.
# 2026-11-01 (BUILD-STABILITY M7): reuse also requires every deb's full
# Version (+rNNN) and sha256 to equal assets/kernel-manifest.json; r292 debs
# were reused under the r293 manifest because only KVER was compared.
#
# The four branches below, in order:
#   (a) arch != arm64: skip (no-op on amd64 build hosts).
#   (b) build/kernel-debs/*.deb absent: build from scratch.
#   (c) assets/kernel/mainline/KVER absent: mainline symlink is dangling or the
#       staged pool is empty -- build-kernel-debs.sh's resolve_kver will
#       refuse to package against a stale sidecar, so we refuse too at
#       the wrapper level rather than silently publishing a set whose
#       KVER we cannot verify. Rotate any existing set aside (never
#       delete: the operator may need the .deb to confirm what was
#       actually shipped before the freshness mismatch was caught) and
#       rebuild.
#   (d) KVER present: compare what the existing linux-image-cixmini
#       _arm64.deb carries (parsed from the filename, the same key the
#       post-install hook resolves) against assets/kernel/mainline/KVER.
#       If they match, REUSE (no rebuild). If they disagree, ROTATE
#       THE STALE SET ASIDE and rebuild -- same shape as
#       build-squashfs-layers.sh's base.squashfs staleness rotation,
#       same defect class closed by 3fc79c3 for desktop-mirror and by
#       preflight-freshness-gate.sh for the kernel-staging pool on
#       amd64. Confirmed live 2026-09-28: an arm64 build run had
#       previously been started against a newer edge symlink target,
#       the symlink was rotated back to 7.2.8-sky1-ncz, the stale
#       build/kernel-debs/ still held a 7.3.0-rc5-sky1-ncz+r278 set,
#       and post-install/10-our-kernel.sh then aborted the whole base
#       layer with "no kernel installed (edge failed)" because the
#       vendor mirror had published rc5 while KVER said 7.2.8.
#
# Design rule 2026-09-30 (the Sky1 test-board incident), updated 2026-10-05: the
# unified 7.3 kernel must be the default kernel on every arch. Gate the kernel-debs target with the kernel-default
# policy verifier for the TARGET arch before doing anything else -- an unconditional arm64 check
# blocked every amd64 build while the arm64 7.3.3 pin is an explicitly unapplied template. A misdirected
# assets/kernel/mainline symlink (that incident's root cause) silently produces
# wrong .debs here if this gate is skipped.
kernel-debs:
	@if [ ! -x "$(ROOT)/build/verify-kernel-default-policy.sh" ]; then \
	    echo "[kernel-debs] FATAL: $(ROOT)/build/verify-kernel-default-policy.sh is missing or not executable" >&2; \
	    exit 1; \
	fi
	@if ! bash $(ROOT)/build/verify-kernel-default-policy.sh --root $(ROOT) --arch $(ARCH); then \
	    echo "[kernel-debs] FATAL: kernel default policy failed -- refusing to package" >&2; \
	    exit 1; \
	fi
	@if [ "$(ARCH)" != arm64 ]; then \
	    echo "[kernel-debs] skipping Sky1 kernel packages for $(ARCH)"; \
	elif ! ls $(BUILD)/kernel-debs/*.deb >/dev/null 2>&1; then \
	    echo "[kernel-debs] no debs present; building local kernel packages"; \
	    bash $(ROOT)/build/build-kernel-debs.sh; \
	elif [ ! -f "$(ROOT)/assets/kernel/mainline/KVER" ]; then \
	    echo "[kernel-debs] assets/kernel/mainline/KVER missing -- cannot verify freshness; rebuilding" >&2; \
	    _kdebs_ts="$$(date -u +%Y%m%d-%H%M%S)"; \
	    if mv "$(BUILD)/kernel-debs" "$(BUILD)/kernel-debs.stale-$${_kdebs_ts}" 2>/dev/null; then \
	        echo "[kernel-debs]   rotated stale set aside as $(BUILD)/kernel-debs.stale-$${_kdebs_ts}" >&2; \
	    else \
	        echo "[kernel-debs]   WARN: could not rotate stale set aside ($(BUILD)/kernel-debs exists but KVER is gone)" >&2; \
	    fi; \
	    bash $(ROOT)/build/build-kernel-debs.sh; \
	else \
	    if bash $(ROOT)/build/check-kernel-debs-versioned.sh $(BUILD)/kernel-debs $(ROOT) --ledger "$(ROOT)/manifests/ncz-packages.tsv"; then \
	        echo "[kernel-debs] using existing debs from $(BUILD)/kernel-debs (complete pinned set: stable + next pairs + cixmini-boot, ledger-verified)"; \
	        find $(BUILD)/kernel-debs -maxdepth 1 -name '*.deb' -printf '  %f\n' | sort; \
	    else \
	        echo "[kernel-debs] existing set is not the complete pinned two-line set (stable + next pairs + cixmini-boot), carries stale/extra debs, or fails the ledger sha256 check; rebuilding" >&2; \
	        _kdebs_ts="$$(date -u +%Y%m%d-%H%M%S)"; \
	        if mv "$(BUILD)/kernel-debs" "$(BUILD)/kernel-debs.stale-$${_kdebs_ts}" 2>/dev/null; then \
	            echo "[kernel-debs]   rotated incomplete set aside as $(BUILD)/kernel-debs.stale-$${_kdebs_ts}" >&2; \
	        else \
	            echo "[kernel-debs]   WARN: could not rotate stale set aside -- removing in place" >&2; \
	            rm -rf "$(BUILD)/kernel-debs"; \
	        fi; \
	        bash $(ROOT)/build/build-kernel-debs.sh; \
	    fi; \
	fi

# SINTY_DEBS_ARG / sinty-out-sync -- 2026-08-27. verify-local-package-
# versions.sh treats EVERY .deb in a --debs-dir as an expected member of
# the mirror it is checking -- it has no per-package filtering. Pointing
# --debs-dir straight at assets/cix-debs/ (tried first, reverted) makes the
# check FAIL PERMANENTLY: that directory also holds ~30 dpkg-i-direct-only
# packages (cix-vaapi, cix-mesa, cix-gpu-umd, ...) that are staged onto the
# install medium's /ncz-payload/assets/cix-debs/ via 25-cix-proprietary.sh and were never
# meant to exist in the apt-mirror pool at all, so they always show
# "missing" regardless of anything real changing.
#
# build/sinty-out/ was always the RIGHT directory to point at -- narrowly
# scoped, only ever meant to hold the current singularity-desktop .deb --
# it was just never actually populated by anything (build-singularity-deb.sh
# defaults its OUT there, but every session's real convention landed the
# .deb in assets/cix-debs/ instead, same root cause 9a6c964 and 4251a57
# fixed elsewhere). Sync it from the one real canonical source instead of
# changing what it means.
sinty-out-sync:
	@mkdir -p $(BUILD)/sinty-out
	@rm -f $(BUILD)/sinty-out/ncz-singularity-desktop_*.deb
	@latest="$$(ls -1 $(ROOT)/assets/cix-debs/ncz-singularity-desktop_*.deb 2>/dev/null | sort -V | tail -1)"; \
	    if [ -n "$$latest" ]; then \
	        cp "$$latest" $(BUILD)/sinty-out/; \
	        echo "[sinty-out-sync] $$(basename "$$latest")"; \
	    fi

# Unconditional, not wildcard-gated: $(wildcard ...) evaluates at Makefile
# PARSE time, before sinty-out-sync's recipe has actually run, so on a
# fresh/empty build/sinty-out/ the wildcard check would resolve empty and
# silently skip the check all over again -- the exact bug being fixed here.
# Safe unconditionally: verify-local-package-versions.sh already treats an
# empty --debs-dir as "nothing expected from here" (compgen -G ... ||
# continue), not an error.
SINTY_DEBS_ARG := --debs-dir $(BUILD)/sinty-out

usb-recovery-deb:
	@if [ "$(ARCH)" != arm64 ]; then \
		echo "[usb-recovery-deb] Sky1-only package; skipping on ARCH=$(ARCH)"; \
	else \
		bash $(ROOT)/build/build-usb-recovery-deb.sh; \
	fi

vendor-mirror: kernel-debs usb-recovery-deb sinty-out-sync
	@echo "[vendor-mirror] publishing local debs and regenerating vendor index"
	@bash $(ROOT)/build/build-vendor-mirror.sh
	@bash $(ROOT)/build/verify-local-package-versions.sh \
	    --pool $(BUILD)/forky-vendor-mirror/pool \
	    --label forky-vendor-mirror \
	    $(SINTY_DEBS_ARG)

# Always run the builder: it removes debs of any other revision (a stale +ncz1 set must never be "existing"),
# and reuses/stages the sha256-pinned set for this arch instead of rebuilding.
libdrm-debs:
	@bash $(ROOT)/build/build-libdrm-debs.sh

# ncz-apt-policy (manifests/install-extra.pkgs seed, both arches, Architecture: all) is built locally for the
# offline mirror -- NOT fetched from the live repo -- so an image build needs no publish. Always rebuilt
# (deterministic, seconds); verify-desktop-mirror-seeds.sh then rebuilds an existing desktop mirror that lacks it or carries an older build.
apt-policy-deb:
	@bash $(ROOT)/build/build-ncz-fixes-debs.sh ncz-boot-fixes ncz-fixes
	@rm -f $(BUILD)/ncz-fixes-deb/ncz-console-banner_*.deb $(BUILD)/ncz-fixes-deb/ncz-efi-repair_*.deb
	@echo "[apt-policy-deb] building ncz-apt-policy for the offline mirror"
	@bash $(ROOT)/build/build-ncz-apt-policy-deb.sh

boot-refresh-debs:
	@bash $(ROOT)/build/build-ncz-boot-refresh-debs.sh $(ARCH)

.PHONY: kernel-meta-debs
kernel-meta-debs:
	@bash $(ROOT)/build/build-ncz-kernel-meta-debs.sh $(ARCH)

.PHONY: t2-sleep-deb
t2-sleep-deb:
	@bash $(ROOT)/build/build-ncz-t2-sleep-deb.sh

.PHONY: t2-fancontrol-deb
t2-fancontrol-deb:
	@bash $(ROOT)/build/build-ncz-t2-fancontrol-deb.sh $(ARCH)

desktop-mirror: vendor-mirror libdrm-debs apt-policy-deb boot-refresh-debs kernel-meta-debs t2-sleep-deb
	@if [ ! -d $(BUILD)/desktop-mirror/dists/$(shell . $(ROOT)/release.conf; printf '%s' "$$NCZ_BASE_CODENAME") ]; then \
		echo "[desktop-mirror] missing; building desktop package closure"; \
		bash $(ROOT)/build/build-desktop-mirror.sh; \
	elif ! bash $(ROOT)/build/verify-desktop-mirror-seeds.sh \
	        --mirror $(BUILD)/desktop-mirror --label desktop-mirror; then \
		echo "[desktop-mirror] STALE vs the desktop manifest; rebuilding"; \
		mv $(BUILD)/desktop-mirror $(BUILD)/desktop-mirror.stale-$$(date -u +%Y%m%d-%H%M%S); \
		bash $(ROOT)/build/build-desktop-mirror.sh; \
		bash $(ROOT)/build/verify-desktop-mirror-seeds.sh \
		    --mirror $(BUILD)/desktop-mirror --label desktop-mirror; \
	else \
		echo "[desktop-mirror] using existing mirror from $(BUILD)/desktop-mirror"; \
	fi

# --- base pin: substrate refresh + derived snapshot -----------------------
# The substrate (Debian testing netinst) must be refreshed to the newest weekly
# at every build, and the snapshot (/cdrom offline closure) must be derived from
# that same substrate.  `make refresh-substrate` fetches + verifies the newest
# netinst (SHA256SUMS.sign against the committed Debian CD signing key) and
# rewrites manifests/base.pin.  The build preflight below fails closed if the
# pin is stale (> NCZ_SUBSTRATE_MAX_AGE_DAYS) or the pinned snapshot does not
# authorize the substrate.
refresh-substrate:
	@bash $(ROOT)/build/refresh-substrate.sh --arch $(ARCH)
	@bash $(ROOT)/build/check-sid-exceptions.sh || true

check-substrate-pin:
	@bash $(ROOT)/build/check-substrate-pin.sh $(ARCH)

# The reviewed sid-exceptions ledger: track every sid d-i exception against the
# pinned + latest forky and drive the "gradually replace with forky" loop.  A
# row forky now provides at >= the recorded version is GRADUATED (remove it,
# "use forky"); an expired review_by must be re-reviewed.  Generated report:
# docs/SID-EXCEPTIONS.md.  Set SID_EXC_FLAGS=--strict to make findings fatal.
sid-exceptions:
	@bash $(ROOT)/build/check-sid-exceptions.sh $(SID_EXC_FLAGS)

# offline-mirror -- the /cdrom offline closure for the profile.  The mirror is
# reused only when every one of these holds, and the reason is printed so the
# rebuild is never a mystery:
#   * the ncz-boot-refresh set at packaging/ncz-boot-refresh/version is present
#   * the kernel metapackages and ncz-t2-sleep match the debs in build/
#   * the local package versions match (arm64)
#   * the manifest seeds are in the index
#   * the firmware BOM verifies
#   * build/check-forky-mirror-snapshot.sh: NCZ_MIRROR_PROVENANCE.txt records
#     the snapshot this mirror was built from and it EQUALS the pin.
# The last one is the 2026-12-21 bug: a mirror built from the previous snapshot
# was reused after a re-pin (all four other checks still passed) and
# provenance-inputs then failed 316 packages ("not authorized by the verified
# snapshot index").  A stale mirror is rebuilt, never reused.
offline-mirror: desktop-mirror check-substrate-pin
	@_snap_check="$$(bash $(ROOT)/build/check-forky-mirror-snapshot.sh \
	    --mirror $(BUILD)/forky-mirror --label forky-mirror 2>&1 || true)"; \
	if ! printf '%s\n' "$$_snap_check" | grep -q '^forky-mirror: OK'; then \
	    _why="$$(printf '%s\n' "$$_snap_check" | sed -n 's/^forky-mirror: rebuild -- //p' | head -1)"; \
	    _stale_snapshot=1; \
	else \
	    _stale_snapshot=0; \
	fi; \
	if [ "$$_stale_snapshot" = 1 ]; then \
	    echo "[offline-mirror] missing or stale; rebuilding $$_why"; \
	    rm -rf $(BUILD)/forky-mirror; \
	    bash $(ROOT)/build/build-forky-mirror.sh; \
	elif [ ! -d $(BUILD)/forky-mirror/pool ] || \
	    ! { read -r _boot_ver < "$(ROOT)/packaging/ncz-boot-refresh/version" && \
	        [ -n "$$(find "$(BUILD)/forky-mirror/pool" -name "ncz-boot-refresh_$${_boot_ver}_$(ARCH).deb" -type f -print -quit)" ] && \
	        [ -n "$$(find "$(BUILD)/forky-mirror/pool" -name "ncz-boot-install_$${_boot_ver}_all.deb" -type f -print -quit)" ]; } || \
	    ! ( for _pkg in ncz-boot-fixes ncz-fixes; do \
	        read -r _ver < "$(ROOT)/packaging/$$_pkg/version" && \
	        [ -n "$$(find "$(BUILD)/forky-mirror/pool" -name "$${_pkg}_$${_ver}_all.deb" -type f -print -quit)" ] || exit 1; \
	      done ) || \
	    ! ( for _deb in $(ROOT)/build/ncz-kernel-meta-debs/*_$(ARCH).deb $(ROOT)/build/ncz-t2-sleep-deb/*_$(ARCH).deb; do \
	        [ ! -e "$$_deb" ] || \
	        [ -n "$$(find "$(BUILD)/forky-mirror/pool" -name "$${_deb##*/}" -type f -print -quit)" ] || exit 1; \
	      done ) || \
	    ! { [ "$(ARCH)" != "arm64" ] || \
	      bash $(ROOT)/build/verify-local-package-versions.sh \
	        --pool $(BUILD)/forky-mirror/pool \
	        --label forky-mirror \
	        $(SINTY_DEBS_ARG) >/dev/null 2>&1; } || \
	    ! bash $(ROOT)/build/verify-offline-mirror-seeds.sh \
	        --mirror $(BUILD)/forky-mirror \
	        --label forky-mirror >/dev/null 2>&1 || \
	    ! bash $(ROOT)/build/verify-firmware-bom.sh \
	        --mirror $(BUILD)/forky-mirror \
	        --label forky-mirror >/dev/null 2>&1; then \
	    echo "[offline-mirror] missing or stale; rebuilding from refreshed vendor mirror"; \
	    rm -rf $(BUILD)/forky-mirror; \
	    bash $(ROOT)/build/build-forky-mirror.sh; \
	else \
	    echo "[offline-mirror] existing mirror matches local package pins and manifest seeds"; \
	fi
	@bash $(ROOT)/build/verify-firmware-bom.sh --mirror $(BUILD)/forky-mirror --label forky-mirror


# Pinned build inputs (rescue rootfs, python311, wallpaper debs, recovery rootfs) come from the
# build-inputs store, checksum-pinned in manifests/build-inputs.tsv; see build/stage-build-inputs.sh.
.PHONY: stage-build-inputs
stage-build-inputs:
	@bash $(ROOT)/build/stage-build-inputs.sh --arch $(ARCH)

$(ROOT)/assets/python311/uv:
	@bash $(ROOT)/build/stage-build-inputs.sh --arch $(ARCH) --only assets/python311
$(ROOT)/assets/squashfs/desktop-hotfix.squashfs: $(LATEST_SINGULARITY_DEB)
	@echo "[hotfix-squashfs] rebuilding from $(LATEST_SINGULARITY_DEB)"
	@bash $(ROOT)/build/build-squashfs-layers.sh hotfix
	@echo "[hotfix-squashfs] pruning superseded ncz-singularity-desktop debs from assets/cix-debs/"
	@cd $(ROOT)/assets/cix-debs && ls -1 ncz-singularity-desktop_*.deb 2>/dev/null | sort -V | head -n -1 | xargs -r rm -fv

$(OUTPUT_IMAGE): $(DOWNLOADS)/$(UPSTREAM_ISO) \
	               offline-mirror \
	               $(IMAGE_HOTFIX) \
	               $(ROOT)/assets/python311/uv \
	               $(ROOT)/build/build-installer-image.sh \
	               $(ROOT)/build/verify-arm64-inputs.sh \
	               $(ROOT)/build/iso/import-substrate.py \
	               $(ROOT)/build/iso/stage-ncz-payload.py \
	               $(ROOT)/build/iso/patch-debootstrap-stub.py \
	               $(ROOT)/build/iso/patch-initrd-t2-kernel.py \
	               $(ROOT)/manifests/net-firmware.tsv \
	               $(ROOT)/build/iso/build-refind-esp.py \
	               $(ROOT)/build/iso/write-usb-image.py \
	               $(ROOT)/build/converged-manifest.py \
	               $(PRESEED)/preseed.cfg \
	               $(PRESEED)/late.sh \
	               $(PRESEED)/extract-rootfs.sh \
	               $(PRESEED)/sshd-watcher.sh \
	               $(wildcard $(POST)/*.sh) \
	               $(ROOT)/post-install/lib/ncz-screensavers-plugin.lock \
	               $(wildcard $(POST)/lib/*.sh) \
	               $(wildcard $(BUILD)/ncz-screensavers-out/ncz-screensavers-plugin_*.deb) \
	               $(wildcard $(ASSETS)/agent-stack/*) \
	               $(wildcard $(ASSETS)/branding/*) \
	               $(wildcard $(ASSETS)/kernel/*/*) \
	               $(wildcard $(ASSETS)/rootfs/*) \
	               $(wildcard $(ASSETS)/sky1-firmware/*)
	@echo "[image] pinned build inputs (recovery rootfs, rescue rootfs, python311, wallpaper debs)"
	@bash $(ROOT)/build/stage-build-inputs.sh --arch $(ARCH)
	@echo "[image] platform-split lint (inventory, hooks.list, deny patterns, guards, manifest divergence)"
	@bash $(ROOT)/build/lint-platform.sh
	@bash $(ROOT)/build/check-no-ubuntu.sh
	@echo "[image] preseed early_command shape/size"
	@bash $(ROOT)/build/check-early-command-size.sh $(PRESEED)/preseed.cfg
	@echo "[image] verifying arm64 inputs (sky1-firmware, cix-debs, rescue-rootfs, mirror)"
	@NCZ_TARGET_ARCH=$(ARCH) bash $(ROOT)/build/verify-arm64-inputs.sh --mirror
	@echo "[image] screensaver settings plugin: staged deb == pin, ABI == the Singularity payload (build/check-ssplugin-abi.sh)"
	@bash $(ROOT)/build/check-ssplugin-abi.sh --arch $(ARCH)
	@if [ -n "$(SUBSTRATE_SHA)" ]; then \
	    actual=$$(sha256sum $(DOWNLOADS)/$(UPSTREAM_ISO) | awk '{print $$1}'); \
	    if [ "$$actual" != "$(SUBSTRATE_SHA)" ]; then \
	        echo "[image] substrate $(DOWNLOADS)/$(UPSTREAM_ISO) is sha256 $$actual, not the pinned $(SUBSTRATE_SHA)"; \
	        echo "[image] delete it and re-run (the pinned ISO is restored from $(SUBSTRATE_CACHE_DIRS)), or override SUBSTRATE_SHA deliberately"; \
	        exit 1; \
	    fi; \
	    echo "[image] substrate matches the pin ($(SUBSTRATE_SHA))"; \
	fi
	@echo "[image] building $@ from $(DOWNLOADS)/$(UPSTREAM_ISO)"
	@ARCH=$(ARCH) SUBSTRATE_ISO=$(DOWNLOADS)/$(UPSTREAM_ISO) \
	  SUBSTRATE_URL=$(UPSTREAM_URL) OUTPUT=$@ \
	  WORK_DIR=$${BUILD_WORK_DIR:-$(HOME)/build-tmp/cix-installer-$(ARCH)} \
	  BUILD_VERSION=$(VERSION)-$(BUILD_SHA) \
	  bash $(ROOT)/build/build-installer-image.sh
	@echo "[image] scanning the built artifact for credentials"
	@bash $(ROOT)/build/secret-scan-gate.sh $@
	@echo "[image] DONE — $@ ($$(du -h $@ 2>/dev/null | cut -f1))"

# Singularity screensaver settings plugin: copy
# the pinned deb from the store into build/ncz-screensavers-out/. Run on the
# build HOST (needs the store mount) before `make image`; the image recipe
# only verifies (build/check-ssplugin-abi.sh), it never fetches.
ssplugin-stage:
	@bash $(ROOT)/build/stage-screensaver-plugin.sh $(ARCH)

.PHONY: lint lint-image-allowlist test-image-allowlist
# Set ALLOWLIST_RANGE=BASE..HEAD when running lint or lint-image-allowlist.
lint: lint-platform lint-image-allowlist

lint-image-allowlist:
	@test -n "$(ALLOWLIST_RANGE)" || { echo "lint-image-allowlist: ALLOWLIST_RANGE is not set; run: make lint ALLOWLIST_RANGE=BASE..HEAD" >&2; exit 2; }
	@tools/check-image-allowlist-change.py "$(ALLOWLIST_RANGE)"

test-image-allowlist:
	@PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tools/tests -p 'test_image*.py'

# Platform split (docs/PLATFORM-SPLIT-DESIGN.md): the inventory in
# docs/platform-inventory.tsv is the source of truth; post-install/hooks.list.*
# are generated from it and run-all.sh runs only the listed hooks.
lint-platform:
	@bash $(ROOT)/build/lint-platform.sh
	@bash $(ROOT)/build/check-no-ubuntu.sh
	@bash $(ROOT)/tools/check-release-links.sh

gen-hooks-lists:
	@bash $(ROOT)/build/gen-hooks-lists.sh

test-platform:
	@bash $(ROOT)/build/test-platform-lint.sh
	@$(MAKE) --no-print-directory test-cygnus-branding

# Magnetar (NCZ_VARIANT=server) online payload fetch: the variant logic in
# write-usb-image.py (assets move off the medium, pinned; substrate udebs stay;
# desktop demands a baked base.squashfs) and the fetcher's failure semantics
# against a real HTTP server.
.PHONY: test-magnetar-server-variant test-magnetar-server-accel
test-magnetar-server-variant:
	@python3 -m pytest $(ROOT)/build/iso/tests/test_write_usb_image_server_variant.py -q
	@python3 -m pytest $(ROOT)/build/iso/tests/test_kvm_gate_server_matrix.py -q
	@sh $(ROOT)/build/iso/tests/test-ncz-fetch-payload.sh
	@PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s $(ROOT)/tools/tests -p 'test_slowproxy.py'
	@bash $(ROOT)/build/test-kvm-gate-server.sh

# SCOPE-002: the server variant treats a missing/omitting COMPONENTS record as
# opt-in for every accelerator the detected hardware has, the desktop variant
# keeps its pre-SCOPE-002 behaviour byte-for-byte, and the rEFInd menu on server
# stays Console + Rescue Partition only.
test-magnetar-server-accel:
	@bash $(ROOT)/build/test-magnetar-server-accel.sh

# boot-speed regression tests: no Type=oneshot unit may
# sit in multi-user.target's critical chain just to poll for the network.
test-boot-speed:
	@bash $(ROOT)/build/test-boot-speed.sh

# item G: the systemd-timesyncd fast-retry
# drop-in must ship on both arches and time sync must never order the greeter.
test-timesync-retry:
	@bash $(ROOT)/build/test-timesync-retry.sh

# boot sequence (2026-10-06): installer NIC-wait / clock bounds, Sky1-only
# display pin, bounded NetworkManager-wait-online, diag-console alive() order.
test-boot-sequence:
	@bash $(ROOT)/build/test-boot-sequence.sh

secretscan:
	@bash $(ROOT)/build/secret-scan-gate.sh

# NIC/Bluetooth firmware: baked into the d-i initrd (manifests/net-firmware.tsv)
# and every mapped package seeded in the firmware BOM. NCZ_FIRMWARE_POOL=<pool>
# additionally checks the real firmware-*.deb contents.
.PHONY: test-net-firmware
test-net-firmware:
	@bash $(ROOT)/build/test-net-firmware.sh

# Fast NPU SSDT asset check (the gate the retired ISO builder ran in full-mode
# preflight). Useful as a build-host validation step before kicking off a
# full image build (catches the silent-skip regression that shipped ISOs
# without the MS-R1 NPU _HID override). Pass `regen=1` to allow the gate
# to auto-rebuild the CPIO from the committed .asl if it is missing.
npu-ssdt-check:
	@if [ "$(regen)" = "1" ]; then \
	    echo "[npu-ssdt-check] regen=1 -> gate may auto-rebuild missing CPIO"; \
	    bash $(ROOT)/build/npu-ssdt-gate.sh --regen; \
	else \
	    bash $(ROOT)/build/npu-ssdt-gate.sh; \
	fi

# Self-test the NPU SSDT gate (runs positive + 4 negative cases in an
# isolated temp tree, never touches assets/npu/). Requires iasl.
npu-ssdt-selftest:
	@bash $(ROOT)/build/npu-ssdt-gate.sh --self-test

# End-to-end test of the DELIVERY path (not just the asset): iasl compiles the
# committed .asl, the early CPIO carries kernel/firmware/acpi/ssdt-npucre.aml
# as uncompressed newc, the DMI gate keeps O6/O6N boards untouched, and the
# initramfs-tools hook + dracut module stage the table only on an MS-R1.
# Runs against /sys fixtures in a temp dir; no hardware, no root.
test-npu-ssdt-delivery:
	@bash $(ROOT)/build/test-npu-ssdt-delivery.sh

test-amd64-boot-noise:
	@bash $(ROOT)/build/test-amd64-boot-noise.sh

verify: $(OUTPUT_IMAGE)
	@sha256sum $(OUTPUT_IMAGE) | tee $(OUTPUT_IMAGE).sha256

# image-verified: build the image and then run kvm-install-gate-gpt.sh against
# it. The gate installs the just-built image in KVM, boots what it installed,
# and checks the result. ANYTHING INTENDED FOR REAL HARDWARE SHOULD GO THROUGH
# THIS TARGET (or release-image), NOT THE PLAIN `image` -- the 2026-08-26
# 0700-root incident is exactly the class of regression this gate catches at
# build time instead of on hardware. `image` stays fast for dev iteration. The
# gate's workdir defaults to build/kvm-install; override with
# KVM_INSTALL_WORKDIR=/path on the make command line to relocate (the gate
# creates it if missing). See build/kvm-install-gate-gpt.sh for full
# timeout/accel/mem knobs.
image-verified: $(OUTPUT_IMAGE)
	@echo "[image-verified] running kvm-install-gate-gpt.sh against $(OUTPUT_IMAGE)"
	@if [ ! -x "$(ROOT)/build/kvm-install-gate-gpt.sh" ]; then \
	    echo "[image-verified] FATAL: build/kvm-install-gate-gpt.sh missing or not executable" >&2; \
	    exit 1; \
	fi
	@if [ ! -f "$(OUTPUT_IMAGE)" ]; then \
	    echo "[image-verified] FATAL: $(OUTPUT_IMAGE) not present after make image" >&2; \
	    exit 1; \
	fi
	@mkdir -p "$${KVM_INSTALL_WORKDIR:-$(ROOT)/build/kvm-install}"
	@WORK="$${KVM_INSTALL_WORKDIR:-$(ROOT)/build/kvm-install}"; \
	if ! ARCH=$(ARCH) bash "$(ROOT)/build/kvm-install-gate-gpt.sh" "$(OUTPUT_IMAGE)" "$$WORK"; then \
	    rc=$$?; \
	    echo "" >&2; \
	    echo "[image-verified] GATE FAILED (rc=$$rc): $(OUTPUT_IMAGE) is NOT safe to ship to hardware." >&2; \
	    echo "[image-verified] See $$WORK/install.log and $$WORK/boot.log for the failure evidence." >&2; \
	    exit $$rc; \
	fi
	@echo "[image-verified] PASS: $(OUTPUT_IMAGE) is safe to ship to hardware"

# -----------------------------------------------------------------------
# Step 3 — boot test: points at the KVM install gate, which installs the raw
# GPT image onto a virtual disk under edk2 UEFI firmware.
# -----------------------------------------------------------------------
qemu: $(OUTPUT_IMAGE)
	@echo "Use build/kvm-install-gate-gpt.sh $(OUTPUT_IMAGE) for raw-GPT media"

# -----------------------------------------------------------------------
# Cleanup
# -----------------------------------------------------------------------
# iso-staging*/ and *.iso are leftovers of the retired ISO builder on old build
# hosts; nothing writes them now, clean still sweeps them.
clean:
	rm -rf $(BUILD)/iso-staging $(BUILD)/iso-staging-di $(BUILD)/*.iso $(BUILD)/*.img $(BUILD)/*.sha256

distclean: clean
	rm -rf $(DOWNLOADS)

# Cygnus 26.10 branding: generator freshness + contrast gates, and the Singularity
# theme/accent integration (generated override == tokens, schema-compiles, theme
# install path, valid selectors, overlay patch still applies). The rEFInd theme
# QEMU harness (branding/cygnus/tests/test-refind-theme.sh) needs a THEME_DIR/OUT_DIR
# and qemu, so it stays a manual tool and is deliberately not wired here.
test-cygnus-branding:
	@echo "[cygnus] branding generator freshness + contrast gates"
	@python3 $(ROOT)/branding/cygnus/tests/test_cygnus_contrast.py
	@python3 $(ROOT)/branding/cygnus/tests/test_cygnus_singularity.py

# static dual-architecture parity: manifest pairs, ncz-screensavers debs, hook arch-gate lint
# components.py check --gate is the phase 2 registry enforcement entry.
parity:
	python3 build/components.py check --gate
	python3 build/gen-components-registry.py --render-seeds --render-local-debs --render-allowlist --check
	build/test-dual-arch-parity.sh
	build/verify-dual-arch-parity.sh
	build/test-release-parity.sh
	build/test-publish-release-gitlab.sh
	build/test-amd64-intel-vaapi.sh
	build/test-no-software-render.sh
	build/lint-no-software-render.sh
	build/test-singularity-supervisor-forensics.sh
	build/test-mali-only-image.sh
	build/test-console-saver-single-owner.sh
	build/test-installer-screens.sh
	build/test-check-installer-screens.sh
	@bash build/test-installer-ui-wrapper.sh
	@NCZ_BOOT_SCREENS_PYTHON="$${NCZ_BOOT_SCREENS_PYTHON:-$$( [ -x "$$HOME/pyte-venv/bin/python" ] && echo "$$HOME/pyte-venv/bin/python" || echo python3 )}"; \
	$$NCZ_BOOT_SCREENS_PYTHON -c 'import pyte' 2>/dev/null \
		&& NCZ_BOOT_SCREENS_PYTHON="$$NCZ_BOOT_SCREENS_PYTHON" $$NCZ_BOOT_SCREENS_PYTHON build/test-boot-screens-testcopy.py \
		|| echo "test-boot-screens-testcopy: SKIP (pyte not installed for $$NCZ_BOOT_SCREENS_PYTHON: python3 -m venv ~/pyte-venv && ~/pyte-venv/bin/pip install pyte)"
	build/test-installer-brltty-banner.sh
	build/test-installer-flow.sh
	build/test-component-selection.sh
	build/test-magnetar-server-accel.sh
	build/test-usb2-rescan-sky1-only.sh
	build/test-usb2-rescan-greetd.sh
	branding/cygnus/tests/test-refind-theme-config.sh
	build/test-tour-slides.sh
	build/test-ncz-first-login-tour.sh
	build/test-login-notice-order.sh
	build/test-xdg-autostart.sh
	build/test-lite-profile.sh
	build/test-refind-rescue-promotion.sh
	build/test-installer-esp-theme.sh
	build/test-wallpaper-rotator-relogin.sh
	build/test-wallpaper-rotator-interval.sh
	python3 build/test_wallpaper_fit.py
	python3 -m unittest build/iso/tests/test_stage_payload_desktop_guard.py
	python3 -m unittest build/iso/tests/test_patch_initrd_firmware.py
	python3 -m unittest build/iso/tests/test_patch_initrd.py
	python3 -m unittest build/iso/tests/test_debootstrap_repack_determinism.py
	bash build/iso/tests/test-single-preseed.sh
	python3 -m unittest build/iso/tests/test_initrd_preseed_verify.py
	build/test-boot-speed.sh
	build/test-timesync-retry.sh
	bash build/test-time-sync-floor.sh
	build/test-boot-sequence.sh
	build/test-greeter-output-mode.sh
	build/test-greeter-console-fallback.sh
	build/test-boot-splash-select.sh
	bash build/test-console-font-autosize.sh
	bash build/test-guest-ext4-recover.sh
	python3 build/test_display_scale.py
	build/test-chromium-icon.sh
	build/test-libpeas-plugin-icon.sh
	build/test-about-logo-mark.sh
	build/test-run-all-baked-allowlist.sh
	build/test-sky1-audio-policy.sh
	build/test-sky1-media-defaults.sh
	bash build/test-desktop-app-set.sh
	build/test-no-blank-default.sh
	build/test-screensaver-default.sh
	build/test-titlebar-buttons.sh
	build/test-build-singularity-schema-strict.sh
	build/test-overview-dock-clearance.sh
	build/test-screensavers-mandatory-install.sh
	build/test-ssplugin-supply-chain.sh
	@bash build/test-stage-screensaver-plugin-public.sh; rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 77 ]; then exit $$rc; fi
	build/test-ncz-ui.sh
	build/test-sinty-adopt.sh
	bash build/test-ncz-sinty-scheduler.sh
	@bash build/check-sinty-kernel-modules.sh; rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 3 ]; then exit $$rc; fi
	@bash build/test-sinty-kernel-modules.sh; rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 3 ]; then exit $$rc; fi
	build/test-debconf-choices.sh
	build/test-t2-wifi-no-unload.sh
	build/test-wpa-cfg80211-order.sh
	build/test-release-identity.sh
	build/check-release-identity-gate.sh conf $(ROOT)/release.conf
	build/test-server-branding.sh
	build/check-server-codename.sh
	build/test-base-stamp.sh
	build/test-rootfs-snapshot.sh
	bash build/test-wallpaper-pack-stage.sh
	build/test-reap-images.sh
	REPO_ROOT=$(ROOT) bash build/test-amd64-kernel-classifier.sh
	bash build/test-amd64-t2-detect.sh
	bash build/test-t2-dkms-hook.sh
	bash build/test-t2-fancontrol-package.sh
	bash build/test-kernel-meta-debs.sh
	bash build/test-ncz-t2-sleep.sh
	bash build/test-image-kernel-lines.sh
	bash build/test-efi-boot-label.sh
	bash build/test-t2-mce-nobootlog.sh
	bash build/test-amd64-pcie-native.sh
	bash build/test-t2-power-cap.sh
	bash build/test-t2-trackpad-rebind.sh
	bash build/test-resume-modeset.sh
	bash build/check-hook-registration.sh
	bash build/test-nouveau-runpm.sh
	bash build/test-install-options.sh
	bash build/test-gpu-probe-no-hang.sh
	bash build/test-gpu-accel-rocm-sim.sh
	bash build/test-hook-watchdog.sh
	bash build/test-amd64-cuda-gates.sh
	bash build/test-cuda-setup-drv-mark.sh
	build/test-arm64-freshness-gate.sh
	bash build/test-singularity-pins.sh
	build/test-singularity-mali-shaders.sh
	bash build/test-singularity-patch-invariants.sh
	@bash build/test-singularity-deb-version.sh; rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 77 ]; then exit $$rc; fi
	build/test-overlay-modversions.sh
	build/test-module-abi-gate.sh
	build/test-amd64-dracut-isolation.sh
	python3 -I build/test-boot-manifest-parity.py
	build/test-kernel-default-policy.sh
	build/test-rescue-kernel-channel.sh
	build/test-late-npu-aipu.sh
	build/test-sky1-kernel-discovery.sh
	build/test-verify-drivers.sh
	build/test-diag-busybox.sh
	build/test-fetch-aria2c.sh
	bash build/test-converged-fetch.sh
	build/test-gpu-install-progress.sh
	build/test-preseed-consistency.sh
	build/test-early-command-shape.sh
	build/test-install-feedback.sh
	build/test-progress-bar-drive.sh
	build/test-firstboot-gpu.sh
	build/test-dkms-btf-toolchain.sh
	@bash build/test-mali-overlay-abi-guard.sh; rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 77 ]; then exit $$rc; fi
	@if command -v mke2fs >/dev/null 2>&1 && command -v debugfs >/dev/null 2>&1; then bash build/test-installed-target-verifier.sh; else echo 'test-installed-target-verifier: SKIP (no e2fsprogs)'; fi
	bash build/test-verify-dkms-shipping-kernels.sh
	build/test-fwupd-i2c-mask.sh
	build/test-apt-sources-offline-canary.sh
	build/test-dkms-prep-keep-going.sh
	build/test-headers-prepare-pristine.sh
	@bash build/test-kernel-hook-no-downgrade.sh; rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 77 ]; then exit $$rc; fi
	build/test-dkms-prep-genksyms.sh
	build/test-stale-singularity-prune.sh
	build/test-kernel-purity-pin.sh
	build/test-kernel-purity-guards.sh
	build/test-sky1-mali-only-74.sh
	bash build/test-apt-separation.sh
	bash build/test-ncz-repo-policy.sh
	bash build/test-reprepro-publish-pool-arch.sh
	bash build/test-no-ubuntu.sh
	bash build/test-no-pin-literals.sh
	bash build/test-forky-inrelease-fixture.sh
	bash build/test-ncz-apt-policy-deb.sh
	bash build/test-ncz-fixes-debs.sh
	bash build/test-ncz-boot-fixes-sky1-quirk.sh
	bash build/test-ncz-performance-mode-gpu-pin.sh
	bash build/test-apt-sources-hook-container.sh
	bash build/test-ncz-cli-basics.sh
	bash build/test-ncz-cli-install-mnemos-deps.sh
	bash build/test-ncz-cli-embedder.sh
	bash build/test-ncz-cli-models-catalog.sh
	bash build/test-ncz-cli-install-zoder.sh
	bash build/test-ncz-cli-install-zeroclaw.sh
	bash build/test-ncz-agent-cli-basics.sh
	bash build/test-ncz-agent-cli-idempotency.sh
	bash build/test-ncz-compat-paths.sh
	bash build/test-install-extra-local-debs.sh
	bash build/test-desktop-mirror-local-debs.sh
	bash build/test-sid-pin.sh
	bash build/test-forky-mirror-snapshot.sh
	build/test-no-debian-kernel.sh
	bash build/test-image-assets.sh
	bash build/test-firmware-bom-hook.sh
	bash build/test-firmware-arch-bom.sh
	bash build/test-desktop-apt-require.sh
	bash build/test-build-inputs.sh
	bash build/test-pin-coherence.sh
	bash build/test-determinism-pin-current.sh
	bash build/lint-platform.sh
	bash build/test-kernel-revision-pin.sh
	bash build/test-installer-base-kernel-seeds.sh
	bash build/test-stage-hook-libs.sh
	bash build/test-hook-lib-resolution.sh
	bash build/test-apt-progress-shim.sh
	bash build/test-dkms-prep-all-kernels.sh
	bash build/test-dkms-register-all-kernels.sh
	bash build/test-gate-phase2-root.sh
	bash build/test-gate-entry-boot-writeout.sh
	bash build/test-vpu-loader-dropin.sh
	@bash build/test-failsafe-gate.sh; rc=$$?; if [ $$rc -ne 0 ] && [ $$rc -ne 77 ]; then exit $$rc; fi
	bash build/test-reserved-usernames.sh
	bash build/test-ensure-user.sh
	bash build/test-ncz-sys-group.sh
	bash build/test-link-sky1-kernels.sh
	bash build/test-stage-sky1-kernel-debs.sh
	bash build/test-secret-scan-gate.sh
	@python3 -m pytest $(ROOT)/build/iso/tests/test_asset_kernel_ignore_selftests.py -q
	@python3 -m pytest $(ROOT)/build/iso/tests/test_forky_provenance_deb_control.py $(ROOT)/build/iso/tests/test_scan_upstream_test_key.py -q
	bash build/test-gate-chown-back.sh
	bash build/test-fresh-clone-inputs.sh
	bash build/test-deb-rev-defaults.sh
	bash build/test-npu-dkms-deferral.sh
	bash build/test-cix-deb-server-skip.sh
	bash build/test-cix-unit-modes.sh
	bash build/test-remote-access-wayvnc.sh
	bash build/test-remote-access-select.sh
	bash build/test-boot-splash-unit.sh
	bash build/test-greeter-vt-ordering.sh
	bash build/test-greeter-scanout-gate.sh
	bash build/test-npu-ssdt-delivery.sh
	bash build/test-amd64-boot-noise.sh
	bash build/test-pam-systemd-user.sh
	bash build/test-greetd-locale-pam.sh
	bash build/test-hooks-fail-loudly.sh
	$(MAKE) --no-print-directory test-cygnus-branding

# -----------------------------------------------------------------------
# Determinism + single entrypoint
# -----------------------------------------------------------------------
# The substrate pin for ARCH, printed with no side effects.  Consumed by
# build/gen-base-pin.sh and build/build-image.sh so the Makefile stays the one
# place the substrate SHA is defined.  (SUBSTRATE_SHA is selected by the ARCH
# conditionals above and can still be overridden on the command line.)
print-substrate-sha:
	@printf '%s\n' '$(SUBSTRATE_SHA)'

# One-command whole-pipeline build (preflight -> refresh substrate -> stage
# inputs -> refresh sources -> offline mirror -> provenance on the inputs ->
# layers -> image -> provenance gate -> KVM gate -> receipt -> archive copy).  Extra flags go in RELEASE_IMAGE_ARGS, e.g.
#   make release-image ARCH=amd64 RELEASE_IMAGE_ARGS="--dry-run"
release-image:
	@bash $(ROOT)/build/build-image.sh --arch $(ARCH) $(RELEASE_IMAGE_ARGS)

# Regenerate manifests/determinism.pin from the authoritative pins (review + commit).
gen-base-pin:
	@bash $(ROOT)/build/gen-base-pin.sh

# Unit-level determinism tests (derivation + wrapper byte-stability), including
# the Magnetar payload (asset bundle, offline pool, sha256 sidecars).
test-build-determinism:
	@bash $(ROOT)/build/test-build-determinism.sh
	@python3 -m pytest $(ROOT)/build/iso/tests/test_magnetar_payload_determinism.py -q

# The image CI: trigger runner + the desktop/server x amd64/arm64 matrix
# (no image is built; the matrix test runs a stub build-image.sh).
.PHONY: test-image-ci image-ci-matrix image-ci-status
test-image-ci:
	@bash $(ROOT)/build/test-image-ci-run.sh
	@bash $(ROOT)/build/test-image-ci-matrix.sh

# Print the four-cell plan (dry run; starts nothing).
image-ci-matrix:
	@bash $(ROOT)/build/image-ci-matrix.sh $(IMAGE_CI_MATRIX_ARGS)

# The release-candidate grid for HEAD (or IMAGE_CI_MATRIX_ARGS="--ref R --from DIR").
image-ci-status:
	@bash $(ROOT)/build/image-ci-matrix.sh --status $(IMAGE_CI_MATRIX_ARGS)

# CLI / plan / fingerprint / both-arch tests for the single entrypoint.
test-build-image:
	@bash $(ROOT)/build/test-build-image.sh
	@bash $(ROOT)/build/test-build-converged-online.sh

# Both-direction tests for the hardened layer checks
# (build/layers-preflight.sh + build/check-layers.sh; design rule 2026-10-10).
test-layers-hardening:
	@bash $(ROOT)/build/test-layers-hardening.sh
	@bash $(ROOT)/build/test-layer-gates.sh

# Everything about the build process itself (no image is built).
test-build: test-build-determinism test-build-image test-layers-hardening test-image-ci
	@echo "[test-build] OK: determinism + entrypoint + layer-hardening tests passed"

# Compare two built artifacts with the documented normalisation rules.
#   make compare-images COMPARE_IMAGE_ARGS="--arch amd64 A.img B.img"
compare-images:
	@bash $(ROOT)/build/compare-images.sh $(COMPARE_IMAGE_ARGS)
