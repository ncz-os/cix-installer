#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
TARGET=$W/root
mkdir "$TARGET" "$W/home"
touch "$W/home/keep" "$TARGET/drop"
ln -s "$W/home" "$TARGET/home"
stub=build/iso/patch-debootstrap-stub.py
source <(sed -n '/^overlay_remove() {/,/^}/p' "$stub")
overlay_remove drop
test ! -e "$TARGET/drop"
for rel in home/keep ../home/keep home/ /home; do
    if overlay_remove "$rel"; then exit 1; fi
done
test -f "$W/home/keep"
test "$(grep -n '^isolate_root$' "$stub" | cut -d: -f1)" -lt "$(grep -n 'rm -rf "$PINROOT"' "$stub" | cut -d: -f1)"
grep -Fq 'mount --bind /target "$TARGET"' "$stub"
if grep -Fq 'rm -rf "$TARGET"/*' "$stub"; then exit 1; fi
sed -n '/^R159_STUB_SCRIPT = r"""/,/^"""/p' "$stub" | sed '1d;$d' | sh -n

# Simulate a failed unpack, then retry against the same isolated root.
sed -n '/^    if \[ "\$MEDIUM_VARIANT" = converged/,/unsquashfs base failed/{p; /unsquashfs base failed/q;}' "$stub" > "$W/unpack"
export TARGET LDR=$W/loader SQDIR=$W UNSQ=fixture MEDIUM_VARIANT=desktop
mkdir "$TARGET/ncz-online"
touch "$TARGET/ncz-online/download"
cat > "$LDR" <<'EOF'
#!/bin/sh
echo unpack >> "$6/partial"
exit 1
EOF
chmod +x "$LDR"
for attempt in 1 2; do
    if sh "$W/unpack" 2>"$W/error.$attempt"; then exit 1; fi
done
test "$(cat "$TARGET/partial")" = unpack || { echo "retried over partial root" >&2; exit 1; }
grep -q 'unsquashfs base failed' "$W/error.1"
grep -q 'fresh target root required' "$W/error.2"
test -f "$TARGET/ncz-online/download"
test -f "$W/home/keep"
mkdir "$TARGET/etc"
sed -n '/^    : > "\$TARGET\/etc\/ncz-baked"/,/^    mkdir -p /{ /^    mkdir -p /q; p; }' "$stub" | sh
test -f "$TARGET/etc/ncz-baked"
test ! -e "$TARGET/.ncz-extracting"
