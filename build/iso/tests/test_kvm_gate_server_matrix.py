"""Unit tests for the KVM install gate's server-variant wiring.

The gate (build/kvm-install-gate-matrix.sh + build/kvm-install-gate-gpt.sh)
carries two NCZ_KVM_GATE_VARIANTS sets for the Magnetar server variant:

  * ``server`` — full install against a live payload HTTP server on the gate
    host (QEMU user-net gateway 10.0.2.2); the guest must fetch
    ``base.squashfs`` + the ncz assets from the medium's
    ``ncz-fetch-payload.manifest`` pins, sha256-verify them, install them,
    and the gate asserts: the fetched+verified serial-log lines, no desktop
    packages on the installed root, the installed rEFInd menu is
    Console + Rescue Partition (default on Console), ssh.service enabled,
    no telnet surface, and the root's BUILD_VARIANT stamp.

  * ``server-offline-negative`` — the same medium with the HTTP server
    stopped; the install must fail LOUD and BOUNDED within
    NCZ_KVM_GATE_INSTALL_TIMEOUT and leave no half-written rootfs.

The fetcher's network behaviour (live fetch + sha256 verify, refusal of a
wrong sha256, bounded failure + no partial file when the server is down) is
exercised end to end by build/test-kvm-gate-server.sh, which runs in the
same ``make test`` pass. These tests cover the matrix wiring, the gate
script's server-mode logic (readable without QEMU), and the build-side
pin the medium carries.
"""
import re
import stat
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]


def read(rel: str) -> str:
    p = REPO / rel
    assert p.is_file(), f"missing {rel}"
    return p.read_text()


# ------------------------------------------------------------------- matrix

def test_matrix_has_server_sets():
    m = read("build/kvm-install-gate-matrix.sh")
    # Both sets are wired into the default set list...
    assert 'server server-offline-negative' in m, "the server sets are missing from GATE_ALL_SETS"
    # ...and gate_set_server() maps each to NCZ_GATE_SERVER=1 with the
    # offline flag set only for the negative set.
    assert "server)                  echo \"1 0\"" in m or re.search(r"server\)\s+echo \"1 0\"", m), "server set must map to NCZ_GATE_SERVER=1 offline=0"
    assert re.search(r"server-offline-negative\)\s+echo \"1 1\"", m), "negative set must map to NCZ_GATE_SERVER=1 offline=1"
    # The matrix must actually pass both variables into the gate per set.
    assert re.search(r"NCZ_GATE_SERVER=\"\$_srv\" NCZ_GATE_SERVER_OFFLINE=\"\$_srv_off\"", m), "the matrix must pass NCZ_GATE_SERVER/_OFFLINE to the gate"


def test_gate_script_accepts_server_mode():
    g = read("build/kvm-install-gate-gpt.sh")
    # The server environment variables the matrix sets must be consumed.
    for var in ("NCZ_GATE_SERVER", "NCZ_GATE_SERVER_OFFLINE",
                "NCZ_GATE_SERVER_PAYLOAD", "NCZ_GATE_SERVER_ASSETS"):
        assert re.search(rf"\b{var}\b", g), f"{var} is not consumed by the gate"
    # The server must be proven to answer before the guest starts.
    assert "serving" in g and "200" in g, "the gate must prove the server answers 200"
    # The negative run must assert a loud, bounded failure and no rootfs.
    assert "server-offline" in g or "OFFLINE" in g, "the negative path is missing from the gate"
    assert "half-written" in g or "No root filesystem was installed" in g, \
        "the negative run must assert the no-rootfs contract"


def test_gate_server_assertions_present():
    g = read("build/kvm-install-gate-gpt.sh")
    # The positive run's assertions, each with its own failure message.
    for needle, what in [
        ("verified sha256", "the guest's fetch+verify log line"),
        ("multi-user.target.wants", "ssh.service enabled on the installed root"),
        ("telnet", "no telnet surface on the installed root"),
        ("dpkg", "desktop packages absent from the installed root"),
        ("BUILD_VARIANT", "the root's variant stamp"),
        ("Rescue Partition", "the server boot menu"),
    ]:
        assert needle in g, f"missing assertion for: {what}"


def test_negative_run_uses_bounded_deadline():
    g = read("build/kvm-install-gate-gpt.sh")
    # The negative run's assertion: the install must finish (fail) within
    # the same deadline as a normal install, or the gate fails.
    assert "INSTALL_TIMEOUT" in g, "the negative run must be bounded by INSTALL_TIMEOUT"
    assert re.search(r"_neg_dt.*INSTALL_TIMEOUT", g) or ("past the" in g and "deadline" in g),         "the gate must assert the negative install finished within the deadline"


# ------------------------------------------------------------- invocation

def test_python_invocation_passes_arguments():
    """The reviewer's critical point, as a test: the gate starts its server
    with `python3 - <heredoc> arg1 arg2`. Prove that form passes the
    arguments through sys.argv[1:] (argv[0] is '-')."""
    code = (
        "import sys\n"
        "args = sys.argv[1:]\n"
        "assert args == ['a-dir', '127.0.0.1', '18999'], args\n"
        "print('ok')\n"
    )
    r = subprocess.run(
        ["python3", "-", "a-dir", "127.0.0.1", "18999"],
        input=code, capture_output=True, text=True, timeout=20,
    )
    assert r.returncode == 0, f"python3 - arg1 arg2 failed: {r.stderr}"
    assert "ok" in r.stdout


def test_gate_uses_the_tested_invocation_form():
    g = read("build/kvm-install-gate-gpt.sh")
    # The exact form: python3 - <args> with a heredoc body (not -c).
    assert re.search(r"python3 - \"\$SRV_DIR\" \"\$SRV_LOCAL_HOST\" \"\$port\"", g), \
        "the gate's server invocation must be: python3 - \"$SRV_DIR\" \"$SRV_LOCAL_HOST\" \"$port\" <<'PY'"
    assert "<<'PY'" in g, "the gate's server body must be a quoted heredoc"


def test_test_kvm_gate_server_exists_and_is_executable():
    p = REPO / "build" / "test-kvm-gate-server.sh"
    assert p.is_file(), "build/test-kvm-gate-server.sh is missing (the local server test)"
    assert p.stat().st_mode & stat.S_IXUSR, "build/test-kvm-gate-server.sh must be executable"


# ------------------------------------------------------------- build side

def test_medium_pins_match_the_gate_serve_base():
    """The medium's fetcher pins must point at the gate's serve base
    (write-usb-image.py's ncz_gate_serve_payload_base_url), and the gate
    reads the pin back off the medium rather than trusting a build-time
    default -- so the two cannot drift."""
    w = read("build/iso/write-usb-image.py")
    assert "def ncz_gate_serve_payload_base_url" in w
    assert "10.0.2.2" in w, "the default serve base must be the QEMU user-net gateway"
    g = read("build/kvm-install-gate-gpt.sh")
    # The gate reads the pin off the medium (debugfs dump of the manifest).
    assert "ncz-fetch-payload.manifest" in g, "the gate must read the pins off the medium"


def test_url_contract_between_build_and_gate():
    """The task's NCZ_PAYLOAD_URL/NCZ_ASSETS_URL contract: the build pins the
    medium's fetcher URLs (write-usb-image.py), the doc names the env vars,
    and the gate reads the pins back off the medium (it serves what the
    medium asks for, so the two cannot drift)."""
    d = read("docs/MAGNETAR-SERVER-VARIANT.md")
    assert "NCZ_PAYLOAD_URL" in d and "NCZ_ASSETS_URL" in d, "the doc must name the URL env contract"
    w = read("build/iso/write-usb-image.py")
    assert "ncz_gate_serve_payload_base_url" in w, "the build must derive the pins from the gate's serve base"
    g = read("build/kvm-install-gate-gpt.sh")
    assert "ncz-fetch-payload.manifest" in g, "the gate must read the pins back off the medium"
    # The gate serves AT THE PIN IT READS OFF THE MEDIUM: the 200 checks run
    # against the guest's exact URLs, so a wrong pin fails pre-boot.
    assert "ncz_gate_srv_extract_manifest" in g, "the gate must extract the medium's pin manifest"
    assert "the pins back off the medium" in g or "SERVES AT THE PIN IT READS" in g, "the gate must document its serve-at-the-pin contract"


# ------------------------------------------------- host-side serve address

def test_gateway_pin_binds_host_loopback():
    """QEMU user-net forwards the guest's 10.0.2.2 to the host's loopback;
    the host has no 10.0.2.2 address, so binding it would always fail."""
    g = read("build/kvm-install-gate-gpt.sh")
    assert re.search(r"10\.0\.2\.2\) SRV_LOCAL_HOST=127\.0\.0\.1", g), \
        "a 10.0.2.2 pin must bind the host loopback"


def test_payload_server_is_stopped_on_every_exit_path():
    """The install-phase traps replace the server's EXIT trap, so they must
    stop it themselves, and phase 1's end must stop it before phase 2."""
    g = read("build/kvm-install-gate-gpt.sh")
    probe_trap = re.search(r"^trap '([^']*)' EXIT$", g[g.index("PROBE_PID=$!"):], re.M)
    assert probe_trap and "ncz_srv_cleanup" in probe_trap.group(1)
    assert re.search(r"^trap '[^']*ncz_srv_cleanup[^']*' INT TERM$", g, re.M)
    end = g.index("trap - INT TERM")
    assert "ncz_srv_cleanup" in g[end:g.index("trap - EXIT", end)]


def _check_url_body():
    g = read("build/kvm-install-gate-gpt.sh")
    i = g.index("    _srv_check_url() {")
    j = g.index("<<'PY'", i) + len("<<'PY'")
    j = g.index("\n", j) + 1
    k = g.index("\nPY\n", j)
    return g[j:k] + "\n"


def test_check_url_requests_the_pinned_path_from_the_local_server(tmp_path):
    """The pre-boot 200 check must parse the guest's pinned URL (gateway
    host) and ask the gate's own server for that exact path."""
    import http.server
    import socketserver
    import threading
    (tmp_path / "base.squashfs").write_bytes(b"x")
    handler = lambda *a, **k: http.server.SimpleHTTPRequestHandler(*a, directory=str(tmp_path), **k)
    srv = socketserver.TCPServer(("127.0.0.1", 0), handler)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    try:
        body = _check_url_body()
        def status(url):
            r = subprocess.run(["python3", "-", url, "127.0.0.1"], input=body,
                               capture_output=True, text=True, timeout=20)
            return r.stdout.strip()
        assert status(f"http://10.0.2.2:{port}/base.squashfs").endswith("200 OK")
        assert "404" in status(f"http://10.0.2.2:{port}/missing.tar.gz")
    finally:
        srv.shutdown()
        srv.server_close()


def test_manifest_is_read_from_the_named_data_partition():
    """The medium is NCZESP (1) + NCZDATA (2); the pin manifest lives on
    NCZDATA, so the gate must select it by name, not by position."""
    g = read("build/kvm-install-gate-gpt.sh")
    body = g[g.index("ncz_gate_srv_extract_manifest() {"):]
    body = body[:body.index("\n    }\n")]
    assert '$NF == "NCZDATA"' in body, "the manifest must be read from the NCZDATA partition"
    w = read("build/iso/write-usb-image.py")
    assert '"--change-name=2:NCZDATA"' in w


def _stub_fetch_block(medium: Path) -> str:
    """The r159 stub's Magnetar fetch block, verbatim, with the medium probe
    pointed at a test directory instead of /cdrom/ncz-payload."""
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "patch_debootstrap_stub", REPO / "build" / "iso" / "patch-debootstrap-stub.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    stub = mod.R159_STUB_SCRIPT
    i = stub.index("# MAGNETAR (NCZ_VARIANT=server)")
    j = stub.index('if [ -z "$SQDIR" ]; then\n    echo "FATAL: r159 stub: no payload source')
    block = stub[i:j]
    assert "/cdrom/ncz-payload " in block
    return block.replace("/cdrom/ncz-payload ", f"{medium} ", 1)


def test_stub_hands_the_medium_manifest_to_the_fetcher(tmp_path):
    """2026-10-26, first real Magnetar install: the stub pointed the fetcher at
    its writable destination only, the fetcher looked for the manifest THERE,
    found none and failed "NCZ_PAYLOAD_URL required". The pinned manifest is
    on the medium next to the helper; the stub must name it."""
    medium = tmp_path / "medium"
    medium.mkdir()
    (medium / "ncz-fetch-payload.manifest").write_text("x\n")
    rec = tmp_path / "env.txt"
    (medium / "ncz-fetch-payload.sh").write_text(
        f'#!/bin/sh\nprintf "%s\\n%s\\n" "$NCZ_FETCH_MANIFEST" "$NCZ_PAYLOAD_DIR" > {rec}\nexit 0\n')
    (medium / "sqtools").mkdir()
    (medium / "sqtools" / "unsquashfs").write_text("#!/bin/sh\n")
    (medium / "sqtools" / "unsquashfs").chmod(0o755)
    target = tmp_path / "target"
    target.mkdir()
    script = f'SQDIR=""\nTARGET="{target}"\n' + _stub_fetch_block(medium) + 'echo "SQDIR=$SQDIR"\n'
    r = subprocess.run(["sh", "-c", script], capture_output=True, text=True, timeout=30)
    assert r.returncode == 0, r.stderr
    manifest, dest = rec.read_text().splitlines()
    assert manifest == f"{medium}/ncz-fetch-payload.manifest"
    assert dest == f"{target}/ncz-online/ncz-payload"
    assert f"SQDIR={target}/ncz-online/ncz-payload" in r.stdout


def test_stub_and_real_fetcher_install_from_the_medium_manifest(tmp_path):
    """End to end with the REAL preseed/ncz-fetch-payload.sh: the medium
    carries only the manifest; the stub's block fetches base.squashfs and the
    asset bundle from a local HTTP server into the writable destination and
    the bytes match their pins."""
    import hashlib
    import http.server
    import shutil
    import socketserver
    import tarfile
    import threading
    if not shutil.which("wget"):
        import pytest
        pytest.skip("wget not installed")
    srvdir = tmp_path / "srv"
    srvdir.mkdir()
    (srvdir / "base.squashfs").write_bytes(b"base-squashfs-bytes" * 100)
    src = tmp_path / "assets-src" / "rescue"
    src.mkdir(parents=True)
    (src / "README").write_text("rescue\n")
    with tarfile.open(srvdir / "ncz-assets-amd64.tar.gz", "w:gz") as tf:
        tf.add(src, arcname="rescue")
    sha = lambda p: hashlib.sha256(p.read_bytes()).hexdigest()
    handler = lambda *a, **k: http.server.SimpleHTTPRequestHandler(*a, directory=str(srvdir), **k)
    handler_cls = type("Quiet", (http.server.SimpleHTTPRequestHandler,), {"log_message": lambda *a: None})
    srv = socketserver.TCPServer(("127.0.0.1", 0),
                                 lambda *a, **k: handler_cls(*a, directory=str(srvdir), **k))
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    try:
        medium = tmp_path / "medium"
        medium.mkdir()
        shutil.copy(REPO / "preseed" / "ncz-fetch-payload.sh", medium / "ncz-fetch-payload.sh")
        (medium / "sqtools").mkdir()
        (medium / "ncz-fetch-payload.manifest").write_text(
            f"base.squashfs\thttp://127.0.0.1:{port}/base.squashfs\t{sha(srvdir / 'base.squashfs')}\tfile\n"
            f"ncz-assets-amd64.tar.gz\thttp://127.0.0.1:{port}/ncz-assets-amd64.tar.gz\t"
            f"{sha(srvdir / 'ncz-assets-amd64.tar.gz')}\tuntar\n")
        target = tmp_path / "target"
        target.mkdir()
        script = (f'SQDIR=""\nTARGET="{target}"\nNCZ_FETCH_MAX_TRIES=2\nexport NCZ_FETCH_MAX_TRIES\n'
                  + _stub_fetch_block(medium) + 'echo "SQDIR=$SQDIR"\n')
        r = subprocess.run(["sh", "-c", script], capture_output=True, text=True, timeout=120)
        assert r.returncode == 0, r.stdout + r.stderr
        dest = target / "ncz-online" / "ncz-payload"
        assert (dest / "base.squashfs").read_bytes() == (srvdir / "base.squashfs").read_bytes()
        assert (dest / "assets" / "rescue" / "README").is_file() or (dest / "rescue" / "README").is_file()
    finally:
        srv.shutdown()
        srv.server_close()


def test_profile_gate_probes_the_debian_greeter_layout():
    g = read("build/kvm-install-gate-gpt.sh")
    # Debian's greetd package installs /usr/sbin/greetd and is enabled through the display-manager.service alias.
    # The 11-29 converged amd64 run installed a correct Desktop root that the old probe (/usr/bin/greetd and
    # *.target.wants/greetd.service only) reported as having no greeter.
    start = g.index("_greet_present=0")
    probe = g[start:g.index('case "$EXPECT_PROFILE"', start)]
    for needle in ("/usr/sbin/greetd", "/etc/greetd/config.toml", "/etc/systemd/system/display-manager.service"):
        assert needle in probe, f"the profile gate's greeter probe does not look at {needle}"
    assert probe.count("_greet_present=1") >= 2, "the probe loops must be able to mark the greeter present"


def test_converged_ui_walk_answers_and_requires_the_hardware_summary():
    g = read("build/kvm-installer-ui-check.sh")
    # The HARDWARE SUMMARY note follows the password confirmation on every interactive install. The first converged
    # amd64 UI walk had no rule for it and stalled on that screen with the framebuffer unchanged for 150 s.
    start = g.index('if [ -n "$PROFILE_WALK" ]; then\n    # Converged media')
    answers = g[start:g.index("\nfi\n", start)]
    assert "'HARDWARE SUMMARY=\\r'" in answers, "the converged walk must press Continue on the hardware summary"
    pw = answers.index("--answer 'type the same PASSWORD=")
    hw = answers.index("--answer 'HARDWARE SUMMARY=")
    comp = answers.index("--answer 'optional components=")
    assert pw < hw < comp, "the hardware summary answer must sit between the password confirmation and the components"
    seq_start = g.index('--start-at "Choose an install profile"')
    seq = g[seq_start:g.index("--require-header", seq_start)]
    assert seq.index("type the same PASSWORD") < seq.index("HARDWARE SUMMARY") < seq.index("optional components"), \
        "the required prompt sequence must list the hardware summary between the password confirmation and the components"
