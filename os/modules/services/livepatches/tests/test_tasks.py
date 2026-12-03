"""Private proc fixtures and bounded pidfd tests. Signals target owned children only."""
import contextlib
import copy
import ctypes
import fcntl
import importlib.util
import io
import json
import os
from pathlib import Path
import resource
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("live_patches", sys.argv[1])
cli = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cli)
CONFIG = json.loads(Path(sys.argv[2]).read_bytes())
sys.argv = sys.argv[:1] + sys.argv[3:]


def stat_text(pid, start=100, state="S", parent=1, flags=0):
    fields = [state, str(parent), "0", "0", "0", "0", str(flags)] + ["0"] * 12 + [str(start)]
    return f"{pid} (fixture) " + " ".join(fields) + "\n"


class FakeBatch:
    name = "lp_fixture"
    ordinal = 1
    def __init__(self):
        self.value = (1, 1, 0)
        self.data = {"published": "6.12.113.1", "rollback": "6.12.113"}
    def state(self):
        return self.value
    def converged(self, target):
        return self.value == (target, 0, 0)
    def check_pending_release(self, target):
        pass
    def observation(self):
        return self
    def identity(self):
        pass
    def verify_link(self):
        pass


class TaskTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        boot = self.root / "sys/kernel/random/boot_id"
        boot.parent.mkdir(parents=True)
        boot.write_text("11111111-1111-4111-8111-111111111111\n")
        config = copy.deepcopy(CONFIG)
        config["runtime"]["procRoot"] = str(self.root)
        self.now = 0
        self.manager = cli.Manager(config, clock=lambda: self.now, sleep=self.advance)
        self.manager.uname = lambda: "6.12.113"
        self.manager.excluded_pids = lambda: {1}
        self.manager.approved = True
        self.batch = FakeBatch()

    def advance(self, seconds):
        self.now += seconds

    def group(self, pid=200, tids=(200, 201), state="S", tracer=0, flags=0, patch="0", start=100):
        process = self.root / str(pid)
        process.mkdir(exist_ok=True)
        (process / "stat").write_text(stat_text(pid, start, state, flags=flags))
        for tid in tids:
            task = process / "task" / str(tid)
            task.mkdir(parents=True, exist_ok=True)
            (task / "stat").write_text(stat_text(tid, start + tid, state, flags=flags))
            (task / "status").write_text(f"Name:\tfixture\\nname\nState:\t{state} (fixture)\nTgid:\t{pid}\nPid:\t{tid}\nTracerPid:\t{tracer}\nNSpid:\t{tid} 1\n")
            for field, value in {"patch_state": patch, "wchan": "io_cqring_wait", "stack": "[<0>] io_cqring_wait\n", "cgroup": "0::/fixture/container"}.items():
                (task / field).write_text(value + "\n")
        return process

    def sample(self, target=1):
        sample = cli.collect_tasks(self.manager, self.batch, target)
        self.addCleanup(sample.close)
        return sample

    def test_full_thread_dedup_and_escaped_bounded_output(self):
        self.group()
        sample = self.sample()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual({200}, set(sample.groups))
        self.assertEqual({200, 201}, set(sample.groups[200].tasks))
        self.assertEqual([200, 1], sample.model()["processes"][0]["threads"][0]["namespacePids"])
        self.assertIn('fixture\\\\nname', sample.render())
        self.assertIn("Pending patch state: 0", sample.render())
        self.batch.value = (0, 1, 0)
        for path in self.root.glob("200/task/*/patch_state"):
            path.write_text("1\n")
        self.assertTrue(self.sample(0).complete)
        self.assertIn("Pending patch state: 1", self.sample(0).render())

    def test_human_blocker_layout_and_json_are_independent(self):
        self.group(200, (200,))
        self.group(300, (300,))
        sample = self.sample()
        sample.groups[200].tasks[200]["comm"] = "first"
        sample.groups[300].tasks[300]["comm"] = "second"
        model = json.dumps(sample.model(), sort_keys=True)
        self.assertEqual("""Module: lp_fixture
Ordinal: 1
Direction: forward
Pending patch state: 0

Field       Before scan  After scan
Enabled     1            1
Transition  1            1
Replace     0            0
Release     6.12.113     6.12.113

TGID  TID  COMMAND  STATE        WCHAN
 200  200  first    S (fixture)  io_cqring_wait
 300  300  second   S (fixture)  io_cqring_wait

TGID 200 start=100 TID 200 start=300 boot=11111111-1111-4111-8111-111111111111 patch-state=0
  comm=first
  state=S (fixture)
  wchan=io_cqring_wait
  cgroup=0::/fixture/container
  namespacePids=[200, 1]
  stack: [<0>] io_cqring_wait

TGID 300 start=100 TID 300 start=400 boot=11111111-1111-4111-8111-111111111111 patch-state=0
  comm=second
  state=S (fixture)
  wchan=io_cqring_wait
  cgroup=0::/fixture/container
  namespacePids=[300, 1]
  stack: [<0>] io_cqring_wait

Discovery:           finished
Affected processes:  2
Blocking threads:    2
Truncated:           false""", sample.render(stream=io.StringIO()))
        self.assertEqual(model, json.dumps(sample.model(), sort_keys=True))
        sample.after = None
        self.assertIn("Enabled     1            not observed", sample.render(stream=io.StringIO()))
        self.assertIsNone(sample.model()["after"])

    def test_malformed_missing_unreadable_bounds_and_racing_state_are_incomplete(self):
        self.group()
        path = self.root / "200/task/201/patch_state"
        path.write_text("wrong\n")
        self.assertFalse(self.sample().complete)
        path.unlink()
        self.assertFalse(self.sample().complete)
        path.write_text("0\n")
        (path.parent / "stack").write_text("frame\n" * 33)
        self.assertFalse(self.sample().complete)
        (path.parent / "stack").write_text("frame\n")
        self.group(300, tuple(range(300, 333)))
        self.assertFalse(self.sample().complete)
        with mock.patch.object(self.manager, "global_state", side_effect=[("lp_fixture", 1, 1, 0, "x"), ("lp_fixture", 1, 0, 0, "y")]):
            self.assertFalse(self.sample().complete)

    def assisted(self, callback=None):
        with mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate") as revalidate, \
             mock.patch.object(cli.PauseGuardian, "pause", side_effect=callback) as pause:
            result = self.manager.assist(self.batch, self.batch.value[0])
            return result, pause.call_count, revalidate.call_count

    def test_unrelated_process_churn_before_open_preserves_complete_blockers(self):
        import shutil
        for pid in (200, 210, 220):
            self.group(pid, (pid,))
        vanished = set(range(300, 340))
        for pid in vanished:
            self.group(pid, (pid,), patch="1")
        real_open = cli.os.open
        def opening(path, flags, *args, **kwargs):
            name = Path(path).name
            if flags & os.O_DIRECTORY and name.isdecimal() and int(name) in vanished:
                vanished.remove(int(name))
                shutil.rmtree(self.root / name)
            return real_open(path, flags, *args, **kwargs)
        with mock.patch.object(cli.os, "open", side_effect=opening):
            sample = self.sample()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual({200, 210, 220}, set(sample.groups))
        self.assertEqual(set(), vanished)

    def test_slow_discovery_finishes_without_global_wall_clock_deadline(self):
        self.group()
        original = cli.proc_read
        def reading(*args, **kwargs):
            self.now += 1
            return original(*args, **kwargs)
        with mock.patch.object(cli, "proc_read", side_effect=reading):
            sample = self.sample()
        self.assertGreater(self.now, 5)
        self.assertTrue(sample.complete, sample.errors)
        self.assertTrue(sample.global_valid)

    def test_discovery_ignores_births_and_drops_exited_candidate_with_reused_name(self):
        import shutil
        self.group(200, (200, 201))
        original = cli.proc_read
        changed = False
        def reading(fd, field, *args, **kwargs):
            nonlocal changed
            value = original(fd, field, *args, **kwargs)
            if not changed and field == "patch_state" and os.readlink(f"/proc/self/fd/{fd}").endswith("/task/201"):
                changed = True
                shutil.rmtree(self.root / "200/task/201")
                self.group(200, (201, 202), start=999)
                (self.root / "200/stat").write_text(stat_text(200))
            return value
        with mock.patch.object(cli, "proc_read", side_effect=reading):
            sample = self.sample()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual({200}, set(sample.groups[200].tasks))
        self.assertEqual(1, sample.skipped["threads"])
        self.assertEqual({200, 201, 202}, set(self.sample().groups[200].tasks))

    def test_partial_unrelated_process_does_not_block_safe_candidate_assistance(self):
        self.group()
        process = self.group(300, (300,))
        (process / "task/300/status").unlink()
        sample = self.sample()
        self.assertFalse(sample.complete)
        self.assertTrue(sample.global_valid and sample.root_valid)
        self.assertEqual({300}, sample.ineligible)
        self.assertEqual({200}, set(sample.groups))
        sample.close()
        def complete(**_):
            self.batch.value = (1, 0, 0)
        self.assertEqual(True, self.assisted(complete)[0])

    def test_discovery_hard_caps_refuse_assistance_despite_valid_candidates(self):
        self.group()
        self.group(300, (300,))
        for limit in ("DISCOVERY_PROCESS_LIMIT", "DISCOVERY_THREAD_LIMIT", "BLOCKER_LIMIT"):
            with self.subTest(limit=limit), mock.patch.object(cli, limit, 1):
                sample = self.sample()
                self.assertTrue(sample.truncated)
                self.assertFalse(sample.complete)
                self.assertTrue(sample.global_valid)
                sample.close()

    def test_color_is_stream_local_optional_and_escapes_process_data(self):
        import re
        self.group(200, (200,))
        sample = self.sample()
        sample.groups[200].tasks[200]["comm"] = "hostile\x1b[31m\nname"
        plain = sample.render(stream=io.StringIO())
        tty = io.StringIO()
        tty.isatty = lambda: True
        strip = lambda text: re.sub(r"\x1b\[[0-9;]*m", "", text)
        with mock.patch.dict(os.environ, {"TERM": "xterm-256color"}, clear=True), mock.patch.object(cli, "JSON_OUTPUT", False):
            colored = sample.render(stream=tty)
            self.assertIn("\x1b[1m", colored)
            self.assertIn("\x1b[32m", colored)
            self.assertEqual(plain, strip(colored))
            self.assertIn("hostile\\u001b[31m\\nname", strip(colored))
            for environment in ({"TERM": "dumb"}, {"TERM": ""}, {}, {"TERM": "xterm", "NO_COLOR": ""}):
                with mock.patch.dict(os.environ, environment, clear=True):
                    self.assertEqual(plain, sample.render(stream=tty))
            with mock.patch.object(cli, "JSON_OUTPUT", True):
                self.assertEqual(plain, sample.render(stream=tty))
            self.assertEqual(plain, sample.render(stream=io.StringIO()))
            sample.incomplete("fixture warning")
            partial = sample.render(stream=tty)
            self.assertIn("\x1b[33m", partial)
            self.assertEqual(sample.render(stream=io.StringIO()), strip(partial))

    def test_persistent_candidate_exit_drops_old_fd_without_adopting_reused_tid(self):
        import shutil
        process = self.group()
        sample = self.sample()
        group = sample.groups[200]
        with mock.patch.object(group, "exited", return_value=False):
            shutil.rmtree(process / "task/200")
            self.group(200, (200,), start=999)
            (process / "stat").write_text(stat_text(200))
            self.assertTrue(group.revalidate(0))
            self.assertEqual({201}, set(group.tasks))
            shutil.rmtree(process / "task/201")
            self.group(200, (201,), start=1999)
            (process / "stat").write_text(stat_text(200))
            self.assertFalse(group.revalidate(0))
            self.assertEqual({}, group.tasks)

    def pre_guardian_events(self, mode):
        self.group()
        for path in self.root.glob("200/task/*/status"):
            path.write_text(path.read_text().replace("fixture\\nname", "long-name-" * 20))
        self.manager.events = cli.LifecycleEvents("load", 1, self.manager.clock)
        exit_checks = 0
        def exited():
            nonlocal exit_checks
            exit_checks += 1
            done = mode == "exited" or mode == "exit_during_revalidation" and exit_checks == 2
            if done:
                self.batch.value = (1, 0, 0)
            return done
        def revalidate(*_):
            if mode == "no_blocker":
                self.batch.value = (1, 0, 0)
                return False
            if mode == "exit_during_revalidation":
                self.batch.value = (1, 0, 0)
                return False
            raise PermissionError(13, "unreadable " * 100) if mode == "revalidation_error" else ProcessLookupError(3, "exited")
        with mock.patch.object(cli.syslog, "openlog"), mock.patch.object(cli.syslog, "syslog") as sending, \
             mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", side_effect=exited), \
             mock.patch.object(cli.TaskGroup, "revalidate", side_effect=revalidate), \
             mock.patch.object(self.batch, "identity", side_effect=cli.Refusal("identity refused") if mode == "admission_error" else None), \
             mock.patch.object(cli, "PauseGuardian") as guardian, \
             mock.patch.object(cli.signal, "pidfd_send_signal") as signal_send, contextlib.redirect_stderr(io.StringIO()) as output:
            sample = self.sample()
            try:
                if mode == "admission_error":
                    with self.assertRaises(cli.Refusal):
                        self.manager.act_page(self.batch, 1, sample, list(sample.groups.values()), 1)
                else:
                    self.assertEqual(mode != "revalidation_error",
                                     self.manager.act_page(self.batch, 1, sample, list(sample.groups.values()), 1))
            finally:
                sample.close()
            guardian.assert_not_called()
            signal_send.assert_not_called()
        events = [json.loads(call.args[1]) for call in sending.call_args_list]
        pauses = [event for event in events if event["event"] == "pause_action"]
        self.assertEqual(2, len(pauses))
        self.assertEqual("started", pauses[0]["result"])
        self.assertEqual("pending", pauses[0]["admission"])
        self.assertLess(pauses[0]["seq"], pauses[1]["seq"])
        for event in pauses:
            self.assertEqual((200, 100, 1, 1), tuple(event[key] for key in ("tgid", "start", "round", "repeat")))
            self.assertEqual([200, 201], event["tids"])
            self.assertFalse(event["stop_issued"])
            self.assertLessEqual(len(event["comm"]), 64)
            self.assertEqual(200, event["comm_total"])
            self.assertLessEqual(len(json.dumps(event, sort_keys=True, separators=(",", ":")).encode("ascii")), 4096)
        self.assertTrue(pauses[-1]["cleanup_confirmed"])
        self.assertEqual("not_required", pauses[-1]["cleanup"])
        self.assertIsNone(self.manager.active_guard)
        return pauses[-1], output.getvalue()

    def test_selected_group_exit_has_terminal_no_stop_event(self):
        for mode in ("exited",):
            with self.subTest(mode=mode):
                self.setUp()
                event, output = self.pre_guardian_events(mode)
                self.assertEqual(("skipped", "original_group_exited", "skipped"),
                                 tuple(event[key] for key in ("result", "reason", "admission")))
                self.assertIn("TGID 200 exited; skipped", output)

    def test_no_surviving_persistent_blocker_has_terminal_no_stop_event(self):
        event, output = self.pre_guardian_events("no_blocker")
        self.assertEqual(("skipped", "no_persistent_blocker", "skipped"),
                         tuple(event[key] for key in ("result", "reason", "admission")))
        self.assertIn("has no surviving persistent blocker; skipped this round", output)

    def test_selected_admission_and_revalidation_refusals_have_terminal_no_stop_event(self):
        for mode in ("admission_error", "revalidation_error"):
            with self.subTest(mode=mode):
                self.setUp()
                event, _ = self.pre_guardian_events(mode)
                reason = "local_admission" if mode == "revalidation_error" else "admission_refused"
                self.assertEqual(("refused", reason, "refused"),
                                 tuple(event[key] for key in ("result", "reason", "admission")))
                self.assertIn(event["error_class"], ("Refusal", "TaskActionFailure", "PermissionError"))
                self.assertLessEqual(len(event["detail"]), 256)

    def test_selected_candidate_error_is_fatal_even_after_kernel_completion(self):
        self.group()
        def unreadable(*_):
            self.batch.value = (1, 0, 0)
            raise PermissionError(13, "fixture selected candidate")
        with mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate", side_effect=unreadable), \
             mock.patch.object(cli.PauseGuardian, "pause") as pause:
            self.assertTrue(self.manager.assist(self.batch, 1))
            pause.assert_not_called()
        self.assertTrue(self.batch.converged(1))

    def test_dynamic_sibling_observation_reads_new_identities_and_proves_exits(self):
        import shutil
        for change in ("birth", "exit", "reuse", "stopped", "traced", "missing"):
            with self.subTest(change=change):
                shutil.rmtree(self.root / "300", ignore_errors=True)
                process = self.group(300, (300, 301), patch="1")
                fd = os.open(process, os.O_RDONLY | os.O_DIRECTORY)
                group = cli.TaskGroup(300, fd, cli.proc_stat(fd))
                original = cli.proc_names
                calls = 0
                def listing(directory):
                    nonlocal calls
                    if isinstance(directory, int) and os.readlink(f"/proc/self/fd/{directory}").endswith("300/task"):
                        calls += 1
                        if calls == 2:
                            if change == "exit": shutil.rmtree(process / "task/301")
                            elif change == "reuse":
                                shutil.rmtree(process / "task/301")
                                self.group(300, (301,), patch="1", start=999)
                                (process / "stat").write_text(stat_text(300))
                            else:
                                self.group(300, (302,), patch="1", state="T" if change == "stopped" else "S", tracer=1 if change == "traced" else 0)
                                if change == "missing": (process / "task/302/status").unlink()
                    return original(directory)
                try:
                    with mock.patch.object(cli, "proc_names", side_effect=listing), mock.patch.object(group, "exited", return_value=False):
                        if change == "missing":
                            with self.assertRaises(OSError): group.resumed()
                        else:
                            self.assertEqual(change not in ("stopped", "traced"), group.resumed())
                finally:
                    group.close()

    def test_continuous_sibling_births_hit_local_bound_without_leaking_fds(self):
        process = self.group(300, (300,), patch="1")
        before = len(os.listdir("/proc/self/fd"))
        fd = os.open(process, os.O_RDONLY | os.O_DIRECTORY)
        group = cli.TaskGroup(300, fd, cli.proc_stat(fd))
        original = cli.proc_names
        count = 0
        def listing(directory):
            nonlocal count
            if isinstance(directory, int) and os.readlink(f"/proc/self/fd/{directory}").endswith("300/task"):
                count += 1
                self.group(300, (300 + count,), patch="1")
            return original(directory)
        try:
            with mock.patch.object(cli, "proc_names", side_effect=listing), mock.patch.object(cli, "LOCAL_THREAD_LIMIT", 8):
                with self.assertRaisesRegex(cli.Refusal, "local admission limit"):
                    group.thread_observation()
        finally:
            group.close()
        self.assertEqual(before, len(os.listdir("/proc/self/fd")))

    def test_before_go_callback_rechecks_variant_and_persistent_group(self):
        self.group()
        def action(_guard, before_stop, **_):
            self.assertTrue(before_stop())
            self.assertTrue(before_stop())
            self.batch.value = (1, 0, 0)
        with mock.patch.object(self.manager, "batch", return_value=self.batch) as selected, \
             mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate", return_value=True), \
             mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=action):
            self.assertTrue(self.manager.assist(self.batch, 1))
            self.assertEqual(2, selected.call_count)
        self.batch.value = (1, 1, 0)
        replacement = FakeBatch()
        replacement.name = "lp_replacement"
        def wrong(_guard, before_stop, **_):
            before_stop()
        with mock.patch.object(self.manager, "batch", return_value=replacement), \
             mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate", return_value=True), \
             mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=wrong):
            with self.assertRaisesRegex(cli.TaskActionFailure, "variant changed"):
                self.manager.assist(self.batch, 1)

    def test_partial_candidate_group_is_excluded_but_other_group_can_act(self):
        self.group()
        (self.root / "200/task/201/status").unlink()
        self.group(300, (300,))
        actions = []
        def complete(**_):
            actions.append(self.manager.active_guard.group.pid)
            self.batch.value = (1, 0, 0)
        with mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.PauseGuardian, "pause", side_effect=complete):
            self.assertTrue(self.manager.assist(self.batch, 1))
        self.assertEqual([300], actions)

    def test_global_variant_observation_failure_refuses_before_prompt(self):
        self.group()
        with mock.patch.object(self.batch, "observation", side_effect=cli.Refusal("fixture ambiguous variant", True)), \
             mock.patch.object(self.manager, "consent") as prompt:
            self.assertEqual((False, 0, 0), self.assisted())
            prompt.assert_not_called()

    def test_discovery_interrupt_closes_all_retained_descriptors(self):
        self.group(200, (200,))
        self.group(300, (300,))
        original = cli.proc_read
        before = len(os.listdir("/proc/self/fd"))
        def reading(fd, field, *args, **kwargs):
            if os.readlink(f"/proc/self/fd/{fd}").endswith("/300"):
                raise cli.OperationInterrupted(signal.SIGINT)
            return original(fd, field, *args, **kwargs)
        with mock.patch.object(cli, "proc_read", side_effect=reading), self.assertRaises(cli.OperationInterrupted):
            cli.collect_tasks(self.manager, self.batch, 1)
        self.assertEqual(before, len(os.listdir("/proc/self/fd")))

    def test_guardian_stop_esrch_with_original_pidfd_exit_is_a_skip(self):
        command_read, command_write = os.pipe()
        ack_read, ack_write = os.pipe()
        group = mock.Mock()
        group.exited.side_effect = [False, True]
        group.revalidate.return_value = True
        group.pidfd = 999
        guard = cli.PauseGuardian(group)
        os.write(command_write, b"GO\n")
        def gone(_fd, sig):
            if sig == signal.SIGSTOP:
                raise ProcessLookupError(3, "fixture original group exited")
        try:
            with mock.patch.object(guard, "send", side_effect=gone):
                result = guard.guardian(command_read, ack_write, lambda: True, lambda: False)
            self.assertEqual("SKIPPED", result["outcome"])
            self.assertFalse(result["stopped"])
            self.assertEqual("", result["error"])
        finally:
            for fd in (command_read, command_write, ack_read, ack_write):
                os.close(fd)

    def test_guardian_stop_esrch_without_exit_proof_keeps_refusal_and_cleanup(self):
        for readiness in (False, PermissionError(13, "fixture pidfd readiness")):
            with self.subTest(readiness=readiness):
                command_read, command_write = os.pipe()
                ack_read, ack_write = os.pipe()
                group = mock.Mock()
                group.exited.side_effect = [False, readiness, True]
                group.revalidate.return_value = True
                group.pidfd = 999
                guard = cli.PauseGuardian(group)
                os.write(command_write, b"GO\n")
                calls = []
                def gone(_fd, sig):
                    calls.append(sig)
                    if sig == signal.SIGSTOP:
                        raise ProcessLookupError(3, "fixture unconfirmed exit")
                try:
                    with mock.patch.object(guard, "send", side_effect=gone):
                        result = guard.guardian(command_read, ack_write, lambda: True, lambda: False)
                    self.assertEqual("REFUSED", result["outcome"])
                    self.assertTrue(result["error"])
                    self.assertEqual([signal.SIGSTOP, signal.SIGCONT], calls)
                finally:
                    for fd in (command_read, command_write, ack_read, ack_write):
                        os.close(fd)

    def test_empty_exited_directory_and_live_missing_stat_are_distinct(self):
        process = self.root / "300"
        process.mkdir()
        exited = self.sample()
        self.assertTrue(exited.complete, exited.errors)
        self.assertEqual(1, exited.skipped["processes"])
        exited.close()
        (process / "task").mkdir()
        live = self.sample()
        self.assertFalse(live.complete)
        self.assertEqual(0, live.skipped["processes"])
        self.assertIn(300, live.ineligible)

    def descriptor_child(self, callback):
        pid = os.fork()
        if pid == 0:
            try:
                limit = resource.getrlimit(resource.RLIMIT_NOFILE)
                resource.setrlimit(resource.RLIMIT_NOFILE, (64, limit[1]))
                callback()
            except BaseException:
                import traceback
                traceback.print_exc()
                os._exit(1)
            os._exit(0)
        _, status = os.waitpid(pid, 0)
        self.assertTrue(os.WIFEXITED(status), status)
        self.assertEqual(0, os.WEXITSTATUS(status))

    def test_many_noncandidate_threads_fit_low_descriptor_limit(self):
        self.group(200, (200,))
        def collect():
            import shutil
            before = len(os.listdir("/proc/self/fd"))
            peaks = []
            real_open = cli.os.open
            for count in (16, 128):
                self.group(300, tuple(range(300, 300 + count)), patch="1")
                peak = before
                def opening(*args, **kwargs):
                    nonlocal peak
                    fd = real_open(*args, **kwargs)
                    peak = max(peak, len(os.listdir("/proc/self/fd")))
                    return fd
                for _ in range(3):
                    with mock.patch.object(cli.os, "open", side_effect=opening):
                        sample = self.sample()
                    try:
                        self.assertTrue(sample.complete, sample.errors)
                        self.assertEqual({200}, set(sample.groups))
                        self.assertEqual({200}, set(sample.groups[200].tasks))
                    finally:
                        sample.close()
                    self.assertEqual(before, len(os.listdir("/proc/self/fd")))
                peaks.append(peak)
                shutil.rmtree(self.root / "300")
            self.assertEqual(peaks[0], peaks[1])
            self.assertLessEqual(max(peaks), before + 10)  # Root/task scandir each owns one additional FD.
        self.descriptor_child(collect)

    def test_many_siblings_stop_resume_observation_fits_low_descriptor_limit(self):
        process = self.group(300, tuple(range(300, 428)), patch="1")
        def observe():
            before = len(os.listdir("/proc/self/fd"))
            fd = os.open(process, os.O_RDONLY | os.O_DIRECTORY)
            group = cli.TaskGroup(300, fd, cli.proc_stat(fd))
            try:
                with mock.patch.object(group, "exited", return_value=False):
                    self.assertEqual(128, len(group.thread_observation()))
                    self.assertTrue(group.resumed())
                    self.group(300, tuple(range(300, 428)), state="T", patch="1")
                    self.assertTrue(group.stopped())
                    self.assertFalse(group.resumed())
                    self.group(300, (427,), patch="1")
                    self.assertFalse(group.stopped())
                    self.assertFalse(group.resumed())
            finally:
                group.close()
            self.assertEqual(before, len(os.listdir("/proc/self/fd")))
        self.descriptor_child(observe)

    def test_discovery_reads_noncandidates_once_and_refuses_live_bad_fields(self):
        import shutil
        for change in ("membership", "malformed", "permission", "live-field"):
            with self.subTest(change=change):
                shutil.rmtree(self.root / "200", ignore_errors=True)
                process = self.group()
                task = process / "task/201"
                (task / "patch_state").write_text("1\n")
                if change == "membership":
                    (task / "status").write_text((task / "status").read_text().replace("Tgid:\t200", "Tgid:\t999"))
                elif change == "malformed": (task / "stat").write_text("malformed\n")
                elif change == "live-field": (task / "stat").unlink()
                original = cli.os.open
                opened = []
                def opening(path, flags, *args, **kwargs):
                    if str(path) == "201" and flags & os.O_DIRECTORY:
                        opened.append(path)
                        if change == "permission": raise PermissionError(13, "fixture initial open")
                    return original(path, flags, *args, **kwargs)
                before = len(os.listdir("/proc/self/fd"))
                with mock.patch.object(cli.os, "open", side_effect=opening):
                    sample = self.sample()
                self.assertEqual(1, len(opened))
                self.assertFalse(sample.complete, sample.errors)
                self.assertIn(200, sample.ineligible)
                sample.close()
                self.assertEqual(before, len(os.listdir("/proc/self/fd")))

    def churn_after_patch_state(self, replacement=False, pending=False):
        import shutil
        self.group(patch="0")
        tid = 200 if pending else 201
        if not pending:
            (self.root / "200/task/201/patch_state").write_text("1\n")
        real_read = cli.proc_read
        changed = False
        def reading(fd, field, *args, **kwargs):
            nonlocal changed
            value = real_read(fd, field, *args, **kwargs)
            if not changed and field == "patch_state" and os.readlink(f"/proc/self/fd/{fd}").endswith(f"/task/{tid}"):
                changed = True
                shutil.rmtree(self.root / f"200/task/{tid}")
                if replacement:
                    self.group(200, (tid,), patch="1", start=999)
                    (self.root / "200/stat").write_text(stat_text(200))
            return value
        with mock.patch.object(cli, "proc_read", side_effect=reading):
            return self.sample()

    def test_proven_nonblocking_sibling_exit_may_be_skipped(self):
        sample = self.churn_after_patch_state()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual({200}, set(sample.groups[200].tasks))

    def test_exited_potential_blocker_is_dropped_before_retention(self):
        sample = self.churn_after_patch_state(pending=True)
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual(1, sample.skipped["threads"])

    def test_disappeared_noncandidate_replacement_is_a_distinct_later_observation(self):
        sample = self.churn_after_patch_state(replacement=True)
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual(1, sample.skipped["threads"])

    def test_exited_retained_blocker_is_dropped_from_discovery(self):
        import shutil
        self.group()
        (self.root / "200/task/201/patch_state").write_text("1\n")
        real_read = cli.proc_read
        changed = False
        def reading(fd, field, *args, **kwargs):
            nonlocal changed
            value = real_read(fd, field, *args, **kwargs)
            if not changed and field == "patch_state" and os.readlink(f"/proc/self/fd/{fd}").endswith('/task/201'):
                changed = True
                shutil.rmtree(self.root / "200/task/200")
            return value
        with mock.patch.object(cli, "proc_read", side_effect=reading):
            sample = self.sample()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual({}, sample.groups)
        self.assertEqual(1, sample.skipped["threads"])

    def test_permission_error_on_noncandidate_is_still_incomplete(self):
        self.group(patch="1")
        real_read = cli.proc_read
        def reading(fd, field, *args, **kwargs):
            if field == "status":
                raise PermissionError(13, "fixture denied")
            return real_read(fd, field, *args, **kwargs)
        with mock.patch.object(cli, "proc_read", side_effect=reading):
            self.assertFalse(self.sample().complete)

    def test_fresh_samples_spacing_dedup_and_early_completion(self):
        self.group()
        self.group(300, (300,))
        def complete(**_):
            self.batch.value = (1, 0, 0)
        result, calls, checks = self.assisted(complete)
        self.assertTrue(result)
        self.assertEqual(15, self.now)
        self.assertEqual(1, calls)
        self.assertEqual(1, checks)

    def test_no_signals_on_normal_completion_empty_or_incomplete_samples(self):
        self.batch.value = (1, 0, 0)
        self.assertEqual((True, 0, 0), self.assisted())
        self.batch.value = (1, 1, 0)
        def finish(seconds):
            self.advance(seconds)
            if self.now >= 15:
                self.batch.value = (1, 0, 0)
        self.manager.sleep = finish
        self.assertEqual((True, 0, 0), self.assisted())
        self.batch.value = (1, 1, 0)
        self.manager.consent_granted = False
        self.manager.sleep = self.advance
        self.group()
        (self.root / "200/task/201/patch_state").unlink()
        sample = self.sample()
        self.assertFalse(sample.complete)

    def test_new_reused_nonpersistent_threads_are_not_actioned_in_first_round(self):
        self.group()
        def reuse(seconds):
            self.advance(seconds)
            if self.now == 1:
                (self.root / "200/stat").write_text(stat_text(200, 999))
                self.group(300, (300,))
            if self.now >= 16:
                self.batch.value = (1, 0, 0)
        self.manager.sleep = reuse
        self.assertEqual((True, 0, 0), self.assisted())

    def test_critical_stopped_traced_ptraced_kernel_groups_refuse(self):
        for pid, state, tracer, flags in ((1, "S", 0, 0), (200, "T", 0, 0), (200, "t", 0, 0), (200, "S", 2, 0), (200, "S", 0, 0x200000)):
            with self.subTest(pid=pid, state=state, tracer=tracer, flags=flags):
                path = self.group(pid, (pid,), state, tracer, flags)
                fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
                group = cli.TaskGroup(pid, fd, cli.proc_stat(fd))
                try:
                    if pid == 1:
                        self.assertTrue(self.manager.protected(group))
                    else:
                        with self.assertRaises(cli.Refusal):
                            group.siblings(admission=True)
                finally:
                    group.close()
                import shutil
                shutil.rmtree(path)

    def test_consent_exact_yes_no_eof_slow_prompt_and_no_tty(self):
        self.manager.approved = False
        with mock.patch.object(sys, "stdin", io.StringIO("yes\n")):
            self.assertFalse(self.manager.consent(self.batch, 1))
        for value, expected in (("y\n", True), ("YES\n", True), ("no\n", False), ("", False)):
            stream = io.StringIO(value)
            stream.isatty = lambda: True
            with mock.patch.object(sys, "stdin", stream), mock.patch.object(cli.select, "select", return_value=([stream], [], [])):
                self.assertEqual(expected, self.manager.consent(self.batch, 1))
        stream = io.StringIO("yes\n")
        stream.isatty = lambda: True
        waits = 0
        def delayed(*_):
            nonlocal waits
            waits += 1
            self.advance(40)
            return ([stream], [], []) if waits == 4 else ([], [], [])
        with mock.patch.object(sys, "stdin", stream), mock.patch.object(cli.select, "select", side_effect=delayed):
            self.assertTrue(self.manager.consent(self.batch, 1))
        self.assertGreater(self.now, 60)
        self.manager.approved = True
        self.assertTrue(self.manager.consent(self.batch, 1))

    def test_real_pty_prompt_flushes_before_same_line_answer(self):
        import errno
        import threading

        self.manager.approved = False
        prompt = b"live-patches: Pause and resume blockers until the transition completes? [y/N]: "
        master, slave = os.openpty()
        stdin = os.fdopen(os.dup(slave), "r", buffering=1)
        stderr = os.fdopen(slave, "w", buffering=1)
        transcript = bytearray()
        prompt_seen = False

        def administrator():
            nonlocal prompt_seen
            deadline = time.monotonic() + 2
            answered = False
            while time.monotonic() < deadline:
                if not cli.select.select([master], [], [], 0.1)[0]:
                    continue
                try:
                    chunk = os.read(master, 4096)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                transcript.extend(chunk)
                if not answered and prompt in transcript:
                    prompt_seen = True
                    os.write(master, b"yes\n")
                    answered = True
                if answered and prompt + b"yes\r\n" in transcript:
                    return
            if not answered:
                os.write(master, b"no\n")

        reader = threading.Thread(target=administrator)
        reader.start()
        try:
            with mock.patch.object(sys, "stdin", stdin), contextlib.redirect_stderr(stderr):
                approved = self.manager.consent(self.batch, 1)
            reader.join(timeout=3)
            self.assertFalse(reader.is_alive())
        finally:
            stdin.close()
            stderr.close()
            os.close(master)

        self.assertTrue(prompt_seen)
        self.assertTrue(approved)
        self.assertIn((prompt + b"yes\r\n").decode(), transcript.decode())

    def test_real_pty_convergence_finishes_prompt_before_progress(self):
        import errno
        import re
        import threading

        self.manager.approved = False
        prompt = b"live-patches: Pause and resume blockers until the transition completes? [y/N]: "
        master, slave = os.openpty()
        stdin = os.fdopen(os.dup(slave), "r", buffering=1)
        stderr = os.fdopen(slave, "w", buffering=1)
        transcript = bytearray()
        prompt_seen = False

        def converge_without_answer():
            nonlocal prompt_seen
            deadline = time.monotonic() + 3
            converged = False
            while time.monotonic() < deadline:
                if not cli.select.select([master], [], [], 0.1)[0]:
                    continue
                try:
                    chunk = os.read(master, 4096)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not chunk:
                    break
                transcript.extend(chunk)
                if not converged and prompt in transcript:
                    prompt_seen = True
                    self.batch.value = (1, 0, 0)
                    converged = True
                if converged and b"transition completed" in transcript:
                    return

        reader = threading.Thread(target=converge_without_answer)
        reader.start()
        try:
            with mock.patch.object(sys, "stdin", stdin), contextlib.redirect_stderr(stderr):
                approved = self.manager.consent(self.batch, 1)
                self.manager.progress("transition completed")
            reader.join(timeout=4)
            self.assertFalse(reader.is_alive())
        finally:
            stdin.close()
            stderr.close()
            os.close(master)

        plain = re.sub(r"\x1b\[[0-9;]*m", "", transcript.decode()).replace("\r\n", "\n")
        self.assertTrue(prompt_seen)
        self.assertFalse(approved)
        self.assertEqual(1, plain.count(prompt.decode()))
        self.assertIn(prompt.decode() + "\nlive-patches: transition completed\n", plain)

    def test_assisted_success_event_precedes_metadata_and_operation_end(self):
        batch = FakeBatch()
        batch.data = batch.data | {"variants": [{"name": batch.name}]}
        batch.manager = self.manager
        batch.wait_window = lambda _target: False
        batch.report = lambda: None
        self.manager.events = cli.LifecycleEvents("load", 1, self.manager.clock)
        self.manager.current_target = 1

        def assist(_batch, _target):
            batch.value = (1, 0, 0)
            return True

        self.manager.assist = mock.Mock(side_effect=assist)
        self.manager.diagnose = mock.Mock()
        sending = mock.Mock()
        with mock.patch.object(cli.syslog, "openlog"), mock.patch.object(cli.syslog, "syslog", sending):
            def load():
                batch.manager.admitted(batch, "load", 1)
                cli.Batch.wait(batch, 1)
                batch.manager.event("metadata_action", "marker", "succeeded", batch=batch, mutation="publish")
                batch.manager.event("metadata_action", "receipt", "succeeded", batch=batch, mutation="clear")
            batch.load = load
            self.manager.perform(batch, "load")

        events = [json.loads(call.args[1]) for call in sending.call_args_list]
        self.assertEqual([
            "operation_start",
            "convergence_end",
            "metadata_action",
            "metadata_action",
            "operation_end",
        ], [event["event"] for event in events])
        convergence = [event for event in events if event["event"] == "convergence_end"]
        self.assertEqual(1, len(convergence))
        self.assertEqual(
            (1, "succeeded", "forward", batch.ordinal, batch.name, "assistance"),
            tuple(convergence[0][key] for key in (
                "schema_version", "result", "direction", "ordinal", "module", "reason"
            )),
        )
        self.assertEqual(1, len({event["invocation_id"] for event in events}))
        self.manager.assist.assert_called_once_with(batch, 1)
        self.manager.diagnose.assert_not_called()

        self.manager.event = mock.Mock()
        batch.wait_window = lambda _target: True
        cli.Batch.wait(batch, 1)
        self.manager.event.assert_not_called()

    def test_delayed_approval_discards_overview_and_refreshes_new_processes(self):
        import shutil
        self.group()
        def approve(*_):
            shutil.rmtree(self.root / "200")
            self.group(300, (300,))
            self.advance(120)
            return True
        self.manager.consent = approve
        actions = []
        def complete(guard, **_):
            actions.append(guard.group.pid)
            self.batch.value = (1, 0, 0)
        with mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate"), mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=complete):
            self.assertTrue(self.manager.assist(self.batch, 1))
        self.assertEqual([300], actions)
        self.assertEqual(135, self.now)

    def test_verified_tid_open_exit_and_final_noncandidate_subtraction(self):
        import shutil
        self.group()
        (self.root / "200/task/201/patch_state").write_text("1\n")
        real_open = cli.os.open
        def opening(path, flags, *args, **kwargs):
            if str(path) == "201" and flags & os.O_DIRECTORY:
                shutil.rmtree(self.root / "200/task/201")
            return real_open(path, flags, *args, **kwargs)
        before = len(os.listdir("/proc/self/fd"))
        with mock.patch.object(cli.os, "open", side_effect=opening):
            sample = self.sample()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual({"processes": 0, "threads": 1}, sample.model()["skippedExits"])
        sample.close()
        self.assertEqual(before, len(os.listdir("/proc/self/fd")))
        self.group(200, (201,), patch="1")
        real_list = cli.proc_names
        def listing(fd):
            if isinstance(fd, int) and os.readlink(f"/proc/self/fd/{fd}").endswith("200/task"):
                listing.count += 1
                if listing.count == 2:
                    shutil.rmtree(self.root / "200/task/201")
            return real_list(fd)
        listing.count = 0
        with mock.patch.object(cli, "proc_names", side_effect=listing):
            sample = self.sample()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual(0, sample.skipped["threads"])
        self.assertEqual({200}, set(sample.groups[200].tasks))

    def test_held_process_exit_is_benign_but_live_missing_fields_are_not(self):
        import shutil
        self.group(300, (300,), patch="1")
        real_stat = cli.proc_stat
        def reading(fd):
            if os.readlink(f"/proc/self/fd/{fd}").endswith("/300"):
                shutil.rmtree(self.root / "300")
            return real_stat(fd)
        with mock.patch.object(cli, "proc_stat", side_effect=reading):
            sample = self.sample()
        self.assertTrue(sample.complete, sample.errors)
        self.assertEqual(1, sample.skipped["processes"])
        for field in ("patch_state", "stat", "status"):
            with self.subTest(field=field):
                path = self.group(300, (300,), patch="1") / "task/300" / field
                path.unlink()
                self.assertFalse(self.sample().complete)
                shutil.rmtree(self.root / "300")

    def test_discovery_does_not_repeat_a_census_to_chase_births(self):
        import shutil
        for reappears in (False, True):
            with self.subTest(reappears=reappears):
                shutil.rmtree(self.root / "200", ignore_errors=True)
                self.group()
                (self.root / "200/task/201/patch_state").write_text("1\n")
                real_list = cli.proc_names
                def listing(fd):
                    if isinstance(fd, int) and os.readlink(f"/proc/self/fd/{fd}").endswith("200/task"):
                        listing.count += 1
                        if listing.count == 2:
                            self.group(200, (201 if reappears else 202,), patch="1", start=999)
                    return real_list(fd)
                listing.count = 0
                real_open = cli.os.open
                def opening(path, flags, *args, **kwargs):
                    if reappears and str(path) == "201" and flags & os.O_DIRECTORY:
                        shutil.rmtree(self.root / "200/task/201")
                    return real_open(path, flags, *args, **kwargs)
                with mock.patch.object(cli, "proc_names", side_effect=listing), mock.patch.object(cli.os, "open", side_effect=opening):
                    self.assertTrue(self.sample().complete)

    def test_json_bound_removes_whole_records_and_preserves_valid_document(self):
        self.group()
        sample = self.sample()
        for task in sample.groups[200].tasks.values():
            task["stack"] = ["\x01" * 16384] * 32
        sample.bound()
        data = json.loads(json.dumps(sample.model()))
        self.assertFalse(data["complete"])
        self.assertTrue(data["truncated"])
        self.assertLessEqual(len(json.dumps(data).encode()), 65536)
        self.assertNotIn("fd", json.dumps(data))

    def test_phase_progress_is_tty_only_stderr_and_not_clock_driven(self):
        import errno
        def run(step):
            master, slave = os.openpty()
            output = io.StringIO()
            try:
                with os.fdopen(slave, "w", buffering=1) as terminal, contextlib.redirect_stderr(terminal), contextlib.redirect_stdout(output):
                    self.manager.progress("admission fixture")
                    self.manager.sleep = lambda seconds: self.advance(seconds * step)
                    self.manager.space_samples(self.batch, 1)
                    sample = self.manager.snapshot(self.batch, 1, "sample 2")
                    sample.close()
                    self.advance(1000)  # Clock changes alone produce no output.
                chunks = []
                while True:
                    try:
                        chunks.append(os.read(master, 8192))
                        if not chunks[-1]:
                            break
                    except OSError as error:
                        if error.errno == errno.EIO:
                            break
                        raise
                return b"".join(chunks).decode().replace("\r\n", "\n"), output.getvalue()
            finally:
                os.close(master)
        fast, stdout = run(20)
        self.now = 0
        slow, other_stdout = run(1)
        self.assertEqual(fast, slow)
        self.assertEqual("", stdout + other_stdout)
        self.assertEqual(4, len(fast.splitlines()))
        self.assertIn("waiting 15 seconds before blocker sample 2", fast)
        self.assertNotIn("\x1b", fast)
        redirected = io.StringIO()
        with contextlib.redirect_stderr(redirected):
            self.manager.progress("must be omitted")
            self.manager.approved = True
            self.assertTrue(self.manager.consent(self.batch, 1))
        self.assertNotIn("must be omitted", redirected.getvalue())
        self.assertIn("--yes approves", redirected.getvalue())

    def test_interrupt_in_sampling_or_prompt_starts_no_action(self):
        self.group()
        previous = signal.signal(signal.SIGINT, lambda signum, _: (_ for _ in ()).throw(cli.OperationInterrupted(signum)))
        try:
            for phase in ("sampling", "prompt"):
                self.manager.consent_granted = False
                def interrupt(*_):
                    os.kill(os.getpid(), signal.SIGINT)
                with mock.patch.object(cli.PauseGuardian, "pause") as pause:
                    if phase == "sampling":
                        with mock.patch.object(self.manager, "snapshot", side_effect=interrupt), self.assertRaises(cli.OperationInterrupted):
                            self.manager.assist(self.batch, 1)
                    else:
                        with mock.patch.object(self.manager, "consent", side_effect=interrupt), self.assertRaises(cli.OperationInterrupted):
                            self.manager.assist(self.batch, 1)
                    pause.assert_not_called()
        finally:
            signal.signal(signal.SIGINT, previous)

    def test_benign_churn_is_complete_in_overview_and_both_fresh_samples(self):
        import shutil
        self.group()
        original_collect, original_open = cli.collect_tasks, cli.os.open
        counts = []
        def collecting(*args):
            self.group(300, (300,), patch="1")
            sample = original_collect(*args)
            counts.append((sample.complete, sample.skipped["processes"]))
            return sample
        def opening(path, flags, *args, **kwargs):
            if str(path) == "300" and flags & os.O_DIRECTORY:
                shutil.rmtree(self.root / "300")
            return original_open(path, flags, *args, **kwargs)
        def done(**_):
            self.batch.value = (1, 0, 0)
        with mock.patch.object(cli, "collect_tasks", side_effect=collecting), mock.patch.object(cli.os, "open", side_effect=opening):
            self.assertEqual(True, self.assisted(done)[0])
        self.assertEqual([(True, 1)], counts)  # Only the consent preview is a diagnostic census.

    def test_inventory_enumeration_error_emits_partial_schema_instead_of_escaping(self):
        for key in ("livepatchRoot", "sysModuleRoot", "appliedDir", "modulesRoot"):
            path = self.root / key
            path.mkdir()
            self.manager.runtime[key] = str(path)
        original = Path.iterdir
        def enumerate_path(path):
            if str(path) == self.manager.runtime["livepatchRoot"]:
                raise PermissionError(13, "fixture denied")
            return original(path)
        output = io.StringIO()
        with contextlib.redirect_stdout(output), mock.patch.object(Path, "iterdir", enumerate_path):
            self.assertEqual(1, self.manager.inventory(True))
        data = json.loads(output.getvalue())
        self.assertEqual([1, "status", False], [data[key] for key in ("schemaVersion", "kind", "complete")])
        self.assertEqual(3, len(data["modules"]))
        self.assertTrue(any("fixture denied" in error for error in data["errors"]))

    def test_unattempted_final_observation_is_null_and_before_survives_boot_failure(self):
        self.group()
        with mock.patch.object(self.manager, "boot_id", side_effect=cli.Refusal("fixture boot unreadable", True)):
            sample = self.sample()
        self.assertFalse(sample.complete)
        self.assertEqual(self.batch.value, tuple(sample.model()["before"][k] for k in ("enabled", "transition", "replace")))
        self.assertIsNone(sample.model()["after"])

    def test_later_inventory_row_io_failure_retains_first_row(self):
        output = io.StringIO()
        original = self.manager.batch
        def batch(ordinal):
            if ordinal == 2:
                raise PermissionError(13, "fixture later row")
            return original(ordinal)
        with mock.patch.object(self.manager, "batch", side_effect=batch), contextlib.redirect_stdout(output):
            self.assertEqual(1, self.manager.inventory(True))
        data = json.loads(output.getvalue())
        self.assertEqual([1, 3], [row["ordinal"] for row in data["modules"]])
        self.assertIsNone(data["expectedRelease"])
        self.assertTrue(any("ordinal 2" in error for error in data["errors"]))

    def test_complete_resume_predicate_rejects_mixed_traced_empty_and_racing_threads(self):
        import shutil
        process = self.group()
        fd = os.open(process, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        group = cli.TaskGroup(200, fd, cli.proc_stat(fd))
        self.addCleanup(group.close)
        with mock.patch.object(group, "exited", return_value=False):
            self.assertTrue(group.resumed())
            with self.assertRaises(cli.Refusal): group.resumed(deadline=0)
            for state in ("T", "t"):
                self.group(200, (201,), state=state)
                self.assertFalse(group.resumed())
            self.group(200, (201,), tracer=42)
            self.assertFalse(group.resumed())
            self.group(200, (201,))
            path = process / "task/201/status"
            path.write_text("malformed\n")
            with self.assertRaises(cli.Refusal): group.resumed()
            self.group(200, (201,))
            (process / "task/201/stat").unlink()
            with self.assertRaises(OSError): group.resumed()
            self.group(200, (201,))
            original = cli.proc_stat
            def replaced(directory):
                value = original(directory)
                if value["pid"] == 201:
                    replaced.calls += 1
                    if replaced.calls == 2: value["start"] += 1
                return value
            replaced.calls = 0
            with mock.patch.object(cli, "proc_stat", side_effect=replaced), self.assertRaises(cli.Refusal): group.resumed()
            with mock.patch.object(cli, "proc_status", side_effect=PermissionError("denied sibling")), self.assertRaises(PermissionError):
                group.resumed()
            original_list = cli.proc_names
            def membership(directory):
                membership.calls += 1
                yield from original_list(directory)
                if membership.calls == 2:
                    yield "999"
            membership.calls = 0
            with mock.patch.object(cli, "proc_names", side_effect=membership):
                self.assertTrue(group.resumed())  # A transient birth/exit is covered by its own open attempt.
            shutil.rmtree(process / "task")
            (process / "task").mkdir()
            with self.assertRaises(cli.Refusal): group.resumed()
        with mock.patch.object(group, "exited", return_value=True):
            self.assertTrue(group.resumed())  # Exit proof bypasses no numeric lookup.

    def test_before_after_records_are_independent_on_failures_and_changed_final_state(self):
        self.group()
        before = self.manager.global_state(self.batch)
        with mock.patch.object(self.manager, "global_state", side_effect=[before, PermissionError("final read")]):
            sample = self.sample()
        self.assertFalse(sample.complete)
        self.assertIsNone(sample.model()["after"])
        self.assertEqual(1, len(sample.model()["processes"]))
        changed = (self.batch.name, 1, 0, 0, "6.12.113.1")
        with mock.patch.object(self.manager, "global_state", side_effect=[before, changed]):
            sample = self.sample()
        self.assertFalse(sample.complete)
        self.assertEqual(0, sample.model()["after"]["transition"])
        with mock.patch.object(cli.os, "open", side_effect=PermissionError("proc root")):
            sample = self.sample()
        self.assertIsNotNone(sample.model()["before"])
        self.assertIsNotNone(sample.model()["after"])
        self.assertFalse(sample.root_valid)
        self.assertFalse(sample.complete)

    def test_partial_json_unknown_marker_and_uname_io_boundaries(self):
        for key in ("livepatchRoot", "sysModuleRoot", "appliedDir", "modulesRoot"):
            path = self.root / key
            path.mkdir()
            self.manager.runtime[key] = str(path)
        unknown = Path(self.manager.runtime["livepatchRoot"]) / "unknown"
        unknown.mkdir()
        marker = Path(self.manager.runtime["appliedDir"]) / "other.applied-at"
        marker.write_text("fixture")
        module = Path(self.manager.runtime["sysModuleRoot"]) / "other"
        module.mkdir()
        original = Path.is_dir
        for failed in (unknown, module):
            output = io.StringIO()
            def is_dir(path):
                if path == failed: raise PermissionError("fixture row IO")
                return original(path)
            original_boolean = self.manager.boolean
            def boolean(path):
                if failed == unknown and path.parent == unknown: raise PermissionError("fixture row IO")
                return original_boolean(path)
            with mock.patch.object(Path, "is_dir", is_dir), mock.patch.object(self.manager, "boolean", side_effect=boolean), contextlib.redirect_stdout(output):
                self.assertEqual(1, self.manager.inventory(True))
            data = json.loads(output.getvalue())
            self.assertFalse(data["complete"])
            self.assertIsNone(data["expectedRelease"])
            self.assertEqual([1, 2, 3], [row["ordinal"] for row in data["modules"] if row["configured"]])
            self.assertTrue(any("inventory collection" in error for error in data["errors"]))
        output = io.StringIO()
        with mock.patch.object(self.manager, "uname", side_effect=PermissionError("uname IO")), contextlib.redirect_stdout(output):
            self.assertEqual(1, self.manager.inventory(True))
        self.assertIsNone(json.loads(output.getvalue())["currentRelease"])

    def test_blockers_json_preserves_before_on_boot_failure_and_reads_after_separately(self):
        self.group()
        self.batch.patch = self.root / "patch"
        self.batch.patch.mkdir()
        output = io.StringIO()
        with mock.patch.object(self.manager, "batch", return_value=self.batch), \
             mock.patch.object(self.manager, "boot_id", side_effect=cli.Refusal("boot read", True)), contextlib.redirect_stdout(output):
            self.assertEqual(2, self.manager.blockers(1, True))
        data = json.loads(output.getvalue())
        self.assertEqual(1, data["before"]["transition"])
        self.assertIsNone(data["after"])
        self.batch.value = (1, 0, 0)
        output = io.StringIO()
        before = self.manager.global_state(self.batch)
        with mock.patch.object(self.manager, "batch", return_value=self.batch), \
             mock.patch.object(self.manager, "global_state", side_effect=[before, before]) as states, \
             mock.patch.object(cli, "collect_tasks", side_effect=AssertionError("no proc scan allowed")), contextlib.redirect_stdout(output):
            self.assertEqual(0, self.manager.blockers(1, True))
        data = json.loads(output.getvalue())
        self.assertEqual(2, states.call_count)
        self.assertEqual(data["before"], data["after"])
        self.assertFalse(data["transitioning"])
        self.assertEqual([], data["processes"])

    def test_no_transition_after_read_reports_a_new_observed_transition(self):
        self.batch.patch = self.root / "absent-patch"
        output = io.StringIO()
        original = cli.present
        calls = 0
        def presence(path):
            nonlocal calls
            if path == self.batch.patch:
                calls += 1
                return calls > 1
            return original(path)
        with mock.patch.object(self.manager, "batch", return_value=self.batch), \
             mock.patch.object(cli, "present", side_effect=presence), contextlib.redirect_stdout(output):
            self.assertEqual(2, self.manager.blockers(1, True))
        data = json.loads(output.getvalue())
        self.assertEqual(0, data["before"]["transition"])
        self.assertEqual(1, data["after"]["transition"])
        self.assertFalse(data["complete"])

    def test_action_failure_stops_even_when_kernel_converges(self):
        self.group()
        def failed(**_):
            self.batch.value = (1, 0, 0)
            raise cli.Refusal("fixture guardian failure")
        with self.assertRaises(cli.TaskActionFailure):
            self.assisted(failed)

    def test_late_completion_at_final_wait_boundary_skips_more_actions(self):
        batch = object.__new__(cli.Batch)
        batch.manager = mock.Mock()
        batch.report = mock.Mock()
        batch.wait_window = mock.Mock(return_value=False)
        batch.converged = mock.Mock(return_value=True)
        batch.manager.assist.return_value = False
        batch.wait(1)
        batch.manager.diagnose.assert_not_called()
        batch.manager.assist.assert_called_once_with(batch, 1)

    def test_five_fresh_rounds_repeat_persistent_and_include_new_identities(self):
        self.group()
        actions = []
        def action(guard, **_):
            actions.append((guard.group.pid, self.now))
            if len(actions) == 1:
                self.group(300, (300,))
            if self.now >= 75:
                self.batch.value = (1, 0, 0)
        output = io.StringIO()
        with mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate"), mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=action), \
             contextlib.redirect_stderr(output):
            self.assertTrue(self.manager.assist(self.batch, 1))
        self.assertEqual([15, 30, 45, 60, 75], [when for pid, when in actions if pid == 200])
        self.assertEqual([30, 45, 60], [when for pid, when in actions if pid == 300])
        self.assertIn("assistance round 5", output.getvalue())
        self.assertIn("assistance round 5: process tgid=200", output.getvalue())

    def progress_fixture(self, *, tty=True, rescan=False, interrupted=False, environment=None, audit_error=False):
        """A real terminal with private proc data and no signals or native manager."""
        import errno
        import threading
        self.group()
        self.manager.approved = False
        stdin = io.StringIO("yes\n")
        stdin.isatty = lambda: True
        output, chunks, actions = io.StringIO(), [], []
        master, slave = os.openpty() if tty else (None, None)
        stream = os.fdopen(slave, "w", buffering=1) if tty else output
        def drain():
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
        reader = threading.Thread(target=drain) if tty else None
        if reader:
            reader.start()
        def action(guard, **_):
            actions.append(guard.group.pid)
            guard.cleanup("OK", True)
            if interrupted:
                raise cli.OperationInterrupted(signal.SIGINT)
            if len(actions) == 1:
                self.group(300, (300,))
            if len(actions) == 3:
                self.batch.value = (1, 0, 0)
            return "stop-issued=true stop-acknowledged=true CONT/exit confirmed"
        collect = cli.TaskWalk.page
        collected = 0
        def collecting(*args):
            nonlocal collected
            sample = collect(*args)
            collected += 1
            if rescan and collected == 2:
                self.batch.value = (1, 0, 0)
            return sample
        try:
            with mock.patch.dict(os.environ, environment or {"TERM": "xterm", "NO_COLOR": ""}, clear=True), \
                 mock.patch.object(sys, "stdin", stdin), mock.patch.object(cli.select, "select", return_value=([stdin], [], [])), \
                 mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
                 mock.patch.object(cli.TaskGroup, "revalidate"), mock.patch.object(cli.TaskWalk, "page", autospec=True, side_effect=collecting), \
                 mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=action), \
                 mock.patch.object(cli.syslog, "openlog"), \
                 mock.patch.object(cli.syslog, "syslog", side_effect=OSError("unavailable") if audit_error else None) as audit, \
                 contextlib.redirect_stderr(stream):
                self.manager.events = cli.LifecycleEvents("load", None, self.manager.clock)
                if interrupted:
                    with self.assertRaises(cli.OperationInterrupted):
                        self.manager.assist(self.batch, 1)
                else:
                    self.assertTrue(self.manager.assist(self.batch, 1))
                messages = [json.loads(call.args[1]) for call in audit.call_args_list]
        finally:
            if tty:
                stream.close()
                reader.join(timeout=3)
                self.assertFalse(reader.is_alive())
                os.close(master)
        return (b"".join(chunks).decode().replace("\r\n", "\n") if tty else output.getvalue()), messages, actions

    def test_real_tty_progress_reports_overview_once_and_each_process_result(self):
        text, audit, actions = self.progress_fixture()
        self.assertEqual([200, 200, 300], actions)
        self.assertEqual(1, text.count("Before scan"))
        self.assertEqual(1, text.count("Pause and resume blockers until the transition completes? [y/N]"))
        self.assertIn("1 blocking process shown in this preview; further blockers may exist. Approval also covers blockers found in later batches.\n"
                      "live-patches: Pausing processes can affect application timeouts and leases.\n", text)
        self.assertIn("Round 1: 1 process in this batch (maximum 64)", text)
        self.assertIn("Round 2: 2 processes in this batch (maximum 64)", text)
        self.assertEqual(3, text.count(": pausing "))
        self.assertEqual(3, text.count(": resumed "))
        self.assertRegex(text, r"process 2/2: pausing .*\(TGID 300\), blocking TID 300")
        self.assertIn("transition pending; rescanning", text)
        self.assertTrue(text.rstrip().endswith("transition completed"))
        for removed in ("Discovery is a changing snapshot", "proposed pause:", "action-outcome=", "monotonic=", "\x1b"):
            self.assertNotIn(removed, text)
        pauses = [event for event in audit if event["event"] == "pause_action"]
        self.assertEqual(["started", "succeeded"] * 3, [event["result"] for event in pauses])
        self.assertEqual([200, 200, 200, 200, 300, 300], [event["tgid"] for event in pauses])
        self.assertEqual([1] * 6, [event["repeat"] for event in pauses])
        self.assertEqual(1, len({event["invocation_id"] for event in audit}))
        command = cli.escaped("fixture\\nname")
        self.assertEqual([
            "live-patches: Round 1: 1 process in this batch (maximum 64)",
            f"live-patches: process 1/1: pausing {command} (TGID 200), blocking TID 200",
            f"live-patches: process 1/1: resumed {command} (TGID 200)",
            "live-patches: transition pending; rescanning",
            "live-patches: Round 2: 2 processes in this batch (maximum 64)",
            f"live-patches: process 1/2: pausing {command} (TGID 200), blocking TID 200",
            f"live-patches: process 1/2: resumed {command} (TGID 200)",
            f"live-patches: process 2/2: pausing {command} (TGID 300), blocking TID 300",
            f"live-patches: process 2/2: resumed {command} (TGID 300)",
            "live-patches: transition completed",
        ], [line for line in text.splitlines() if line.startswith("live-patches: Round ")
            or ": pausing " in line or ": resumed " in line or line.startswith("live-patches: transition ")])

    def test_tty_completion_during_rescan_is_explicit(self):
        text, _, actions = self.progress_fixture(rescan=True)
        self.assertEqual([200], actions)
        self.assertEqual(1, text.count("Before scan"))
        self.assertNotIn("Round 2", text)
        self.assertTrue(text.rstrip().endswith("transition completed"))

    def test_tty_progress_color_keeps_the_same_plain_phase_output(self):
        import re
        text, _, _ = self.progress_fixture(environment={"TERM": "xterm"})
        self.assertIn("\x1b[32m", text)
        self.assertNotIn("proposed pause:", text)
        plain = re.sub(r"\x1b\[[0-9;]*m", "", text)
        self.assertIn("Round 1: 1 process in this batch (maximum 64)", plain)
        self.assertTrue(plain.rstrip().endswith("transition completed"))

    def test_tty_interruption_reports_confirmed_resume(self):
        text, audit, actions = self.progress_fixture(interrupted=True)
        self.assertEqual([200], actions)
        self.assertRegex(text, r"process 1/1: resumed .*TGID 200")
        self.assertTrue(any(event["event"] == "pause_action" and event["result"] == "succeeded"
                            and event["cleanup_confirmed"] for event in audit))
        self.assertNotIn("transition completed", text)

    def test_non_tty_keeps_low_level_audit_and_no_color(self):
        text, audit, actions = self.progress_fixture(tty=False)
        self.assertEqual([200, 200, 300], actions)
        self.assertEqual(3, sum(event["event"] == "pause_action" and event["result"] == "succeeded" for event in audit))
        self.assertEqual(3, text.count("proposed pause: utc="))
        self.assertEqual(3, text.count("process resumed or exited: utc="))
        self.assertEqual(3, text.count("action-outcome="))
        self.assertNotIn("Round 1:", text)
        self.assertNotIn("\x1b", text)

    def test_syslog_failure_is_best_effort_and_uses_live_patches_tag(self):
        stream = io.StringIO()
        stream.isatty = lambda: True
        for failure in (OSError("unavailable"), ValueError("closed"), RuntimeError("delivery")):
            with self.subTest(failure=failure), contextlib.redirect_stderr(stream), \
                 mock.patch.object(cli.syslog, "openlog") as tag, \
                 mock.patch.object(cli.syslog, "syslog", side_effect=failure):
                self.manager.events = cli.LifecycleEvents("load", 1, self.manager.clock)
                self.manager.event("pause_action", "pause", "observed", cli.syslog.LOG_NOTICE)
                tag.assert_called_once_with(ident="live-patches", logoption=cli.syslog.LOG_PID, facility=cli.syslog.LOG_USER)
        self.assertEqual("", stream.getvalue())
        text, _, actions = self.progress_fixture(audit_error=True)
        self.assertEqual([200, 200, 300], actions)
        self.assertEqual(3, self.manager.confirmed_actions)
        self.assertEqual(3, text.count(": resumed "))
        self.assertTrue(text.rstrip().endswith("transition completed"))

    def test_tty_progress_phases_do_not_depend_on_sampling_speed(self):
        text, _, _ = self.progress_fixture()
        self.setUp()
        self.manager.sleep = lambda seconds: self.advance(seconds * 20)
        slow, _, _ = self.progress_fixture()
        self.assertEqual(text, slow)

    def test_direction_change_after_consent_refuses_before_action(self):
        self.group()
        def consent(*_):
            self.batch.value = (0, 1, 0)
            return True
        self.manager.consent = consent
        self.assertEqual((False, 0, 0), self.assisted())


class PagingTest(unittest.TestCase):
    setUp = TaskTest.setUp
    advance = TaskTest.advance
    group = TaskTest.group
    descriptor_child = TaskTest.descriptor_child

    def run_pages(self, count, size=64, target=1):
        self.manager.batch_size = size
        self.batch.value = (target, 1, 0)
        self.manager.consent_granted = True
        self.manager.consent_boot = self.manager.boot_id()
        for pid in range(200, 200 + count):
            self.group(pid, (pid, pid + 10000, pid + 20000), patch=str(1 - target))
        actions, batches = [], []
        original = cli.TaskWalk.page
        def page(walk, capacity):
            result = original(walk, capacity)
            if result.groups:
                batches.append(len(result.groups))
            return result
        def action(guard, **_):
            actions.append(guard.group.pid)
            self.assertEqual(1, len(guard.group.tasks))
            if len(actions) == count:
                self.batch.value = (target, 0, 0)
            return "CONT/exit confirmed"
        with mock.patch.object(cli.TaskWalk, "page", autospec=True, side_effect=page), \
             mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate"), \
             mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=action), \
             contextlib.redirect_stderr(io.StringIO()):
            self.assertTrue(self.manager.assist(self.batch, target))
        self.assertEqual(count, len(set(actions)))
        return batches, actions

    def test_150_multithreaded_processes_fill_selected_batches_in_both_directions(self):
        for target in (0, 1):
            with self.subTest(target=target):
                self.setUp()
                with mock.patch.object(cli, "DISCOVERY_QUANTUM", 2):
                    batches, _ = self.run_pages(150, target=target)
                self.assertEqual([64, 64, 22], batches)
                self.assertEqual(45, self.now)

    def test_custom_batch_size_counts_processes_not_threads(self):
        for size in (1, 32, 64, 128):
            with self.subTest(size=size):
                self.setUp()
                batches, _ = self.run_pages(65, size=size)
                self.assertEqual([size] * (65 // size) + ([65 % size] if 65 % size else []), batches)

    def test_action_traversal_is_independent_of_diagnostic_caps_and_output(self):
        with mock.patch.object(cli, "DISCOVERY_PROCESS_LIMIT", 1), \
             mock.patch.object(cli, "DISCOVERY_THREAD_LIMIT", 1), mock.patch.object(cli, "BLOCKER_LIMIT", 1), \
             mock.patch.object(cli.TaskSample, "bound", side_effect=AssertionError("no action output truncation")):
            self.run_pages(70)

    def test_root_iterator_survives_actions_and_persistent_first_page(self):
        batches, actions = self.run_pages(70, size=32)
        self.assertEqual([32, 32, 6], batches)
        self.assertEqual(70, len(actions))  # Nothing converges locally; no early group is revisited.

    def test_expired_witness_uses_remaining_thread_with_new_persistence_gap(self):
        self.group(200, (200, 201))
        self.manager.consent_granted = True
        self.manager.consent_boot = self.manager.boot_id()
        original = self.manager.space_samples
        gaps, actions = [], []
        def wait(batch, target):
            gaps.append(self.now)
            if len(gaps) == 1:
                (self.root / "200/task/200/patch_state").write_text("1\n")
            return original(batch, target)
        def action(guard, **_):
            actions.append((list(guard.group.tasks), self.now))
            self.batch.value = (1, 0, 0)
        with mock.patch.object(self.manager, "space_samples", side_effect=wait), \
             mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate"), \
             mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=action):
            self.assertTrue(self.manager.assist(self.batch, 1))
        self.assertEqual([([201], 30)], actions)
        self.assertEqual([0, 15], gaps)

    def test_capacity_raises_soft_limit_without_lowering_selected_size(self):
        self.manager.batch_size = 128
        with mock.patch.object(cli.resource, "getrlimit", return_value=(64, 2048)), \
             mock.patch.object(cli.resource, "setrlimit") as raising:
            self.manager.descriptor_capacity()
        selected = raising.call_args.args[1]
        self.assertGreaterEqual(selected[0], 4 * 128 + 32)
        self.assertEqual(2048, selected[1])
        self.assertEqual(128, self.manager.batch_size)
        for size in (64, 10 ** 100):
            self.manager.batch_size = size
            with mock.patch.object(cli.resource, "getrlimit", return_value=(64, 64)), \
                 mock.patch.object(cli.resource, "setrlimit") as raising:
                with self.assertRaisesRegex(cli.Refusal, "requires"):
                    self.manager.descriptor_capacity()
                raising.assert_not_called()

    def test_batch_one_reserves_the_full_preview_under_a_low_actual_soft_limit(self):
        for pid in range(200, 232):
            self.group(pid, (pid,))
        self.manager.batch_size = 1
        def assist():
            before = len(os.listdir("/proc/self/fd"))
            _, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
            resource.setrlimit(resource.RLIMIT_NOFILE, (before + 36, hard))
            previews = []
            original = self.manager.snapshot
            def snapshot(*args):
                sample = original(*args)
                previews.append((sample.complete, sample.truncated, len(sample.groups)))
                return sample
            def done(**_):
                self.batch.value = (1, 0, 0)
            with mock.patch.object(self.manager, "snapshot", side_effect=snapshot), \
                 mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
                 mock.patch.object(cli.TaskGroup, "revalidate"), \
                 mock.patch.object(cli.PauseGuardian, "pause", side_effect=done), \
                 contextlib.redirect_stderr(io.StringIO()):
                self.assertTrue(self.manager.assist(self.batch, 1))
            self.assertEqual([(True, False, 32)], previews)
            self.assertGreaterEqual(resource.getrlimit(resource.RLIMIT_NOFILE)[0], before + 96)
            self.assertEqual(1, self.manager.batch_size)
            self.assertEqual(before, len(os.listdir("/proc/self/fd")))
        self.descriptor_child(assist)

    def test_selection_rejects_controller_helpers_and_current_actor(self):
        self.group(200, (200,))
        group_fd = os.open(self.root / "200", os.O_RDONLY | os.O_DIRECTORY)
        group = cli.TaskGroup(200, group_fd, cli.proc_stat(group_fd))
        self.addCleanup(group.close)
        self.manager.controller = 200
        self.assertTrue(self.manager.protected(group))
        self.manager.controller = os.getpid()
        self.manager.owned_children[200] = group.start
        self.assertTrue(self.manager.protected(group))
        self.manager.owned_children[200] += 1
        self.assertFalse(self.manager.protected(group))
        with mock.patch.object(cli.os, "getpid", return_value=200):
            self.assertTrue(self.manager.protected(group))

    def test_page_descriptor_reservation_and_close_are_independent_of_host_size(self):
        for pid in range(200, 300):
            self.group(pid, (pid, pid + 10000))
        before = len(os.listdir("/proc/self/fd"))
        walk = cli.TaskWalk(self.manager, self.batch, 1)
        try:
            page = walk.page(64)
            try:
                self.assertEqual(64, len(page.groups))
                self.assertEqual(before + 4 * 64 + 2, len(os.listdir("/proc/self/fd")))
                self.assertTrue(all(group.pidfd is None for group in page.groups.values()))
            finally:
                page.close()
            self.assertEqual(before + 2, len(os.listdir("/proc/self/fd")))
        finally:
            walk.close()
        self.assertEqual(before, len(os.listdir("/proc/self/fd")))

    def test_local_refusal_advances_to_a_safe_later_group(self):
        for pid in (200, 300):
            self.group(pid, (pid,))
        self.manager.consent_granted = True
        self.manager.consent_boot = self.manager.boot_id()
        actions = []
        def admitted(group, *_):
            if group.pid == 200:
                raise cli.Refusal("local admission limit")
            return True
        def action(guard, **_):
            actions.append(guard.group.pid)
            self.batch.value = (1, 0, 0)
        with mock.patch.object(cli.TaskGroup, "bind"), mock.patch.object(cli.TaskGroup, "exited", return_value=False), \
             mock.patch.object(cli.TaskGroup, "revalidate", autospec=True, side_effect=admitted), \
             mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=action):
            self.assertTrue(self.manager.assist(self.batch, 1))
        self.assertEqual([300], actions)

    def test_ancestor_identity_survives_reparenting_without_protecting_reused_pid(self):
        for pid in (500, 600, 700):
            self.group(pid, (pid,))
        (self.root / "500/stat").write_text(stat_text(500, parent=600))
        del self.manager.excluded_pids  # Exercise the production ancestry walk.
        def identity(pid):
            fd = os.open(self.root / str(pid), os.O_RDONLY | os.O_DIRECTORY)
            group = cli.TaskGroup(pid, fd, cli.proc_stat(fd))
            self.addCleanup(group.close)
            return group
        old = identity(600)
        with mock.patch.object(cli.os, "getpid", return_value=500):
            self.assertTrue(self.manager.protected(old))
            (self.root / "500/stat").write_text(stat_text(500, parent=700))
            self.assertTrue(self.manager.protected(identity(700)))
            self.assertTrue(self.manager.protected(old))  # Still-live ancestor outside the refreshed chain.
            (self.root / "600/stat").write_text(stat_text(600, start=999))
            self.assertFalse(self.manager.protected(identity(600)))
        self.assertEqual(os.getpid(), self.manager.controller)
        self.assertEqual(cli.native_start(os.getpid()), self.manager.controller_start)

    def test_owned_helper_registration_failure_and_interrupt_reap_blocked_writer(self):
        self.manager.config["commands"]["cat"] = [sys.executable, "-I", "-c",
            "import sys,time; sys.stdout.write('x' * 1048576); sys.stdout.flush(); time.sleep(20)"]
        original = cli.subprocess.Popen
        for failure in (PermissionError("registration denied"), cli.OperationInterrupted(signal.SIGINT)):
            with self.subTest(failure=type(failure).__name__):
                children = []
                def launch(*args, **kwargs):
                    child = original(*args, **kwargs)
                    children.append(child)
                    return child
                def register(pid):
                    self.manager.owned_children[pid] = cli.native_start(pid)
                    raise failure
                with mock.patch.object(cli.subprocess, "Popen", side_effect=launch), \
                     mock.patch.object(self.manager, "register_child", side_effect=register):
                    with self.assertRaises(cli.OperationInterrupted if isinstance(failure, cli.OperationInterrupted) else cli.Refusal):
                        self.manager.command("cat")
                self.assertEqual(1, len(children))
                self.assertIsNotNone(children[0].returncode)
                self.assertEqual({}, self.manager.owned_children)
                with self.assertRaises(ChildProcessError):
                    os.waitpid(children[0].pid, os.WNOHANG)

    def test_cancellation_closes_root_page_and_witness_descriptors(self):
        self.group(200, (200, 201))
        self.manager.consent_granted = True
        self.manager.consent_boot = self.manager.boot_id()
        before = len(os.listdir("/proc/self/fd"))
        with mock.patch.object(self.manager, "space_samples", side_effect=cli.OperationInterrupted(signal.SIGINT)), \
             mock.patch.object(cli.PauseGuardian, "pause") as pause:
            with self.assertRaises(cli.OperationInterrupted):
                self.manager.assist(self.batch, 1)
            pause.assert_not_called()
        self.assertEqual(before, len(os.listdir("/proc/self/fd")))


class LifecycleEventsTest(unittest.TestCase):
    def setUp(self):
        self.openlog = mock.patch.object(cli.syslog, "openlog").start()
        self.syslog = mock.patch.object(cli.syslog, "syslog").start()
        self.addCleanup(mock.patch.stopall)
        self.events = cli.LifecycleEvents("load", None, clock=lambda: 12.5)

    def decoded(self):
        return [json.loads(call.args[1]) for call in self.syslog.call_args_list]

    def test_exact_transport_correlation_priorities_and_unknown_observations(self):
        self.events.emit("command_start", "load", "started", cli.syslog.LOG_NOTICE)
        self.events.emit("convergence_end", "poll", "pending", cli.syslog.LOG_WARNING, polls=60, reason="deadline")
        self.events.emit("command_end", "load", "refused", cli.syslog.LOG_WARNING, exit_status=1)
        self.openlog.assert_called_once_with(ident="live-patches", logoption=cli.syslog.LOG_PID, facility=cli.syslog.LOG_USER)
        rows = self.decoded()
        self.assertEqual([1, 2, 3], [row["seq"] for row in rows])
        self.assertEqual(1, len({row["invocation_id"] for row in rows}))
        self.assertEqual([cli.syslog.LOG_NOTICE, cli.syslog.LOG_WARNING, cli.syslog.LOG_WARNING],
                         [call.args[0] for call in self.syslog.call_args_list])
        for row in rows:
            self.assertEqual(1, row["schema_version"])
            self.assertEqual(os.getpid(), row["controller_pid"])
            self.assertEqual(12.5, row["monotonic"])
            self.assertIsNone(row["kernel_before"])
            self.assertIsNone(row["kernel_after"])
            self.assertIsNone(row["current_release"])
            self.assertIsNone(row["receipt_phase"])

    def test_bounded_valid_json_escapes_control_characters_and_reports_totals(self):
        self.events.emit("pause_action", "pause", "started", cli.syslog.LOG_NOTICE,
                         detail="\n\r\0\x1b" + "é" * 1000, comm="名" * 100, tids=list(range(100)))
        raw = self.syslog.call_args.args[1]
        row = json.loads(raw)
        self.assertLessEqual(len(raw.encode("ascii")), 4096)
        self.assertFalse(any(ord(char) < 32 or ord(char) > 126 for char in raw))
        self.assertEqual(100, row["tids_total"])
        self.assertLessEqual(len(row["tids"]), 32)
        self.assertEqual(100, row["comm_total"])
        self.assertLessEqual(len(row["comm"]), 64)
        self.assertEqual({"detail", "comm", "tids"}, set(row["truncated_fields"]))
        self.events.emit("command_start", "load", "started", cli.syslog.LOG_NOTICE, module="x" * 5000)
        self.assertEqual(1, self.syslog.call_count)  # Drop an unencodable required envelope, never byte-cut it.
        self.assertEqual(1, self.events.errors)

    def test_observations_keep_their_original_sequence_and_time(self):
        self.events.remember("release", "6.12.113")
        self.events.clock = lambda: 40
        self.events.emit("command_start", "load", "started", cli.syslog.LOG_NOTICE)
        row = self.decoded()[0]
        self.assertIsNone(row["current_release"])
        self.assertEqual({"value": "6.12.113", "observation_seq": 1, "monotonic": 12.5}, row["release_observation"])
        self.assertEqual(40, row["monotonic"])

    def test_ordinary_format_openlog_and_delivery_failures_do_not_escape(self):
        for target in ("format", "openlog", "syslog"):
            with self.subTest(target=target):
                events = cli.LifecycleEvents("unload", 1)
                with mock.patch.object(cli.json, "dumps", side_effect=TypeError("format")) if target == "format" else contextlib.nullcontext(), \
                     mock.patch.object(cli.syslog, "openlog", side_effect=RuntimeError("open")) if target == "openlog" else contextlib.nullcontext(), \
                     mock.patch.object(cli.syslog, "syslog", side_effect=OSError("delivery")) if target == "syslog" else contextlib.nullcontext():
                    events.emit("command_start", "unload", "started", cli.syslog.LOG_NOTICE)
                self.assertEqual(1, events.errors)

    def test_real_interrupt_and_exit_are_not_logging_failures(self):
        for error in (cli.OperationInterrupted(signal.SIGINT), KeyboardInterrupt(), SystemExit(7)):
            with self.subTest(error=type(error).__name__), mock.patch.object(cli.syslog, "syslog", side_effect=error):
                with self.assertRaises(type(error)):
                    self.events.emit("command_start", "load", "started", cli.syslog.LOG_NOTICE)
                self.assertEqual(0, self.events.errors)

    def test_child_live_guardian_and_signal_handler_are_silent(self):
        import types
        with mock.patch.object(cli.os, "getpid", return_value=self.events.pid + 1):
            self.events.emit("command_start", "load", "started", cli.syslog.LOG_NOTICE)
        manager = cli.Manager(copy.deepcopy(CONFIG))
        manager.events = self.events
        manager.active_guard = types.SimpleNamespace(pid=123)
        manager.event("pause_action", "pause", "started")
        manager.active_guard = None
        with contextlib.redirect_stderr(io.StringIO()):
            manager.interrupt_requested(signal.SIGINT)
        self.syslog.assert_not_called()
        manager.event("pause_action", "pause", "observed")
        self.assertEqual(1, self.syslog.call_count)

    def test_command_members_share_id_and_success_follows_publication(self):
        import types
        manager = cli.Manager(copy.deepcopy(CONFIG))
        actions = []
        def command(_):
            for ordinal in (1, 2):
                data = copy.deepcopy(CONFIG["batches"][ordinal - 1])
                batch = types.SimpleNamespace(ordinal=ordinal, name=data["variants"][0]["name"], data=data)
                def load(batch=batch):
                    manager.admitted(batch, "load", 1)
                    actions.append((batch.ordinal, "verify"))
                    manager.event("metadata_action", "marker", "succeeded", batch=batch, mutation="publish")
                    actions.append((batch.ordinal, "publish"))
                    manager.event("metadata_action", "receipt", "succeeded", batch=batch, mutation="clear")
                batch.load = load
                manager.perform(batch, "load")
            manager.completed_prefix = 2
            return 0
        manager.run_command = command
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(0, manager.run(["load"]))
        rows = self.decoded()
        self.assertEqual("command_start", rows[0]["event"])
        self.assertEqual("command_end", rows[-1]["event"])
        self.assertEqual(2, rows[-1]["completed_prefix"])
        self.assertEqual(1, len({row["invocation_id"] for row in rows}))
        for ordinal in (1, 2):
            member = [row for row in rows if row["ordinal"] == ordinal and row["event"] != "command_end"]
            self.assertEqual(["operation_start", "metadata_action", "metadata_action", "operation_end"], [row["event"] for row in member])
        self.assertEqual([(1, "verify"), (1, "publish"), (2, "verify"), (2, "publish")], actions)

    def test_command_failure_and_interrupt_keep_original_exit_and_never_report_success(self):
        for error, result, status in ((cli.Refusal("publication failed"), "refused", 1),
                                      (OSError("I/O"), "failed", 1),
                                      (cli.OperationInterrupted(signal.SIGINT), "interrupted", 130)):
            with self.subTest(result=result):
                self.syslog.reset_mock()
                manager = cli.Manager(copy.deepcopy(CONFIG))
                manager.run_command = mock.Mock(side_effect=error)
                with self.assertRaises(type(error)):
                    manager.run(["load", "1"])
                rows = self.decoded()
                self.assertEqual(["command_start", "interruption" if status == 130 else "refusal" if status == 1 and isinstance(error, cli.Refusal) else "exception", "command_end"],
                                 [row["event"] for row in rows])
                self.assertEqual(result, rows[-1]["result"])
                self.assertEqual(status, rows[-1]["exit_status"])
                self.assertIsNone(rows[-1]["kernel_after"])

    def test_delivery_failure_preserves_the_mutation_result_and_order(self):
        for failure in (None, OSError("delivery")):
            manager = cli.Manager(copy.deepcopy(CONFIG))
            effects = []
            def command(_):
                effects.extend(["intent", "insert", "verify", "publish", "clear"])
                return 0
            manager.run_command = command
            with mock.patch.object(cli.syslog, "syslog", side_effect=failure):
                self.assertEqual(0, manager.run(["load", "1"]))
            self.assertEqual(["intent", "insert", "verify", "publish", "clear"], effects)

    def test_logging_failures_preserve_complete_invocation_effects(self):
        for target in ("format", "openlog", "syslog"):
            with self.subTest(target=target):
                manager = cli.Manager(copy.deepcopy(CONFIG))
                effects = []
                def command(_):
                    effects.extend(["intent", "insert", "verify", "publish", "clear"])
                    return 0
                manager.run_command = command
                with mock.patch.object(cli.json, "dumps", side_effect=TypeError("format")) if target == "format" else contextlib.nullcontext(), \
                     mock.patch.object(cli.syslog, "openlog", side_effect=RuntimeError("open")) if target == "openlog" else contextlib.nullcontext(), \
                     mock.patch.object(cli.syslog, "syslog", side_effect=OSError("delivery")) if target == "syslog" else contextlib.nullcontext():
                    self.assertEqual(0, manager.run(["load", "1"]))
                self.assertEqual(["intent", "insert", "verify", "publish", "clear"], effects)

    def test_readonly_does_not_log_even_after_a_mutation(self):
        manager = cli.Manager(copy.deepcopy(CONFIG))
        manager.events = self.events
        with mock.patch.object(manager, "inventory", return_value=0):
            self.assertEqual(0, manager.run(["status", "--json"]))
        self.syslog.assert_not_called()


class NativePidfdTest(unittest.TestCase):
    def setUp(self):
        # Only disposable children created here are ever signaled.
        self.child = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(20)"])
        self.addCleanup(self.stop_child)
        directory = os.open(f"/proc/{self.child.pid}", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        self.group = cli.TaskGroup(self.child.pid, directory, cli.proc_stat(directory))
        self.group.bind()
        self.addCleanup(self.group.close)

    def stop_child(self):
        if self.child.poll() is None:
            fd = os.pidfd_open(self.child.pid, 0)
            try:
                signal.pidfd_send_signal(fd, signal.SIGCONT, None, 0)
            finally:
                os.close(fd)
            self.child.terminate()
        self.child.wait(timeout=3)

    def wait_stopped(self):
        deadline = time.monotonic() + 1
        while time.monotonic() < deadline:
            if self.group.stopped():
                return
            time.sleep(0.01)
        self.fail("owned child did not stop")

    def test_child_local_admission_failure_reports_reason_and_actions_safe_tail(self):
        for failure in (PermissionError("child sibling unreadable"), cli.Refusal("child admission deadline exceeded")):
            with self.subTest(failure=type(failure).__name__):
                children, groups = [], []
                read_fd, write_fd = os.pipe()
                try:
                    for _ in range(2):
                        child = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(20)"])
                        children.append(child)
                        fd = os.open(f"/proc/{child.pid}", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
                        groups.append(cli.TaskGroup(child.pid, fd, cli.proc_stat(fd)))
                    manager = cli.Manager(copy.deepcopy(CONFIG))
                    manager.runtime["procRoot"] = "/proc"
                    manager.uname = lambda: "6.12.113"
                    batch = FakeBatch()
                    manager.batch = lambda _: batch
                    page = cli.TaskSample(manager.global_state(batch), manager.boot_id(), 1)
                    controller = os.getpid()
                    original_revalidate, original_pause = cli.TaskGroup.revalidate, cli.PauseGuardian.pause
                    original_send = cli.PauseGuardian.send
                    outcomes = []
                    def revalidate(group, pending=None):
                        if os.getpid() != controller and group.pid == groups[0].pid:
                            raise failure
                        return original_revalidate(group)  # Pending witnesses are admitted by the private page fixture.
                    def pause(guard, **kwargs):
                        result = original_pause(guard, **kwargs)
                        self.assertIsNone(guard.pid)
                        outcomes.append((guard.group.pid, result, dict(guard.terminal)))
                        if guard.group.pid == groups[1].pid:
                            batch.value = (1, 0, 0)
                        return result
                    def send(fd, sig):
                        target = next(group.pid for group in groups if group.pidfd == fd)
                        os.write(write_fd, f"{target} {sig}\n".encode())
                        return original_send(fd, sig)
                    output = io.StringIO()
                    with mock.patch.object(cli.TaskGroup, "revalidate", autospec=True, side_effect=revalidate), \
                         mock.patch.object(cli.PauseGuardian, "pause", autospec=True, side_effect=pause), \
                         mock.patch.object(cli.PauseGuardian, "send", side_effect=send), \
                         contextlib.redirect_stderr(output):
                        self.assertTrue(manager.act_page(batch, 1, page, groups, 1))
                    os.close(write_fd)
                    write_fd = None
                    signals = [tuple(map(int, row.split())) for row in os.read(read_fd, 4096).splitlines()]
                    self.assertEqual([(groups[1].pid, signal.SIGSTOP), (groups[1].pid, signal.SIGCONT)], signals)
                    self.assertEqual("DEFERRED", outcomes[0][2]["outcome"])
                    self.assertEqual(str(failure), outcomes[0][2]["error"])
                    self.assertTrue(all(outcomes[0][2][key] is False for key in ("stopped", "acknowledged", "resumed")))
                    self.assertIn("deferred: " + str(failure), outcomes[0][1])
                    self.assertEqual(1, output.getvalue().count("action-outcome=deferred: " + str(failure)))
                    self.assertEqual(1, manager.confirmed_actions)
                    self.assertEqual({}, manager.owned_children)
                finally:
                    if write_fd is not None:
                        os.close(write_fd)
                    os.close(read_fd)
                    for child in children:
                        if child.poll() is None:
                            signal.pidfd_send_signal(os_pidfd := os.pidfd_open(child.pid), signal.SIGCONT)
                            os.close(os_pidfd)
                            child.terminate()
                        child.wait(timeout=3)
                    for group in groups:
                        group.close()

    def test_deferred_terminal_shape_is_strict_and_attempted_stop_stays_hard(self):
        guard = cli.PauseGuardian(self.group)
        valid = {"kind": "terminal", "stopped": False, "acknowledged": False, "resumed": False,
                 "outcome": "DEFERRED", "error": "local admission deadline"}
        with mock.patch.object(guard, "read_ack", return_value=json.dumps(valid).encode()):
            self.assertEqual(valid, guard.read_terminal())
        invalid = [dict(valid, **{key: True}) for key in ("stopped", "acknowledged", "resumed")]
        invalid.extend((dict(valid, error=""), dict(valid, error="x" * 513), dict(valid, outcome="SKIPPED")))
        for value in invalid:
            with mock.patch.object(guard, "read_ack", return_value=json.dumps(value).encode()), self.assertRaises(cli.Refusal):
                guard.read_terminal()
        original = cli.PauseGuardian.send
        def uncertain(fd, sig):
            if sig == signal.SIGSTOP:
                raise cli.AdmissionDeferred("uncertain STOP attempt")
            return original(fd, sig)
        with mock.patch.object(cli.PauseGuardian, "send", side_effect=uncertain), self.assertRaises(cli.TaskActionFailure):
            guard.pause()
        self.assertEqual("REFUSED", guard.terminal["outcome"])
        self.assertIsNone(guard.pid)
        self.assertTrue(self.group.resumed())

    def test_native_pidfd_and_guardian_pipes_above_fd_setsize(self):
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        if hard != resource.RLIM_INFINITY and hard < 2056:
            self.skipTest("host descriptor hard limit cannot exercise high descriptors")
        if soft != resource.RLIM_INFINITY and soft < 2056:
            resource.setrlimit(resource.RLIMIT_NOFILE, (2056, hard))
            self.addCleanup(resource.setrlimit, resource.RLIMIT_NOFILE, (soft, hard))
        high = fcntl.fcntl(self.group.pidfd, fcntl.F_DUPFD_CLOEXEC, 2048)
        os.close(self.group.pidfd)
        self.group.pidfd = high
        original = cli.os.pipe2
        pipes = []
        def high_pipe(flags):
            read_fd, write_fd = original(flags)
            try:
                high_read = fcntl.fcntl(read_fd, fcntl.F_DUPFD_CLOEXEC, 2048)
                high_write = fcntl.fcntl(write_fd, fcntl.F_DUPFD_CLOEXEC, 2048)
            finally:
                os.close(read_fd)
                os.close(write_fd)
            pipes.extend((high_read, high_write))
            return high_read, high_write
        with mock.patch.object(cli.os, "pipe2", side_effect=high_pipe):
            guard = cli.PauseGuardian(self.group)
            guard.pause()
        self.assertTrue(all(fd >= 2048 for fd in pipes))
        self.assertTrue(guard.terminal["resumed"])
        self.assertFalse(self.group.exited())
        self.assertFalse(self.group.stopped())
        self.child.terminate()
        self.child.wait(timeout=3)
        self.assertTrue(self.group.exited())

    def test_poll_invalid_descriptor_is_never_exit_and_pipe_eof_is_ready(self):
        read_fd, write_fd = os.pipe()
        os.close(write_fd)
        try:
            self.assertTrue(cli.read_ready(read_fd))
            self.assertEqual(b"", os.read(read_fd, 1))
        finally:
            os.close(read_fd)
        original = self.group.pidfd
        self.group.pidfd = read_fd  # The exact descriptor has been closed.
        try:
            with self.assertRaisesRegex(cli.Refusal, "descriptor readiness failed"):
                self.group.exited()
        finally:
            self.group.pidfd = original

    def test_guardian_cannot_stop_its_controller_even_with_stale_admission(self):
        controller = os.getpid()
        directory = os.open(f"/proc/{controller}", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        group = cli.TaskGroup(controller, directory, cli.proc_stat(directory))
        group.bind()
        self.addCleanup(group.close)
        read_fd, write_fd = os.pipe()
        original = cli.PauseGuardian.send
        def record(fd, sig):
            os.write(write_fd, f"{sig}\n".encode())
            return original(fd, sig)
        try:
            with mock.patch.object(cli.PauseGuardian, "send", side_effect=record):
                with self.assertRaises(cli.TaskActionFailure):
                    cli.PauseGuardian(group, bound=0.1).pause()
            os.close(write_fd)
            signals = [int(value) for value in os.read(read_fd, 4096).splitlines()]
            self.assertEqual([], signals)  # No attempted STOP means no CONT cleanup either.
        finally:
            os.close(read_fd)

    def test_real_pidfd_stop_cont_and_exit_identity(self):
        cli.PauseGuardian(self.group).pause()
        self.assertFalse(self.group.stopped())
        self.child.terminate()
        self.child.wait(timeout=3)
        self.assertTrue(self.group.exited())
        self.assertFalse(self.group.revalidate())  # The original pidfd proves an exited group is a skip.

    def test_last_boundary_convergence_disarms_guardian_without_signal(self):
        original = cli.PauseGuardian.send
        with mock.patch.object(cli.PauseGuardian, "send", wraps=original) as send:
            outcome = cli.PauseGuardian(self.group).pause(before_stop=lambda: False)
        self.assertIn("skipped", outcome)
        self.assertEqual(0, send.call_count)
        self.assertFalse(self.group.stopped())

    def test_action_observation_budget_starts_at_stop(self):
        start = time.monotonic()
        guard = cli.PauseGuardian(self.group, bound=0.1)
        with mock.patch.object(self.group, "stopped", return_value=False):
            guard.pause()
        self.assertGreaterEqual(time.monotonic() - start, 0.1)
        self.assertFalse(self.group.stopped())

    def test_guardian_crash_joins_before_original_pidfd_fallback(self):
        original = cli.PauseGuardian.send
        parent = os.getpid()
        guard = cli.PauseGuardian(self.group)
        def crash(fd, sig):
            if os.getpid() == parent:
                self.assertIsNone(guard.pid, "fallback occurred before child join")
                self.assertEqual(signal.SIGCONT, sig)
            original(fd, sig)
            if os.getpid() != parent and sig == signal.SIGSTOP:
                os._exit(3)  # Deliberate owned guardian failure, no cleanup code.
        with mock.patch.object(cli.PauseGuardian, "send", side_effect=crash), self.assertRaises(cli.TaskActionFailure):
            guard.pause()
        self.assertIsNone(guard.pid)
        self.assertFalse(self.group.stopped())

    def test_stop_failure_and_interrupt_always_join_guardian(self):
        original = cli.PauseGuardian.send
        def fail_stop(fd, sig):
            if sig == signal.SIGSTOP:
                raise PermissionError("fixture STOP refusal")
            return original(fd, sig)
        with mock.patch.object(cli.PauseGuardian, "send", side_effect=fail_stop), self.assertRaises(cli.TaskActionFailure):
            cli.PauseGuardian(self.group).pause()
        self.assertFalse(self.group.stopped())
        for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
            def handler(_signum, _frame):
                raise InterruptedError(f"fixture signal {sig}")
            controller = os.getpid()
            def interrupted():
                os.kill(controller, sig)  # Only this disposable controller.
            previous = signal.signal(sig, handler)
            try:
                with mock.patch.object(self.group, "stopped", return_value=False), self.assertRaises(InterruptedError):
                    cli.PauseGuardian(self.group).pause(progressed=interrupted)
            finally:
                signal.signal(sig, previous)
            self.assertFalse(self.group.stopped())

    def test_unacknowledged_stop_and_cont_failure_keep_cleanup_bounded(self):
        with mock.patch.object(self.group, "stopped", return_value=False):
            outcome = cli.PauseGuardian(self.group, bound=0.2).pause()
        self.assertIn("stop-acknowledged=false", outcome)
        self.assertFalse(self.group.stopped())
        original = cli.PauseGuardian.send
        def fail_cont(fd, sig):
            if sig == signal.SIGCONT:
                raise PermissionError("fixture CONT failure")
            return original(fd, sig)
        try:
            with mock.patch.object(cli.PauseGuardian, "send", side_effect=fail_cont), self.assertRaises((cli.Refusal, PermissionError)):
                cli.PauseGuardian(self.group, bound=0.2).pause()
        finally:
            original(self.group.pidfd, signal.SIGCONT)
        deadline = time.monotonic() + 1
        while self.group.stopped() and time.monotonic() < deadline:
            time.sleep(0.001)
        self.assertFalse(self.group.stopped())

    def test_natural_owned_exit_has_original_descriptor_proof(self):
        child = subprocess.Popen([sys.executable, "-I", "-c", "import sys; sys.stdin.read()"], stdin=subprocess.PIPE)
        parent = os.open("/proc", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        directory = os.open(str(child.pid), os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC, dir_fd=parent)
        try:
            child.stdin.close()
            self.assertEqual(0, child.wait(timeout=3))
            self.assertTrue(cli.descriptor_exited(directory))
        finally:
            os.close(directory)
            os.close(parent)
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=3)

    def test_native_ctrl_c_pre_stop_observation_and_repeated_cleanup(self):
        previous = signal.signal(signal.SIGINT, lambda signum, _: (_ for _ in ()).throw(cli.OperationInterrupted(signum)))
        original = cli.PauseGuardian.send
        controller = os.getpid()
        try:
            for phase in ("pre-stop", "observation", "cleanup"):
                with self.subTest(phase=phase):
                    events = []
                    guard = cli.PauseGuardian(self.group, bound=0.25)
                    def sending(fd, sig):
                        events.append(sig)
                        if phase == "cleanup" and sig == signal.SIGCONT:
                            os.kill(controller, signal.SIGINT)
                            os.kill(controller, signal.SIGINT)
                        return original(fd, sig)
                    def interrupt():
                        os.kill(controller, signal.SIGINT)
                    with mock.patch.object(cli.PauseGuardian, "send", side_effect=sending), \
                         mock.patch.object(self.group, "stopped", return_value=False), self.assertRaises(cli.OperationInterrupted):
                        guard.pause(before_stop=interrupt if phase == "pre-stop" else lambda: True,
                                    progressed=interrupt if phase == "observation" else lambda: False)
                    self.assertIsNone(guard.pid)
                    self.assertIsNone(guard.ack)
                    self.assertIsNone(guard.control)
                    self.assertFalse(self.group.stopped())
                    if phase == "pre-stop":
                        self.assertNotIn(signal.SIGSTOP, events)
                    else:
                        self.assertTrue(guard.terminal["stopped"])
                        self.assertTrue(guard.terminal["resumed"])
            # A previously completed group action remains resumed when the next
            # action is interrupted, and no new action is started afterwards.
            cli.PauseGuardian(self.group).pause()
            self.assertFalse(self.group.stopped())
        finally:
            signal.signal(signal.SIGINT, previous)

    def test_broken_progress_cannot_skip_native_resume_acknowledgement(self):
        class BrokenStream:
            def write(self, _):
                raise BrokenPipeError("fixture closed stderr")
            def flush(self):
                raise BrokenPipeError("fixture closed stderr")
            def isatty(self):
                return True
        outcomes = []
        def cleaned(outcome, stopped):
            cli.Manager.log(f"confirmed tgid={self.group.pid} start={self.group.start} outcome={outcome}")
            outcomes.append((outcome, stopped))
        guard = cli.PauseGuardian(self.group, cleanup=cleaned)
        with contextlib.redirect_stderr(BrokenStream()):
            guard.pause()
        self.assertEqual([("OK", True)], outcomes)
        self.assertIsNone(guard.pid)
        self.assertFalse(self.group.stopped())

    def test_interrupt_reports_owned_identity_after_prior_resumed_group(self):
        other = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(20)"])
        directory = os.open(f"/proc/{other.pid}", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        group = cli.TaskGroup(other.pid, directory, cli.proc_stat(directory))
        group.bind()
        manager = cli.Manager(CONFIG)
        batch = FakeBatch()
        batch.operation_path = Path("/fixture/retained.operation.json")
        manager.current_batch, manager.current_target = batch, 1
        manager.uname = lambda: "6.12.113"
        output = io.StringIO()
        previous = signal.signal(signal.SIGINT, lambda signum, _: (manager.interrupt_requested(signum), (_ for _ in ()).throw(cli.OperationInterrupted(signum))))
        controller = os.getpid()
        try:
            cli.PauseGuardian(self.group).pause()
            manager.confirmed_actions = 1
            def cleaned(outcome, stopped):
                manager.log(f"CONT/exit confirmed tgid={group.pid} start={group.start} outcome={outcome}")
                manager.confirmed_actions += int(stopped)
                manager.active_guard = None
            guard = cli.PauseGuardian(group, cleanup=cleaned)
            manager.active_guard = guard
            with contextlib.redirect_stderr(output), mock.patch.object(group, "stopped", return_value=False):
                with self.assertRaises(cli.OperationInterrupted):
                    guard.pause(progressed=lambda: os.kill(controller, signal.SIGINT))
                manager.interrupt_result()
            text = output.getvalue()
            self.assertIn(f"waiting for process to resume or exit: tgid={group.pid}, start={group.start}", text)
            self.assertIn("earlier-resumes=1", text)
            self.assertIn(f"CONT/exit confirmed tgid={group.pid} start={group.start}", text)
            self.assertIn("kernel transition remains pending", text)
            self.assertNotIn("operation completed", text)
            self.assertFalse(self.group.stopped())
            self.assertFalse(group.stopped())
            self.assertIsNone(guard.pid)
        finally:
            signal.signal(signal.SIGINT, previous)
            signal.pidfd_send_signal(group.pidfd, signal.SIGCONT, None, 0)
            other.terminate()
            other.wait(timeout=3)
            group.close()

    def test_only_guardian_signals_and_pre_go_abort_has_no_signals(self):
        read_fd, write_fd = os.pipe()
        original = cli.PauseGuardian.send
        def logged(fd, sig):
            os.write(write_fd, f"{os.getpid()} {sig}\n".encode())
            return original(fd, sig)
        try:
            with mock.patch.object(cli.PauseGuardian, "send", side_effect=logged):
                cli.PauseGuardian(self.group).pause()
            os.close(write_fd)
            events = [tuple(map(int, row.split())) for row in os.read(read_fd, 4096).splitlines()]
            self.assertTrue(events)
            self.assertTrue(all(pid != os.getpid() for pid, _ in events), events)
            self.assertEqual([signal.SIGSTOP, signal.SIGCONT], [sig for _, sig in events])
        finally:
            os.close(read_fd)
        self.assertFalse(self.group.stopped())

    def test_pre_go_abort_and_expiry_disarm_before_late_go(self):
        for mode in ("abort", "expiry", "eof"):
            guard = cli.PauseGuardian(self.group, bound=0.05)
            original = cli.PauseGuardian.send
            read_fd, write_fd = os.pipe()
            def logged(fd, sig):
                os.write(write_fd, f"{sig}\n".encode())
                original(fd, sig)
            try:
                with mock.patch.object(cli.PauseGuardian, "send", side_effect=logged):
                    guard.arm()
                    if mode == "eof":
                        os.close(guard.control)
                        guard.control = None
                    if mode == "expiry":
                        # Terminal acknowledgement + waitid are scheduling
                        # barriers: no sleep/probability or future signal actor.
                        guard.terminal = guard.read_terminal()
                        os.waitid(os.P_PID, guard.pid, os.WEXITED | os.WNOWAIT)
                        guard.committed = True
                        with self.assertRaises(BrokenPipeError): guard.write_frame(guard.control, b"GO")
                    guard.finish()
                os.close(write_fd)
                self.assertEqual(b"", os.read(read_fd, 4096))
                self.assertFalse(guard.terminal["stopped"])
                self.assertIsNone(guard.pid)
            finally:
                os.close(read_fd)

    def test_delayed_controller_after_go_cannot_order_a_late_stop(self):
        read_fd, write_fd = os.pipe()
        terminal_read, terminal_write = os.pipe()
        parent = os.getpid()
        original_send, original_write = cli.PauseGuardian.send, cli.PauseGuardian.write_frame
        def signal_event(fd, sig):
            os.write(write_fd, f"{os.getpid()} {sig}\n".encode())
            return original_send(fd, sig)
        def frame(fd, message):
            original_write(fd, message)
            if os.getpid() != parent and message.startswith(b'{'):
                os.write(terminal_write, b"T")
            elif os.getpid() == parent and message == b"GO":
                self.assertEqual(b"T", os.read(terminal_read, 1))
        try:
            with mock.patch.object(cli.PauseGuardian, "send", side_effect=signal_event), mock.patch.object(cli.PauseGuardian, "write_frame", side_effect=frame):
                guard = cli.PauseGuardian(self.group)
                guard.pause()
            os.close(write_fd)
            events = [tuple(map(int, row.split())) for row in os.read(read_fd, 4096).splitlines()]
            self.assertEqual([signal.SIGSTOP, signal.SIGCONT], [sig for _, sig in events])
            self.assertTrue(all(pid != parent for pid, _ in events))
            self.assertTrue(guard.terminal["resumed"])
            self.assertFalse(self.group.stopped())
        finally:
            for fd in (read_fd, terminal_read, terminal_write): os.close(fd)

    def test_fragmented_and_coalesced_ipc_frames(self):
        read_fd, write_fd = os.pipe()
        guard = cli.PauseGuardian(self.group)
        try:
            with mock.patch.object(cli, "read_ready", return_value=True), \
                 mock.patch.object(cli.os, "read", side_effect=[b"REA", b"DY\nnext\n"]):
                self.assertEqual(b"READY", guard.read_frame(read_fd, 1))
                self.assertEqual(b"next", guard.read_frame(read_fd, 1))
        finally:
            os.close(read_fd)
            os.close(write_fd)

    def test_lost_terminal_ack_joins_before_confirmed_fallback(self):
        parent = os.getpid()
        original_write, original_send = cli.PauseGuardian.write_frame, cli.PauseGuardian.send
        guard = cli.PauseGuardian(self.group)
        def dropped(fd, message):
            if os.getpid() != parent and message.startswith(b'{'): return
            return original_write(fd, message)
        def sending(fd, sig):
            if os.getpid() == parent:
                self.assertEqual(signal.SIGCONT, sig)
                self.assertIsNone(guard.pid)
            return original_send(fd, sig)
        with mock.patch.object(cli.PauseGuardian, "write_frame", side_effect=dropped), mock.patch.object(cli.PauseGuardian, "send", side_effect=sending), self.assertRaises(cli.TaskActionFailure) as failure:
            guard.pause()
        self.assertTrue(failure.exception.cleanup_confirmed)
        with mock.patch.object(cli.Manager, "run", side_effect=failure.exception), \
             mock.patch.object(cli, "load_config", return_value=CONFIG), mock.patch.object(sys, "argv", ["fixture", "config"]):
            self.assertEqual(1, cli.main())
        self.assertFalse(self.group.stopped())
        self.assertIsNone(guard.pid)

    def test_ctrl_c_at_go_commit_waits_for_terminal_and_join(self):
        parent = os.getpid()
        original = cli.PauseGuardian.write_frame
        previous = signal.signal(signal.SIGINT, lambda signum, _: (_ for _ in ()).throw(cli.OperationInterrupted(signum)))
        def committed(fd, message):
            original(fd, message)
            if os.getpid() == parent and message == b"GO":
                os.kill(parent, signal.SIGINT)
                os.kill(parent, signal.SIGINT)
        guard = cli.PauseGuardian(self.group)
        try:
            with mock.patch.object(cli.PauseGuardian, "write_frame", side_effect=committed), self.assertRaises(cli.OperationInterrupted):
                guard.pause()
            self.assertIsNone(guard.pid)
            self.assertIsNone(guard.control)
            self.assertIsNone(guard.ack)
            self.assertTrue(not guard.terminal["stopped"] or guard.terminal["resumed"])
            self.assertFalse(self.group.stopped())
        finally:
            signal.signal(signal.SIGINT, previous)

    def test_real_multithreaded_group_is_completely_resumed(self):
        script = "import sys,threading,time; threading.Thread(target=lambda:time.sleep(20),daemon=True).start(); print('ready',flush=True); sys.stdin.read(); print('progress',flush=True)"
        child = subprocess.Popen([sys.executable, "-I", "-c", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.assertEqual("ready\n", child.stdout.readline())
        directory = os.open(f"/proc/{child.pid}", os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
        group = cli.TaskGroup(child.pid, directory, cli.proc_stat(directory))
        group.bind()
        try:
            self.assertGreaterEqual(len(group.thread_observation()), 2)
            guard = cli.PauseGuardian(group)
            guard.pause()
            self.assertTrue(guard.terminal["resumed"])
            self.assertTrue(group.resumed())
            child.stdin.close()
            self.assertEqual("progress\n", child.stdout.readline())
            self.assertEqual(0, child.wait(timeout=3))
        finally:
            if child.poll() is None:
                signal.pidfd_send_signal(group.pidfd, signal.SIGCONT, None, 0)
                child.terminate()
                child.wait(timeout=3)
            child.stdout.close()
            group.close()

    def test_lost_ack_retains_live_guardian_until_join_before_fallback(self):
        ready_read, ready_write = os.pipe()
        release_read, release_write = os.pipe()
        parent = os.getpid()
        original_wait, original_send = cli.os.waitpid, cli.PauseGuardian.send
        joined = False
        def before_stop():
            if os.getpid() != parent:
                os.write(ready_write, b"R")
                os.read(release_read, 1)
            return True
        def joining(pid, options):
            nonlocal joined
            self.assertEqual(b"R", os.read(ready_read, 1))
            self.assertEqual((0, 0), original_wait(pid, os.WNOHANG))
            os.write(release_write, b"G")
            result = original_wait(pid, options)
            joined = True
            return result
        def sending(fd, sig):
            if os.getpid() == parent:
                self.assertTrue(joined)
                self.assertEqual(signal.SIGCONT, sig)
            return original_send(fd, sig)
        guard = cli.PauseGuardian(self.group)
        try:
            with mock.patch.object(guard, "read_terminal", side_effect=cli.Refusal("lost ack")), \
                 mock.patch.object(cli.os, "waitpid", side_effect=joining), \
                 mock.patch.object(cli.PauseGuardian, "send", side_effect=sending), self.assertRaises(cli.TaskActionFailure):
                guard.pause(before_stop=before_stop)
            self.assertTrue(joined)
            self.assertIsNone(guard.pid)
            self.assertTrue(self.group.resumed())
        finally:
            for fd in (ready_read, ready_write, release_read, release_write): os.close(fd)

    def test_guardian_and_fallback_cannot_acknowledge_mixed_resume(self):
        guard = cli.PauseGuardian(self.group, bound=0.05)
        mixed = [{"State": "T", "TracerPid": 0}, {"State": "R", "TracerPid": 0}]
        with mock.patch.object(self.group, "thread_observation", return_value=mixed), self.assertRaises(cli.TaskActionFailure):
            guard.pause()
        self.assertIsNone(guard.pid)
        self.assertFalse(guard.terminal["resumed"])
        self.assertTrue(self.group.resumed())  # Independent real predicate after injected refusal.

    def test_invalid_terminal_shapes_are_refused(self):
        guard = cli.PauseGuardian(self.group)
        for value in (None, [], [1], {"kind": "terminal"},
                      {"kind": "terminal", "stopped": False, "acknowledged": True, "resumed": True, "outcome": "OK", "error": ""}):
            with mock.patch.object(guard, "read_ack", return_value=json.dumps(value).encode()), self.assertRaises(cli.Refusal):
                guard.read_terminal()

    def test_abort_write_error_still_closes_pipe_and_joins_without_signals(self):
        guard = cli.PauseGuardian(self.group, bound=0.05)
        guard.arm()
        original = cli.PauseGuardian.send
        parent = os.getpid()
        def no_signal(fd, sig):
            if os.getpid() == parent: self.fail("pre-GO failure sent a signal")
            return original(fd, sig)
        with mock.patch.object(guard, "write_frame", side_effect=OSError("pipe write failure")), \
             mock.patch.object(cli.PauseGuardian, "send", side_effect=no_signal), self.assertRaises(cli.TaskActionFailure):
            guard.finish()
        self.assertIsNone(guard.control)
        self.assertIsNone(guard.ack)
        self.assertIsNone(guard.pid)
        self.assertTrue(self.group.resumed())

    def test_unexpected_guardian_exception_exits_in_child_before_go(self):
        guard = cli.PauseGuardian(self.group)
        with mock.patch.object(guard, "guardian", side_effect=RuntimeError("fixture child exception")), self.assertRaises(cli.TaskActionFailure):
            guard.pause()
        self.assertFalse(guard.committed)
        self.assertIsNone(guard.pid)
        self.assertIsNone(guard.ack)
        self.assertIsNone(guard.control)
        self.assertTrue(self.group.resumed())

    def test_sigint_with_lost_ack_keeps_130_only_after_confirmed_fallback(self):
        parent = os.getpid()
        original_write = cli.PauseGuardian.write_frame
        for confirm in (True, False):
            with self.subTest(confirm=confirm):
                guard = cli.PauseGuardian(self.group, bound=0.05)
                def interrupted(signum, _):
                    guard.interruption = cli.OperationInterrupted(signum)
                    raise guard.interruption
                previous = signal.signal(signal.SIGINT, interrupted)
                def terminal(fd, message):
                    if os.getpid() != parent and message.startswith(b'{'):
                        os.kill(parent, signal.SIGINT)
                        return  # Deliberately lose terminal acknowledgement.
                    return original_write(fd, message)
                output = io.StringIO()
                try:
                    with contextlib.ExitStack() as stack:
                        stack.enter_context(contextlib.redirect_stderr(output))
                        stack.enter_context(mock.patch.object(cli.PauseGuardian, "write_frame", side_effect=terminal))
                        if not confirm: stack.enter_context(mock.patch.object(self.group, "resumed", return_value=False))
                        try: guard.pause()
                        except (cli.OperationInterrupted, cli.TaskActionFailure) as error: failure = error
                        else: self.fail("failed/interrupted action reported success")
                    if confirm:
                        self.assertIsInstance(failure, cli.OperationInterrupted)
                        self.assertIn("guardian result unavailable", output.getvalue())
                        self.assertIn("fallback resume/exit confirmed", output.getvalue())
                    else:
                        self.assertIsInstance(failure, cli.TaskActionFailure)
                        self.assertFalse(failure.cleanup_confirmed)
                        self.assertIn("URGENT", str(failure))
                        self.assertIn("interrupted by signal", output.getvalue())
                    with mock.patch.object(cli.Manager, "run", side_effect=failure), \
                         mock.patch.object(cli, "load_config", return_value=CONFIG), mock.patch.object(sys, "argv", ["fixture", "config"]):
                        self.assertEqual(130 if confirm else 1, cli.main())
                    self.assertIsNone(guard.pid)
                    self.assertIsNone(guard.control)
                    self.assertIsNone(guard.ack)
                    self.assertTrue(self.group.resumed())
                finally:
                    signal.signal(signal.SIGINT, previous)

    def test_guardian_finalizer_exception_cannot_return_to_controller(self):
        parent = os.getpid()
        original_write, original_close = cli.PauseGuardian.write_frame, cli.os.close
        finalizing = False
        def terminal(fd, message):
            nonlocal finalizing
            original_write(fd, message)
            if os.getpid() != parent and message.startswith(b'{'): finalizing = True
        def closing(fd):
            if os.getpid() != parent and finalizing: raise RuntimeError("fixture finalizer")
            return original_close(fd)
        guard = cli.PauseGuardian(self.group)
        with mock.patch.object(cli.PauseGuardian, "write_frame", side_effect=terminal), \
             mock.patch.object(cli.os, "close", side_effect=closing), self.assertRaises(cli.TaskActionFailure) as failure:
            guard.pause()
        self.assertTrue(failure.exception.cleanup_confirmed)
        self.assertIsNone(guard.pid)
        self.assertTrue(self.group.resumed())

    def test_controller_death_after_go_is_recovered_by_guardian(self):
        libc = ctypes.CDLL(None, use_errno=True)
        previous = ctypes.c_int()
        self.assertEqual(0, libc.prctl(37, ctypes.byref(previous), 0, 0, 0))
        self.assertEqual(0, libc.prctl(36, 1, 0, 0, 0))
        read_fd, write_fd = os.pipe()
        controller = os.fork()
        if controller == 0:
            os.close(read_fd)
            owner = os.getpid()
            original = cli.PauseGuardian.send
            def stop_then_lose_controller(fd, sig):
                original(fd, sig)
                if sig == signal.SIGSTOP:
                    os.write(write_fd, str(os.getpid()).encode() + b"\n")
                    os.kill(owner, signal.SIGKILL)  # Exact owned controller only.
            with mock.patch.object(cli.PauseGuardian, "send", side_effect=stop_then_lose_controller):
                cli.PauseGuardian(self.group, bound=0.25).pause()
            os._exit(2)
        os.close(write_fd)
        try:
            guardian = int(os.read(read_fd, 64))
            _, controller_status = os.waitpid(controller, 0)
            self.assertTrue(os.WIFSIGNALED(controller_status))
            _, guardian_status = os.waitpid(guardian, 0)
            self.assertEqual(0, guardian_status)
            self.assertFalse(self.group.stopped())
        finally:
            os.close(read_fd)
            self.assertEqual(0, libc.prctl(36, previous.value, 0, 0, 0))


unittest.main()
