#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
mkdir "$w/payload"
echo bytes > "$w/img"
echo payload > "$w/payload/data"
echo pin > "$w/run.pin"
echo "$w/img" > "$w/image.path"
ev() { python3 -I build/run-evidence.py "$1" "$w" "${@:2}"; }
ev init . amd64 desktop online https://example.invalid
ev seal
for g in provenance kvm-gate sbom-gate secret-scan; do
    printf 'result=PASS\nui=PASS\none_kernel=PASS\n' > "$w/$g.result"
    ev "$g"
done
python3 build/receipt-gates.py "$w" > "$w/doc"
admit() { ev admit "$w/doc" "$w/img" amd64; }
admit
touch "$w/payload/extra"
if admit 2>/dev/null; then echo "admitted unlisted payload file" >&2; exit 1; fi
rm "$w/payload/extra"
mkdir "$w/payload/subdir"
if admit 2>/dev/null; then echo "admitted payload directory" >&2; exit 1; fi
rmdir "$w/payload/subdir"
mv "$w/payload/data" "$w/data"
ln -s ../data "$w/payload/data"
if admit 2>/dev/null; then echo "admitted payload symlink" >&2; exit 1; fi
mv -f "$w/data" "$w/payload/data"
echo other > "$w/payload/data"
if admit 2>/dev/null; then exit 1; fi
echo payload > "$w/payload/data"
echo changed > "$w/img"
if admit 2>/dev/null; then exit 1; fi

rc=0
bash build/ship-image.sh "$w/img" 2>"$w/error" || rc=$?
test "$rc" = 2
grep -q -- '--run-dir' "$w/error"

# An archive that already contains matching bytes cannot mask a failed copy.
sed -n '/^SHA=.*sha256sum/,/^# 2. the operator Mac/p' build/ship-image.sh > "$w/archive"
ARCHIVE=$w/archive-dir IMG=$w/img NAME=img HERE=$w
mkdir "$ARCHIVE"
cp "$IMG" "$ARCHIVE/$NAME"
bash() { :; }
cp() { return 9; }
if (source "$w/archive"); then exit 1; fi
