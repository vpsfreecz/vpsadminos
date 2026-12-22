#!/usr/bin/env python3

import contextlib
import importlib.util
import io
import json
import shutil
import subprocess
import sys
import unittest
from unittest import mock
from pathlib import Path


RUNTIME_SHELL = Path(sys.argv[1])
MANAGER = Path(sys.argv[2])
TEST_ROOT = Path(sys.argv[3])
KERNEL_IMAGE = Path(sys.argv[4])
KERNEL_NOTES = Path(sys.argv[5])
MODULE_NAMES = json.loads(Path(sys.argv[6]).read_text(encoding="utf-8"))
ROOT_ONLY_MANAGER = Path(sys.argv[7])
REPLACE_REQUESTED_MANAGER = Path(sys.argv[8])
WRONG_IDENTITY_MANAGER = Path(sys.argv[9])
MISSING_ARTIFACT_MANAGER = Path(sys.argv[10])
WRONG_MANIFEST_MANAGER = Path(sys.argv[11])
WRONG_HASH_MANAGER = Path(sys.argv[12])
MALFORMED_INSPECTION_MANAGER = Path(sys.argv[13])
MALFORMED_CLOSURE_MANAGER = Path(sys.argv[14])
UNREADABLE_INSPECTION_MANAGER = Path(sys.argv[15])
UNREADABLE_CLOSURE_MANAGER = Path(sys.argv[16])
UNREADABLE_HASH_MANAGER = Path(sys.argv[17])
COMPATIBILITY_MANAGER = Path(sys.argv[18])
LEGACY_OWNER_MANAGER = Path(sys.argv[19])
LEGACY_IDENTITY = json.loads(Path(sys.argv[20]).read_text(encoding="utf-8"))
MANAGER_SOURCE = Path(sys.argv[21])
MANAGER_CONFIG = Path(sys.argv[22])
BROKEN_COMPATIBILITY_MANAGERS = [Path(arg) for arg in sys.argv[23:]]
spec = importlib.util.spec_from_file_location("live_patches", MANAGER_SOURCE)
cli = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cli)
NATIVE_RELEASE = "6.12.113"


class StackManagerTest(unittest.TestCase):
    def setUp(self):
        shutil.rmtree(TEST_ROOT, ignore_errors=True)
        (TEST_ROOT / "control").mkdir(parents=True)
        boot_id = TEST_ROOT / "proc/sys/kernel/random/boot_id"
        boot_id.parent.mkdir(parents=True)
        boot_id.write_text("11111111-1111-4111-8111-111111111111\n")
        (TEST_ROOT / "run/booted-system").mkdir(parents=True)
        (TEST_ROOT / "run/current-system").mkdir(parents=True)
        self.booted_store_tree.mkdir(parents=True)
        self.current_store_tree.mkdir(parents=True)
        (TEST_ROOT / "sys/kernel/livepatch").mkdir(parents=True)
        (TEST_ROOT / "sys/kernel").mkdir(parents=True, exist_ok=True)
        (TEST_ROOT / "sys/module").mkdir(parents=True)
        (TEST_ROOT / "run/booted-system/kernel").symlink_to(KERNEL_IMAGE)
        (TEST_ROOT / "run/booted-system/kernel-modules").symlink_to(
            self.booted_store_tree.parents[2]
        )
        (TEST_ROOT / "run/current-system/kernel-modules").symlink_to(
            self.current_store_tree.parents[2]
        )
        shutil.copyfile(KERNEL_NOTES, TEST_ROOT / "sys/kernel/notes")
        self.write_uname(NATIVE_RELEASE)
        self.set_scenario("stable")

    @property
    def booted_store_tree(self):
        return TEST_ROOT / "nix/store/booted-modules-a/lib/modules/6.12.113"

    @property
    def current_store_tree(self):
        return TEST_ROOT / "nix/store/current-modules-a/lib/modules/6.12.113"

    @property
    def uname_release(self):
        return (TEST_ROOT / "control/uname").read_text(encoding="utf-8").strip()

    def module_name(self, ordinal):
        return MODULE_NAMES[ordinal - 1]

    def patch_dir(self, ordinal):
        return TEST_ROOT / "sys/kernel/livepatch" / self.module_name(ordinal)

    def sys_module(self, ordinal):
        return TEST_ROOT / "sys/module" / self.module_name(ordinal)

    def marker(self, ordinal):
        return (
            TEST_ROOT
            / "run/vpsadminos/livepatches"
            / f"{self.module_name(ordinal)}.applied-at"
        )

    def release_link(self, ordinal):
        return TEST_ROOT / f"lib/modules/{NATIVE_RELEASE}.{ordinal}"

    def point_booted_kernel(self, target):
        booted_kernel = TEST_ROOT / "run/booted-system/kernel"
        booted_kernel.unlink()
        booted_kernel.symlink_to(target)

    def assert_owned_link(self, ordinal):
        link = self.release_link(ordinal)
        self.assertTrue(link.is_symlink())
        self.assertEqual(
            str(self.booted_store_tree),
            link.readlink().as_posix(),
        )

    def set_scenario(self, scenario):
        (TEST_ROOT / "control/scenario").write_text(
            f"{scenario}\n", encoding="utf-8"
        )

    def write_uname(self, release):
        (TEST_ROOT / "control/uname").write_text(
            f"{release}\n", encoding="utf-8"
        )

    def control_value(self, name):
        path = TEST_ROOT / "control" / name
        return path.read_text(encoding="utf-8").strip() if path.exists() else ""

    def run_manager(self, *arguments, expected=0, manager=MANAGER):
        result = subprocess.run(
            [manager, *arguments],
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertEqual(
            expected,
            result.returncode,
            msg=f"stdout={result.stdout!r}\nstderr={result.stderr!r}",
        )
        return result

    def logged_manager(self, *arguments, expected=0, delivery_failure=None):
        output = io.StringIO()
        with mock.patch.object(cli.syslog, "openlog") as opening, \
             mock.patch.object(cli.syslog, "syslog", side_effect=delivery_failure) as sending, \
             contextlib.redirect_stderr(output), contextlib.redirect_stdout(io.StringIO()):
            manager = cli.Manager(cli.load_config(MANAGER_CONFIG))
            try:
                status = manager.run(list(arguments))
            except cli.Refusal:
                status = 1
            self.assertEqual(expected, status, output.getvalue())
        if delivery_failure is None:
            opening.assert_called_once_with(ident="live-patches", logoption=cli.syslog.LOG_PID, facility=cli.syslog.LOG_USER)
        rows = [json.loads(call.args[1]) for call in sending.call_args_list]
        if rows:
            self.assertEqual("command_start", rows[0]["event"])
            self.assertEqual("command_end", rows[-1]["event"])
            self.assertEqual(expected, rows[-1]["exit_status"])
            self.assertEqual(1, len({row["invocation_id"] for row in rows}))
            self.assertEqual(list(range(1, len(rows) + 1)), [row["seq"] for row in rows])
        return rows

    def assert_prefix(self, tip):
        self.assertEqual(
            NATIVE_RELEASE if tip == 0 else f"{NATIVE_RELEASE}.{tip}",
            self.uname_release,
        )
        for ordinal in range(1, 4):
            expected = ordinal <= tip
            self.assertEqual(expected, self.patch_dir(ordinal).is_dir())
            self.assertEqual(expected, self.sys_module(ordinal).is_dir())
            self.assertEqual(expected, self.marker(ordinal).is_file())
            self.assertEqual(expected, self.release_link(ordinal).is_symlink())

    def inventory_rows(self, result):
        data = json.loads(result.stdout)
        self.assertEqual({"schemaVersion", "kind", "complete", "currentRelease", "expectedRelease", "modules", "errors"}, set(data))
        self.assertEqual(1, data["schemaVersion"])
        self.assertIs(type(data["schemaVersion"]), int)
        self.assertEqual("status", data["kind"])
        self.assertIs(type(data["complete"]), bool)
        self.assertEqual(result.returncode == 0, data["complete"])
        for row in data["modules"]:
            self.assertEqual({"ordinal", "release", "module", "configured", "present", "enabled", "transition", "replace", "state", "canonicalModule", "acceptedVariant"}, set(row))
            self.assertIs(type(row["configured"]), bool)
            self.assertIs(type(row["present"]), bool)
            for key in ("enabled", "transition", "replace"):
                self.assertTrue(type(row[key]) is int and row[key] in (0, 1) or row[key] in ("missing", "unreadable"))
        return data["modules"]

    def assert_row(self, result, module, **fields):
        rows = [row for row in self.inventory_rows(result) if row["module"] == module]
        self.assertEqual(1, len(rows), result.stdout)
        for key, value in fields.items():
            self.assertEqual(value, rows[0][key], result.stdout)
        return rows[0]

    def assert_status_state(self, ordinal, state, *, expected=0, manager=MANAGER):
        result = self.run_manager("status", "--json", expected=expected, manager=manager)
        self.assert_row(result, self.module_name(ordinal), configured=True, present=True, state=state)
        return result

    def assert_status_states(self, states, *, expected=0, manager=MANAGER):
        result = self.run_manager("status", "--json", expected=expected, manager=manager)
        rows = {row["ordinal"]: row for row in self.inventory_rows(result) if row["configured"]}
        self.assertEqual(set(states), set(rows), result.stdout)
        for ordinal, state in states.items():
            self.assertEqual(state, rows[ordinal]["state"], result.stdout)
        return result

    def assert_inventory_collection_error(self, diagnostic, *, manager=MANAGER):
        status = self.assert_status_state(
            1, "partial/inconsistent", expected=1, manager=manager
        )
        listing = self.run_manager("list", "--json", expected=1, manager=manager)
        self.assertEqual(status.stdout, listing.stdout)
        for result in (status, listing):
            self.assertIn(diagnostic, result.stderr)
            self.assertIn("inventory collection failed", result.stderr)

    def load_all(self):
        self.set_scenario("stable")
        self.run_manager("load")
        self.assert_prefix(3)

    @property
    def legacy_patch(self):
        return TEST_ROOT / "sys/kernel/livepatch" / LEGACY_IDENTITY["module"]

    @property
    def legacy_module(self):
        return TEST_ROOT / "sys/module" / LEGACY_IDENTITY["module"]

    @property
    def legacy_marker(self):
        return TEST_ROOT / "run/vpsadminos/livepatches" / (LEGACY_IDENTITY["module"] + ".applied-at")

    def load_legacy(self):
        self.run_manager("load", "1", manager=LEGACY_OWNER_MANAGER)
        self.assertTrue(self.legacy_patch.is_dir())
        self.assertTrue(self.legacy_module.is_dir())
        self.assertFalse(self.patch_dir(1).exists())
        self.assertEqual(NATIVE_RELEASE + ".1", self.uname_release)
        return self.legacy_marker.read_bytes(), self.legacy_marker.stat().st_mtime_ns

    def assert_no_legacy_mutation(self, marker):
        self.assertEqual(marker, (self.legacy_marker.read_bytes(), self.legacy_marker.stat().st_mtime_ns))
        self.assertEqual("1", self.control_value("insmod-order"))
        self.assertEqual("", self.control_value("disable-order"))
        self.assertEqual("", self.control_value("rmmod-order"))
        self.assertEqual("1", self.control_value("date-count"))
        self.assertFalse(self.marker(1).exists())

    def operation(self, ordinal):
        return self.marker(ordinal).with_name(self.module_name(ordinal) + ".operation.json")

    def test_batch_size_cli_default_custom_permutations_and_usage_refusals(self):
        for verb in ("load", "unload", "cancel"):
            args = [verb, "1"]
            self.assertEqual(64, cli.Manager.parse(args, 3)[4])
            for size in (1, 32, 64, 128):
                for tokens in (("--batch-size", str(size), "--yes", "1"),
                               ("1", "--yes", "--batch-size", str(size)),
                               ("--yes", "--batch-size", str(size), "1")):
                    result = cli.Manager.parse([verb, *tokens], 3)
                    self.assertEqual((verb, 1, True, False, size), result)
            for tokens in (("--batch-size",), ("--batch-size", "0"), ("--batch-size", "-1"),
                           ("--batch-size", "1.5"), ("--batch-size", "no"),
                           ("--batch-size", "1", "--batch-size", "2")):
                with self.assertRaises(cli.Refusal):
                    cli.Manager.parse([verb, *tokens], 3)
        for verb in ("blockers", "list", "status", "--help"):
            args = [verb, "1"] if verb == "blockers" else [verb]
            with self.assertRaises(cli.Refusal):
                cli.Manager.parse([*args, "--batch-size", "64"], 3)
        for args in (("load", "--batch-size", "0"), ("cancel", "1", "--batch-size"),
                     ("status", "--batch-size", "64")):
            self.run_manager(*args, expected=1)
            self.assertFalse((TEST_ROOT / "run/vpsadminos/livepatches").exists())
        help_text = self.run_manager("--help").stdout
        self.assertIn("--batch-size N", help_text)
        self.assertIn("default 64", help_text)

    def test_feature_cli_option_placement_and_refusals(self):
        for arguments in (("load", "--yes", "--yes"), ("status", "--yes"), ("blockers",),
                          ("blockers", "1", "--yes"), ("cancel",), ("cancel", "01"), ("--yes", "load"),
                          ("cancel", "1", "--yes", "--yes"), ("load", "--unknown"),
                          ("status", "--json", "--json"), ("list", "--json", "--yes"),
                          ("load", "--json"), ("unload", "--yes", "--json"), ("cancel", "1", "--json"),
                          ("blockers", "--json", "1", "--json")):
            self.run_manager(*arguments, expected=1)
        self.run_manager("--help")
        self.run_manager("load", "--yes", "1")
        self.set_scenario("reverse-stable")
        self.run_manager("unload", "1", "--yes")
        self.assert_prefix(0)

    def test_human_status_and_blockers_are_aligned_without_terminal_controls(self):
        human = self.run_manager("status").stdout
        self.assertEqual(human, self.run_manager("list").stdout)
        self.assertTrue(human.startswith("ORDINAL  RELEASE"), human)
        self.assertIn("MODULE", human.splitlines()[0])
        self.assertNotIn("|", human)
        self.assertNotIn("\x1b", human)
        self.assertNotIn("\n\n", human)
        self.assertNotIn("Collection complete", human)
        self.assertNotIn("Current kernel release", human)
        self.assertNotIn("Expected active release", human)
        self.assertTrue(human.endswith("\n"))
        self.assertFalse(human.endswith("\n\n"))
        self.write_uname(NATIVE_RELEASE + ".99")
        with_note = self.run_manager("status").stdout
        self.assertEqual(f"inventory: uname release {NATIVE_RELEASE}.99 does not match expected {NATIVE_RELEASE} during inventory\n",
                         with_note.split("\n\n")[1])
        self.write_uname(NATIVE_RELEASE)
        for name in MODULE_NAMES:
            self.assertIn(name, human)
        for args in (("blockers", "1", "--json"), ("blockers", "--json", "1")):
            result = self.run_manager(*args)
            data = json.loads(result.stdout)
            self.assertEqual({"schemaVersion", "kind", "ordinal", "module", "bootId", "direction", "pendingPatchState", "transitioning", "before", "after", "complete", "truncated", "processes", "skippedExits", "errors"}, set(data))
            self.assertEqual([1, "blockers", 1, None, None, False, True, []],
                             [data[key] for key in ("schemaVersion", "kind", "ordinal", "direction", "pendingPatchState", "transitioning", "complete", "processes")])
        self.set_scenario("timeout-1")
        self.run_manager("load", "1", expected=1)
        transition = self.run_manager("status").stdout
        self.assertNotIn("\n\n", transition)
        self.assertNotIn("Expected active release", transition)
        self.assertIsNone(json.loads(self.run_manager("status", "--json").stdout)["expectedRelease"])
        (TEST_ROOT / "proc/200").mkdir()
        (TEST_ROOT / "proc/200/task").mkdir()  # A live missing-stat fixture must not be an empty exited directory.
        partial = self.run_manager("blockers", "1", "--json", expected=2)
        self.assertFalse(json.loads(partial.stdout)["complete"])
        self.assertTrue(json.loads(partial.stdout)["errors"])

    def test_real_ptys_color_streams_and_json_without_changing_plain_bytes(self):
        import errno
        import os
        import re
        def invoke(arguments, stdout_tty, stderr_tty, environment):
            env = dict(os.environ)
            for name in ("TERM", "NO_COLOR"):
                env.pop(name, None)
            env.update(environment)
            pairs, process, slaves_open = {}, None, []
            try:
                for name, enabled in (("stdout", stdout_tty), ("stderr", stderr_tty)):
                    if enabled:
                        pairs[name] = os.openpty()
                        slaves_open.append(pairs[name][1])
                process = subprocess.Popen([MANAGER, *arguments], stdin=subprocess.DEVNULL,
                                           stdout=pairs["stdout"][1] if stdout_tty else subprocess.PIPE,
                                           stderr=pairs["stderr"][1] if stderr_tty else subprocess.PIPE, env=env)
                for master, slave in pairs.values():
                    os.close(slave)
                    slaves_open.remove(slave)
                output = dict(zip(("stdout", "stderr"), process.communicate(timeout=10)))
                for name, (master, slave) in pairs.items():
                    chunks = []
                    while True:
                        try:
                            data = os.read(master, 8192)
                            if not data: break
                            chunks.append(data)
                        except OSError as error:
                            if error.errno == errno.EIO: break
                            raise
                    output[name] = b"".join(chunks)
                return process.returncode, {name: (value or b"").decode().replace("\r\n", "\n")
                                            for name, value in output.items()}
            finally:
                if process is not None and process.poll() is None:
                    process.kill()
                    process.wait(timeout=3)
                for slave in slaves_open:
                    os.close(slave)
                for master, slave in pairs.values():
                    os.close(master)
        strip = lambda text: re.sub(r"\x1b\[[0-9;]*m", "", text)
        plain = self.run_manager("status").stdout
        refusal = self.run_manager("unknown", expected=1).stderr
        for environment, enabled in (({"TERM": "xterm"}, True), ({"TERM": "dumb"}, False),
                                     ({"TERM": ""}, False), ({}, False), ({"TERM": "xterm", "NO_COLOR": ""}, False)):
            with self.subTest(environment=environment):
                status, output = invoke(("status",), True, False, environment)
                self.assertEqual(0, status)
                self.assertEqual(enabled, "\x1b[" in output["stdout"])
                self.assertEqual(plain, strip(output["stdout"]))
                status, output = invoke(("unknown",), False, True, environment)
                self.assertEqual(1, status)
                self.assertEqual(enabled, "\x1b[31m" in output["stderr"])
                self.assertEqual(refusal, strip(output["stderr"]))
        status, output = invoke(("status",), False, False, {"TERM": "xterm"})
        self.assertEqual((0, plain), (status, output["stdout"]))
        expected = json.loads(self.run_manager("status", "--json").stdout)
        for arguments in (("status", "--json"), ("unknown", "--json")):
            status, output = invoke(arguments, True, True, {"TERM": "xterm"})
            self.assertNotIn("\x1b", output["stdout"] + output["stderr"])
            if arguments[0] == "status":
                self.assertEqual(0, status)
                self.assertEqual(expected, json.loads(output["stdout"]))
            else:
                self.assertEqual(1, status)

    def test_real_tty_progress_has_same_phases_for_fast_and_slow_wait(self):
        import errno
        import os
        def run(scenario):
            self.setUp()
            self.set_scenario(scenario)
            master, slave = os.openpty()
            try:
                process = subprocess.Popen([MANAGER, "load", "1", "--yes"], stdout=subprocess.PIPE, stderr=slave, text=True, env=dict(os.environ, NO_COLOR=""))
                os.close(slave)
                stdout, _ = process.communicate(timeout=10)
                self.assertEqual(0, process.returncode)
                chunks = []
                while True:
                    try:
                        value = os.read(master, 8192)
                        if not value:
                            break
                        chunks.append(value)
                    except OSError as error:
                        if error.errno == errno.EIO:
                            break
                        raise
                stderr = b"".join(chunks).decode().replace("\r\n", "\n")
                self.assertNotIn("waiting", stdout)
                self.assertNotIn("\x1b", stderr)
                return [line for line in stderr.splitlines() if "starting load:" in line or "waiting for forward convergence" in line]
            finally:
                os.close(master)
        fast, slow = run("stable"), run("delayed-1")
        self.assertEqual(fast, slow)
        self.assertEqual(2, len(fast))

    def test_read_only_blockers_creates_no_lock_or_runtime_metadata(self):
        before = {p.relative_to(TEST_ROOT) for p in TEST_ROOT.rglob("*")}
        self.run_manager("blockers", "1")
        self.assertEqual(before, {p.relative_to(TEST_ROOT) for p in TEST_ROOT.rglob("*")})
        self.set_scenario("timeout-1")
        self.run_manager("load", "1", expected=1)
        # A concurrent reader never waits for the mutation lock.
        import fcntl
        with (TEST_ROOT / "run/lock/vpsadminos-livepatch").open("w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.run_manager("blockers", "1")
        self.assertIn("Pending patch state: 0", result.stdout)
        (TEST_ROOT / "proc/200").mkdir()
        (TEST_ROOT / "proc/200/task").mkdir()  # A live missing-stat fixture must not be an empty exited directory.
        result = self.run_manager("blockers", "1", expected=2)
        self.assertIn("Discovery:           partial\n", result.stdout)
        self.assertEqual("1", self.control_value("insmod-order"))
        self.assertFalse(self.marker(1).exists())

    def test_late_owned_completion_resumes_without_reinsertion(self):
        self.set_scenario("timeout-2")
        self.run_manager("load", expected=1)
        (self.patch_dir(2) / "transition").write_text("0\n")
        self.write_uname(NATIVE_RELEASE + ".2")
        self.assertTrue(self.operation(2).is_file())
        self.assert_status_state(2, "partial/inconsistent")
        self.set_scenario("stable")
        self.run_manager("load")
        self.assert_prefix(3)
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assertFalse(self.operation(2).exists())

    def test_selective_legacy_markerless_completion_only_after_full_proof(self):
        self.set_scenario("timeout-2")
        self.run_manager("load", expected=1)
        self.operation(2).unlink()
        (self.patch_dir(2) / "transition").write_text("0\n")
        self.write_uname(NATIVE_RELEASE + ".2")
        self.run_manager("load", expected=1)
        self.assertFalse(self.marker(2).exists())
        (self.patch_dir(2) / "vmlinux/patched").write_text("0\n")
        self.run_manager("load", "2", expected=1)
        self.assertFalse(self.marker(2).exists())
        (self.patch_dir(2) / "vmlinux/patched").write_text("1\n")
        self.run_manager("load", "2")
        self.assertTrue(self.marker(2).exists())
        self.assertEqual("12", self.control_value("insmod-order"))

    def test_receipt_identity_and_symlink_refusals_precede_mutation(self):
        self.set_scenario("timeout-1")
        self.run_manager("load", "1", expected=1)
        original = self.operation(1).read_bytes()
        for mutate in (lambda d: d.update(schemaVersion=2), lambda d: d.update(schemaVersion=True),
                       lambda d: d.update(bootId="wrong"), lambda d: d.update(moduleSha256="0" * 64),
                       lambda d: d.update(ownedLinkTarget="/wrong"), lambda d: d.update(direction="cancel", goal="absent")):
            data = json.loads(original)
            mutate(data)
            self.operation(1).write_text(json.dumps(data))
            self.run_manager("load", "1", expected=1)
            self.assertEqual("1", self.control_value("insmod-order"))
        self.operation(1).write_bytes(original)
        self.operation(1).unlink()
        self.operation(1).symlink_to(TEST_ROOT / "control/uname")
        self.run_manager("cancel", "1", expected=1)
        self.assertEqual("", self.control_value("disable-order"))

    def test_cancel_forward_removes_only_tip_and_never_publishes_marker(self):
        self.set_scenario("timeout-2")
        self.run_manager("load", expected=1)
        self.set_scenario("reverse-stable")
        self.run_manager("cancel", "2")
        self.assert_prefix(1)
        self.assertEqual("2", self.control_value("disable-order"))
        self.assertEqual("2", self.control_value("rmmod-order"))
        self.assertEqual("1", self.control_value("date-count"))
        self.assertFalse(self.operation(2).exists())
        self.run_manager("cancel", "2", expected=1)
        self.assertEqual("2", self.control_value("disable-order"))

    def test_cancel_adopts_exact_legacy_inflight_and_forward_completion_race(self):
        self.set_scenario("timeout-1")
        self.run_manager("load", "1", expected=1)
        self.operation(1).unlink()
        self.run_manager("load", expected=1)
        self.assertEqual("1", self.control_value("insmod-order"))
        self.set_scenario("cancel-forward-completion-race")
        self.run_manager("cancel", "1")
        self.assert_prefix(0)
        self.assertEqual("published", self.control_value("cancel-forward-race"))
        self.assertEqual("1", self.control_value("disable-order"))
        self.assertFalse(self.marker(1).exists())

    def test_cancel_forward_is_resumable_without_direction_oscillation(self):
        self.set_scenario("timeout-1")
        self.run_manager("load", "1", expected=1)
        self.set_scenario("reverse-timeout-1")
        self.run_manager("cancel", "1", expected=1)
        self.run_manager("cancel", "1", expected=1)
        self.assertEqual("1", self.control_value("disable-order"))
        self.run_manager("load", "1", expected=1)
        self.run_manager("unload", "1", expected=1)
        shutil.rmtree(self.patch_dir(1))
        self.write_uname(NATIVE_RELEASE)
        self.set_scenario("rmmod-failure-1")
        self.run_manager("cancel", "1", expected=1)
        self.assertTrue(self.operation(1).exists())
        self.set_scenario("reverse-stable")
        self.run_manager("cancel", "1")
        self.assert_prefix(0)
        self.assertEqual("1", self.control_value("disable-order"))
        self.assertFalse(self.operation(1).exists())

    def test_cancel_reverse_restores_active_and_preserves_original_marker(self):
        self.load_all()
        original = self.marker(3).read_bytes(), self.marker(3).stat().st_mtime_ns
        self.set_scenario("reverse-timeout-3")
        self.run_manager("unload", "3", expected=1)
        self.set_scenario("cancel-reverse-stable")
        self.run_manager("cancel", "--yes", "3")
        self.assert_prefix(3)
        self.assertEqual(original, (self.marker(3).read_bytes(), self.marker(3).stat().st_mtime_ns))
        self.assertEqual("3", self.control_value("enable-order"))
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assertEqual("3", self.control_value("date-count"))
        self.run_manager("cancel", "3", expected=1)

    def test_reverse_cancel_lost_race_retains_evidence_for_explicit_unload(self):
        self.load_all()
        self.set_scenario("reverse-timeout-3")
        self.run_manager("unload", "3", expected=1)
        self.set_scenario("cancel-lost-race")
        self.run_manager("cancel", "3", expected=1)
        self.assertEqual("lost-race", json.loads(self.operation(3).read_bytes())["phase"])
        self.assertTrue(self.marker(3).exists())
        self.run_manager("load", "3", expected=1)
        self.run_manager("cancel", "3", expected=1)
        self.run_manager("unload", "3")
        self.assert_prefix(2)
        self.assertFalse(self.operation(3).exists())

    def test_interrupted_cleanup_with_only_receipt_resumes_exact_absent_goal(self):
        self.load_all()
        self.set_scenario("reverse-timeout-3")
        self.run_manager("unload", "3", expected=1)
        receipt = json.loads(self.operation(3).read_bytes())
        receipt["phase"] = "cleanup"
        self.operation(3).write_text(json.dumps(receipt))
        shutil.rmtree(self.patch_dir(3))
        shutil.rmtree(self.sys_module(3))
        self.release_link(3).unlink()
        self.marker(3).unlink()
        self.write_uname(NATIVE_RELEASE + ".2")
        self.run_manager("unload", "3")
        self.assert_prefix(2)
        self.assertFalse(self.operation(3).exists())

    def test_exact_legacy_adoption_is_read_only_and_inventory_uses_actual_name(self):
        marker = self.load_legacy()
        before = {path.relative_to(TEST_ROOT): path.read_bytes()
                  for path in (TEST_ROOT / "sys").rglob("*") if path.is_file()}
        self.run_manager("load", "1", manager=COMPATIBILITY_MANAGER)
        self.run_manager("load", "1", manager=COMPATIBILITY_MANAGER)
        self.assert_no_legacy_mutation(marker)
        after = {path.relative_to(TEST_ROOT): path.read_bytes()
                 for path in (TEST_ROOT / "sys").rglob("*") if path.is_file()}
        self.assertEqual(before, after)
        result = self.run_manager("status", "--json", manager=COMPATIBILITY_MANAGER)
        self.assert_row(result, LEGACY_IDENTITY["module"], ordinal=1, state="active",
                        canonicalModule=LEGACY_IDENTITY["canonicalModule"], acceptedVariant="accepted")
        self.assertNotIn(self.module_name(1), [row["module"] for row in self.inventory_rows(result)])

    def test_accepted_first_canonical_successors_form_read_only_full_prefix(self):
        marker = self.load_legacy()
        self.run_manager("load", manager=COMPATIBILITY_MANAGER)
        before = {path.relative_to(TEST_ROOT): (path.read_bytes(), path.stat().st_mtime_ns)
                  for path in (TEST_ROOT / "run/vpsadminos/livepatches").iterdir() if path.is_file()}
        calls = {name: self.control_value(name) for name in ("insmod-order", "disable-order", "rmmod-order", "date-count")}
        self.run_manager("load", manager=COMPATIBILITY_MANAGER)
        self.run_manager("load", "3", manager=COMPATIBILITY_MANAGER)
        status = self.run_manager("status", "--json", manager=COMPATIBILITY_MANAGER)
        rows = [row for row in self.inventory_rows(status) if row["configured"]]
        self.assertEqual(["active"] * 3, [row["state"] for row in rows])
        self.assertEqual("accepted", rows[0]["acceptedVariant"])
        self.assertEqual([self.module_name(2), self.module_name(3)], [row["module"] for row in rows[1:]])
        self.assertEqual(calls, {name: self.control_value(name) for name in calls})
        self.assertEqual(before, {path.relative_to(TEST_ROOT): (path.read_bytes(), path.stat().st_mtime_ns)
                                 for path in (TEST_ROOT / "run/vpsadminos/livepatches").iterdir() if path.is_file()})
        self.assertEqual(marker, (self.legacy_marker.read_bytes(), self.legacy_marker.stat().st_mtime_ns))

    def test_legacy_prefix_continues_and_reverses_without_replacing_predecessor(self):
        marker = self.load_legacy()
        self.run_manager("load", manager=COMPATIBILITY_MANAGER)
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assertEqual(marker, (self.legacy_marker.read_bytes(), self.legacy_marker.stat().st_mtime_ns))
        self.run_manager("unload", "1", expected=1, manager=COMPATIBILITY_MANAGER)
        self.assertEqual("", self.control_value("disable-order"))
        self.set_scenario("reverse-stable")
        self.run_manager("unload", "3", manager=COMPATIBILITY_MANAGER)
        self.run_manager("unload", "2", manager=COMPATIBILITY_MANAGER)
        self.assertEqual(marker, (self.legacy_marker.read_bytes(), self.legacy_marker.stat().st_mtime_ns))
        self.assertTrue(self.legacy_patch.is_dir())
        self.assertTrue(self.legacy_module.is_dir())
        self.assertEqual(NATIVE_RELEASE + ".1", self.uname_release)
        self.set_scenario("reverse-read-1")
        self.run_manager("unload", "1", manager=COMPATIBILITY_MANAGER)
        self.assertFalse(self.legacy_module.exists())
        self.assertFalse(self.legacy_marker.exists())
        self.assertFalse(self.release_link(1).exists())
        self.assertEqual(LEGACY_IDENTITY["module"], self.control_value("rmmod-names").splitlines()[-1])
        self.set_scenario("stable")
        self.run_manager("load", "1", manager=COMPATIBILITY_MANAGER)
        self.assertTrue(self.patch_dir(1).is_dir())
        self.assertFalse(self.legacy_module.exists())
        self.assertEqual(self.module_name(1), self.control_value("insmod-names").splitlines()[-1])

    def test_legacy_disabled_present_and_cleanup_pending_use_actual_marker(self):
        for phase in ("disabled-present", "cleanup-pending"):
            with self.subTest(phase=phase):
                self.setUp()
                self.load_legacy()
                shutil.rmtree(self.legacy_patch)
                if phase == "cleanup-pending":
                    shutil.rmtree(self.legacy_module)
                self.write_uname(NATIVE_RELEASE)
                self.run_manager("unload", "1", manager=COMPATIBILITY_MANAGER)
                self.assertFalse(self.legacy_module.exists())
                self.assertFalse(self.legacy_marker.exists())
                self.assertFalse(self.marker(1).exists())
                self.assertFalse(self.release_link(1).exists())
                self.assertEqual("1" if phase == "disabled-present" else "", self.control_value("rmmod-order"))

    def test_legacy_exact_evidence_refusals_precede_mutation(self):
        for fault in ("missing-note", "wrong-note", "missing-marker", "symlink-marker", "bad-marker", "wrong-link", "missing-function", "extra-function", "extra-object", "wrong-object-state", "transition", "same-ordinal-fake", "two-variants"):
            with self.subTest(fault=fault):
                self.setUp()
                self.load_legacy()
                note = self.legacy_module / "notes/.note.gnu.build-id"
                if fault == "missing-note":
                    note.unlink()
                elif fault == "wrong-note":
                    note.write_bytes(b"not the accepted build")
                elif fault == "missing-marker":
                    self.legacy_marker.unlink()
                elif fault == "symlink-marker":
                    self.legacy_marker.unlink()
                    self.legacy_marker.symlink_to(TEST_ROOT / "control/uname")
                elif fault == "bad-marker":
                    self.legacy_marker.write_text("wrong timestamp")
                elif fault == "wrong-link":
                    self.release_link(1).unlink()
                    self.release_link(1).symlink_to(self.current_store_tree)
                elif fault == "missing-function":
                    shutil.rmtree(self.legacy_patch / "vmlinux/synthetic_target,1")
                elif fault == "extra-function":
                    (self.legacy_patch / "vmlinux/unowned,1").mkdir()
                elif fault == "extra-object":
                    (self.legacy_patch / "unowned").mkdir()
                elif fault == "wrong-object-state":
                    (self.legacy_patch / "vmlinux/patched").write_text("0\n")
                elif fault == "transition":
                    (self.legacy_patch / "transition").write_text("1\n")
                elif fault == "same-ordinal-fake":
                    self.legacy_patch.rename(self.legacy_patch.with_name("lp_612113_1_same_ordinal_fake"))
                elif fault == "two-variants":
                    shutil.copytree(self.legacy_patch, self.patch_dir(1))
                    shutil.copytree(self.legacy_module, self.sys_module(1))
                    shutil.copyfile(self.legacy_marker, self.marker(1))
                self.run_manager("load", "2", expected=1, manager=COMPATIBILITY_MANAGER)
                self.assertEqual("1", self.control_value("insmod-order"))
                self.assertEqual("", self.control_value("disable-order"))
                self.assertEqual("", self.control_value("rmmod-order"))
                self.assertFalse(self.patch_dir(2).exists())
                if fault == "two-variants":
                    result = self.run_manager("status", "--json", expected=1, manager=COMPATIBILITY_MANAGER)
                    self.assertEqual("ambiguous", self.inventory_rows(result)[0]["acceptedVariant"])
                    self.assertNotIn("active", [row["state"] for row in self.inventory_rows(result)])

    def test_frozen_legacy_bytes_manifest_inspection_and_closure_refuse(self):
        self.assertEqual(4, len(BROKEN_COMPATIBILITY_MANAGERS))
        for manager in BROKEN_COMPATIBILITY_MANAGERS:
            with self.subTest(manager=manager):
                self.setUp()
                marker = self.load_legacy()
                self.run_manager("load", "2", expected=1, manager=manager)
                self.assert_no_legacy_mutation(marker)

    def test_shared_release_link_never_selects_a_runtime_variant(self):
        self.release_link(1).parent.mkdir(parents=True, exist_ok=True)
        self.release_link(1).symlink_to(self.booted_store_tree)
        result = self.run_manager("status", "--json", manager=COMPATIBILITY_MANAGER)
        self.assert_row(result, self.module_name(1), present=False, state="partial/inconsistent")
        self.run_manager("load", "1", expected=1, manager=COMPATIBILITY_MANAGER)
        self.assertEqual("", self.control_value("insmod-order"))

    def test_exact_command_arity_and_canonical_ordinals(self):
        for arguments in (
            (),
            ("load", "0"),
            ("load", "+1"),
            ("load", "01"),
            ("load", "6.12.113.1"),
            ("load", self.module_name(1)),
            ("load", "4"),
            ("load", "1", "extra"),
            ("unload", "1", "extra"),
            ("status", "extra"),
            ("unknown",),
        ):
            with self.subTest(arguments=arguments):
                result = self.run_manager(*arguments, expected=1)
                self.assertIn("usage:", result.stderr)
        self.assertEqual("", self.control_value("insmod-order"))
        status = self.run_manager("status", "--json")
        self.assertEqual(status.stdout, self.run_manager("list", "--json").stdout)
        for ordinal in range(1, 4):
            self.assert_row(status, self.module_name(ordinal), ordinal=ordinal,
                            release=f"{NATIVE_RELEASE}.{ordinal}", configured=True, present=False,
                            enabled="missing", transition="missing", replace="missing", state="configured-not-loaded")

    def test_bare_load_and_unload_are_ordered_and_idempotent(self):
        self.load_all()
        self.assertEqual("123", self.control_value("insmod-order"))
        self.run_manager("load")
        self.assertEqual("123", self.control_value("insmod-order"))

        self.set_scenario("reverse-stable")
        self.run_manager("unload")
        self.assert_prefix(0)
        self.assertEqual("321", self.control_value("disable-order"))
        self.assertEqual("321", self.control_value("rmmod-order"))
        self.run_manager("unload")
        self.assertEqual("321", self.control_value("disable-order"))
        self.assertEqual("321", self.control_value("rmmod-order"))

    def test_active_prefix_is_idempotent_and_replace_state_refuses(self):
        self.run_manager("load", "1")
        marker = self.marker(1).read_text(encoding="utf-8")
        marker_mtime = self.marker(1).stat().st_mtime_ns
        self.assert_owned_link(1)

        (self.patch_dir(1) / "replace").write_text("1\n", encoding="utf-8")
        result = self.run_manager("load", "1", expected=1)
        self.assertIn("replace=1", result.stderr)
        self.assertEqual(marker, self.marker(1).read_text(encoding="utf-8"))
        self.assertEqual(marker_mtime, self.marker(1).stat().st_mtime_ns)
        self.assertEqual("1", self.control_value("insmod-order"))

        (self.patch_dir(1) / "replace").write_text("0\n", encoding="utf-8")
        self.run_manager("load", "1")
        self.assertEqual(marker_mtime, self.marker(1).stat().st_mtime_ns)
        self.assertEqual("1", self.control_value("insmod-order"))

    def test_delayed_convergence_records_markers_only_after_stable(self):
        self.set_scenario("delayed-2")
        self.run_manager("load")
        self.assert_prefix(3)
        self.assertEqual("3", self.control_value("date-count"))

    def assert_forward_read_completed(self, ordinal):
        self.assertEqual(str(self.patch_dir(ordinal) / "transition"),
                         self.control_value("forward-read-observed"))
        self.assertFalse((TEST_ROOT / "control/forward-read-file").exists())
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assertEqual("3", self.control_value("date-count"))
        self.assert_prefix(3)
        for member in range(1, 4):
            self.assertFalse(self.operation(member).exists())
        for action in ("disable-order", "rmmod-order", "enable-order"):
            self.assertEqual("", self.control_value(action), action)

    def test_forward_second_read_completion_finishes_aggregate_middle_and_tail(self):
        for ordinal in (2, 3):
            with self.subTest(ordinal=ordinal):
                self.setUp()
                self.set_scenario(f"forward-read-{ordinal}")
                self.run_manager("load")
                self.assert_forward_read_completed(ordinal)

    def test_forward_second_read_completion_finishes_selective_without_reinsertion(self):
        self.run_manager("load", "1")
        marker = self.marker(1).read_bytes(), self.marker(1).stat().st_mtime_ns
        self.set_scenario("forward-read-2")
        self.run_manager("load", "2")
        self.assertEqual(marker, (self.marker(1).read_bytes(), self.marker(1).stat().st_mtime_ns))
        self.assert_prefix(2)
        self.assertFalse(self.operation(2).exists())
        self.run_manager("load", "3")
        self.assert_forward_read_completed(2)

    def test_forward_second_read_completion_still_requires_final_verification(self):
        for scenario, diagnostic in (("forward-read-wrong-uname-2", "does not match expected"),
                                     ("forward-read-missing-coverage-2", "not patched")):
            with self.subTest(scenario=scenario):
                self.setUp()
                self.set_scenario(scenario)
                result = self.run_manager("load", expected=1)
                self.assertIn(diagnostic, result.stderr)
                self.assertTrue(self.marker(1).is_file())
                self.assertFalse(self.marker(2).exists())
                self.assertTrue(self.operation(2).is_file())
                self.assertEqual("12", self.control_value("insmod-order"))
                self.assertFalse(self.patch_dir(3).exists())
                self.assertEqual("", self.control_value("disable-order"))

    def test_syslog_forward_race_and_publication_order_share_aggregate_identity(self):
        self.set_scenario("forward-read-2")
        events = self.logged_manager("load")
        self.assert_forward_read_completed(2)
        self.assertEqual("succeeded", events[-1]["result"])
        self.assertEqual(3, events[-1]["completed_prefix"])
        observations = [event for event in events if event["ordinal"] == 2 and event["event"] == "convergence_observed"]
        self.assertEqual([[1, 1, 0], [1, 0, 0]], [event["kernel_after"] for event in observations])
        self.assertEqual(["first", "second"], [event["read"] for event in observations])
        for ordinal in range(1, 4):
            member = [event for event in events if event["ordinal"] == ordinal]
            published = next(i for i, event in enumerate(member) if event["action"] == "marker" and event.get("mutation") == "publish")
            cleared = next(i for i, event in enumerate(member) if event["action"] == "receipt" and event.get("mutation") == "clear")
            ended = next(i for i, event in enumerate(member) if event["event"] == "operation_end")
            self.assertLess(published, cleared)
            self.assertLess(cleared, ended)
        actions = [event for event in events if event["event"] == "kernel_action"]
        self.assertEqual(["insert"] * 6, [event["action"] for event in actions])
        self.assertTrue(all(event["kernel_after"] is None for event in actions))

    def test_syslog_idempotent_load_and_unload_are_explicitly_skipped(self):
        events = self.logged_manager("unload", "1")
        self.assertTrue(any(event["event"] == "operation_end" and event["result"] == "skipped" and event["ordinal"] == 1 for event in events))
        self.assertFalse(any(event["event"] == "kernel_action" for event in events))
        self.assert_prefix(0)
        self.run_manager("load", "1")
        marker = self.marker(1).read_bytes(), self.marker(1).stat().st_mtime_ns
        for command in (("load", "1"), ("unload", "2")):
            with self.subTest(command=command):
                events = self.logged_manager(*command)
                self.assertTrue(any(event["event"] == "operation_end" and event["result"] == "skipped" for event in events))
                self.assertFalse(any(event["event"] == "kernel_action" for event in events))
                self.assertEqual(marker, (self.marker(1).read_bytes(), self.marker(1).stat().st_mtime_ns))
                self.assert_prefix(1)

    def test_syslog_deadline_is_pending_before_refusal_and_retains_truthful_receipt(self):
        self.set_scenario("timeout-2")
        events = self.logged_manager("load", expected=1)
        deadline = next(event for event in events if event.get("reason") == "deadline")
        self.assertEqual("pending", deadline["result"])
        self.assertEqual("refused", events[-1]["result"])
        self.assertTrue(self.operation(2).is_file())
        self.assertFalse(self.marker(2).exists())
        self.assertTrue(any(event["event"] == "assistance_consent" for event in events))

    def test_syslog_publication_failure_never_claims_marker_or_operation_success(self):
        self.set_scenario("marker-publication-failure-2")
        events = self.logged_manager("load", expected=1)
        self.assertFalse(any(event["ordinal"] == 2 and event["action"] == "marker" and event["result"] == "succeeded" for event in events))
        self.assertFalse(any(event["ordinal"] == 2 and event["event"] == "operation_end" and event["result"] == "succeeded" for event in events))
        self.assertIsNone(events[-1]["kernel_after"])
        self.assertTrue(self.operation(2).is_file())

    def test_syslog_verified_late_completion_is_recovery_without_kernel_action(self):
        self.set_scenario("timeout-2")
        self.run_manager("load", expected=1)
        (self.patch_dir(2) / "transition").write_text("0\n")
        self.write_uname("6.12.113.2")
        events = self.logged_manager("load", "2")
        self.assert_prefix(2)
        self.assertFalse(self.operation(2).exists())
        self.assertEqual("12", self.control_value("insmod-order"))
        self.assertTrue(any(event["event"] == "operation_resume" and event["receipt_direction"] == "load" for event in events))
        self.assertTrue(any(event["event"] == "operation_end" and event["action"] == "recover" and event["result"] == "succeeded" for event in events))
        self.assertFalse(any(event["event"] == "kernel_action" for event in events))

    def test_syslog_cancel_directions_and_lost_race_preserve_fixed_goal(self):
        self.set_scenario("timeout-2")
        self.run_manager("load", expected=1)
        self.set_scenario("reverse-stable")
        events = self.logged_manager("cancel", "2")
        self.assert_prefix(1)
        self.assertTrue(any(event["event"] == "kernel_action" and event["action"] == "disable" for event in events))
        self.assertTrue(any(event["receipt_phase"] == "reversing" and event["goal"] == "absent" for event in events))
        self.assertFalse(self.operation(2).exists())

        for scenario, expected in (("cancel-reverse-stable", 0), ("cancel-lost-race", 1)):
            with self.subTest(scenario=scenario):
                self.setUp()
                self.load_all()
                original = self.marker(3).read_bytes(), self.marker(3).stat().st_mtime_ns
                self.set_scenario("reverse-timeout-3")
                self.run_manager("unload", "3", expected=1)
                self.set_scenario(scenario)
                events = self.logged_manager("cancel", "3", expected=expected)
                self.assertEqual(original, (self.marker(3).read_bytes(), self.marker(3).stat().st_mtime_ns))
                self.assertEqual("123", self.control_value("insmod-order"))
                self.assertTrue(any(event["event"] == "kernel_action" and event["action"] == "enable" and event["goal"] == "active" for event in events))
                if expected:
                    self.assertTrue(any(event["receipt_phase"] == "lost-race" for event in events))
                    self.assertEqual("refused", events[-1]["result"])
                else:
                    self.assertFalse(self.operation(3).exists())
                    self.assert_prefix(3)

    def test_syslog_delivery_failure_keeps_real_markers_receipts_and_actions_equal(self):
        summaries = []
        for failure in (None, OSError("delivery unavailable")):
            self.setUp()
            self.set_scenario("forward-read-2")
            self.logged_manager("load", delivery_failure=failure)
            self.assert_forward_read_completed(2)
            summaries.append((self.control_value("insmod-order"), self.control_value("date-count"), self.uname_release,
                              [self.marker(i).is_file() for i in range(1, 4)], [self.operation(i).exists() for i in range(1, 4)]))
        self.assertEqual(*summaries)

    def test_marker_publication_failure_is_not_reported_active(self):
        self.set_scenario("marker-publication-failure-2")
        result = self.run_manager("load", expected=1)
        self.assertIn("cannot record", result.stderr)
        self.assertTrue(self.marker(1).is_file())
        self.assertFalse(self.marker(2).exists())
        self.assertTrue(self.patch_dir(2).is_dir())
        self.assertTrue(self.sys_module(2).is_dir())
        self.assertEqual("6.12.113.2", self.uname_release)

        status = self.assert_status_state(2, "partial/inconsistent")
        self.assertNotEqual("active", self.assert_row(status, self.module_name(2))["state"])
        self.assertEqual(status.stdout, self.run_manager("list", "--json").stdout)
        self.set_scenario("stable")
        self.run_manager("load")
        self.assert_prefix(3)
        self.assertEqual("123", self.control_value("insmod-order"))

    def test_status_uses_one_whole_stack_release_authority(self):
        self.assert_status_states(
            {
                1: "configured-not-loaded",
                2: "configured-not-loaded",
                3: "configured-not-loaded",
            }
        )

        self.run_manager("load", "1")
        self.assert_status_states(
            {
                1: "active",
                2: "configured-not-loaded",
                3: "configured-not-loaded",
            }
        )
        self.run_manager("load", "2")
        self.assert_status_states(
            {
                1: "active",
                2: "active",
                3: "configured-not-loaded",
            }
        )
        self.run_manager("load", "3")
        self.assert_status_states({1: "active", 2: "active", 3: "active"})

        self.set_scenario("rmmod-failure-3")
        self.run_manager("unload", "3", expected=1)
        self.assert_status_states(
            {1: "active", 2: "active", 3: "disabled-present"}
        )
        self.set_scenario("stable")
        self.run_manager("unload", "3")
        self.assert_status_states(
            {
                1: "active",
                2: "active",
                3: "configured-not-loaded",
            }
        )
        self.set_scenario("reverse-stable")
        self.run_manager("unload")
        self.assert_status_states(
            {
                1: "configured-not-loaded",
                2: "configured-not-loaded",
                3: "configured-not-loaded",
            }
        )

    def test_status_global_release_mismatch_is_one_readable_disagreement(self):
        for tip in range(4):
            with self.subTest(tip=tip):
                self.setUp()
                for ordinal in range(1, tip + 1):
                    self.run_manager("load", str(ordinal))
                self.write_uname(f"{NATIVE_RELEASE}.9")
                result = self.assert_status_states(
                    {
                        ordinal: (
                            "partial/inconsistent"
                            if ordinal <= tip
                            else "configured-not-loaded"
                        )
                        for ordinal in range(1, 4)
                    }
                )
                self.assertEqual(
                    1,
                    result.stderr.count("does not match expected"),
                    msg=result.stderr,
                )

    def test_status_uname_collection_failure_keeps_complete_partial_rows(self):
        self.run_manager("load", "1")
        self.run_manager("load", "2")
        (TEST_ROOT / "control/uname").unlink()
        status = self.assert_status_states(
            {
                1: "partial/inconsistent",
                2: "partial/inconsistent",
                3: "configured-not-loaded",
            },
            expected=1,
        )
        listing = self.run_manager("list", "--json", expected=1)
        self.assertEqual(status.stdout, listing.stdout)
        for result in (status, listing):
            self.assertEqual(1, result.stderr.count("cannot read uname release"))
            self.assertIn("inventory collection failed", result.stderr)

    def test_status_does_not_invent_a_tip_for_transition_or_gap(self):
        self.set_scenario("timeout-2")
        self.run_manager("load", expected=1)
        transition = self.assert_status_states(
            {
                1: "active",
                2: "transitioning",
                3: "configured-not-loaded",
            }
        )
        self.assertNotIn("does not match expected", transition.stderr)

        self.setUp()
        self.load_all()
        shutil.rmtree(self.patch_dir(2))
        shutil.rmtree(self.sys_module(2))
        self.marker(2).unlink()
        self.release_link(2).unlink()
        gap = self.assert_status_states(
            {
                1: "active",
                2: "configured-not-loaded",
                3: "partial/inconsistent",
            }
        )
        self.assertNotIn("does not match expected", gap.stderr)

    def test_selective_order_tip_and_completed_removal_rules(self):
        self.run_manager("load", "1")
        self.assert_prefix(1)
        self.run_manager("load", "1")
        self.assertEqual("1", self.control_value("insmod-order"))
        result = self.run_manager("load", "3", expected=1)
        self.assertIn("not the next configured batch", result.stderr)
        self.run_manager("load", "2")
        self.assert_prefix(2)

        result = self.run_manager("unload", "1", expected=1)
        self.assertIn("not the active tip", result.stderr)
        self.run_manager("unload", "3")
        self.assert_prefix(2)
        self.run_manager("load", "3")
        self.set_scenario("reverse-stable")
        self.run_manager("unload", "3")
        self.assert_prefix(2)
        self.run_manager("unload", "3")
        result = self.run_manager("unload", "1", expected=1)
        self.assertIn("not the active tip", result.stderr)
        self.run_manager("unload", "2")
        self.run_manager("unload", "1")
        self.assert_prefix(0)

    def test_bare_load_skips_verified_prefix(self):
        self.run_manager("load", "1")
        self.run_manager("load", "2")
        self.assertEqual("12", self.control_value("insmod-order"))
        self.run_manager("load")
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assert_prefix(3)

    def test_forward_timeout_retains_truthful_prefix_and_partial_tip(self):
        self.set_scenario("timeout-2")
        result = self.run_manager("load", expected=1)
        self.assertIn("did not converge", result.stderr)
        self.assertEqual("12", self.control_value("insmod-order"))
        self.assertTrue(self.marker(1).is_file())
        self.assertFalse(self.marker(2).exists())
        self.assertEqual("6.12.113.1", self.uname_release)
        self.assertEqual("1", (self.patch_dir(2) / "transition").read_text().strip())
        result = self.run_manager("unload", expected=1)
        self.assertIn("cannot unload", result.stderr)
        self.assertEqual("", self.control_value("disable-order"))

    def test_replace_malformed_and_missing_forward_states_refuse_truthfully(self):
        cases = (
            ("replace-2", "replace=1"),
            ("malformed-2", "invalid boolean state"),
            ("missing-state-2", "missing state file"),
        )
        for scenario, expected_text in cases:
            with self.subTest(scenario=scenario):
                self.setUp()
                self.set_scenario(scenario)
                result = self.run_manager("load", expected=1)
                self.assertIn(expected_text, result.stderr)
                self.assertTrue(self.patch_dir(2).is_dir())
                self.assertFalse(self.marker(2).exists())
                self.assert_owned_link(2)
                self.assertEqual("12", self.control_value("insmod-order"))

    def test_insertion_failure_keeps_successful_prefix_without_rollback(self):
        self.set_scenario("insmod-failure-3")
        result = self.run_manager("load", expected=1)
        self.assertIn("FAILED", result.stderr)
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assertTrue(self.marker(1).is_file())
        self.assertTrue(self.marker(2).is_file())
        self.assertFalse(self.marker(3).exists())
        self.assert_owned_link(3)
        self.assertTrue(self.operation(3).is_file())
        self.assertEqual("", self.control_value("disable-order"))

    def test_rejected_insertion_cleans_only_attempted_tip(self):
        for ordinal in (1, 3):
            with self.subTest(ordinal=ordinal):
                self.setUp()
                for predecessor in range(1, ordinal):
                    self.run_manager("load", str(predecessor))
                markers = {n: self.marker(n).read_bytes() for n in range(1, ordinal)}
                self.set_scenario(f"insmod-rejection-{ordinal}")
                result = self.run_manager("load", expected=1)
                self.assertIn("FAILED: insmod exit status 2: synthetic insertion rejected", result.stderr)
                self.assert_prefix(ordinal - 1)
                self.assertFalse(self.operation(ordinal).exists())
                self.assertEqual("".join(map(str, range(1, ordinal + 1))), self.control_value("insmod-order"))
                for predecessor, marker in markers.items():
                    self.assertEqual(marker, self.marker(predecessor).read_bytes())
                status = self.run_manager("status", "--json")
                self.assert_row(status, self.module_name(ordinal), present=False, state="configured-not-loaded")
                self.assertEqual("", self.control_value("disable-order"))
                self.assertEqual("", self.control_value("rmmod-order"))

    def test_rejected_insertion_uncertainty_or_cleanup_error_retains_receipt(self):
        command = cli.Manager.command
        unlink = Path.unlink
        for failure in ("foreign-link", "changed-receipt", "missing-root", "dangling-entry", "marker", "release", "link-unlink", "receipt-unlink"):
            with self.subTest(failure=failure):
                self.setUp()
                self.set_scenario("insmod-rejection-1")

                def changed(manager, name, *args):
                    try:
                        return command(manager, name, *args)
                    except cli.Refusal:
                        if name == "insmod":
                            if failure == "foreign-link":
                                self.release_link(1).unlink()
                                self.release_link(1).symlink_to(self.current_store_tree)
                            elif failure == "changed-receipt":
                                receipt = json.loads(self.operation(1).read_text())
                                receipt["phase"] = "reversing"
                                self.operation(1).write_text(json.dumps(receipt))
                            elif failure == "missing-root":
                                self.patch_dir(1).parent.rename(TEST_ROOT / "unavailable-livepatch-root")
                            elif failure == "dangling-entry":
                                self.patch_dir(1).symlink_to(TEST_ROOT / "missing-patch")
                            elif failure == "marker":
                                self.marker(1).write_text("2026-12-08T00:00:00Z\n")
                            elif failure == "release":
                                self.write_uname("6.12.999")
                        raise

                def blocked(path, *args, **kwargs):
                    target = self.release_link(1) if failure == "link-unlink" else self.operation(1)
                    if failure in ("link-unlink", "receipt-unlink") and path == target:
                        raise PermissionError("synthetic unlink refusal")
                    return unlink(path, *args, **kwargs)

                output = io.StringIO()
                with mock.patch.object(cli.Manager, "command", changed), \
                     mock.patch.object(Path, "unlink", blocked), \
                     contextlib.redirect_stderr(output), contextlib.redirect_stdout(io.StringIO()):
                    manager = cli.Manager(cli.load_config(MANAGER_CONFIG))
                    with self.assertRaisesRegex(cli.Refusal, "FAILED: insmod exit status 2: synthetic insertion rejected"):
                        manager.run(["load"])
                self.assertIn("rejected insertion cleanup incomplete", output.getvalue())
                self.assertTrue(self.operation(1).is_file())
                self.assertEqual(failure != "receipt-unlink", self.release_link(1).is_symlink())
                self.assertEqual("1", self.control_value("insmod-order"))
                self.assertEqual("", self.control_value("disable-order"))
                self.assertEqual("", self.control_value("rmmod-order"))

    def test_uncertain_insertion_errors_never_enter_rejection_cleanup(self):
        command = cli.Manager.command
        failures = (
            subprocess.CalledProcessError(-15, ["insmod"], stderr="terminated"),
            OSError("synthetic spawn failure"),
            subprocess.SubprocessError("synthetic communication failure"),
            cli.OperationInterrupted(2),
        )
        for failure in failures:
            with self.subTest(failure=type(failure).__name__):
                self.setUp()

                def uncertain(manager, name, *args):
                    if name != "insmod":
                        return command(manager, name, *args)
                    if isinstance(failure, cli.OperationInterrupted):
                        raise failure
                    raise cli.Refusal("insmod command failed", True) from failure

                with mock.patch.object(cli.Manager, "command", uncertain), \
                     mock.patch.object(cli.Batch, "rejected_insertion_cleanup") as cleanup, \
                     contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                    manager = cli.Manager(cli.load_config(MANAGER_CONFIG))
                    with self.assertRaises((cli.Refusal, cli.OperationInterrupted)):
                        manager.run(["load"])
                cleanup.assert_not_called()
                self.assert_owned_link(1)
                self.assertTrue(self.operation(1).is_file())
                self.assertFalse(self.marker(1).exists())

    def test_reverse_timeout_preserves_tip_and_never_forces_removal(self):
        self.load_all()
        self.set_scenario("reverse-timeout-3")
        result = self.run_manager("unload", expected=1)
        self.assertIn("did not finish reverse transition", result.stderr)
        self.assertTrue(self.patch_dir(3).is_dir())
        self.assertTrue(self.sys_module(3).is_dir())
        self.assertTrue(self.marker(3).is_file())
        self.assertEqual("3", self.control_value("disable-order"))
        self.assertEqual("", self.control_value("rmmod-order"))

    def assert_reverse_read_reached(self):
        self.assertEqual(
            str(self.patch_dir(3) / "enabled"),
            self.control_value("reverse-read-observed"),
        )
        self.assertFalse((TEST_ROOT / "control/reverse-read-file").exists())
        self.assertEqual("3", self.control_value("disable-order"))

    def assert_reverse_cleanup_retained(self):
        for ordinal in range(1, 4):
            self.assertTrue(self.sys_module(ordinal).is_dir())
            self.assertTrue(self.marker(ordinal).is_file())
            self.assert_owned_link(ordinal)
        self.assertEqual("", self.control_value("rmmod-order"))

    def test_reverse_state_disappears_between_reads_then_cleans_up_in_order(self):
        self.load_all()
        self.set_scenario("reverse-read-remove-3")
        self.run_manager("unload", "3")
        self.assert_reverse_read_reached()
        self.assert_prefix(2)
        self.assertEqual("3", self.control_value("rmmod-order"))
        self.set_scenario("reverse-stable")
        self.run_manager("unload")
        self.assert_prefix(0)
        self.assertEqual("321", self.control_value("disable-order"))
        self.assertEqual("321", self.control_value("rmmod-order"))

    def test_reverse_read_disappearance_requires_expected_rollback_release(self):
        cases = (
            ("reverse-read-wrong-release-3", "does not match expected"),
            ("reverse-read-no-release-3", "cannot read uname release"),
        )
        for scenario, diagnostic in cases:
            with self.subTest(scenario=scenario):
                self.setUp()
                self.load_all()
                self.set_scenario(scenario)
                result = self.run_manager("unload", "3", expected=1)
                self.assert_reverse_read_reached()
                self.assertIn(diagnostic, result.stderr)
                self.assertFalse(self.patch_dir(3).exists())
                self.assert_reverse_cleanup_retained()

    def test_reverse_read_present_directory_errors_keep_recovery_state(self):
        cases = (
            ("reverse-read-missing-3", "missing state file"),
            ("reverse-read-unreadable-3", "cannot read state file"),
            ("reverse-read-invalid-3", "invalid boolean state"),
        )
        for scenario, diagnostic in cases:
            with self.subTest(scenario=scenario):
                self.setUp()
                self.load_all()
                self.set_scenario(scenario)
                result = self.run_manager("unload", "3", expected=1)
                self.assert_reverse_read_reached()
                self.assertIn(diagnostic, result.stderr)
                self.assertTrue(self.patch_dir(3).is_dir())
                self.assert_reverse_cleanup_retained()

    def test_reverse_read_unexpected_path_is_not_directory_disappearance(self):
        for scenario in ("reverse-read-file-3", "reverse-read-symlink-3"):
            with self.subTest(scenario=scenario):
                self.setUp()
                self.load_all()
                self.set_scenario(scenario)
                self.run_manager("unload", "3", expected=1)
                self.assert_reverse_read_reached()
                self.assertFalse(self.patch_dir(3).is_dir())
                self.assertTrue(
                    self.patch_dir(3).is_file() or self.patch_dir(3).is_symlink()
                )
                self.assert_reverse_cleanup_retained()

    def test_reverse_read_inaccessible_root_is_not_verified_disappearance(self):
        self.load_all()
        self.set_scenario("reverse-read-inaccessible-root-3")
        livepatch_root = TEST_ROOT / "sys/kernel/livepatch"
        try:
            self.run_manager("unload", "3", expected=1)
            self.assert_reverse_read_reached()
            self.assert_reverse_cleanup_retained()
        finally:
            livepatch_root.chmod(0o755)

    def test_failed_removal_is_visible_and_resumable_by_exact_generation(self):
        self.load_all()
        self.set_scenario("rmmod-failure-3")
        result = self.run_manager("unload", "3", expected=1)
        self.assertIn("removing", result.stderr)
        self.assertFalse(self.patch_dir(3).exists())
        self.assertTrue(self.sys_module(3).is_dir())
        self.assertTrue(self.marker(3).is_file())
        status = self.run_manager("status", "--json")
        self.assert_row(status, self.module_name(3), configured=True, present=True,
                        enabled=0, transition=0, replace=0, state="disabled-present")
        self.set_scenario("stable")
        self.run_manager("unload", "3")
        self.assert_prefix(2)
        self.assertEqual("3", self.control_value("disable-order"))
        self.assertEqual("33", self.control_value("rmmod-order"))

    def test_unknown_runtime_is_reported_but_never_mutated(self):
        unmanaged = TEST_ROOT / "sys/kernel/livepatch/external_patch"
        unmanaged.mkdir()
        for name, value in (("enabled", "1"), ("transition", "0"), ("replace", "0")):
            (unmanaged / name).write_text(f"{value}\n", encoding="utf-8")

        status = self.run_manager("status", "--json")
        self.assert_row(status, "external_patch", ordinal=None, release=None, configured=False,
                        present=True, enabled=1, transition=0, replace=0, state="loaded-not-configured")
        result = self.run_manager("load", expected=1)
        self.assertIn("unsupported livepatch external_patch", result.stderr)
        self.assertEqual("", self.control_value("insmod-order"))
        self.assertEqual("", self.control_value("disable-order"))

    def test_generation_rollback_reports_unknown_exact_modules_and_refuses(self):
        self.load_all()
        status = self.run_manager("status", "--json", manager=ROOT_ONLY_MANAGER)
        self.assert_row(status, self.module_name(1), configured=True, present=True,
                        enabled=1, transition=0, replace=0, state="active")
        for ordinal in (2, 3):
            self.assert_row(status, self.module_name(ordinal), ordinal=None, release=None, configured=False, present=True)

        for command in ("load", "unload"):
            result = self.run_manager(command, expected=1, manager=ROOT_ONLY_MANAGER)
            self.assertIn("unsupported livepatch", result.stderr)
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assertEqual("", self.control_value("disable-order"))

        self.set_scenario("reverse-stable")
        self.run_manager("unload")
        self.assert_prefix(0)

    def test_rollback_sees_manager_state_after_livepatch_directory_disappears(self):
        self.run_manager("load", "1")
        self.run_manager("load", "2")
        self.set_scenario("rmmod-failure-2")
        self.run_manager("unload", "2", expected=1)
        self.assertFalse(self.patch_dir(2).exists())
        status = self.run_manager("status", "--json", manager=ROOT_ONLY_MANAGER)
        self.assert_row(status, self.module_name(2), configured=False, present=True,
                        enabled=0, transition=0, replace=0, state="disabled-present")
        result = self.run_manager("unload", expected=1, manager=ROOT_ONLY_MANAGER)
        self.assertIn("manager-owned module", result.stderr)
        self.set_scenario("stable")
        self.run_manager("unload", "2")
        self.assert_prefix(1)

    def test_later_configured_and_unknown_row_io_failures_keep_partial_json(self):
        def partial_status(directory):
            # Python 3.14 returns False from is_file() on permission errors.
            # Exercise the row-level exception separately from missing fields.
            manager = cli.Manager(cli.load_config(MANAGER_CONFIG))
            boolean = manager.boolean

            def read_state(path):
                if path == directory / "enabled":
                    raise PermissionError(f"cannot read {path}")
                return boolean(path)

            output = io.StringIO()
            with mock.patch.object(manager, "boolean", read_state), \
                 contextlib.redirect_stdout(output):
                self.assertEqual(1, manager.run(["status", "--json"]))
            return json.loads(output.getvalue())

        self.load_all()
        data = partial_status(self.patch_dir(2))
        self.assertFalse(data["complete"])
        self.assertIsNone(data["expectedRelease"])
        self.assertEqual([1, 3], [row["ordinal"] for row in data["modules"]])
        self.assertTrue(any("ordinal 2" in error for error in data["errors"]))
        unknown = TEST_ROOT / "sys/kernel/livepatch/io_error_module"
        unknown.mkdir()
        for field in ("enabled", "transition", "replace"):
            (unknown / field).write_text("0\n")
        data = partial_status(unknown)
        self.assertFalse(data["complete"])
        self.assertIsNone(data["expectedRelease"])
        self.assertEqual([1, 2, 3], [row["ordinal"] for row in data["modules"]])
        self.assertTrue(any("io_error_module" in error for error in data["errors"]))

    def test_status_returns_partial_inventory_error_for_unreadable_state(self):
        unmanaged = TEST_ROOT / "sys/kernel/livepatch/unreadable_patch"
        unmanaged.mkdir()
        (unmanaged / "enabled").mkdir()
        (unmanaged / "transition").write_text("0\n", encoding="utf-8")
        (unmanaged / "replace").write_text("0\n", encoding="utf-8")
        result = self.run_manager("status", "--json", expected=1)
        self.assert_row(result, "unreadable_patch", enabled="unreadable")
        self.assertIn("inventory collection failed", result.stderr)

        self.setUp()
        malformed = TEST_ROOT / "sys/kernel/livepatch/malformed_patch"
        malformed.mkdir()
        (malformed / "enabled").write_text("invalid\n", encoding="utf-8")
        (malformed / "transition").write_text("0\n", encoding="utf-8")
        (malformed / "replace").write_text("0\n", encoding="utf-8")
        result = self.run_manager("status", "--json", expected=1)
        self.assert_row(result, "malformed_patch", enabled="unreadable")
        self.assertIn("inventory collection failed", result.stderr)

    def test_active_inventory_requires_runtime_and_owned_metadata(self):
        cases = (
            ("missing marker", lambda: self.marker(1).unlink(), "applied marker"),
            (
                "malformed marker",
                lambda: (
                    self.marker(1).unlink(),
                    self.marker(1).symlink_to(TEST_ROOT / "control/uname"),
                ),
                "applied marker",
            ),
            (
                "missing sys module",
                lambda: shutil.rmtree(self.sys_module(1)),
                "kernel module",
            ),
            (
                "missing release link",
                lambda: self.release_link(1).unlink(),
                "module-tree path",
            ),
            (
                "wrong release link",
                lambda: (
                    self.release_link(1).unlink(),
                    self.release_link(1).symlink_to(TEST_ROOT / "wrong-module-tree"),
                ),
                "not owned by this batch",
            ),
            (
                "wrong release",
                lambda: self.write_uname(f"{NATIVE_RELEASE}.9"),
                "does not match expected",
            ),
        )
        for label, mutate, diagnostic in cases:
            with self.subTest(label=label):
                self.setUp()
                self.run_manager("load", "1")
                if label == "wrong release link":
                    (TEST_ROOT / "wrong-module-tree").mkdir()
                mutate()
                status = self.assert_status_state(1, "partial/inconsistent")
                self.assertIn(diagnostic, status.stderr)

    def test_active_inventory_requires_configured_artifact_identity(self):
        self.run_manager("load", "1")
        cases = (
            (MISSING_ARTIFACT_MANAGER, "module evidence is incomplete"),
            (WRONG_MANIFEST_MANAGER, "manifest identity mismatch"),
            (WRONG_HASH_MANAGER, "module identity mismatch"),
            (WRONG_IDENTITY_MANAGER, "module identity mismatch"),
        )
        for manager, diagnostic in cases:
            with self.subTest(manager=manager.name):
                status = self.assert_status_state(
                    1, "partial/inconsistent", manager=manager
                )
                self.assertIn(diagnostic, status.stderr)

    def test_inventory_collection_errors_are_nonzero(self):
        self.run_manager("load", "1")
        manager_cases = (
            (MALFORMED_INSPECTION_MANAGER, "cannot read or parse inspection evidence"),
            (MALFORMED_CLOSURE_MANAGER, "cannot read or parse closure evidence"),
            (UNREADABLE_INSPECTION_MANAGER, "cannot read or parse inspection evidence"),
            (UNREADABLE_CLOSURE_MANAGER, "cannot read or parse closure evidence"),
            (UNREADABLE_HASH_MANAGER, "cannot hash configured module"),
        )
        for manager, diagnostic in manager_cases:
            with self.subTest(manager=manager.name):
                self.assert_inventory_collection_error(diagnostic, manager=manager)

        runtime_cases = (
            (
                "malformed nested coverage",
                lambda: (self.patch_dir(1) / "vmlinux/patched").write_text(
                    "invalid\n", encoding="utf-8"
                ),
                "invalid boolean state",
            ),
            (
                "module-tree authority loop",
                lambda: self.replace_with_self_link(
                    TEST_ROOT / "run/booted-system/kernel-modules"
                ),
                "cannot resolve booted module-tree authority",
            ),
            (
                "unreadable uname",
                lambda: (TEST_ROOT / "control/uname").unlink(),
                "cannot read uname release",
            ),
        )
        for label, mutate, diagnostic in runtime_cases:
            with self.subTest(label=label):
                self.setUp()
                self.run_manager("load", "1")
                mutate()
                self.assert_inventory_collection_error(diagnostic)

    def replace_with_self_link(self, path):
        path.unlink()
        path.symlink_to(path)

    def replace_with_directory(self, path):
        path.unlink()
        path.mkdir()

    def test_static_identity_refusals_precede_insertion(self):
        result = self.run_manager(
            "load", "1", expected=1, manager=REPLACE_REQUESTED_MANAGER
        )
        self.assertIn("was not built in additive mode", result.stderr)
        result = self.run_manager("load", "1", expected=1, manager=WRONG_IDENTITY_MANAGER)
        self.assertIn("module identity mismatch", result.stderr)
        self.assertEqual("", self.control_value("insmod-order"))

    def test_boot_image_path_bytes_and_notes_do_not_gate_a_valid_stack(self):
        booted_image = TEST_ROOT / "different-boot-image"
        booted_image.write_bytes(b"different boot image\n")
        self.assertNotEqual(KERNEL_IMAGE, booted_image)
        self.assertNotEqual(KERNEL_IMAGE.read_bytes(), booted_image.read_bytes())
        self.point_booted_kernel(booted_image)

        running_notes = TEST_ROOT / "sys/kernel/notes"
        running_notes.write_text("different boot notes\n", encoding="utf-8")
        self.assertNotEqual(KERNEL_NOTES.read_bytes(), running_notes.read_bytes())

        self.run_manager("load")
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assert_prefix(3)
        self.assert_status_states({1: "active", 2: "active", 3: "active"})

        self.set_scenario("reverse-stable")
        self.run_manager("unload")
        self.assertEqual("321", self.control_value("disable-order"))
        self.assertEqual("321", self.control_value("rmmod-order"))
        self.assert_prefix(0)

    def test_native_and_post_transition_release_checks_refuse(self):
        self.write_uname(f"{NATIVE_RELEASE}.9")
        result = self.run_manager("load", expected=1)
        self.assertIn(f"does not match expected {NATIVE_RELEASE}", result.stderr)
        self.assertEqual("", self.control_value("insmod-order"))

        self.setUp()
        self.set_scenario("wrong-uname-2")
        result = self.run_manager("load", expected=1)
        self.assertIn(f"does not match expected {NATIVE_RELEASE}.2", result.stderr)
        self.assertFalse(self.marker(2).exists())

    def test_missing_coverage_refuses_before_marker_and_next_member(self):
        self.set_scenario("missing-coverage-2")
        result = self.run_manager("load", expected=1)
        self.assertIn("target object vmlinux is not patched", result.stderr)
        self.assertEqual("12", self.control_value("insmod-order"))
        self.assertFalse(self.marker(2).exists())
        self.assertFalse(self.patch_dir(3).exists())

    def test_release_link_collision_refuses_before_insertion(self):
        self.release_link(1).parent.mkdir(parents=True)
        self.release_link(1).write_text("collision\n", encoding="utf-8")
        result = self.run_manager("load", expected=1)
        self.assertIn("inconsistent state", result.stderr)
        self.assertEqual("", self.control_value("insmod-order"))

    def test_release_link_wrong_target_and_booted_tree_retarget_refuse(self):
        wrong = TEST_ROOT / "wrong-module-tree"
        wrong.mkdir()
        self.release_link(1).parent.mkdir(parents=True)
        self.release_link(1).symlink_to(wrong)
        result = self.run_manager("load", expected=1)
        self.assertIn("inconsistent state", result.stderr)
        self.assertEqual("", self.control_value("insmod-order"))

        self.setUp()
        self.run_manager("load", "1")
        replacement = TEST_ROOT / "nix/store/booted-modules-b/lib/modules/6.12.113"
        replacement.mkdir(parents=True)
        booted_link = TEST_ROOT / "run/booted-system/kernel-modules"
        booted_link.unlink()
        booted_link.symlink_to(replacement.parents[2])
        result = self.run_manager("load", "1", expected=1)
        self.assertIn("not owned by this batch", result.stderr)
        self.set_scenario("reverse-stable")
        result = self.run_manager("unload", "1", expected=1)
        self.assertIn("not owned by this batch", result.stderr)
        self.assertEqual("", self.control_value("disable-order"))

    def test_current_generation_retarget_does_not_change_owned_tree(self):
        self.run_manager("load", "1")
        replacement = TEST_ROOT / "nix/store/current-modules-b/lib/modules/6.12.113"
        replacement.mkdir(parents=True)
        current_link = TEST_ROOT / "run/current-system/kernel-modules"
        current_link.unlink()
        current_link.symlink_to(replacement.parents[2])
        self.run_manager("load", "1")
        self.assert_owned_link(1)
        self.set_scenario("reverse-stable")
        self.run_manager("unload", "1")
        self.assert_prefix(0)

    def test_disable_and_changed_link_failures_preserve_active_tip(self):
        self.load_all()
        self.set_scenario("disable-failure-3")
        result = self.run_manager("unload", "3", expected=1)
        self.assertIn("disabling", result.stderr)
        self.assert_prefix(3)
        self.assertEqual("3", self.control_value("disable-order"))
        self.assertEqual("", self.control_value("rmmod-order"))
        receipt = self.operation(3).read_bytes()
        intent = json.loads(receipt)
        self.assertEqual(("unload", "absent", "pending"), (intent["direction"], intent["goal"], intent["phase"]))
        predecessor_markers = [(self.marker(n).read_bytes(), self.marker(n).stat().st_mtime_ns) for n in (1, 2)]
        for arguments in (("load",), ("load", "3"), ("cancel", "3"), ("unload", "2")):
            self.run_manager(*arguments, expected=1)
            self.assertEqual(receipt, self.operation(3).read_bytes())
            self.assertEqual("3", self.control_value("disable-order"))
        changed = dict(intent, moduleSha256="0" * 64)
        self.operation(3).write_text(json.dumps(changed))
        self.run_manager("unload", "3", expected=1)
        self.assertEqual("3", self.control_value("disable-order"))
        self.operation(3).write_bytes(receipt)
        self.set_scenario("reverse-stable")
        self.run_manager("unload", "3")
        self.assert_prefix(2)
        self.assertEqual("33", self.control_value("disable-order"))
        self.assertEqual("3", self.control_value("rmmod-order"))
        self.assertFalse(self.operation(3).exists())
        self.assertEqual(predecessor_markers, [(self.marker(n).read_bytes(), self.marker(n).stat().st_mtime_ns) for n in (1, 2)])

        self.setUp()
        self.load_all()
        link = self.release_link(3)
        link.unlink()
        wrong = TEST_ROOT / "wrong-module-tree"
        wrong.mkdir()
        link.symlink_to(wrong)
        self.set_scenario("reverse-stable")
        result = self.run_manager("unload", "3", expected=1)
        self.assertIn("not owned by this batch", result.stderr)
        self.assertEqual("", self.control_value("disable-order"))
        self.assertTrue(self.marker(3).is_file())

    def test_pending_unload_intent_does_not_admit_a_descendant(self):
        self.run_manager("load", "1")
        self.run_manager("load", "2")
        self.set_scenario("disable-failure-2")
        self.run_manager("unload", "2", expected=1)
        receipt = self.operation(2).read_bytes()
        self.run_manager("load", "3", expected=1)
        self.run_manager("cancel", "2", expected=1)
        self.assertEqual(receipt, self.operation(2).read_bytes())
        self.assertEqual("12", self.control_value("insmod-order"))
        self.assertEqual("2", self.control_value("disable-order"))
        self.set_scenario("reverse-stable")
        self.run_manager("unload", "2")
        self.assert_prefix(1)
        self.assertEqual("22", self.control_value("disable-order"))

    def test_interrupted_cleanup_resumes_but_unowned_link_refuses(self):
        self.run_manager("load", "1")
        self.write_uname(NATIVE_RELEASE)
        shutil.rmtree(self.patch_dir(1))
        shutil.rmtree(self.sys_module(1))
        self.run_manager("unload", "1")
        self.assertFalse(self.marker(1).exists())
        self.assertFalse(self.release_link(1).exists())
        self.assertEqual("", self.control_value("disable-order"))
        self.assertEqual("", self.control_value("rmmod-order"))

        self.setUp()
        self.run_manager("load", "1")
        self.write_uname(NATIVE_RELEASE)
        shutil.rmtree(self.patch_dir(1))
        shutil.rmtree(self.sys_module(1))
        link = self.release_link(1)
        link.unlink()
        wrong = TEST_ROOT / "wrong-module-tree"
        wrong.mkdir()
        link.symlink_to(wrong)
        result = self.run_manager("unload", "1", expected=1)
        self.assertIn("not owned by this batch", result.stderr)
        self.assertTrue(self.marker(1).is_file())
        self.assertTrue(link.is_symlink())

    def test_concurrent_aggregate_loads_share_one_lock(self):
        self.set_scenario("serialized")
        first = subprocess.Popen(
            [RUNTIME_SHELL, MANAGER, "load"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        second = subprocess.Popen(
            [RUNTIME_SHELL, MANAGER, "load"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        first_out, first_err = first.communicate()
        second_out, second_err = second.communicate()
        self.assertEqual(0, first.returncode, msg=f"{first_out!r} {first_err!r}")
        self.assertEqual(0, second.returncode, msg=f"{second_out!r} {second_err!r}")
        self.assertEqual("123", self.control_value("insmod-order"))
        self.assert_prefix(3)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]])
