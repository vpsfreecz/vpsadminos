"""Synthetic controls for the real .120 affinity relation and host validator.

The named check supplies its actual through-.5 plan and rendered helper Ruby.
A private quick check may instead extract the literal method from the helper;
that mode is not evidence that Nix rendered the complete script or ran a guest.
"""

import argparse
import copy
import json
from pathlib import Path
import stat
import subprocess
import textwrap


AFFINITY = "container-affinity-operation-safety"
VALIDATOR = (
    "os/livepatches/batches/6.12.120/1/qualification/validators/"
    "container-affinity-short-mask.sh"
)
CONNTRACK = (
    "os/livepatches/batches/6.12.120/4/qualification/validators/"
    "conntrack-ipv6-fragment-reader.sh"
)
OPERATION = "native and compat host-sized self-affinity with exact nonempty mask"
CONNTRACK_ORACLE = "conntrack-ipv6-transport-operation-safety"
CONNTRACK_OPERATION = "valid IPv6 fragment reassembly with conntrack and nftables counter progress"
RELEASES = [f"6.12.120.{index}" for index in range(1, 6)]


def write_json(path, value):
    path.write_text(json.dumps(value, separators=(",", ":")))


def prefix(plan, capture, count):
    """Legacy synthetic prefixes retain the real row/oracle payloads and order."""
    plan, capture = copy.deepcopy((plan, capture))
    selected = plan["sets"][0]
    old_id = selected["id"]
    selected["members"] = selected["members"][:count]
    selected["id"] = selected["tipRelease"] = f"6.12.120.{count}"
    # Only affinity exists before .4; do not invent a conntrack legacy row.
    if count < 4:
        selected["oracles"] = [o for o in selected["oracles"] if o["id"] == AFFINITY]
        selected["oracleIds"] = [AFFINITY]
        plan["rows"] = [
            r for r in plan["rows"] if r["scope"] == "set" or r["id"] == AFFINITY
        ]
        plan["coverage"] = [c for c in plan["coverage"] if c["oracleId"] == AFFINITY]
    for row in plan["rows"] + plan["coverage"]:
        row["setId"] = selected["id"]
        assert row["rowId"].startswith(old_id + "--")
        row["rowId"] = selected["id"] + row["rowId"][len(old_id):]
    plan["releases"] = plan["releases"][:count]
    captured = capture["sets"][0]
    captured["id"] = selected["id"]
    captured["members"] = captured["members"][:count]
    recount(plan, capture)
    return plan, capture


def recount(plan, capture):
    plan["matrix"] = {
        "include": [
            {k: row[k] for k in (
                "expectedOutcome", "profileId", "rowId", "runnerClass", "setId", "timeoutClass"
            )}
            for row in plan["rows"]
        ]
    }
    plan["counts"].update(
        catalogReleases=len(plan["releases"]),
        normalizedReleases=len(plan["releases"]),
        plannedMembers=len(plan["sets"][0]["members"]),
        requiredProfilePlatformTuples=sum(r["scope"] == "set" for r in plan["rows"]),
        activeOracles=len(plan["sets"][0]["oracles"]),
        coverageTuples=len(plan["coverage"]),
        plannedRows=len(plan["rows"]),
        matrixRows=len(plan["rows"]),
    )
    capture["counts"] = {
        "plannedMembers": len(plan["sets"][0]["members"]),
        "capturedMembers": len(capture["sets"][0]["members"]),
    }


def affinity_row(plan, oracle=AFFINITY):
    rows = [r for r in plan["rows"] if r["scope"] == "fix" and r["id"] == oracle]
    assert len(rows) == 1
    return rows[0]


def marker_for(plan, capture, oracle=AFFINITY):
    selected = plan["sets"][0]
    row = affinity_row(plan, oracle)
    releases = [m["release"] for m in selected["members"]]
    reverse = [
        {
            "removedRelease": releases[index],
            "release": releases[index - 1] if index else selected["kernelVersion"],
            "moduleRemoved": True,
        }
        for index in range(len(releases) - 1, -1, -1)
    ]
    return {
        "schemaVersion": 1, "oracleId": oracle,
        **{k: row[k] for k in ("rowId", "setId", "platformId", "runnerClass")},
        "release": selected["tipRelease"], "nativeRelease": selected["kernelVersion"],
        "memberReleases": releases,
        "identities": copy.deepcopy([m["identity"] for m in capture["sets"][0]["members"]]),
        "workload": {
            "operations": 1 + 2 * len(releases),
            "ordinaryOperation": OPERATION if oracle == AFFINITY else CONNTRACK_OPERATION,
            "checkpoints": list(range(1, 2 + 2 * len(releases))),
        },
        "forward": {
            "orderedReleases": list(releases), "replace": 0,
            "boundaries": [
                {"release": r, "enabled": 1, "transition": 0, "replace": 0}
                for r in releases
            ],
        },
        "reverse": {
            "orderedReleases": [b["release"] for b in reverse],
            "modulesRemoved": True, "boundaries": reverse,
        },
        "kernelHealth": "clean",
    }


def relation_method(source):
    lines = source.splitlines()
    signature = "def validate_affinity_capture_relation(row, plan_set, captured_set)"
    starts = [i for i, line in enumerate(lines) if line.lstrip() == signature]
    assert len(starts) == 1, "helper relation must have one literal definition"
    start = starts[0]
    indent = lines[start][:-len(signature)]
    end = next(i for i in range(start + 1, len(lines)) if lines[i] == indent + "end")
    following = next(line.strip() for line in lines[end + 1:] if line.strip())
    assert following.startswith("expected_qualification = "), "relation boundary changed"
    method = textwrap.dedent("\n".join(lines[start:end + 1]))
    assert "${" not in method, "isolated relation contains Nix interpolation"
    return method


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True, type=Path)
    parser.add_argument("--plan", required=True, type=Path)
    parser.add_argument("--capture", required=True, type=Path)
    parser.add_argument("--work-dir", required=True, type=Path)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--oracle-script", type=Path)
    source.add_argument("--helper-source", type=Path)
    parser.add_argument("--ruby", default="ruby")
    parser.add_argument("--bash", default="bash")
    args = parser.parse_args()
    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=False)
    repo = args.repo.resolve()
    plan, capture = json.loads(args.plan.read_text()), json.loads(args.capture.read_text())
    assert len(plan["sets"]) == len(capture["sets"]) == 1
    assert plan["sets"][0]["id"] == "6.12.120.5"
    assert [m["release"] for m in plan["sets"][0]["members"]] == RELEASES
    assert len(plan["rows"]) == 10 and sum(r["scope"] == "set" for r in plan["rows"]) == 8
    validators = {r["validator"] for r in plan["rows"] if r["scope"] == "fix"}
    assert validators == {VALIDATOR, CONNTRACK}
    for relative in sorted(validators):
        path = repo / relative
        mode = path.lstat().st_mode
        assert stat.S_ISREG(mode) and stat.S_IMODE(mode) == 0o755, relative
        subprocess.run([args.bash, "-n", str(path)], check=True)
    source = args.oracle_script or args.helper_source
    if args.oracle_script:
        subprocess.run([args.ruby, "-c", str(source)], check=True)
    relation = work / "relation.rb"
    relation.write_text("require 'json'\n" + relation_method(source.read_text()) + "\n" + """
        begin
          row, plan_set, captured_set = JSON.parse(File.read(ARGV.fetch(0)))
          validate_affinity_capture_relation(row, plan_set, captured_set)
          puts JSON.generate(accepted: true)
        rescue => error
          warn error.message
          exit 1
        end
    """)
    subprocess.run([args.ruby, "-c", str(relation)], check=True)
    results = []

    def ruby_case(name, p, c, error=None):
        fixture = work / (name + "-relation.json")
        write_json(fixture, [affinity_row(p), p["sets"][0], c["sets"][0]])
        result = subprocess.run([args.ruby, str(relation), str(fixture)], capture_output=True, text=True)
        if error is None:
            assert result.returncode == 0 and json.loads(result.stdout) == {"accepted": True}, (name, result)
            assert not result.stderr, (name, result.stderr)
        else:
            assert result.returncode == 1 and not result.stdout, (name, result)
            assert result.stderr.strip().startswith(error), (name, result.stderr, error)
        results.append({"case": name, "boundary": "Ruby relation", "exit": result.returncode})

    def host_case(name, p, c, marker=None, error=None, oracle=AFFINITY):
        row = affinity_row(p, oracle)
        state = work / name
        state.mkdir()
        pfile, cfile = state / "plan.json", state / "capture.json"
        write_json(pfile, p)
        write_json(cfile, c)
        (state / "runner.status").write_text("0\n")
        (state / "test.log").write_text("1 tests successful\n")
        semantic = state / "os-test-affinity" / "test-runner.log"
        semantic.parent.mkdir()
        semantic.write_text("VPSADMINOS_LIVEPATCH_ORACLE_RESULT " + json.dumps(marker or marker_for(p, c, oracle)) + "\n")
        output = state / "result.json"
        if error == (1, ""):
            # Pin silent jq refusals beyond canonical input admission, not an earlier error.
            context = subprocess.run([
                args.bash, "-c", 'source "$1"; livepatch_context "$2" "$3" "$4" >/dev/null',
                "context-check", str(repo / "tools/livepatch/qualification-context.sh"),
                str(pfile), str(cfile), affinity_row(p)["rowId"],
            ], capture_output=True, text=True)
            assert context.returncode == 0 and not context.stderr, (name, context)
        result = subprocess.run([
            str(repo / row["validator"]), "--plan", str(pfile), "--capture", str(cfile),
            "--row-id", row["rowId"], "--state-dir", str(state),
            "--runner-log", str(state / "test.log"), "--semantic-log", str(semantic),
            "--runner-status", "0", "--output", str(output),
        ], capture_output=True, text=True)
        if error is None:
            assert result.returncode == 0 and not result.stderr, (name, result)
            receipt = json.loads(output.read_text())
            assert receipt["schemaVersion"] == 1 and receipt["accepted"] is True
            assert receipt["rowId"] == row["rowId"] and receipt["setId"] == p["sets"][0]["id"]
            assert receipt["validator"]["id"] == oracle and receipt["validator"]["status"] == "accepted"
            assert receipt["validator"]["members"] == [m["release"] for m in p["sets"][0]["members"]]
            assert len(receipt["validator"]["checkpoints"]) == 1 + 2 * len(p["sets"][0]["members"])
        else:
            code, diagnostic = error
            assert result.returncode == code and not output.exists(), (name, result, output.exists())
            assert not result.stdout, (name, result.stdout)
            if diagnostic:
                assert diagnostic in result.stderr, (name, result.stderr, diagnostic)
            else:
                # The unchanged jq semantic predicates refuse with exit 1 and no diagnostic.
                assert not result.stderr, (name, result.stderr)
        results.append({"case": name, "boundary": "direct executable validator", "exit": result.returncode})

    for count in (1, 2, 5):
        p, c = prefix(plan, capture, count)
        assert len(p["rows"]) == (9 if count < 4 else 10)
        ruby_case(f"legacy-or-tip-{count}", p, c)
        host_case(f"legacy-or-tip-{count}", p, c)
    host_case("conntrack-mode-entry-tip-5", plan, capture, oracle=CONNTRACK_ORACLE)
    for count in (3, 4):
        p, c = prefix(plan, capture, count)
        ruby_case(f"unsupported-{count}", p, c, f"unsupported affinity fixture set 6.12.120.{count}")
        host_case(f"unsupported-{count}", p, c, error=(1, f"unsupported affinity fixture set: 6.12.120.{count}"))
    # A synthetic future member is only a refusal control, not catalog/producer support.
    p, c = copy.deepcopy((plan, capture))
    for values in (p["sets"][0]["members"], p["releases"], c["sets"][0]["members"]):
        extra = copy.deepcopy(values[-1])
        extra["release"] = "6.12.120.6"
        values.append(extra)
    p["sets"][0]["members"][-1].update(releaseOrdinal=6, predecessorRelease="6.12.120.5")
    for item in [p["sets"][0], c["sets"][0]]:
        item["id"] = "6.12.120.6"
    p["sets"][0]["tipRelease"] = "6.12.120.6"
    for row in p["rows"] + p["coverage"]:
        row["setId"] = "6.12.120.6"
        row["rowId"] = row["rowId"].replace("6.12.120.5--", "6.12.120.6--", 1)
    recount(p, c)
    ruby_case("unsupported-future", p, c, "unsupported affinity fixture set 6.12.120.6")
    host_case("unsupported-future", p, c, error=(1, "unsupported affinity fixture set: 6.12.120.6"))

    for name, diagnostic in (
        ("truncated-capture", "capture member count does not match plan"),
        ("reordered-capture", "capture member release does not match plan"),
    ):
        c = copy.deepcopy(capture)
        if name.startswith("truncated"):
            c["sets"][0]["members"].pop()
        else:
            c["sets"][0]["members"][:2] = reversed(c["sets"][0]["members"][:2])
        ruby_case(name, plan, c, diagnostic)
        host_case(name, plan, c, error=(5, "invalid canonical capture relation"))
    for name, field, value, diagnostic in (
        ("wrong-ordinal", "releaseOrdinal", 9, "planned member ordinal is not contiguous"),
        ("wrong-predecessor", "predecessorRelease", None, "planned member predecessor is inconsistent"),
    ):
        p = copy.deepcopy(plan)
        p["sets"][0]["members"][1][field] = value
        ruby_case(name, p, capture, diagnostic)
        host_case(name, p, capture, error=(1, ""))
    mutations = {
        "stale-marker": lambda m: m.update(release="6.12.120.2"),
        "wrong-identity": lambda m: m["identities"][0].update(moduleSha256="0" * 64),
        "wrong-operation": lambda m: m["workload"].update(ordinaryOperation="short-mask"),
        "wrong-checkpoints": lambda m: m["workload"]["checkpoints"].pop(),
        "wrong-forward": lambda m: m["forward"]["orderedReleases"].reverse(),
        "wrong-reverse": lambda m: m["reverse"]["boundaries"][0].update(moduleRemoved=False),
    }
    for name, mutate in mutations.items():
        marker = marker_for(plan, capture)
        mutate(marker)
        host_case(name, plan, capture, marker=marker, error=(1, ""))
    write_json(work / "results.json", results)
    print(f"PASS {len(results)} synthetic controls; .1/.2/.5 checkpoints 3/5/11; selected validator modes 0755")


if __name__ == "__main__":
    main()
