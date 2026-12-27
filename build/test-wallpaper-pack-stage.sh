#!/bin/bash
# test-wallpaper-pack-stage.sh -- the layer build stages each Artist Pack at the
# version the ledger lists for it.
#
# WHY (seen 2026-12-22, pack 1.3): build/build-squashfs-layers.sh accepted any
# ncz-wallpapers-PACK_*.deb already in assets/wallpaper-debs. A clone that had
# built cygnus-2610 1.2 kept that deb after the pack moved to 1.3 with a new
# default image, so the next image would have carried the old pack and
# post-install/45-wallpaper-rotator.sh would have stopped the layer build on the
# missing default. A pack that was built in the tree also took the builder's
# default version, which only one pack's ledger row has to match.
#
# The two functions are read out of build-squashfs-layers.sh and run against a
# scratch tree with a stand-in builder; nothing here builds a real pack.
# Usage: bash build/test-wallpaper-pack-stage.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
T="$(mktemp -d "${TMPDIR:-/var/tmp}/wpstage.XXXXXX")"; trap 'rm -rf "$T"' EXIT

SRC="$REPO/build/build-squashfs-layers.sh"
FUNCS="$(sed -n -e '/^wallpaper_pack_want(){$/,/^}$/p' -e '/^wallpaper_pack_stage(){$/,/^}$/p' "$SRC")"
if [ "$(printf '%s\n' "$FUNCS" | grep -c '^}$')" != 2 ]; then
    echo "FAIL could not read wallpaper_pack_want and wallpaper_pack_stage out of $SRC"; exit 1
fi
log() { printf '%s\n' "$*" >> "$T/log"; }
eval "$FUNCS"

# scratch tree: a ledger and a builder that writes "<pack> <version>" as the deb
ROOT="$T/tree"; mkdir -p "$ROOT/build" "$ROOT/manifests" "$ROOT/assets/wallpaper-debs"
cat > "$ROOT/build/build-wallpaper-contrib-deb.sh" <<'EOF'
#!/bin/bash
root="$(cd "$(dirname "$0")/.." && pwd)"
printf '%s %s\n' "$1" "${NCZ_WALLPAPER_PACK_VERSION:-unset}" >> "$root/builder.calls"
mkdir -p "$root/build/wallpaper-debs"
printf '%s %s\n' "$1" "${NCZ_WALLPAPER_PACK_VERSION:-unset}" > "$root/build/wallpaper-debs/ncz-wallpapers-$1_${NCZ_WALLPAPER_PACK_VERSION:-unset}_all.deb"
EOF
sha_of() { printf '%s %s\n' "$1" "$2" | sha256sum | cut -d' ' -f1; }
row() { printf '%s\t%s\tall\t%s\tbuild/build-wallpaper-contrib-deb.sh\tsource\tnote\n' "ncz-wallpapers-$1" "$2" "$3"; }
LEDGER="$ROOT/manifests/ncz-packages.tsv"
{
    row alpha 1.2 "$(sha_of alpha 1.2)"
    row alpha 1.3 "$(sha_of alpha 1.3)"
    row alpha-extra 9.9 "$(sha_of alpha-extra 9.9)"
    row beta 1.2 "$(sha_of beta 1.2)"
    row beta 1.10 "$(sha_of beta 1.10)"
    row gamma 1.2 "$(printf '%064d' 0)"
} > "$LEDGER"
D="$ROOT/assets/wallpaper-debs"

[ "$(wallpaper_pack_want alpha)" = 1.3 ] && ok "the wanted version is the newest ledger row" || bad "alpha wants '$(wallpaper_pack_want alpha)'"
[ "$(wallpaper_pack_want beta)" = 1.10 ] && ok "versions compare as versions (1.10 is newer than 1.2)" || bad "beta wants '$(wallpaper_pack_want beta)'"
[ -z "$(wallpaper_pack_want delta)" ] && ok "a pack without a ledger row has no wanted version" || bad "delta wants '$(wallpaper_pack_want delta)'"

# 1. an older deb of the pack is replaced by a build of the ledger version
printf 'alpha 1.2\n' > "$D/ncz-wallpapers-alpha_1.2_all.deb"
printf 'alpha-extra 9.9\n' > "$D/ncz-wallpapers-alpha-extra_9.9_all.deb"
: > "$ROOT/builder.calls"
if wallpaper_pack_stage alpha; then ok "a clone holding an older deb stages the pack"; else bad "stage failed: $(tail -2 "$T/log")"; fi
[ ! -e "$D/ncz-wallpapers-alpha_1.2_all.deb" ] && ok "the older deb is removed" || bad "the older deb is still staged"
[ "$(cat "$D/ncz-wallpapers-alpha_1.3_all.deb" 2>/dev/null)" = "alpha 1.3" ] && ok "the ledger version is staged" || bad "alpha 1.3 not staged"
[ "$(cat "$ROOT/builder.calls")" = "alpha 1.3" ] && ok "the builder is asked for the ledger version" || bad "builder calls: $(tr '\n' ';' < "$ROOT/builder.calls")"
[ -s "$D/ncz-wallpapers-alpha-extra_9.9_all.deb" ] && ok "a pack whose name only starts the same is left alone" || bad "alpha-extra deb was removed"

# 2. the right version already staged: nothing is built
: > "$ROOT/builder.calls"
wallpaper_pack_stage alpha && [ ! -s "$ROOT/builder.calls" ] && ok "a staged ledger version is reused without a build" || bad "restage rebuilt or failed"

# 3. bytes that are not the reviewed ones are refused
printf 'something else\n' > "$D/ncz-wallpapers-alpha_1.3_all.deb"
if wallpaper_pack_stage alpha; then bad "a deb with another sha256 was accepted"; else
    grep -q 'not the reviewed sha256' "$T/log" && ok "a deb with another sha256 is refused" || bad "refused for another reason: $(tail -1 "$T/log")"
fi
printf 'gamma 1.1\n' > "$D/ncz-wallpapers-gamma_1.1_all.deb"
if wallpaper_pack_stage gamma; then bad "a freshly built deb that misses the ledger sha256 was accepted"; else ok "a build that misses the ledger sha256 is refused"; fi
[ -s "$D/ncz-wallpapers-gamma_1.1_all.deb" ] && ok "a refused build leaves the other staged version in place" || bad "a refused build removed the other staged version"

# 4. no ledger row, and a failing builder
if wallpaper_pack_stage delta; then bad "a pack without a ledger row was accepted"; else ok "a pack without a ledger row is refused"; fi
printf '#!/bin/bash\nexit 1\n' > "$ROOT/build/build-wallpaper-contrib-deb.sh"
printf 'beta 1.2\n' > "$D/ncz-wallpapers-beta_1.2_all.deb"
if wallpaper_pack_stage beta; then bad "a failed build was accepted"; else ok "a failed build is reported"; fi
[ -s "$D/ncz-wallpapers-beta_1.2_all.deb" ] && ok "a failed build leaves the other staged version in place" || bad "a failed build removed the other staged version"

# 5. this tree: every shipped pack has a ledger row and a builder epoch for it,
#    and the default image the rotator hook names is in the cygnus-2610 pack
ROOT="$REPO"
PACKS="$(sed -n '/^ensure_wallpaper_packs(){$/,/^}$/s/^  for pack in \(.*\); do$/\1/p' "$SRC")"
[ -n "$PACKS" ] && ok "shipped packs: $PACKS" || bad "could not read the shipped pack list"
for p in $PACKS; do
    v="$(wallpaper_pack_want "$p")"
    [ -n "$v" ] && ok "$p has a ledger row ($v)" || { bad "$p has no ledger row"; continue; }
    grep -qE "^[[:space:]]+${v//./\\.}\) WALLPAPER_EPOCH=[0-9]+" "$REPO/build/build-wallpaper-contrib-deb.sh" \
        && ok "the builder has a fixed epoch for $p $v" || bad "the builder has no epoch for $p $v"
done
[ "$(grep -c 'wallpaper_pack_stage "\$pack"' "$SRC")" = 2 ] && ok "both layer paths stage packs through wallpaper_pack_stage" || bad "a layer path does not use wallpaper_pack_stage"
DEF="$(sed -n 's/^CYGNUS_DEFAULT=//p' "$REPO/post-install/45-wallpaper-rotator.sh")"
case "$DEF" in
    cygnus-2610/*.jpg)
        [ -s "$REPO/assets/branding/wallpaper/contrib/$DEF" ] && ok "the default wallpaper $DEF is in the pack source" || bad "the default wallpaper $DEF is not in the pack source" ;;
    *) bad "could not read CYGNUS_DEFAULT from the rotator hook ('$DEF')" ;;
esac
want="$(wallpaper_pack_want cygnus-2610)"
dflt="$(sed -n 's/^VERSION="\${NCZ_WALLPAPER_PACK_VERSION:-\(.*\)}"$/\1/p' "$REPO/build/build-wallpaper-contrib-deb.sh")"
[ -n "$dflt" ] && [ "$want" = "$dflt" ] && ok "cygnus-2610 ledger version $want is the builder default" || bad "cygnus-2610 ledger version '$want' is not the builder default '$dflt'"

echo "test-wallpaper-pack-stage: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
