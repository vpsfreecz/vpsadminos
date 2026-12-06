"""Offline checks for live release selection, integrity and receipt boundaries."""

import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import runtime_install as installer


class RuntimeInstallTest(unittest.TestCase):
    def test_beam_dispatch_uses_minimal_distro_packages_and_full_arch_upgrade(self):
        script_path = Path(__file__).resolve().parents[1] / "install.sh"
        # Substitute only the test OS identity; execute the real shell dispatch
        # with package-manager/helper stubs, never install on the test host.
        source = script_path.read_text().replace('. /etc/os-release\n', '. "$B1_TEST_RELEASE"\n')
        for distro, package in (("ubuntu", "erlang-base"), ("arch", "erlang-core")):
            with self.subTest(distro=distro), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                commands = root / "commands"
                bindir = root / "bin"
                bindir.mkdir()
                for name in ("apt-get", "pacman", "python3"):
                    executable = bindir / name
                    executable.write_text('#!/bin/sh\nprintf "%s\\t" "$0" "$@" >> "$B1_TEST_COMMANDS"\n'
                                          'printf "\\n" >> "$B1_TEST_COMMANDS"\n')
                    executable.chmod(0o755)
                release = root / "os-release"
                release.write_text(f'ID={distro}\nVERSION_ID=24.04\n')
                environment = {**os.environ, "PATH": str(bindir) + os.pathsep + os.environ["PATH"],
                               "B1_TEST_RELEASE": str(release), "B1_TEST_COMMANDS": str(commands)}
                subprocess.run(["bash", "-c", source, str(script_path), distro, "beam", str(root / "prefix")],
                               env=environment, check=True, capture_output=True, text=True)
                calls = [line.rstrip("\t").split("\t") for line in commands.read_text().splitlines()]
                install = next(argv for argv in calls if package in argv)
                if distro == "ubuntu":
                    self.assertIn("install", install)
                    self.assertIn("--no-install-recommends", install)
                    self.assertTrue(any("update" in argv for argv in calls))
                else:
                    self.assertIn("-Syu", install)
                    self.assertIn("--needed", install)
                    self.assertEqual(len([argv for argv in calls if Path(argv[0]).name == "pacman"]), 1)
                self.assertNotIn("erlang", install)
                self.assertNotIn("erlang-nox", install)
                self.assertEqual(calls[-1][-3:], [distro, "beam", str(root / "prefix")])

    def test_beam_receipt_resolves_tools_and_distinguishes_erts_from_otp(self):
        for full_version in ("27.3.4.6", None):
            with self.subTest(otp_full_version=full_version), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                bindir = root / "bin"
                bindir.mkdir()
                installed = root / "installed"
                installed.mkdir()
                for name in ("erl", "erlc"):
                    executable = installed / name
                    executable.write_text("#!/bin/sh\nexit 0\n")
                    executable.chmod(0o755)
                    (bindir / name).symlink_to(executable)
                if full_version is not None:
                    version_file = installed / "releases/27/OTP_VERSION"
                    version_file.parent.mkdir(parents=True)
                    version_file.write_text(full_version + "\n")
                output = f"15.2.7.4\n27\n{installed}"
                with patch.dict(os.environ, {"PATH": str(bindir)}), \
                        patch.object(installer, "command", return_value=output) as query:
                    entry = installer.beam_entry()
                self.assertEqual(entry["id"], "beam")
                self.assertEqual(entry["version"], "15.2.7.4")
                self.assertEqual(entry["otp_release"], "27")
                self.assertEqual(entry["otp_full_version"], full_version)
                self.assertEqual(entry["version_output"], output)
                self.assertEqual(entry["tools"], {name: str(installed / name) for name in ("erl", "erlc")})
                argv = query.call_args.args[0]
                self.assertEqual(argv[1:4], ["-noshell", "-noinput", "-eval"])
                self.assertIn("erlang:system_info(version)", argv[4])
                self.assertIn("erlang:system_info(otp_release)", argv[4])
                receipt = installer.make_receipt("ubuntu", "beam", root, [entry], {"ID": "ubuntu"})
                self.assertEqual(json.loads(json.dumps(receipt))["runtimes"], [entry])

    def test_node_selects_latest_patch_in_required_lts_track(self):
        releases = [
            {"version": "v27.0.0-alpha.1", "lts": False, "files": ["linux-x64"]},
            {"version": "v26.1.0", "lts": "Future", "files": ["linux-x64"]},
            {"version": "v24.9.0", "lts": "Krypton", "files": ["linux-x64"]},
            {"version": "v24.10.0", "lts": "Krypton", "files": ["linux-x64"]},
            {"version": "v24.11.0", "lts": "Krypton", "files": ["osx-x64"]},
        ]
        self.assertEqual(installer.select_node(releases)["version"], "v24.10.0")
        with self.assertRaisesRegex(ValueError, "no stable Node 24"):
            installer.select_node(releases[:2])

    def test_graal_requires_stable_java25_and_matching_checksum_asset(self):
        def release(name, date, archive, **extra):
            return {"tag_name": name, "published_at": date, "assets": [
                {"name": archive, "browser_download_url": "https://example.test/" + archive},
                {"name": archive + ".sha256", "browser_download_url": "https://example.test/sum"},
            ], **extra}

        archive = "graalvm-community-jdk-25i6-25.0.5.1_linux-x64_bin.tar.gz"
        selected = release("current", "2026-11-24", archive)
        releases = [
            release("preview", "2026-12-01", archive, prerelease=True),
            release("draft", "2026-12-02", archive, draft=True),
            release("new-major", "2026-12-03", archive.replace("jdk-25", "jdk-26")),
            selected,
            release("older", "2026-10-01", "graalvm-community-jdk-25.0.2_linux-x64_bin.tar.gz"),
        ]
        self.assertEqual(installer.select_graal(releases)["release"], "current")
        selected["assets"].pop()
        self.assertEqual(installer.select_graal(releases)["release"], "older")
        with self.assertRaisesRegex(ValueError, "no stable Graal"):
            installer.select_graal(releases[:3])

    def test_dotnet_selects_exact_runtime_not_apphost_or_another_patch(self):
        runtime = {"name": "dotnet-runtime-linux-x64.tar.gz", "rid": "linux-x64", "hash": "h"}
        data = {"releases": [
            {"runtime": {"version": "10.0.15", "files": [runtime]}},
            {"runtime": {"version": "10.0.12", "files": [
                {**runtime, "name": "dotnet-apphost-pack-linux-x64.tar.gz"}, runtime]}},
        ]}
        self.assertIs(installer.select_dotnet(data, "10.0.12"), runtime)
        with self.assertRaisesRegex(ValueError, "no exact .NET"):
            installer.select_dotnet(data, "10.0.11")

    def test_checksum_rejects_mismatch_and_malformed_value(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "archive"
            archive.write_bytes(b"vendor archive")
            expected = installer.digest(archive, "sha512")
            self.assertEqual(installer.verify(archive, expected, "sha512"), expected)
            with self.assertRaisesRegex(ValueError, "mismatch"):
                installer.verify(archive, "0" * 128, "sha512")
            with self.assertRaisesRegex(ValueError, "invalid vendor checksum"):
                installer.verify(archive, "not-a-hash")

    def test_extraction_rejects_archive_path_escape(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            archive = root / "bad.tar.gz"
            with tarfile.open(archive, "w:gz") as stream:
                info = tarfile.TarInfo("../outside")
                info.size = 3
                stream.addfile(info, io.BytesIO(b"bad"))
            with self.assertRaises(tarfile.FilterError):
                installer.extract(archive, root / "install")
            self.assertFalse((root / "outside").exists())

    def test_receipt_rejects_duplicate_ids_and_relative_tools(self):
        entry = {"id": "go", "version": "go1.26.9", "version_output": "go version go1.26.9 linux/amd64",
                 "tools": {"go": "/usr/lib/go-1.26/bin/go"}}
        release = {"ID": "ubuntu", "VERSION_ID": "24.04", "VERSION_CODENAME": "noble",
                   "PRETTY_NAME": "Ubuntu 24.04 LTS"}
        receipt = installer.make_receipt("ubuntu", "go", Path("/opt/private"), [entry], release)
        self.assertEqual(receipt["runtimes"], [entry])
        self.assertEqual(receipt["receipts"]["packages"], "/opt/private/packages.txt")
        self.assertEqual(receipt["os_release"], release)
        with self.assertRaisesRegex(ValueError, "duplicate"):
            installer.make_receipt("ubuntu", "go", Path("/opt/private"), [entry, entry], release)
        with self.assertRaisesRegex(ValueError, "absolute"):
            installer.make_receipt("ubuntu", "go", Path("/opt/private"),
                                   [{**entry, "tools": {"go": "go"}}], release)

    def test_dotnet_receipt_requires_exact_selected_runtime(self):
        output = "Microsoft.NETCore.App 10.0.12 [/opt/dotnet/shared/Microsoft.NETCore.App]\n"
        with patch.object(installer, "tool", return_value="/opt/dotnet/dotnet"), \
                patch.object(installer, "command", return_value=output):
            receipt = installer.dotnet_entry("dotnet-10.0.12", "/opt/dotnet/dotnet", exact="10.0.12")
            self.assertEqual(receipt["version"], "10.0.12")
            with self.assertRaisesRegex(ValueError, "required runtime not installed"):
                installer.dotnet_entry("dotnet-10.0.11", "/opt/dotnet/dotnet", exact="10.0.11")

    def test_install_writes_inventory_and_actual_version_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            prefix = Path(directory)
            def fake_command(argv):
                if argv[0] == "dpkg-query":
                    return "golang-1.26-go\t1.26.9-ubuntu\tamd64"
                if argv[0] == "apt-cache":
                    return "signed Ubuntu repositories"
                if argv[-1] == "version":
                    return "go version go1.26.9 linux/amd64"
                raise AssertionError(argv)

            with patch.object(installer, "command", side_effect=fake_command), \
                    patch.object(installer, "os_release_receipt", return_value={"ID": "ubuntu", "VERSION_ID": "24.04"}), \
                    patch.object(installer, "tool", return_value="/usr/lib/go-1.26/bin/go"):
                installer.install("ubuntu", "go", prefix)
            receipt = json.loads((prefix / "install.json").read_text())
            self.assertEqual(receipt["runtimes"][0]["version"], "go1.26.9")
            self.assertIn("1.26.9-ubuntu", Path(receipt["receipts"]["packages"]).read_text())
            self.assertEqual(json.loads(Path(receipt["receipts"]["vendors"]).read_text()), [])
            self.assertFalse((prefix / "install.json.tmp").exists())

    def test_current_ubuntu_lts_uses_native_node_without_freezing_a_major(self):
        with tempfile.TemporaryDirectory() as directory:
            prefix = Path(directory)
            release = {"ID": "ubuntu", "VERSION_ID": "28.04", "VERSION_CODENAME": "future",
                       "PRETTY_NAME": "Future Ubuntu LTS"}
            def fake_command(argv):
                if argv[0] == "dpkg-query":
                    return "nodejs\t26.1.0-ubuntu\tamd64"
                if argv[0] == "apt-cache":
                    return "signed Ubuntu repositories"
                if argv[-1] == "process.versions.node":
                    return "26.1.0"
                if argv[-1] == "JSON.stringify(process.versions)":
                    return '{"node":"26.1.0"}'
                raise AssertionError(argv)

            with patch.object(installer, "command", side_effect=fake_command), \
                    patch.object(installer, "os_release_receipt", return_value=release), \
                    patch.object(installer, "tool", return_value="/usr/bin/node"), \
                    patch.object(installer, "download", side_effect=AssertionError("unexpected vendor download")):
                installer.install("ubuntu", "node", prefix)
            receipt = json.loads((prefix / "install.json").read_text())
            self.assertEqual(receipt["runtimes"][0]["version"], "26.1.0")
            self.assertEqual(receipt["os_release"], release)


if __name__ == "__main__":
    unittest.main()
