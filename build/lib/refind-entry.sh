#!/bin/bash
# build/lib/refind-entry.sh -- does an installed rEFInd menu have an entry that
# targets a given kernel? Sourced by verify-installed-target.sh and
# kvm-install-gate-gpt.sh so both judge the menu the same way.
#
# ncz_refind_entry_ok MENU KVER [ESP_LISTING]
#   An entry targets KVER when its loader points at that kernel's payload:
#   either the legacy /boot/vmlinuz-<kver>, or the ncz-boot-refresh layout
#   /ncz/<kver>-<sha256>-<sha256>/vmlinuz with an initrd in the same directory.
#   For the hashed layout ESP_LISTING (mdir -/ -b ::/ncz output) is required and
#   both files must be listed, so the entry provably points at files on the ESP.
ncz_refind_entry_ok() {
    awk -v k="$2" -v lst="${3:-}" '
        BEGIN {
            pre = "/ncz/" k "-"
            while ((getline l < lst) > 0) { l = tolower(l); sub(/^::/, "", l); have[l] = 1 }
        }
        $1 == "loader" && $2 ~ ("vmlinuz-" k "$") { legacy = 1 }
        $1 == "loader" || $1 == "initrd" {
            p = $2
            if (index(p, pre) != 1) next
            rest = substr(p, length(pre) + 1)
            if (split(rest, a, "/") != 2 || length(a[1]) != 129 || a[1] !~ /^[0-9a-f]+-[0-9a-f]+$/) next
            d = substr(p, 1, length(p) - length(a[2]) - 1)
            if ($1 == "loader" && a[2] == "vmlinuz") L[d] = 1
            if ($1 == "initrd" && a[2] == "initrd") I[d] = 1
        }
        END {
            if (legacy) exit 0
            for (d in L) if (I[d] && (tolower(d "/vmlinuz") in have) && (tolower(d "/initrd") in have)) ok = 1
            exit !ok
        }' "$1"
}
