#!/bin/bash
# gate-boot-evidence.sh -- what the KVM install gate accepts as proof that the installed system's kernel started,
# and where it reads the booted kernel version from. Sourced by kvm-install-gate-gpt.sh; tested by
# build/test-gate-boot-evidence.sh against real log shapes.
#
# Four sources, because the loader layout changed: the kernel's own banner when the console shows it,
# rEFInd's "Starting vmlinuz-<version>" (the old flat /vmlinuz-<version> loader names print it), and the
# login banner "(Kernel: <version>)" the booted system prints from uname -r (the A/B generation layout,
# /ncz/<release>-<hash>-<hash>/vmlinuz, prints no "Starting" line and a quiet console hides the banner).
# The Magnetar Server banner (ncz-issue-refresh, ASCII on a server) names it as
# "<label> - <cpu> - kernel <version>" instead.
NCZ_BOOT_EVIDENCE_RE='Linux version|Booting Linux|Starting vmlinuz-|\(Kernel: [0-9]| - kernel [0-9]'

ncz_boot_has_kernel_evidence() { # <boot log>
    grep -aE "$NCZ_BOOT_EVIDENCE_RE" "$1" >/dev/null
}

ncz_boot_kernel_version() { # <boot log> -> the last version named, or nothing
    grep -aoE 'Linux version [^ ]+|Starting vmlinuz-[^[:space:]]+|\(Kernel: [^)]+\)| - kernel [0-9][^[:space:]]*' "$1" \
        | tail -n 1 | sed -E 's/^Linux version //; s/^Starting vmlinuz-//; s/^\(Kernel: //; s/\)$//; s/^ - kernel //' || true
}
