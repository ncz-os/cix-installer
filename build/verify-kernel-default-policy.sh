#!/bin/bash
# verify-kernel-default-policy.sh -- enforce the NCZ-OS TWO-LINE kernel matrix
# at build time, BEFORE staging anything that becomes a boot kernel.
#
# Policy (operator 2026-11-20/21; rescinds the one-kernel rules of 2026-10-05
# and 2026-11-16). Every image ships TWO kernel lines on both arches:
#   Desktop: default = the next line, extra "Stable" boot entry = stable line.
#   Server:  default = the stable line, extra "Edge" boot entry = next line.
#   Installer kernel and recovery/rescue-partition kernel = the STABLE line on
#   every image, independent of the flavour default. Rescue is INDEPENDENT of
#   the default (RESCUE_SAME_KERNEL=0) and boots the stable line with the
#   accelerator drivers blacklisted.
# "Edge" is ONLY a boot-menu label -- never an apt channel (EDGE_ENABLED=0).
# Packages are versioned and co-installable: linux-image-<KVER> /
# linux-headers-<KVER> per line.
#
# The ONLY source of kernel versions, per-flavour defaults, extra-entry labels
# and the installer/recovery line is assets/kernel/KERNEL-LINES, read through
# build/lib/kernel-lines.sh (ncz_kl_*). This verifier never restates a KVER.
#
# What this verifier checks (any failure exits 1):
#   1. the KERNEL-LINES contract exists and passes ncz_kl_validate.
#   2. KERNEL-POLICY: schema 2, RESCUE_SAME_KERNEL=0, rescue/installer/recovery
#      line = the contract's stable line, EDGE_ENABLED=0, no edge assets, the
#      rc-default allowance matches the default line, rescue blacklists present.
#   3. defaults match flavour: default-kernel.json is the checked compatibility
#      view of the DESKTOP default (both arches), never a second source.
#   4. both line artifacts per arch: the committed pins equal KERNEL-LINES and
#      the manifests record real sha256 hashes once a build is staged. A line
#      with no staged build is PENDING.
#   5. installer and recovery pins = the stable line (paths from KERNEL-POLICY).
#   6. the staged Sky1 pointer (assets/kernel-manifest.json, mainline.release,
#      assets/kernel/mainline when present) names a contract line or the
#      lifecycle PREVIOUS build while the new lines are being staged.
#   7. build/check-kernel-lifecycle.py: no retired/too-old pin, every pin
#      matches the contract (missing file = FAIL).
#
# PENDING handling: in --strict (build) mode every PENDING fails closed; in
# non-strict mode the gate passes with a clear WARN per pending item, so a
# checkout can be validated while the 7.3.5 / 7.4.0-rc4 builds are staged.
#
# Usage:
#   verify-kernel-default-policy.sh [--root <repo-root>] [--arch arm64|amd64]
#                                   [--strict]
# Exit codes: 0 policy satisfied, 1 policy violated, 2 misuse.
#
# Invoked from build-installer-image.sh, build-squashfs-layers.sh,
# build-baked-rootfs.sh and make kernel-debs (non-strict pre-flight), and from
# build/check-default-kernel.sh.
set -uo pipefail
export LC_ALL=C

ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
ARCH="${ARCH:-}"
STRICT=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --root) ROOT="$2"; shift 2 ;;
        --arch) ARCH="$2"; shift 2 ;;
        --strict) STRICT=1; shift ;;
        -h|--help)
            sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "[kernel-default-policy] ERROR: unknown arg '$1'" >&2; exit 2 ;;
    esac
done

[ -n "$ROOT" ] && [ -d "$ROOT" ] || {
    echo "[kernel-default-policy] ERROR: --root '$ROOT' is not a directory" >&2
    exit 2
}

# Arch inference (release.conf, then dpkg) -- unchanged contract.
if [ -z "$ARCH" ]; then
    if [ -s "$ROOT/release.conf" ]; then
        ARCH=$(grep -E '^[[:space:]]*NCZ_TARGET_ARCH[[:space:]]*=' "$ROOT/release.conf" \
               | head -1 | sed -nE 's/.*=[[:space:]]*"?([^"]+)"?.*/\1/p') || true
    fi
fi
if [ -z "$ARCH" ] && command -v dpkg >/dev/null 2>&1; then
    ARCH=$(dpkg --print-architecture 2>/dev/null || true)
fi
case "$ARCH" in
    arm64|aarch64) ARCH=arm64 ;;
    amd64|x86_64) ARCH=amd64 ;;
    "")
        echo "[kernel-default-policy] ERROR: could not determine ARCH (set --arch or NCZ_TARGET_ARCH)" >&2
        exit 2
        ;;
    *)
        echo "[kernel-default-policy] ERROR: unsupported ARCH '$ARCH' (want arm64 or amd64)" >&2
        exit 2
        ;;
esac

log()  { printf '[kernel-default-policy] %s\n' "$*"; }
warn() { printf '[kernel-default-policy] WARN: %s\n' "$*" >&2; }
err()  { printf '[kernel-default-policy] FAIL: %s\n' "$*" >&2; FAIL=1; }
FAIL=0
# pending: fail closed in strict (build) mode, clear WARN otherwise.
pending() {
    if [ "$STRICT" = 1 ]; then
        err "$* (PENDING fails closed in strict/build mode)"
    else
        warn "$*"
    fi
}

is_prerelease() { case "$1" in *-rc[0-9]*) return 0 ;; *) return 1 ;; esac; }
is_debian_kernel() {
    case "$1" in *-arm64|*-amd64|7.1.*|7.1-*) return 0 ;; esac
    return 1
}

# ---------------------------------------------------------------------------
# Check 1: the two-line contract. It is the ONLY source of kernel versions;
# a missing or inconsistent contract fails closed in BOTH modes.
# ---------------------------------------------------------------------------
KL_LIB="$ROOT/build/lib/kernel-lines.sh"
KL_FILE="$ROOT/assets/kernel/KERNEL-LINES"
if [ ! -s "$KL_FILE" ] || [ ! -r "$KL_LIB" ]; then
    err "assets/kernel/KERNEL-LINES or build/lib/kernel-lines.sh missing -- the two-line contract is the only source of kernel versions"
    echo "[kernel-default-policy] POLICY VIOLATED -- refusing to continue" >&2
    exit 1
fi
export NCZ_KERNEL_LINES_FILE="$KL_FILE"
# shellcheck source=build/lib/kernel-lines.sh
. "$KL_LIB"
if [ "$STRICT" = 1 ]; then export NCZ_KL_STRICT=1; else export NCZ_KL_STRICT=0; fi
if ! ncz_kl_validate >/dev/null 2>&1; then
    err "KERNEL-LINES fails ncz_kl_validate (inconsistent two-line matrix)"
    ncz_kl_validate 2>&1 | sed 's/^/[kernel-default-policy]   /' >&2 || true
    # Every check below derives its expectations from this contract; with an
    # inconsistent matrix there is nothing trustworthy to validate against.
    echo "[kernel-default-policy] POLICY VIOLATED -- refusing to continue" >&2
    exit 1
fi
log "KERNEL-LINES contract consistent (stable + next, both arches, both flavours)"

# ---------------------------------------------------------------------------
# Check 2: KERNEL-POLICY rules (no KVER is restated there).
# ---------------------------------------------------------------------------
POLICY_FILE="$ROOT/assets/kernel/KERNEL-POLICY"
policy_get() { sed -nE "s/^$1=([^[:space:]#]+).*/\1/p" "$POLICY_FILE" | head -1; }
if [ ! -s "$POLICY_FILE" ]; then
    err "assets/kernel/KERNEL-POLICY missing"
else
    [ "$(policy_get POLICY_SCHEMA)" = 2 ] \
        || err "KERNEL-POLICY POLICY_SCHEMA is not 2 (the one-kernel policy is rescinded)"
    [ "$(policy_get KERNEL_LINES_FILE)" = assets/kernel/KERNEL-LINES ] \
        || err "KERNEL-POLICY KERNEL_LINES_FILE must point at assets/kernel/KERNEL-LINES"
    # Rescue is independent of the default and boots the stable line.
    case "$(policy_get RESCUE_SAME_KERNEL)" in
        0) log "rescue is independent of the default (RESCUE_SAME_KERNEL=0)" ;;
        *) err "RESCUE_SAME_KERNEL must be 0: rescue/recovery boot the stable line, not the flavour default" ;;
    esac
    installer_line="$(ncz_kl_get INSTALLER_LINE 2>/dev/null || true)"
    recovery_line="$(ncz_kl_get RECOVERY_LINE 2>/dev/null || true)"
    # Each policy key is checked against ITS OWN contract key. Under the
    # matrix all three are the stable line, but the comparison never assumes
    # that: a contract that moves one of them is caught per key.
    for key in INSTALLER_LINE RECOVERY_LINE RESCUE_LINE; do
        case "$key" in
            INSTALLER_LINE) want="$installer_line" ;;
            RECOVERY_LINE|RESCUE_LINE) want="$recovery_line" ;;
        esac
        got="$(policy_get "$key")"
        if [ -z "$want" ]; then
            err "KERNEL-LINES has no $key (RESCUE_LINE mirrors RECOVERY_LINE)"
        elif [ "$got" != "$want" ]; then
            err "KERNEL-POLICY $key='$got' != KERNEL-LINES '$want' (installer/recovery/rescue are the stable line on every image)"
        fi
    done
    # "Edge" is a boot-menu label only: no apt channel, no edge assets.
    case "$(policy_get EDGE_ENABLED)" in
        ""|0) ;;
        *) err "EDGE_ENABLED must stay 0: 'Edge' is a boot-menu label, never an apt channel" ;;
    esac
    for edge_asset in "$ROOT/assets/kernel/edge" "$ROOT/assets/kernel/amd64-edge"; do
        if [ -e "$edge_asset" ]; then
            err "${edge_asset#"$ROOT"/} still exists; there is no edge channel (the label lives in KERNEL-LINES EXTRA_LABEL_server)"
        fi
    done
    # rc allowance: the DESKTOP default of the selected arch decides.
    default_kver="$(ncz_kl_default_kver desktop "$ARCH" 2>/dev/null || true)"
    rc_allowed="$(policy_get RC_DEFAULT_ALLOWED)"
    rc_note="$(policy_get RC_DEFAULT_EXPIRY_NOTE)"
    if [ -n "$default_kver" ]; then
        if is_prerelease "$default_kver"; then
            # The default IS an -rcN: the allowance must be present and dated.
            if [ "${rc_allowed:-0}" != 1 ]; then
                err "desktop default '$default_kver' is an -rcN but RC_DEFAULT_ALLOWED is not 1"
            elif [ -z "$rc_note" ]; then
                err "RC_DEFAULT_ALLOWED=1 but RC_DEFAULT_EXPIRY_NOTE is empty (must say which final release replaces the rc)"
            else
                log "rc desktop default '$default_kver' allowed (expiry note present)"
            fi
        else
            # The default is a FINAL release: an allowance still set is stale.
            if [ "${rc_allowed:-0}" = 1 ]; then
                err "RC_DEFAULT_ALLOWED=1 is stale: the desktop default '$default_kver' is no longer an -rcN"
            fi
        fi
    fi
    # Rescue accelerator blacklists (mechanism unchanged from the one-kernel era).
    if [ "$ARCH" = amd64 ]; then
        [ -n "$(policy_get RESCUE_AMD64_BLACKLIST_T2)" ] \
            || err "RESCUE_AMD64_BLACKLIST_T2 is empty in KERNEL-POLICY"
        [ -n "$(policy_get RESCUE_AMD64_BLACKLIST_GENERIC)" ] \
            || err "RESCUE_AMD64_BLACKLIST_GENERIC is empty in KERNEL-POLICY"
    else
        [ -n "$(policy_get RESCUE_ARM64_BLACKLIST)" ] \
            || err "RESCUE_ARM64_BLACKLIST is empty in KERNEL-POLICY"
    fi
fi

# ---------------------------------------------------------------------------
# Check 3: defaults match flavour. default-kernel.json is the compatibility
# view of the DESKTOP default; the server default is the stable line and is
# asserted straight from the contract.
# ---------------------------------------------------------------------------
DK="$ROOT/assets/kernel/default-kernel.json"
if [ ! -s "$DK" ]; then
    err "assets/kernel/default-kernel.json missing (compatibility view of the KERNEL-LINES desktop default)"
elif ! command -v python3 >/dev/null 2>&1; then
    err "python3 is required to check default-kernel.json"
elif ! python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$DK" >/dev/null 2>&1; then
    err "assets/kernel/default-kernel.json is not valid JSON"
else
    for arch in amd64 arm64; do
        want="$(ncz_kl_default_kver desktop "$arch" 2>/dev/null || true)"
        got="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));a=d.get(sys.argv[2]);print(a.get("kver","") if isinstance(a,dict) else "")' "$DK" "$arch" 2>/dev/null || true)"
        if [ -z "$want" ]; then
            err "KERNEL-LINES has no desktop default for $arch"
        elif [ "$got" != "$want" ]; then
            err "default-kernel.json $arch.kver '$got' != KERNEL-LINES desktop default '$want' (wrong default for the flavour)"
        else
            log "desktop default $arch = '$got' (matches KERNEL-LINES)"
        fi
    done
    for flavour in desktop server; do
        dl="$(ncz_kl_default_line "$flavour" 2>/dev/null || true)"
        el="$(ncz_kl_extra_line "$flavour" 2>/dev/null || true)"
        label="$(ncz_kl_extra_label "$flavour" 2>/dev/null || true)"
        # Distinguish missing keys from invalid values, and require both line
        # names to be real contract lines (the extra entry is the OTHER line).
        if [ -z "$dl" ] || [ -z "$el" ] || [ -z "$label" ]; then
            err "KERNEL-LINES $flavour matrix incomplete (default='$dl' extra='$el' label='$label')"
        elif [ "$dl" = "$el" ]; then
            err "KERNEL-LINES $flavour default and extra line are both '$dl' (the extra entry must be the OTHER line)"
        else
            case "$dl" in stable|next) ;; *) err "KERNEL-LINES DEFAULT_LINE_$flavour='$dl' is not stable|next" ;; esac
            case "$el" in stable|next) ;; *) err "KERNEL-LINES EXTRA_LINE_$flavour='$el' is not stable|next" ;; esac
            log "$flavour: default line '$dl', extra entry '$label' = line '$el'"
        fi
    done
fi

# ---------------------------------------------------------------------------
# Check 4: both line artifacts per arch, with hashes once staged.
# ---------------------------------------------------------------------------
# manifest_hashes <file> <kind>: staged manifests must record a sha256 for the
# versioned image and headers packages; pending manifests must record NOTHING
# (hashes are never invented).
check_manifest_pending_or_hashes() {
    local man="$1" label="$2" empty_key="$3"
    if [ ! -s "$man" ]; then
        pending "$label: manifest ${man#"$ROOT"/} not written yet -- no staged build recorded"
        return
    fi
    if ! python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$man" >/dev/null 2>&1; then
        err "$label: ${man#"$ROOT"/} is not valid JSON (malformed manifest is a hard error, not PENDING)"
        return
    fi
    local status n
    status="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("artifacts_status",""))' "$man" 2>/dev/null || true)"
    n="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));v=d.get(sys.argv[2]) or {};print(len(v) if isinstance(v,(dict,list)) else 0)' "$man" "$empty_key" 2>/dev/null || echo 0)"
    if [ "$status" = pending ]; then
        # Declared pending: the pin is committed, the build is not staged yet.
        if [ "$n" != 0 ]; then
            err "$label: manifest declares artifacts_status=pending but records artifacts -- hashes must come from a real staged build"
        else
            pending "$label: artifacts_status=pending, no staged build yet (${man#"$ROOT"/})"
        fi
        return
    fi
    if [ "$n" = 0 ]; then
        pending "$label: manifest records no artifacts and no pending marker -- no staged build yet (${man#"$ROOT"/})"
        return
    fi
    # Staged: every recorded artifact entry must carry a real sha256.
    if ! python3 -c '
import json,re,sys
d=json.load(open(sys.argv[1]))
v=d.get(sys.argv[2]) or {}
entries=v.values() if isinstance(v,dict) else v
bad=[e for e in entries if not re.match(r"^[0-9a-f]{64}$",str((e or {}).get("sha256","")))]
sys.exit(1 if bad else 0)' "$man" "$empty_key" >/dev/null 2>&1; then
        err "$label: staged manifest has artifact entries without a valid sha256"
    else
        log "$label: staged artifacts recorded with sha256 hashes"
    fi
}

# amd64 stable line: committed pointer + manifest must equal KERNEL-LINES.
stable_amd64="$(ncz_kl_kver stable amd64 2>/dev/null || true)"
stable_amd64_pkg="$(ncz_kl_pkg stable amd64 2>/dev/null || true)"
next_amd64="$(ncz_kl_kver next amd64 2>/dev/null || true)"
if [ -n "$stable_amd64" ]; then
    got="$(tr -d '[:space:]' < "$ROOT/assets/kernel/amd64-stable/KVER" 2>/dev/null || true)"
    if [ "$got" != "$stable_amd64" ]; then
        err "assets/kernel/amd64-stable/KVER '$got' != KERNEL-LINES stable amd64 '$stable_amd64'"
    elif is_debian_kernel "$got"; then
        err "amd64 stable KVER '$got' names a Debian-archive kernel"
    elif [[ "$got" == *aerfix* || "$got" == *aer9011* ]]; then
        err "amd64 stable KVER '$got' uses a retired AER flavour (aerfix/aer9011)"
    else
        log "amd64 stable pin '$got'"
    fi
    gotpkg="$(tr -d '[:space:]' < "$ROOT/assets/kernel/amd64-stable/PKGVERSION" 2>/dev/null || true)"
    if [ -n "$stable_amd64_pkg" ] && [ "$stable_amd64_pkg" != PENDING ] && [ "$gotpkg" != "$stable_amd64_pkg" ]; then
        err "assets/kernel/amd64-stable/PKGVERSION '$gotpkg' != KERNEL-LINES '$stable_amd64_pkg'"
    fi
    aman="$ROOT/assets/kernel/amd64-stable-manifest.json"
    if [ -s "$aman" ]; then
        mk="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("kver",""))' "$aman" 2>/dev/null || true)"
        [ "$mk" = "$stable_amd64" ] || err "amd64-stable-manifest.json kver '$mk' != stable amd64 '$stable_amd64'"
        # The 2010 boot-GPU fix is mandatory for the T2 line once staged.
        t2_patch="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print((d.get("source") or d.get("required_source") or {}).get("t2_cyclops_patch",""))' "$aman" 2>/dev/null || true)"
        case "$t2_patch" in
            *2010-vga-switcheroo-keep-boot-gpu-guard-on-non-t2-apple.patch)
                log "amd64 stable: 2010 boot-GPU fix asserted ($t2_patch)" ;;
            *)
                err "amd64 stable manifest does not assert the 2010 boot-GPU fix (source/required_source.t2_cyclops_patch)" ;;
        esac
    fi
    check_manifest_pending_or_hashes "$aman" "amd64 stable line" artifacts
fi
# amd64 next line: the per-line manifest lands with the payload job (P3a).
if [ -n "$next_amd64" ]; then
    nman="$ROOT/assets/kernel/amd64-next-manifest.json"
    if [ -s "$nman" ]; then
        mk="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("kver",""))' "$nman" 2>/dev/null || true)"
        [ "$mk" = "$next_amd64" ] || err "amd64-next-manifest.json kver '$mk' != next amd64 '$next_amd64'"
    fi
    check_manifest_pending_or_hashes "$nman" "amd64 next line" artifacts
fi

# arm64: the sky1 manifest records BOTH lines (P3b two-line shape:
# kernel_lines.stable + kernel_lines.next); the legacy single-line shape
# recorded only the DEFAULT (next) line. Both are checked against KERNEL-LINES.
stable_arm64="$(ncz_kl_kver stable arm64 2>/dev/null || true)"
next_arm64="$(ncz_kl_kver next arm64 2>/dev/null || true)"
stable_arm64_pkg="$(ncz_kl_pkg stable arm64 2>/dev/null || true)"
next_arm64_pkg="$(ncz_kl_pkg next arm64 2>/dev/null || true)"
sky1_two_line=0
if [ -n "$next_arm64" ]; then
    sman="$ROOT/assets/kernel/sky1-manifest.json"
    if [ -s "$sman" ]; then
        if python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));kl=d.get("kernel_lines");sys.exit(0 if isinstance(kl,dict) and kl else 1)' "$sman" >/dev/null 2>&1; then
            sky1_two_line=1
            if two_line_out="$(python3 -c '
import json,sys
p,sk,sp,nk,np_=sys.argv[1:6]
d=json.load(open(p))
kl=d.get("kernel_lines") or {}
errs=[]; joined=[]
for line,k,pkg in (("stable",sk,sp),("next",nk,np_)):
    e=kl.get(line) or {}
    if not e:
        errs.append("kernel_lines.%s missing -- both lines are staged" % line); continue
    ek=e.get("kver",""); ev=e.get("package_version","")
    if ek != k:
        errs.append("kernel_lines.%s.kver %r != KERNEL-LINES %s arm64 %r" % (line,ek,line,k))
    if pkg and pkg != "PENDING" and ev != pkg:
        errs.append("kernel_lines.%s.package_version %r != KERNEL-LINES %r" % (line,ev,pkg))
    joined.append(k)
want=" + ".join(joined)
dk=d.get("kver","")
if dk != want:
    errs.append("kver %r != the two-line summary %r" % (dk,want))
print("\n".join(errs))
sys.exit(1 if errs else 0)' "$sman" "$stable_arm64" "$stable_arm64_pkg" "$next_arm64" "$next_arm64_pkg" 2>&1)"; then
                log "sky1-manifest.json records both arm64 lines (match KERNEL-LINES)"
            else
                while IFS= read -r _l; do
                    [ -n "$_l" ] && err "sky1-manifest.json: $_l"
                done <<< "$two_line_out"
            fi
        else
            mk="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("kver",""))' "$sman" 2>/dev/null || true)"
            [ "$mk" = "$next_arm64" ] || err "sky1-manifest.json kver '$mk' != the arm64 default (next) line '$next_arm64'"
        fi
    fi
    check_manifest_pending_or_hashes "$sman" "arm64 kernel lines (sky1 manifest)" debs
fi
if [ -n "$stable_arm64" ]; then
    if [ "$sky1_two_line" = 1 ]; then
        # The stable line is recorded inside the shared two-line sky1 manifest
        # (checked above); no separate sky1-stable-manifest.json is written.
        log "arm64 stable line recorded in the two-line sky1 manifest"
    else
        check_manifest_pending_or_hashes "$ROOT/assets/kernel/sky1-stable-manifest.json" "arm64 stable line" debs
    fi
fi

# ---------------------------------------------------------------------------
# Check 6: the staged Sky1 build must be a contract line or the lifecycle
# PREVIOUS build while the new lines are being staged.
# ---------------------------------------------------------------------------
prev_arm64="$(sed -nE 's/^PREVIOUS_arm64=([^[:space:]#]+).*/\1/p' "$ROOT/assets/kernel/KERNEL-LIFECYCLE" 2>/dev/null | head -1)"
sky1_staged_kver() {
    case "$1" in
        "$stable_arm64"|"$next_arm64") return 0 ;;
        "$prev_arm64")
            [ -n "$prev_arm64" ] && return 2 ;;
    esac
    return 1
}
MANIFEST="$ROOT/assets/kernel-manifest.json"
if [ ! -s "$MANIFEST" ]; then
    err "assets/kernel-manifest.json missing (run build/kernel-manifest.py gen)"
elif ! python3 -c 'import json,sys;json.load(open(sys.argv[1]))' "$MANIFEST" >/dev/null 2>&1; then
    err "assets/kernel-manifest.json is not valid JSON"
else
    mk="$(python3 -c 'import json,sys;print((json.load(open(sys.argv[1])).get("variants",{}).get("mainline",{}) or {}).get("kver",""))' "$MANIFEST" 2>/dev/null || true)"
    if [ -z "$mk" ]; then
        err "assets/kernel-manifest.json has no variants.mainline.kver"
    else
        sky1_staged_kver "$mk"; rc=$?
        case $rc in
            0) log "staged Sky1 build '$mk' is a KERNEL-LINES arm64 line" ;;
            2) pending "assets/kernel-manifest.json still names the previous Sky1 build '$mk'; repoint at a KERNEL-LINES line when staged" ;;
            *) err "assets/kernel-manifest.json mainline kver '$mk' is neither a KERNEL-LINES arm64 line nor PREVIOUS_arm64 '$prev_arm64'" ;;
        esac
    fi
fi
if [ -s "$ROOT/assets/kernel/mainline.release" ]; then
    rel="$(sed 's/#.*//' "$ROOT/assets/kernel/mainline.release" | tr -d '[:space:]')"
    relkver="$(printf '%s\n' "$rel" | sed -nE 's/^r[0-9]+-(.+-sky1-ncz)-[0-9]{8}$/\1/p')"
    if [ -z "$relkver" ]; then
        err "mainline.release '$rel' is not rNNN-<kver>-sky1-ncz-<date>"
    else
        sky1_staged_kver "$relkver"; rc=$?
        case $rc in
            0) log "mainline.release names KERNEL-LINES arm64 line '$relkver'" ;;
            2) pending "mainline.release still names the previous Sky1 build '$relkver'; the installer/recovery pointer must move to the stable line when staged" ;;
            *) err "mainline.release kver '$relkver' is neither a KERNEL-LINES arm64 line nor PREVIOUS_arm64 '$prev_arm64'" ;;
        esac
    fi
fi
# The derived mainline payload only exists on a build host that ran
# stage-arm64-kernel.sh; absent is transitional, present must be complete.
if [ -e "$ROOT/assets/kernel/mainline" ] || [ -L "$ROOT/assets/kernel/mainline" ]; then
    mdir="$(cd "$ROOT/assets/kernel/mainline" 2>/dev/null && pwd -P)" || mdir=""
    if [ -z "$mdir" ]; then
        err "assets/kernel/mainline does not resolve on this build host (mount the kernel-staging pool or re-run stage-arm64-kernel.sh)"
    elif [ ! -s "$mdir/KVER" ]; then
        err "assets/kernel/mainline/KVER missing or empty"
    else
        mk="$(tr -d '[:space:]' < "$mdir/KVER")"
        sky1_staged_kver "$mk"; rc=$?
        case $rc in
            0) log "mainline payload KVER '$mk'" ;;
            2) pending "mainline payload is the previous Sky1 build '$mk'" ;;
            *) err "mainline payload KVER '$mk' is neither a KERNEL-LINES arm64 line nor PREVIOUS_arm64" ;;
        esac
        if is_debian_kernel "$mk"; then
            err "mainline KVER '$mk' names a Debian-archive kernel"
        fi
        for f in "Image-cixmini.bin" "modules-cixmini.tgz" "config-$mk"; do
            [ -s "$mdir/$f" ] || err "assets/kernel/mainline/$f missing or empty (payload incomplete)"
        done
        if [ ! -s "$mdir/headers-cixmini.tar.zst" ] && [ ! -s "$mdir/headers-$mk.tar.zst" ]; then
            err "assets/kernel/mainline/headers-* missing or empty (payload incomplete)"
        fi
    fi
else
    pending "assets/kernel/mainline absent -- the Sky1 payload is derived on the build host (build/stage-arm64-kernel.sh)"
fi

# ---------------------------------------------------------------------------
# Check 5: installer and recovery pins = the stable line, independent of the
# flavour default. Paths come from KERNEL-POLICY (P2 writes the pins).
# ---------------------------------------------------------------------------
for kind in INSTALLER RECOVERY; do
    relp="$(policy_get "${kind}_KVER_FILE")"
    [ -n "$relp" ] || relp="assets/kernel/$(printf '%s' "$kind" | tr '[:upper:]' '[:lower:]')/KVER"
    want="$(ncz_kl_kver stable "$ARCH" 2>/dev/null || true)"
    # Per-arch builds: a KVER.<arch> sibling overrides the shared pin file.
    pin="$relp"
    [ -s "$ROOT/$relp.$ARCH" ] && pin="$relp.$ARCH"
    if [ ! -s "$ROOT/$pin" ]; then
        pending "$kind kernel pin $relp absent -- must pin the stable line '$want' (written by the boot/installer job)"
    else
        got="$(tr -d '[:space:]' < "$ROOT/$pin")"
        if [ "$got" != "$want" ]; then
            err "$kind kernel pin $pin '$got' != the stable line '$want' (installer/recovery are stable on EVERY image)"
        else
            log "$kind kernel pin = stable line '$got'"
        fi
    fi
done

# ---------------------------------------------------------------------------
# Check 7: the lifecycle gate (retired/too-old/unpromoted pins, contract drift).
# ---------------------------------------------------------------------------
_lifecycle="$(cd "$(dirname "$0")" && pwd)/check-kernel-lifecycle.py"
if [ ! -f "$_lifecycle" ]; then
    err "build/check-kernel-lifecycle.py is missing (the retired-kernel gate cannot run)"
elif ! command -v python3 >/dev/null 2>&1; then
    err "python3 is required for the kernel lifecycle gate"
else
    _lc_args=(--root "$ROOT" --arch "$ARCH")
    [ "$STRICT" = 1 ] && _lc_args+=(--strict)
    if _lc_out=$(python3 -I "$_lifecycle" "${_lc_args[@]}" 2>&1); then
        log "lifecycle: ${_lc_out#\[kernel-lifecycle\] }"
    else
        _lc_rc=$?
        err "lifecycle: build/check-kernel-lifecycle.py exited $_lc_rc"
        while IFS= read -r _l; do
            [ -n "$_l" ] && err "lifecycle: ${_l#\[kernel-lifecycle\] FAIL: }"
        done <<< "$_lc_out"
    fi
fi

if [ "$FAIL" = 1 ]; then
    echo "[kernel-default-policy] POLICY VIOLATED -- refusing to continue" >&2
    exit 1
fi
echo "[kernel-default-policy] OK -- two-line kernel matrix satisfied (arch=$ARCH strict=$STRICT)"
exit 0