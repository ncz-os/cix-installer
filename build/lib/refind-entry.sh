#!/bin/bash
# build/lib/refind-entry.sh -- does an installed rEFInd menu have an entry that
# targets a given kernel? Sourced by verify-installed-target.sh and
# kvm-install-gate-gpt.sh so both judge the menu the same way.
#
# ncz_refind_entry_ok MENU KVER [ESP_LISTING [alternate|rescue]]
#   With a boot label, emit only the matching entry for the test copy.
#   An entry targets KVER when its loader points at that kernel's payload:
#   either the legacy /boot/vmlinuz-<kver>, or the ncz-boot-refresh layout
#   /ncz/<kver>-<sha256>-<sha256>/vmlinuz with an initrd in the same directory.
#   For the hashed layout ESP_LISTING (mdir -/ -b ::/ncz output) is required and
#   both files must be listed, so the entry provably points at files on the ESP.
ncz_refind_entry_ok() {
    awk -v k="$2" -v lst="${3:-}" -v label="${4:-}" '
        BEGIN {
            pre = "/ncz/" k "-"
            if (lst != "") while ((getline l < lst) > 0) {
                l = tolower(l); sub(/^::/, "", l); have[l] = 1
            }
        }
        function matches(    rest, a, d) {
            if (loader == "/boot/vmlinuz-" k || loader == "/vmlinuz-" k) return 1
            if (index(loader, pre) != 1) return 0
            rest = substr(loader, length(pre) + 1)
            if (split(rest, a, "/") != 2 || a[2] != "vmlinuz" ||
                length(a[1]) != 129 || index(a[1], "-") != 65 ||
                a[1] !~ /^[0-9a-f]+-[0-9a-f]+$/) return 0
            d = pre a[1]
            return initrd == d "/initrd" && (tolower(loader) in have) && (tolower(initrd) in have)
        }
        $1 == "menuentry" {
            active = (label == "" ||
                      (label == "alternate" && $0 !~ /Rescue|Previous/) ||
                      (label == "rescue" && /Rescue Partition/))
            depth = 0
            entry = $0
            loader = initrd = ""
            next
        }
        active {
            entry = entry ORS $0
            if ($1 == "submenuentry") {depth++; next}
            if (depth) {
                if ($1 == "}") depth--
                next
            }
            if ($1 == "disabled") active = 0
            if ($1 == "loader") loader = $2
            if ($1 == "initrd") initrd = $2
            if ($1 != "}") next
            active = 0
            if (!matches()) next
            if (label != "") print "timeout 1\nscanfor manual" ORS entry
            found = 1
            exit
        }
        END {exit !found}' "$1"
}
