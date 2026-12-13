#!/bin/bash
# ncz-agent-cli - on-demand NCZ agent stack installer/manager.
#
# The OS installer must not stage or activate the agent stack. This helper is
# installed by 46-ncz-cli.sh and performs all Podman/quadlet/env setup only
# when an operator explicitly runs `ncz agent install`.
set +e

AGENTS="zeroclaw openclaw hermes portainer"
QUADLET_TEMPLATES=/usr/share/ncz/quadlets
QUADLET_ACTIVE=/etc/containers/systemd
SENTINEL_DIR=/var/lib/ncz
IMAGE_DIR=/var/lib/ncz/agent-images
MANIFEST=/usr/share/ncz/agent-images.manifest
NCZ_PRODUCT_NAME="NCZ-OS"
NCZ_RELEASE_VERSION="unknown"
NCZ_RELEASE_CODENAME=""
[ -s /etc/cix-installer/RELEASE ] && . /etc/cix-installer/RELEASE
NCZ_RELEASE_LABEL="$NCZ_PRODUCT_NAME $NCZ_RELEASE_VERSION"
[ -n "$NCZ_RELEASE_CODENAME" ] && \
    NCZ_RELEASE_LABEL="$NCZ_RELEASE_LABEL \"$NCZ_RELEASE_CODENAME\""
# A Magnetar Server install names its edition (post-install/lib/ncz-brand.sh).
if [ -r /usr/local/lib/cix-installer/post-install/lib/ncz-brand.sh ] \
   && . /usr/local/lib/cix-installer/post-install/lib/ncz-brand.sh \
   && [ "$(ncz_brand_medium_variant /usr/local/lib/cix-installer)" = server ]; then
    NCZ_RELEASE_LABEL=$(ncz_brand_label server "$NCZ_RELEASE_LABEL" "$NCZ_PRODUCT_NAME" "$NCZ_RELEASE_VERSION")
fi

# The system group for files shared with the agents (tokens, env files under /etc/ncz). It is NEVER named "ncz":
# that is the installer's login name, and a group of that name makes adduser refuse the account (first hardware
# install, 2026-11-24: no regular user, the greeter showed the literal "user"). The leading underscore also keeps it
# out of adduser's NAME_REGEX, so a person can never type it as a login. Legacy installs carry root-owned files in
# group "ncz": those move to the new group; the legacy group is never renamed or removed (on those hosts it can be
# the login's private group). Same text in post-install/46-ncz-cli.sh and assets/ncz-cli.sh
# (parity asserted by build/test-ncz-sys-group.sh).
NCZ_SYS_GROUP=_ncz
ncz_sys_group_ensure() {
    getent group "$NCZ_SYS_GROUP" >/dev/null 2>&1 || groupadd -r "$NCZ_SYS_GROUP" 2>/dev/null || true
    if getent group ncz >/dev/null 2>&1; then
        local d
        for d in ${NCZ_SYS_GROUP_DIRS:-/etc/ncz /var/lib/ncz}; do   # (the override is for tests)
            [ -d "$d" ] || continue
            find "$d" -xdev -group ncz -user root -exec chgrp "$NCZ_SYS_GROUP" {} + 2>/dev/null || true
        done
    fi
}

declare -A AGENT_IMAGE
AGENT_IMAGE[zeroclaw]='ghcr.io/zeroclaw-labs/zeroclaw:latest'
AGENT_IMAGE[openclaw]='ghcr.io/openclaw/openclaw@sha256:06b4f3dfa3c88d49c92e99d635dc62053d4afd045d6220e811dff6190040f3de'
AGENT_IMAGE[hermes]='docker.io/nousresearch/hermes-agent@sha256:aa60e7483a6fad26eee233d2498d4f2b4223bf9d8990e3b07017f19b6ba7b6fe'
AGENT_IMAGE[portainer]='docker.io/portainer/portainer-ce:lts'

declare -A AGENT_DESC
AGENT_DESC[zeroclaw]='ZeroClaw daemon - gateway + agents (~109 MB)'
AGENT_DESC[openclaw]='OpenClaw upstream OSS (~756 MB)'
AGENT_DESC[hermes]='Hermes Agent - NousResearch (~2.55 GB, slowest)'
AGENT_DESC[portainer]='Portainer CE - container management web UI (~50 MB)'

declare -A AGENT_PORT
AGENT_PORT[zeroclaw]=42617
AGENT_PORT[openclaw]=18789
AGENT_PORT[hermes]=8642
AGENT_PORT[portainer]=9000

declare -A AGENT_DNAME
AGENT_DNAME[zeroclaw]=ZeroClaw
AGENT_DNAME[openclaw]=OpenClaw
AGENT_DNAME[hermes]=Hermes
AGENT_DNAME[portainer]=Portainer

require_root() {
    if [ "$EUID" -ne 0 ]; then
        echo "This action needs root. Re-run with sudo:"
        echo "  sudo ncz $*"
        exit 1
    fi
}

agent_valid() {
    case "$1" in zeroclaw|openclaw|hermes|portainer) return 0 ;; *) return 1 ;; esac
}

asset_dir() {
    for d in /usr/local/lib/cix-installer/assets/agent-stack /cdrom/ncz-payload/assets/agent-stack; do
        [ -d "$d" ] && { echo "$d"; return 0; }
    done
    return 1
}

ncz_install_agent_loader() {
    local sbin="${NCZ_SBIN_DIR:-/usr/local/sbin}"
    local unitdir="${NCZ_UNIT_DIR:-/etc/systemd/system}"
    install -d "$sbin" "$unitdir" || return 1
    cat > "$sbin/ncz-load-agent-images" <<'LOADSCRIPT' || return 1
#!/bin/bash
set -uo pipefail
MANIFEST=/usr/share/ncz/agent-images.manifest
IMAGE_DIR=/var/lib/ncz/agent-images
PODMAN=/usr/bin/podman
rc=0
[ -x "$PODMAN" ] || { echo "[agent-images] ERROR: podman missing"; exit 1; }
[ -f "$MANIFEST" ] || { echo "[agent-images] ERROR: manifest missing: $MANIFEST"; exit 1; }
while IFS='|' read -r agent image tarball; do
    case "$agent" in ""|\#*) continue ;; esac
    "$PODMAN" image exists "$image" 2>/dev/null && { echo "[agent-images] $agent already present"; continue; }
    case "$tarball" in /*) path="$tarball" ;; *) path="$IMAGE_DIR/$tarball" ;; esac
    if [ -f "$path" ]; then
        "$PODMAN" load -i "$path" || rc=1
    else
        echo "[agent-images] $agent: no local OCI tarball"
    fi
done < "$MANIFEST"
exit "$rc"
LOADSCRIPT
    chmod 0755 "$sbin/ncz-load-agent-images" || return 1
    # Unquoted heredoc: ExecStart must follow $sbin so a sandbox install
    # (NCZ_SBIN_DIR override) produces a unit that points at the script it
    # actually installed. No other line in the unit contains $ or backticks.
    cat > "$unitdir/ncz-load-agent-images.service" <<UNIT || return 1
[Unit]
Description=Load locally staged NCZ agent container images
Documentation=man:podman-load(1)
ConditionPathExists=/var/lib/ncz/agent-images

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=180
ExecStart=${sbin}/ncz-load-agent-images
UNIT
    chmod 0644 "$unitdir/ncz-load-agent-images.service" || return 1
    # -f replaces a stale real file or an invalid stub left by earlier
    # rename builds; -n never dereferences an existing symlink-to-directory.
    ln -sfn ncz-load-agent-images.service "$unitdir/nclawzero-load-agent-images.service" || return 1
}

agent_bootstrap() {
    require_root agent install "$@"

    if ! command -v podman >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            podman crun conmon netavark aardvark-dns catatonit librsvg2-bin whiptail
    fi

    if [ ! -f /etc/containers/storage.conf ]; then
        mkdir -p /etc/containers
        cat > /etc/containers/storage.conf <<'STORAGECONF'
[storage]
driver = "overlay"
STORAGECONF
    fi

    mkdir -p "$QUADLET_TEMPLATES" "$QUADLET_ACTIVE" "$IMAGE_DIR" "$SENTINEL_DIR" \
             /usr/local/sbin /etc/systemd/system /etc/ncz

    ASSETS=$(asset_dir)
    if [ -n "$ASSETS" ]; then
        cp -a "$ASSETS"/*.container "$QUADLET_TEMPLATES"/ 2>/dev/null || true
        cp -a "$ASSETS"/*.network "$QUADLET_TEMPLATES"/ 2>/dev/null || true
    else
        echo "WARN: agent-stack assets missing; quadlet templates will be absent" >&2
    fi

    rm -f /etc/systemd/system/portainer-bootstrap.service \
          /etc/systemd/system/{default,multi-user}.target.wants/portainer-bootstrap.service

    ncz_sys_group_ensure
    cat > /etc/ncz/agent-env.sample <<'ENV'
# /etc/ncz/agent-env - API keys for zeroclaw/openclaw/hermes/nemoclaw
# Edit, then: sudo ncz agent restart <name>
TOGETHER_API_KEY=
GROQ_API_KEY=
GOOGLE_API_KEY=
GEMINI_API_KEY=
ANTHROPIC_API_KEY=
OPENAI_API_KEY=
PERPLEXITY_API_KEY=
NVIDIA_API_KEY=
MISTRAL_API_KEY=
ENV
    chmod 0644 /etc/ncz/agent-env.sample
    if [ ! -f /etc/ncz/agent-env ]; then
        cp /etc/ncz/agent-env.sample /etc/ncz/agent-env
    fi
    chmod 0640 /etc/ncz/agent-env 2>/dev/null || true
    chgrp "$NCZ_SYS_GROUP" /etc/ncz/agent-env 2>/dev/null || true

    mkdir -p /var/lib/ncz/openclaw-home
    chown -R 1000:1000 /var/lib/ncz/openclaw-home 2>/dev/null || true
    if [ ! -f /var/lib/ncz/openclaw-home/openclaw.json ]; then
        cat > /var/lib/ncz/openclaw-home/openclaw.json <<'OPENCLAW'
{ "gateway": { "bind": "lan" } }
OPENCLAW
        chown 1000:1000 /var/lib/ncz/openclaw-home/openclaw.json 2>/dev/null || true
    fi

    for d in /usr/local/lib/cix-installer/assets/agent-images /cdrom/ncz-payload/assets/agent-images; do
        [ -d "$d" ] && cp -an "$d"/. "$IMAGE_DIR"/ 2>/dev/null || true
    done

    mkdir -p "$(dirname "$MANIFEST")"
    cat > "$MANIFEST" <<'MANIFEST_EOF'
# Offline-staging manifest. No agent is auto-installed or auto-started.
# `ncz agent install` loads a local OCI tarball first when present, then pulls
# from the registry only if the exact image ref is still absent.
# agent|image-ref|oci-tarball-under-/var/lib/ncz/agent-images
zeroclaw|ghcr.io/zeroclaw-labs/zeroclaw:latest|zeroclaw.oci.tar
MANIFEST_EOF
    chmod 0644 "$MANIFEST"

    ncz_install_agent_loader || echo "WARN: agent-image loader install failed" >&2

    podman volume exists zeroclaw-data 2>/dev/null || podman volume create zeroclaw-data 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
}

load_local_image() {
    local agent="$1" image="${AGENT_IMAGE[$1]}" line tarball path
    [ -f "$MANIFEST" ] || return 1
    line=$(awk -F'|' -v a="$agent" '$1 == a { print $0; exit }' "$MANIFEST")
    [ -n "$line" ] || return 1
    tarball=${line##*|}
    case "$tarball" in /*) path="$tarball" ;; *) path="$IMAGE_DIR/$tarball" ;; esac
    [ -f "$path" ] || return 1
    podman image exists "$image" 2>/dev/null && return 0
    echo "  loading local OCI image: $path"
    podman load -i "$path"
}

ensure_image() {
    local agent="$1" image="${AGENT_IMAGE[$1]}"
    podman image exists "$image" 2>/dev/null && return 0
    load_local_image "$agent" || true
    podman image exists "$image" 2>/dev/null && return 0
    echo "  pulling $image"
    podman pull "$image"
}

is_installed() {
    case "$1" in
        portainer) podman container exists portainer 2>/dev/null ;;
        *) [ -f "$QUADLET_ACTIVE/$1.container" ] ;;
    esac
}

write_launcher() {
    local agent="$1" port="${AGENT_PORT[$1]}" icon name
    case "$agent" in
        zeroclaw) icon=ncz-zeroclaw ;;
        openclaw) icon=ncz-openclaw ;;
        hermes) icon=ncz-hermes ;;
        portainer) icon=portainer ;;
    esac
    name="${AGENT_DNAME[$agent]}"
    mkdir -p /etc/skel/Desktop /usr/share/applications
    cat > "/etc/skel/Desktop/$name.desktop" <<DESKLAUNCH
[Desktop Entry]
Version=1.0
Type=Application
Name=$name
Comment=${AGENT_DESC[$agent]}
Exec=xdg-open http://127.0.0.1:$port/
Icon=$icon
Terminal=false
Categories=Network;
DESKLAUNCH
    chmod 0755 "/etc/skel/Desktop/$name.desktop"
    cp "/etc/skel/Desktop/$name.desktop" "/usr/share/applications/$name.desktop" 2>/dev/null || true
    chmod 0644 "/usr/share/applications/$name.desktop" 2>/dev/null || true
}

remove_launcher() {
    local name="${AGENT_DNAME[$1]}"
    rm -f "/etc/skel/Desktop/$name.desktop" "/usr/share/applications/$name.desktop"
    for d in /home/*; do rm -f "$d/Desktop/$name.desktop" 2>/dev/null; done
}

cmd_agent_install() {
    require_root agent install "$@"
    agent_bootstrap "$@"

    local selected=()
    if [ $# -gt 0 ]; then
        for a in "$@"; do
            case "$a" in
                --all) selected=(zeroclaw openclaw hermes portainer) ;;
                *) agent_valid "$a" && selected+=("$a") || { echo "unknown agent: $a"; exit 2; } ;;
            esac
        done
    elif command -v whiptail >/dev/null 2>&1 && [ -t 0 ]; then
        local choices rc
        choices=$(whiptail --title "NCZ Agent Installer" \
            --checklist "Select agents to install (space toggles, enter confirms):" \
            16 78 5 \
            "zeroclaw" "${AGENT_DESC[zeroclaw]}" OFF \
            "openclaw" "${AGENT_DESC[openclaw]}" OFF \
            "hermes" "${AGENT_DESC[hermes]}" OFF \
            "portainer" "${AGENT_DESC[portainer]}" OFF \
            3>&1 1>&2 2>&3)
        rc=$?
        [ "$rc" -eq 0 ] || { echo "cancelled."; exit 0; }
        eval "selected=($choices)"
    else
        echo "no TTY and no agents specified - try: ncz agent install openclaw hermes"
        exit 2
    fi

    [ "${#selected[@]}" -gt 0 ] || { echo "nothing selected - exiting."; exit 0; }

    local failed=()
    for a in "${selected[@]}"; do
        echo "===== $a ====="
        case "$a" in
            portainer)
                podman volume exists portainer_data 2>/dev/null || podman volume create portainer_data 2>/dev/null
                # Portainer talks to the Podman API through the rootful
                # podman.socket. Enable it first: on a fresh install the unit is
                # inactive and /run/podman/podman.sock is absent, so the bind
                # mount below fails with
                #   Error: statfs /run/podman/podman.sock: no such file or directory
                # and the container never starts (verified on the amd64 test host,
                # 2026-10-13).
                local podman_sock=/run/podman/podman.sock
                if [ ! -S "$podman_sock" ]; then
                    systemctl enable --now podman.socket >/dev/null 2>&1 || true
                fi
                if [ ! -S "$podman_sock" ]; then
                    echo "  portainer needs the Podman API socket; none at $podman_sock."
                    echo "  enable it and re-run: sudo systemctl enable --now podman.socket"
                    failed+=("$a")
                    continue
                fi
                if ensure_image portainer; then
                    podman rm -f portainer 2>/dev/null || true
                    # Network=host: the Cix Sky1 kernel is built without
                    # veth/bridge support, so podman port publishing (-p) fails
                    # there with 'create veth pair: Operation not supported'.
                    # Host networking binds 9000/9443 directly and works on both
                    # arches.
                    podman run -d --name portainer --restart=always \
                        --label NCZ=true \
                        --network host \
                        -v "$podman_sock:/var/run/docker.sock:Z" \
                        -v portainer_data:/data:Z \
                        "${AGENT_IMAGE[portainer]}" && write_launcher portainer || failed+=("$a")
                else
                    failed+=("$a")
                fi
                ;;
            *)
                # IDEMPOTENT INSTALL. `ncz agent install <name>` is documented as
                # safe to re-run: if the image, container quadlet and service
                # are all already present, restart the service (so a fixed
                # config picks up) and re-stamp the desktop shortcut. We do NOT
                # re-pull the image if it already exists locally and matches
                # the ref (ensure_image() handles that), and we do NOT rebuild
                # the quadlet if the active one already points at the same
                # template (we only overwrite if the template is newer).
                if ensure_image "$a" && [ -f "$QUADLET_TEMPLATES/$a.container" ]; then
                    if [ -f "$QUADLET_ACTIVE/$a.container" ] && \
                       [ ! "$QUADLET_TEMPLATES/$a.container" -nt "$QUADLET_ACTIVE/$a.container" ]; then
                        # Template hasn't moved since we staged it — just
                        # ensure the service is up and the launcher exists.
                        :
                    else
                        cp "$QUADLET_TEMPLATES/$a.container" "$QUADLET_ACTIVE/$a.container"
                    fi
                    systemctl daemon-reload
                    systemctl enable "$a.service" >/dev/null 2>&1 || true
                    systemctl restart "$a.service" 2>/dev/null
                    write_launcher "$a"
                else
                    echo "  FAILED - missing image or template for $a"
                    failed+=("$a")
                fi
                ;;
        esac
    done

    [ "${#failed[@]}" -eq 0 ] && touch "$SENTINEL_DIR/.agents-installed"
    update-desktop-database 2>/dev/null || true
    if [ "${#failed[@]}" -gt 0 ]; then
        echo "FAILED: ${failed[*]}"
        exit 1
    fi
    echo "All selected agents installed."
    echo "Edit API keys: sudo nano /etc/ncz/agent-env"
}

cmd_agent_uninstall() {
    require_root agent uninstall "$@"
    [ $# -lt 1 ] && { echo "usage: ncz agent uninstall <name|--all>"; exit 2; }
    local targets=()
    if [ "$1" = "--all" ]; then targets=(zeroclaw openclaw hermes portainer); else targets=("$@"); fi
    for a in "${targets[@]}"; do
        case "$a" in
            portainer)
                # Drop the portainer-bootstrap.service sentinel + unit if
                # present (the operator's ncz-install log shows it is created
                # somewhere else; we leave any service in place unless we
                # know it is the portainer-bootstrap one). Best-effort.
                podman rm -f portainer 2>/dev/null || true
                ;;
            zeroclaw|openclaw|hermes)
                # IDEMPOTENT UNINSTALL: disable + stop + remove the quadlet
                # + remove the container. Each step swallows "not present"
                # so re-running uninstall on an already-uninstalled agent
                # is a clean no-op (no "Unit *.service not loaded" errors).
                systemctl disable "$a.service" 2>/dev/null || true
                systemctl stop "$a.service" 2>/dev/null || true
                rm -f "$QUADLET_ACTIVE/$a.container"
                podman rm -f "$a" 2>/dev/null || true
                ;;
            *) echo "unknown agent: $a"; continue ;;
        esac
        remove_launcher "$a"
        echo "  $a uninstalled"
    done
    # Drop the sentinel only when nothing is left installed; on a partial
    # uninstall (one of many) we leave it alone so a subsequent
    # `ncz agent list` keeps working for the still-installed agents.
    if ! is_installed zeroclaw && ! is_installed openclaw && ! is_installed hermes \
       && ! is_installed portainer; then
        rm -f "$SENTINEL_DIR/.agents-installed"
    fi
    systemctl daemon-reload 2>/dev/null || true
}

cmd_agent_list() {
    printf "%-12s %-15s %s\n" AGENT STATE URL
    for a in zeroclaw openclaw hermes; do
        state=not-installed
        is_installed "$a" && state=$(systemctl is-active "$a.service" 2>/dev/null)
        printf "%-12s %-15s http://127.0.0.1:%s/\n" "$a" "$state" "${AGENT_PORT[$a]}"
    done
    state=not-installed
    # portainer is a plain `podman run` container, not a quadlet unit. A
    # non-root `podman container exists` reads the rootless store and cannot
    # see a rootful container, so fall back to a probe of the published port
    # (host networking, so it is directly on 9000).
    if podman container exists portainer 2>/dev/null; then
        state=$(podman ps --filter name=portainer --format '{{.Status}}' 2>/dev/null | head -1)
    elif curl -fsS --max-time 2 "http://127.0.0.1:${AGENT_PORT[portainer]}/" >/dev/null 2>&1; then
        state="running (port ${AGENT_PORT[portainer]})"
    fi
    [ -n "$state" ] || state=stopped
    printf "%-12s %-15s http://127.0.0.1:%s/\n" portainer "$state" "${AGENT_PORT[portainer]}"
}

agent_token() {
    local name="$1"
    case "$name" in
        zeroclaw)
            grep -E '^(ZEROCLAW_GATEWAY_TOKEN|ZEROCLAW_API_KEY)' /etc/ncz/agent-env 2>/dev/null | head -1
            journalctl -u zeroclaw --no-pager 2>/dev/null | grep -oE 'X-Pairing-Code: [0-9]+' | tail -1
            ;;
        openclaw)
            python3 -c "import json; print('OpenClaw token:', json.load(open('/var/lib/ncz/openclaw-home/openclaw.json')).get('gateway',{}).get('auth',{}).get('token','(not set)'))" 2>/dev/null
            ;;
        hermes) journalctl -u hermes --no-pager 2>/dev/null | grep -oE '(token|api[_-]key)[^[:space:]]*' | tail -3 ;;
    esac
}

agent_show() {
    local name="$1"
    case "$name" in
        zeroclaw) echo "ZeroClaw"; echo "  URL: http://127.0.0.1:42617/" ;;
        openclaw) echo "OpenClaw"; echo "  URL: http://127.0.0.1:18789/" ;;
        hermes) echo "Hermes"; echo "  URL: http://127.0.0.1:8642/ (loopback only)" ;;
        portainer) echo "Portainer"; echo "  URL: http://127.0.0.1:9000/" ;;
        *) echo "Unknown agent: $name"; return 1 ;;
    esac
}

cmd_help() {
    cat <<USAGE
ncz - $NCZ_RELEASE_LABEL agent CLI
  ncz agent install [name...]      install agents; interactive if no args
  ncz agent install --all          install zeroclaw/openclaw/hermes/portainer
  ncz agent uninstall <name|--all> remove installed agents
  ncz agent list                   show all agents + status
  ncz agent status <name>          detailed status
  ncz agent start|stop|restart <name>
  ncz agent logs <name>            follow journal
  ncz agent enable|disable <name>
  ncz agent web                    list dashboard URLs
  ncz agent shell <name>           shell into the container
  ncz agent token <name>           print the auth token
  ncz agent show <name>            full info: URL, token, instructions
  ncz compat-paths                 migrate legacy /etc/nclawzero + /var/lib/nclawzero
                                   to the real /etc/ncz + /var/lib/ncz (symlinks)
  ncz version                      ncz version + build info
Available agents: zeroclaw, openclaw, hermes, portainer
USAGE
}

# Legacy-path compatibility: the installer embeds the same logic in
# post-install/46-ncz-cli.sh, but `ncz compat-paths` lets an operator
# re-run the migration on an upgraded host.
ncz_compat_merge() {
    local src="$1" dst="$2"
    [ -d "$src" ] && [ ! -L "$src" ] && [ -d "$dst" ] || return 1
    local entry name
    for entry in "$src"/* "$src"/.[!.]* "$src"/..?*; do
        # -e dereferences symlinks; -L keeps dangling symlinks in the walk.
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        name="${entry##*/}"
        if [ -d "$entry" ] && [ ! -L "$entry" ]; then
            # Real directory. If the destination already holds a file or
            # symlink under this name, keep it untouched (never clobber,
            # never replace a file with a directory) and record the skip so
            # the caller preserves the unmerged legacy subtree instead of
            # deleting it.
            if [ -e "$dst/$name" ] || [ -L "$dst/$name" ]; then
                if [ -d "$dst/$name" ] && [ ! -L "$dst/$name" ]; then
                    # Existing real directory: merge into it recursively.
                    ncz_compat_merge "$entry" "$dst/$name" || return 1
                else
                    NCZ_COMPAT_MERGE_SKIPPED=1
                fi
            else
                # Missing destination subdirectory: copy the whole subtree
                # with cp -a so mode, ownership and timestamps survive.
                # mkdir -p would recreate it with the default root:root
                # 0755, breaking e.g. the 1000:1000 0700 openclaw-home and
                # widening restricted dirs. Nothing can conflict here: the
                # destination name does not exist yet.
                cp -a "$entry" "$dst/$name" || return 1
            fi
        else
            # File or symlink (including dangling): copy only if the
            # destination has no entry under this name. An existing
            # destination entry is never overwritten by an older legacy
            # copy; the skip is recorded for the caller's backup step.
            if [ -e "$dst/$name" ] || [ -L "$dst/$name" ]; then
                NCZ_COMPAT_MERGE_SKIPPED=1
                continue
            fi
            if [ -L "$entry" ]; then
                # Preserve the link itself, not its target (cp -P).
                cp -P "$entry" "$dst/$name" || return 1
            else
                cp -p "$entry" "$dst/$name" || return 1
            fi
        fi
    done
    return 0
}

ncz_migrate_compat_dir() {
    local newdir="$1" oldpath="$2"
    if [ -z "$newdir" ] || [ -z "$oldpath" ]; then
        echo "[ncz-compat] ERROR: missing arguments (new='$newdir' old='$oldpath')" >&2
        return 1
    fi
    # 1. The real directory must exist. Remember whether it pre-existed:
    #    a freshly created real dir inherits the legacy dir's mode+owner
    #    below; an existing one is never re-attributed (no overwrite).
    local newdir_existed=0
    [ -d "$newdir" ] && newdir_existed=1
    if [ "$newdir_existed" = 0 ]; then
        # Create ONLY when missing: `install -d` resets the mode of an
        # EXISTING leaf directory to 0755 (observed with uutils coreutils
        # 0.10.0), which would widen a restricted /etc/ncz on upgrade.
        # A pre-existing real dir (or symlink-to-dir) is never touched.
        if ! install -d "$newdir"; then
            echo "[ncz-compat] ERROR: cannot create real directory $newdir" >&2
            return 1
        fi
    fi
    # 2. Idempotence fast path: a correct symlink is already in place.
    #    (Check the real directory FIRST, so an already-migrated system is
    #    never disturbed by a remove/recreate cycle.)
    if [ -L "$oldpath" ]; then
        local real_new real_now
        real_new="$(readlink -f "$newdir")" || real_new=""
        real_now="$(readlink -f "$oldpath" 2>/dev/null)" || real_now=""
        if [ -n "$real_new" ] && [ "$real_now" = "$real_new" ]; then
            return 0
        fi
    fi
    # 3. A REAL directory is migrated. [ -d ] alone follows symlinks, so a
    #    wrong-target directory symlink must NOT enter this branch: its
    #    target's contents are unrelated and must never be merged.
    if [ -d "$oldpath" ] && [ ! -L "$oldpath" ]; then
        if [ "$newdir_existed" = 0 ]; then
            # Fresh real dir: inherit the legacy dir's own mode and owner.
            # install -d defaults to root:root 0755, which would widen a
            # 0750 /etc/nclawzero and re-own a 1000:1000 state dir.
            # --reference is GNU coreutils (same family as cp -p/-a above).
            chmod --reference="$oldpath" "$newdir" || return 1
            chown --reference="$oldpath" "$newdir" || return 1
        fi
        NCZ_COMPAT_MERGE_SKIPPED=0
        if ! ncz_compat_merge "$oldpath" "$newdir"; then
            echo "[ncz-compat] ERROR: merge of $oldpath into $newdir failed" >&2
            return 1
        fi
        if [ "$NCZ_COMPAT_MERGE_SKIPPED" = 1 ]; then
            # Some legacy entries conflicted with existing destination
            # entries and were deliberately not copied. Never delete them:
            # move the whole legacy tree aside so nothing is lost.
            local backup="${oldpath}.pre-ncz-rename" n=0
            while [ -e "$backup" ] || [ -L "$backup" ]; do
                n=$((n + 1))
                backup="${oldpath}.pre-ncz-rename.$n"
            done
            if ! mv "$oldpath" "$backup"; then
                echo "[ncz-compat] ERROR: cannot preserve conflicted legacy tree $oldpath" >&2
                return 1
            fi
            echo "[ncz-compat] NOTE: conflicted legacy entries preserved at $backup" >&2
        elif ! rm -rf "$oldpath"; then
            echo "[ncz-compat] ERROR: cannot remove migrated legacy directory $oldpath" >&2
            return 1
        fi
    elif [ -L "$oldpath" ]; then
        # Wrong-target or broken symlink: repair it (remove, recreate below).
        rm -f "$oldpath" || { echo "[ncz-compat] ERROR: cannot remove symlink $oldpath" >&2; return 1; }
    elif [ -e "$oldpath" ]; then
        echo "[ncz-compat] ERROR: $oldpath exists and is neither a directory nor a symlink" >&2
        return 1
    fi
    # 4. Create the symlink with an explicit RELATIVE target (portable; no
    #    GNU-specific flags) so it does not depend on the absolute path.
    local target
    target="$(realpath --relative-to="$(dirname "$oldpath")" "$newdir" 2>/dev/null)" || target=""
    if [ -z "$target" ] || [ "$target" = "$(dirname "$oldpath")" ]; then
        # Portable fallback: strip the common prefix COMPONENT-WISE (a
        # character-wise strip turns /etc/ncz + /etc/nclawzero into ../z,
        # resolving to /z) and add one ../ per remaining component of the
        # link's own directory (dirname of oldpath, not oldpath itself).
        local base a b up tmp ac bc
        base="$(dirname "$oldpath")"
        a="${newdir#/}"
        b="${base#/}"
        while [ -n "$a" ] && [ -n "$b" ]; do
            ac="${a%%/*}"
            bc="${b%%/*}"
            [ "$ac" = "$bc" ] || break
            case "$a" in */*) a="${a#*/}" ;; *) a="" ;; esac
            case "$b" in */*) b="${b#*/}" ;; *) b="" ;; esac
        done
        up=""
        tmp="$b"
        while [ -n "$tmp" ]; do
            up="../$up"
            case "$tmp" in */*) tmp="${tmp#*/}" ;; *) tmp="" ;; esac
        done
        target="${up}${a}"
        [ -n "$target" ] || target="."
    fi
    if ! ln -s "$target" "$oldpath"; then
        echo "[ncz-compat] ERROR: cannot create symlink $oldpath -> $target" >&2
        return 1
    fi
    # 5. Verify the symlink resolves to the real directory.
    local real_new2 real_old2
    real_new2="$(readlink -f "$newdir")" || real_new2=""
    real_old2="$(readlink -f "$oldpath")" || real_old2=""
    if [ "$real_old2" != "$real_new2" ]; then
        echo "[ncz-compat] ERROR: symlink $oldpath resolves to '$real_old2', expected '$real_new2'" >&2
        return 1
    fi
    return 0
}

ncz_compat_paths() {
    local rc=0
    ncz_migrate_compat_dir /etc/ncz /etc/nclawzero || rc=1
    ncz_migrate_compat_dir /var/lib/ncz /var/lib/nclawzero || rc=1
    return "$rc"
}
cmd_compat_paths() {
    if [ "$(id -u)" != "0" ]; then
        echo "This action needs root. Re-run with: sudo ncz compat-paths" >&2
        return 1
    fi
    if ncz_compat_paths; then
        echo "NCZ legacy paths OK: /etc/nclawzero -> /etc/ncz, /var/lib/nclawzero -> /var/lib/ncz"
        return 0
    fi
    return 1
}

case "$1" in
    agent)
        case "$2" in
            install) shift 2; cmd_agent_install "$@" ;;
            uninstall) shift 2; cmd_agent_uninstall "$@" ;;
            list|"") cmd_agent_list ;;
            status) systemctl status "$3.service" --no-pager ;;
            start|stop|restart|enable|disable) require_root agent "$2" "$3"; systemctl "$2" "$3.service" ;;
            logs) journalctl -u "$3.service" -f --no-pager ;;
            web) cmd_agent_list ;;
            shell) podman exec -it "$3" /bin/bash 2>/dev/null || podman exec -it "$3" /bin/sh ;;
            token) agent_token "$3" ;;
            show) agent_show "$3" ;;
            *) echo "Try: ncz agent {install|uninstall|list|status|start|stop|restart|logs|enable|disable|web|shell|token|show}"; exit 1 ;;
        esac ;;
    version|"--version"|"-V") echo "$NCZ_RELEASE_LABEL" ;;
    compat-paths) cmd_compat_paths ;;
    ""|help|--help|-h) cmd_help ;;
    *) echo "Unknown command: $1"; exit 1 ;;
esac
