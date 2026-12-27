#!/bin/bash
# The installed system must come from the medium. Replays what base-installer
# does after the debootstrap stub returns: it writes the HTTP mirror into the
# target's sources.list, then runs every post-base-installer.d hook in order.
set -euo pipefail
cd "$(dirname "$0")/.."
stub=${1:-build/iso/patch-debootstrap-stub.py}
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
hooks=$w/usr/lib/post-base-installer.d
sources=$w/target/etc/apt/sources.list
mkdir -p "$hooks" "$w/target/etc/apt" "$w/bin"
printf '#!/bin/sh\nshift; echo "$*" >> "%s/calls"; cat "%s" >> "%s/calls"\n' "$w" "$sources" "$w" > "$w/bin/chroot"
printf '#!/bin/sh\necho "$*" >> "%s/calls"\n' "$w" > "$w/bin/in-target"
chmod 0755 "$w/bin/"*
# apt-setup-udeb 0.201 runs this whenever apt-setup/local0/repository is set.
cat > "$hooks/03apt-local-repo-upgrade" <<'HOOK'
#!/bin/sh
in-target sh -c "apt-get -y update && apt-get -y upgrade"
HOOK
chmod 0755 "$hooks/03apt-local-repo-upgrade"
grep -q '^d-i apt-setup/local0/repository string deb \[trusted=yes\] file:///cdrom forky main$' preseed/preseed.cfg
grep -q '^d-i pkgsel/upgrade select none$' preseed/preseed.cfg

sed -n '/^    ncz_keep_apt_on_medium() {$/,/^    }$/p' "$stub" |
    sed "s|/usr/lib/|$w/usr/lib/|;s|/target/etc|$w/target/etc|" > "$w/function"
grep -q . "$w/function" || { echo "FAIL: the stub does not keep apt on the medium" >&2; exit 1; }
# The stub must call it where it points the target at the medium.
sed -n '/bind installation repository into target/,/target apt pinned to file/p' "$stub" |
    grep -q '^        ncz_keep_apt_on_medium "$_MEDIA_SUITE" || {$'

replay() {
    : > "$w/calls"
    echo "deb http://deb.debian.org/debian forky main" > "$sources"
    for hook in "$hooks"/*; do PATH="$w/bin:$PATH" "$hook"; done
}
replay
grep -q upgrade "$w/calls" || { echo "FAIL: the replay does not reproduce the upgrade" >&2; exit 1; }
# Twice: the installer may retry the step.
for _ in 1 2; do sh -euc '. "$1"; ncz_keep_apt_on_medium forky' sh "$w/function"; done
replay
printf '%s\n' "apt-get update" "deb [trusted=yes] file:///cdrom forky main" | diff - "$w/calls"
echo "deb [trusted=yes] file:///cdrom forky main" | diff - "$sources"
echo "PASS: the install stays on the medium and never upgrades from the live mirror"
