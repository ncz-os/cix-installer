# Review fixes for Sinty scheduler wiring — 2026-12-01

This document records the automated reviewer findings, whether they were real, evidence, and what changed.

## Finding 1
**File:** build/check-sinty-scheduler-image.sh line 82  
**Severity:** blocking  
**REAL/NOT REAL:** REAL  
**Evidence:** WIRED was set solely from KVER + HAS_MODULE. A fixture with modules.dep listing sinty_scheduler.ko but no daemon was reported as wired and then failed eight per-file checks instead of being reported as not wired.  
**What changed:** Moved DAEMON definition before WIRED and require `[ -e "$DAEMON" ]` for WIRED=1. Now a root with module but no daemon is reported as `not wired` rather than as missing-file failures.

## Finding 2
**File:** assets/sinty-scheduler/ncz-performance line 76  
**Severity:** blocking  
**REAL/NOT REAL:** REAL  
**Evidence:** module_available used grep pattern `(^|/)sinty_scheduler\.ko(\.[a-z0-9]+)?:` and returned false when modules.dep was missing even if /sys/kernel/sinty_scheduler existed; pattern did not match all basename variants the daemon accepts.  
**What changed:** Rewrote module_available to grep `sinty_scheduler\.ko[^:]*:` and return 0 on match; treat missing modules.dep as unavailable only when /sys/kernel/sinty_scheduler is also absent. Matches daemon's `base.startsWith("sinty_scheduler.ko")` logic.

## Finding 3
**File:** packaging/ncz-sinty-scheduler/build.sh line 116  
**Severity:** blocking  
**REAL/NOT REAL:** REAL  
**Evidence:** build.sh passed `-Dcpu="$ZIG_CPU"` to `zig build`. Pinned build.zig at f94210b3d2f0 uses `b.standardTargetOptions(.{})` which does not accept `-Dcpu`; Zig 0.16 rejects unknown option. ZIG_CPU was unused.  
**What changed:** Removed ZIG_CPU variable and `-Dcpu` flag. Encoded CPU into target query via `-Dtarget=x86_64-linux-gnu.x86_64_v2` for amd64 and `-Dtarget=aarch64-linux-gnu.baseline` for arm64. Updated test to verify absence of `-Dcpu` and that recipe builds with `-Dtarget` only. Build not performed in this workspace (no Zig 0.16); noted as NOT verified.

## Finding 4
**File:** packaging/ncz-sinty-scheduler/build.sh line 54  
**Severity:** should-fix  
**REAL/NOT REAL:** REAL  
**Evidence:** Manifest notes claim byte-reproducible builds, but binary links gio-2.0 from host via pkg-config and `--search-prefix /usr`; no glibc/libglib pin. No sinty-schedd staged, no Zig toolchain available.  
**What changed:** Updated docs/PERFORMANCE-SCHEDULER.md to remove byte-reproducible claim and note verifier inability to reproduce. No recipe pin change; reproducibility remains unverified.

## Finding 5
**File:** docs/SINTY-WIRING-20261201.md line 230  
**Severity:** should-fix  
**REAL/NOT REAL:** REAL  
**Evidence:** Doc claimed 40 passed / 55 failed on 59895eaa. Actual run of new test file against base tree yields 58 passed / 37 failed; several cases pass vacuously on base.  
**What changed:** Updated test evidence to 58 passed, 37 failed on 59895eaa; 95 passed, 0 failed on this branch.

## Finding 6
**File:** docs/SINTY-WIRING-20261201.md line 300  
**Severity:** should-fix  
**REAL/NOT REAL:** REAL  
**Evidence:** Doc stated arm64 Desktop gets service. Arm64 module source is in-tree linux-cix, no built kernel package in workspace to verify modules.dep listing; claim unsupported.  
**What changed:** Updated section to note arm64 module listing not verified in this workspace; no built kernel package.

## Finding 7
**File:** docs/PERFORMANCE-SCHEDULER.md line 12  
**Severity:** nit  
**REAL/NOT REAL:** REAL  
**Evidence:** Table row said service runs, reports "not installed", does nothing for 7.3 boot. CLI actually exits 3 unavailable.  
**What changed:** Updated table row to note CLI reports unavailable (exit 3) while Settings switch reads not installed.

## NOT verified items
- Finding 3 build reproducibility: Zig 0.16.0 not available in workspace; daemon not built, sha256/size not published. Stub-zig test kept.
- Finding 4 byte-reproducibility: No Zig toolchain, no pinned glib/libc container; claim dropped.
- Finding 6 arm64 7.4 kernel module listing: No built kernel package in workspace; marked not verified.
