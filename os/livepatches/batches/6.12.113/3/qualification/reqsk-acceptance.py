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
    def run_validator_case(label, plan_file, capture_path, candidate, *, accepted, fatal_log=False):
        result_state = work / label
        semantic_dir = result_state / "os-test-fixture"
        semantic_dir.mkdir(parents=True)
        (result_state / "runner.status").write_text("0\n")
        runner = result_state / "test.log"
        runner.write_text("1 tests successful\n" + ("WARNING: fixture\n" if fatal_log else ""))
        semantic = semantic_dir / "test-runner.log"
        semantic.write_text("VPSADMINOS_LIVEPATCH_ORACLE_RESULT " + json.dumps(candidate) + "\n")
        output = result_state / "result.json"
        result = run(["bash", str(validator_path), "--plan", str(plan_file),
                      "--capture", str(capture_path), "--row-id", row["rowId"],
                      "--state-dir", str(result_state), "--runner-log", str(runner),
                      "--semantic-log", str(semantic), "--runner-status", "0", "--output", str(output)])
        if accepted:
            assert result.returncode == 0, (result.stdout, result.stderr)
            assert json.loads(output.read_text())["accepted"] is True
        else:
            assert result.returncode != 0, (label, result.stdout, result.stderr)
            assert not output.exists(), label

    for label, candidate in cases.items():
        run_validator_case(label, plan_path, capture_file, candidate,
                           accepted=label == "positive", fatal_log=label == "fatal-log")

    two_plan = copy.deepcopy(plan)
    foreign_set = copy.deepcopy(selected)
    foreign_set.update(id="6.12.48.1", kernelVersion="6.12.48", tipRelease="6.12.48.1",
                       oracleIds=[], oracles=[])
    foreign_member = copy.deepcopy(selected["members"][0])
    foreign_member.update(kernelVersion="6.12.48", release="6.12.48.1", releaseOrdinal=1,
                          predecessorRelease=None)
    foreign_set["members"] = [foreign_member]
    foreign_rows = []
    for source_row in plan["rows"]:
        if source_row["scope"] != "set":
            continue
        foreign_row = copy.deepcopy(source_row)
        foreign_row["setId"] = foreign_set["id"]
        foreign_row["rowId"] = foreign_set["id"] + "--" + source_row["rowId"].split("--", 1)[1]
        foreign_rows.append(foreign_row)
    foreign_release = copy.deepcopy(plan["releases"][0])
    foreign_release.update(kernelVersion="6.12.48", release="6.12.48.1", releaseOrdinal=1)
    two_plan["sets"].insert(0, foreign_set)
    two_plan["releases"].insert(0, foreign_release)
    two_plan["rows"] = foreign_rows + two_plan["rows"]
    two_plan["matrix"]["include"] = [{key: value for key, value in foreign_row.items()
                                        if key in ("expectedOutcome", "profileId", "rowId",
                                                   "runnerClass", "setId", "timeoutClass")}
                                       for foreign_row in foreign_rows] + two_plan["matrix"]["include"]
    two_plan["selectedSets"] = len(two_plan["sets"])
    two_plan["counts"].update(
        catalogReleases=len(two_plan["releases"]),
        normalizedReleases=len(two_plan["releases"]),
        plannedMembers=sum(len(item["members"]) for item in two_plan["sets"]),
        requiredProfilePlatformTuples=sum(item["scope"] == "set" for item in two_plan["rows"]),
        activeOracles=sum(len(item["oracleIds"]) for item in two_plan["sets"]),
        plannedRows=len(two_plan["rows"]),
        matrixRows=len(two_plan["matrix"]["include"]),
    )
    two_plan_file = work / "two-plan.json"
    write_json(two_plan_file, two_plan)

    foreign_identity = copy.deepcopy(capture["sets"][0]["members"][0]["identity"])
    foreign_identity.update(module="/nix/store/foreign-fixture/patch.ko",
                            moduleName="lp_foreign_fixture",
                            producer="/nix/store/foreign-fixture",
                            targetId="foreign-fixture-target", vermagic="6.12.48 SMP")
    foreign_capture_set = {"id": foreign_set["id"], "members": [{
        "release": foreign_member["release"], "audit": {}, "identity": foreign_identity,
    }]}
    two_capture = copy.deepcopy(capture)
    two_capture["sets"].insert(0, foreign_capture_set)
    two_capture["selectedSets"] = len(two_capture["sets"])
    two_capture["counts"] = {
        "plannedMembers": two_plan["counts"]["plannedMembers"],
        "capturedMembers": sum(len(item["members"]) for item in two_capture["sets"]),
    }
    two_capture_file = work / "two-capture.json"
    write_json(two_capture_file, two_capture)
    run_validator_case("two-set-positive", two_plan_file, two_capture_file, marker, accepted=True)

    row_file = work / "two-row.json"
    write_json(row_file, row)
    preflight = work / "reqsk-multi-preflight.rb"
    preflight.write_text(r'''require 'json'

class PreflightExpectation
  def initialize(value)
    @value = value
  end

  def to(matcher)
    raise "preflight expectation failed: #{@value.inspect}" unless matcher.call(@value)
  end
end

def expect(value)
  PreflightExpectation.new(value)
end

def eq(expected)
  ->(actual) { actual == expected }
end

class FirstMachineOperation < StandardError; end
class FirstMachineSentinel
  def succeeds(*)
    raise FirstMachineOperation, 'first machine operation reached'
  end
end

@plan = JSON.parse(File.binread(ARGV.fetch(1)))
@capture = JSON.parse(File.binread(ARGV.fetch(2)))
Object.const_set(:ROW, JSON.parse(File.binread(ARGV.fetch(3))))
def machine
  @machine ||= FirstMachineSentinel.new
end

oracle = File.binread(ARGV.fetch(0))
raise 'request-socket first machine boundary is missing or duplicated' unless
  oracle.scan("\nvendor = machine.succeeds").length == 1
begin
  eval(oracle, TOPLEVEL_BINDING, ARGV.fetch(0))
rescue FirstMachineOperation => error
  raise unless error.message == 'first machine operation reached'
else
  raise 'request-socket selector did not stop at the first machine operation'
end
puts 'request-socket target-second multi-set preflight reached the first machine operation'
''')
    rendered_preflight = run(["ruby", str(preflight), str(oracle_path), str(two_plan_file),
                              str(two_capture_file), str(row_file)])
    assert rendered_preflight.returncode == 0, (rendered_preflight.stdout,
                                                 rendered_preflight.stderr)

    document_cases = {}
    candidate = copy.deepcopy(two_plan)
    candidate["sets"].pop()
    document_cases["two-set-missing-plan-set"] = (candidate, two_capture)
    candidate = copy.deepcopy(two_plan)
    candidate["sets"].append(copy.deepcopy(selected))
    document_cases["two-set-duplicate-plan-set"] = (candidate, two_capture)
    candidate = copy.deepcopy(two_capture)
    candidate["sets"].pop()
    document_cases["two-set-missing-capture-set"] = (two_plan, candidate)
    candidate = copy.deepcopy(two_capture)
    candidate["sets"].append(copy.deepcopy(capture["sets"][0]))
    document_cases["two-set-duplicate-capture-set"] = (two_plan, candidate)
    candidate = copy.deepcopy(two_plan)
    next(item for item in candidate["rows"] if item["rowId"] == row["rowId"])["setId"] = foreign_set["id"]
    next(item for item in candidate["matrix"]["include"]
         if item["rowId"] == row["rowId"])["setId"] = foreign_set["id"]
    document_cases["two-set-wrong-row-set"] = (candidate, two_capture)
    candidate = copy.deepcopy(two_plan)
    duplicate = copy.deepcopy(next(item for item in candidate["rows"] if item["rowId"] == row["rowId"]))
    duplicate["rowId"] += "-duplicate"
    candidate["rows"].append(duplicate)
    candidate["matrix"]["include"].append({key: value for key, value in duplicate.items()
                                             if key in ("expectedOutcome", "profileId", "rowId",
                                                        "runnerClass", "setId", "timeoutClass")})
    candidate["counts"]["plannedRows"] += 1
    candidate["counts"]["matrixRows"] += 1
    document_cases["two-set-duplicate-row"] = (candidate, two_capture)
    candidate = copy.deepcopy(two_plan)
    candidate["counts"]["plannedMembers"] -= 1
    document_cases["two-set-stale-plan-count"] = (candidate, two_capture)
    candidate = copy.deepcopy(two_capture)
    candidate["counts"]["capturedMembers"] -= 1
    document_cases["two-set-stale-capture-count"] = (two_plan, candidate)

    for label, (case_plan, case_capture) in document_cases.items():
        case_plan_file = work / f"{label}-plan.json"
        case_capture_file = work / f"{label}-capture.json"
        write_json(case_plan_file, case_plan)
        write_json(case_capture_file, case_capture)
        run_validator_case(label, case_plan_file, case_capture_file, marker, accepted=False)
    print("positive native validator evidence and all focused refusals passed")
