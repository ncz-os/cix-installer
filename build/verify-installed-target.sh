#!/bin/bash
# verify-installed-target.sh -- assert the INSTALLED target rootfs
# actually carries the Sky1 accelerator userspace the install chain claims.
#
# Companion to kvm-install-gate-gpt.sh. The gate builds a raw ext4 image of
# the installed root partition ($EVIDENCE_ROOT), copies the install logs out
# of it with debugfs, and deletes it. Before it is deleted, this script reads
# the same image (rootless, debugfs only) and asserts:
#   (i)   Sky1 firmware: 16 .fwb + dsp_fw.bin + arm/mali/arch12.8/mali_csffw.bin
#   (ii)  NPU: /usr/src/aipu-6.2.0, /usr/sbin/dkms, and a DKMS-built aipu.ko
#         for the installed Sky1 kernel whose embedded version is 6.2.0
#         (never the 5.11.0 in-tree generation)
#   (iii) VPU: amvx module registered in modules.dep, the load-modules.sh
#         helper that creates /dev/video-cixdec0, and a distro ffmpeg whose
#         libavcodec carries the *_v4l2m2m codecs
#   (iv)  browsers: google-chrome-stable and chromium-ncz-sky1 installed
#   (v-b) Sky1 HDMI/DP audio autoswitch: daemon + user unit installed and enabled
#         under a .wants dir, pactl present (without it the desktop only ever
#         shows PipeWire's Dummy Output)
#   (info) VA-API driver files (reported, never a failure)
#
# Usage: verify-installed-target.sh <EVIDENCE_ROOT_RAW> <DEBUGFS> [arm64|amd64]
# VERIFY_EXPECT_COMPONENTS=<record> (set by the KVM gate from its options answer)
# must equal the target's /etc/cix-installer/COMPONENTS; the desktop-layer
# sections run only when that record has the desktop, and the (opt) section
# checks the recovery console/container and the rescue marker against it.
# The nspawn entry is judged apart from the other two recovery paths: the
# ncz-boot-fixes package ships /etc/systemd/nspawn/ncz-recovery.nspawn as a
# symlink into its own defaults in EVERY install, so its presence proves
# nothing; only a real (non-package-default) entry is selection evidence.
# COMMON sections run for both architectures; Sky1 (arm64) sections only for arm64; the amd64
# section also proves no Sky1 policy leaked onto x86 (the cause of the T2 boot hangs). Every run
# prints machine-readable '[fact] key=value' lines that build/verify-dual-arch-parity.sh compares.
# Exit:  0 all required artifacts present, 1 at least one missing (every miss
#        is printed as "GATE: missing [class]: what"), 2 bad invocation.
set -uo pipefail

# This script's own checkout root (the build/ directory it lives in). The
# caller may be a test harness that defines its own ROOT in a separate
# process -- never assume the caller's environment here (set -u).
HERE_VT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

EVIDENCE_ROOT="${1:?usage: verify-installed-target.sh EVIDENCE_ROOT_RAW DEBUGFS [arm64|amd64]}"
DEBUGFS="${2:?usage: verify-installed-target.sh EVIDENCE_ROOT_RAW DEBUGFS [arm64|amd64]}"
ARCH="${3:-${NCZ_TARGET_ARCH:-arm64}}"
case "$ARCH" in arm64|amd64) ;; *) echo "GATE FAIL: arch must be arm64 or amd64, got $ARCH" >&2; exit 2 ;; esac
[ -f "$EVIDENCE_ROOT" ] || { echo "GATE FAIL: $EVIDENCE_ROOT is not a regular file" >&2; exit 2; }
[ -x "$DEBUGFS" ] || { echo "GATE FAIL: $DEBUGFS is not executable" >&2; exit 2; }

TMP="$(mktemp -d "$(dirname "$EVIDENCE_ROOT")/.verify-target.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

FAIL=0
gate_miss() { echo "GATE: missing [$1]: $2" >&2; FAIL=1; }

# Arch-scoped firmware BOM, resolved ONCE here for BOTH of the checks below
# ((net-fw) network firmware and (fw-bom) the whole firmware BOM):
# manifests/firmware-$ARCH.pkgs when present (the trimmed sky1-arm64 set), else
# the complete architecture-neutral manifests/firmware.pkgs (amd64).
BOM_PKGS="$HERE_VT/../manifests/firmware-$ARCH.pkgs"
[ -f "$BOM_PKGS" ] || BOM_PKGS="$HERE_VT/../manifests/firmware.pkgs"

# debugfs prints "<path>: File not found by ext2_lookup" (rc stays 0) for a
# missing path and an "Inode:" line for a present one. Key on the positive
# marker; never on the absence of an error string.
dfs() { "$DEBUGFS" -R "$1" "$EVIDENCE_ROOT" 2>&1; }
exists() { dfs "stat $1" | grep >/dev/null '^Inode:'; }
# Same, but with debugfs's own banner ("debugfs 1.47.2 (...)") and its
# "File not found" note dropped, so a caller that reads the DATA of a path
# (the target of a symlink) gets the data alone. The data always follows the
# banner on stdout; the error note goes to stderr.
dfs_out() { "$DEBUGFS" -R "$1" "$EVIDENCE_ROOT" 2>/dev/null | sed '1{/^debugfs [0-9]/d;}'; }
# An unclean capture (guest never unmounted -- e.g. late.sh "refusing clean
# reboot") leaves metadata_csum inconsistent and plain debugfs refuses the
# whole image ("Filesystem not open"); every exists()/fetch() then reads as
# 'missing' and the verdict is fabricated (option-matrix minimal set,
# 2026-11-12: ~53 phantom misses on an image whose records were all present).
# Fail LOUDLY and distinctly instead of inventing per-file misses.
if ! exists /; then
    echo "GATE FAIL: evidence image $EVIDENCE_ROOT is unreadable by debugfs ($DEBUGFS)" >&2
    echo "             (unclean capture or filesystem corruption -- e.g. inode-bitmap" >&2
    echo "             checksum mismatch). Per-file results would be fabricated." >&2
    echo "             Run e2fsck on a COPY and re-verify; keep the original as evidence." >&2
    exit 2
fi
# dump <path-in-image> <local-file>; success only if a non-empty file landed.
fetch() {
    rm -f "$2"
    "$DEBUGFS" -R "dump $1 $2" "$EVIDENCE_ROOT" >/dev/null 2>&1
    [ -s "$2" ]
}
# Names in a directory ("ls -p" fields: /inode/mode/uid/gid/name/size/).
lsnames() { dfs "ls -p $1" | awk -F/ 'NF>=6 && $6!="." && $6!=".." {print $6}'; }
# Is <path> in the image a SYMLINK? debugfs "stat" prints "Type: symlink"
# for one and "Type: regular" for a regular file; the two are never mixed.
is_symlink() { dfs_out "stat $1" | grep >/dev/null '^Inode:.*Type: symlink'; }
# Is <path> in the image a REGULAR file? (a symlink is not: debugfs "stat"
# reports the link itself, never the target).
is_regular_file() { dfs_out "stat $1" | grep >/dev/null '^Inode:.*Type: regular'; }
# The target of the symlink <path>, as stored in the image. debugfs prints it
# either as the link's own data ("cat <path>" on a slow symlink) or as the
# inode's "Fast link dest:" line (a fast symlink, whose target lives in the
# inode and is therefore not readable with "cat"). Prints nothing when the
# path is not a symlink.
symlink_target() {
    local t
    t="$(dfs_out "cat $1" | tr -d '[:space:]')"
    if [ -z "$t" ]; then
        t="$(dfs_out "stat $1" | sed -n 's/^Fast link dest: "\(.*\)"$/\1/p')"
    fi
    printf '%s' "$t"
}
# The symlink target of <path> as an ABSOLUTE path in the image: a relative
# target is relative to the directory that holds the link. The link path is
# always absolute here (the callers pass absolute image paths), so the result
# is absolute too. "." and ".." segments are folded away, so the result names
# the same file the kernel would resolve the link to.
symlink_target_abs() {
    local link="$1" t dir
    t="$(symlink_target "$link")"
    [ -n "$t" ] || return 0
    case "$t" in
        /*) : ;;
        *)  dir="${link%/*}"
            # "/a/b/c" -> "/a/b"; "/c" -> "/" (the link sits in the root).
            [ "$dir" = "$link" ] && dir="/"
            # Join without ever producing "//": the directory keeps its
            # trailing slash when it is the root, and the target follows it.
            case "$dir" in
                /) t="/$t" ;;
                *) t="$dir/$t" ;;
            esac ;;
    esac
    # Fold "." and "..": /a/b/../c -> /a/c, /a/./b -> /a/b.
    printf '%s' "$t" | awk '
        BEGIN { n_out = 0 }
        {
            n = split($0, parts, "/")
            for (i = 1; i <= n; i++) {
                p = parts[i]
                if (p == "" || p == ".") continue
                if (p == "..") {
                    if (n_out > 0) n_out--
                    continue
                }
                out[++n_out] = p
            }
        }
        END {
            r = ""
            for (i = 1; i <= n_out; i++) r = r "/" out[i]
            if (r == "") r = "/"
            print r
        }'
}

# Decompress a dumped module in place by suffix; echo the resulting path.
# Returns non-zero (and prints nothing) if the needed tool is missing.
plain_module() {
    local f="$1"
    case "$f" in
        *.xz)  command -v xz   >/dev/null 2>&1 && xz   -dc "$f" > "${f%.xz}"  && echo "${f%.xz}"  ;;
        *.zst) command -v zstd >/dev/null 2>&1 && zstd -dqc "$f" > "${f%.zst}" && echo "${f%.zst}" ;;
        *.gz)  gzip -dc "$f" > "${f%.gz}" && echo "${f%.gz}" ;;
        *)     echo "$f" ;;
    esac
}


# --- (opt) install options: the recorded selection and what it installs -------------------------------
# The record is the comma list preseed/component-selector.sh wrote (`none` = no
# option). Without a record the old behaviour holds: every component expected.
echo "[verify-target] (opt) install options"
V_RECORD=""
if fetch /etc/cix-installer/COMPONENTS "$TMP/components"; then
    V_RECORD="$(tr -d ' \t\r\n' < "$TMP/components")"
fi
if [ -n "${VERIFY_EXPECT_COMPONENTS:-}" ] && [ "$V_RECORD" != "$VERIFY_EXPECT_COMPONENTS" ]; then
    gate_miss options "/etc/cix-installer/COMPONENTS is '${V_RECORD:-missing}', the installer was answered '$VERIFY_EXPECT_COMPONENTS'"
fi
V_DESKTOP=1; V_MGMT=1; V_RESCUE=1
if [ -n "$V_RECORD" ]; then
    case ",$V_RECORD," in *,desktop,*) : ;; *) V_DESKTOP=0 ;; esac
    case ",$V_RECORD," in *,mgmt-container,*) : ;; *) V_MGMT=0 ;; esac
    case ",$V_RECORD," in *,rescue-partition,*) : ;; *) V_RESCUE=0 ;; esac
fi
echo "[verify-target]     record '${V_RECORD:-none recorded}': desktop=$V_DESKTOP mgmt-container=$V_MGMT rescue-partition=$V_RESCUE"
# mgmt-container carries both recovery tiers: the nspawn container (38) and the
# static console on :2323 (37). The installer's failsafe box selects the console
# alone (FAILSAFE_SELECTED), and failsafe=off in remote-access.conf leaves it out.
V_FAILSAFE=$V_MGMT
exists /etc/cix-installer/FAILSAFE_SELECTED && V_FAILSAFE=1
if fetch /etc/ncz/remote-access.conf "$TMP/remote-access.conf" && grep -qx 'failsafe=off' "$TMP/remote-access.conf"; then
    V_FAILSAFE=0
fi
#
# The nspawn entry needs its own rule, because its mere presence proves
# nothing about the selection (2026-11-22, KVM gate 'norescue' on
# boot-pkg-ledger-20261122 @ 710267db0):
#   /etc/systemd/nspawn/ncz-recovery.nspawn is a SYMLINK into
#   /usr/share/ncz-boot-fixes/defaults/systemd/nspawn/, and the
#   ncz-boot-fixes package creates that link in EVERY install
#   (packaging/ncz-boot-fixes/activate links each packaged default into
#   /etc). Reading its existence as proof that mgmt-container was selected
#   failed every install that did not select it.
# So for this one path:
#   - a PACKAGE DEFAULT (a symlink whose target is under
#     /usr/share/ncz-boot-fixes/defaults/) means nothing: it is expected
#     with and without the selection, and is not a miss either way;
#   - a REAL entry (a regular file, or a symlink to anything else) is the
#     selection evidence -- it must be absent without mgmt-container and
#     present with it;
#   - with mgmt-container SELECTED the entry must still resolve to a real
#     file (a regular file, or a symlink whose target exists in the image).
#     A missing entry, or a dangling symlink, still fails: the container
#     would not boot.
for _o in /etc/systemd/system/ncz-failsafe.service /opt/ncz-failsafe/bin/busybox; do
    # A masked unit is a link to /dev/null: not installed.
    if exists "$_o" && ! { is_symlink "$_o" && [ "$(symlink_target_abs "$_o")" = /dev/null ]; }; then
        [ "$V_FAILSAFE" = 1 ] || gate_miss options "$_o is installed but neither mgmt-container nor the failsafe console was selected"
    else
        [ "$V_FAILSAFE" = 0 ] || gate_miss options "$_o is missing (failsafe console selected; post-install/37-failsafe-access.sh)"
    fi
done
# The nspawn entry (see the comment above).
V_NSPAWN=/etc/systemd/nspawn/ncz-recovery.nspawn
V_NSPAWN_DEFAULTS=/usr/share/ncz-boot-fixes/defaults
if exists "$V_NSPAWN"; then
    _ns_target=""
    is_symlink "$V_NSPAWN" && _ns_target="$(symlink_target_abs "$V_NSPAWN")"
    # A link into the packaged defaults IS the package default: it is
    # expected in every install and says nothing about the selection.
    case "$_ns_target" in
        "$V_NSPAWN_DEFAULTS"/*)
        echo "[verify-target]     $V_NSPAWN is the ncz-boot-fixes package default (not a selection signal)"
        if [ "$V_MGMT" = 1 ]; then
            # Selected: the entry must still resolve to a real payload file.
            if is_regular_file "$_ns_target"; then
                echo "[verify-target]     $V_NSPAWN resolves to the packaged nspawn payload ($_ns_target)"
            else
                gate_miss options "$V_NSPAWN is the package default but its payload $_ns_target is missing or not a regular file (mgmt-container selected)"
            fi
        fi
        ;;
        *)
        if [ "$V_MGMT" = 1 ]; then
            # Selected: the entry must resolve (a regular file, or a symlink to
            # something that exists). A dangling symlink is not a usable entry.
            if is_regular_file "$V_NSPAWN"; then
                echo "[verify-target]     $V_NSPAWN is a regular file (mgmt-container selected)"
            elif [ -n "$_ns_target" ] && is_regular_file "$_ns_target"; then
                echo "[verify-target]     $V_NSPAWN is a symlink to $_ns_target (mgmt-container selected)"
            elif [ -n "$_ns_target" ]; then
                gate_miss options "$V_NSPAWN is a dangling symlink to '$_ns_target' (mgmt-container selected; the container would not boot)"
            else
                gate_miss options "$V_NSPAWN is neither a regular file nor a symlink (mgmt-container selected)"
            fi
        else
            # Not selected, but a REAL entry is there: that is the selection
            # evidence the installer should not have produced.
            gate_miss options "$V_NSPAWN is installed but mgmt-container was not selected"
        fi
        ;;
    esac
else
    [ "$V_MGMT" = 0 ] || gate_miss options "$V_NSPAWN is missing (mgmt-container selected; post-install/38-recovery-container.sh, ncz-boot-fixes ncz-recovery-init.service)"
fi
# 72-rescue-partition.sh writes RESCUE_READY (PARTUUID=) only for a selected partition.
if fetch /usr/local/lib/cix-installer/RESCUE_READY "$TMP/rescue_ready"; then
    grep -q '^PARTUUID=..*' "$TMP/rescue_ready" || gate_miss options "RESCUE_READY has no PARTUUID"
    [ "$V_RESCUE" = 1 ] || gate_miss options "RESCUE_READY exists but rescue-partition was not selected"
else
    [ "$V_RESCUE" = 0 ] || gate_miss options "/usr/local/lib/cix-installer/RESCUE_READY missing (rescue-partition selected; post-install/72-rescue-partition.sh)"
fi
echo "[fact] components=${V_RECORD:-unrecorded}"

# --- (id) release identity, same on both architectures ------------------------------------------------
echo "[verify-target] (id) release identity"
if fetch /usr/local/lib/cix-installer/BUILD_ARCH "$TMP/build_arch"; then
    BA="$(tr -d '[:space:]' < "$TMP/build_arch")"
    [ "$BA" = "$ARCH" ] || gate_miss identity "BUILD_ARCH is '$BA', expected $ARCH"
else
    gate_miss identity "/usr/local/lib/cix-installer/BUILD_ARCH"
fi
if fetch /usr/local/lib/cix-installer/BUILD_VERSION "$TMP/build_version"; then
    echo "[fact] build_version=$(tr -d '[:space:]' < "$TMP/build_version")"
else
    gate_miss identity "/usr/local/lib/cix-installer/BUILD_VERSION"
fi
# /etc/os-release is a symlink (debugfs cannot cat it); the image's own identity is RELEASE + /etc/issue.
if fetch /usr/local/lib/cix-installer/RELEASE "$TMP/release" && grep -q '^NCZ_PRODUCT_NAME="NCZ-OS"' "$TMP/release"; then
    echo "[fact] release_version=$(sed -n 's/^NCZ_RELEASE_VERSION=//p' "$TMP/release" | tr -d '"' | head -1)"
    echo "[fact] release_codename=$(sed -n 's/^NCZ_RELEASE_CODENAME=//p' "$TMP/release" | tr -d '"' | head -1)"
else
    gate_miss identity "/usr/local/lib/cix-installer/RELEASE does not identify NCZ-OS"
fi
if fetch /usr/lib/ncz/ncz-issue-refresh "$TMP/issue-refresh"; then
    if fetch /etc/os-release "$TMP/banner-os-release" || fetch /usr/lib/os-release "$TMP/banner-os-release"; then
        NCZ_ISSUE_FILE="$TMP/issue" NCZ_OS_RELEASE="$TMP/banner-os-release" NCZ_HW_BRAND=/bin/true \
            sh "$TMP/issue-refresh" --soc && grep -q 'NCZ-OS ' "$TMP/issue" ||
            gate_miss identity "package did not render the NCZ-OS banner"
    else
        gate_miss identity "no os-release for the console banner"
    fi
elif ! fetch /etc/issue "$TMP/issue" || ! grep -q 'NCZ-OS ' "$TMP/issue"; then
    gate_miss identity "NCZ-OS console banner missing"
fi

# --- (ld) the final ldconfig ran and first-boot ldconfig.service cannot race ---------------------------
echo "[verify-target] (ld) ldconfig"
exists /etc/systemd/system/ldconfig.service.d/10-ncz-tolerate-race.conf || gate_miss ldconfig "ldconfig.service tolerate-race drop-in (late.sh final ldconfig block did not run)"
exists /etc/ld.so.cache || gate_miss ldconfig "/etc/ld.so.cache"
exists /etc/.updated || gate_miss ldconfig "/etc/.updated stamp (late.sh)"

# --- (identity) no retired codename on any console banner -----------------------------------
# Measured 2026-10-28 on a real console install (desktop medium, desktop
# component off): /etc/issue.d/10-ncz-server.issue carried a hardcoded ASCII
# block reading "N C Z   M A X I M I L I A N   S E R V E R" -- the 26.7
# codename, frozen in a hook heredoc, sitting directly under a correct
# /etc/issue that said "26.10 Cygnus Server". The identity gate never saw it
# because the string is generated at INSTALL time by post-install/
# 48-server-variant.sh, not written into any staged identity file. This checks
# what a user actually sees: every console banner file on the installed target.
echo "[verify-target] (identity) console banners carry no retired codename"
_id_checked=0
for _idf in /etc/issue /etc/issue.net; do
    if exists "$_idf"; then
        _id_checked=$((_id_checked + 1))
        _idc="$(dfs "cat $_idf" 2>/dev/null | tr '[:upper:]' '[:lower:]')"
        case "$_idc" in
            *maximilian*|*reinhardt*)
                gate_miss identity "$_idf names a retired codename (release is Cygnus)" ;;
        esac
    fi
done
if exists /etc/issue.d; then
    _idd=/etc/issue.d
    for _idn in $(lsnames "$_idd" 2>/dev/null); do
        _idf="$_idd/$_idn"
        _id_checked=$((_id_checked + 1))
        _idc="$(dfs "cat $_idf" 2>/dev/null | tr '[:upper:]' '[:lower:]')"
        case "$_idc" in
            *maximilian*|*reinhardt*)
                gate_miss identity "$_idf names a retired codename (release is Cygnus)" ;;
        esac
    done
fi
echo "[verify-target]     $_id_checked console banner file(s) inspected, none names a retired codename"

# --- (apt) NCZ-OS / Debian apt separation (r201), same on both architectures ---------------------------
# The installed apt configuration must keep NCZ packages and Debian packages apart: the origin pin
# file present and current, the kernel-purity pin present, exactly ONE NCZ repo enabled, a T2 repo
# covered by its pin, and the apt policy stamp package installed. The audit
# itself is build/check-installed-apt-config.sh, run here on the files read out of the image.
echo "[verify-target] (apt) NCZ/Debian apt separation"
APTROOT="$TMP/aptroot"
mkdir -p "$APTROOT/etc/apt/preferences.d" "$APTROOT/etc/apt/sources.list.d"
mkdir -p "$APTROOT/usr/share/keyrings"
# debian-archive-keyring ships the .gpg name as a symlink to the .pgp file, and a raw dump of a
# symlink yields nothing. Follow exactly that one link; any other target stays a failure.
_keyring=/usr/share/keyrings/debian-archive-keyring.gpg
if dfs_out "stat $_keyring" | grep -qx 'Fast link dest: "debian-archive-keyring.pgp"'; then
    _keyring=/usr/share/keyrings/debian-archive-keyring.pgp
fi
fetch "$_keyring" "$APTROOT/usr/share/keyrings/debian-archive-keyring.gpg" || gate_miss apt-separation "missing Debian archive keyring"
fetch /etc/apt/preferences "$APTROOT/etc/apt/preferences" || true
pref_names=$(lsnames /etc/apt/preferences.d) || gate_miss apt-separation "cannot list preferences"
while IFS= read -r _f; do
    case "$_f" in ''|*[!a-zA-Z0-9._-]*) continue ;; esac
    if ! fetch "/etc/apt/preferences.d/$_f" "$APTROOT/etc/apt/preferences.d/$_f"; then
        # An empty regular fragment has no effect. A failed or truncated
        # dump of a populated preference must still fail verification.
        dfs_out "stat /etc/apt/preferences.d/$_f" | awk '
            /^Inode:.*Type: regular/ {regular=1}
            /^User:.*Size: +0$/ {empty=1}
            END {exit !(regular && empty)}' || gate_miss apt-separation "unreadable preference $_f"
    fi
done <<< "$pref_names"
fetch /etc/apt/sources.list "$APTROOT/etc/apt/sources.list" || true
while IFS= read -r _n; do
    case "$_n" in *.list|*.sources) fetch "/etc/apt/sources.list.d/$_n" "$APTROOT/etc/apt/sources.list.d/$_n" || true ;; esac
done < <(lsnames /etc/apt/sources.list.d)
if _aud="$(bash "$HERE_VT/check-installed-apt-config.sh" "$APTROOT" 2>&1)"; then
    echo "[fact] apt_separation_ok=1"
else
    echo "[fact] apt_separation_ok=0"
    gate_miss apt-separation "$(printf '%s\n' "$_aud" | grep '^FAIL' | tr '\n' ';')"
fi
if fetch /var/lib/dpkg/status "$TMP/apt-status" \
   && awk '/^Package:/ {p=$2} /^Status:/ {s=$0} /^$/ {if (p=="ncz-apt-policy" && s ~ /install ok installed/) f=1; p=""; s=""} END {if (p=="ncz-apt-policy" && s ~ /install ok installed/) f=1; exit !f}' "$TMP/apt-status"; then
    :
else
    gate_miss apt-separation "ncz-apt-policy is missing"
fi

# --- (kernel-lines) packages that move the system to later kernels ----------
# ncz-boot-install recommends them, but apt adds a Recommends on upgrade only
# when it is new, so an image must install them (docs/KERNEL-UPGRADE-PATH.md).
_line_pkgs="ncz-kernel-stable ncz-kernel-next"
[ "$ARCH" != amd64 ] || _line_pkgs="$_line_pkgs ncz-t2-sleep"
for _p in $_line_pkgs; do
    if awk -v p="$_p" 'BEGIN{RS=""} $0 ~ "(^|\\n)Package: " p "(\\n|$)" && $0 ~ /(^|\n)Status: install ok installed(\n|$)/ {f=1} END{exit !f}' "$TMP/apt-status" 2>/dev/null; then
        echo "[verify-target]     $_p installed"
    else
        gate_miss kernel-lines "$_p is not installed"
    fi
done

# --- (net-fw) NIC / WiFi / Bluetooth firmware packages, arch-scoped ----------
# manifests/net-firmware.tsv maps each network driver we ship to the firmware
# package that carries its blobs. post-install/13-firmware-bom.sh installs the
# arch-scoped BOM (manifests/firmware-$ARCH.pkgs when present, else the complete
# manifests/firmware.pkgs). Assert every package in that map the TARGET ARCH
# actually ships really landed: a missing one is a dead NIC/WiFi/BT radio on
# the installed system (MS-R1 MT7922, O6N RTL8125B, T2/GU502LV iwlwifi).
# Rows whose package is deliberately not in the arch BOM (firmware-iwlwifi /
# firmware-brcm80211 / firmware-intel-graphics on arm64) are not required.
echo "[verify-target] (net-fw) network firmware packages"
NETFW_TSV="$HERE_VT/../manifests/net-firmware.tsv"
# BOM_PKGS is resolved once near the top of this script (shared with (fw-bom)).
if [ ! -f "$NETFW_TSV" ]; then
    gate_miss net-firmware "verifier checkout has no manifests/net-firmware.tsv"
elif [ ! -f "$BOM_PKGS" ]; then
    gate_miss net-firmware "verifier checkout has no manifests/firmware-$ARCH.pkgs nor firmware.pkgs"
elif ! fetch /var/lib/dpkg/status "$TMP/netfw-status"; then
    gate_miss net-firmware "/var/lib/dpkg/status"
else
    # One pass over dpkg status: every "install ok installed" package name,
    # whatever order the fields of its stanza are in.
    awk '/^Package:/ {p=$2} /^Status:/ {s=$0} /^$/ {if (s ~ /install ok installed/) print p; p=""; s=""}
         END {if (s ~ /install ok installed/) print p}' "$TMP/netfw-status" | sort -u > "$TMP/netfw-installed"
    grep -hvE '^[[:space:]]*(#|$)' "$BOM_PKGS" | awk '{print $1}' | sort -u > "$TMP/bom-pkgs"
    while IFS= read -r _p; do
        # Only firmware the target arch's BOM ships is required.
        grep -qxF -- "$_p" "$TMP/bom-pkgs" || continue
        if grep -qxF -- "$_p" "$TMP/netfw-installed"; then
            echo "[fact] net_firmware_${_p}=installed"
        else
            gate_miss net-firmware "$_p not installed (manifests/net-firmware.tsv; post-install/13-firmware-bom.sh)"
        fi
    done < <(awk -F'\t' '!/^[[:space:]]*(#|$)/ && NF==5 {print $3}' "$NETFW_TSV" | sort -u)
fi

# --- (fw-bom) the arch firmware BOM, plus systemd-coredump, must be really installed ------------------
# r201: 13-firmware-bom.sh's `dpkg -s` check counted "install ok not-installed" (licence preinst
# failed: firmware-ipw2x00, firmware-ivtv) as present, and 20-desktop.sh printed "systemd-coredump
# installed" after `E: Unable to locate package`. Both hooks now fail themselves; this is the
# independent check on the installed dpkg database.
echo "[verify-target] (fw-bom) firmware BOM + diagnostics packages"
if [ ! -f "$BOM_PKGS" ]; then
    gate_miss fw-bom "verifier checkout has no manifests/firmware-$ARCH.pkgs nor firmware.pkgs"
elif [ -s "$TMP/netfw-installed" ]; then
    _bom_n=0
    while IFS= read -r _p; do
        _bom_n=$((_bom_n + 1))
        grep -qxF -- "$_p" "$TMP/netfw-installed" || gate_miss fw-bom "$_p is not 'install ok installed' (manifests/firmware-$ARCH.pkgs; post-install/13-firmware-bom.sh)"
    done < <(grep -hvE '^[[:space:]]*(#|$)' "$BOM_PKGS" | awk '{print $1}' | sort -u)
    echo "[fact] firmware_bom_checked=$_bom_n"
    if [ "$V_DESKTOP" = 1 ]; then
        grep -qxF -- systemd-coredump "$TMP/netfw-installed" || gate_miss diagnostics "systemd-coredump is not installed (post-install/20-desktop.sh)"
    fi
else
    # An empty or unreadable installed-package list must FAIL, never skip the BOM check.
    gate_miss fw-bom "no installed-package list to check (empty or missing /var/lib/dpkg/status)"
fi
if [ "$ARCH" = arm64 ]; then
# --- (i) firmware ---------------------------------------------------------
FW=/usr/lib/firmware
exists "$FW" || FW=/lib/firmware
echo "[verify-target] (i) Sky1 firmware under $FW"
n=0
for f in av1dec avs2dec avsdec h264dec h264enc hevcdec hevcenc jpegdec jpegenc \
         mpeg2dec mpeg4dec vc1dec vp8dec vp8enc vp9dec vp9enc; do
    if exists "$FW/$f.fwb"; then n=$((n + 1)); else gate_miss firmware "$FW/$f.fwb"; fi
done
for f in dsp_fw.bin arm/mali/arch12.8/mali_csffw.bin; do
    exists "$FW/$f" || gate_miss firmware "$FW/$f"
done
echo "[verify-target]     .fwb present: $n/16"

# --- kernel version (newest Sky1 kernel in the image) --------------------
# Prefer the kernel selected by the packaged refresh.
KVER="$(dfs 'stat /boot/vmlinuz' | sed -nE 's/.*Fast link dest: "(.*\/)?vmlinuz-([^"]+)".*/\2/p')"
if [ -z "$KVER" ] && fetch /usr/local/lib/cix-installer/KVER_NEXT "$TMP/KVER_NEXT"; then
    KVER="$(tr -d '[:space:]' < "$TMP/KVER_NEXT")"
    exists "/usr/lib/modules/$KVER" || { gate_miss kernel "KVER_NEXT names $KVER but /usr/lib/modules/$KVER is absent"; KVER=""; }
fi
[ -n "$KVER" ] || KVER="$(lsnames /usr/lib/modules | grep -E -- '-sky1-ncz$' | sort -V | tail -1)"
if [ -z "$KVER" ]; then
    gate_miss kernel "no *-sky1-ncz directory under /usr/lib/modules"
else
    echo "[verify-target]     installed Sky1 kernel: $KVER"
fi
# Every Sky1 image carries both contract lines, regardless of the boot default.
# Resolve them from this checkout's shared policy and inspect each target path.
if [ "$ARCH" = arm64 ]; then
    # shellcheck source=lib/kernel-lines.sh
    . "$HERE_VT/lib/kernel-lines.sh"
    for _line in stable next; do
        _kv="$(ncz_kl_kver "$_line" arm64)" || { gate_miss kernel "cannot resolve Sky1 $_line KVER"; continue; }
        if [ -z "$_kv" ]; then
            gate_miss kernel "resolved Sky1 $_line KVER is empty"
            continue
        fi
        exists "/usr/lib/modules/$_kv" || gate_miss kernel "missing module tree /usr/lib/modules/$_kv"
        exists "/boot/vmlinuz-$_kv" || gate_miss kernel "missing kernel image /boot/vmlinuz-$_kv"
        exists "/boot/initrd.img-$_kv" || gate_miss kernel "missing initramfs /boot/initrd.img-$_kv"
    done
fi
MODDEP=""
if [ -n "$KVER" ] && fetch "/usr/lib/modules/$KVER/modules.dep" "$TMP/modules.dep"; then
    MODDEP="$TMP/modules.dep"
elif [ -n "$KVER" ]; then
    gate_miss kernel "/usr/lib/modules/$KVER/modules.dep (missing or empty; depmod never ran)"
fi
# modules.dep line: "<relpath>.ko[.ext]: deps"
mod_path() { [ -n "$MODDEP" ] && grep -E "(^|/)$1\.ko(\.[a-z]+)?:" "$MODDEP" | head -1 | cut -d: -f1; }

# --- (ii) NPU -------------------------------------------------------------
echo "[verify-target] (ii) NPU (aipu 6.2.0)"
exists /usr/src/aipu-6.2.0 || gate_miss npu "/usr/src/aipu-6.2.0"
exists /usr/sbin/dkms || exists /usr/bin/dkms || gate_miss npu "dkms binary"
AIPU_REL="$(mod_path aipu)"
if [ -z "$AIPU_REL" ]; then
    [ -n "$MODDEP" ] && gate_miss npu "aipu module not registered in /usr/lib/modules/$KVER/modules.dep"
else
    case "$AIPU_REL" in
        updates/*) : ;;
        *) gate_miss npu "aipu is at $AIPU_REL, not a DKMS/updates build (expected updates/dkms/aipu.ko*)" ;;
    esac
    ext="${AIPU_REL##*/}"; ext="$TMP/${ext}"
    if ! fetch "/usr/lib/modules/$KVER/$AIPU_REL" "$ext"; then
        gate_miss npu "cannot read /usr/lib/modules/$KVER/$AIPU_REL"
    elif ! ko="$(plain_module "$ext")" || [ -z "$ko" ]; then
        gate_miss npu "cannot decompress $AIPU_REL (missing xz/zstd tool)"
    else
        # The aipu module carries no MODULE_VERSION tag. Its KMD version is the
        # %s argument of the probe banner "AIPU KMD (v%s) probe start...", stored
        # as a standalone string immediately before the format string, so the
        # old generation reads "5.11.0" there and the matched one "6.2.0".
        strs="$(grep -aoE '[[:print:]]{3,}' "$ko")"
        if printf '%s\n' "$strs" | grep -A1 -xE '6\.2\.0' | grep >/dev/null 'AIPU KMD (v%s)'; then
            echo "[verify-target]     aipu $AIPU_REL KMD version 6.2.0"
        elif printf '%s\n' "$strs" | grep >/dev/null -xE '5\.11\.0'; then
            gate_miss npu "aipu $AIPU_REL is KMD 5.11.0 (old generation)"
        else
            gate_miss npu "aipu $AIPU_REL does not carry KMD version 6.2.0 before its probe banner"
        fi
        # DKMS must also hold it as built for this kernel.
        exists "/var/lib/dkms/aipu/6.2.0/$KVER" || gate_miss npu "/var/lib/dkms/aipu/6.2.0/$KVER (dkms state for the shipped kernel)"
    fi
fi

# --- (ii-b) NPU ACPI SSDT payload ----------------------------------------
# The MS-R1's firmware omits _HID on \_SB.NPU0.CRE0/1/2, so on that board the
# module above can only bind if the ACPI override table ships with the image.
# The 2026-10-28 release shipped two arm64 images whose payload had the .asl
# but NOT the compiled .aml: every step "succeeded", the driver logged
# "only 0 of 3 NPU cores usable - disabling NPU", and nothing here noticed.
# build/iso/ncz_ssdt.py is the stager; this is the end-to-end check that its
# output actually reached the medium.
if [ "$ARCH" = arm64 ]; then
    echo "[verify-target] (ii-b) NPU ACPI SSDT override payload"
    AML_REL="/usr/local/lib/cix-installer/assets/npu/ssdt-npucre.aml"
    ASL_REL="/usr/local/lib/cix-installer/assets/npu/ssdt-npucre.asl"
    exists "$ASL_REL" || gate_miss npu-ssdt "committed ASL source $ASL_REL"
    if exists "$AML_REL"; then
        aml="$TMP/ssdt-npucre.aml"
        if ! fetch "$AML_REL" "$aml"; then
            gate_miss npu-ssdt "cannot read $AML_REL"
        else
            _sig="$(dd if="$aml" bs=4 count=1 2>/dev/null | tr -d '\000')"
            [ "$_sig" = SSDT ] || gate_miss npu-ssdt "$AML_REL is not an ACPI SSDT (sig '$_sig')"
            _n="$(grep -c CIXH4010 "$aml" 2>/dev/null || echo 0)"
            [ "${_n:-0}" -ge 3 ] \
                || gate_miss npu-ssdt "$AML_REL names CIXH4010 $_n time(s), expected 3 cores"
            echo "[verify-target]     SSDT $(stat -c%s "$aml" 2>/dev/null || echo ?)B with $_n CIXH4010 cores"
        fi
    else
        gate_miss npu-ssdt "$AML_REL (arm64 images without it boot with the NPU disabled on an MS-R1)"
    fi
    # Board gate must stay OFF for everything that is not MS-R1-class. The
    # dracut knob is written by post-install/80-npu.sh only on an apply board;
    # on this build host (and on the KVM guest) the DMI is neither, so its
    # presence means the gate leaked and an SSDT would be injected on a Radxa
    # board whose firmware already declares the cores (AE_ALREADY_EXISTS).
    if exists /etc/dracut.conf.d/90-ncz-npu-ssdt.conf; then
        gate_miss npu-ssdt "/etc/dracut.conf.d/90-ncz-npu-ssdt.conf present on a non-MS-R1 build (acpi_override leaked past the board gate)"
    else
        echo "[verify-target]     dracut acpi_override NOT enabled (correct: non-MS-R1 DMI)"
    fi
fi

# --- (iii) VPU ------------------------------------------------------------
echo "[verify-target] (iii) VPU (amvx)"
AMVX_REL="$(mod_path amvx)"
if [ -n "$AMVX_REL" ]; then
    echo "[verify-target]     amvx module: $AMVX_REL"
elif [ -n "$MODDEP" ]; then
    gate_miss vpu "amvx module not registered in modules.dep for $KVER"
fi
# The /dev/video-cixdec0 and -cixenc0 symlinks are created by the load-modules.sh helper that
# load-modules.service actually runs: the ncz-boot-fixes loader when 81-vpu.sh's drop-in points
# the unit at it (ExecStart=/usr/lib/ncz/load-modules.sh), else the legacy /usr/bin/load-modules.sh.
LOADER=/usr/bin/load-modules.sh
if fetch /etc/systemd/system/load-modules.service.d/10-ncz-loader.conf "$TMP/loader-dropin" \
   && grep -qx 'ExecStart=/usr/lib/ncz/load-modules.sh' "$TMP/loader-dropin"; then
    LOADER=/usr/lib/ncz/load-modules.sh
fi
if fetch "$LOADER" "$TMP/load-modules.sh" && grep -q 'video-cixdec0' "$TMP/load-modules.sh"; then
    echo "[verify-target]     $LOADER creates /dev/video-cixdec0"
else
    gate_miss vpu "$LOADER (the loader load-modules.service runs) with the video-cixdec0 symlink logic"
fi
# ffmpeg + libavcodec carrying h264_v4l2m2m.
#
# There are TWO ffmpegs, and which one exists depends on the install option set:
#   - desktop sets install the Debian `ffmpeg` package -> /usr/bin/ffmpeg and
#     /usr/lib{,64}/libavcodec.so.*
#   - headless sets (nodesktop, minimal, server/Magnetar) do NOT, but
#     post-install/83-vpu-ffmpeg.sh installs the cix-mm bundle to /opt/cix-ffmpeg
#     and wraps it as /usr/local/bin/cix-ffmpeg (bin/ + cixlib/ inside).
# Requiring the Debian package made every headless variant fail this gate even
# though its VPU userspace was correctly installed -- this was only ever visible
# once the 5-variant matrix (commit a7dbb1a3) started running nodesktop/minimal;
# before that every KVM gate run was the single hardcoded desktop set.
# Accept either, and assert the codec on whichever is actually present, because
# the real requirement is a working VPU transcode route, not a specific package.
_ffmpeg=""
for _c in /usr/bin/ffmpeg /opt/cix-ffmpeg/bin/ffmpeg; do
    if fetch "$_c" "$TMP/ncz-ffmpeg-probe"; then _ffmpeg="$_c"; break; fi
done
if [ -z "$_ffmpeg" ]; then
    gate_miss vpu "ffmpeg (neither /usr/bin/ffmpeg nor the 83-vpu-ffmpeg bundle /opt/cix-ffmpeg/bin/ffmpeg)"
else
    echo "[verify-target]     ffmpeg: $_ffmpeg"
fi
avc=""
for d in /usr/lib/aarch64-linux-gnu /usr/lib /opt/cix-ffmpeg/cixlib; do
    avc="$(lsnames $d | grep -E '^libavcodec\.so\.[0-9.]+$' | sort -V | tail -1)"
    [ -n "$avc" ] && { avc="$d/$avc"; break; }
done
if [ -z "$avc" ]; then
    gate_miss vpu "libavcodec shared library (searched system libs and /opt/cix-ffmpeg/cixlib)"
elif fetch "$avc" "$TMP/libavcodec.so" && grep -aq 'h264_v4l2m2m' "$TMP/libavcodec.so"; then
    echo "[verify-target]     $avc carries h264_v4l2m2m"
else
    gate_miss vpu "$avc without the h264_v4l2m2m codec"
fi

# --- (v-c) Sky1 serial login + installed boot cmdline ------------------------
# 36-telemetry enables the ttyAMA0 login. Check the published ESP menu
# supplied by the install gate for the serial console and ACPI PCIe flags.
echo "[verify-target] (v-c) Sky1 serial login + installed boot cmdline"
if exists /etc/systemd/system/getty.target.wants/serial-getty@ttyAMA0.service; then
    echo "[verify-target]     serial-getty@ttyAMA0 enabled (getty.target.wants)"
else
    gate_miss serial "serial-getty@ttyAMA0 not enabled under getty.target.wants"
fi
if [ -n "${VERIFY_REFIND_MENU:-}" ]; then
    if grep -Eq '^[[:space:]]*options .*console=ttyAMA0,115200 console=tty0 .*sky1_pcie_native=off pcie_pnp_en' "$VERIFY_REFIND_MENU"; then
        echo "[verify-target]     installed boot entries: console=ttyAMA0,115200 console=tty0 + sky1_pcie_native=off pcie_pnp_en"
    else
        gate_miss serial "installed rEFInd menu lacks the Sky1 serial console or ACPI PCIe flags"
    fi
fi

else
# --- (amd64) x86 target: a T2/x86 kernel is installed and no Sky1 policy leaked onto it ----------
# 36-telemetry enabled serial-getty@ttyAMA0, 85-power-perf-mode pinned the max P-state and 22-display-fix
# enabled cix-detect-display on amd64 because run-all.sh runs every hook on every architecture. Fixed
# with arch gates in the hooks; assert the RESULT on the installed system so it cannot come back.
echo "[verify-target] (amd64) x86 target"
if [ -n "$(lsnames /usr/lib/modules)" ]; then
    echo "[verify-target]     kernel module trees: $(lsnames /usr/lib/modules | tr '\n' ' ')"
else
    gate_miss kernel "no /usr/lib/modules/<kver> on the amd64 target"
fi

# Both versioned kernel package sets are part of every amd64 image. Resolve
# releases and flavour policy only from KERNEL-LINES; the guest marker selects
# the default after installation (desktop when reading old absent-marker roots
# is intentionally not accepted by this verifier).
. "$HERE_VT/lib/kernel-lines.sh"
_flavour=""
if fetch /etc/ncz/flavour "$TMP/flavour"; then
    IFS= read -r _flavour < "$TMP/flavour" || true
fi
case "$_flavour" in
    desktop|server) ;;
    *) gate_miss kernel "/etc/ncz/flavour missing or invalid ('${_flavour:-missing}')"; _flavour="" ;;
esac
_stable="$(ncz_kl_kver stable amd64)" || exit 2
_next="$(ncz_kl_kver next amd64)" || exit 2
_expected_default=""
if [ -n "$_flavour" ]; then
    _expected_default="$(ncz_kl_default_kver "$_flavour" amd64)" || exit 2
fi
# The NVIDIA driver is NOT part of the install-time module set. 54-gpu-accel
# installs it only for a detected NVIDIA GPU and only through the deferred
# ncz-cuda-setup (status "pending:install"), so a GPU-less target (the QEMU
# gate) and a pending install legitimately carry no nvidia.ko. Require the
# module only once the driver is actually installed (/var/lib/dkms/nvidia);
# otherwise require the status record to be a known non-failure value.
_nv_mods=""
if exists /var/lib/dkms/nvidia; then
    _nv_mods="nvidia"
elif fetch /var/lib/ncz/cuda-toolkit.status "$TMP/cuda-status" && [ -s "$TMP/cuda-status" ]; then
    IFS= read -r _cuda_status < "$TMP/cuda-status" || true
    case "$_cuda_status" in
        skipped:*|pending:install) echo "[verify-target]     NVIDIA driver not installed at image time ($_cuda_status): nvidia DKMS not expected" ;;
        *) gate_miss nvidia "CUDA/driver status is '$_cuda_status' and no nvidia DKMS tree exists" ;;
    esac
else
    gate_miss nvidia "/var/lib/ncz/cuda-toolkit.status missing (54-gpu-accel did not record a status) and no nvidia DKMS tree exists"
fi
if fetch /var/lib/dpkg/status "$TMP/kernel-dpkg-status"; then
    for _k in "$_stable" "$_next"; do
        for _p in "linux-image-$_k" "linux-headers-$_k"; do
            awk -v p="$_p" 'BEGIN{RS=""} $0 ~ "(^|\\n)Package: " p "(\\n|$)" && $0 ~ /(^|\n)Status: install ok installed(\n|$)/ {found=1} END{exit !found}' "$TMP/kernel-dpkg-status" \
                || gate_miss kernel "$_p is not installed"
        done
        exists "/usr/lib/modules/$_k" || gate_miss kernel "/usr/lib/modules/$_k is missing"
        exists "/boot/vmlinuz-$_k" || gate_miss kernel "/boot/vmlinuz-$_k is missing"
        exists "/boot/initrd.img-$_k" || gate_miss kernel "/boot/initrd.img-$_k is missing"
        for _mod in t2smc t2gmux $_nv_mods; do
            _dirs=(updates/dkms)
            case "$_mod" in
                t2smc|t2gmux) _dirs=(kernel/drivers/staging/t2-apple "${_dirs[@]}") ;;
            esac
            _provider=
            for _dir in "${_dirs[@]}"; do
                for _suffix in '' .xz .zst .gz; do
                    if exists "/usr/lib/modules/$_k/$_dir/$_mod.ko$_suffix"; then
                        _provider="$_dir"
                        break 2
                    fi
                done
            done
            if [ -n "$_provider" ]; then
                echo "[verify-target]     $_mod present for $_k in $_provider"
            elif [ "$_mod" = nvidia ]; then
                gate_miss dkms "nvidia DKMS module missing for $_k"
            else
                gate_miss dkms "$_mod missing for $_k from the T2 kernel and DKMS module directories"
            fi
        done
    done
    _actual_kernel_pkgs="$(awk 'BEGIN{RS=""} /(^|\n)Status: install ok installed(\n|$)/ { if (match($0, /(^|\n)Package: linux-(image|headers)-[^\n]+/)) { s=substr($0,RSTART,RLENGTH); sub(/^.*Package: /,"",s); print s } }' "$TMP/kernel-dpkg-status" | sort)"
    _expected_kernel_pkgs="$(printf '%s\n' "linux-image-$_stable" "linux-headers-$_stable" "linux-image-$_next" "linux-headers-$_next" | sort)"
    [ "$_actual_kernel_pkgs" = "$_expected_kernel_pkgs" ] \
        || gate_miss kernel "installed image/header package set is not exactly the two contract pairs"
    _actual_kernel_trees="$(lsnames /usr/lib/modules | sed 's#/$##' | grep -E '^[[:alnum:].+-]+$' | sort)"
    _expected_kernel_trees="$(printf '%s\n' "$_stable" "$_next" | sort)"
    [ "$_actual_kernel_trees" = "$_expected_kernel_trees" ] \
        || gate_miss kernel "installed module trees are not exactly the two contract KVERs (have: $(printf '%s' "$_actual_kernel_trees" | tr '\n' ' '))"
else
    gate_miss kernel "cannot read installed dpkg status to verify both image/header package sets"
fi
. "$HERE_VT/lib/refind-entry.sh"
if [ -n "${VERIFY_REFIND_MENU:-}" ] && [ -s "$VERIFY_REFIND_MENU" ]; then
    for _k in "$_stable" "$_next"; do
        ncz_refind_entry_ok "$VERIFY_REFIND_MENU" "$_k" "${VERIFY_ESP_LISTING:-}" \
            || gate_miss boot "rEFInd config has no entry targeting $_k (loader+initrd under /ncz/$_k-<hash>-<hash>/ present on the ESP, or legacy vmlinuz-$_k)"
    done
    if [ -n "$_expected_default" ]; then
        grep -Eq '^[[:space:]]*default_selection[[:space:]]+"[^"]*'"$_expected_default"'[^"]*"' "$VERIFY_REFIND_MENU" \
            || gate_miss boot "rEFInd default does not select $_flavour KVER $_expected_default"
    fi
else
    gate_miss boot "installed rEFInd config was not supplied; cannot verify both kernel entries and flavour default"
fi

# --- (amd64 NPU) Intel NPU stack ------------------------------------------
# The amd64 desktop's accelerator is the Intel NPU (class-1200 PCI 8086:ad1d on
# Arrow Lake / Core Ultra 200), not the CIX one -- the arm64 SSDT machinery
# above has nothing to do with it. The only hardware that can prove it is
# an Intel test host (Core Ultra 7 265: driver bound, /dev/accel/accel0, the four
# *-npu packages, Level Zero enumerating 2 drivers) and an amd64 test host (same
# device on a Proxmox host). a build host/an amd64 build host/an arm64 build host have no class-1200 device, so
# a KVM gate can never test the NPU itself. What it CAN test is that the image
# carries the pieces, so a build cannot silently drop them:
#   * the kernel's intel_vpu driver
#   * the NPU firmware (intel/vpu/*.bin -- present even on hosts with no NPU,
#     measured on a Dell test laptop, so its absence is unconditionally wrong)
#   * the userspace delivery mechanism (helper + deferred timer), because NPU
#     userspace is installed CONDITIONALLY on the target
#   * the NVIDIA/CUDA payload, without which 54-gpu-accel records
#     'failed:keyring-not-staged' and installs no driver at all (an amd64 test host)
# NOTE: this section must not use KVER/MODDEP/mod_path -- those live in the
# arm64 branch above and are unset on amd64 (first run of this check died with
# 'mod_path: command not found' / 'KVER: unbound variable').
echo "[verify-target] (amd64 NPU) Intel NPU stack (intel_vpu + firmware + userspace)"
# intel_vpu must be present in the image's module set. lsnames appends a "/" to
# directories (it is `ls -p`), so strip it -- the first version of this check
# looked for .../7.3.0-t2-ncz//modules.dep and concluded the driver was absent
# on a kernel that has it.
_ivpu_found=""
_ivpu_seen=""
for _k in $(lsnames /usr/lib/modules 2>/dev/null | sed 's#/$##'); do
    case "$_k" in [0-9]*) ;; *) continue ;; esac      # skip banner/noise lines
    _ivpu_seen="$_ivpu_seen $_k"
    if exists "/usr/lib/modules/$_k/modules.dep" \
       && dfs "cat /usr/lib/modules/$_k/modules.dep" 2>/dev/null | grep 'intel_vpu' >/dev/null; then
        _ivpu_found="$_k (modules.dep)"; break
    fi
    # Fallback: the module FILE itself, in case modules.dep was regenerated
    # without it (depmod run before the package was fully unpacked).
    for _sub in accel/ivpu accel; do
        if [ -n "$(lsnames "/usr/lib/modules/$_k/kernel/drivers/$_sub" 2>/dev/null | grep '^intel_vpu\.ko' || true)" ]; then
            _ivpu_found="$_k (kernel/drivers/$_sub/intel_vpu.ko)"; break 2
        fi
    done
done
if [ -n "$_ivpu_found" ]; then
    echo "[verify-target]     intel_vpu present: $_ivpu_found"
elif [ -n "$_ivpu_seen" ] && exists "/boot/config-$(printf '%s' "$_ivpu_seen" | awk '{print $1}')" \
     && dfs "cat /boot/config-$(printf '%s' "$_ivpu_seen" | awk '{print $1}')" 2>/dev/null | grep '^CONFIG_INTEL_VPU=y' >/dev/null; then
    echo "[verify-target]     intel_vpu is built in (CONFIG_INTEL_VPU=y)"
else
    gate_miss intel-npu "intel_vpu absent from every module tree (scanned:${_ivpu_seen:- none}) -- no NPU on a Core Ultra host"
fi
_fw_npu=0
for _d in /lib/firmware/intel/vpu /usr/lib/firmware/intel/vpu; do
    _n="$(lsnames "$_d" 2>/dev/null | grep -c '\.bin$' || true)"
    [ "${_n:-0}" -gt 0 ] && _fw_npu=$((_fw_npu + _n))
done
if [ "$_fw_npu" -gt 0 ]; then
    echo "[verify-target]     NPU firmware: $_fw_npu intel/vpu/*.bin"
else
    gate_miss intel-npu "no /lib/firmware/intel/vpu/*.bin (intel_vpu cannot load on a Core Ultra host)"
fi
# The MECHANISM must ship unconditionally; the units it installs exist only on a
# machine that actually has the hardware, so they are reported, not required.
exists /usr/local/lib/cix-installer/post-install/lib/intel-accel.sh \
    || gate_miss intel-npu "post-install/lib/intel-accel.sh (NPU/GPU userspace delivery library is not on the medium)"
for _u in /usr/local/sbin/ncz-intel-accel-setup /etc/systemd/system/ncz-intel-accel-setup.timer; do
    exists "$_u" && echo "[verify-target]     present: $_u" || echo "[verify-target]     absent (expected on a host without Intel accelerators): $_u"
done
# NVIDIA/CUDA payload: it must be ON THE MEDIUM, or 54-gpu-accel stops at
# 'failed:keyring-not-staged' and no driver is installed (an amd64 test host, RTX 5060).
exists /usr/local/lib/cix-installer/assets/nvidia/cuda-keyring_1.1-1_all.deb \
    || gate_miss nvidia "/usr/local/lib/cix-installer/assets/nvidia/cuda-keyring_1.1-1_all.deb (without it 54-gpu-accel cannot add the CUDA repo)"
exists /usr/local/lib/cix-installer/assets/nvidia/ncz-cuda-setup \
    || gate_miss nvidia "/usr/local/lib/cix-installer/assets/nvidia/ncz-cuda-setup (deferred driver/CUDA installer)"
for _u in /etc/systemd/system/ncz-cuda-setup.timer /usr/local/sbin/ncz-cuda-setup; do
    exists "$_u" && echo "[verify-target]     present: $_u" || echo "[verify-target]     absent (expected on a host without an NVIDIA GPU): $_u"
done
# The installer's own record, read only when the file exists (debugfs prints its
# banner plus "File not found" on stdout for a missing path, so a bare cat
# produced a nonsense 'marker' in the first run).
if exists /var/lib/ncz/intel-accel.status; then
    _npu_state="$(dfs "cat /var/lib/ncz/intel-accel.status" 2>/dev/null | tr -d '\r\n')"
    case "$_npu_state" in
        done)
            _dpkg="$(dfs "cat /var/lib/dpkg/status" 2>/dev/null)"
            for _p in intel-level-zero-npu intel-fw-npu intel-driver-compiler-npu intel-validation-npu; do
                printf '%s\n' "$_dpkg" | grep -x "Package: $_p" >/dev/null \
                    || gate_miss intel-npu "installer recorded NPU userspace 'done' but $_p is not installed"
            done
            echo "[verify-target]     installer marker 'done': NPU userspace packages present"
            ;;
        not-found) echo "[verify-target]     installer marker 'not-found': no Intel NPU on the install host (consistent)" ;;
        *)         echo "[verify-target]     installer marker '$_npu_state' (deferred or failed NPU userspace install)" ;;
    esac
else
    echo "[verify-target]     no installer marker (image not installed on an NPU host)"
fi

# --- (boot-GPU) the INSTALLED kernel must be the pinned r2 build -------------
# The KVM gate pins the INSTALLER kernel to the manifest's r2 vmlinuz and
# exports VERIFY_EXPECT_KVER / VERIFY_EXPECT_VMLINUZ_SHA256 here. Assert the
# INSTALLED /boot/vmlinuz-<kver> is that same boot-GPU-fixed r2 build (patch
# 2010). KVER alone is not enough: r1 and r2 share the release string
# 7.3.0-rc7-t2-ncz, so a stale r1 kernel on the target would pass every
# KVER-keyed check while silently bringing back the Macmini5,1 i915
# EPROBE_DEFER bug (no /dev/dri, no greetd, no error). Skipped when the pin is
# not provided (e.g. a legacy invocation), never treated as a pass.
if [ -n "${VERIFY_EXPECT_KVER:-}" ] && [ -n "${VERIFY_EXPECT_VMLINUZ_SHA256:-}" ]; then
    echo "[verify-target] (boot-GPU) installed kernel pin"
    if [ -n "$(lsnames /usr/lib/modules)" ] && ! lsnames /usr/lib/modules | grep >/dev/null -x "$VERIFY_EXPECT_KVER"; then
        gate_miss kernel "installed module tree is not the pinned $VERIFY_EXPECT_KVER (have: $(lsnames /usr/lib/modules | tr '\n' ' '))"
    fi
    if fetch "/boot/vmlinuz-$VERIFY_EXPECT_KVER" "$TMP/vmlinuz"; then
        _have_vmlinuz=$(sha256sum "$TMP/vmlinuz" | awk '{print $1}')
        if [ "$_have_vmlinuz" = "$VERIFY_EXPECT_VMLINUZ_SHA256" ]; then
            echo "[verify-target]     /boot/vmlinuz-$VERIFY_EXPECT_KVER == pinned r2 vmlinuz (2010 boot-GPU fix)"
        else
            gate_miss kernel "/boot/vmlinuz-$VERIFY_EXPECT_KVER sha256=$_have_vmlinuz != pinned $VERIFY_EXPECT_VMLINUZ_SHA256 (not the 2010 boot-GPU-fixed kernel)"
        fi
    else
        gate_miss kernel "/boot/vmlinuz-$VERIFY_EXPECT_KVER unreadable on the installed target"
    fi
fi
for leak in /etc/systemd/system/getty.target.wants/serial-getty@ttyAMA0.service \
            /etc/systemd/system/multi-user.target.wants/serial-getty@ttyAMA0.service \
            /etc/systemd/system/graphical.target.wants/ncz-performance-mode.service \
            /etc/systemd/system/greetd.service.d/ncz-performance-mode.conf \
            /etc/systemd/system/sysinit.target.wants/cix-detect-display.service \
            /etc/dracut.conf.d/10-ncz-sky1.conf; do
    exists "$leak" && gate_miss sky1-leak "$leak is enabled on amd64 (Sky1 policy leaked onto x86)"
done
# A greetd drop-in with Wants=/After=cix-detect-display.service pulls the disabled
# unit in on every boot (7.4 s on MacBookPro16,1, r201); 55-greeter writes it on arm64 only.
for _gd in $(lsnames /etc/systemd/system/greetd.service.d); do
    case "$_gd" in *.conf) ;; *) continue ;; esac
    if fetch "/etc/systemd/system/greetd.service.d/$_gd" "$TMP/greetd-dropin" \
       && grep -Eq '^[[:space:]]*(Wants|Requires|After)=.*cix-detect-display' "$TMP/greetd-dropin"; then
        gate_miss sky1-leak "greetd drop-in $_gd orders/pulls cix-detect-display.service on amd64"
    fi
done
fi
# --- (iv) browsers --------------------------------------------------------
echo "[verify-target] (iv) browsers"
if fetch /var/lib/dpkg/status "$TMP/dpkg-status"; then
    BROWSERS="google-chrome-stable"; [ "$ARCH" = arm64 ] && BROWSERS="$BROWSERS chromium-ncz-sky1"
    # Browsers come with the desktop option only (post-install/run-all.sh skips 52/53 without it).
    [ "$V_DESKTOP" = 1 ] || { BROWSERS=""; echo "[verify-target]     desktop not selected: no browsers expected"; }
    for pkg in $BROWSERS; do
        if awk -v p="$pkg" '
            BEGIN { RS=""; FS="\n" }
            { pk=""; st=""
              for (i = 1; i <= NF; i++) {
                  if ($i ~ /^Package: /) pk = substr($i, 10)
                  if ($i ~ /^Status: /)  st = substr($i, 9)
              }
              if (pk == p && st == "install ok installed") found = 1 }
            END { exit(found ? 0 : 1) }' "$TMP/dpkg-status"; then
            echo "[verify-target]     dpkg: $pkg installed"
        else
            gate_miss browser "$pkg (no 'install ok installed' dpkg stanza)"
        fi
    done
else
    gate_miss browser "/var/lib/dpkg/status unreadable"
fi
# Animated Iride launcher icons (post-install/61-chromium-icon.sh). First amd64 hardware install (2026-11-24): the hook
# was Sky1-only, so the amd64 desktop had none. Chrome's on every arch, NCZ Chromium's on Sky1.
if [ "$V_DESKTOP" = 1 ]; then
    _icons="google-chrome"; [ "$ARCH" = arm64 ] && _icons="$_icons chromium-ncz-sky1"
    for _ic in $_icons; do
        if exists "/usr/share/icons/hicolor/scalable/apps/$_ic.iride"; then
            echo "[verify-target]     icon: $_ic.iride installed"
        else
            gate_miss browser "no animated icon /usr/share/icons/hicolor/scalable/apps/$_ic.iride (post-install/61-chromium-icon.sh)"
        fi
    done
fi

# --- (menu-gfx) the installed rEFInd menu is graphical, on both architectures ----------------------
# First hardware install (2026-11-24): the installed ESP had no icons/ and no themes/, and the menu preamble had no
# `resolution max` / `use_graphics_for`, so rEFInd forced text mode ("Icons directory doesn't exist; setting
# textonly = TRUE!"). The gates only booted the default entry, so nothing noticed. rEFInd reads icons/ and themes/
# next to refind.conf (EFI/BOOT); `resolution max` is the rule on a T2 Mac's single-mode GOP (a pinned W H breaks).
echo "[verify-target] (menu-gfx) installed rEFInd menu is graphical"
if [ -n "${VERIFY_REFIND_MENU:-}" ] && [ -s "$VERIFY_REFIND_MENU" ]; then
    if grep -Eq '^[[:space:]]*textonly([[:space:]]|$)' "$VERIFY_REFIND_MENU"; then
        gate_miss menu "the installed rEFInd menu carries 'textonly'"
    fi
    grep -Eqx '[[:space:]]*resolution[[:space:]]+max[[:space:]]*' "$VERIFY_REFIND_MENU" \
        || gate_miss menu "the installed rEFInd menu lacks 'resolution max' (rEFInd keeps the firmware default mode)"
    if grep -E '^[[:space:]]*resolution[[:space:]]+[0-9]' "$VERIFY_REFIND_MENU" >/dev/null; then
        gate_miss menu "the installed rEFInd menu pins a resolution (breaks single-mode GOPs); use 'resolution max'"
    fi
    grep -Eq '^[[:space:]]*use_graphics_for[[:space:]].*\blinux\b' "$VERIFY_REFIND_MENU" \
        || gate_miss menu "the installed rEFInd menu lacks 'use_graphics_for linux,...' (the GOP mode is lost at the kernel handoff)"
    if [ -n "${VERIFY_ESP_LISTING:-}" ] && [ -s "$VERIFY_ESP_LISTING" ]; then
        for _gf in efi/boot/icons/boot_linux.png efi/boot/themes/cygnus/theme.conf efi/boot/themes/cygnus/background-1920x1080.png; do
            tr 'A-Z' 'a-z' < "$VERIFY_ESP_LISTING" | sed 's#^::/##' | grep -qx "$_gf" \
                || gate_miss menu "the installed ESP lacks $_gf (rEFInd would force textonly / lose the theme)"
        done
    else
        gate_miss menu "no ESP file listing supplied; cannot verify the icons/ and themes/ trees"
    fi
    if [ -n "${VERIFY_REFIND_POINTER:-}" ] && [ -s "$VERIFY_REFIND_POINTER" ]; then
        grep -qx 'include themes/cygnus/theme.conf' "$VERIFY_REFIND_POINTER" \
            || gate_miss menu "refind.conf does not include themes/cygnus/theme.conf"
    fi
fi


# --- (menu-icon) every NCZ menuentry names the branded icon, and it is on the ESP ----------------
# Operator 2026-11-25: the installed menu drew the stock OS-icon set (the penguin). No NCZ menuentry
# named an `icon`, so rEFInd guessed the OS from the loader path and picked icons/os_linux.png.
# assets/refind/cygnus/os_ncz.png was on the ESP but nothing referenced it. Every generated NCZ
# entry must now name a branded file that is really on the ESP and is NOT one of the stock icons.
# The parsing lives in build/lib/refind-icon-gate.sh so the static checks and this gate agree.
echo "[verify-target] (menu-icon) every NCZ entry names the branded icon"
if [ -n "${VERIFY_REFIND_MENU:-}" ] && [ -s "$VERIFY_REFIND_MENU" ]; then
    if [ -z "${VERIFY_ESP_LISTING:-}" ] || [ ! -s "$VERIFY_ESP_LISTING" ]; then
        gate_miss menu "no ESP file listing supplied; cannot verify the entry icons are on the ESP"
    else
        # shellcheck source=lib/refind-icon-gate.sh
        . "$HERE_VT/lib/refind-icon-gate.sh"
        _icon_misses="$(ncz_refind_icon_misses "$VERIFY_REFIND_MENU" "$VERIFY_ESP_LISTING")" \
            || gate_miss menu "the rEFInd icon gate could not read its inputs"
        if [ -n "$_icon_misses" ]; then
            while IFS= read -r _im; do
                [ -n "$_im" ] && gate_miss menu "$_im"
            done <<< "$_icon_misses"
        fi
    fi
fi


# --- (rescue-kernel) Rescue and Rescue Partition boot the RECOVERY kernel ------------------------
# Policy (assets/kernel/KERNEL-LINES RECOVERY_LINE = stable): the recovery kernel is the same on every flavour and arch. The
# first hardware install (2026-11-24) booted the 7.4 DEFAULT pair from both rescue entries on a desktop while the rescue
# partition carries the 7.3.5 module tree, and no gate booted or even read those entries.
echo "[verify-target] (rescue-kernel) rescue entries name the recovery kernel"
if [ -n "${VERIFY_REFIND_MENU:-}" ] && [ -s "$VERIFY_REFIND_MENU" ]; then
    # shellcheck source=lib/kernel-lines.sh
    . "$HERE_VT/lib/kernel-lines.sh"
    _rec="$(ncz_kl_recovery_kver "$ARCH")" || _rec=""
    if [ -z "$_rec" ]; then
        gate_miss rescue "cannot resolve the recovery kernel for $ARCH from KERNEL-LINES"
    else
        _resc="$(awk '
            /^[[:space:]]*menuentry[[:space:]]/ { t = $0; sub(/^[^"]*"/, "", t); sub(/".*$/, "", t); title = t; next }
            /^[[:space:]]*loader[[:space:]]/ && title ~ /^NCZ-OS Rescue( Partition)?( \(Magnetar Server\))?$/ { print title "\t" $2 }
        ' "$VERIFY_REFIND_MENU")"
        if [ -z "$_resc" ]; then
            gate_miss rescue "the installed menu has no 'NCZ-OS Rescue' / 'NCZ-OS Rescue Partition' entry"
        else
            while IFS="$(printf '\t')" read -r _rt _rl; do
                _rk="$(printf '%s' "$_rl" | sed -nE 's#^/ncz/(.+)-[0-9a-f]{64}-[0-9a-f]{64}/.*#\1#p; s#.*/vmlinuz-([A-Za-z0-9._+-]+)$#\1#p' | head -1)"
                if [ "$_rk" = "$_rec" ]; then
                    echo "[verify-target]     '$_rt' boots the recovery kernel $_rec"
                else
                    gate_miss rescue "'$_rt' boots '${_rk:-$_rl}', not the recovery kernel $_rec (rescue-partition modules are $_rec's)"
                fi
            done <<RESC_EOF
$_resc
RESC_EOF
        fi
        # the kernel the rescue partition carries (72-rescue-partition.sh records it as KVER= in RESCUE_READY)
        if fetch /usr/local/lib/cix-installer/RESCUE_READY "$TMP/rescue_ready2"; then
            _pk="$(sed -n 's/^KVER=//p' "$TMP/rescue_ready2" | head -1)"
            [ "$_pk" = "$_rec" ] \
                && echo "[verify-target]     the rescue partition carries $_rec" \
                || gate_miss rescue "the rescue partition carries '${_pk:-unknown}', not the recovery kernel $_rec"
        fi
    fi
fi

# --- (sinty) the Sinty scheduler service follows the default kernel ---------------------------
# post-install/91-ncz-sinty-scheduler.sh wires sinty-schedd only on a Desktop target whose default kernel line
# (KERNEL-LINES) is 7.4.x, carries sinty_scheduler AND actually staged the daemon; anywhere else it installs
# nothing. Same rule as build/check-sinty-scheduler-image.sh (WIRED requires the daemon), read here from the
# installed image. When the kernel/module condition holds but the daemon is missing, the hook failed to stage
# the payload: report it as not wired, with a daemon-missing message, not as a bare missing-file failure.
echo "[verify-target] (sinty) scheduler service"
_sv_variant=desktop
if fetch /usr/local/lib/cix-installer/BUILD_VARIANT "$TMP/sinty.variant"; then
    _sv_variant="$(tr -d ' \t\r\n' < "$TMP/sinty.variant")"
fi
_sv_kver=""
if fetch /usr/local/lib/cix-installer/assets/kernel/KERNEL-LINES "$TMP/sinty.lines"; then
    _sv_line="$(sed -n "s/^DEFAULT_LINE_${_sv_variant}=//p" "$TMP/sinty.lines" | head -1 | tr -d ' \t\r\n')"
    [ -z "$_sv_line" ] || _sv_kver="$(sed -n "s/^KVER_${_sv_line}_${ARCH}=//p" "$TMP/sinty.lines" | head -1 | tr -d ' \t\r\n')"
fi
_sv_module=0
case "$_sv_kver" in
    7.4.*)
        if [ "$_sv_variant" = desktop ] && fetch "/usr/lib/modules/$_sv_kver/modules.dep" "$TMP/sinty.dep" \
           && grep -Eq '(^|/)sinty_scheduler\.ko(\.[a-z0-9]+)?:' "$TMP/sinty.dep"; then
            _sv_module=1
        fi ;;
esac
_sv_wired=0
[ "$_sv_module" = 1 ] && exists /usr/libexec/sinty-schedd && _sv_wired=1
if [ "$_sv_wired" = 1 ]; then
    for _sv_f in /usr/libexec/sinty-schedd /usr/lib/systemd/system/sinty-schedd.service \
                 /usr/share/dbus-1/system-services/dev.sinty.Scheduler.service \
                 /usr/share/dbus-1/system.d/dev.sinty.Scheduler.conf \
                 /usr/share/polkit-1/actions/dev.sinty.scheduler.policy \
                 /usr/share/sinty-scheduler/fsync-heavy.conf /usr/sbin/ncz-performance \
                 /usr/lib/ncz/ncz-performance-conf.sh \
                 /etc/ncz/performance.conf; do
        exists "$_sv_f" || gate_miss sinty "$_sv_f (default kernel $_sv_kver carries sinty_scheduler)"
    done
    if fetch /etc/ncz/performance.conf "$TMP/sinty.conf" && grep -qx 'scheduler_service=disabled' "$TMP/sinty.conf"; then
        echo "[verify-target]     scheduler service disabled by /etc/ncz/performance.conf"
    else
        exists /etc/systemd/system/graphical.target.wants/sinty-schedd.service \
            || gate_miss sinty "graphical.target does not want sinty-schedd.service"
    fi
    echo "[verify-target]     wired for default kernel $_sv_kver"
else
    if [ "$_sv_module" = 1 ] && ! exists /usr/libexec/sinty-schedd; then
        gate_miss sinty "default kernel $_sv_kver carries sinty_scheduler, but /usr/libexec/sinty-schedd is missing (the hook ran without staging the daemon)"
    fi
    if exists /usr/libexec/sinty-schedd; then
        gate_miss sinty "/usr/libexec/sinty-schedd is installed, but variant=$_sv_variant default kernel=${_sv_kver:-unknown} must not carry it"
    fi
    echo "[verify-target]     not wired (variant=$_sv_variant, default kernel ${_sv_kver:-unknown})"
fi

# --- (iv-a) a regular account exists, unlocked, and the greeter will list it ----------------
# First hardware install (2026-11-24): the default username "ncz" collided with a system group of the image, adduser
# refused, d-i went on, and the greeter showed the literal "user" (it lists getpwent() rows with 1000 <= uid < 65000
# and a shell that is not nologin/false). No gate looked, so every gate was green. Same filter here.
# VERIFY_EXPECT_USER / VERIFY_EXPECT_PASSWORD (set by the KVM gate from the answers it installed with) tighten it:
# that exact account, and its shadow hash really verifies the password (glibc crypt through perl; yescrypt ok).
# VERIFY_EXPECT_LOCKED=1: the install chose no password, so a locked hash is the expected state.
echo "[verify-target] (iv-a) regular account"
if fetch /etc/passwd "$TMP/passwd"; then
    ACCT="$(awk -F: '$3 >= 1000 && $3 < 65000 && $7 !~ /nologin|\/false/ {print $1; exit}' "$TMP/passwd")"
    if [ -z "$ACCT" ]; then
        gate_miss account "no regular account in /etc/passwd (uid 1000..64999 with a login shell): the greeter would list nobody and show the literal 'user'"
    else
        echo "[verify-target]     regular account: $ACCT"
        _want="${VERIFY_EXPECT_USER:-$ACCT}"
        if ! awk -F: -v u="$_want" '$1 == u && $3 >= 1000 && $3 < 65000 && $7 !~ /nologin|\/false/ {f = 1} END {exit !f}' "$TMP/passwd"; then
            gate_miss account "expected account '$_want' is missing or not a login account (accounts: $(awk -F: '$3 >= 1000 && $3 < 65000 {printf "%s ", $1}' "$TMP/passwd"))"
        elif fetch /etc/shadow "$TMP/shadow"; then
            _hash="$(awk -F: -v u="$_want" '$1 == u {print $2; exit}' "$TMP/shadow")"
            case "$_hash" in
                ''|'!'*|'*'*)
                    if [ "${VERIFY_EXPECT_LOCKED:-0}" = 1 ]; then
                        echo "[verify-target]     $_want is locked, as expected (no password was chosen)"
                    else
                        gate_miss account "$_want has no usable password hash in /etc/shadow (locked: ${_hash:-empty}); nobody can log in"
                    fi ;;
                *)
                    echo "[verify-target]     $_want password hash scheme: ${_hash%"${_hash#\$*\$}"}"
                    if [ -n "${VERIFY_EXPECT_PASSWORD:-}" ]; then
                        if command -v perl >/dev/null 2>&1; then
                            _calc="$(VERIFY_PW="$VERIFY_EXPECT_PASSWORD" perl -e 'print crypt($ENV{VERIFY_PW}, $ARGV[0])' "$_hash" 2>/dev/null)"
                            if [ "$_calc" = "$_hash" ]; then
                                echo "[verify-target]     $_want: the installed password verifies against the shadow hash"
                            else
                                gate_miss account "$_want: the password the install was given does NOT verify against its /etc/shadow hash"
                            fi
                        else
                            echo "[verify-target]     (perl absent on this host: password verification skipped)"
                        fi
                    fi ;;
            esac
        else
            gate_miss account "cannot read /etc/shadow to check the password of $_want"
        fi
    fi
else
    gate_miss account "cannot read /etc/passwd"
fi

# --- (iv-b) first user has working sudo ------------------------------------------------
# user-setup runs `apt-get install sudo` in the target; when the media index could not
# resolve it ("Package 'sudo' has no installation candidate") the step failed and the
# first user had no sudo. Assert the package is installed and the sudo group has a member.
echo "[verify-target] (iv-b) sudo for the first user"
if awk 'BEGIN{RS="";FS="\n"} { pk=""; st=""; for(i=1;i<=NF;i++){ if($i ~ /^Package: /) pk=substr($i,10); if($i ~ /^Status: /) st=substr($i,9)} if(pk=="sudo" && st=="install ok installed") f=1 } END{exit(f?0:1)}' "$TMP/dpkg-status" 2>/dev/null; then
    if fetch /etc/group "$TMP/group" && awk -F: '$1=="sudo" && $4!="" {f=1} END{exit(f?0:1)}' "$TMP/group"; then
        SUDO_MEMBERS="$(awk -F: '$1=="sudo"{print $4}' "$TMP/group")"
        echo "[verify-target]     sudo installed; sudo group members: $SUDO_MEMBERS"
    else
        gate_miss sudo "the sudo group in /etc/group has no members (first user not added)"
    fi
else
    gate_miss sudo "sudo is not installed (user-setup could not resolve it from the media index)"
fi

# --- (iv-c) hostname: the generated IAU name, not a placeholder or a MAC-hex fallback ------
# The unattended gate install must end with ncz-<star>-<4 digits> (preseed/ncz-hostname-gen.sh).
# 18e8a14 on the O6N ended as ncz-20e7bc: the historical media preseed reload (the duplicate load was
# removed 2026-10-08) had reset netcfg/get_hostname to ncz-setup and first boot fell back to a
# MAC-derived name. Set VERIFY_EXPECT_GENERATED_HOSTNAME=0
# to skip when a run deliberately overrides the name.
echo "[verify-target] (iv-c) hostname"
if [ "${VERIFY_EXPECT_GENERATED_HOSTNAME:-1}" = 1 ]; then
    if fetch /etc/hostname "$TMP/hostname"; then
        HN="$(tr -d '[:space:]' < "$TMP/hostname")"
        if printf '%s' "$HN" | grep >/dev/null -E '^ncz-[a-z]{1,8}-[0-9]{4}$'; then
            echo "[verify-target]     hostname $HN"
        else
            gate_miss hostname "/etc/hostname is '$HN', expected ncz-<star>-<4 digits> (the installer's suggestion was lost)"
        fi
    else
        gate_miss hostname "/etc/hostname unreadable"
    fi
fi

# --- (iv-d) resolver config and hosts belong to this system ---------------------------
# The image layers carry no resolver config (strip_build_host_state truncates the
# copy the build chroot gets); the installer writes the target's own
# (preseed/extract-rootfs.sh, preseed/late.sh) and systemd-resolved or the network
# manager replaces it at boot. A REGULAR /etc/resolv.conf carrying the
# systemd-resolved stub header is a copied file, not one written for this system
# (resolved only ever writes that text under /run). /etc/hosts may name only the
# local names and this system's hostname.
echo "[verify-target] (iv-d) resolv.conf and hosts"
RCT="$(dfs "stat /etc/resolv.conf" | sed -n 's/.*Type: \([a-z]*\).*/\1/p' | head -1)"
case "$RCT" in
    symlink)
        echo "[verify-target]     /etc/resolv.conf -> $(dfs "stat /etc/resolv.conf" | sed -n 's/^Fast link dest: "\(.*\)"$/\1/p' | head -1)" ;;
    regular)
        if fetch /etc/resolv.conf "$TMP/resolv.conf"; then
            if grep >/dev/null 'managed by man:systemd-resolved' "$TMP/resolv.conf"; then
                gate_miss resolv "/etc/resolv.conf is a regular file with the systemd-resolved stub header (a copied file)"
            elif grep >/dev/null -E '^[[:space:]]*nameserver[[:space:]]' "$TMP/resolv.conf"; then
                echo "[verify-target]     /etc/resolv.conf written for this system ($(grep -c '^[[:space:]]*nameserver' "$TMP/resolv.conf") nameserver line(s); first line: $(head -1 "$TMP/resolv.conf" | cut -c1-60))"
            else
                gate_miss resolv "/etc/resolv.conf has no nameserver line"
            fi
        else
            gate_miss resolv "/etc/resolv.conf is empty or unreadable"
        fi ;;
    *) gate_miss resolv "/etc/resolv.conf missing (type '${RCT:-none}')" ;;
esac
if fetch /etc/hosts "$TMP/hosts"; then
    [ -s "$TMP/hostname" ] || fetch /etc/hostname "$TMP/hostname" || :
    HNH="$(tr -d '[:space:]' < "$TMP/hostname" 2>/dev/null)"
    HX="$(awk '!/^[[:space:]]*#/ && NF>1 { for (i=2; i<=NF; i++) { if ($i ~ /^#/) break; print $i } }' "$TMP/hosts" \
        | grep -v -E '^(localhost|localhost\.localdomain|ip6-localhost|ip6-loopback|ip6-allnodes|ip6-allrouters|ip6-localnet|ip6-mcastprefix)$' \
        | grep -v -x -F "${HNH:-//}" | grep -v -E "^${HNH:-//}\." | tr '\n' ' ')"
    if [ -n "${HX// /}" ]; then
        gate_miss hosts "/etc/hosts names other hosts: $HX"
    else
        echo "[verify-target]     /etc/hosts names only local names and ${HNH:-this system}"
    fi
else
    gate_miss hosts "/etc/hosts unreadable"
fi

# (v) and (v-b) are desktop-layer pieces (84-vpu-mpv, 20-desktop).
if [ "$ARCH" = arm64 ] && [ "$V_DESKTOP" = 1 ]; then
# --- (v) media stack: V4L2 on the amvx VPU (VA-API is optional) -------------------
# VA-API is NOT the browser path: chromium-ncz-sky1 decodes and encodes through V4L2-M2M, and
# stock Google Chrome on arm64 has no such patches. mpv follows what is installed.
echo "[verify-target] (v) media stack (V4L2 on the VPU; VA-API optional)"
if [ -s "$TMP/load-modules.sh" ] && grep -q 'video-cixenc0' "$TMP/load-modules.sh"; then
    echo "[verify-target]     $LOADER also creates /dev/video-cixenc0"
else
    gate_miss vpu "$LOADER with the video-cixenc0 symlink logic (encode node)"
fi
if fetch /etc/mpv/mpv.conf "$TMP/mpv.conf" && grep -q '^hwdec=' "$TMP/mpv.conf"; then
    HW="$(grep -m1 '^hwdec=' "$TMP/mpv.conf")"
    # 2026-10-06: VA-API decode fails or hangs on 7.3 with the CIX VA
    # driver on both O6N and MS-R1, V4L2 M2M is healthy; mpv must use V4L2 whether or not the VA
    # driver is installed.
    echo "$HW" | grep >/dev/null 'v4l2m2m' || gate_miss vpu "mpv $HW (expect hwdec=v4l2m2m-copy: the VA-API decode route fails/hangs on Sky1, V4L2 M2M is the working VPU path)"
    echo "[verify-target]     mpv: $HW"
else
    gate_miss vpu "/etc/mpv/mpv.conf with a hwdec= line (84-vpu-mpv)"
fi

# --- (v-b) Sky1 audio: a real (non-dummy) sink can be created ---------------
# WirePlumber ACP cannot expose the Sky1 card (UCM HiFi probes all 3 DP PCMs and
# is dropped when any connector has no monitor), so the autoswitch user service
# is the only thing that creates a real sink. Regression 2026-09-29 (image
# 28a868c): 20-desktop.sh looked only under /cdrom, installed nothing, and the
# desktop showed only "Dummy Output".
echo "[verify-target] (v-b) Sky1 HDMI/DP audio autoswitch"
exists /usr/local/bin/ncz-sky1-audio-autoswitch || gate_miss audio "/usr/local/bin/ncz-sky1-audio-autoswitch (20-desktop did not install it)"
exists /etc/systemd/user/ncz-sky1-audio-autoswitch.service || gate_miss audio "/etc/systemd/user/ncz-sky1-audio-autoswitch.service"
exists /usr/bin/pactl || gate_miss audio "/usr/bin/pactl (pulseaudio-utils; the autoswitch daemon needs it)"
# the installed daemon must be the multi-board one (analog fallback for boards with
# the cix-ipbloq-hda card, e.g. MS-R1), not the DP-only first version
if fetch /usr/local/bin/ncz-sky1-audio-autoswitch "$TMP/audsw.py"; then
    grep -q '^def analog_device(' "$TMP/audsw.py" && grep -q '^def hda_cards(' "$TMP/audsw.py" || gate_miss audio "installed ncz-sky1-audio-autoswitch lacks the HDA analog fallback (MS-R1 would have no sink)"
fi
audsw=0
for w in $(lsnames /etc/systemd/user | grep '\.wants$'); do
    lsnames "/etc/systemd/user/$w" | grep >/dev/null -x 'ncz-sky1-audio-autoswitch.service' && audsw=1
done
[ "$audsw" = 1 ] || gate_miss audio "ncz-sky1-audio-autoswitch.service is not enabled (no .wants symlink under /etc/systemd/user)"

fi
# (vii) .. (vi) check the desktop layer; they run only when the desktop was selected.
if [ "$V_DESKTOP" = 1 ]; then
# --- (vii) Bing wallpaper prefetch (helper, user units, patched plugin) -----------------------
# LEAD 4's fix: the helper prefetches at login (no jitter) and daily; the Settings plugin gained a
# "Preferred market" row. Assert the helper, the three units (enabled for users) and that the
# wallpapers-bing plugin .so is the PATCHED build (its settings string is in the binary). The helper's
# `fetch --if-stale` smoke run (exit 0 or 75) is checked from the first-boot report by the gate.
echo "[verify-target] (vii) Bing wallpaper prefetch"
exists /usr/local/bin/ncz-wallpaper-bing || gate_miss wallpaper "/usr/local/bin/ncz-wallpaper-bing"
exists /usr/local/bin/singularity-wallpaper-bing || gate_miss wallpaper "/usr/local/bin/singularity-wallpaper-bing"
exists /usr/local/bin/ncz-wallpaper-ocs || gate_miss wallpaper "/usr/local/bin/ncz-wallpaper-ocs"
exists /usr/local/bin/singularity-wallpaper-ocs || gate_miss wallpaper "/usr/local/bin/singularity-wallpaper-ocs"
for u in ncz-wallpaper-bing.service ncz-wallpaper-bing.timer ncz-wallpaper-bing-daily.timer; do
    exists "/usr/lib/systemd/user/$u" || gate_miss wallpaper "/usr/lib/systemd/user/$u"
done
for t in ncz-wallpaper-bing.timer ncz-wallpaper-bing-daily.timer; do
    en=0
    for w in $(lsnames /etc/systemd/user | grep '\.wants$'); do
        lsnames "/etc/systemd/user/$w" | grep >/dev/null -x "$t" && en=1
    done
    [ "$en" = 1 ] || gate_miss wallpaper "$t is not enabled for users (no .wants symlink under /etc/systemd/user)"
done
WSO=/opt/singularity/lib/singularity/plugins/wallpapers-bing/libwallpapers-bing.so
if fetch "$WSO" "$TMP/libwallpapers-bing.so"; then
    if grep -aq 'Bing Preferred Region' "$TMP/libwallpapers-bing.so"; then
        echo "[verify-target]     wallpapers-bing plugin is the patched build (Bing Preferred Region row)"
        BING_PATCHED=1
    else
        gate_miss wallpaper "$WSO does not contain 'Bing Preferred Region' (stale, unpatched plugin build)"
    fi
else
    gate_miss wallpaper "$WSO (plugin missing)"
fi

# --- (viii) sensors plugin carries the adaptive-contrast code -----------------------------------
# 0005-sensors-adaptive-contrast.patch adds sensors/contrast.vala; its compiled symbols are in the
# plugin. A plugin without them is a stale/unpatched build.
echo "[verify-target] (viii) sensors plugin"
SSO=/opt/singularity/lib/singularity/plugins/sensors/libsensors.so
if fetch "$SSO" "$TMP/libsensors.so"; then
    if grep -aq 'sensors_contrast_ensure_contrast' "$TMP/libsensors.so"; then
        echo "[verify-target]     libsensors.so contains the adaptive-contrast code"
        SENSORS_PATCHED=1
    else
        gate_miss sensors "$SSO has no sensors_contrast_* symbols (stale, unpatched plugin build)"
    fi
else
    gate_miss sensors "$SSO (plugin missing)"
fi

# --- (ix) NCZ-OS tour slides (post-install/51-ncz-tour-slides.sh) ------------------------------
# The desktop tour (dev.sinty.tour) is data-driven: ten upstream slides in
# /opt/singularity/share/singularity/tour/ plus NCZ slides this project adds. Four
# are on every desktop (wallpapers, online wallpapers, screensavers, lock screen);
# 85-ncz-chromium-vpu.slide (the NCZ Chromium VPU slide) is arm64/Sky1 only, since
# only arm64 ships chromium-ncz-sky1. Assert the four always, require the fifth on
# arm64 and forbid it on amd64 -- so a hook that silently skipped is caught, and a
# Sky1-only slide can never leak into an amd64 image.
echo "[verify-target] (ix) NCZ tour slides"
TOURDIR=/opt/singularity/share/singularity/tour
for s in 55-ncz-wallpapers 56-ncz-online-wallpapers 65-ncz-screensavers 75-ncz-lock; do
    exists "$TOURDIR/$s.slide" || gate_miss tour-slides "$TOURDIR/$s.slide (post-install/51-ncz-tour-slides.sh)"
done
if [ "$ARCH" = arm64 ]; then
    exists "$TOURDIR/85-ncz-chromium-vpu.slide" || gate_miss tour-slides "$TOURDIR/85-ncz-chromium-vpu.slide (arm64 NCZ Chromium VPU slide; post-install/51-ncz-tour-slides.sh)"
else
    exists "$TOURDIR/85-ncz-chromium-vpu.slide" && gate_miss tour-slides "$TOURDIR/85-ncz-chromium-vpu.slide leaked onto amd64 (the NCZ Chromium VPU slide is Sky1-only)"
fi

# --- (ixa) NCZ first-login tour (post-install/51-ncz-tour-slides.sh + 20-desktop.sh) ----------
# The tour opens once from a guarded autostart entry the installer drops. Assert
# the entry + guard are present, the entry names Singularity in OnlyShowIn (the
# shipped shell's AutostartManager only launches a SYSTEM /etc/xdg/autostart
# entry that does), the guard keeps its marker under a user-writable XDG state
# dir, and the upstream unconditional switch is off (so the two never race).
echo "[verify-target] (ixa) NCZ first-login tour"
exists /usr/local/bin/ncz-first-login-tour || gate_miss first-login-tour "/usr/local/bin/ncz-first-login-tour (post-install/51-ncz-tour-slides.sh)"
if fetch /etc/xdg/autostart/ncz-first-login-tour.desktop "$TMP/tour.desktop"; then
    grep -q '^OnlyShowIn=Singularity;$' "$TMP/tour.desktop" || gate_miss first-login-tour "autostart entry lacks OnlyShowIn=Singularity (the shell would never launch it)"
    grep -q '^Exec=/usr/local/bin/ncz-first-login-tour show$' "$TMP/tour.desktop" || gate_miss first-login-tour "autostart entry Exec does not run the guard"
else
    gate_miss first-login-tour "/etc/xdg/autostart/ncz-first-login-tour.desktop (post-install/51-ncz-tour-slides.sh)"
fi
if fetch /usr/local/bin/ncz-first-login-tour "$TMP/tourguard"; then
    grep -q 'XDG_STATE_HOME' "$TMP/tourguard" || gate_miss first-login-tour "guard has no user XDG state marker path"
    grep -q '\.local/state' "$TMP/tourguard" || gate_miss first-login-tour "guard marker is not under a user-writable state dir"
else
    gate_miss first-login-tour "/usr/local/bin/ncz-first-login-tour is unreadable"
fi
if fetch /opt/singularity/share/glib-2.0/schemas/99-ncz-defaults.gschema.override "$TMP/ncz.gschema.override"; then
    grep -q '^show-tour=false$' "$TMP/ncz.gschema.override" || gate_miss first-login-tour "upstream first-run switch is not disabled (show-tour=false missing): the shell would open the tour unguarded"
fi

# --- (vi) ncz-screensavers (mandatory on desktop images; 2026-10-05) ---------
# The checks live in verify-installed-target-screensavers.sh (sourced so
# SS_STATUS / SS_PLUGIN remain in this shell for the [fact] lines below).
# Split out so this file's review hunk stays under 9000 bytes.
SS_STATUS=""; SS_PLUGIN=""
# shellcheck source=./verify-installed-target-screensavers.sh
. "$HERE_VT/verify-installed-target-screensavers.sh"
else
    echo "[verify-target] (vii)-(vi) desktop not selected: wallpaper, sensors, tour and screensaver checks do not apply"
fi

if [ "$ARCH" = arm64 ]; then
# --- (info) VA-API ---------------------------------------------------------
va=""
for d in /usr/lib/aarch64-linux-gnu/dri /usr/lib/dri; do
    va="$va $(lsnames $d | grep -E '_drv_video\.so$' | tr '\n' ' ')"
done
echo "[verify-target] (info) VA-API drivers:${va:- none}"

fi

# --- (gpu) never-software-render policy, both architectures -------------------------------------------
# A machine with a GPU must not render in software. Assert the pieces that enforce it are on the target: the shared
# hardware probe, the --require-hardware health check + its boot unit, the ncz-gpu-env refusal (no unconditional
# software branch), the labwc-session overlay patch (no software retry with a GPU), and on Sky1 the system-wide Mali
# EGL vendor (so processes without the compositor's environment do not fall back to llvmpipe).
echo "[verify-target] (gpu) never-software-render"
GPU_OK=1
exists /usr/local/bin/ncz-gpu-hw-present || { gate_miss gpu "/usr/local/bin/ncz-gpu-hw-present (98-gpu-health.sh)"; GPU_OK=0; }
if fetch /usr/bin/ncz-gpu-status "$TMP/gpustatus"; then
    grep -q -- '--require-hardware' "$TMP/gpustatus" || { gate_miss gpu "ncz-gpu-status lacks --require-hardware"; GPU_OK=0; }
else gate_miss gpu "/usr/bin/ncz-gpu-status"; GPU_OK=0; fi
exists /etc/systemd/system/multi-user.target.wants/ncz-gpu-health.service || { gate_miss gpu "ncz-gpu-health.service is not enabled"; GPU_OK=0; }
# ncz-gpu-env and the labwc session belong to the desktop layer (20-desktop.sh).
if [ "$V_DESKTOP" = 1 ]; then
if fetch /usr/local/bin/ncz-gpu-env "$TMP/gpuenv"; then
    grep -q 'NCZ_ALLOW_SOFTWARE_FALLBACK' "$TMP/gpuenv" || { gate_miss gpu "ncz-gpu-env has no software-refusal guard"; GPU_OK=0; }
else gate_miss gpu "/usr/local/bin/ncz-gpu-env"; GPU_OK=0; fi
if fetch /opt/singularity/bin/singularity-labwc-session "$TMP/labwcsession"; then
    grep -q 'hw_render_device_present' "$TMP/labwcsession" || { gate_miss gpu "singularity-labwc-session still retries with software rendering on a GPU machine (overlay patch not applied)"; GPU_OK=0; }
else gate_miss gpu "/opt/singularity/bin/singularity-labwc-session"; GPU_OK=0; fi
fi
if [ "$ARCH" = arm64 ]; then
    if exists /opt/cixgpu-compat/share/glvnd/egl_vendor.d/40_cix.json; then
        exists /etc/glvnd/egl_vendor.d/10_cix.json || { gate_miss gpu "/etc/glvnd/egl_vendor.d/10_cix.json (Mali EGL vendor not registered system-wide: any process without the compositor environment renders in llvmpipe)"; GPU_OK=0; }
    fi
else
    exists /etc/glvnd/egl_vendor.d/10_cix.json && { gate_miss gpu "Mali EGL vendor entry leaked onto amd64"; GPU_OK=0; }
fi

# --- (ssh) LAN password login stays possible (policy 2026-09-29: every host reachable by password) ------
# sshd uses the FIRST value it sees for a keyword. Rebuild the effective config from /etc/ssh/sshd_config with its
# Include lines expanded in place (drop-ins sort lexically), then require PasswordAuthentication yes. A key-only or
# keyboard-interactive-only setup would lock out `sshpass` and remote scripts.
echo "[verify-target] (ssh) sshd effective config"
SSH_EFF=""
if fetch /etc/ssh/sshd_config "$TMP/sshd_config"; then
    while IFS= read -r _l; do
        case "$_l" in
            [Ii]nclude*sshd_config.d*)
                for _n in $(lsnames /etc/ssh/sshd_config.d | grep '\.conf$' | LC_ALL=C sort); do
                    fetch "/etc/ssh/sshd_config.d/$_n" "$TMP/sshd_dropin" && SSH_EFF="$SSH_EFF
$(cat "$TMP/sshd_dropin")"
                done ;;
            *) SSH_EFF="$SSH_EFF
$_l" ;;
        esac
    done < "$TMP/sshd_config"
    _pa="$(printf '%s\n' "$SSH_EFF" | awk 'tolower($1)=="passwordauthentication" {print tolower($2); exit}')"
    _ki="$(printf '%s\n' "$SSH_EFF" | awk 'tolower($1)=="kbdinteractiveauthentication" {print tolower($2); exit}')"
    case "$_pa" in
        yes) echo "[verify-target]     PasswordAuthentication yes (kbd-interactive: ${_ki:-default})"; SSH_PW_OK=1 ;;
        "")  gate_miss ssh "sshd sets no PasswordAuthentication and the Debian default is not asserted; set it to yes (35-ssh.sh)"; SSH_PW_OK=0 ;;
        *)   gate_miss ssh "effective PasswordAuthentication is '$_pa': LAN tooling needs password login (sshpass)"; SSH_PW_OK=0 ;;
    esac
else
    gate_miss ssh "/etc/ssh/sshd_config"; SSH_PW_OK=0
fi

echo "[fact] arch=$ARCH"
echo "[fact] gpu_policy_ok=${GPU_OK:-0}"
echo "[fact] ssh_password_ok=${SSH_PW_OK:-0}"
echo "[fact] hostname_format_ok=$([ -n "${HN:-}" ] && printf '%s' "$HN" | grep >/dev/null -E '^ncz-[a-z]{1,8}-[0-9]{4}$' && echo 1 || echo 0)"
echo "[fact] sudo_ok=$([ -n "${SUDO_MEMBERS:-}" ] && echo 1 || echo 0)"
echo "[fact] screensavers_version=${SS_STATUS:-none}"
echo "[fact] screensaver_plugin_version=${SS_PLUGIN:-none}"
# ncz-screensavers-plugin is a separate package (pinned deb on the install
# medium); the engine deb ships no plugin files.
# Report the plugin package's version when it is installed, "none" otherwise.
# Emitted as a fact either way because build/verify-dual-arch-parity.sh
# compares this line across arches.
echo "[fact] bing_plugin_patched=${BING_PATCHED:-0}"
echo "[fact] sensors_plugin_patched=${SENSORS_PATCHED:-0}"
if [ "$FAIL" -ne 0 ]; then
    echo "GATE: $ARCH installed-target check FAILED (see GATE: lines above)" >&2
    exit 1
fi
echo "[verify-target] OK: $ARCH installed-target artifacts present"
exit 0
