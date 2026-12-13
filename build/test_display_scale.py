#!/usr/bin/env python3
"""Tests for assets/display/ncz-display-scale (docs/HIDPI-SCALING.md).

Run:  python3 -m pytest build/test_display_scale.py
  or: python3 build/test_display_scale.py

The wlr-randr fixtures are real `wlr-randr --json` shapes; MBP16's is
copied from the MacBookPro16,1 panel (3072x1920, 340x220 mm) on 2026-10-06.
"""

import contextlib
import importlib.machinery
import importlib.util
import io
import json
import math
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

HERE = Path(__file__).resolve().parent
HELPER = HERE.parent / "assets" / "display" / "ncz-display-scale"

sys.dont_write_bytecode = True  # no __pycache__ next to the shipped helper
_loader = importlib.machinery.SourceFileLoader("ncz_display_scale", str(HELPER))
_spec = importlib.util.spec_from_loader("ncz_display_scale", _loader)
nds = importlib.util.module_from_spec(_spec)
_loader.exec_module(nds)


def mode(w, h, refresh=60.0, preferred=False, current=False):
    return {
        "width": w,
        "height": h,
        "refresh": refresh,
        "preferred": preferred,
        "current": current,
    }


def output(
    name, mm, modes, scale=1.0, enabled=True, make="Maker", model="Panel", serial=None
):
    return {
        "name": name,
        "make": make,
        "model": model,
        "serial": serial,
        "physical_size": {"width": mm[0], "height": mm[1]},
        "enabled": enabled,
        "scale": scale,
        "modes": modes,
    }


MBP16 = output(
    "eDP-1",
    (340, 220),
    [
        mode(3072, 1920, preferred=True, current=True),
        mode(1920, 1200),
        mode(1920, 1080),
        mode(1680, 1050),
        mode(1024, 768),
    ],
    make="Apple Computer Inc",
    model="Color LCD",
)
# MBP16_FRESH is the MacBookPro16,1 panel BEFORE the labwc
# compositor has lit it (current unset). Use this in tests that exercise the
# "set the mode" path; MBP16 (= current=True 3072x1920) is the
# "already lit" path and is a no-op after the cap raise.
MBP16_FRESH = output(
    "eDP-1",
    (340, 220),
    [
        mode(3072, 1920, preferred=True),
        mode(1920, 1200),
        mode(1920, 1080),
        mode(1680, 1050),
        mode(1024, 768),
    ],
    make="Apple Computer Inc",
    model="Color LCD",
)
# the greeter "never 4K" cap is now 3072x1920 (was 1920x1200)
# so the MacBookPro16,1 eDP panel's PREFERRED 3072x1920 fits within the cap and
# the greeter scans out at the SAME mode the session uses. A 4K panel
# (3840x2160) is still > cap and stays at the 1920x1080 fallback.
MONITOR_4K_27 = output(
    "DP-2",
    (597, 336),
    [
        mode(3840, 2160, 59.997, preferred=True, current=True),
        mode(2560, 1440),
        mode(1920, 1080, 60.0),
        mode(1920, 1080, 50.0),
    ],
)
MONITOR_NO_EDID_SIZE = output(
    "HDMI-A-1", (0, 0), [mode(1920, 1080, preferred=True, current=True)]
)
MONITOR_1200P = output(
    "DP-1",
    (518, 324),
    [mode(1920, 1200, preferred=True, current=True), mode(1920, 1080)],
)
# GU502LV: eDP AU Optronics 0x31EB, a single-mode 3840x2160@60 panel. No capped
# mode exists, so the greeter helper has nothing to downscale to.
MONITOR_SINGLE_MODE_4K = output(
    "eDP-1",
    (344, 194),
    [mode(3840, 2160, 59.997, preferred=True, current=True)],
    make="AU Optronics",
    model="0x31EB",
)


class FakeRandr:
    """Stands in for subprocess.run(["wlr-randr"|"gsettings", ...]).

    Outputs are served for `wlr-randr --json`; every state-changing call
    (wlr-randr --output ... --scale, gsettings set ...) is recorded in
    @calls as its argv tail, so a test can assert the compositor scale and
    the GSettings it must stay in step with in one place.
    """

    def __init__(self, outputs, json_rc=0, set_rc=0, gsettings_rc=0):
        self.outputs = outputs
        self.json_rc = json_rc
        self.set_rc = set_rc
        self.gsettings_rc = gsettings_rc
        self.calls = []

    def __call__(self, argv, **_kw):
        prog = os.path.basename(argv[0])
        if prog == "wlr-randr":
            if argv[1:] == ["--json"]:
                return subprocess.CompletedProcess(
                    argv, self.json_rc, json.dumps(self.outputs), ""
                )
            self.calls.append(argv[1:])
            return subprocess.CompletedProcess(argv, self.set_rc, "", "")
        if prog == "gsettings":
            self.calls.append(argv)  # "gsettings set S K V" as one unit
            return subprocess.CompletedProcess(argv, self.gsettings_rc, "", "")
        raise AssertionError(f"unexpected program {argv[0]!r}")


class PolicyTest(unittest.TestCase):
    def check(self, mode_px, mm, want):
        got, why = nds.policy_scale(*mode_px, *mm)
        self.assertEqual(
            got, want, f"{mode_px} on {mm} mm -> {got} ({why}), want {want}"
        )

    def test_retina_panels_get_2x(self):
        self.check((3072, 1920), (340, 220), 2.0)  # MacBookPro16,1, 227 ppi
        self.check((2880, 1800), (331, 207), 2.0)  # 15" Retina
        self.check((3840, 2160), (344, 194), 2.0)  # 15.6" 4K laptop

    def test_mid_density_gets_1_5x(self):
        self.check((3840, 2160), (597, 336), 1.5)  # 27" 4K, 163 ppi
        self.check((1920, 1080), (309, 174), 1.5)  # 14" FHD, 157 ppi
        self.check((3840, 2160), (527, 296), 1.5)  # 24" 4K, 184 ppi

    def test_ordinary_monitors_stay_1x(self):
        self.check((1920, 1080), (527, 296), 1.0)  # 24" FHD
        self.check((2560, 1440), (597, 336), 1.0)  # 27" QHD
        self.check((3840, 2160), (698, 393), 1.0)  # 32" 4K, 137 ppi
        self.check((1366, 768), (344, 194), 1.0)
        self.check((1024, 768), (304, 228), 1.0)

    def test_a_downscaled_mode_on_a_retina_panel_is_judged_by_its_own_density(self):
        self.check((1920, 1200), (340, 220), 1.0)  # 142 ppi

    def test_untrustworthy_sizes_fall_back_to_1x(self):
        self.check((3840, 2160), (0, 0), 1.0)  # no EDID size (KVM, projector)
        self.check((3840, 2160), (160, 0), 1.0)
        self.check((3840, 2160), (16, 9), 1.0)  # aspect-ratio-only EDID
        self.check((3840, 2160), (400, 400), 1.0)  # square size on a 16:9 mode
        self.check((0, 0), (340, 220), 1.0)

    def test_tv_sized_panels_stay_1x(self):
        self.check((3840, 2160), (1428, 803), 1.0)  # 65" TV

    def test_cli_policy(self):
        res = subprocess.run(
            [
                sys.executable,
                str(HELPER),
                "policy",
                "--mode",
                "3072x1920",
                "--phys",
                "340x220",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertTrue(res.stdout.startswith("2 "), res.stdout)


class GreeterTest(unittest.TestCase):
    def test_16_10_panel_gets_same_aspect_mode_not_letterboxed_1080p(self):
        # the cap was raised from 1920x1200 to 3072x1920 so
        # the MacBookPro16,1 panel's preferred 3072x1920 fits within the cap and the greeter
        # scans out at the SAME mode the session uses (no more 1920x1200 vs
        # 3072x1920 mismatch). The scale is the policy density (227 ppi ->
        # 2.0x), so the greeter renders at the same effective size as the lock.
        # Use MBP16_FRESH (current unset): with MBP16 already at 3072x1920
        # the helper's "already lit" path is a no-op (test_already_lit_...).
        m = nds.greeter_mode(MBP16_FRESH)
        self.assertEqual((m["width"], m["height"]), (3072, 1920))
        fake = FakeRandr([MBP16_FRESH])
        self.assertEqual(nds.cmd_greeter(False, runner=fake), 0)
        self.assertEqual(
            fake.calls,
            [
                [
                    "--output",
                    "eDP-1",
                    "--mode",
                    "3072x1920@60.000000Hz",
                    "--scale",
                    "2",
                    "--on",
                ]
            ],
        )

    def test_4k_monitor_never_scans_out_4k(self):
        # with the cap raised to 3072x1920, the largest
        # 16:9 mode that fits is 2560x1440 (was 1920x1080 under the old
        # 1920x1200 cap). A single-mode 4K panel is unaffected
        # (no 2560x1440 mode available, falls through to native with --scale 2x;
        # see test_single_mode_4k_panel_is_enabled_at_native_never_left_dark).
        m = nds.greeter_mode(MONITOR_4K_27)
        self.assertEqual((m["width"], m["height"]), (2560, 1440))
        fake = FakeRandr([MONITOR_4K_27])
        nds.cmd_greeter(False, runner=fake)
        self.assertFalse(
            any("3840" in " ".join(c) or "2160" in " ".join(c) for c in fake.calls),
            fake.calls,
        )

    def test_native_1200p_monitor_keeps_its_mode(self):
        self.assertEqual(nds.greeter_mode(MONITOR_1200P)["height"], 1200)

    def test_already_lit_capped_output_is_not_re_moded(self):
        # The compositor already enabled an output at a capped mode: setting the
        # mode again is the disable->enable cycle that wedges the trilin AUX
        # engine, so cmd_greeter must not change the mode (fix/greeter-dp-handoff-20261011).
        lit = output(
            "DP-1",
            (518, 324),
            [mode(1920, 1200, preferred=True, current=True), mode(1920, 1080)],
        )
        fake = FakeRandr([lit])
        self.assertEqual(nds.cmd_greeter(False, runner=fake), 0)
        # Placement and scale are re-asserted (wlroots reports an inherited CRTC
        # enabled before labwc maps it), but never a --mode: that is the wedge.
        self.assertEqual(
            fake.calls, [["--output", "DP-1", "--pos", "0,0", "--scale", "1", "--on"]]
        )
        self.assertFalse(any("--mode" in c for c in fake.calls))

    def test_already_lit_outputs_are_placed_side_by_side(self):
        # Several lit outputs must not all be put at 0,0 (they would overlap):
        # each goes to the right of the previous one, with no --mode anywhere.
        a = output("DP-1", (518, 324), [mode(1920, 1200, preferred=True, current=True)])
        b = output("DP-2", (518, 324), [mode(1920, 1080, preferred=True, current=True)])
        fake = FakeRandr([a, b])
        self.assertEqual(nds.cmd_greeter(False, runner=fake), 0)
        self.assertEqual(
            fake.calls,
            [
                ["--output", "DP-1", "--pos", "0,0", "--scale", "1", "--on"],
                ["--output", "DP-2", "--pos", "1920,0", "--scale", "1", "--on"],
            ],
        )
        self.assertFalse(any("--mode" in c for c in fake.calls))

    def test_falls_back_to_plain_mode_spelling(self):
        class FirstFails(FakeRandr):
            def __call__(self, argv, **kw):
                res = super().__call__(argv, **kw)
                if argv[1:] != ["--json"] and "@" in " ".join(argv):
                    return subprocess.CompletedProcess(argv, 1, "", "")
                return res

        fake = FirstFails([MBP16_FRESH])
        nds.cmd_greeter(False, runner=fake)
        self.assertEqual(
            fake.calls[-1],
            ["--output", "eDP-1", "--mode", "3072x1920", "--scale", "2", "--on"],
        )

    def test_unreadable_outputs_return_1_so_the_autostart_falls_back(self):
        self.assertEqual(nds.cmd_greeter(False, runner=FakeRandr([], json_rc=1)), 1)

    def test_disabled_output_is_enabled_once_at_the_capped_mode(self):
        # On Sky1/arm64 the greeter labwc runs autoEnableOutputs=no, so an
        # output the compositor left off must be turned on here -- at the capped
        # mode, never at native 4K.
        # cap is 3072x1920, so the MacBookPro16,1 panel's preferred 3072x1920
        # fits and the scale is the panel's density (227 ppi -> 2.0x).
        # Use MBP16_FRESH (current unset) so the helper doesn't take the
        # "already lit" branch.
        off = dict(MBP16_FRESH, enabled=False)
        fake = FakeRandr([off])
        self.assertEqual(nds.cmd_greeter(False, runner=fake), 0)
        self.assertEqual(
            fake.calls,
            [
                [
                    "--output",
                    "eDP-1",
                    "--mode",
                    "3072x1920@60.000000Hz",
                    "--scale",
                    "2",
                    "--on",
                ]
            ],
        )

    def test_t2_macbook_panel_scans_out_at_session_mode_not_capped(self):
        # regression test. The MacBookPro16,1
        # panel has a PREFERRED 3072x1920 mode. Old behaviour capped the
        # greeter to 1920x1200 (16:10, but half the panel), so greeter vs
        # session differed. New behaviour: cap is 3072x1920, the preferred mode
        # fits, and the greeter scans out at the SAME mode the session uses.
        # (4K panels and Sky1's behaviour are unchanged: see the other
        # tests in this class.)
        m = nds.greeter_mode(MBP16)
        self.assertEqual((m["width"], m["height"]), (3072, 1920))
        self.assertEqual(nds.GREETER_MAX_W, 3072)
        self.assertEqual(nds.GREETER_MAX_H, 1920)

    def test_4k_panel_still_capped_after_cap_raise(self):
        # The 4K panel (3840x2160, AU Optronics
        # 0x31EB) is still strictly > 3072x1920, so the single-mode 4K
        # fallback still kicks in (cmd_greeter's no-capped-mode branch).
        # The helper must NOT request a 4K --mode (--scale + --on only).
        off = dict(MONITOR_SINGLE_MODE_4K, enabled=False)
        fake = FakeRandr([off])
        self.assertEqual(nds.cmd_greeter(False, runner=fake), 0)
        self.assertEqual(fake.calls, [["--output", "eDP-1", "--scale", "2", "--on"]])
        # Explicit: no call carries --mode. (A substring search for "3840"
        # / "2160" would falsely fail on, say, a future log-line argument.)
        self.assertFalse(
            any("--mode" in c for c in fake.calls),
            f"no call should carry --mode: {fake.calls}",
        )

    def test_single_mode_4k_panel_has_no_capped_mode(self):
        self.assertIsNone(nds.greeter_mode(MONITOR_SINGLE_MODE_4K))

    def test_single_mode_4k_panel_is_enabled_at_native_never_left_dark(self):
        # Regression 2026-10-11 (GU502LV eDP AU Optronics 0x31EB): a single-mode
        # 4K panel has no capped mode, and under autoEnableOutputs=no the
        # compositor leaves it off. The helper must light it at its own native
        # mode with --on -- never "leave it alone" -- and never request a 4K
        # --mode.
        off = dict(MONITOR_SINGLE_MODE_4K, enabled=False)
        fake = FakeRandr([off])
        self.assertEqual(nds.cmd_greeter(False, runner=fake), 0)
        self.assertEqual(fake.calls, [["--output", "eDP-1", "--scale", "2", "--on"]])
        self.assertFalse(
            any("3840" in " ".join(c) or "2160" in " ".join(c) for c in fake.calls),
            fake.calls,
        )
        # And it MUST carry the density-policy scale: the greeter renders at
        # this scale, so dropping it makes the greeter card half the lock's
        # (greetmatch parity, 2026-10-12). A scale-only --scale+--on is not a
        # disable->enable mode cycle.
        self.assertIn("--scale", fake.calls[0])

    def test_single_mode_4k_panel_already_lit_is_re_asserted_with_on(self):
        # amd64 keeps the labwc default, so labwc may have already lit the
        # panel. --on with no --mode is a no-op there (not a disable->enable
        # cycle) but still guarantees the panel is never left dark.
        lit = dict(MONITOR_SINGLE_MODE_4K, enabled=True)
        fake = FakeRandr([lit])
        self.assertEqual(nds.cmd_greeter(False, runner=fake), 0)
        self.assertEqual(fake.calls, [["--output", "eDP-1", "--scale", "2", "--on"]])


class DpiTest(unittest.TestCase):
    """The cursor size and font dpi are derived from the ONE scale decision."""

    def test_cursor_follows_the_scale(self):
        self.assertEqual(nds.cursor_size(1.0), 24)
        self.assertEqual(nds.cursor_size(1.5), 24)
        self.assertEqual(nds.cursor_size(2.0), 24)

    def test_font_dpi_follows_the_scale(self):
        self.assertEqual(nds.font_dpi(1.0), 96)
        self.assertEqual(nds.font_dpi(1.5), 144)
        self.assertEqual(nds.font_dpi(2.0), 192)

    def test_text_scaling_stays_one_or_text_is_doubled(self):
        for scale in (1.0, 1.5, 2.0):
            self.assertEqual(nds.text_scaling_factor(scale), 1.0)

    def test_apply_values_is_one_object_per_scale(self):
        self.assertEqual(
            nds.apply_values(1.5),
            {
                "scale": 1.5,
                "cursor_size": 24,
                "font_dpi": 144.0,
                "text_scaling_factor": 1.0,
            },
        )

    def test_the_four_calibration_panels(self):
        # 4K 27", 4K 15" laptop, 1080p 24": the density policy, and the cursor
        # and font dpi it implies. Missing EDID -> scale 1 (the log line is
        # asserted in PolicyTest.test_missing_edid_size_logs_why).
        cases = {
            (3840, 2160, 597, 336): (1.5, 24, 144.0),  # 163 ppi
            (3840, 2160, 344, 194): (2.0, 24, 192.0),  # 283 ppi, 15.6" laptop
            (1920, 1080, 527, 296): (1.0, 24, 96.0),  # 93 ppi
            (3840, 2160, 0, 0): (1.0, 24, 96.0),  # no EDID size
        }
        for (w, h, mmw, mmh), (scale, cursor, dpi) in cases.items():
            got, _why = nds.policy_scale(w, h, mmw, mmh)
            self.assertEqual(got, scale, f"{w}x{h} on {mmw}x{mmh} mm")
            self.assertEqual(nds.cursor_size(got), cursor)
            self.assertEqual(nds.font_dpi(got), dpi)

    def test_gsettings_values_do_not_raise_on_junk(self):
        self.assertEqual(nds.gsettings_value("scale", {"scale": None}), "1")
        self.assertEqual(nds.gsettings_value("cursor_size", {"cursor_size": "x"}), "24")
        self.assertEqual(nds.gsettings_value("scale", {"scale": 1.5}), "1.5")

    def test_a_missing_key_falls_back_to_the_1x_policy(self):
        # Not a hardcoded number: the fallback is the 1x row of apply_values(),
        # so a cursor fallback always matches the 1x cursor_size() and a scale
        # fallback always matches the 1x policy.
        base = nds.apply_values(1.0)
        self.assertEqual(nds.gsettings_value("scale", {}), "1")
        self.assertEqual(
            nds.gsettings_value("cursor_size", {}), str(base["cursor_size"])
        )
        self.assertEqual(
            nds.gsettings_value("text_scaling_factor", {}),
            f"{base['text_scaling_factor']:g}",
        )
        self.assertEqual(base["cursor_size"], nds.cursor_size(1.0))

    def test_zero_and_negative_are_not_values(self):
        self.assertEqual(nds.gsettings_value("scale", {"scale": 0}), "1")
        self.assertEqual(nds.gsettings_value("cursor_size", {"cursor_size": -4}), "24")

    def test_write_gsettings_without_font_dpi_does_not_raise(self):
        # Regression: values["font_dpi"] was read unconditionally, so a caller
        # that built the dict by hand got a KeyError instead of a login.
        with tempfile.TemporaryDirectory() as tmp:
            self.assertTrue(
                nds.write_gsettings({"scale": 1.5}, root=tmp, runner=FakeRandr([]))
            )
            conf = nds.home_dir(tmp) / ".config" / "xsettingsd" / "xsettingsd.conf"
            self.assertFalse(conf.exists(), "wrote a file from a missing metric")

    def test_home_dir_is_always_absolute(self):
        # Regression: joining a slash-stripped HOME onto a prefix produced the
        # relative path "home/<user>/.config/...", so xsettingsd.conf landed in
        # the current directory instead of the user's home.
        with tempfile.TemporaryDirectory() as tmp:
            got = nds.home_dir(tmp)
            self.assertTrue(os.path.isabs(str(got)), got)
            # Containment, not a fixed depth: /tmp is a symlink on some hosts
            # and the user name varies by environment, so do not assume the
            # shape beyond "under the prefix". Path.resolve() on both sides
            # keeps a symlinked prefix consistent.
            self.assertIn(Path(tmp).resolve(), got.resolve().parents)
            self.assertTrue(nds.write_gsettings(nds.apply_values(1.5), root=tmp, runner=FakeRandr([])))
            self.assertTrue((got / ".config" / "xsettingsd" / "xsettingsd.conf").exists())
            self.assertFalse(Path("home").exists(), "wrote a relative home/ in the cwd")

    def test_cli_apply_prints_the_values(self):
        res = subprocess.run(
            [sys.executable, str(HELPER), "apply", "--mode", "3840x2160", "--phys", "597x336"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("cursor=24", res.stdout)
        self.assertIn("font-dpi=144", res.stdout)

    def test_cli_cursor_is_the_1x_baseline_without_outputs(self):
        res = subprocess.run(
            [sys.executable, str(HELPER), "cursor"],
            env=dict(os.environ, PATH="/nonexistent"),
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(res.stdout.strip(), "24")

    def test_cursor_with_a_nameless_output_prints_the_baseline(self):
        # Regression: read_outputs() keeps outputs without a name, and
        # session_scale() logs out["name"], so `cursor` raised KeyError on a
        # partially initialized wlroots output instead of printing the
        # documented 1x fallback. The greeter invokes `cursor` best-effort;
        # the helper must never terminate abnormally for it.
        nameless = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = nds.cmd_cursor(runner=FakeRandr([nameless]))
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue().strip(), "24")

    def test_cursor_ignores_a_nameless_output_but_sizes_from_named_ones(self):
        # A nameless output is skipped, not normalised into the decision: it
        # cannot be addressed anyway. The named outputs still set the size in
        # both directions (a nameless HiDPI panel does not raise it, a nameless
        # 1x panel does not lower it).
        nameless_hidpi = {k: v for k, v in MBP16.items() if k != "name"}
        nameless_1x = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        for outputs, want in (
            ([nameless_hidpi, MONITOR_1200P], "24"),
            ([MBP16, nameless_1x], "24"),
        ):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = nds.cmd_cursor(runner=FakeRandr(outputs))
            self.assertEqual(rc, 0)
            self.assertEqual(buf.getvalue().strip(), want)

    def test_cli_cursor_with_a_nameless_output_exits_zero(self):
        # The greeter's actual invocation shape: `ncz-display-scale cursor`
        # as an executable against a compositor reporting a nameless output.
        nameless = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        with tempfile.TemporaryDirectory() as tmp:
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            fixture = Path(tmp) / "randr.json"
            fixture.write_text(json.dumps([nameless]))
            randr = bindir / "wlr-randr"
            randr.write_text(f'#!/bin/sh\ncat "{fixture}"\n')
            randr.chmod(0o755)
            res = subprocess.run(
                [sys.executable, str(HELPER), "cursor"],
                env=dict(os.environ, PATH=f"{bindir}:{os.environ.get('PATH', '')}"),
                capture_output=True,
                text=True,
            )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(res.stdout.strip(), "24")


class PolicyLogTest(unittest.TestCase):
    def test_missing_edid_size_logs_why(self):
        # Task requirement: a missing EDID -> scale 1 WITH a log line, so the
        # O6N "tiny UI" case is greppable in the journal instead of silent.
        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            scale, why = nds.policy_scale(3840, 2160, 0, 0)
        self.assertEqual((scale, why), (1.0, "no physical size"))
        self.assertIn("no physical size", buf.getvalue())
        self.assertIn("3840x2160", buf.getvalue())

    def test_a_real_density_logs_nothing(self):
        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            nds.policy_scale(3840, 2160, 597, 336)
        self.assertEqual(buf.getvalue(), "")


class SessionTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.env = {
            "XDG_STATE_HOME": f"{self.tmp.name}/state",
            "XDG_CONFIG_HOME": f"{self.tmp.name}/config",
            "HOME": f"{self.tmp.name}/home",
        }
        self.old = {k: os.environ.get(k) for k in self.env}
        os.environ.update(self.env)

    def tearDown(self):
        for k, v in self.old.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        self.tmp.cleanup()

    def run_session(self, outputs, set_rc=0):
        fake = FakeRandr(outputs, set_rc=set_rc)
        self.assertEqual(
            nds.cmd_session(0, False, runner=fake, sleep=lambda _s: None), 0
        )
        return fake

    def randr(self, fake):
        return [c for c in fake.calls if c[0] == "--output"]

    def gsettings(self, fake):
        return [c for c in fake.calls if c[0] == "gsettings"]

    def write_saved(self, monitors):
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True, exist_ok=True)
        cfg.write_text(json.dumps({"monitors": monitors}))

    def stamps(self):
        d = Path(self.env["XDG_STATE_HOME"]) / "ncz" / "display-scale"
        return sorted(d.glob("*.json")) if d.exists() else []

    def test_raises_a_hidpi_panel_left_at_1x(self):
        fake = self.run_session([MBP16])
        self.assertEqual(self.randr(fake), [["--output", "eDP-1", "--scale", "2"]])
        self.assertEqual(len(self.stamps()), 1)
        self.assertEqual(json.loads(self.stamps()[0].read_text())["action"], "applied")

    def test_applies_on_every_session_start_not_only_the_first(self):
        # The O6N bug: a display recorded as handled at scale 1 stayed at 1.
        # Every session start re-reads the outputs and re-applies the policy.
        self.run_session([dict(MBP16, scale=1.0)])
        again = self.run_session([dict(MBP16, scale=1.0)])
        self.assertEqual(self.randr(again), [["--output", "eDP-1", "--scale", "2"]])

    def test_cursor_and_font_follow_the_applied_scale(self):
        fake = self.run_session([MBP16])
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "2"],
            self.gsettings(fake),
        )
        self.assertIn(
            ["gsettings", "set", "org.gnome.desktop.interface", "cursor-size", "24"],
            self.gsettings(fake),
        )
        self.assertIn(
            [
                "gsettings",
                "set",
                "org.gnome.desktop.interface",
                "text-scaling-factor",
                "1",
            ],
            self.gsettings(fake),
        )

    def test_keeps_a_scale_the_shell_already_chose(self):
        # The shell (singularity-shell) got it right from the same helper:
        # nothing to correct, and the record says so.
        fake = self.run_session([dict(MBP16, scale=2.0)])
        self.assertEqual(self.randr(fake), [])
        self.assertEqual(json.loads(self.stamps()[0].read_text())["action"], "kept")

    def test_saved_settings_are_kept_and_still_applied_to_the_compositor(self):
        # A saved choice still has to reach the compositor, and the cursor and
        # font dpi must follow the scale that is actually in use.
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(
            json.dumps({"monitors": [{"name": "eDP-1", "scale": 1.5, "enabled": True}]})
        )
        fake = self.run_session([MBP16])
        self.assertEqual(self.randr(fake), [["--output", "eDP-1", "--scale", "1.5"]])
        self.assertIn(
            ["gsettings", "set", "org.gnome.desktop.interface", "cursor-size", "24"],
            self.gsettings(fake),
        )
        # the cursor/font scale and the compositor scale are the same number
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1.5"],
            self.gsettings(fake),
        )

    def test_unnamed_output_gets_its_policy_scale(self):
        # A saved displays.json naming one output drives that output by the
        # saved value, but ANOTHER output the file does not name has its
        # POLICY scale stored in per_output so the apply loop applies it too.
        # MONITOR_1200P starts at 2.0 (wrong) and asks for policy 1.0, so the
        # session must push 1 to it; per_output had no entry for DP-1 before
        # the fix and it was left at 2.
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(
            json.dumps({"monitors": [{"name": "eDP-1", "scale": 2.0, "enabled": True}]})
        )
        fake = self.run_session([MBP16, {**MONITOR_1200P, "scale": 2.0}])
        # eDP-1 keeps its saved 2x; DP-1 is pushed from 2 to the policy 1x.
        self.assertEqual(
            self.randr(fake),
            [
                ["--output", "eDP-1", "--scale", "2"],
                ["--output", "DP-1", "--scale", "1"],
            ],
            "saved value for the named output, policy value for the unnamed one",
        )
        # The desktop scale (what cursor and font follow) is the lower of the
        # two per-output values: saved 2 and policy 1 give a 1x desktop.
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )
        self.assertIn(
            ["gsettings", "set", "org.gnome.desktop.interface", "cursor-size", "24"],
            self.gsettings(fake),
        )

    def test_saved_settings_use_the_desktop_scale_not_the_greeter_one(self):
        # Two saved outputs at 2 and 1: the desktop scale (what cursor and font
        # follow) is the lowest, matching the no-saved policy direction. The
        # greeter scale for the same outputs would be 2, so this pins down that
        # the saved path does not borrow the greeter's question.
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(
            json.dumps(
                {
                    "monitors": [
                        {"name": "eDP-1", "scale": 2.0, "enabled": True},
                        {"name": "DP-1", "scale": 1.0, "enabled": True},
                    ]
                }
            )
        )
        fake = self.run_session([MBP16, MONITOR_1200P])
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )
        self.assertIn(
            ["gsettings", "set", "org.gnome.desktop.interface", "cursor-size", "24"],
            self.gsettings(fake),
        )

    def test_monitor_without_edid_size_stays_1x(self):
        fake = self.run_session([MONITOR_NO_EDID_SIZE])
        self.assertEqual(self.randr(fake), [])
        # ... but it is still a session start: the failed density is recorded.
        self.assertEqual(len(self.stamps()), 1)

    def test_two_outputs_get_one_desktop_scale_the_lowest(self):
        # A 4K 27" (1.5x) beside a 1080p 24" (1x): one screen space, so the
        # desktop runs at the LOWEST scale, 1x, on both outputs. The 4K panel
        # is not left at 1.5x with the second monitor cropped.
        hd = output(
            "HDMI-A-1", (527, 296), [mode(1920, 1080, preferred=True, current=True)]
        )
        fake = self.run_session(
            [
                dict(MONITOR_4K_27, scale=1.5),
                dict(hd, scale=1.0),
            ]
        )
        self.assertEqual(
            self.randr(fake), [["--output", "DP-2", "--scale", "1"]]
        )
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )

    def test_a_second_output_does_not_reopen_the_hidpi_panel(self):
        # The saved-settings path is the one that keeps a per-output scale:
        # the shell's own outputs are per-output, so a HiDPI laptop beside a
        # 1080p dock is not forced to 1x there.
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(
            json.dumps(
                {
                    "monitors": [
                        {"name": "eDP-1", "scale": 2.0, "enabled": True},
                        {"name": "DP-1", "scale": 1.0, "enabled": True},
                    ]
                }
            )
        )
        fake = self.run_session([MBP16, MONITOR_1200P])
        # the panel is raised to 2x; the dock is already at 1x, so it is kept
        self.assertEqual(
            self.randr(fake), [["--output", "eDP-1", "--scale", "2"]]
        )

    def test_greeter_and_desktop_disagree_on_purpose_on_a_mismatch(self):
        # The greeter (highest: the login card matches the lock on the densest
        # panel) is a different question from the desktop (lowest: one space).
        self.assertEqual(nds.session_scale([MONITOR_4K_27, MONITOR_1200P], False)[0], 1.5)
        self.assertEqual(nds.session_scale([MONITOR_4K_27, MONITOR_1200P], True)[0], 1.0)

    def test_a_failed_apply_is_recorded_and_retried(self):
        self.run_session([MBP16], set_rc=1)
        # the record says "failed", so a later session retries
        self.assertEqual(json.loads(self.stamps()[0].read_text())["action"], "failed")
        again = self.run_session([MBP16])
        self.assertEqual(self.randr(again), [["--output", "eDP-1", "--scale", "2"]])

    def test_home_dir_cannot_be_escaped_by_the_user_name(self):
        # USER comes from the environment. An absolute value would make the
        # join ignore the prefix and ".." would walk out of it, so the name is
        # reduced to one component before it is joined.
        with tempfile.TemporaryDirectory() as tmp:
            prefix = Path(tmp).resolve()
            for bad in ("../../../etc", "/abs/path", "..", "a/b", ""):
                with mock.patch.dict(os.environ, {"USER": bad}):
                    got = nds.home_dir(tmp)
                    self.assertTrue(os.path.isabs(str(got)), (bad, got))
                    self.assertIn(prefix, got.resolve().parents, (bad, got))
                    self.assertEqual(got.parent, prefix / "home", (bad, got))

    def test_xsettingsd_conf_carries_the_font_dpi(self):
        # Xft/DPI has no GSettings key: Xwayland clients only get it from this
        # file, so it has to be written, not just defined. xsettingsd parses
        # plain "Name value" lines, NOT XML, and Xft/DPI is in 1024ths of a
        # dpi -- assert the exact file content so an unparseable format (the
        # old XML document) cannot pass again.
        for scale, dpi_line in (
            (1.0, "Xft/DPI 98304\n"),  # 96 dpi * 1024
            (1.5, "Xft/DPI 147456\n"),  # 144 dpi * 1024
            (2.0, "Xft/DPI 196608\n"),  # 192 dpi * 1024
        ):
            with tempfile.TemporaryDirectory() as tmp:
                self.assertTrue(
                    nds.write_gsettings(
                        nds.apply_values(scale), root=tmp, runner=FakeRandr([])
                    )
                )
                conf = nds.home_dir(tmp) / ".config" / "xsettingsd" / "xsettingsd.conf"
                self.assertTrue(conf.exists(), conf)
                text = conf.read_text()
                self.assertEqual(text, dpi_line, scale)
                self.assertNotIn("<", text, "xsettingsd does not parse XML")

    def test_gsettings_nonzero_exit_is_logged(self):
        # A schema mismatch is a non-zero exit, not an exception.
        class Failing(FakeRandr):
            def __call__(self, argv, **kw):
                res = super().__call__(argv, **kw)
                if argv[0].endswith("gsettings"):
                    return subprocess.CompletedProcess(argv, 1, "", "no such schema")
                return res

        buf = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(buf):
            nds.write_gsettings(nds.apply_values(1.5), root=tmp, runner=Failing([]))
        self.assertIn("no such schema", buf.getvalue())

    def test_a_saved_scale_survives_an_unreadable_mode(self):
        # The saved 1.5 must still drive the cursor when the compositor will
        # not report a current mode: "no mode" is not "no opinion".
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(json.dumps({"monitors": [{"name": "eDP-1", "scale": 1.5}]}))
        no_mode = {k: v for k, v in MBP16.items() if k != "modes"}
        fake = self.run_session([no_mode])
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1.5"],
            self.gsettings(fake),
        )

    def test_a_saved_scale_is_never_overridden_by_another_output(self):
        # The desktop scale (cursor/font) is the minimum, but that number must
        # never become the per-output scale: the user saved 2x on eDP-1 and
        # eDP-1 must be set to 2x even though the 1080p panel pulls the
        # desktop scale to 1.
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(
            json.dumps({"monitors": [{"name": "eDP-1", "scale": 2.0, "enabled": True}]})
        )
        fake = self.run_session([MBP16, MONITOR_1200P])
        self.assertEqual(
            self.randr(fake), [["--output", "eDP-1", "--scale", "2"]],
            "the saved 2x must still be pushed to the compositor",
        )
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )

    def test_saved_scales_rejects_values_it_cannot_use(self):
        # Regression: saved_scales() ran float() on each saved scale and
        # accepted zero, negatives, NaN, infinity and out-of-range numbers.
        # A sane saved value is finite and within 0.5-4; anything else is a
        # logged fallback to 1, never a value a later step has to sanitise.
        for bad in (
            0, "0", -2, "-2", "nan", "inf", float("nan"), float("inf"),
            100, 0.1, "junk", "",
        ):
            self.write_saved([{"name": "eDP-1", "scale": bad}])
            self.assertEqual(nds.saved_scales(), {"eDP-1": 1.0}, repr(bad))
        # An absent scale is the quiet 1 default, not a corrupt value.
        self.write_saved([{"name": "eDP-1"}])
        self.assertEqual(nds.saved_scales(), {"eDP-1": 1.0})
        for good in (0.5, 1.0, 1.25, 1.5, 2.0, 4.0):
            self.write_saved([{"name": "eDP-1", "scale": good}])
            self.assertEqual(nds.saved_scales(), {"eDP-1": good}, repr(good))

    def test_an_explicit_zero_saved_scale_is_logged_as_unusable(self):
        # Regression: float(mon.get("scale") or 1.0) silently defaulted an
        # explicit 0 (or "", or null) to 1 before validation, so the promised
        # "unusable saved scale" log line was not logged for it. The raw value
        # is read first now and the validation branch does the logging.
        for bad in (0, "0", "", None):
            self.write_saved([{"name": "eDP-1", "scale": bad}])
            buf = io.StringIO()
            with contextlib.redirect_stderr(buf):
                self.assertEqual(nds.saved_scales(), {"eDP-1": 1.0}, repr(bad))
            self.assertIn("unusable saved scale", buf.getvalue(), repr(bad))
        # An absent key stays the quiet 1 default: no log line.
        self.write_saved([{"name": "eDP-1"}])
        buf = io.StringIO()
        with contextlib.redirect_stderr(buf):
            self.assertEqual(nds.saved_scales(), {"eDP-1": 1.0})
        self.assertEqual(buf.getvalue(), "")

    def test_corrupt_saved_scales_never_reach_wlr_randr(self):
        # Regression: the per-output `want` came straight from saved_scales()
        # into `wlr-randr --output ... --scale`; apply_values() only sanitised
        # the desktop-wide number, so "0", -2, inf or an out-of-range value
        # was serialized into a compositor command that cannot take it.
        for bad in (
            0, "0", -2, "nan", "inf", float("nan"), float("inf"), 100, 0.1,
        ):
            self.write_saved([{"name": "eDP-1", "scale": bad}])
            # The panel sits at 2x, so a fallback to 1x must produce a real
            # `--scale 1` call -- proving the sanitised value is what reaches
            # the compositor, not merely that no call happened.
            fake = self.run_session([dict(MBP16, scale=2.0)])
            for call in self.randr(fake):
                value = float(call[call.index("--scale") + 1])
                self.assertTrue(
                    math.isfinite(value) and 0.5 <= value <= 4.0, (bad, call)
                )
            self.assertEqual(
                self.randr(fake), [["--output", "eDP-1", "--scale", "1"]], repr(bad)
            )
            self.assertIn(
                ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
                self.gsettings(fake),
                repr(bad),
            )

    def test_a_corrupt_saved_scale_does_not_poison_the_desktop_minimum(self):
        # One sane saved 2x beside a corrupt entry: the desktop minimum (what
        # the cursor and font follow) must be the corrupt entry's 1x fallback,
        # never NaN/inf/0 -- and the sane entry is still pushed per-output.
        self.write_saved(
            [
                {"name": "eDP-1", "scale": 2.0},
                {"name": "DP-1", "scale": float("nan")},
            ]
        )
        fake = self.run_session([MBP16, MONITOR_1200P])
        self.assertEqual(
            self.randr(fake), [["--output", "eDP-1", "--scale", "2"]]
        )
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )
        self.assertIn(
            ["gsettings", "set", "org.gnome.desktop.interface", "cursor-size", "24"],
            self.gsettings(fake),
        )

    def test_a_non_object_displays_json_is_no_saved_config(self):
        # A corrupt file whose top level is not an object (a list, a string,
        # null, a number) must read as "no saved config" -- the policy decides
        # -- not raise AttributeError out of saved_scales() and skip the whole
        # session scale step.
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True, exist_ok=True)
        for content in ("[]", '"junk"', "null", "123"):
            cfg.write_text(content)
            self.assertEqual(nds.saved_scales(), {}, content)
        cfg.write_text("[]")
        fake = self.run_session([MBP16])
        self.assertEqual(self.randr(fake), [["--output", "eDP-1", "--scale", "2"]])

    def test_phys_mm_always_returns_two_ints(self):
        # phys_mm() is unpacked as *phys_mm(out) into a four-argument policy
        # call, so a wrong length or a None would raise far from the cause.
        for out in (
            {},
            {"physical_size": None},
            {"physical_size": "junk"},
            {"physical_size": {"width": "x", "height": None}},
            {"physical_size": {"width": -5, "height": 10}},
            {"physical_size": {"width": 597, "height": 336}},
        ):
            got = nds.phys_mm(out)
            self.assertIsInstance(got, tuple, out)
            self.assertEqual(len(got), 2, out)
            self.assertTrue(all(isinstance(v, int) for v in got), (out, got))

    def test_apply_values_rejects_a_scale_it_cannot_use(self):
        for bad in (None, "x", 0, -2, float("nan"), float("inf")):
            self.assertEqual(nds.apply_values(bad)["scale"], 1.0, bad)
        self.assertEqual(nds.apply_values(1.5)["cursor_size"], 24)

    def test_an_inherited_schema_dir_is_kept(self):
        # A vendor schema dir this helper does not know about must survive:
        # deleting it would point gsettings at the compiled-in default.
        self.assertEqual(nds.scheme_search_path([], "/vendor/schemas"), "/vendor/schemas")
        self.assertEqual(
            nds.scheme_search_path(["/a"], "/b:/a"), "/a:/b",
            "found dirs first, inherited kept, no duplicates",
        )
        self.assertEqual(nds.scheme_search_path(["rel"], "/b"), "/b")

    def test_an_output_without_a_name_is_not_dropped(self):
        # read_outputs() used to filter out name-less outputs, so a driver that
        # reported one had its density ignored by the desktop scale entirely.
        nameless = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        fake = FakeRandr([nameless])
        nds.cmd_session(0, False, runner=fake, sleep=lambda _s: None)
        self.assertFalse(
            [c for c in fake.calls if "--output" in c],
            "a name-less output cannot be addressed, so it must not be",
        )
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )

    def test_session_scale_does_not_crash_on_an_unnamed_output(self):
        # Regression: session_scale() used to read out["name"] directly, so a
        # raw name-less output (as read_outputs() keeps) raised KeyError.
        nameless = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        scale, why = nds.session_scale([nameless], True)
        self.assertEqual(scale, 1.0)
        self.assertIn("unnamed output", why)

    def test_cmd_cursor_does_not_crash_on_an_unnamed_output(self):
        # Regression: session_scale() reads a raw name-less output through
        # output_name(); the greeter (55-greeter.sh) calls `cursor`, so an
        # unnamed 1080p-class output must print the 1x cursor (24), not crash.
        # cmd_cursor() skips nameless outputs (their policy cannot be acted on
        # and the greeter skips them too), so the 1x baseline is the answer.
        nameless = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        fake = FakeRandr([nameless])
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            nds.cmd_cursor(runner=fake)
        self.assertEqual(out.getvalue().strip(), "24")

    def test_nameless_output_is_never_addressed_without_saved_settings(self):
        # Regression: the no-saved branch stored the desktop scale under
        # output_name()'s stand-in and the apply loop then addressed it with
        # `wlr-randr --output <unnamed output ...>` -- a name the compositor
        # cannot resolve. A nameless HiDPI panel left at 1x makes the desktop
        # scale 2, which differs from its current scale: exactly the shape
        # that used to produce the fabricated --output call.
        nameless = {k: v for k, v in MBP16.items() if k != "name"}
        fake = self.run_session([nameless])
        self.assertEqual(self.randr(fake), [])
        # Its density still decides the desktop scale (227 ppi -> 2x).
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "2"],
            self.gsettings(fake),
        )

    def test_nameless_output_is_never_addressed_with_saved_settings(self):
        # Same rule in the saved branch: the stand-in name must not reach
        # wlr-randr when a saved config exists either, and the nameless
        # panel's policy density still pulls the desktop minimum down.
        self.write_saved([{"name": "eDP-1", "scale": 2.0, "enabled": True}])
        nameless = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        fake = self.run_session([MBP16, nameless])
        self.assertEqual(
            self.randr(fake), [["--output", "eDP-1", "--scale", "2"]]
        )
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )

    def test_nameless_output_keeps_its_scale_when_the_desktop_differs(self):
        # The no-saved branch with two outputs: the desktop scale (1) differs
        # from the nameless output's current scale (2). Only the named output
        # may be addressed; the nameless one keeps what the compositor has.
        nameless = {k: v for k, v in MONITOR_1200P.items() if k != "name"}
        nameless["scale"] = 2.0
        fake = self.run_session([dict(MBP16, scale=2.0), nameless])
        self.assertEqual(
            self.randr(fake), [["--output", "eDP-1", "--scale", "1"]]
        )
        self.assertFalse(
            any("<unnamed" in " ".join(c) for c in fake.calls), fake.calls
        )

    def test_named_output_missing_from_saved_config_still_takes_policy(self):
        # The branch's intent, for a NAMED output the saved config does not
        # name: its policy scale must reach the apply loop, not only the
        # desktop minimum. HDMI-A-1 starts at 2.0 (wrong) and its policy is
        # 1.0, so the session must push it to 1 -- alongside the saved 2x
        # eDP-1, which is left alone because 2 == its saved value.
        self.write_saved([{"name": "eDP-1", "scale": 2.0, "enabled": True}])
        hdmi = dict(MONITOR_1200P, name="HDMI-A-1", scale=2.0)
        fake = self.run_session([dict(MBP16, scale=2.0), hdmi])
        self.assertEqual(
            self.randr(fake), [["--output", "HDMI-A-1", "--scale", "1"]]
        )
        # The desktop scale is the lowest of saved 2 and policy 1.
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )

    def test_saved_scale_counts_alongside_the_unnamed_policy(self):
        # A saved 2x panel plus an unnamed 1x-class panel: the desktop scale is
        # the lower one. Taking only the saved entry would give 2x here.
        cfg = Path(self.env["XDG_CONFIG_HOME"]) / "singularity" / "displays.json"
        cfg.parent.mkdir(parents=True)
        cfg.write_text(
            json.dumps({"monitors": [{"name": "eDP-1", "scale": 2.0, "enabled": True}]})
        )
        self.assertEqual(
            nds.session_scale([MBP16, MONITOR_1200P], True)[0], 1.0
        )
        fake = self.run_session([MBP16, MONITOR_1200P])
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "1"],
            self.gsettings(fake),
        )

    def test_one_failed_output_does_not_starve_the_cursor(self):
        # A compositor scale that would not stick on one output must not leave
        # the whole session with the wrong cursor: the outputs that DID take
        # the scale need a cursor sized for it.
        fake = FakeRandr([MBP16], set_rc=1)
        nds.cmd_session(0, False, runner=fake, sleep=lambda _s: None)
        self.assertIn(
            ["gsettings", "set", "dev.sinty.desktop", "output-scale", "2"],
            self.gsettings(fake),
        )
        self.assertIn(
            ["gsettings", "set", "org.gnome.desktop.interface", "cursor-size", "24"],
            self.gsettings(fake),
        )

    def test_dry_run_writes_nothing(self):
        fake = FakeRandr([MBP16])
        nds.cmd_session(0, True, runner=fake, sleep=lambda _s: None)
        self.assertFalse([c for c in fake.calls if c[0] == "gsettings"])
        self.assertEqual(self.stamps(), [])

    def test_cli_never_fails_without_wlr_randr(self):
        env = dict(os.environ, PATH="/nonexistent")
        res = subprocess.run(
            [sys.executable, str(HELPER), "session", "--settle", "0"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, res.stderr)


class SessionServiceTest(unittest.TestCase):
    """The session script itself: what 20-desktop.sh installs and 20/55 call."""

    def setUp(self):
        self.hook = (HERE.parent / "post-install" / "20-desktop.sh").read_text()
        self.greeter = (HERE.parent / "post-install" / "55-greeter.sh").read_text()

    def unit(self):
        start = self.hook.index("<<'DISPLAYSCALE'")
        end = self.hook.index("DISPLAYSCALE", start + 20)
        return self.hook[start + len("<<'DISPLAYSCALE'\n") : end].strip()

    def test_the_unit_runs_the_session_command(self):
        self.assertIn("ExecStart=/usr/local/bin/ncz-display-scale session", self.unit())

    def test_the_unit_is_not_first_login_only(self):
        # WantedBy=singularity-session.target + --global enable runs it on every
        # login for every user; a one-shot [Install] gate is what left O6N at 1.
        u = self.unit()
        self.assertIn("WantedBy=singularity-session.target", u)
        self.assertNotIn("first-login", u)
        self.assertIn("systemctl --global enable ncz-display-scale.service", self.hook)

    def test_the_session_launcher_applies_the_scale_before_painting(self):
        # ncz-singularity (SINGLAUNCH heredoc) starts the helper behind the
        # Wayland-socket wait, so it runs on every session start, not only when
        # the systemd user unit is reached.
        start = self.hook.index("<<'SINGLAUNCH'")
        end = self.hook.index("\nSINGLAUNCH", start)
        body = self.hook[start:end]
        self.assertIn("/usr/local/bin/ncz-display-scale session", body)
        self.assertIn("WAYLAND_DISPLAY", body)
        # and it is the same helper string the unit runs
        self.assertIn("ncz-display-scale session", self.unit())

    def test_the_greeter_takes_its_pointer_size_from_the_same_helper(self):
        # unquoted heredoc: the pointer size has to expand
        start = self.greeter.rindex("\n_greeter_cursor=")
        end = self.greeter.index("\nLABENV", start)
        self.assertIn('ncz-display-scale}" cursor \\', self.greeter[start:end])
        self.assertIn("XCURSOR_SIZE=$_greeter_cursor", self.greeter[start:end])


    def test_the_session_script_is_valid_shell(self):
        for text, name in ((self.hook, "20-desktop.sh"), (self.greeter, "55-greeter.sh")):
            res = subprocess.run(
                ["bash", "-n"], input=text, text=True, capture_output=True
            )
            self.assertEqual(res.returncode, 0, f"{name}: {res.stderr}")

    def test_the_kvm_test_iterator_applies_the_scale(self):
        # build/kvm-display-scale-check.sh drives the REAL helper against a
        # fixture and proves the session half of it end to end (see the script).
        check = HERE.parent / "build" / "kvm-display-scale-check.sh"
        self.assertTrue(check.exists(), check)
        res = subprocess.run(["bash", str(check)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("kvm-display-scale-check:", res.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
