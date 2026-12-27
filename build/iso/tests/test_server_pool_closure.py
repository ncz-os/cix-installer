import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


closure = load("closure", ROOT / "build/server-pool-closure.py")
writer = load("writer", ROOT / "build/iso/write-usb-image.py")


class ClosureTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.addCleanup(self.tmp.cleanup)
        self.mirror = self.root / "mirror"
        self.index = self.mirror / "dists/forky/main/binary-amd64/Packages"
        self.index.parent.mkdir(parents=True)
        self.status = self.root / "status"
        self.status.write_text(
            "Package: installed\nVersion: 2\nArchitecture: amd64\nStatus: install ok installed\n\n"
        )
        self.records = []

    def add(self, name, version="1", **fields):
        filename = f"pool/main/{name}_{version}_amd64.deb"
        p = self.mirror / filename
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(name.encode())
        record = {
            "Package": name,
            "Version": version,
            "Architecture": "amd64",
            "Filename": filename,
            **fields,
        }
        self.records.append(record)
        self.index.write_text(
            "".join(
                "".join(f"{k}: {v}\n" for k, v in row.items()) + "\n"
                for row in self.records
            )
        )

    def resolve(self, seeds):
        return closure.resolve(
            self.mirror,
            self.status,
            "amd64",
            {name: ["fixture.pkgs"] for name in seeds},
        )

    def test_closure_and_determinism(self):
        self.add(
            "server",
            Depends="child, missing | virtual (>= 2), installed (>= 2)",
            **{"Pre-Depends": "pre"},
        )
        self.add("child", Depends="leaf (>= 2)")
        self.add("leaf", "1")
        self.add("leaf", "2")
        self.add("provider", Provides="virtual (= 2)")
        self.add("pre")
        self.add("desktop")
        packages, base, external, absent = self.resolve(["server"])
        self.assertEqual(
            {(p["Package"], p["Version"]) for p in packages},
            {
                ("server", "1"),
                ("child", "1"),
                ("leaf", "2"),
                ("provider", "1"),
                ("pre", "1"),
            },
        )
        self.assertEqual(base, ["installed (>= 2)"])
        self.assertEqual(external, [])
        self.assertEqual(absent, [])
        self.assertEqual((packages, base, external, absent), self.resolve(["server"]))
        for n in ("one", "two"):
            closure.write_repository(
                self.mirror, self.root / n, "forky", "amd64", packages
            )
        for path in (self.root / "one").rglob("*"):
            if path.is_file():
                self.assertEqual(
                    path.read_bytes(),
                    (
                        self.root / "two" / path.relative_to(self.root / "one")
                    ).read_bytes(),
                )

    def test_unresolved_seed_and_dependency(self):
        self.add("server", Depends="missing")
        for seed in ("absent", "server"):
            with self.assertRaisesRegex(ValueError, "unresolved"):
                self.resolve([seed])

    def test_versions(self):
        for low, high in [
            ("1.0~rc1", "1.0"),
            ("1.0-2", "1.0-10"),
            ("1:99", "2:1"),
            ("1.0", "1.0+git"),
        ]:
            self.assertLess(closure.version_compare(low, high), 0)

    def test_external_seed_and_dependency(self):
        registry = self.root / "components.tsv"
        registry.write_text(
            "# name\tkind\tsource\tarch\n"
            "external-seed\tncz-apt\trepo\tamd64\n"
            "external-dep\tncz-apt\trepo\tall\n"
            "wrong-arch\tncz-apt\trepo\tarm64\n"
            "not-ncz\tdebian\trepo\tamd64\n"
        )
        external = closure.external_ncz_packages(registry, "amd64")
        self.assertEqual(external, {"external-seed", "external-dep"})
        self.add("server", Depends="external-dep (>= 2)")
        packages, _, recorded, absent = closure.resolve(
            self.mirror,
            self.status,
            "amd64",
            {"external-seed": ["hook"], "server": ["fixture.pkgs"]},
            external,
        )
        self.assertEqual([p["Package"] for p in packages], ["server"])
        self.assertEqual(recorded, ["external-dep", "external-seed"])
        self.assertEqual(absent, [])
        for missing in ("wrong-arch", "not-ncz", "unknown"):
            with self.assertRaisesRegex(ValueError, "unresolved seed"):
                closure.resolve(
                    self.mirror,
                    self.status,
                    "amd64",
                    {missing: ["fixture.pkgs"]},
                    external,
                )
        names = self.root / "external.txt"
        names.write_text("external-seed # approved\n")
        self.assertEqual(
            closure.external_ncz_packages(registry, "amd64", names), {"external-seed"}
        )
        names.write_text("wrong-arch\n")
        with self.assertRaisesRegex(ValueError, "not approved"):
            closure.external_ncz_packages(registry, "amd64", names)

    def test_external_does_not_bypass_mirror_version_constraint(self):
        self.add("external", "1")
        self.add("server", Depends="external (>= 2)")
        with self.assertRaisesRegex(ValueError, "unresolved server"):
            closure.resolve(
                self.mirror,
                self.status,
                "amd64",
                {"server": ["fixture.pkgs"]},
                {"external"},
            )

    def test_hook_seeds_absent_and_dependencies_remain_required(self):
        self.add("present-hook", Depends="leaf")
        self.add("leaf")
        seeds = {"initramfs-tools": ["hook"], "present-hook": ["hook"]}
        packages, _, _, absent = closure.resolve(
            self.mirror, self.status, "amd64", seeds
        )
        self.assertEqual(absent, ["initramfs-tools"])
        self.assertEqual([p["Package"] for p in packages], ["leaf", "present-hook"])
        _, _, _, absent = closure.resolve(
            self.mirror, self.status, "amd64", {"installed": ["hook"]}
        )
        self.assertEqual(absent, ["installed"])
        with self.assertRaisesRegex(ValueError, "unresolved seed: initramfs-tools"):
            closure.resolve(
                self.mirror,
                self.status,
                "amd64",
                {"initramfs-tools": ["hook", "installer-base.pkgs"]},
            )
        self.add("broken-hook", Depends="missing-dependency")
        with self.assertRaisesRegex(
            ValueError, "unresolved broken-hook: missing-dependency"
        ):
            closure.resolve(
                self.mirror, self.status, "amd64", {"broken-hook": ["hook"]}
            )

    def test_seed_origins_include_all_manifest_and_hook_sources(self):
        manifests = self.root / "manifests"
        manifests.mkdir()
        (manifests / "installer-base-amd64.pkgs").write_text("common\nlibpam-systemd\n")
        (manifests / "installer-base.pkgs").write_text("common\n")
        (manifests / "firmware.pkgs").write_text("common\n")
        (manifests / "install-extra.pkgs").write_text("extra\n")
        (manifests / "install-extra-amd64.pkgs").write_text("ncz-t2-fancontrol\n")
        seeds = closure.server_seeds(self.root, "amd64")
        self.assertEqual(
            seeds["common"], ["firmware.pkgs", "installer-base-amd64.pkgs"]
        )
        self.assertEqual(seeds["libpam-systemd"], ["hook", "installer-base-amd64.pkgs"])
        self.assertEqual(seeds["initramfs-tools"], ["hook"])
        self.assertEqual(seeds["ncz-t2-fancontrol"], ["install-extra-amd64.pkgs"])
        self.assertNotIn("ncz-t2-fancontrol", closure.server_seeds(self.root, "arm64"))

    def test_server_pool_must_carry_text_iconv(self):
        # The debootstrap stub installs it from this pool. "hook" seeds may be absent, so it must not be one.
        for arch in ("amd64", "arm64"):
            self.assertEqual(
                closure.server_seeds(ROOT, arch)["libtext-iconv-perl"],
                ["install-extra.pkgs"],
            )

    def test_cli_report_records_external_list(self):
        self.add("server", Depends="apple-t2-audio-config")
        names = self.root / "external.txt"
        names.write_text("apple-firmware-script\napple-t2-audio-config\n")
        report = self.root / "report.json"
        argv = [
            "server-pool-closure.py",
            "--mirror",
            str(self.mirror),
            "--status",
            str(self.status),
            "--arch",
            "amd64",
            "--suite",
            "forky",
            "--output",
            str(self.root / "output"),
            "--report",
            str(report),
            "--external-list",
            str(names),
        ]
        with (
            mock.patch.object(
                closure,
                "server_seeds",
                return_value={
                    "server": ["installer-base-amd64.pkgs"],
                    "apple-firmware-script": ["hook"],
                    "initramfs-tools": ["hook"],
                },
            ),
            mock.patch("sys.argv", argv),
        ):
            closure.main()
        self.assertEqual(
            json.loads(report.read_text())["external_ncz_apt"],
            ["apple-firmware-script", "apple-t2-audio-config"],
        )
        result = json.loads(report.read_text())
        self.assertEqual(result["hook_seeds_absent"], ["initramfs-tools"])
        self.assertIn(
            {"name": "server", "origins": ["installer-base-amd64.pkgs"]},
            result["seeds"],
        )

    def test_writer_escape_hatch_and_missing_status(self):
        self.add("server")
        assets = self.root / "assets"
        (assets / writer.SERVER_ONLINE_ASSET_DIRS[0]).mkdir(parents=True)
        bundle, pool = self.root / "assets.tar.gz", self.root / "pool.tar.gz"
        with mock.patch.object(
            writer, "offline_mirror_root", return_value=(self.mirror, "forky")
        ):
            with (
                mock.patch.dict(os.environ, {}, clear=True),
                self.assertRaisesRegex(RuntimeError, "base squashfs missing"),
            ):
                writer.build_server_archives(
                    assets,
                    bundle,
                    pool,
                    converged_arch="amd64",
                    base_layer=self.root / "missing.squashfs",
                )
            with mock.patch.dict(os.environ, {"NCZ_SERVER_POOL_FULL": "1"}, clear=True):
                writer.build_server_archives(
                    assets, bundle, pool, converged_arch="amd64"
                )
                self.assertTrue(pool.is_file())
            for seed in closure.server_seeds(ROOT, "amd64"):
                if seed not in (
                    "apple-firmware-script",
                    "apple-t2-audio-config",
                    "initramfs-tools",
                ):
                    self.add(seed)
            external_list = self.root / "external-list"
            external_list.write_text("apple-firmware-script\napple-t2-audio-config\n")
            with mock.patch.dict(
                os.environ,
                {
                    "NCZ_SERVER_POOL_BASE_STATUS": str(self.status),
                    "NCZ_SERVER_POOL_EXTERNAL_LIST": str(external_list),
                },
                clear=True,
            ):
                writer.build_server_archives(
                    assets, bundle, pool, converged_arch="amd64"
                )
                report = json.loads(
                    pool.with_name(pool.name + ".closure.json").read_text()
                )
                self.assertIn(
                    {"name": "libpam-systemd", "origins": ["hook"]}, report["seeds"]
                )
                self.assertNotIn(
                    "ncz-screensavers", [seed["name"] for seed in report["seeds"]]
                )
                self.assertEqual(report["hook_seeds_absent"], ["initramfs-tools"])
                self.assertEqual(
                    report["external_ncz_apt"],
                    ["apple-firmware-script", "apple-t2-audio-config"],
                )
                first = pool.read_bytes()
                writer.build_server_archives(
                    assets, bundle, pool, converged_arch="amd64"
                )
                self.assertEqual(first, pool.read_bytes())

    def test_writer_extracts_base_status_with_unsquashfs(self):
        assets = self.root / "assets"
        (assets / writer.SERVER_ONLINE_ASSET_DIRS[0]).mkdir(parents=True)
        base = self.root / "payload" / "base.squashfs"
        base.parent.mkdir()
        base.write_bytes(b"base fixture")
        for seed in closure.server_seeds(ROOT, "amd64"):
            if seed not in ("apple-firmware-script", "apple-t2-audio-config"):
                self.add(seed)
        stub_dir = self.root / "bin"
        stub_dir.mkdir()
        stub = stub_dir / "unsquashfs"
        stub.write_text(
            '#!/bin/sh\nprintf "%s\\n" "$@" > "$STUB_ARGS"\n/bin/cat "$STUB_STATUS"\n'
        )
        stub.chmod(0o755)
        args_file = self.root / "unsquashfs-args"
        work = self.root / "work"
        work.mkdir()
        bundle, pool = work / "assets.tar.gz", work / "pool.tar.gz"
        env = {
            "PATH": str(stub_dir),
            "STUB_ARGS": str(args_file),
            "STUB_STATUS": str(self.status),
        }
        with (
            mock.patch.object(
                writer, "offline_mirror_root", return_value=(self.mirror, "forky")
            ),
            mock.patch.dict(os.environ, env, clear=True),
        ):
            writer.build_server_archives(
                assets, bundle, pool, converged_arch="amd64", base_layer=base
            )
            first_pool = pool.read_bytes()
            self.assertEqual(
                args_file.read_text().splitlines(),
                ["-cat", str(base), "var/lib/dpkg/status"],
            )
            report = json.loads(pool.with_name(pool.name + ".closure.json").read_text())
            self.assertTrue(report["packages"])
            self.assertEqual(list(work.glob("server-pool-*")), [])
            args_file.unlink()
            with mock.patch.dict(
                os.environ, {"NCZ_SERVER_POOL_BASE_STATUS": str(self.status)}
            ):
                writer.build_server_archives(
                    assets,
                    bundle,
                    pool,
                    converged_arch="amd64",
                    base_layer=self.root / "missing",
                )
            self.assertFalse(args_file.exists())
            self.assertEqual(first_pool, pool.read_bytes())
            stub.write_text("#!/bin/sh\nexit 3\n")
            with self.assertRaisesRegex(
                RuntimeError, "cannot extract base dpkg status"
            ):
                writer.build_server_archives(
                    assets, bundle, pool, converged_arch="amd64", base_layer=base
                )
            self.assertEqual(list(work.glob("server-pool-*")), [])
            stub.unlink()
            with self.assertRaisesRegex(RuntimeError, "unsquashfs is required"):
                writer.build_server_archives(
                    assets, bundle, pool, converged_arch="amd64", base_layer=base
                )

    def test_converged_uses_payload_base_layer(self):
        payload, medium, work = (
            self.root / name for name in ("payload", "medium", "work")
        )
        for directory in (payload, medium, work):
            directory.mkdir()
        with (
            mock.patch.object(writer, "expanded_bytes", return_value=4096),
            mock.patch.object(writer, "_desktop_payload_mode", return_value="medium"),
            mock.patch.object(
                writer, "build_server_archives", side_effect=RuntimeError("stop")
            ) as build,
            self.assertRaisesRegex(RuntimeError, "stop"),
        ):
            writer.stage_converged_payload(payload, medium, "amd64", work, None)
        self.assertEqual(
            build.call_args.kwargs["base_layer"], payload / "base.squashfs"
        )

    def test_prebuilt_converged_archives_require_full_mode(self):
        payload, medium, work, server = (
            self.root / name for name in ("payload", "medium", "work", "server")
        )
        for directory in (payload, medium, work, server):
            directory.mkdir()
        for name in ("base.squashfs", "desktop.squashfs", "desktop.overlay-manifest"):
            (medium / name).write_bytes(name.encode())
        for name in ("ncz-assets-amd64.tar.gz", "ncz-pool-amd64.tar.gz"):
            (server / name).write_bytes(name.encode())
        with (
            mock.patch.object(writer, "expanded_bytes", return_value=4096),
            mock.patch.object(writer, "_desktop_payload_mode", return_value="medium"),
            mock.patch.object(writer, "stage_fetch_aria2c"),
            mock.patch.dict(os.environ, {}, clear=True),
        ):
            with self.assertRaisesRegex(RuntimeError, "prebuilt Server archives"):
                writer.stage_converged_payload(payload, medium, "amd64", work, server)
            with mock.patch.dict(os.environ, {"NCZ_SERVER_POOL_FULL": "1"}):
                manifests = writer.stage_converged_payload(
                    payload, medium, "amd64", work, server
                )
            self.assertEqual(
                [pin["path"] for pin in manifests["server"]["layers"]],
                ["ncz-assets-amd64.tar.gz", "ncz-pool-amd64.tar.gz"],
            )


if __name__ == "__main__":
    unittest.main()
