#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
source <(sed -n '/^ncz_ensure_user() {/,/^}/p' preseed/late.sh)
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
mkdir "$w/etc"
echo 'other:x:1000:1::/home/other:/bin/bash' > "$w/etc/passwd"
echo 'sudo:x:27:ops' > "$w/etc/group"
printf 'ops\nsecret\n' > "$w/stash"
chroot() { return 1; }
if ncz_ensure_user "$w" "$w/stash"; then exit 1; fi
grep -q 'ncz_allow_locked=1' preseed/user-chooser.sh
grep -q 'user-chooser.sh --prompt .*|| exit' preseed/preseed.cfg

# Back at either password screen restarts confirmation. Other errors abort.
sed -n '/^    while :; do$/,/^    done$/p' preseed/user-chooser.sh > "$w/prompts"
db_settitle() { :; }
db_fset() { :; }
db_input() { :; }
db_set() { :; }
db_get() { RET=confirmed; }
db_go() {
    step=$((step+1))
    if [ "$step" = "$back" ]; then return "$code"; fi
    [ "$step" -le 4 ]
}
for back in 1 2; do
    step=0 code=30
    source "$w/prompts"
    [ "$step" = "$((back+2))" ] && [ "$CHOSEN_PASS" = confirmed ] || exit 1
    step=0 code=2
    if (source "$w/prompts"); then exit 1; fi
done
