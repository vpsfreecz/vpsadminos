"""Private acceptance of emitted reqsk code; no network or VM is started."""

import ast
import copy
import errno
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from unittest.mock import Mock, patch


operation_path, oracle_path, plan_path, validator_path = map(Path, sys.argv[1:])
operation = operation_path.read_text()
python_invocation = re.search(r"(/nix/store/[^\s]+/bin/python3) (/nix/store/[^\s]+-tcp-reqsk-operation.py)", operation)
assert python_invocation, "emitted Python invocation is missing"
python, source_path = python_invocation.groups()
source = Path(source_path).read_text()
compile(source, source_path, "exec")
tree = ast.parse(source, source_path)
# Execute the actual emitted definitions, excluding only the command-line entry.
entry = next(index for index, node in enumerate(tree.body) if isinstance(node, ast.If))
assert ast.get_source_segment(source, tree.body[entry]).startswith("if len(sys.argv) != 3:")
namespace = {}
exec(compile(ast.Module(body=tree.body[:entry], type_ignores=[]), source_path, "exec"), namespace)
assert "checkpoints = [progress.call(0)]" in oracle_path.read_text()
assert "checkpoints = [progress.call(-1)]" not in oracle_path.read_text()
payload = namespace["PAYLOAD"]
socket = namespace["socket"]


def exchange_case(family, sent, *, pending=None, error=0, writable=True,
                  exceptional=False, clock=(100, 101, 102), send_error=None,
                  mismatch=None):
    server, client, connection = Mock(), Mock(), Mock()
    server.getsockname.return_value = ("localhost", 1234)
    server.accept.return_value = (connection, ("localhost", 2345))
    client.gettimeout.return_value = 10
    client.getsockopt.return_value = error
    if isinstance(sent, BaseException):
        client.sendto.side_effect = sent
    else:
        client.sendto.return_value = sent
    client.sendall.side_effect = send_error
    connection.recv.return_value = b"bad" if mismatch == "server" else payload
    client.recv.return_value = b"bad" if mismatch == "client" else payload[::-1]
    # A short incorrect reply must terminate instead of repeating forever.
    if mismatch == "server":
        connection.recv.side_effect = [b"x" * len(payload)]
    if mismatch == "client":
        client.recv.side_effect = [b"x" * len(payload)]
    selected = ([], [client] if writable else [], [client] if exceptional else [])
    with patch.object(socket, "socket", side_effect=[server, client]), \
            patch.object(namespace["select"], "select", return_value=selected) as select_call, \
            patch.object(namespace["time"], "monotonic", side_effect=clock):
        try:
            namespace["exchange"](family, True)
        except (OSError, RuntimeError) as caught:
            assert pending is not None, caught
            assert isinstance(caught, pending), caught
        else:
            assert pending is None, "exchange incorrectly succeeded"
        client.sendto.assert_called_once_with(payload, socket.MSG_FASTOPEN, ("localhost", 1234))
        client.connect.assert_not_called()
        client.close.assert_called_once()
        server.close.assert_called_once()
        if server.accept.called:
            connection.close.assert_called_once()
        else:
            connection.close.assert_not_called()
        server.setsockopt.assert_any_call(socket.IPPROTO_TCP, socket.TCP_FASTOPEN, 8)
        if pending is None:
            expected_sent = 0 if isinstance(sent, BlockingIOError) else sent
            if expected_sent < len(payload):
                client.sendall.assert_called_once_with(payload[expected_sent:])
            else:
                client.sendall.assert_not_called()
            connection.sendall.assert_called_once_with(payload[::-1])
        if isinstance(sent, BlockingIOError) and sent.errno == errno.EINPROGRESS and clock[1] < 110:
            select_call.assert_called_once_with([], [client], [client], 110 - clock[1])
            client.getsockopt.assert_called_once_with(socket.SOL_SOCKET, socket.SO_ERROR)
        elif not isinstance(sent, BlockingIOError) or sent.errno != errno.EINPROGRESS:
            select_call.assert_not_called()


for family in (socket.AF_INET, socket.AF_INET6):
    for sent in (len(payload), 7, 0):
        exchange_case(family, sent)
    exchange_case(family, BlockingIOError(errno.EINPROGRESS, "pending"))
    exchange_case(family, BlockingIOError(errno.EINPROGRESS, "pending"),
                  writable=False, pending=TimeoutError)
    exchange_case(family, BlockingIOError(errno.EINPROGRESS, "pending"),
                  error=errno.ECONNREFUSED, pending=OSError)
    exchange_case(family, BlockingIOError(errno.EINPROGRESS, "pending"),
                  exceptional=True, pending=TimeoutError)
    exchange_case(family, BlockingIOError(errno.EAGAIN, "again"), pending=BlockingIOError)
    exchange_case(family, OSError(errno.EIO, "io"), pending=OSError)
    exchange_case(family, 7, send_error=OSError(errno.EPIPE, "pipe"), pending=OSError)
    for mismatch in ("server", "client"):
        exchange_case(family, 7, mismatch=mismatch, pending=RuntimeError)
    for clock in ((100, 110), (100, 111), (100, 101, 110)):
        exchange_case(family, BlockingIOError(errno.EINPROGRESS, "pending"),
                      clock=clock, pending=TimeoutError)
print("emitted IPv4/IPv6 Fast Open success/refusal matrix passed")


def run(args, **kwargs):
    return subprocess.run(args, text=True, capture_output=True, timeout=5, **kwargs)


def write_json(path, value):
    path.write_text(json.dumps(value))


with tempfile.TemporaryDirectory(prefix="reqsk-acceptance-") as temporary:
    work = Path(temporary)
    state = work / "operation"
    state.mkdir()
    assert operation.count("state_dir=/run/tcp-reqsk-migration-timer-lifetime-operation") == 1
    script = operation.replace("state_dir=/run/tcp-reqsk-migration-timer-lifetime-operation",
                               f"state_dir={state}")
    child = work / "child.py"
    assert script.count(str(source_path)) == 1
    script = script.replace(str(source_path), str(child))
    tool = work / "operation.sh"
    tool.write_text(script)
    (state / "count").write_text("0\n")
    child.write_text('raise RuntimeError("controlled reqsk child failure")\n')
    failed = run(["bash", str(tool), "worker"])
    assert failed.returncode != 0
    assert "controlled reqsk child failure" in failed.stderr
    assert (state / "count").read_text() == "0\n"
    assert not (state / "evidence").exists() and not (state / "status").exists()
    (state / "workload.log").write_text(failed.stderr)
    # Reap the known child before recording its dead PID; do not guess a PID.
    dead = subprocess.Popen([python, "-c", "pass"])
    dead.wait(timeout=5)
    (state / "pid").write_text(str(dead.pid))
    before = time.monotonic()
    refused = run(["bash", str(tool), "progress", "0"])
    assert refused.returncode != 0 and time.monotonic() - before < 5
    assert "controlled reqsk child failure" in refused.stderr
    assert "workload is not running" in refused.stderr
    (state / "pid").unlink()
    refused = run(["bash", str(tool), "progress", "0"])
    assert refused.returncode != 0 and "workload pid is missing" in refused.stderr
    assert "controlled reqsk child failure" in refused.stderr
    child.write_text('''from pathlib import Path
import sys
import time
state = Path(sys.argv[1]).parent
operation = int(sys.argv[2])
if operation > 1:
    (state / "waiting").touch()
    while not (state / "release").exists():
        time.sleep(0.01)
Path(sys.argv[1]).write_text(str(operation))
''')
    worker = subprocess.Popen(["bash", str(tool), "worker"], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True)
    try:
        (state / "pid").write_text(str(worker.pid))
        deadline = time.monotonic() + 3
        while not (state / "waiting").exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (state / "waiting").exists()
        assert (state / "count").read_text() == "1\n"
        progressed = run(["bash", str(tool), "progress", "0"])
        assert progressed.returncode == 0 and progressed.stdout == "operations=1\n"
        (state / "stop").touch()
        (state / "release").touch()
        stdout, stderr = worker.communicate(timeout=3)
        assert worker.returncode == 0, (stdout, stderr)
        assert (state / "count").read_text() == "2\n"
        assert (state / "evidence").read_text() == "2"
        assert (state / "status").read_text() == "status=ok\noperations=2\n"
    finally:
        if worker.poll() is None:
            worker.kill()
            worker.communicate(timeout=3)
    print("emitted worker/progress failure diagnostics and healthy count ordering passed")

    plan = json.loads(plan_path.read_text())
    selected = plan["sets"][0]
    members = selected["members"]
    row = next(row for row in plan["rows"] if row["oracleIds"] ==
               ["tcp-reqsk-migration-timer-operation-safety"])
    sha = "a" * 64
    capture = {
        "schemaVersion": 1, "rawBuildLogIdentity": "per-realization-only",
        "sourceRevision": plan["sourceRevision"], "flakeLockSha256": sha,
        "selectedSets": 1,
        "counts": {"plannedMembers": len(members), "capturedMembers": len(members)},
        "sets": [{"id": selected["id"], "members": []}],
    }
    for index, member in enumerate(members, 1):
        identity = dict.fromkeys(("closureSha256", "inputDigest", "inspectionSha256",
                                  "manifestSha256", "moduleSha256"), sha)
        identity.update({"flakeLockSha256": sha, "sourceRevision": plan["sourceRevision"],
                         "module": f"/nix/store/fixture-{index}/patch.ko",
                         "moduleName": f"lp_fixture_{index}",
                         "producer": f"/nix/store/fixture-{index}",
                         "targetId": "fixture-target", "vermagic": "6.12.113 SMP"})
        capture["sets"][0]["members"].append({"release": member["release"],
                                              "audit": {}, "identity": identity})
    capture_file = work / "capture.json"
    write_json(capture_file, capture)
    operations = 2 + 2 * len(members)
    families = []
    for family in ("ipv4", "ipv6"):
        families.append({"family": family, "counterSource": "/proc/self/net/netstat",
                         "counterScope": "process-network-namespace",
                         "namespace": {"source": "/proc/self/ns/net", "baseline": "net:[123]",
                                       "final": "net:[123]"},
                         "requestCount": 8,
                         "TCPMigrateReqSuccess": {"baseline": 10, "final": 18, "delta": 8},
                         "TCPMigrateReqFailure": {"baseline": 0, "final": 0, "delta": 0},
                         "acceptedCount": 8, "roundTripCount": 8})
    marker = {
        "schemaVersion": 1, "oracleId": row["id"], "rowId": row["rowId"],
        "setId": row["setId"], "platformId": row["platformId"],
        "runnerClass": row["runnerClass"], "release": selected["tipRelease"],
        "nativeRelease": "6.12.113",
        "identities": [member["identity"] for member in capture["sets"][0]["members"]],
        "workload": {"operations": operations, "checkpoints": list(range(1, operations)),
                     "ordinaryOperation": "IPv4 and IPv6 request migration timer lifecycle",
                     "ipv4": True, "ipv6": True, "syncookies": 2, "fastOpen": True,
                     "reuseportMigration": True, "listenerClose": True,
                     "timerCallbackMigration": {"schemaVersion": 1, "operation": operations,
                                                "families": families}},
        "forward": {"orderedReleases": [member["release"] for member in members], "replace": 0},
        "reverse": {"orderedReleases": ["6.12.113" if index == 0 else members[index-1]["release"]
                                         for index in reversed(range(len(members)))],
                    "modulesRemoved": True},
        "kernelHealth": "clean",
    }
    cases = {"positive": marker}
    for label in ("zero-native", "non-increasing", "missing-family", "migration-delta",
                  "round-trip", "fatal-noise", "fatal-log"):
        candidate = copy.deepcopy(marker)
        workload = candidate["workload"]
        migration = workload["timerCallbackMigration"]
        if label == "zero-native":
            workload["checkpoints"][0] = 0
        elif label == "non-increasing":
            workload["checkpoints"][1] = workload["checkpoints"][0]
        elif label == "missing-family":
            migration["families"].pop()
        elif label == "migration-delta":
            migration["families"][0]["TCPMigrateReqSuccess"].update(final=17, delta=7)
        elif label == "round-trip":
            migration["families"][1]["roundTripCount"] = 7
        elif label == "fatal-noise":
            candidate["kernelHealth"] = "warning"
        cases[label] = candidate
    for label, candidate in cases.items():
        result_state = work / label
        semantic_dir = result_state / "os-test-fixture"
        semantic_dir.mkdir(parents=True)
        (result_state / "runner.status").write_text("0\n")
        runner = result_state / "test.log"
        runner.write_text("1 tests successful\n" + ("WARNING: fixture\n" if label == "fatal-log" else ""))
        semantic = semantic_dir / "test-runner.log"
        semantic.write_text("VPSADMINOS_LIVEPATCH_ORACLE_RESULT " + json.dumps(candidate) + "\n")
        output = result_state / "result.json"
        result = run(["bash", str(validator_path), "--plan", str(plan_path),
                      "--capture", str(capture_file), "--row-id", row["rowId"],
                      "--state-dir", str(result_state), "--runner-log", str(runner),
                      "--semantic-log", str(semantic), "--runner-status", "0", "--output", str(output)])
        if label == "positive":
            assert result.returncode == 0, (result.stdout, result.stderr)
            assert json.loads(output.read_text())["accepted"] is True
        else:
            assert result.returncode != 0, label
            assert not output.exists(), label
    print("positive native validator evidence and all focused refusals passed")
