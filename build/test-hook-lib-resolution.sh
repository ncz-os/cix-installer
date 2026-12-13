#!/bin/bash
# test-hook-lib-resolution.sh -- every post-install hook that sources build/lib/kernel-lines.sh must
# have at least one lookup path that build/lib/stage-hook-libs.sh really stages (kvm-gate 2026-11-24:
# 56-t2-dkms.sh looked ONLY at post-install/lib/kernel-lines.sh, which nothing staged, and aborted
# the amd64 install). The hook's candidate paths are evaluated statically with the run-time variables
# mapped onto the installed layout (/usr/local/lib/cix-installer).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS  $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; }
# shellcheck source=lib/stage-hook-libs.sh
. "$ROOT/build/lib/stage-hook-libs.sh"
STAGED="${NCZ_HOOK_LIB_STAGED_OVERRIDE:-$NCZ_HOOK_LIB_STAGED}"

resolve() {  # <staged-list> <hook-file...>: prints "FAIL <hook> <candidates>" lines for unresolvable hooks
    local staged="$1"; shift
    python3 -I - "$staged" "$@" <<'PY'
import os, re, sys
meta = "/usr/local/lib/cix-installer"
staged = {os.path.normpath(meta + "/" + p) for p in sys.argv[1].split()}
subs = {"$HERE": meta + "/post-install", "${HERE}": meta + "/post-install",
        "$_here": meta + "/post-install", "$_hook_dir": meta + "/post-install",
        "$SCRIPT_DIR": meta + "/post-install", '$(dirname "$0")': meta + "/post-install",
        "$INSTALLER_META": meta, "${INSTALLER_META}": meta, "$_meta": meta}
tok = re.compile(r"""[^\s'"=]*kernel-lines\.sh[^\s'"}]*""")
for hook in sys.argv[2:]:
    cands = set()
    for line in open(hook, encoding="utf-8", errors="replace"):
        if line.lstrip().startswith("#") or "kernel-lines.sh" not in line:
            continue
        for m in tok.finditer(line):
            t = m.group(0)
            t = re.sub(r"^\$\{[A-Za-z_]+:-", "", t).rstrip("}")
            for k, v in sorted(subs.items(), key=lambda kv: -len(kv[0])):
                t = t.replace(k, v)
            if t.startswith("/") and "$" not in t:
                cands.add(os.path.normpath(t))
    if cands and not (cands & staged):
        print("FAIL", hook, " ".join(sorted(cands)))
PY
}

hooks=$(grep -l "kernel-lines\.sh" "$ROOT"/post-install/*.sh 2>/dev/null)
[ -n "$hooks" ] && ok "found hooks that source the kernel-lines helper ($(echo "$hooks" | wc -l | tr -d ' '))" || bad "no hook references kernel-lines.sh"
# shellcheck disable=SC2086
out="$(resolve "$STAGED" $hooks)"
[ -z "$out" ] && ok "every hook has a lookup path that stage-hook-libs stages" || bad "unresolvable hook(s): $out"

# negative controls: the detector must fire
T="$(mktemp -d "${TMPDIR:-$HOME}/.hook-lib-res.XXXXXX")"; trap 'rm -rf "$T"' EXIT
printf '_kl="${NCZ_KERNEL_LINES_LIB:-$_hook_dir/lib/kernel-lines.sh}"\n. "$_kl"\n' > "$T/only-hook-lib.sh"
out="$(resolve "build/lib/kernel-lines.sh assets/kernel/KERNEL-LINES" "$T/only-hook-lib.sh")"
[ -n "$out" ] && ok "a hook that looks only at post-install/lib fails when that path is not staged (the 56-t2-dkms state)" || bad "detector did not fire on the single-path hook"
out="$(resolve "$NCZ_HOOK_LIB_STAGED" "$T/only-hook-lib.sh")"
[ -z "$out" ] && ok "the same hook resolves once post-install/lib is staged" || bad "staged post-install/lib not recognised: $out"
printf '_kl=/opt/elsewhere/kernel-lines.sh\n. "$_kl"\n' > "$T/elsewhere.sh"
out="$(resolve "$NCZ_HOOK_LIB_STAGED" "$T/elsewhere.sh")"
[ -n "$out" ] && ok "a hook pointing at an unstaged path fails" || bad "detector missed an unstaged path"
# the staging itself covers both locations
C="$T/chroot"; mkdir -p "$C"
ncz_stage_hook_libs "$ROOT" "$C" || bad "stage failed"
miss=""; for p in $NCZ_HOOK_LIB_STAGED; do [ -s "$C/usr/local/lib/cix-installer/$p" ] || miss="$miss $p"; done
[ -z "$miss" ] && ok "ncz_stage_hook_libs creates every listed path" || bad "stage did not create:$miss"
echo "hook-lib-resolution tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
