#!/bin/bash
# build/lib/refind-icon-gate.sh -- every NCZ rEFInd menuentry names the branded icon, and that
# file is really on the ESP and is not one of the stock rEFInd OS icons.
#
# Why (operator, 2026-11-25; a T2 test laptop build 57466bb5, ncz-boot-refresh 1.1.7): the menu drew the
# stock penguin. ESP EFI/BOOT/refind.conf included ncz/{a,b}/menu.conf, and every menuentry there
# (Default [A], Stable, Previous kernel, Console, Rescue, Rescue Partition) had NO `icon` line, so
# rEFInd guessed the OS from the loader path and painted icons/os_linux.png. The branded file
# themes/cygnus/os_ncz.png WAS on the ESP but nothing referenced it.
#
# rEFInd's `icon` keyword (docs/refind/configfile.html): "an icon to use for this menu entry ...
# the path may be absolute from the filesystem root [of the ESP] or relative to the rEFInd
# directory". Our layout needs the ABSOLUTE-from-ESP-root form: the same refind.conf can be read
# from EFI/BOOT/ (the installed SelfDir) or EFI/REFIND/, while themes/cygnus/ is staged next to
# refind.conf under EFI/BOOT/ only, so a SelfDir-relative path breaks one of the two launches.
#
# ncz_refind_icon_misses MENU ESP_LISTING
#   Prints one message per offending entry (nothing when every entry is branded). MENU is a
#   generated menu.conf or a top-level refind.conf that includes slots; slot includes are followed
#   when their target sits next to MENU (ncz/a/menu.conf, ncz/b/menu.conf). ESP_LISTING is the
#   `mdir -/ -b` / `find` style listing already used by refind-entry.sh: one path per line with an
#   optional leading "::" and the ESP root as "/" (case-insensitive, as on FAT).
#   Exit status is 0 when every readable entry is branded; it is 2 when an input (the menu, the
#   listing, or a readable-but-broken slot) is unreadable. An empty slot file is broken, not
#   vacant: a present menu.conf with no entries is reported (exit 2), and the recursion is not
#   fooled by an awk read return that treats empty as present.
#
# Rules, per ENABLED menuentry (an entry whose body carries a bare `disabled` is skipped -- e.g.
# the installer's build-info line):
#   * it must carry exactly one `icon` line (none => rEFInd guesses the stock OS icon);
#   * the icon path must be absolute from the ESP root (leading "/");
#   * the named file must be listed on the ESP (a missing file falls back to the stock icon);
#   * it must not be a stock rEFInd icon: a stock icon lives INSIDE an icons/ directory
#     (icons/os_*.png), so the branded themes/cygnus/os_ncz.png is not caught by its own
#     file name.
#
# No `set -e`: this file is sourced into callers that manage their own errexit.
ncz_refind_icon_misses() {
    local menu="$1" listing="${2:-${NCZ_ICON_LISTING:-}}" out
    # The active listing travels to the slot recursion (a local would vanish in a pipeline).
    NCZ_ICON_ACTIVE="$listing"
    [ -f "$menu" ] || { echo "menu file is missing: $menu" >&2; return 2; }
    [ -f "$listing" ] || { echo "ESP listing is missing: $listing" >&2; return 2; }
    out="$(mktemp "${TMPDIR:-/tmp}/refind-icon-gate.XXXXXX")"
    # The temp file is used only for the awk output below; clean it up on every
    # exit path (the recursion happens in this same shell, not in a pipeline,
    # so the local out survives the slot calls).
    trap 'rm -f "$out"' RETURN
    awk -v menu="$menu" -v lst="$listing" '
        # --- ESP listing: normalise to lower-case "/path" keys (no "::", no "//").
        BEGIN {
            while ((getline l < lst) > 0) {
                l = tolower(l)
                sub(/^::/, "", l)
                sub(/^\.?\//, "", l)
                if (l != "") have["/" l] = 1
            }
            depth = 0
            parsing = 0
        }
        # A top-level pointer: remember slot includes to read once the main file is done.
        tolower($1) == "include" {
            inc[++ninc] = $2
            next
        }
        # The generated block form is: menuentry "title" { ... } (refresh + installer templates).
        # A one-liner ("menuentry "t" {}") carries no body; an enabled one names no icon and
        # rEFInd guesses, so it is reported. Test it BEFORE opening a block.
        tolower($1) == "menuentry" && $0 ~ /}[[:space:]]*$/ {
            title = $0
            sub(/^[^"]*"/, "", title)
            sub(/".*$/, "", title)
            printf "entry \"%s\" has no icon line (rEFInd guesses the stock OS icon)\n", title
            next
        }
        # --- menuentry block start (the generated form, opening brace at end of line).
        tolower($1) == "menuentry" && depth == 0 {
            title = $0
            sub(/^[^"]*"/, "", title)
            sub(/".*$/, "", title)
            depth = 1
            icon = ""
            nicon = 0
            disabled = 0
            next
        }
        depth > 0 {
            # The close of a block is a lone "}" (templates write "}", never "{}").
            if ($0 ~ /^[[:space:]]*}[[:space:]]*$/) {
                if (nicon > 1) {
                    printf "entry \"%s\" has %d icon lines (exactly one is required)\n", title, nicon
                } else if (!disabled) {
                    if (nicon == 0) {
                        printf "entry \"%s\" has no icon line (rEFInd guesses the stock OS icon)\n", title
                    } else if (substr(icon, 1, 1) != "/") {
                        printf "entry \"%s\" icon %s is relative (must be absolute from the ESP root)\n", title, icon
                    } else if (!(tolower(icon) in have)) {
                        printf "entry \"%s\" icon %s is not on the ESP\n", title, icon
                    } else if (tolower(icon) ~ /(^|\/)icons\/os_[a-z0-9]+\.png$/) {
                        printf "entry \"%s\" icon %s is a stock rEFInd OS icon\n", title, icon
                    }
                }
                depth = 0
                next
            }
            if ($0 ~ /^[[:space:]]*icon[[:space:]]/) {
                v = $0
                sub(/^[[:space:]]*icon[[:space:]]+/, "", v)
                sub(/[[:space:]]+$/, "", v)
                gsub(/"/, "", v)
                icon = v
                nicon++
            } else if ($0 ~ /^[[:space:]]*disabled[[:space:]]*$/) {
                disabled = 1
            }
            next
        }
        END {
            # Follow the slot includes when they resolve next to the menu file. A slot file that is
            # absent is the normal vacant-slot state (rEFInd prints "Configuration file missing!").
            # Do NOT trust awk getline for presence: it returns 0 for an existing-but-empty file,
            # so `>= 0` treats an empty slot as readable and the caller recurses into a broken file.
            # Only files that actually yielded a line are named as slots; an empty present file is
            # named separately so the caller can report it instead of ignoring it.
            base = menu
            if (!sub(/\/[^\/]*$/, "", base)) base = "."
            if (base == "") base = "/"
            for (i = 1; i <= ninc; i++) {
                p = base "/" inc[i]
                if ((getline x < p) > 0) { close(p); print "__SLOT__" p }
                else if ((getline x < p) == 0) { close(p); print "__EMPTY_SLOT__" p }
            }
        }
    ' "$menu" > "$out"
    # Read the awk output in the CURRENT shell, not through a pipeline: awk runs in the
    # subshell that feeds the pipe, so its failure status was never visible here, and
    # _ncz_icon_apply_slots' rc was being discarded by the pipeline anyway.
    local line rc=0
    while IFS= read -r line; do
        case "$line" in
            __SLOT__*) ncz_refind_icon_misses "${line#__SLOT__}" "$NCZ_ICON_ACTIVE" || rc=2 ;;
            __EMPTY_SLOT__*)
                # A slot file that exists but holds no data (or is unreadable to awk):
                # report it as broken rather than treating it as the vacant slot.
                p="${line#__EMPTY_SLOT__}"
                if [ -f "$p" ]; then
                    if [ ! -r "$p" ]; then
                        echo "slot file is unreadable: $p" >&2
                    else
                        echo "slot file is empty (broken): $p" >&2
                    fi
                    rc=2
                fi
                ;;
            "") : ;;
            *) printf '%s\n' "$line" ;;
        esac
    done < "$out"
    trap - RETURN
    rm -f "$out"
    return "$rc"
}
