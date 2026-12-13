#!/usr/bin/env python3
"""boot-speed-scan.py -- static detector for boot-blocking systemd units.

Part of the boot-speed work, item F (2026-10-04). A systemd unit with
``Type=oneshot`` that is pulled into ``multi-user.target`` (or any target on
the way to it, or ``graphical.target``) is NOT fire-and-forget: the target's
start job does not complete until the oneshot process exits. If that process
waits on the network, waits on NTP to synchronise, or polls with ``sleep``, the
whole boot -- and the login screen behind ``graphical.target`` -- waits too.
That is the measured O6N 37.3 s boot: ``ncz-rtc-sync``
sat behind ``systemd-time-wait-sync`` and held multi-user/graphical for ~30 s.

The detector scans both standalone ``*.service`` files and service units
embedded in shell/python heredocs (``cat > /etc/systemd/system/X.service
<<'UNIT' ... UNIT``). For each unit it resolves the ExecStart *script* -- the
heredoc that writes that path in the same source file, or a repo file whose
basename matches -- so a unit is only flagged when the code it actually runs
polls/waits, not merely because an unrelated helper in the same file sleeps.

A finding is exempt only when its unit name is in ``ALLOW`` below with a
written justification.

Exit 0 = clean, 1 = unallowlisted finding(s), 2 = usage/IO error.
"""

from __future__ import annotations

import os
import re
import sys

# Boot targets whose start can be delayed by a oneshot they Want. A unit that
# only fixes up the graphical session (WantedBy=default.target, timers.target,
# sockets.target, ...) is not in this class.
BOOT_TARGETS = (
    "multi-user.target",
    "graphical.target",
    "sysinit.target",
    "basic.target",
)

# The waits that make a boot-target oneshot a blocker. Keep this deliberately
# narrow: bounded hardware ordering (After=systemd-udev-settle) is audited in
# the boot-speed notes but is not what this gate fails on.
RISK_PATTERNS = (
    (re.compile(r"(^|[^A-Za-z0-9_])sleep([^A-Za-z0-9_]|$)"), "sleep"),
    (re.compile(r"timedatectl"), "timedatectl"),
    (re.compile(r"network-online\.target"), "network-online.target"),
    (re.compile(r"systemd-time-wait-sync"), "systemd-time-wait-sync"),
    (re.compile(r"(^|[^A-Za-z0-9_-])time-sync\.target"), "time-sync.target"),
)

# These greeter predecessors need settled hardware enumeration.
SETTLE_EXCEPTIONS = {
    "cix-detect-display.service": (
        "greetd orders after DRM detection, which needs settled coldplug so "
        "the connected card is known before the compositor starts"
    ),
    "ncz-usb2-rescan.service": (
        "greetd orders after Sky1 keyboard recovery, which needs settled USB "
        "enumeration to identify controllers that failed to enumerate input devices"
    ),
    "ncz-console-font-autosize.service": (
        "runs before greetd on all architectures while the console is in text mode "
        "and needs settled coldplug for the framebuffer to report the negotiated mode"
    ),
}

# Reviewed exemptions for boot-blocking oneshots.
ALLOW = {
    **SETTLE_EXCEPTIONS,
    # KMS splash owns DRM until the greeter handoff marker; bounded by
    # TimeoutStartSec=22s and Conflicts= against the greeter's TTY.
    "singularity-boot-splash.service": "owns DRM until greeter handoff; bounded 22 s",
    # Pins Sky1 interactive performance before greetd so the first keystroke is
    # not lost to deep idle; arch-gated to arm64.
    "ncz-performance-mode.service": "load-bearing Sky1 latency pin; Before=greetd.service; GPU wait bounded 30 s, TimeoutStartSec=45, After=ncz-gpu-switcher",
    # First-boot gates: they must complete before the desktop exists, or a fresh
    # install boots half-configured.
    "ncz-firstboot.service": "first-boot gate (dpkg --configure -a + identity)",
    "ncz-firstboot-identity.service": "first-boot identity gate (ssh host keys, machine-id)",
    # Rescue / offline images: guaranteed reachability is the whole point of
    # these units; they are TimeoutStartSec-bounded by design.
    "ncz-rescue-net.service": "rescue network bring-up; TimeoutStartSec=25 on purpose",
    # Recovery-container parent-NIC resolver: must run Before= the container.
    "ncz-recovery-netparent.service": "recovery container bring-up; Before=systemd-nspawn@",
    # post-greetd scanout assertion: it polls for an active CRTC and returns on the first hit
    # (40 x 0.25 s bound), so a healthy pipeline pays milliseconds and a broken one is
    # capped. It cannot be dropped - it is the last-line check for the greetd/DRM race.
    "ncz-greeter-scanout.service": "post-greetd greeter assertion; polls up to 12 s for the greeter's labwc + greeter-ready on a scanning pipeline (or a user session), then at most 2 bounded greeter restarts",
    # Stale-NCZ-OS-entry repair: it sleeps once (bounded 5 s) to let still-
    # enumerating devices appear before declaring an entry stale, then exits 0
    # immediately on every healthy path. The wait is the safety property - it
    # must not delete an entry for a device that is about to appear - and the
    # unit is bounded by TimeoutStartSec=15.
    "ncz-repair-efi-entry.service": "bounded 5 s settle wait before stale-entry removal; TimeoutStartSec=15",
}

# ExecStart tokens that are interpreters/utilities, not the repo's own scripts.
NON_SCRIPT_BASENAMES = {
    "sh",
    "bash",
    "dash",
    "python",
    "python3",
    "env",
    "timeout",
    "hwclock",
    "systemctl",
    "busybox",
    "true",
    "false",
}


def is_test_path(rel: str) -> bool:
    """Test fixtures deliberately contain bad unit shapes; do not scan them."""
    return bool(re.search(r"(^|/)(tests?|fixtures?)/", rel)) or bool(
        re.search(r"(^|/)test[-_]", rel)
    )


def list_scan_files(root: str) -> list[str]:
    out: list[str] = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in (".git", "node_modules")]
        for name in filenames:
            if not name.endswith((".sh", ".py", ".service", ".rules")) and not (
                dirpath.endswith(".service.d") and name.endswith(".conf")
            ):
                continue
            path = os.path.join(dirpath, name)
            if is_test_path(os.path.relpath(path, root)) or os.path.islink(path):
                continue
            out.append(path)
    return sorted(out)


def read_text(path: str) -> str | None:
    try:
        with open(path, "r", encoding="utf-8", errors="strict") as fh:
            return fh.read()
    except (OSError, UnicodeDecodeError):
        return None


# A heredoc start: `<<` (not here-string `<<<`), optional `-`, an uppercase
# delimiter. Requiring `>` somewhere on the line keeps shell/Python bit-shift
# (`x << MASK`) from being mistaken for a redirect.
HEREDOC_RE = re.compile(r"<<(?![<])(-?)\s*['\"]?([A-Z][A-Z0-9_]*)['\"]?")


def extract_heredocs(text: str):
    """Yield (command_line, delimiter, body_lines) for each heredoc."""
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        m = HEREDOC_RE.search(line)
        if m and (">" in line or re.search(r"\binstall\b.*\s/[^\s]+", line)):
            delim = m.group(2)
            body: list[str] = []
            j = i + 1
            while j < len(lines):
                if lines[j].strip() == delim:
                    break
                body.append(lines[j])
                j += 1
            yield line, delim, body
            i = j + 1
        else:
            i += 1


def is_unit_body(body: str) -> bool:
    return bool(re.search(r"^\s*\[(Unit|Service|Install)\]\s*$", body, re.MULTILINE))


def unit_candidates(path: str, text: str):
    """Yield (source_path, command_line, body) for each software unit definition."""
    if path.endswith(".service") or (path.endswith(".conf") and ".service.d/" in path):
        yield path, "", text.splitlines()
        return
    for line, _delim, body in extract_heredocs(text):
        if is_unit_body("\n".join(body)):
            yield path, line, body


def target_service_name(command_line: str) -> str | None:
    m = re.findall(r"([^\s'\"]+\.service)", command_line)
    if not m:
        return None
    return os.path.basename(m[-1])


def exec_paths(body: str) -> list[str]:
    out: list[str] = []
    for line in body.splitlines():
        if not re.match(r"\s*ExecStart\s*=", line):
            continue
        out.extend(re.findall(r"/[^\s'\"]+", line.split("=", 1)[1]))
    return out


def boot_target(body: str, source_text: str, unit_name: str) -> bool:
    for line in re.findall(
        r"^\s*(?:WantedBy|RequiredBy)\s*=\s*(.*)$", body, re.MULTILINE
    ):
        if any(t in line for t in BOOT_TARGETS):
            return True
    for t in BOOT_TARGETS:
        if f"{t}.wants/{unit_name}" in source_text:
            return True
    return False


def risky_in(text: str) -> str | None:
    for pat, label in RISK_PATTERNS:
        if pat.search(text):
            return label
    return None


def heredoc_target_basename(command_line: str) -> str | None:
    # The path written by a `cat >/install ... /path <<'MARK'` line.
    m = re.findall(r"([^\s'\"]+)", command_line)
    paths = [t for t in m if "/" in t]
    if not paths:
        return None
    return os.path.basename(paths[-1])


def resolve_script(
    exec_tok: str, source_text: str, repo_basenames: dict[str, str]
) -> str | None:
    base = os.path.basename(exec_tok)
    if base in NON_SCRIPT_BASENAMES or not base:
        return None
    # 1. A heredoc in the same source file that writes this exact path.
    for line, _delim, body in extract_heredocs(source_text):
        if heredoc_target_basename(line) == base:
            return "\n".join(body)
    # 2. A repo file with the same basename (accept the `ncz-`-prefixed asset).
    for candidate in (base, "ncz-" + base):
        if candidate in repo_basenames:
            return read_text(repo_basenames[candidate])
    return None


def scan(root: str):
    repo_basenames: dict[str, str] = {}
    for path in list_scan_files(root):
        repo_basenames.setdefault(os.path.basename(path), path)

    findings: list[tuple[str, str, str]] = []
    for path in list_scan_files(root):
        text = read_text(path)
        if text is None:
            continue
        rel = os.path.relpath(path, root)
        for src, command_line, body_lines in unit_candidates(path, text):
            body = "\n".join(body_lines)
            if not is_unit_body(body):
                continue
            if not re.search(r"^\s*Type\s*=\s*oneshot\s*$", body, re.MULTILINE):
                continue
            name = (
                target_service_name(command_line)
                if command_line
                else os.path.basename(src)
            )
            if not name:
                continue
            if not boot_target(body, text, name):
                continue
            risk_text = body
            for tok in exec_paths(body):
                script = resolve_script(tok, text, repo_basenames)
                if script:
                    risk_text += "\n" + script
            risk = risky_in(risk_text)
            if risk:
                findings.append((name, rel, risk))
    return findings


def greeter_chain_findings(root: str):
    """Follow declared ordering predecessors and inspect udev RUN commands."""
    units = {}
    errors = []
    forbidden = re.compile(r"^(?:systemd-udev-settle\.service|machines\.target|multi-user\.target|systemd-nspawn@.*)$")
    for path in list_scan_files(root):
        content = read_text(path)
        if content is None:
            continue
        rel = os.path.relpath(path, root)
        for _, command, lines in unit_candidates(path, content):
            name = target_service_name(command) if command else os.path.basename(path)
            dropin = re.search(r"([^/\s]+\.service)\.d/[^/\s]+", command or rel)
            if dropin:
                name = dropin.group(1)
            if not name:
                continue
            for line in lines:
                m = re.match(r"\s*(After|Before|Requires|Wants|Requisite|BindsTo)\s*=\s*(.*)", line)
                if not m:
                    continue
                for dep in m.group(2).split():
                    if m.group(1) == "Before":
                        units.setdefault(dep, []).append((name, rel))
                    else:
                        units.setdefault(name, []).append((dep, rel))
        if rel.startswith("post-install/") or rel.endswith(".rules") and rel.startswith("packaging/ncz-boot-fixes/"):
            for line in content.splitlines():
                if line.lstrip().startswith("#"):
                    continue
                for run in re.findall(r'RUN\+="([^"]+)"', line):
                    command = run.split()
                    executable = os.path.basename(command[0]) if command else ""
                    # Existing hardware helpers are outside the greeter fix.
                    if executable in ("ncz-nic-eee-off", "ncz-t2-power-cap"):
                        continue
                    if executable == "timeout" or (executable == "systemctl" and "--no-block" in command and any(x in command for x in ("start", "restart"))):
                        continue
                    errors.append((rel, "unbounded udev RUN: " + run))
    for dep, rel in units.get("ncz-recovery-netparent.service", []):
        if dep == "systemd-udev-settle.service":
            errors.append((rel, f"ncz-recovery-netparent.service depends on {dep}"))
    seen = set()
    pending = ["greetd.service"]
    while pending:
        unit = pending.pop()
        if unit in seen:
            continue
        seen.add(unit)
        for dep, rel in units.get(unit, []):
            if dep == "systemd-udev-settle.service" and unit in SETTLE_EXCEPTIONS:
                continue
            if forbidden.match(dep):
                errors.append((rel, f"{unit} depends on {dep}"))
            else:
                pending.append(dep)
    return errors


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(f"usage: {argv[0]} <repo-root>", file=sys.stderr)
        return 2
    root = argv[1]
    if not os.path.isdir(root):
        print(f"boot-speed-scan: not a directory: {root}", file=sys.stderr)
        return 2
    chain_errors = greeter_chain_findings(root)
    for rel, reason in sorted(chain_errors):
        print(f"FAIL {rel}: {reason}")
    findings = scan(root)
    unexpected = [f for f in findings if f[0] not in ALLOW]
    for name, rel, risk in sorted(findings):
        tag = "ALLOW" if name in ALLOW else "FAIL "
        print(f"{tag} {name} ({rel}): {risk}")
        if name in ALLOW:
            print(f"       justification: {ALLOW[name]}")
    if chain_errors:
        print(f"boot-speed-scan: {len(chain_errors)} greeter/udev finding(s)", file=sys.stderr)
    if unexpected:
        print(
            f"\nboot-speed-scan: {len(unexpected)} boot-blocking oneshot(s) "
            f"not on the allowlist",
            file=sys.stderr,
        )
    if unexpected or chain_errors:
        return 1
    print(f"\nboot-speed-scan: clean ({len(findings)} allowlisted)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
