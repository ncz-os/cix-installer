#!/bin/bash
# shellcheck disable=SC2015
# test-gpu-accel-rocm-sim.sh -- the AMD ROCm path of post-install/54-gpu-accel.sh
# simulates its apt transaction first and installs nothing when the simulation
# fails or would remove a package.
#
# The defect (2026-12-23): on an AMD GPU the hook ran `apt-get install -y` for
# the ROCm packages from the live Debian suite with no simulation. The suite
# moves on after the image snapshot, so a dependency conflict could remove
# installed packages on the one path the KVM gate never runs (it needs an AMD
# GPU). The Intel and T2 firmware paths already simulate and refuse removals.
#
# Runs the real hook against a fake sysfs PCI tree with stub commands.
# Run: bash build/test-gpu-accel-rocm-sim.sh      Exit 0 = pass, 1 = fail.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="${NCZ_TEST_ROOT:-$(cd "$HERE/.." && pwd)}"
W="$(mktemp -d)" && [ -d "$W" ] || { echo "cannot create a scratch dir"; exit 2; }
trap 'rm -rf "$W"' EXIT
PASS=0; FAIL=0
ok()  { echo "  PASS  $1"; PASS=$((PASS + 1)); }
nok() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); [ -z "${2:-}" ] || tail -8 "$2" | sed 's/^/        /'; }

PKGS="rocminfo rocm-smi rocm-opencl-icd rocm-device-libs-21 libamdhip64-6 hipcc rocm-cmake"
# mkbox BOX: the hook with its absolute paths moved into BOX, an AMD display controller, stub commands
mkbox() {
    local b="$1"
    rm -rf "$b"; mkdir -p "$b/post-install/lib" "$b/bin" "$b/log" "$b/pci/0000:03:00.0"
    cp "$ROOT/post-install/lib/"*.sh "$b/post-install/lib/"
    sed -e "s#/var/lib/ncz#$b/var/lib/ncz#g" -e "s#/etc/#$b/etc/#g" -e "s#/var/log#$b/log#g" \
        -e "s#/usr/local/lib/cix-installer#$b/meta#g" -e "s#/usr/local/sbin#$b/sbin#g" \
        -e "s#/usr/share/keyrings#$b/keyrings#g" \
        "$ROOT/post-install/54-gpu-accel.sh" > "$b/post-install/54-gpu-accel.sh"
    printf '0x030000\n' > "$b/pci/0000:03:00.0/class"      # VGA controller
    printf '0x1002\n'   > "$b/pci/0000:03:00.0/vendor"     # AMD/ATI
    printf '0x7340\n'   > "$b/pci/0000:03:00.0/device"     # Navi 14, the MacBookPro16,1 panel GPU
    printf '#!/bin/bash\n[ "$1" = --print-architecture ] && echo amd64\nexit 0\n' > "$b/bin/dpkg"
    # apt-get: records every call; a simulation (-s) prints $BOX/sim.out and exits $BOX/sim.rc
    cat > "$b/bin/apt-get" <<SH
#!/bin/bash
echo "\$*" >> "$b/apt.calls"
case " \$* " in
    *" -s "*) cat "$b/sim.out" 2>/dev/null; exit "\$(cat "$b/sim.rc" 2>/dev/null || echo 0)" ;;
esac
exit 0
SH
    for c in gpg lspci; do printf '#!/bin/bash\nexit 0\n' > "$b/bin/$c"; done
    printf '#!/bin/bash\nexit 7\n' > "$b/bin/curl"
    chmod +x "$b/bin/"*
}
run54() {
    env PATH="$1/bin:$PATH" NCZ_TARGET_ARCH=amd64 NCZ_SKIP_CUDA=1 NCZ_PCI_DEVICES_ROOT="$1/pci" NCZ_GPU_PROBE_TIMEOUT=2 \
        timeout -k 5 120 bash "$1/post-install/54-gpu-accel.sh" > "$1/out" 2>&1
    echo $? > "$1/rc"
}
sim_calls()  { grep -c -- "^install -s -y --no-install-recommends $PKGS\$" "$1/apt.calls" 2>/dev/null; }
real_calls() { grep -c -- "^install -y --no-install-recommends $PKGS\$" "$1/apt.calls" 2>/dev/null; }
rocm_any()   { grep 'rocminfo' "$1/apt.calls" 2>/dev/null | grep -vc -- ' -s '; }

echo "=== 1. a clean simulation is followed by the real install ==="
B="$W/clean"; mkbox "$B"
printf 'Inst rocminfo (6.4 Debian:forky [amd64])\nConf rocminfo (6.4 Debian:forky [amd64])\n' > "$B/sim.out"
run54 "$B"
grep -q 'AMD GPU detected' "$B/out" || nok "fixture: the AMD path did not run" "$B/out"
[ "$(sim_calls "$B")" = 1 ] && ok "the ROCm transaction is simulated once, with the real install's arguments" \
    || nok "no simulation of the ROCm transaction (apt-get install -s)" "$B/apt.calls"
[ "$(real_calls "$B")" = 1 ] && ok "a clean simulation is followed by one real install" || nok "real install missing after a clean simulation" "$B/apt.calls"
if [ "$(sim_calls "$B")" = 1 ] && [ "$(real_calls "$B")" = 1 ] &&
   [ "$(grep -n -- ' -s ' "$B/apt.calls" | grep rocminfo | cut -d: -f1)" -lt "$(grep -n -- "^install -y " "$B/apt.calls" | grep rocminfo | cut -d: -f1)" ]; then
    ok "the simulation runs before the install"
else nok "the simulation does not precede the install" "$B/apt.calls"; fi
grep -q 'Debian-native ROCm packages installed' "$B/out" && ok "success is reported" || nok "success not reported" "$B/out"

echo "=== 2. a simulation that would remove packages installs nothing ==="
B="$W/remv"; mkbox "$B"
printf 'Remv libllvm19 [1:19.1.7-3]\nRemv mesa-vulkan-drivers [25.2.6-1]\nInst rocminfo (6.4 Debian:forky [amd64])\n' > "$B/sim.out"
run54 "$B"
[ "$(rocm_any "$B")" = 0 ] && ok "no real ROCm install when the simulation removes packages" \
    || nok "ROCm was installed although the simulation removes packages" "$B/apt.calls"
grep -q 'would remove 2 package(s); ROCm packages not installed' "$B/out" && grep -q 'Remv mesa-vulkan-drivers' "$B/out" \
    && ok "the refusal names the count and the packages" || nok "refusal not reported" "$B/out"
[ "$(cat "$B/rc")" = 0 ] && ok "the hook still finishes (rc 0): ROCm is optional" || nok "hook rc=$(cat "$B/rc")" "$B/out"

echo "=== 3. a failed simulation installs nothing ==="
B="$W/simfail"; mkbox "$B"
printf 'E: Unable to correct problems, you have held broken packages.\n' > "$B/sim.out"; echo 100 > "$B/sim.rc"
run54 "$B"
[ "$(rocm_any "$B")" = 0 ] && ok "no real ROCm install when the simulation fails" \
    || nok "ROCm was installed although the simulation failed" "$B/apt.calls"
grep -q 'ROCm install simulation failed (rc=100)' "$B/out" && ok "the failed simulation is reported with its exit status" \
    || nok "failed simulation not reported" "$B/out"

echo "=== 4. no force or unauthenticated options on either call ==="
if grep rocminfo "$W/clean/apt.calls" | grep -Eq -- '--force|--allow-(unauthenticated|downgrades|remove-essential|change-held-packages)|AllowUnauthenticated'; then
    nok "a ROCm apt call carries a force/unauthenticated option" "$W/clean/apt.calls"
else ok "ROCm apt calls carry no force or unauthenticated option"; fi

echo "----"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
