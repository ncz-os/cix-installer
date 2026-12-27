#!/bin/bash
# refresh-substrate.sh -- fetch the NEWEST Debian testing netinst for an arch,
# verify it (SHA256SUMS + the GPG signature of SHA256SUMS.sign against the
# committed Debian CD signing key), cache it in the substrate cache (keeping the last two),
# and (re)write manifests/base.pin: the substrate sha256 + archive date AND the
# snapshot.debian.org timestamp DERIVED from it by measurement.
#
# The three-origin policy is preserved: the substrate and the snapshot are the
# SAME Debian archive state, so the substrate's content is authorized by the
# pinned snapshot.  There is deliberately NO fourth origin.
#
# Usage: build/refresh-substrate.sh --arch amd64|arm64 [--iso FILE] [--no-fetch]
#        build/refresh-substrate.sh --sync-only
#   --sync-only  do NOT fetch, measure or verify anything: re-derive the files
#                that DEPEND on the pin that is already in manifests/base.pin
#                (release.conf snapshot, forky-snapshot.tsv trust digests,
#                determinism.pin) and exit.  This is the committed-pin half of a
#                re-pin, which build/repin.sh runs in its scratch tree
#                (docs/BUILD-STABILITY.md M2).  It never fetches, so it is safe
#                to run offline and it cannot move the pin by itself.
# Exit: 0 ok; 2 usage/fetch/signature error (fails closed); 3 the derived
#       snapshot authorizes <99% of the substrate (the netinst is stale -- a
#       newer weekly is needed; the missing identities are printed).
set -uo pipefail
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

ARCH=""; ISO=""; FETCH=1; SYNC_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) ARCH="${2:-}"; shift 2 ;;
    --iso) ISO="${2:-}"; shift 2 ;;
    --no-fetch) FETCH=0; shift ;;
    --sync-only) SYNC_ONLY=1; shift ;;
    -h|--help) sed -n '2,/^set -/p' "$0" | sed '$d'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
if [ "$SYNC_ONLY" = 1 ]; then
  [ -z "$ARCH" ] && [ -z "$ISO" ] && [ "$FETCH" = 1 ] \
    || { echo "usage: $0 --sync-only (it takes no --arch/--iso/--no-fetch: it re-derives from the pin already in manifests/base.pin)" >&2; exit 2; }
else
  case "$ARCH" in amd64|arm64) ;; *) echo "usage: $0 --arch amd64|arm64 [--iso FILE]" >&2; exit 2 ;; esac
fi

# The reviewed Debian CD signing key.  Committed; the fingerprint is asserted.
CD_KEY="$ROOT/manifests/keys/debian-testing-cd-signing.gpg"
CD_KEY_FPR="F41D30342F3546695F65C66942468F4009EA8AC3"
MAX_AGE_DAYS="${NCZ_SUBSTRATE_MAX_AGE_DAYS:-8}"
# Substrate channel.  "weekly" is the default.  "daily" is an explicit opt-in for
# a day on which testing has moved past the last weekly: same signing key, same
# signature check, same coverage floor.  Daily images rotate away, so keep the
# cached ISO.
CHANNEL="${NCZ_SUBSTRATE_CHANNEL:-weekly}"
case "$CHANNEL" in
  weekly) BASE_URL="https://cdimage.debian.org/cdimage/weekly-builds/$ARCH/iso-cd" ;;
  daily) BASE_URL="https://cdimage.debian.org/cdimage/daily-builds/daily/arch-latest/$ARCH/iso-cd" ;;
  *) echo "refresh-substrate: ERROR: NCZ_SUBSTRATE_CHANNEL must be weekly or daily" >&2; exit 2 ;;
esac
ISO_NAME="debian-testing-$ARCH-netinst.iso"
# Substrate cache: NCZ_SUBSTRATE_CACHE_DIR, else the first entry of
# NCZ_SUBSTRATE_CACHE_DIRS / ~/.config/ncz/substrate-cache-dir (build/lib/ncz-site.sh).
. "$ROOT/build/lib/ncz-site.sh"
CACHE_DIR="${NCZ_SUBSTRATE_CACHE_DIR:-}"
[ -n "$CACHE_DIR" ] || { _cd="$(ncz_site_value NCZ_SUBSTRATE_CACHE_DIRS substrate-cache-dir)"; CACHE_DIR="${_cd%% *}"; }

die() { echo "refresh-substrate: ERROR: $*" >&2; exit 2; }
need() { command -v "$1" >/dev/null 2>&1 || die "required tool missing: $1"; }
for t in sha256sum python3 sort; do need "$t"; done
if [ "$SYNC_ONLY" = 0 ]; then
  for t in curl gpgv xorriso; do need "$t"; done
  [ -s "$CD_KEY" ] || die "committed Debian CD signing key missing: $CD_KEY"
  fpr="$(gpg --with-colons --import-options show-only --import "$CD_KEY" 2>/dev/null \
          | awk -F: '/^fpr/{print $10; exit}')"
  [ "$fpr" = "$CD_KEY_FPR" ] || die "committed CD key fingerprint '$fpr' != reviewed '$CD_KEY_FPR'"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ncz-substrate.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

rc=0; pin_snap=""
if [ "$SYNC_ONLY" = 0 ]; then
  # --- 1. fetch + verify SHA256SUMS and its signature -------------------------
  curl -fsSL "$BASE_URL/SHA256SUMS" -o "$WORK/SHA256SUMS" || die "fetch SHA256SUMS failed"
  curl -fsSL "$BASE_URL/SHA256SUMS.sign" -o "$WORK/SHA256SUMS.sign" || die "fetch SHA256SUMS.sign failed"
  gpgv --keyring "$CD_KEY" "$WORK/SHA256SUMS.sign" "$WORK/SHA256SUMS" >/dev/null 2>&1 \
    || die "SHA256SUMS.sign does not verify against the committed Debian CD key"
  want_sha="$(awk -v n="$ISO_NAME" '$2==n{print $1}' "$WORK/SHA256SUMS")"
  [ -n "$want_sha" ] || die "SHA256SUMS does not list $ISO_NAME"

  # --- 2. obtain the ISO and verify it ----------------------------------------
  if [ -z "$ISO" ] && [ "$FETCH" = 1 ]; then
    ISO="$WORK/$ISO_NAME"
    echo "[substrate] fetching $BASE_URL/$ISO_NAME"
    curl -fsSL "$BASE_URL/$ISO_NAME" -o "$ISO" || die "ISO download failed"
  fi
  [ -n "$ISO" ] && [ -f "$ISO" ] || die "no ISO given and --no-fetch set"
  have_sha="$(sha256sum "$ISO" | awk '{print $1}')"
  [ "$have_sha" = "$want_sha" ] || die "ISO sha256 $have_sha != signed $want_sha (rotated/corrupt)"

  # --- 3. derive base.pin (substrate -> snapshot by measurement) --------------
  echo "[substrate] deriving base.pin for $ARCH from $(basename "$ISO")"
  python3 -I -u "$HERE/derive-base-pin.py" --arch "$ARCH" --iso "$ISO" \
    --scratch "$WORK/scratch" --min-coverage "${NCZ_SUBSTRATE_MIN_COVERAGE:-99}"
  rc=$?

  # --- 4. cache the verified ISO in the substrate cache (keep the last two per arch)
  if [ -n "$CACHE_DIR" ] && [ -d "$CACHE_DIR" ] && [ -w "$CACHE_DIR" ]; then
    short="${have_sha:0:8}"
    date_tag="$(date -u +%Y%m%d)"
    dest="$CACHE_DIR/${ISO_NAME%.iso}-${date_tag}-${short}.iso"
    if [ ! -f "$dest" ]; then cp -f "$ISO" "$dest"; echo "[substrate] cached $dest"; fi
    # keep the newest two for this arch
    ls -1t "$CACHE_DIR/${ISO_NAME%.iso}-"*.iso 2>/dev/null | tail -n +3 | while read -r old; do
      echo "[substrate] pruning old cache $old"; rm -f "$old"
    done
  elif [ "$FETCH" = 1 ]; then
    echo "[substrate] WARN: cache dir $CACHE_DIR not writable; ISO not cached" >&2
  fi

fi
# --- 4b. sync the pin into release.conf AND the multi-suite trust digests ---
# The snapshot is DERIVED from the substrate, and the substrate's d-i udebs are
# built from the same snapshot's development suite (sid).  So a successful
# refresh must move release.conf's snapshot AND record BOTH suites' signed
# InRelease digests in manifests/forky-snapshot.tsv, in lockstep -- otherwise the
# build fails closed in check-substrate-pin.sh / the provenance gate.  Never runs
# when the measurement failed (rc != 0): a substrate the snapshot cannot
# authorize must not be pinned.
if [ "$SYNC_ONLY" = 1 ]; then
  # The pin is already committed: derive it from base.pin, and require the two
  # arch rows to agree (a half pin cannot be synced into a coherent release.conf).
  # Every arch row must be present: a base.pin carrying only one arch is a half
  # pin, and syncing it would derive a coherent-looking release.conf from it.
  for a in amd64 arm64; do
    awk -F'\t' -v a="$a" '!/^#/ && $1==a{found=1} END{exit !found}' \
      "$ROOT/manifests/base.pin" 2>/dev/null \
      || die "--sync-only: manifests/base.pin has no $a row (half pin); re-pin (build/repin.sh) first"
  done
  pin_snap="$(awk -F'\t' '!/^#/{print $4}' "$ROOT/manifests/base.pin" 2>/dev/null | sort -u)"
  case "$pin_snap" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) ;;
    "") die "--sync-only: manifests/base.pin has no snapshot column" ;;
    *) die "--sync-only: manifests/base.pin snapshot '$(echo "$pin_snap" | tr '\n' ' ')' is not a YYYYMMDDTHHMMSSZ stamp (or the rows disagree on it); re-pin (build/repin.sh) first" ;;
  esac
  echo "[substrate] --sync-only: re-deriving the pin-dependent files from $pin_snap (no fetch, no measurement)"
fi
if [ "$rc" = 0 ]; then
  if [ "$SYNC_ONLY" = 0 ]; then
    pin_snap="$(awk -F'\t' -v a="$ARCH" '$1==a{print $4}' "$ROOT/manifests/base.pin" 2>/dev/null)"
    # Fail closed rather than silently skip the digest step: without a stamp
    # there is nothing to pin, and a release must not proceed half-pinned.
    [ -n "$pin_snap" ] \
      || die "manifests/base.pin has no snapshot for $ARCH; re-pin (build/repin.sh) first"
  fi
  if [ -n "$pin_snap" ]; then
    # Validate the snapshot stamp on EVERY path, not just --sync-only: it is
    # interpolated into a command below, so a base.pin carrying shell
    # metacharacters must fail closed here rather than reach an eval.
    case "$pin_snap" in
      [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z) ;;
      *) die "manifests/base.pin snapshot '$pin_snap' is not a YYYYMMDDTHHMMSSZ stamp; re-pin (build/repin.sh) first" ;;
    esac
    if grep -q '^NCZ_BASE_MIRROR_SNAPSHOT=' "$ROOT/release.conf"; then
      sed -i.ncz "s|^NCZ_BASE_MIRROR_SNAPSHOT=.*|NCZ_BASE_MIRROR_SNAPSHOT=\"$pin_snap\"|" "$ROOT/release.conf"
      rm -f "$ROOT/release.conf.ncz"
      echo "[substrate] release.conf NCZ_BASE_MIRROR_SNAPSHOT -> $pin_snap"
    fi
    echo "[substrate] recording signed InRelease digests for the pinned snapshot $pin_snap"
    # NCZ_SUITE_DIGESTS_CMD exists so the shell tests can substitute a fixture
    # for the signed fetch.  It is honoured ONLY when the test suite explicitly
    # opts in with NCZ_ALLOW_SUITE_DIGESTS_CMD=1: an inherited variable alone
    # must never be able to replace gpgv verification in a real run, which
    # would break the fails-closed guarantee.
    if [ -n "${NCZ_SUITE_DIGESTS_CMD:-}" ]; then
      [ "${NCZ_ALLOW_SUITE_DIGESTS_CMD:-0}" = 1 ] \
        || die "NCZ_SUITE_DIGESTS_CMD is set but NCZ_ALLOW_SUITE_DIGESTS_CMD=1 is not; refusing to skip signed-suite verification"
      # Run it through `bash -c` with the snapshot as a POSITIONAL argument
      # ("$1"), never interpolated into the command string: the stamp cannot be
      # re-parsed as shell no matter what it contains.
      ( cd "$ROOT" && NCZ_PIN_SNAPSHOT="$pin_snap" \
          bash -c "$NCZ_SUITE_DIGESTS_CMD"' --snapshot "$1"' _ "$pin_snap" ) \
        || { echo "refresh-substrate: ERROR: could not record the snapshot's suite digests" >&2; exit 2; }
    else
      python3 -I "$HERE/pin-snapshot-suites.py" --snapshot "$pin_snap" \
        || { echo "refresh-substrate: ERROR: could not record the snapshot's suite digests" >&2; exit 2; }
    fi
  fi
  # The local determinism aggregate (manifests/determinism.pin) records the
  # substrate sha per arch, so it must be regenerated in lockstep with base.pin.
  # `make gen-base-pin` is safe here: it reads the sha from Makefile
  # print-substrate-sha, which reads the base.pin we just wrote.
  if [ -x "$HERE/gen-base-pin.sh" ]; then
    echo "[substrate] regenerating manifests/determinism.pin (substrate sha changed)"
    bash "$HERE/gen-base-pin.sh" || \
      echo "[substrate] WARN: gen-base-pin.sh failed; determinism.pin may be stale" >&2
  fi
fi

# --- 5. staleness gate ------------------------------------------------------
sub_date="$(awk -F'\t' -v a="$ARCH" '$1==a{print $3}' "$ROOT/manifests/base.pin" 2>/dev/null)"
if [ -n "$sub_date" ]; then
  sub_epoch="$(date -u -d "$sub_date" +%s 2>/dev/null || echo 0)"
  now="$(date -u +%s)"
  if [ "$sub_epoch" -gt 0 ]; then
    age_days=$(( (now - sub_epoch) / 86400 ))
    echo "[substrate] substrate archive date $sub_date = ${age_days}d old (max ${MAX_AGE_DAYS}d)"
    if [ "$age_days" -gt "$MAX_AGE_DAYS" ]; then
      echo "refresh-substrate: ERROR: substrate is ${age_days}d old (> ${MAX_AGE_DAYS}d); refresh required" >&2
      exit 3
    fi
  fi
fi
exit "$rc"
