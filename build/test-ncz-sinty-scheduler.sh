#!/bin/bash
# test-ncz-sinty-scheduler.sh -- the Sinty scheduler service wiring, on BOTH arches.
#
# post-install/91-ncz-sinty-scheduler.sh must:
#   * on a Desktop target whose default kernel is 7.4 AND carries sinty_scheduler: install
#     the daemon, unit, D-Bus activation file, bus policy, polkit action, fsync-heavy list
#     and ncz-performance at the upstream paths with the right modes, want the unit from
#     graphical.target, write both performance.conf keys, store no state, and never call
#     systemctl or modprobe;
#   * write NOTHING (the target tree is byte-for-byte unchanged) when the default kernel
#     is 7.3.x, when a 7.4 kernel has no sinty_scheduler module, on the server variant, on
#     an unknown architecture, when the daemon is not staged, or when the staged daemon is
#     for the other architecture;
#   * be idempotent, and on a second run keep the user's choices: scheduler_service=
#     disabled, a removed wants link, and the stored scheduler state.
# The data files are the pinned upstream ones, the recipe pins source and compiler, the
# ncz-performance tool talks to the service instead of toggling units, and
# build/check-sinty-scheduler-image.sh passes on what the hook produced and fails on
# each planted defect.
#
# Run: bash build/test-ncz-sinty-scheduler.sh     Exit 0 = all cases pass.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
HOOK="$ROOT/post-install/91-ncz-sinty-scheduler.sh"
GATE="$ROOT/build/check-sinty-scheduler-image.sh"
ASSETS="$ROOT/assets/sinty-scheduler"
RECIPE="$ROOT/packaging/ncz-sinty-scheduler/build.sh"
tmp="$ROOT/.sinty-scheduler-test.$$"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export CALL_LOG="$tmp/calls.log"
for tool in systemctl modprobe busctl; do
    printf '#!/bin/sh\necho "%s $*" >> "$CALL_LOG"\n' "$tool" > "$tmp/bin/$tool"
done
chmod +x "$tmp/bin"/*

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
check() {  # check DESCRIPTION COMMAND...
    local d="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}

elf() {  # elf ARCH FILE: a file with the ELF header fields the hook and the gate read
    case "$1" in
        amd64) printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\076\000' > "$2" ;;
        arm64) printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\267\000' > "$2" ;;
    esac
}
mkroot() {  # mkroot ARCH VARIANT DEFAULT_LINE NEXT_KVER MODULE(ko|ko.zst|none) BLOB(ARCH|none) -> prints root
    local arch="$1" variant="$2" line="$3" nextk="$4" module="$5" blob="$6" root lib f
    root=$(mktemp -d "$tmp/root.XXXXXX")
    lib="$root/usr/local/lib/cix-installer"
    mkdir -p "$lib/assets/kernel" "$root/usr/lib/modules/$nextk" "$root/usr/lib/modules/7.3.7-x" "$root/etc" "$root/var/lib"
    ln -s usr/lib "$root/lib"
    printf '%s\n' "7.3.7-x" > "$lib/KVER"
    printf '%s\n' "$variant" > "$lib/BUILD_VARIANT"
    cat > "$lib/assets/kernel/KERNEL-LINES" <<KL
KVER_stable_$arch=7.3.7-x
KVER_next_$arch=$nextk
DEFAULT_LINE_desktop=$line
DEFAULT_LINE_server=stable
KL
    printf '%s\n' 'kernel/block/kyber-iosched.ko:' > "$root/usr/lib/modules/$nextk/modules.dep"
    printf '%s\n' 'kernel/block/kyber-iosched.ko:' > "$root/usr/lib/modules/7.3.7-x/modules.dep"
    if [ "$module" != none ]; then
        printf '%s\n' "kernel/drivers/misc/sinty_scheduler/sinty_scheduler.$module:" >> "$root/usr/lib/modules/$nextk/modules.dep"
        mkdir -p "$root/usr/lib/modules/$nextk/kernel/drivers/misc/sinty_scheduler"
        : > "$root/usr/lib/modules/$nextk/kernel/drivers/misc/sinty_scheduler/sinty_scheduler.$module"
    fi
    if [ "$blob" != none ]; then
        mkdir -p "$lib/assets/sinty-scheduler"
        for f in sinty-schedd.service dev.sinty.Scheduler.service dev.sinty.Scheduler.conf \
                 dev.sinty.scheduler.policy fsync-heavy.conf ncz-performance; do
            cp "$ASSETS/$f" "$lib/assets/sinty-scheduler/$f" 2>/dev/null || true
        done
        elf "$blob" "$lib/assets/sinty-scheduler/sinty-schedd"
    fi
    printf '%s' "$root"
}
run_hook() {  # run_hook ROOT ARCH [VARIANT]
    : > "$CALL_LOG"
    env -u NCZ_TARGET_KERNEL_VERSION -u NCZ_ROOT NCZ_TARGET_ROOT="$1" NCZ_TARGET_ARCH="$2" \
        BUILD_VARIANT="${3:-desktop}" PATH="$tmp/bin:$PATH" CALL_LOG="$CALL_LOG" \
        bash "$HOOK" >"$tmp/hook.out" 2>&1
}
snapshot() {  # every path with type, mode, link target and content hash
    ( cd "$1" && find . -printf '%p %y %m %l\n' | LC_ALL=C sort
      find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum ) 2>/dev/null
}
mode() { stat -c %a "$1" 2>/dev/null; }

# --- installs on a Desktop 7.4 target that carries the module, both arches ---------------
for arch in amd64 arm64; do
    r=$(mkroot "$arch" desktop next "7.4.0-rc5-$arch" ko "$arch")
    if run_hook "$r" "$arch"; then ok "$arch desktop 7.4 + module: hook exits 0"; else bad "$arch desktop 7.4 + module: hook failed: $(cat "$tmp/hook.out")"; fi
    for spec in usr/libexec/sinty-schedd:755 usr/lib/systemd/system/sinty-schedd.service:644 \
                usr/share/dbus-1/system-services/dev.sinty.Scheduler.service:644 \
                usr/share/dbus-1/system.d/dev.sinty.Scheduler.conf:644 \
                usr/share/polkit-1/actions/dev.sinty.scheduler.policy:644 \
                usr/share/sinty-scheduler/fsync-heavy.conf:644 usr/sbin/ncz-performance:755 \
                usr/lib/ncz/ncz-performance-conf.sh:644 \
                etc/ncz/performance.conf:644; do
        p="${spec%%:*}"; m="${spec##*:}"
        if [ -f "$r/$p" ] && [ "$(mode "$r/$p")" = "$m" ]; then ok "$arch: /$p installed, mode $m"
        else bad "$arch: /$p missing or mode $(mode "$r/$p") != $m"; fi
    done
    want="$r/etc/systemd/system/graphical.target.wants/sinty-schedd.service"
    if [ -L "$want" ] && [ "$(readlink "$want")" = /usr/lib/systemd/system/sinty-schedd.service ]; then
        ok "$arch: graphical.target wants the unit (as upstream)"
    else bad "$arch: graphical.target wants link missing or wrong"; fi
    check "$arch: performance.conf scheduler_service=enabled" grep -qx 'scheduler_service=enabled' "$r/etc/ncz/performance.conf"
    check "$arch: performance.conf scheduler=off" grep -qx 'scheduler=off' "$r/etc/ncz/performance.conf"
    check "$arch: no scheduler state is stored (off until switched on)" test ! -e "$r/var/lib/sinty-scheduler/state"
    check "$arch: hook calls neither systemctl, modprobe nor busctl" test ! -s "$CALL_LOG"
    check "$arch: nothing loads the module at boot" test ! -e "$r/etc/modules-load.d"
    check "$arch: image gate passes on the result (--require-wired)" bash "$GATE" --root "$r" --arch "$arch" --require-wired
    before=$(snapshot "$r")
    run_hook "$r" "$arch"
    if [ "$before" = "$(snapshot "$r")" ]; then ok "$arch: second run changes nothing (idempotent)"; else bad "$arch: second run changed the target"; fi
done

# --- no-op cases: the target tree must be unchanged --------------------------------------
noop_case() {  # NAME ROOT ARCH [VARIANT]
    local name="$1" r="$2" before
    before=$(snapshot "$r")
    if ! run_hook "$r" "$3" "${4:-desktop}"; then bad "$name: hook failed: $(cat "$tmp/hook.out")"; return; fi
    if [ "$before" = "$(snapshot "$r")" ] && [ ! -s "$CALL_LOG" ]; then ok "$name: nothing written, nothing called"
    else bad "$name: the hook changed the target"; fi
}
for arch in amd64 arm64; do
    noop_case "$arch desktop, 7.4 kernel WITHOUT the module" "$(mkroot "$arch" desktop next "7.4.0-rc5-$arch" none "$arch")" "$arch"
    noop_case "$arch desktop, default line stable 7.3.7 (7.3.x rule)" "$(mkroot "$arch" desktop stable "7.4.0-rc5-$arch" ko "$arch")" "$arch"
    noop_case "$arch desktop, next line is a 7.3.x build" "$(mkroot "$arch" desktop next "7.3.9-$arch" ko "$arch")" "$arch"
    r=$(mkroot "$arch" server next "7.4.0-rc5-$arch" ko "$arch")
    noop_case "$arch server (boots stable)" "$r" "$arch" server
    noop_case "$arch desktop 7.4 + module, daemon not staged" "$(mkroot "$arch" desktop next "7.4.0-rc5-$arch" ko none)" "$arch"
    check "$arch: unstaged daemon is reported" grep -q 'not staged' "$tmp/hook.out"
done
noop_case "amd64 target with an arm64 daemon staged" "$(mkroot amd64 desktop next 7.4.0-rc5-x ko arm64)" amd64
noop_case "arm64 target with an amd64 daemon staged" "$(mkroot arm64 desktop next 7.4.0-rc5-x ko amd64)" arm64
noop_case "unknown architecture riscv64" "$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)" riscv64
r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)
rm -f "$r/usr/local/lib/cix-installer/assets/kernel/KERNEL-LINES"
printf '%s\n' 7.3.6-t2-ncz > "$r/usr/local/lib/cix-installer/KVER"
noop_case "no KERNEL-LINES, KVER fallback 7.3.6" "$r" amd64
r=$(mkroot amd64 desktop next 7.4.0-rc5-x none amd64)
check "gate: a 7.4 image without the module is 'not wired' and passes" bash "$GATE" --root "$r" --arch amd64
check "gate: --require-wired fails on it" bash -c '! bash "$0" --root "$1" --arch amd64 --require-wired' "$GATE" "$r"

# --- compressed module names are recognised ----------------------------------------------
for ext in ko.zst ko.xz; do
    r=$(mkroot arm64 desktop next 7.4.0-rc5-x "$ext" arm64)
    run_hook "$r" arm64
    check "module listed as sinty_scheduler.$ext is recognised" test -f "$r/usr/libexec/sinty-schedd"
done

# --- a second run keeps the user's choices -----------------------------------------------
r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64); run_hook "$r" amd64
sed -i 's/^scheduler_service=.*/scheduler_service=disabled/' "$r/etc/ncz/performance.conf"
run_hook "$r" amd64
if [ ! -e "$r/etc/systemd/system/graphical.target.wants/sinty-schedd.service" ] \
   && [ "$(readlink "$r/etc/systemd/system/sinty-schedd.service" 2>/dev/null)" = /dev/null ]; then
    ok "scheduler_service=disabled: wants link removed, unit masked"
else bad "scheduler_service=disabled is not applied"; fi
before=$(snapshot "$r"); run_hook "$r" amd64
if [ "$before" = "$(snapshot "$r")" ]; then ok "scheduler_service=disabled survives another run"; else bad "a later run undid scheduler_service=disabled"; fi
check "gate passes on the disabled service" bash "$GATE" --root "$r" --arch amd64 --require-wired

r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64); run_hook "$r" amd64
rm -f "$r/etc/systemd/system/graphical.target.wants/sinty-schedd.service"
run_hook "$r" amd64
check "a wants link the administrator removed stays removed" test ! -e "$r/etc/systemd/system/graphical.target.wants/sinty-schedd.service"

r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64); run_hook "$r" amd64
mkdir -p "$r/var/lib/sinty-scheduler"; printf '%s\n' 'enabled=0' > "$r/var/lib/sinty-scheduler/state"
sed -i 's/^scheduler=.*/scheduler=on/' "$r/etc/ncz/performance.conf"
run_hook "$r" amd64
check "the stored state (user switched it off) is not overwritten by scheduler=on" grep -qx 'enabled=0' "$r/var/lib/sinty-scheduler/state"

r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)
mkdir -p "$r/etc/ncz"; printf '%s\n' '# site note' 'scheduler=off' > "$r/etc/ncz/performance.conf"
run_hook "$r" amd64
if [ "$(sed -n 1,2p "$r/etc/ncz/performance.conf")" = "$(printf '%s\n' '# site note' 'scheduler=off')" ] \
   && grep -qx 'scheduler_service=enabled' "$r/etc/ncz/performance.conf" \
   && [ "$(grep -c '^scheduler=' "$r/etc/ncz/performance.conf")" = 1 ]; then
    ok "an existing performance.conf (scheduler=off from an earlier image) is kept and completed"
else bad "an existing performance.conf was rewritten"; fi

# The shared file keeps every OTHER key and comment an earlier component wrote:
# the hook must add only its own keys, never truncate the file.
r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)
mkdir -p "$r/etc/ncz"
printf '%s\n' '# NCZ performance preferences.' 'elevator=bfq' '# another component' 'io_class=best-effort' \
    > "$r/etc/ncz/performance.conf"
run_hook "$r" amd64
if grep -qx 'elevator=bfq' "$r/etc/ncz/performance.conf" \
   && grep -qx 'io_class=best-effort' "$r/etc/ncz/performance.conf" \
   && grep -qx '# NCZ performance preferences.' "$r/etc/ncz/performance.conf" \
   && grep -qx '# another component' "$r/etc/ncz/performance.conf" \
   && grep -qx 'scheduler=off' "$r/etc/ncz/performance.conf" \
   && grep -qx 'scheduler_service=enabled' "$r/etc/ncz/performance.conf"; then
    ok "the hook keeps other keys and comments in the shared performance.conf"
else bad "the hook dropped another component's keys from performance.conf"; fi

r=$(mkroot arm64 desktop next 7.4.0-rc5-x ko arm64)
mkdir -p "$r/etc/ncz"; printf '%s\n' 'scheduler=on' > "$r/etc/ncz/performance.conf"
run_hook "$r" arm64
if [ "$(cat "$r/var/lib/sinty-scheduler/state" 2>/dev/null)" = enabled=1 ] && [ "$(mode "$r/var/lib/sinty-scheduler/state")" = 644 ]; then
    ok "scheduler=on before the first run seeds the state enabled=1"
else bad "scheduler=on did not seed the state"; fi
check "gate passes on the seeded image" bash "$GATE" --root "$r" --arch arm64 --require-wired

# --- the gate fails on each planted defect -----------------------------------------------
gate_fails() {  # NAME ARCH MUTATION...
    local name="$1" arch="$2" r; shift 2
    r=$(mkroot "$arch" desktop next 7.4.0-rc5-x ko "$arch"); run_hook "$r" "$arch"
    ( cd "$r" && eval "$*" )
    if bash "$GATE" --root "$r" --arch "$arch" >/dev/null 2>&1; then bad "gate: $name is not caught"; else ok "gate: $name is caught"; fi
}
gate_fails "a missing daemon" amd64 'rm usr/libexec/sinty-schedd'
gate_fails "a missing polkit action" arm64 'rm usr/share/polkit-1/actions/dev.sinty.scheduler.policy'
gate_fails "a missing D-Bus activation file" amd64 'rm usr/share/dbus-1/system-services/dev.sinty.Scheduler.service'
gate_fails "a daemon that is not executable" amd64 'chmod 0644 usr/libexec/sinty-schedd'
gate_fails "a daemon for the other architecture" amd64 "printf '\\177ELF\\002\\001\\001\\000\\000\\000\\000\\000\\000\\000\\000\\000\\002\\000\\267\\000' > usr/libexec/sinty-schedd"
gate_fails "a missing wants link" arm64 'rm etc/systemd/system/graphical.target.wants/sinty-schedd.service'
gate_fails "a missing one-writer library" amd64 'rm usr/lib/ncz/ncz-performance-conf.sh'
gate_fails "a boot-time module load" amd64 'mkdir -p etc/modules-load.d && echo sinty_scheduler > etc/modules-load.d/sinty.conf'
gate_fails "a Sinty module in a 7.3.x tree" arm64 'mkdir -p usr/lib/modules/7.3.7-x/extra && : > usr/lib/modules/7.3.7-x/extra/sinty_scheduler.ko'
gate_fails "a stored state on an image that defaults to off" amd64 'mkdir -p var/lib/sinty-scheduler && echo enabled=1 > var/lib/sinty-scheduler/state'
r=$(mkroot amd64 server next 7.4.0-rc5-x ko amd64)
mkdir -p "$r/usr/libexec"; elf amd64 "$r/usr/libexec/sinty-schedd"
check "gate: a daemon on a server image is caught" bash -c '! bash "$0" --root "$1" --arch amd64' "$GATE" "$r"

# --- the data files are the pinned upstream ones -----------------------------------------
while read -r sum name; do
    if [ "$(sha256sum "$ASSETS/$name" 2>/dev/null | cut -d' ' -f1)" = "$sum" ]; then ok "assets/sinty-scheduler/$name is the upstream f94210b3d2f0 file"
    else bad "assets/sinty-scheduler/$name is missing or differs from upstream f94210b3d2f0"; fi
done <<'SUMS'
d5d55affda4310d6bd9766b8845af61412ade012db9c21f89fe1424587ecef8c sinty-schedd.service
6050b8b4aff835b8184605cd876faa8a02d0fdcfc22093ca3fc2a97da0aa941b dev.sinty.Scheduler.service
ee38edffe96a70069d2e5774b3714c7d868b9bb4403fa47907958dc16508594d dev.sinty.Scheduler.conf
0bd5feea06d9a070c72eeec8fcf13a6179550e125c8810479430961cf04bf3da dev.sinty.scheduler.policy
b418d5784b294f97f284232ae712c902167241548f76db03717f326b5e4003a9 fsync-heavy.conf
SUMS
check "the unit starts the daemon from /usr/libexec and is wanted by graphical.target" \
    bash -c 'grep -qx "ExecStart=/usr/libexec/sinty-schedd" "$0/sinty-schedd.service" && grep -qx "WantedBy=graphical.target" "$0/sinty-schedd.service"' "$ASSETS"

# --- recipe: pinned source and compiler, upstream flags, both arches ----------------------
check "recipe pins the source revision" grep -qx 'REVISION=f94210b3d2f01b91d85fab571e4cf81323550e80' "$RECIPE"
check "recipe pins the source archive checksum" grep -qx 'SOURCE_SHA256=f2f157934febb2d1adc8a664e22b414e3b5d210e53ad65f2e68849d57a715126' "$RECIPE"
check "recipe pins the compiler" grep -qx 'ZIG_VERSION=0.16.0' "$RECIPE"
check "recipe builds with the upstream flags" grep -Fq 'zig build -Doptimize=ReleaseSafe -Dtarget="$ZIG_TARGET"' "$RECIPE"
check "recipe does not use -Dcpu flag" bash -c '! grep -q '\''-Dcpu='\'' "$RECIPE"'
if NCZ_SINTY_ARCH=riscv64 sh "$RECIPE" >"$tmp/recipe.out" 2>&1; then bad "recipe accepted riscv64"
elif grep -q 'unsupported build architecture' "$tmp/recipe.out"; then ok "recipe refuses an unknown architecture"
else bad "recipe failed for the wrong reason: $(cat "$tmp/recipe.out")"; fi

# The recipe must fail CLOSED when a required tool is missing, and it must NAME
# the missing tool. A `command -v a && command -v b` chain only EVALUATES the
# lookups: it prints nothing and its exit status is discarded, so the recipe
# carried on and failed later, inside curl or the linker, with a message that
# named the wrong cause.
#
# The tool check runs BEFORE the download, so no network is used: the recipe
# stops at the first missing tool. The archive checksum is a pinned value in the
# recipe, so the fixture never reaches the network either.
mkbin() {  # <dir> <missing-tool>
    local d="$1" miss="$2" t
    rm -rf "$d"
    mkdir -p "$d"
    for t in sh dash bash dirname mkdir rm cat chmod mktemp find sed awk grep tar install cp printf uname; do
        # A tool under test must be ABSENT, so do not link it from the host.
        [ "$t" = "$miss" ] && continue
        [ -x "/usr/bin/$t" ] && ln -sf "/usr/bin/$t" "$d/$t"
        [ -x "/bin/$t" ] && ln -sf "/bin/$t" "$d/$t"
    done
    for t in curl sha256sum cmp od pkg-config llvm-strip; do
        [ "$t" = "$miss" ] && continue
        printf '#!/bin/sh\nexit 0\n' > "$d/$t"
        chmod +x "$d/$t"
    done
    # zig must report the pinned version, or the recipe stops at the version
    # gate before the tool loop can be observed.
    [ "$miss" = zig ] || { printf '#!/bin/sh\necho 0.16.0\n' > "$d/zig"; chmod +x "$d/zig"; }
}
for tool in curl sha256sum tar zig pkg-config llvm-strip cmp od; do
    mkbin "$tmp/only-$tool" "$tool"
    if env PATH="$tmp/only-$tool" BUILD_DIR="$tmp/build-$tool" sh "$RECIPE" >"$tmp/build-$tool.out" 2>&1; then
        bad "recipe unexpectedly succeeded without $tool"
    elif grep -q "required tool not found: $tool" "$tmp/build-$tool.out"; then
        ok "recipe names the missing tool: $tool"
    else
        bad "recipe failed for the wrong reason without $tool: $(cat "$tmp/build-$tool.out")"
    fi
done

# --- staging: ignored blob, pinned per arch, copied into the image ------------------------
check "the daemon build is gitignored" grep -qx 'assets/sinty-scheduler/sinty-schedd' "$ROOT/.gitignore"
for arch in amd64 arm64; do
    if awk -F'\t' -v a="$arch" '$1==a && $2=="assets/sinty-scheduler/sinty-schedd" && $3 ~ /^[0-9a-f]{64}$/ && $4 ~ /^[0-9]+$/ {f=1} END{exit !f}' \
        "$ROOT/manifests/build-inputs.tsv"; then ok "manifests/build-inputs.tsv pins the $arch daemon"
    else bad "manifests/build-inputs.tsv has no checksum pin for the $arch daemon"; fi
done
check "the image build copies assets/sinty-scheduler into the target" \
    grep -Eq '^[[:space:]]*for a in .* sinty-scheduler( |;)' "$ROOT/build/build-squashfs-layers.sh"
for list in hooks.list.amd64 hooks.list.sky1-arm64; do
    check "$list runs the hook" grep -qx '91-ncz-sinty-scheduler.sh' "$ROOT/post-install/$list"
done
# The hook must be reachable from the baked install: run-all.sh filters optional
# hooks through MACHINE_HOOKS_RE, so a hook that is on the list but not in that
# regex is dropped and never runs. Pin the registration and prove the regex
# actually matches the hook file name the way run-all.sh greps it.
_mhre_line=$(grep '^MACHINE_HOOKS_RE=' "$ROOT/post-install/run-all.sh")
check "MACHINE_HOOKS_RE lists 91-ncz-sinty-scheduler" bash -c 'printf "%s\n" "$0" | grep -q 91-ncz-sinty-scheduler' "$_mhre_line"
check "MACHINE_HOOKS_RE matches the hook file name" bash -c "$_mhre_line
printf '%s\n' 91-ncz-sinty-scheduler.sh | grep -Eq \"\$MACHINE_HOOKS_RE\""
# The shared preference file has one writer: the hook sources it, and it is a
# tracked post-install lib the image ships next to the hook.
check "the hook sources the shared ncz-performance-conf.sh writer" \
    grep -q 'lib/ncz-performance-conf.sh' "$HOOK"
check "post-install/lib/ncz-performance-conf.sh defines ncz_perf_conf_set" \
    grep -q '^ncz_perf_conf_set()' "$ROOT/post-install/lib/ncz-performance-conf.sh"

# --- the hook is reachable from the baked install -----------------------------------------
# run-all.sh dispatches the optional hooks through MACHINE_HOOKS_RE. A hook that
# is on a hooks.list but NOT in that regex is dropped by the baked install, so
# the hook never runs and the preference is never written. Both CI gates below
# caught that omission; this pins the same condition so it cannot come back.
for list in hooks.list.amd64 hooks.list.sky1-arm64; do
    check "$list names the hook that MACHINE_HOOKS_RE must carry" \
        grep -qx '91-ncz-sinty-scheduler.sh' "$ROOT/post-install/$list"
done
# The hook name must be inside the MACHINE_HOOKS_RE assignment itself, not
# merely mentioned somewhere in the file.
_mhre_line=$(grep '^MACHINE_HOOKS_RE=' "$ROOT/post-install/run-all.sh")
printf '%s\n' "$_mhre_line" | grep -q '91-ncz-sinty-scheduler' \
    && ok "MACHINE_HOOKS_RE carries 91-ncz-sinty-scheduler" \
    || bad "MACHINE_HOOKS_RE does not carry 91-ncz-sinty-scheduler"
# ... and the regex must actually MATCH the hook file name, exactly as
# run-all.sh greps it.
if printf '%s\n' '91-ncz-sinty-scheduler.sh' | \
    bash -c "$_mhre_line
grep -E \"\$MACHINE_HOOKS_RE\"" | grep -qx '91-ncz-sinty-scheduler.sh'; then
    ok "MACHINE_HOOKS_RE matches 91-ncz-sinty-scheduler.sh"
else
    bad "MACHINE_HOOKS_RE does not match 91-ncz-sinty-scheduler.sh"
fi

# --- the shared preference file keeps every other key and comment ------------------------
# /etc/ncz/performance.conf is shared between NCZ components, so a writer that
# truncates it silently drops every other key and every comment. Both the hook
# and the ncz-performance wrapper must go through the one writer,
# post-install/lib/ncz-performance-conf.sh.
PERF_LIB="$ROOT/post-install/lib/ncz-performance-conf.sh"
check "the one writer for performance.conf exists" test -r "$PERF_LIB"
check "the hook sources the one writer" grep -q 'ncz-performance-conf.sh' "$ROOT/post-install/91-ncz-sinty-scheduler.sh"
check "the wrapper sources the one writer" grep -q 'ncz-performance-conf.sh' "$ASSETS/ncz-performance"

# The hook must keep the other rows: a file with a foreign key and a comment
# keeps both after a hook run.
r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)
mkdir -p "$r/etc/ncz"
printf '%s\n' '# NCZ performance preferences.' 'elevator=bfq' 'io_class=best-effort' > "$r/etc/ncz/performance.conf"
run_hook "$r" amd64
check "the hook keeps a foreign key" grep -qx 'elevator=bfq' "$r/etc/ncz/performance.conf"
check "the hook keeps a comment" grep -qx '# NCZ performance preferences.' "$r/etc/ncz/performance.conf"
check "the hook writes exactly one scheduler row" bash -c 'test "$(grep -c "^scheduler=" "$1")" = 1' _ "$r/etc/ncz/performance.conf"
check "the hook writes exactly one scheduler_service row" bash -c 'test "$(grep -c "^scheduler_service=" "$1")" = 1' _ "$r/etc/ncz/performance.conf"

# An EXISTING scheduler row is UPDATED IN PLACE, not appended to and not left
# stale: the value changes, the row count stays one, and the other rows stay.
r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)
mkdir -p "$r/etc/ncz"
printf '%s\n' 'elevator=bfq' 'scheduler=on' 'io_class=best-effort' > "$r/etc/ncz/performance.conf"
run_hook "$r" amd64
check "an existing scheduler row is kept, not duplicated" bash -c 'test "$(grep -c "^scheduler=" "$1")" = 1' _ "$r/etc/ncz/performance.conf"
check "the foreign key survives a scheduler row that already existed" grep -qx 'elevator=bfq' "$r/etc/ncz/performance.conf"

# A row whose name merely STARTS with the key is a different setting and must
# survive untouched.
r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)
mkdir -p "$r/etc/ncz"
printf '%s\n' 'schedulerx=keep' > "$r/etc/ncz/performance.conf"
run_hook "$r" amd64
check "a row whose name starts with the key survives" grep -qx 'schedulerx=keep' "$r/etc/ncz/performance.conf"

# The wrapper must not truncate the file either: it goes through the same one
# writer, so a foreign key and a comment survive a "scheduler on".
r=$(mkroot amd64 desktop next 7.4.0-rc5-x ko amd64)
mkdir -p "$r/etc/ncz"
printf '%s\n' '# keep me' 'elevator=bfq' > "$r/etc/ncz/performance.conf"
printf '#!/bin/sh\necho "busctl $*" >> "$CALL_LOG"\ncase "$1" in get-property) echo "b true";; esac\n' > "$tmp/bin/busctl"
printf '#!/bin/sh\necho 7.4.0-rc5-x\n' > "$tmp/bin/uname"
printf '#!/bin/sh\necho 0\n' > "$tmp/bin/id"
chmod +x "$tmp/bin/busctl" "$tmp/bin/uname" "$tmp/bin/id"
env PATH="$tmp/bin:$PATH" \
    NCZ_PERFORMANCE_CONF="$r/etc/ncz/performance.conf" \
    NCZ_PERF_CONF_LIB="$PERF_LIB" \
    NCZ_PERFORMANCE_ROOT="$r" \
    sh "$ASSETS/ncz-performance" scheduler on >/dev/null 2>&1
check "the wrapper keeps a foreign key" grep -qx 'elevator=bfq' "$r/etc/ncz/performance.conf"
check "the wrapper keeps a comment" grep -qx '# keep me' "$r/etc/ncz/performance.conf"
check "the wrapper writes exactly one scheduler row" bash -c 'test "$(grep -c "^scheduler=" "$1")" = 1' _ "$r/etc/ncz/performance.conf"

# The hook reads the BUILD_VARIANT FILE, which is what the installer writes
# (preseed/late.sh), not only the environment variable.
r=$(mkroot amd64 server next 7.4.0-rc5-x ko amd64)
run_hook "$r" amd64 desktop
check "a server BUILD_VARIANT file skips the desktop-only setup" test ! -e "$r/etc/ncz/performance.conf"

# --- ncz-performance asks the service; it never loads modules or flips units for on/off ---
perf() {  # perf KERNEL MODULE(yes|no) ARGS... ; runs the tool with stubs, prints its output
    local kernel="$1" module="$2"; shift 2
    local pr="$tmp/perf-root"
    rm -rf "$pr"; mkdir -p "$pr/lib/modules/$kernel" "$pr/etc/ncz"
    [ "$module" = no ] || printf '%s\n' 'kernel/drivers/misc/sinty_scheduler/sinty_scheduler.ko.zst:' > "$pr/lib/modules/$kernel/modules.dep"
    printf '%s\n' '# keep me' 'scheduler_service=enabled' 'scheduler=off' > "$pr/etc/ncz/performance.conf"
    printf '#!/bin/sh\necho %s\n' "$kernel" > "$tmp/bin/uname"
    printf '#!/bin/sh\necho 0\n' > "$tmp/bin/id"
    chmod +x "$tmp/bin/uname" "$tmp/bin/id"
    : > "$CALL_LOG"
    PATH="$tmp/bin:$PATH" NCZ_PERFORMANCE_ROOT="$pr" NCZ_PERFORMANCE_CONF="$pr/etc/ncz/performance.conf" \
        NCZ_PERF_CONF_LIB="$PERF_LIB" \
        sh "$ASSETS/ncz-performance" "$@"
}
out=$(perf 7.3.7-t2-ncz yes scheduler status); rc=$?
if [ "$rc" = 3 ] && [ ! -s "$CALL_LOG" ]; then ok "ncz-performance on 7.3.x: unavailable (exit 3), service not contacted"; else bad "ncz-performance on 7.3.x: rc=$rc out=$out"; fi
out=$(perf 7.4.0-rc5-t2-ncz no scheduler on); rc=$?
if [ "$rc" = 3 ] && [ ! -s "$CALL_LOG" ]; then ok "ncz-performance on 7.4 without the module: unavailable (exit 3)"; else bad "ncz-performance without module: rc=$rc out=$out"; fi
perf 7.4.0-rc5-t2-ncz yes scheduler on >/dev/null; rc=$?
if [ "$rc" = 0 ] && grep -q '^busctl call .*dev.sinty.Scheduler /dev/sinty/Scheduler dev.sinty.Scheduler1 SetEnabled b true$' "$CALL_LOG" \
   && ! grep -Eq '^(systemctl|modprobe) ' "$CALL_LOG" \
   && [ "$(cat "$tmp/perf-root/etc/ncz/performance.conf")" = "$(printf '%s\n' '# keep me' 'scheduler_service=enabled' 'scheduler=on')" ]; then
    ok "ncz-performance scheduler on: SetEnabled(true) over D-Bus, key recorded, other lines kept"
else bad "ncz-performance scheduler on: rc=$rc calls=$(cat "$CALL_LOG")"; fi
perf 7.4.0-rc5-t2-ncz yes scheduler off --dry-run >/dev/null; rc=$?
if [ "$rc" = 0 ] && [ ! -s "$CALL_LOG" ] && grep -qx 'scheduler=off' "$tmp/perf-root/etc/ncz/performance.conf"; then ok "ncz-performance --dry-run calls nothing"; else bad "ncz-performance --dry-run acted"; fi
printf '#!/bin/sh\necho "busctl $*" >> "$CALL_LOG"\ncase "$1" in get-property) echo "b true";; esac\n' > "$tmp/bin/busctl"
perf 7.4.0-rc5-t2-ncz yes service disable >/dev/null; rc=$?
first=$(sed -n 1,2p "$CALL_LOG" | tr '\n' '|')
if [ "$rc" = 0 ] && printf '%s' "$first" | grep -q 'get-property.*|busctl call .*SetEnabled b false|' \
   && grep -q '^systemctl disable --now sinty-schedd.service$' "$CALL_LOG" && grep -q '^systemctl mask sinty-schedd.service$' "$CALL_LOG" \
   && grep -qx 'scheduler_service=disabled' "$tmp/perf-root/etc/ncz/performance.conf"; then
    ok "ncz-performance service disable: scheduler switched off first, then unit disabled and masked"
else bad "ncz-performance service disable: rc=$rc calls=$(tr '\n' '|' < "$CALL_LOG")"; fi

echo "sinty-scheduler: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
