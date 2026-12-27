#!/bin/bash
# build/verify-singularity-payload.sh --arch ARCH --payload-deb F --plugin-deb F
#
# Offline check that a built Singularity payload deb and the settings plugin deb are
# the ones the tree pins:
#   1. the payload deb's sha256 and file name are the row in manifests/singularity-payload.tsv
#      and its sha256 is the singularity_payload_sha256_<arch> value in manifests/determinism.pin;
#   2. the payload version is the one the plugin lock names (NCZ_SSPLUGIN_PAYLOAD_<arch>);
#   3. the pinned upstream commits are well formed and every patch queue applies to them
#      (build/singularity-pins.sh validate + check-patches);
#   4. the plugin deb matches the lock and links the payload's libsingularity
#      (build/check-ssplugin-abi.sh);
#   5. the helper names the plugins look up in PATH are installed by hook 45;
#   6. the installed desktop schema carries the settings-page-usage and
#      animated-icons keys (the settings quick-jump tiles and the animated-icons
#      switch), failing closed if either is missing.
# Exit: 0 all pass, 1 a check failed, 2 bad invocation.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARCH=""; PAYLOAD_DEB=""; PLUGIN_DEB=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --arch) ARCH="${2:-}"; shift 2 ;;
        --payload-deb) PAYLOAD_DEB="${2:-}"; shift 2 ;;
        --plugin-deb) PLUGIN_DEB="${2:-}"; shift 2 ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "unknown argument $1" >&2; exit 2 ;;
    esac
done
case "$ARCH" in amd64|arm64) ;; *) echo "--arch amd64|arm64 required" >&2; exit 2 ;; esac
[ -s "$PAYLOAD_DEB" ] && [ -s "$PLUGIN_DEB" ] || { echo "--payload-deb and --plugin-deb must name files" >&2; exit 2; }
fail=0
ok() { echo "[verify-payload] OK   $*"; }
bad() { echo "[verify-payload] FAIL $*" >&2; fail=1; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

row="$(awk -F'\t' -v a="$ARCH" '$1==a{print}' "$ROOT/manifests/singularity-payload.tsv" | tail -1)"
want_sha="$(echo "$row" | cut -f2)"; want_name="$(echo "$row" | cut -f3)"
got_sha="$(sha "$PAYLOAD_DEB")"
[ "$got_sha" = "$want_sha" ] && ok "payload deb sha256 $got_sha is the manifest row" || bad "payload deb sha256 $got_sha != manifest $want_sha"
[ "$(basename "$PAYLOAD_DEB")" = "$want_name" ] && ok "payload deb name $want_name" || bad "payload deb name $(basename "$PAYLOAD_DEB") != $want_name"
pin="$(awk -F'\t' -v k="singularity_payload_sha256_$ARCH" '$1==k{print $2}' "$ROOT/manifests/determinism.pin")"
[ "$pin" = "$got_sha" ] && ok "determinism.pin carries the payload sha256" || bad "determinism.pin payload sha256 '$pin' != $got_sha"
pver="$(dpkg-deb -f "$PAYLOAD_DEB" Version)"
case "$want_name" in *"_${pver}_${ARCH}.deb") ok "package Version $pver matches the file name" ;; *) bad "package Version $pver does not match $want_name" ;; esac
lockver="$(sed -n "s/^NCZ_SSPLUGIN_PAYLOAD_${ARCH}=//p" "$ROOT/post-install/lib/ncz-screensavers-plugin.lock")"
# A newer payload with byte-identical libsingularity is accepted, by the same
# rule the installer applies (post-install/lib/ncz-ssplugin-install.sh).
# libsingularity.so.0 is a link to the versioned file: hash what it names.
_ldir="$(mktemp -d "${TMPDIR:-/var/tmp}/verify-payload.XXXXXX")"
dpkg-deb --fsys-tarfile "$PAYLOAD_DEB" 2>/dev/null \
    | tar -x -C "$_ldir" --wildcards './opt/singularity/lib/libsingularity.so*' 2>/dev/null
_lib="$_ldir/opt/singularity/lib/libsingularity.so.0"
libsha=""
[ -f "$_lib" ] && libsha="$(sha256sum "$_lib" | cut -d' ' -f1)"
rm -rf "$_ldir"
# shellcheck source=../post-install/lib/ncz-ssplugin-install.sh
if verdict="$(. "$ROOT/post-install/lib/ncz-ssplugin-install.sh"
              ssplugin_load_lock "$ROOT/post-install/lib/ncz-screensavers-plugin.lock" "$ARCH" >&2 \
                  && ssplugin_abi_verdict "$pver" "$libsha")"; then
    ok "plugin lock accepts payload $pver ($verdict)"
else
    bad "plugin lock names payload '$lockver', payload is $pver and libsingularity differs"
fi
if bash "$ROOT/build/singularity-pins.sh" validate >/dev/null 2>&1; then ok "upstream pins well formed, every queue pinned"; else bad "singularity-pins.sh validate"; fi
if bash "$ROOT/build/singularity-pins.sh" check-patches >/dev/null 2>&1; then ok "every patch queue applies to its pinned commit"; else bad "singularity-pins.sh check-patches"; fi
if bash "$ROOT/build/check-ssplugin-abi.sh" --arch "$ARCH" --plugin-deb "$PLUGIN_DEB" --payload-deb "$PAYLOAD_DEB" >/dev/null 2>&1; then ok "plugin deb matches the lock and links this payload's libsingularity"; else bad "check-ssplugin-abi.sh"; fi
for n in bing ocs; do
    grep -q "ln -sf ncz-wallpaper-$n /usr/local/bin/singularity-wallpaper-$n" "$ROOT/post-install/45-wallpaper-rotator.sh" \
        && ok "hook 45 installs singularity-wallpaper-$n" || bad "hook 45 does not install singularity-wallpaper-$n"
done
# the payload must carry the helper-name lookup of the new plugin head
if dpkg-deb --fsys-tarfile "$PAYLOAD_DEB" | tar -xO --wildcards './opt/singularity/lib/singularity/plugins/wallpapers-bing/*.so' 2>/dev/null | grep -a >/dev/null 'singularity-wallpaper-bing'; then
    ok "wallpapers-bing plugin looks up singularity-wallpaper-bing"
else
    bad "wallpapers-bing plugin in the payload does not name singularity-wallpaper-bing"
fi
# the settings quick-jump tiles, the Screensaver and Lock tile and the animated
# icons switch must be visible in the installed tree: the desktop schema has to
# carry the settings-page-usage key (the quick-jump tile ids are its page
# entries) and the animated-icons key the shell switch binds to. Both are read
# from the schema XML the payload installs, and this check fails closed: a
# missing key is a missing tile or a dead switch on the deployed image.
check_settings_schema_keys() {
    # $1 = schema XML text. Emits a pass/fail line per required key and returns
    # nonzero if any is missing (fail closed, including on an empty payload).
    # XML-aware: only <key name=...> elements inside the dev.sinty.desktop
    # <schema> count. A grep over the raw XML was satisfied by the name in a
    # comment or on a non-key element, and keys declared under a different
    # schema id do not back this schema's settings either.
    local xml="$1" key names rc=0
    if [ -z "$xml" ]; then
        echo "MISSING dev.sinty.desktop.gschema.xml: settings quick-jump tiles and the animated-icons switch cannot be verified"
        return 1
    fi
    if ! names="$(printf '%s' "$xml" | python3 -c '
import sys, xml.etree.ElementTree as ET
try:
    root = ET.fromstring(sys.stdin.read())
except ET.ParseError:
    sys.exit(1)
for schema in root.iter("schema"):
    if schema.get("id") != "dev.sinty.desktop":
        continue
    for k in schema.findall("key"):
        n = k.get("name")
        if n:
            print(n)
')"; then
        echo "MISSING dev.sinty.desktop.gschema.xml: schema XML does not parse, keys cannot be verified"
        return 1
    fi
    for key in settings-page-usage animated-icons; do
        if printf '%s\n' "$names" | grep -qxF "$key"; then
            echo "OK $key"
        else
            echo "MISSING $key: settings quick-jump tiles or the animated-icons switch would be absent"
            rc=1
        fi
    done
    return "$rc"
}
schema_xml="$(dpkg-deb --fsys-tarfile "$PAYLOAD_DEB" 2>/dev/null \
    | tar -xO --wildcards './opt/singularity/share/glib-2.0/schemas/dev.sinty.desktop.gschema.xml' 2>/dev/null)"
if schema_report="$(check_settings_schema_keys "$schema_xml")"; then
    ok "desktop schema carries settings-page-usage and animated-icons"
else
    while IFS= read -r line; do bad "desktop schema $line"; done <<< "$schema_report"
fi
[ "$fail" = 0 ] && echo "[verify-payload] PASS ($ARCH)" || echo "[verify-payload] FAILED ($ARCH)" >&2
exit "$fail"
