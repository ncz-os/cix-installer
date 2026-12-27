#!/bin/bash
# ncz-reprepro-publish.sh — restricted-command target for the buildkite-agent
# SSH deploy key. Reads a single .deb on stdin, includes it into the
# NCZ-OS reprepro repo (~/ncz-apt-repo, codename "any"), then dual-publishes
# it to BOTH apt-hosting backends:
#   1. Buildkite Packages (org=ncz-os, registry=ncz) — PRIMARY as of
#      2026-07-26 (reverses the 2026-07-06 R2 migration
#      now that the org has full OSS/open-source Buildkite privileges —
#      verified empirically same day that anonymous apt-style access
#      (InRelease/Release/Packages + an actual .deb blob) all work with no
#      "Resource limit reached" wall, which is what forced the original
#      move off Buildkite). Published via the Packages API
#      (`POST /v2/packages/organizations/{org}/registries/{registry}/packages`,
#      multipart `file=`) — Buildkite Packages is a managed registry, not a
#      flat-file tree reprepro can write to directly, and it signs releases
#      with ITS OWN auto-generated GPG key (not our `E45A5E1E593D4144`), so
#      clients need `post-install/buildkite-ncz-apt-keyring.asc` to trust it,
#      not the NCZ-OS reprepro keyring.
#   2. Cloudflare R2 bucket `ncz-apt` — SECONDARY/backup (was primary
#      2026-07-06 through 2026-07-25; kept as the fallback source so a
#      Buildkite outage doesn't repeat the original no-fallback install
#      failure that motivated the R2 migration in the first place). Via the
#      Cloudflare R2 object API (bearer-token auth — we hold a Cloudflare
#      API token here, not an S3 access-key/secret pair, so this uses
#      `PUT /accounts/{id}/r2/buckets/{bucket}/objects/{key}`, not the
#      S3-compatible endpoint).
#
# Invoked ONLY via the forced `command=` in ~/.ssh/authorized_keys for the
# buildkite agent deploy key added 2026-07-26 (singularity-desktop
# .deb packaging pipeline). No shell access, no args — everything comes from
# stdin (the .deb) and this script's own config.
#
# Exit: 0 only when BOTH indexes serve this exact deb (name, version, arch,
# sha256); 2 one backend only; 3 neither; 4 policy refusal; 5 the pool path
# does not resolve to the piped deb (nothing uploaded); 6 the R2 index export
# does not carry the deb.  build/test-reprepro-publish-pool-arch.sh covers it.
set -euo pipefail

REPO="${NCZ_APT_REPO_DIR:-$HOME/ncz-apt-repo}"
ENVFILE="${NCZ_R2_PUBLISH_ENV:-$HOME/.config/ncz-r2-publish.env}"
# Set from the .deb itself below (once TMPDEB exists). The old default was a
# hardcoded "ncz-singularity-desktop": piping ANY other package in still ran
# includedeb correctly, then resolved the pool path of singularity-desktop and
# published THAT to Buildkite and R2 -- so the requested package never reached
# either backend, and Buildkite returned 409 on the duplicate, aborting the
# script before R2. Measured 2026-08-10 while publishing ncz-npu-embed.
PKG_NAME="${NCZ_PUBLISH_PKG_NAME:-}"

[ -r "$ENVFILE" ] || { echo "FATAL: missing $ENVFILE" >&2; exit 1; }
# shellcheck disable=SC1090
. "$ENVFILE"
: "${R2_ACCOUNT_ID:?}" "${R2_BUCKET:?}" "${R2_TOKEN:?}"
: "${BUILDKITE_TOKEN:?}" "${BUILDKITE_ORG:?}" "${BUILDKITE_PKG_REGISTRY:?}"

# NOTE: NOT /tmp — the publishing host's /tmp is a tmpfs that is routinely full (observed
# 31G/31G used 2026-07-26, unrelated batch jobs). Use a scratch dir on the
# real (501G-avail) root filesystem instead.
SCRATCH="${NCZ_PUBLISH_SCRATCH:-$HOME/.cache/ncz-publish-tmp}"
mkdir -p "$SCRATCH"
export TMPDIR="$SCRATCH"   # dpkg-deb/reprepro/tar all extract via $TMPDIR --
                           # the host's system /tmp is a tmpfs observed full
                           # (31G/31G, unrelated batch jobs), so redirect
                           # every tool that defaults to /tmp here instead.
TMPDEB="$(mktemp "$SCRATCH/ncz-publish-XXXXXX.deb")"
trap 'rm -f "$TMPDEB"' EXIT
cat > "$TMPDEB"
[ -s "$TMPDEB" ] || { echo "FATAL: empty stdin — expected a .deb" >&2; exit 1; }
dpkg-deb --info "$TMPDEB" >/dev/null 2>&1 || { echo "FATAL: not a valid .deb" >&2; exit 1; }

# Derive the package name from the artifact, never from a default.
PKG_NAME="${PKG_NAME:-$(dpkg-deb -f "$TMPDEB" Package)}"
[ -n "$PKG_NAME" ] || { echo "FATAL: could not read Package field from the .deb" >&2; exit 1; }
[ "$PKG_NAME" = "$(dpkg-deb -f "$TMPDEB" Package)" ] \
    || { echo "FATAL: NCZ_PUBLISH_PKG_NAME=$PKG_NAME is not the .deb's Package ($(dpkg-deb -f "$TMPDEB" Package))" >&2; exit 5; }

# --- policy-begin (r201 apt separation; extracted by build/test-ncz-repo-policy.sh) ---
# Fail closed BEFORE anything is included or uploaded:
#   1. a Debian-named package may enter the NCZ suite only if it is a reviewed
#      override (ncz_apt_debian_overrides) for this architecture. This is what
#      stops another fonts-liberation 1:2.1.5-3build1 leaking in.
#   2. a version that is already published may not be republished with
#      different content: rebuilt packages must bump their version, otherwise
#      installed systems show "1.0 -> 1.0" for ever.
# The two libraries are copies of post-install/lib/apt-separation.sh and
# build/lib/deb-version-gate.sh from cix-installer; deploy them with this
# script into $NCZ_POLICY_DIR (default ~/ncz-policy) --
NCZ_POLICY_DIR="${NCZ_POLICY_DIR:-${HOME:?HOME is unset: set NCZ_POLICY_DIR}/ncz-policy}"
ncz_publish_policy() {  # deb
    local deb="$1" name arch cls
    for _f in apt-separation.sh deb-version-gate.sh; do
        [ -r "$NCZ_POLICY_DIR/$_f" ] || { echo "FATAL: policy library $NCZ_POLICY_DIR/$_f missing; refusing to publish without the NCZ/Debian separation gate" >&2; return 1; }
        # shellcheck disable=SC1090
        . "$NCZ_POLICY_DIR/$_f"
    done
    name="$(dpkg-deb -f "$deb" Package)"; arch="$(dpkg-deb -f "$deb" Architecture)"
    cls="$(ncz_apt_name_class "$name")"
    case "$cls" in
        namespace) ;;
        override)
            ncz_apt_override_arch_ok "$name" "$arch" \
                || { echo "FATAL: $name is an allowlisted Debian-name override but not for architecture $arch" >&2; return 1; } ;;
        debian-named)
            ncz_deb_transition_ok "$name" "$(dpkg-deb -f "$deb" Version)" "$arch" \
                || { echo "FATAL: refusing to publish '$name' ($cls): a Debian-named package may enter the NCZ suite only if listed in ncz_apt_debian_overrides (post-install/lib/apt-separation.sh) or, for one exact version, in ncz_deb_transition_ok (build/lib/deb-version-gate.sh)" >&2; return 1; } ;;
        *)  echo "FATAL: refusing to publish '$name' ($cls): a Debian-named package may enter the NCZ suite only if listed in ncz_apt_debian_overrides (post-install/lib/apt-separation.sh)" >&2
            return 1 ;;
    esac
    # ncz-apt-policy carries the pin: it must be built from exactly the library deployed here.
    if [ "$name" = ncz-apt-policy ]; then
        ncz_policy_deb_lib_check "$deb" "$NCZ_POLICY_DIR/apt-separation.sh" || return 1
    fi
    NCZ_VERSION_GATE_STRICT=1 ncz_deb_version_gate "$deb" || return 1
}
# --- policy-end ---
ncz_publish_policy "$TMPDEB" || exit 4

echo "== reprepro includedeb: $(dpkg-deb -f "$TMPDEB" Package)_$(dpkg-deb -f "$TMPDEB" Version) =="
reprepro -b "$REPO" includedeb any "$TMPDEB"

# Resolve the exact pool path reprepro just assigned THIS deb (so we only
# upload the ONE new .deb, not the whole pool).
#
# The lookup is keyed on the deb's own Architecture and Version, never on the
# package name alone: `list any NAME` returns one row per architecture, and
# with an arm64 1.2 next to an older Architecture:all 1.1 on amd64 the last row
# was the OLD file -- that file was then posted to Buildkite (409) and R2, and
# the new arm64 .deb reached neither backend while the script reported success.
DEB_ARCH="$(dpkg-deb -f "$TMPDEB" Architecture)"
DEB_VERSION="$(dpkg-deb -f "$TMPDEB" Version)"
DEB_SHA256="$(sha256sum "$TMPDEB" | awk '{print $1}')"
[ -n "$DEB_ARCH" ] && [ -n "$DEB_VERSION" ] || { echo "FATAL: could not read Architecture/Version from the .deb" >&2; exit 5; }
POOL_CANDIDATES="$(reprepro -b "$REPO" --list-format '${$architecture}\t${version}\t${Filename}\n' list any "$PKG_NAME" \
    | awk -F'\t' -v a="$DEB_ARCH" -v v="$DEB_VERSION" '$2 == v && ($1 == a || a == "all") { print $3 }' | sort -u)"
case "$(printf '%s\n' "$POOL_CANDIDATES" | grep -c .)" in
    1) POOL_REL="$POOL_CANDIDATES" ;;
    0) echo "FATAL: reprepro lists no $PKG_NAME $DEB_VERSION ($DEB_ARCH) after includedeb" >&2; exit 5 ;;
    *) echo "FATAL: ambiguous pool path for $PKG_NAME $DEB_VERSION ($DEB_ARCH): $(printf '%s ' "$POOL_CANDIDATES" | tr '\n' ' ')" >&2; exit 5 ;;
esac
# The pool file must be exactly the deb that was piped in.
cmp -s "$TMPDEB" "$REPO/$POOL_REL" \
    || { echo "FATAL: pool file $POOL_REL is not the .deb just received ($PKG_NAME $DEB_VERSION $DEB_ARCH); refusing to upload" >&2; exit 5; }
echo "== pool path ($DEB_ARCH): $POOL_REL (sha256 $DEB_SHA256) =="

R2_SKIPPED=""

r2_put() {
    local rel="$1" local_path="$2" code
    # This endpoint is a SINGLE-PUT upload with a ~300 MB ceiling: the 378 MB
    # ncz-model-nomic-embed_1.5.0 was rejected with HTTP 413 on 2026-08-10.
    # Say so loudly and record it rather than letting a silent 413 imply the
    # backup exists -- an R2 fallback nobody knows is missing is worse than no
    # fallback. Large objects need a multipart upload, which this script does
    # not implement yet.
    code=$(curl -sS -o /dev/null -w '%{http_code}' -X PUT \
        -H "Authorization: Bearer $R2_TOKEN" \
        -H "Content-Type: application/octet-stream" \
        --data-binary "@$local_path" \
        "https://api.cloudflare.com/client/v4/accounts/$R2_ACCOUNT_ID/r2/buckets/$R2_BUCKET/objects/$rel")
    case "$code" in
        2??) echo "  -> R2 published: $rel" ;;
        413)
            echo "  -> R2 SKIPPED (HTTP 413, too large for single-PUT): $rel" >&2
            echo "     Buildkite (primary) still serves it; the R2 backup does NOT have this object." >&2
            R2_SKIPPED="${R2_SKIPPED}${rel} "
            ;;
        *)   echo "  -> R2 FAILED (HTTP $code): $rel" >&2; return 1 ;;
    esac
}

bk_put() {
    local local_path="$1"
    # A previous comment here claimed Buildkite "will happily accept a re-upload
    # of an already-present (package,version)". MEASURED 2026-08-10: it does
    # NOT -- it returns HTTP 409, and with `curl -f` that aborted the whole
    # script before the R2 publish below, leaving a half-published release.
    #
    # Neither 201 nor 409 is trusted: both are accepted only after the apt index
    # serves THIS deb (name, version, architecture AND sha256). A bare 409 once
    # reported a publish that never happened (a 378 MB upload, 2026-08-10), and a
    # name+version match is not enough either: an older same-name file posted by
    # mistake answers 409 for ITS version while the new deb is missing.
    local code
    code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST \
        -H "Authorization: Bearer $BUILDKITE_TOKEN" \
        -F "file=@$local_path" \
        "https://api.buildkite.com/v2/packages/organizations/$BUILDKITE_ORG/registries/$BUILDKITE_PKG_REGISTRY/packages")
    case "$code" in
        2??|409) ;;
        *)   echo "  -> Buildkite Packages FAILED (HTTP $code): $(basename "$local_path")" >&2; return 1 ;;
    esac
    if bk_has "$PKG_NAME" "$DEB_VERSION" "$DEB_ARCH" "$DEB_SHA256"; then
        echo "  -> Buildkite Packages published (HTTP $code, index verified): $PKG_NAME $DEB_VERSION $DEB_ARCH sha256 $DEB_SHA256"
    else
        echo "  -> Buildkite Packages FAILED: HTTP $code, but the index does not serve $PKG_NAME $DEB_VERSION ($DEB_ARCH) with sha256 $DEB_SHA256" >&2
        return 1
    fi
}

# index_has FILE NAME VERSION ARCH SHA256 -> 0 when a stanza matches all four
# (an Architecture: all stanza satisfies any architecture).
index_has() {
    awk -v n="$2" -v v="$3" -v a="$4" -v s="$5" '
        function check() { if (p == n && ver == v && (ar == a || ar == "all") && sha == s) found = 1 }
        /^$/ { check(); p = ver = ar = sha = ""; next }
        $1 == "Package:" { p = $2 } $1 == "Version:" { ver = $2 }
        $1 == "Architecture:" { ar = $2 } $1 == "SHA256:" { sha = $2 }
        END { check(); exit(found ? 0 : 1) }' "$1"
}

# Index architectures a deb lands in: its own, or every published one for "all".
index_arches() { if [ "$1" = all ]; then echo "amd64 arm64"; else echo "$1"; fi; }

# Is this exact deb actually served to clients? Check the APT INDEX, not the
# REST packages listing.
#
# MEASURED 2026-08-10: the REST endpoint
# /v2/packages/organizations/<org>/registries/<reg>/packages caps at 50 items
# and does NOT paginate -- ?page=2 and ?page=3 return the SAME 50 rows. Using
# it to verify a publish produced FALSE NEGATIVES: ncz-model-nomic-embed 1.5.0
# and linux-image-cixmini-lts 7.2.0-rc7-sky1-ncz+r210 were both reported
# "not in the registry" while the apt index served them correctly.
#
# The index below is exactly what an apt client resolves against, so it is the
# only honest definition of "published". Buildkite regenerates it a few seconds
# after an upload, so a miss is retried (NCZ_PUBLISH_VERIFY_TRIES x
# NCZ_PUBLISH_VERIFY_SLEEP seconds) before it counts as a failure.
bk_has() {
    local name="$1" version="$2" arch="$3" sha="$4"
    # The index is fetched to a file rather than piped into awk.
    #
    # awk used to `exit` as soon as it matched, which closes the pipe under
    # curl's feet: curl then dies with "(23) Failure writing output to
    # destination", and because this script runs with pipefail that non-zero
    # poisons the pipeline -- so a package that IS present reports as absent.
    local idx a try ok tries="${NCZ_PUBLISH_VERIFY_TRIES:-18}" pause="${NCZ_PUBLISH_VERIFY_SLEEP:-10}"
    idx="$(mktemp)"
    for try in $(seq 1 "$tries"); do
        ok=1
        for a in $(index_arches "$arch"); do
            if ! curl -fsSL -m 120 -o "$idx" \
                "https://packages.buildkite.com/$BUILDKITE_ORG/$BUILDKITE_PKG_REGISTRY/any/dists/any/main/binary-$a/Packages?try=$try"; then
                echo "  -> Buildkite index binary-$a unreachable (try $try/$tries)" >&2; ok=0; break
            fi
            index_has "$idx" "$name" "$version" "$a" "$sha" || { ok=0; break; }
        done
        [ "$ok" = 1 ] && break
        [ "$try" -lt "$tries" ] && sleep "$pause"
    done
    rm -f "$idx"
    [ "$ok" = 1 ]
}

echo "== publishing to Buildkite Packages (PRIMARY, org=$BUILDKITE_ORG registry=$BUILDKITE_PKG_REGISTRY) =="
# bk_put's exit status USED TO BE DISCARDED here. It returns 1 on a genuine
# failure, but nothing checked it, so the script carried on and printed
# "live on Buildkite Packages (primary)" for a package Buildkite had rejected.
# A publish tool that reports success for work it did not do is worse than no
# tool. Record it and let the final message tell the truth.
BK_OK=1
if ! bk_put "$REPO/$POOL_REL"; then
    BK_OK=0
fi

echo "== publishing to R2 (SECONDARY/backup, bucket=$R2_BUCKET) =="
r2_put "$POOL_REL" "$REPO/$POOL_REL"
for f in dists/any/Release dists/any/InRelease dists/any/Release.gpg \
         dists/any/main/binary-arm64/Packages dists/any/main/binary-arm64/Packages.gz \
         dists/any/main/binary-amd64/Packages dists/any/main/binary-amd64/Packages.gz \
         dists/any/main/source/Sources.gz dists/any/main/source/Release; do
    [ -f "$REPO/$f" ] && r2_put "$f" "$REPO/$f"
done

# The R2 copy is the reprepro export uploaded above: it must list THIS deb for
# every index architecture it belongs to, or the backup serves something else.
R2_OK=1
for _a in $(index_arches "$DEB_ARCH"); do
    if ! index_has "$REPO/dists/any/main/binary-$_a/Packages" "$PKG_NAME" "$DEB_VERSION" "$_a" "$DEB_SHA256"; then
        echo "  -> R2 index binary-$_a does NOT list $PKG_NAME $DEB_VERSION ($DEB_ARCH) with sha256 $DEB_SHA256" >&2
        R2_OK=0
    fi
done

if [ "$R2_OK" = 0 ]; then
    echo "== FAILED: the R2 index does not carry $PKG_NAME $DEB_VERSION ($DEB_ARCH) as just built ==" >&2
    exit 6
fi
if [ -n "$R2_SKIPPED" ] && [ "$BK_OK" = 0 ]; then
    echo "== FAILED: $POOL_REL published to NEITHER backend ==" >&2
    echo "   Buildkite rejected it and the R2 backup is incomplete: $R2_SKIPPED" >&2
    exit 3
fi
if [ -n "$R2_SKIPPED" ]; then
    echo "== done WITH GAPS: $POOL_REL live on Buildkite Packages (primary) ONLY ==" >&2
    echo "   not in the R2 backup: $R2_SKIPPED" >&2
    exit 2
fi
if [ "$BK_OK" = 0 ]; then
    echo "== FAILED: Buildkite Packages (PRIMARY) does not serve $PKG_NAME $DEB_VERSION ($DEB_ARCH) sha256 $DEB_SHA256 ==" >&2
    echo "   only the R2 backup has it: ${R2_PUBLIC_BASE:-<unset>}/$POOL_REL" >&2
    echo "   apt clients that resolve via Buildkite will not see this version." >&2
    exit 2
fi
echo "== done: $PKG_NAME $DEB_VERSION ($DEB_ARCH) sha256 $DEB_SHA256 verified in the Buildkite Packages index (primary) and the R2 index (backup): $POOL_REL =="
