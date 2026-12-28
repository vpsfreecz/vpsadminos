#!/usr/bin/env bash

set -euo pipefail

repository_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)
validator=${1:-$repository_root/tools/livepatch/validate-generic-result.sh}
verifier=${2:-$repository_root/tools/livepatch/verify.sh}
ruby=${3:-ruby}
generic_template=${4:-$repository_root/tests/suite/kernel/livepatch-set.nix}
python=${5:-python3}
workload_source=${6:-$repository_root/tests/suite/kernel/livepatch-set/workload.nix}
workload_executable=${7-}
profile_runner=${8-}
profile_store_config=${9-}
profile_fixture=${10:-$repository_root/tools/livepatch/tests/profile-fixture.sh}
reverse_fixture=${11:-$repository_root/tools/livepatch/tests/reverse-fixture.sh}
if [[ -z "$workload_executable" || ! -f "$workload_executable" || -L "$workload_executable" || ! -x "$workload_executable" ]]; then
  echo 'generated livepatch workload executable is required' >&2
  exit 1
fi
if [[ -z "$profile_runner" || ! -f "$profile_runner" || -L "$profile_runner" || ! -x "$profile_runner" ]]; then
  echo 'livepatch profile runner is required' >&2
  exit 1
fi
if [[ "$profile_store_config" != /nix/store/* || ! -f "$profile_store_config" || -L "$profile_store_config" ]]; then
  echo 'Nix-supplied livepatch profile config is required' >&2
  exit 1
fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT HUP INT TERM

dimensions='["cpu","scheduler","forkExec","cgroupMigration","loopbackNetwork","filesystemIntegrity"]'
counters_one='{"cpu":1,"scheduler":1,"forkExec":1,"cgroupMigration":1,"loopbackNetwork":1,"filesystemIntegrity":1}'
counters_two='{"cpu":2,"scheduler":2,"forkExec":2,"cgroupMigration":2,"loopbackNetwork":2,"filesystemIntegrity":2}'
counters_three='{"cpu":3,"scheduler":3,"forkExec":3,"cgroupMigration":3,"loopbackNetwork":3,"filesystemIntegrity":3}'

jq -n \
  --argjson dimensions "$dimensions" \
  --argjson one "$counters_one" \
  --argjson two "$counters_two" \
  --argjson three "$counters_three" '
  def row($id; $profile; $role): {
    rowId: $id,
    setId: "6.12.113.1",
    profileId: $profile,
    role: $role,
    scope: "set",
    testAdapter: "kernel/livepatch-set",
    template: "kernel/livepatch-set",
    timeoutClass: "synthetic",
    expectedOutcome: "success",
    validator: "builtin/generic-livepatch-safety-v1",
    oracleIds: [],
    oracleShard: "none",
    runnerClass: "amd-livepatch",
    supported: true,
    platform: {id: "amd", runnerClass: "amd-livepatch", supported: true},
    aging: (
      if $role == "aged-transition" then {
        evidenceClass: "development-short",
        dwellSeconds: 300,
        developmentDwellSeconds: 300,
        releaseDwellSeconds: 1800,
        checkpointSeconds: 60
      } else null end
    )
  };
  [
    row("generic-aged-amd"; "set/vendor-aged-transition"; "aged-transition"),
    row("generic-lifecycle-amd"; "set/vendor-lifecycle"; "lifecycle"),
    row("generic-busy-amd"; "set/vendor-busy-transition"; "busy-transition"),
    row("generic-failure-amd"; "set/vendor-failure-recovery"; "failure-recovery")
  ] as $rows
  | {
      schemaVersion: 1,
      dormant: false,
      selectedSets: 1,
      sourceRevision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      system: "x86_64-linux",
      releases: [{release: "6.12.113.1", kernelVersion: "6.12.113", payloadRevision: 1, releaseOrdinal: 1}],
      sets: [{
        id: "6.12.113.1",
        kernelVersion: "6.12.113",
        targetRequirements: {kernelVersion: "6.12.113", kernelBuildRevision: 1,
          mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"},
        tipRelease: "6.12.113.1",
        oracleIds: [],
        oracles: [],
        members: [{
          release: "6.12.113.1",
          kernelVersion: "6.12.113",
          payloadRevision: 1,
          releaseOrdinal: 1,
          predecessorRelease: null,
          producerAttr: "synthetic",
          fixIds: ["synthetic"],
          oracleIds: []
        }]
      }],
      rows: $rows,
      coverage: [],
      matrix: {include: ($rows | map({rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}))},
      counts: {
        catalogReleases: 1,
        normalizedReleases: 1,
        plannedMembers: 1,
        requiredProfilePlatformTuples: 4,
        activeOracles: 0,
        coverageTuples: 0,
        plannedRows: 4,
        matrixRows: 4
      }
    }
' >"$work/plan.json"

jq -c '
  (.rows[] | select(.role == "aged-transition") | .aging.evidenceClass) = "release"
  | (.rows[] | select(.role == "aged-transition") | .aging.dwellSeconds) = 1800
' "$work/plan.json" >"$work/plan-release.json"

jq -n '{
  schemaVersion: 1,
  sourceRevision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  flakeLockSha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  rawBuildLogIdentity: "per-realization-only",
  selectedSets: 1,
  counts: {plannedMembers: 1, capturedMembers: 1},
  sets: [{
    id: "6.12.113.1",
    members: [{
      release: "6.12.113.1",
      identity: {
        producer: "/nix/store/00000000000000000000000000000000-synthetic-producer",
        module: "/nix/store/00000000000000000000000000000000-synthetic-producer/synthetic.ko",
        moduleName: "synthetic_livepatch",
        moduleSha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        targetId: "synthetic-target",
        inputDigest: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
        manifestSha256: "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
        inspectionSha256: "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
        closureSha256: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
        vermagic: "6.12.113 synthetic",
        sourceRevision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        flakeLockSha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      },
      audit: {
        deriver: "/nix/store/00000000000000000000000000000000-synthetic-producer.drv",
        requisites: ["/nix/store/00000000000000000000000000000000-synthetic-producer"],
        expectedInspectionSha256: "1111111111111111111111111111111111111111111111111111111111111111",
        frameworkSha256: "2222222222222222222222222222222222222222222222222222222222222222",
        generatedHeaderSha256: "3333333333333333333333333333333333333333333333333333333333333333",
        changedObjectsSha256: "4444444444444444444444444444444444444444444444444444444444444444",
        buildLogSha256: "5555555555555555555555555555555555555555555555555555555555555555",
        buildLogIdentity: "per-realization-only"
      }
    }]
  }]
}' >"$work/capture.json"

jq -e '
  (.sets[0].members[0] | keys | sort) == ["audit", "identity", "release"]
  and (.sets[0].members[0] | has("kernelVersion") | not)
  and (.sets[0].members[0].identity | keys | sort) == [
    "closureSha256", "flakeLockSha256", "inputDigest", "inspectionSha256",
    "manifestSha256", "module", "moduleName", "moduleSha256", "producer",
    "sourceRevision", "targetId", "vermagic"
  ]
  and (.sets[0].members[0].audit | keys | sort) == [
    "buildLogIdentity", "buildLogSha256", "changedObjectsSha256", "deriver",
    "expectedInspectionSha256", "frameworkSha256", "generatedHeaderSha256",
    "requisites"
  ]
' "$work/capture.json" >/dev/null

# Exercise the real owning selectors with the same exact canonical bytes.
context_nix=$(readlink -e -- "${12:-$repository_root/tests/lib/livepatch-context.nix}")
context_shell=${13:-$repository_root/tools/livepatch/qualification-context.sh}
source "$context_shell"
context_case() {
  local label=$1 expected=$2 selected_plan=$3 selected_capture=$4 selected_row=$5
  local shell_status=0 nix_status=0
  livepatch_context "$selected_plan" "$selected_capture" "$selected_row" \
    >"$work/context-$label.shell" 2>"$work/context-$label.shell-err" || shell_status=$?
  CONTEXT_NIX="$context_nix" CONTEXT_PLAN="$selected_plan" CONTEXT_CAPTURE="$selected_capture" \
    CONTEXT_ROW="$selected_row" nix --extra-experimental-features nix-command eval --store dummy:// --json --impure --expr '
      import (builtins.toPath (builtins.getEnv "CONTEXT_NIX")) {
        planJson = builtins.readFile (builtins.getEnv "CONTEXT_PLAN");
        captureJson = builtins.readFile (builtins.getEnv "CONTEXT_CAPTURE");
        rowId = builtins.getEnv "CONTEXT_ROW";
      }
    ' >"$work/context-$label.nix" 2>"$work/context-$label.nix-err" || nix_status=$?
  if [[ "$expected" == accept ]]; then
    if ((shell_status || nix_status)); then
      cat "$work/context-$label.shell-err" "$work/context-$label.nix-err" >&2
      echo "context acceptance failed: $label" >&2
      exit 1
    fi
    diff -u <(jq -S . "$work/context-$label.shell") <(jq -S . "$work/context-$label.nix")
    jq -e --arg planSha "$(sha256sum "$selected_plan" | cut -d' ' -f1)" \
      --arg captureSha "$(sha256sum "$selected_capture" | cut -d' ' -f1)" '
        .bindings.planSha256 == $planSha and .bindings.captureSha256 == $captureSha
      ' "$work/context-$label.shell" >/dev/null
  else
    ((shell_status && nix_status)) || { echo "context mutation accepted: $label" >&2; exit 1; }
    [[ ! -s "$work/context-$label.shell" ]]
  fi
}

context_case single accept "$work/plan.json" "$work/capture.json" generic-lifecycle-amd
jq '
  . as $original
  | .sets[0].members = [range(1;6) | . as $ordinal | $original.sets[0].members[0]
      | .release = ("6.12.113." + ($ordinal | tostring)) | .releaseOrdinal = $ordinal
      | .predecessorRelease = (if $ordinal == 1 then null else "6.12.113." + (($ordinal - 1) | tostring) end)]
  | .sets[0].id = "6.12.113.5" | .sets[0].tipRelease = "6.12.113.5"
  | .rows |= map(.setId = "6.12.113.5")
  | ($original.sets[0] | .id = "6.12.48.1" | .tipRelease = .id | .kernelVersion = "6.12.48"
      | .targetRequirements.kernelVersion = .kernelVersion
      | .members[0].release = .id | .members[0].kernelVersion = .kernelVersion) as $other
  | .sets = [$other] + .sets
  | .rows = ($original.rows | map(.rowId = ("other-" + .rowId) | .setId = $other.id)) + .rows
  | .selectedSets = 2
  | .releases = [.sets[].members[] | {release, kernelVersion, payloadRevision, releaseOrdinal}]
  | .matrix.include = [.rows[] | {rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}]
  | .counts.catalogReleases = 6 | .counts.normalizedReleases = 6 | .counts.plannedMembers = 6
  | .counts.requiredProfilePlatformTuples = 8 | .counts.plannedRows = 8 | .counts.matrixRows = 8
' "$work/plan.json" >"$work/context-plan.json"
jq --slurpfile plan "$work/context-plan.json" '
  .sets[0].members[0] as $member
  | .selectedSets = 2 | .counts.plannedMembers = 6 | .counts.capturedMembers = 6
  | .sets = [$plan[0].sets[] | {id, members: [.members[] | .release as $release
      | $member | .release = $release]}]
' "$work/capture.json" >"$work/context-capture.json"
context_case target-second accept "$work/context-plan.json" "$work/context-capture.json" generic-lifecycle-amd
# Add declared targeted oracles to exercise descriptor/platform/coverage relations.
jq '
  .sets |= map(. as $set
    | {id: ("oracle-" + .kernelVersion), fixId: "fixture-fix", role: "operation-safety", scope: "fix",
       platforms: ["amd"], testAdapter: "fixture.nix", validator: "fixture.sh"} as $oracle
    | .oracles = [$oracle] | .oracleIds = [$oracle.id])
  | . as $plan
  | .rows += [.sets[] | . as $set | .oracles[] | . as $oracle | $plan.rows[0] + $oracle + {
      rowId: ("fix-" + $set.id), setId: $set.id, profileId: ("fix/" + $oracle.fixId + "/" + $oracle.id),
      template: "kernel/livepatch-fix", oracleIds: [$oracle.id], oracleShard: $oracle.id, platformId: "amd"}]
  | .coverage = [.rows[] | select(.scope == "fix") | {rowId, setId, profileId, platformId, oracleId: .id}]
  | .matrix.include = [.rows[] | {rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}]
  | .counts.activeOracles = 2 | .counts.coverageTuples = 2 | .counts.plannedRows = 10 | .counts.matrixRows = 10
' "$work/context-plan.json" >"$work/context-fix-plan.json"
context_case fix-target-second accept "$work/context-fix-plan.json" "$work/context-capture.json" fix-6.12.113.5
context_fix_refuse() {
  local label=$1 filter=$2
  jq "$filter" "$work/context-fix-plan.json" >"$work/context-mutated-plan.json"
  context_case "$label" refuse "$work/context-mutated-plan.json" "$work/context-capture.json" fix-6.12.113.5
}
context_fix_refuse missing-oracle '.sets[1].oracles = []'
context_fix_refuse wrong-oracle-binding '(.rows[] | select(.rowId == "fix-6.12.113.5") | .oracleIds) = ["foreign-oracle"]'
context_fix_refuse wrong-oracle-platform '.sets[1].oracles[0].platforms = ["intel"]'
context_fix_refuse wrong-oracle-adapter '.sets[1].oracles[0].testAdapter = "foreign.nix"'
context_fix_refuse wrong-oracle-coverage '.coverage[1].rowId = "foreign-row"'
context_fix_refuse missing-oracle-row '
  .rows |= map(select(.rowId != "fix-6.12.48.1"))
  | .coverage |= map(select(.setId != "6.12.48.1"))
  | .matrix.include = [.rows[] | {rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}]
  | .counts.coverageTuples = 1 | .counts.plannedRows = 9 | .counts.matrixRows = 9'
context_case other-target accept "$work/context-plan.json" "$work/context-capture.json" other-generic-lifecycle-amd
[[ $(jq '.planSet.members | length' "$work/context-target-second.shell") -eq 5 ]]
[[ $(jq '.capturedSet.members | length' "$work/context-other-target.shell") -eq 1 ]]

context_plan_refuse() {
  local label=$1 filter=$2 row=${3:-generic-lifecycle-amd}
  jq "$filter" "$work/context-plan.json" >"$work/context-mutated-plan.json"
  context_case "$label" refuse "$work/context-mutated-plan.json" "$work/context-capture.json" "$row"
}
context_capture_refuse() {
  local label=$1 filter=$2
  jq "$filter" "$work/context-capture.json" >"$work/context-mutated-capture.json"
  context_case "$label" refuse "$work/context-plan.json" "$work/context-mutated-capture.json" generic-lifecycle-amd
}
for count in catalogReleases normalizedReleases plannedMembers requiredProfilePlatformTuples activeOracles coverageTuples plannedRows matrixRows; do
  context_plan_refuse "count-$count" ".counts.$count += 1"
done
context_plan_refuse selected-count '.selectedSets += 1'
context_plan_refuse duplicate-row '
  .rows += [.rows[-1]] | .matrix.include += [.matrix.include[-1]]
  | .counts.requiredProfilePlatformTuples += 1 | .counts.plannedRows += 1 | .counts.matrixRows += 1'
context_plan_refuse missing-row '.rows |= map(select(.rowId != "generic-lifecycle-amd"))'
context_plan_refuse duplicate-set '.sets += [.sets[1]]'
context_plan_refuse missing-set '.sets = [.sets[0]]'
context_plan_refuse wrong-row-set '(.rows[] | select(.rowId == "generic-lifecycle-amd") | .setId) = "missing-set"'
context_plan_refuse wrong-target '.sets[0].members[0].kernelVersion = "wrong-target"'
context_plan_refuse wrong-requirements '.sets[0].targetRequirements.kernelVersion = .sets[1].kernelVersion'
context_plan_refuse wrong-release '.releases[0].release = "wrong-release"'
context_plan_refuse wrong-matrix '.matrix.include[0].profileId = "wrong-profile"'
context_plan_refuse wrong-platform '.rows[0].platform.runnerClass = "wrong-runner"'
context_plan_refuse missing-whole-role '
  .rows |= map(select(.scope != "set" or .role != "busy-transition" or .setId != "6.12.113.5"))
  | .matrix.include = [.rows[] | {rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}]
  | .counts.requiredProfilePlatformTuples = (.rows | length)
  | .counts.plannedRows = (.rows | length) | .counts.matrixRows = (.rows | length)'
context_capture_refuse capture-schema '.schemaVersion = 2'
context_capture_refuse capture-count '.counts.capturedMembers += 1'
context_capture_refuse capture-planned-count '.counts.plannedMembers += 1'
context_capture_refuse capture-selected-count '.selectedSets += 1'
context_capture_refuse duplicate-capture-set '.sets += [.sets[1]]'
context_capture_refuse missing-capture-set '.sets = [.sets[0]]'
context_capture_refuse reordered-capture '.sets |= reverse'
context_capture_refuse per-set-boundary '.sets[0].members += [.sets[1].members[0]] | .sets[1].members = .sets[1].members[1:]'
context_capture_refuse capture-source '.sourceRevision = "changed"'
context_capture_refuse capture-lock '.flakeLockSha256 = ("b" * 64)'
context_capture_refuse member-source '.sets[0].members[0].identity.sourceRevision = "changed"'
context_capture_refuse member-lock '.sets[0].members[0].identity.flakeLockSha256 = ("b" * 64)'
context_capture_refuse member-key '.sets[0].members[0].extra = true'
context_capture_refuse identity-key '.sets[0].members[0].identity.extra = true'
context_capture_refuse identity-hash '.sets[0].members[0].identity.moduleSha256 = "invalid"'
context_capture_refuse identity-empty '.sets[0].members[0].identity.moduleName = ""'
context_capture_refuse audit-log '.sets[0].members[0].audit.buildLogIdentity = "cross-realization"'
context_case unknown-row refuse "$work/context-plan.json" "$work/context-capture.json" unknown-row
# Byte changes retain meaning but require a new binding, including trailing whitespace.
cp "$work/context-plan.json" "$work/context-spaced-plan.json"
printf '\n' >>"$work/context-spaced-plan.json"
context_case changed-bytes accept "$work/context-spaced-plan.json" "$work/context-capture.json" generic-lifecycle-amd
[[ $(jq -r '.bindings.planSha256' "$work/context-target-second.shell") != \
   $(jq -r '.bindings.planSha256' "$work/context-changed-bytes.shell") ]]
ln -s "$work/context-plan.json" "$work/context-symlink-plan.json"
if livepatch_context "$work/context-symlink-plan.json" "$work/context-capture.json" generic-lifecycle-amd; then
  echo 'context accepted symlink input' >&2; exit 1
fi
printf 'canonical livepatch context parity and rejection matrix passed\n'


grep -F 'TREE = Path("/tmp/livepatch-generic-workload")' "$workload_source" >/dev/null
if grep -F '/var/tmp/livepatch-generic-workload' "$workload_source" >/dev/null; then
  echo 'generic workload still uses the absent /var/tmp parent' >&2
  exit 1
fi

{
  awk '
    /F7_WORKLOAD_ADMISSION_BEGIN/ { capture = 1; next }
    /F7_WORKLOAD_ADMISSION_END/ { capture = 0 }
    capture { print }
  ' "$workload_source"
  awk '
    /F7_WORKLOAD_CREATION_BEGIN/ { capture = 1; next }
    /F7_WORKLOAD_CREATION_END/ { capture = 0 }
    capture { print }
  ' "$workload_source"
} | sed 's/^      //' >"$work/workload-init-helpers.py"
[[ -s "$work/workload-init-helpers.py" ]]

{
  cat <<'PYTHON'
import os
import shutil
import stat
import tempfile
from pathlib import Path


def fail(message):
    raise RuntimeError(message)


PYTHON
  cat "$work/workload-init-helpers.py"
  cat <<'PYTHON'


def configure(state, tree, cgroup):
    global STATE, TREE, CGROUP
    STATE = state
    TREE = tree
    CGROUP = cgroup


def fixture(label):
    root = Path(tempfile.mkdtemp(prefix=f"livepatch-workload-{label}-"))
    state_parent = root / "run"
    tree_parent = root / "tmp"
    cgroup_parent = root / "cgroup"
    for parent in (state_parent, tree_parent, cgroup_parent):
        parent.mkdir(mode=0o700)
    (cgroup_parent / "cgroup.controllers").write_text("cpu\n", encoding="ascii")
    return root, state_parent, tree_parent, cgroup_parent


def configure_roots(state_parent, tree_parent, cgroup_parent):
    configure(
        state_parent / "livepatch-generic-workload",
        tree_parent / "livepatch-generic-workload",
        cgroup_parent / "livepatch-generic-workload",
    )


def inventory(root):
    entries = []
    for directory, names, files in os.walk(root, topdown=True, followlinks=False):
        directory_path = Path(directory)
        names.sort()
        files.sort()
        for name in names + files:
            path = directory_path / name
            relative = str(path.relative_to(root))
            metadata = path.lstat()
            mode = stat.S_IMODE(metadata.st_mode)
            if path.is_symlink():
                value = ("symlink", os.readlink(path))
            elif path.is_dir():
                value = ("directory", mode)
            elif path.is_file():
                value = ("file", mode, path.read_bytes())
            else:
                value = ("other", mode)
            entries.append((relative, value))
    return entries


def attempt_start_paths():
    admit_start_paths()
    create_start_paths()


def require_refusal(label, setup):
    root, state_parent, tree_parent, cgroup_parent = fixture(label)
    try:
        configure_roots(state_parent, tree_parent, cgroup_parent)
        setup(root, state_parent, tree_parent, cgroup_parent)
        before = inventory(root)
        try:
            attempt_start_paths()
        except RuntimeError:
            pass
        else:
            raise AssertionError(f"workload initialization unexpectedly accepted {label}")
        after = inventory(root)
        if after != before:
            raise AssertionError(f"workload refusal changed fixture state: {label}")
    finally:
        shutil.rmtree(root)


success_root, state_parent, tree_parent, cgroup_parent = fixture("success")
try:
    configure_roots(state_parent, tree_parent, cgroup_parent)
    previous_umask = os.umask(0)
    try:
        attempt_start_paths()
    finally:
        os.umask(previous_umask)
    expected = {
        STATE: 0o700,
        STATE / "counters": 0o700,
        TREE: 0o700,
        TREE / "filesystem": 0o700,
        CGROUP: 0o755,
        CGROUP / "a": 0o755,
        CGROUP / "b": 0o755,
    }
    for path, expected_mode in expected.items():
        if path.is_symlink() or not path.is_dir():
            raise AssertionError(f"workload path was not created as a directory: {path}")
        actual_mode = stat.S_IMODE(path.stat().st_mode)
        if actual_mode != expected_mode:
            raise AssertionError(
                f"workload path mode mismatch for {path}: {actual_mode:o} != {expected_mode:o}",
            )
    actual_children = {
        path
        for root in (STATE, TREE, CGROUP)
        for path in root.rglob("*")
    }
    if actual_children != set(expected) - {STATE, TREE, CGROUP}:
        raise AssertionError("workload initialization created an unexpected child")
finally:
    shutil.rmtree(success_root)


def existing_root(which):
    def setup(_root, _state_parent, _tree_parent, _cgroup_parent):
        path = {"state": STATE, "tree": TREE, "cgroup": CGROUP}[which]
        path.mkdir(mode=0o711)
        (path / "sentinel").write_text(f"{which}-sentinel\n", encoding="ascii")

    return setup


def symlink_root(which):
    def setup(root, _state_parent, _tree_parent, _cgroup_parent):
        path = {"state": STATE, "tree": TREE, "cgroup": CGROUP}[which]
        target = root / f"{which}-root-target"
        target.mkdir(mode=0o711)
        (target / "sentinel").write_text(f"{which}-symlink-sentinel\n", encoding="ascii")
        path.symlink_to(target, target_is_directory=True)

    return setup


def missing_parent(which):
    def setup(_root, state_parent, tree_parent, cgroup_parent):
        parent = {"state": state_parent, "tree": tree_parent, "cgroup": cgroup_parent}[which]
        shutil.rmtree(parent)

    return setup


def symlink_parent(which):
    def setup(root, state_parent, tree_parent, cgroup_parent):
        parent = {"state": state_parent, "tree": tree_parent, "cgroup": cgroup_parent}[which]
        shutil.rmtree(parent)
        target = root / f"{which}-parent-target"
        target.mkdir(mode=0o700)
        if which == "cgroup":
            (target / "cgroup.controllers").write_text("cpu\n", encoding="ascii")
        parent.symlink_to(target, target_is_directory=True)

    return setup


def nondirectory_parent(which):
    def setup(_root, state_parent, tree_parent, cgroup_parent):
        parent = {"state": state_parent, "tree": tree_parent, "cgroup": cgroup_parent}[which]
        shutil.rmtree(parent)
        parent.write_text(f"{which}-parent-file\n", encoding="ascii")

    return setup


def missing_controllers(_root, _state_parent, _tree_parent, cgroup_parent):
    (cgroup_parent / "cgroup.controllers").unlink()


def symlink_controllers(root, _state_parent, _tree_parent, cgroup_parent):
    controllers = cgroup_parent / "cgroup.controllers"
    controllers.unlink()
    target = root / "controllers-target"
    target.write_text("cpu\n", encoding="ascii")
    controllers.symlink_to(target)


def nonregular_controllers(_root, _state_parent, _tree_parent, cgroup_parent):
    controllers = cgroup_parent / "cgroup.controllers"
    controllers.unlink()
    controllers.mkdir(mode=0o700)


for root_name in ("state", "tree", "cgroup"):
    require_refusal(f"pre-existing-{root_name}", existing_root(root_name))
    require_refusal(f"symlink-{root_name}", symlink_root(root_name))
    require_refusal(f"missing-{root_name}-parent", missing_parent(root_name))
    require_refusal(f"symlink-{root_name}-parent", symlink_parent(root_name))
    require_refusal(f"non-directory-{root_name}-parent", nondirectory_parent(root_name))

require_refusal("missing-cgroup-controllers", missing_controllers)
require_refusal("symlink-cgroup-controllers", symlink_controllers)
require_refusal("non-regular-cgroup-controllers", nonregular_controllers)

print("generic workload initialization matrix passed")
PYTHON
} >"$work/workload-init-matrix.py"

"$python" -m py_compile "$work/workload-init-matrix.py"
"$python" "$work/workload-init-matrix.py"

cat <<'PYTHON' >"$work/workload-cli-matrix.py"
import ast
import contextlib
import io
import runpy
import sys
from pathlib import Path


workload = Path(sys.argv[1])
source = workload.read_text(encoding="utf-8")
syntax = ast.parse(source, filename=str(workload))


def is_main_guard(node):
    return (
        isinstance(node, ast.If)
        and isinstance(node.test, ast.Compare)
        and isinstance(node.test.left, ast.Name)
        and node.test.left.id == "__name__"
        and len(node.test.ops) == 1
        and isinstance(node.test.ops[0], ast.Eq)
        and len(node.test.comparators) == 1
        and isinstance(node.test.comparators[0], ast.Constant)
        and node.test.comparators[0].value == "__main__"
    )


guards = [node for node in syntax.body if is_main_guard(node)]
if len(guards) != 1:
    raise AssertionError("generated workload must have one module-level main guard")
guard = guards[0]
if len(guard.body) != 1 or not isinstance(guard.body[0], ast.Expr):
    raise AssertionError("generated workload main guard has an unexpected body")
exit_call = guard.body[0].value
if not (
    isinstance(exit_call, ast.Call)
    and isinstance(exit_call.func, ast.Attribute)
    and isinstance(exit_call.func.value, ast.Name)
    and exit_call.func.value.id == "sys"
    and exit_call.func.attr == "exit"
    and len(exit_call.args) == 1
    and not exit_call.keywords
    and isinstance(exit_call.args[0], ast.Call)
    and isinstance(exit_call.args[0].func, ast.Name)
    and exit_call.args[0].func.id == "entrypoint"
    and not exit_call.args[0].args
    and not exit_call.args[0].keywords
):
    raise AssertionError("generated workload main guard must call sys.exit(entrypoint())")
if any(isinstance(node, ast.Try) for node in ast.walk(guard)):
    raise AssertionError("generated workload module exit must remain outside the handler")

loaded = runpy.run_path(str(workload), run_name="livepatch_workload_f8")
main = loaded["main"]
entrypoint = loaded["entrypoint"]
namespace = main.__globals__
if entrypoint.__globals__ is not namespace:
    raise AssertionError("generated workload functions do not share one namespace")


class CommandCall:
    def __init__(self, result=None, error=None):
        self.result = result
        self.error = error
        self.calls = []

    def __call__(self, *args):
        self.calls.append(args)
        if self.error is not None:
            raise self.error
        return self.result


def invoke(arguments, command_name, command):
    previous_argv = sys.argv
    previous_command = namespace[command_name]
    stdout = io.StringIO()
    stderr = io.StringIO()
    sys.argv = [str(workload), *arguments]
    namespace[command_name] = command
    try:
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            try:
                status = entrypoint()
            except BaseException as error:
                return ("raised", error, stdout.getvalue(), stderr.getvalue())
            return ("returned", status, stdout.getvalue(), stderr.getvalue())
    finally:
        namespace[command_name] = previous_command
        sys.argv = previous_argv


def require_return(label, arguments, command_name, command, expected_status, expected_calls):
    outcome = invoke(arguments, command_name, command)
    expected = ("returned", expected_status, "", "")
    if outcome != expected:
        raise AssertionError(f"{label} outcome mismatch: {outcome!r} != {expected!r}")
    if command.calls != expected_calls:
        raise AssertionError(f"{label} calls mismatch: {command.calls!r} != {expected_calls!r}")


start_success = CommandCall()
require_return("start success", ["start"], "start", start_success, 0, [()])

start_failure = CommandCall(error=RuntimeError("start failed"))
outcome = invoke(["start"], "start", start_failure)
expected = ("returned", 1, "", "livepatch-generic-workload: start failed\n")
if outcome != expected:
    raise AssertionError(f"start failure outcome mismatch: {outcome!r} != {expected!r}")
if start_failure.calls != [()]:
    raise AssertionError(f"start failure call mismatch: {start_failure.calls!r}")

snapshot_success = CommandCall()
require_return("snapshot success", ["snapshot"], "snapshot", snapshot_success, 0, [()])

baseline = '{"cpu":1}'
progress_success = CommandCall()
require_return(
    "progress success",
    ["progress", baseline],
    "progress",
    progress_success,
    0,
    [(baseline,)],
)

cleanup_success = CommandCall()
require_return("cleanup success", ["cleanup"], "cleanup", cleanup_success, 0, [()])

worker_success = CommandCall(result=0)
require_return("worker success", ["worker", "cpu"], "worker", worker_success, 0, [("cpu",)])

worker_failure = CommandCall(result=1)
require_return("worker failure", ["worker", "cpu"], "worker", worker_failure, 1, [("cpu",)])

system_exit = SystemExit(7)
system_exit_call = CommandCall(error=system_exit)
outcome = invoke(["start"], "start", system_exit_call)
if outcome != ("raised", system_exit, "", "") or system_exit_call.calls != [()]:
    raise AssertionError(f"SystemExit propagation mismatch: {outcome!r}")


class ControlFlow(BaseException):
    pass


control_flow = ControlFlow("sentinel")
control_flow_call = CommandCall(error=control_flow)
outcome = invoke(["start"], "start", control_flow_call)
if outcome != ("raised", control_flow, "", "") or control_flow_call.calls != [()]:
    raise AssertionError(f"BaseException propagation mismatch: {outcome!r}")

# Exercise the generated classifier and cleanup, including the exit/reap boundary.
import json
import os
import select
import stat
import subprocess
import tempfile
import time
from types import SimpleNamespace
from unittest.mock import MagicMock, Mock, call, patch


def require_worker_failure(operation, message, error_type=RuntimeError):
    try:
        operation()
    except error_type as error:
        if message not in str(error):
            raise AssertionError(f"unexpected worker failure: {error}") from error
    else:
        raise AssertionError(f"worker accepted {message}")


# Exercise the actual workers without opening sockets or touching real cgroups.
network_worker = namespace["run_loopback_network"]
payload = b"livepatch-loopback-7"


def check_network(request, response, message=None, error_type=RuntimeError):
    listener, client, server = (MagicMock() for _ in range(3))
    for connection in (listener, client, server):
        connection.__enter__.return_value = connection
    listener.accept.return_value = (server, ("127.0.0.1", 12345))
    server.recv.side_effect = request
    client.recv.side_effect = response
    with patch.object(namespace["socket"], "socket", side_effect=[listener, client]) as create:
        if message is None:
            if network_worker(7) != 8:
                raise AssertionError("successful network operation did not count")
            server.sendall.assert_called_once_with(payload)
        else:
            require_worker_failure(lambda: network_worker(7), message, error_type)
    if create.call_count != 2:
        raise AssertionError("network worker retried a connection")
    client.connect.assert_called_once_with(listener.getsockname.return_value)
    client.sendall.assert_called_once_with(payload)
    client.settimeout.assert_called_once_with(2)
    server.settimeout.assert_called_once_with(2)
    return server, client


check_network([payload], [payload])
server, client = check_network(
    [payload[:1], payload[1:4], payload[4:]],
    [payload[:2], payload[2:]],
)
if server.recv.call_args_list != [call(len(payload)), call(len(payload) - 1), call(len(payload) - 4)]:
    raise AssertionError("request reads did not use the bounded remaining length")
if client.recv.call_args_list != [call(len(payload)), call(len(payload) - 2)]:
    raise AssertionError("response reads did not use the bounded remaining length")
check_network([payload[:1], b""], [], "closed before complete payload")
check_network([payload], [payload[:1], b""], "closed before complete payload")
check_network([b"x" * len(payload)], [], "request payload mismatch")
check_network([payload], [b"x" * len(payload)], "response payload mismatch")
check_network([TimeoutError("request timeout")], [], "request timeout", TimeoutError)
check_network([payload], [TimeoutError("response timeout")], "response timeout", TimeoutError)

cgroup_worker = namespace["run_cgroup_migration"]
with patch.dict(namespace, CGROUP=Path("/unused-cgroup-fixture")), patch.object(
    namespace["os"], "getpid", return_value=4242
):
    for count, child in ((0, "a"), (1, "b")):
        with patch.object(Path, "write_text", autospec=True) as write, patch.object(
            Path, "read_text", autospec=True, return_value="42\n4242\n99\n"
        ) as read:
            if cgroup_worker(count) != count + 1:
                raise AssertionError("verified cgroup migration did not count")
            target = Path("/unused-cgroup-fixture") / child / "cgroup.procs"
            write.assert_called_once_with(target, "4242\n", encoding="ascii")
            read.assert_called_once_with(target, encoding="ascii")
    for membership in ("", "14242\n42420\n"):
        with patch.object(Path, "write_text"), patch.object(
            Path, "read_text", return_value=membership
        ):
            require_worker_failure(lambda: cgroup_worker(0), "membership mismatch")

# Only disposable files are used; mismatched metadata is injected at fstat.
filesystem_worker = namespace["run_filesystem_integrity"]
real_fstat = os.fstat
real_replace = os.replace
with tempfile.TemporaryDirectory(prefix="livepatch-worker-matrix-") as temporary:
    root = Path(temporary)
    directory = root / "filesystem"
    directory.mkdir()
    pending = directory / "pending"
    current = directory / "current"
    pending.touch()
    pending.chmod(0o640)
    with patch.dict(namespace, TREE=root):
        if filesystem_worker(3) != 4 or current.read_bytes() != b"livepatch-filesystem-3\n":
            raise AssertionError("valid filesystem operation did not count")
        if stat.S_IMODE(current.stat().st_mode) != 0o640:
            raise AssertionError("filesystem worker prescribed permissions instead of preserving them")
        fields = ("st_dev", "st_ino", "st_uid", "st_gid", "st_mode")
        for field in fields:
            calls = []

            def changed_metadata(descriptor):
                metadata = real_fstat(descriptor)
                calls.append(descriptor)
                if len(calls) == 1:
                    return metadata
                changed = {name: getattr(metadata, name) for name in fields}
                changed[field] ^= 1
                return SimpleNamespace(**changed)

            with patch.object(os, "fstat", side_effect=changed_metadata):
                require_worker_failure(lambda: filesystem_worker(3), "rename metadata mismatch")
        regular = current.stat()
        not_regular = SimpleNamespace(**{name: getattr(regular, name) for name in fields})
        not_regular.st_mode = stat.S_IFIFO | stat.S_IMODE(regular.st_mode)
        for before, after in ((not_regular, regular), (regular, not_regular)):
            with patch.object(os, "fstat", side_effect=[before, after]):
                require_worker_failure(lambda: filesystem_worker(3), "rename metadata mismatch")

        def corrupt_payload(source, destination):
            real_replace(source, destination)
            destination.write_bytes(b"corrupt payload\n")

        with patch.object(os, "replace", side_effect=corrupt_payload):
            require_worker_failure(lambda: filesystem_worker(3), "checksum mismatch")

        foreign = root / "foreign"
        foreign.write_bytes(b"must not follow or truncate\n")
        pending.symlink_to(foreign)
        require_worker_failure(lambda: filesystem_worker(3), "", OSError)
        pending.unlink()

        def replace_with_link(source, destination):
            real_replace(source, destination)
            destination.unlink()
            destination.symlink_to(foreign)

        with patch.object(os, "replace", side_effect=replace_with_link):
            require_worker_failure(lambda: filesystem_worker(3), "", OSError)
        if foreign.read_bytes() != b"must not follow or truncate\n":
            raise AssertionError("filesystem worker followed a symlink")
print("generic worker exact reads, cgroup membership and file continuity verified")

process_state = namespace["process_state"]
process_stat = namespace["process_stat"]
process_start_time = namespace["process_start_time"]
cleanup = namespace["cleanup"]
start = namespace["start"]
snapshot_values = namespace["snapshot_values"]
entry = {"pid": 42, "pgid": 42, "startTime": 100}


def stat_text(state="S", pid=42, pgid=42, ticks=100):
    fields = [state] + ["0"] * 19
    fields[2], fields[19] = str(pgid), str(ticks)
    return f"{pid} (worker ) with spaces) " + " ".join(fields)


def classify_case(label, expected, stats, command=b"python\0worker\0cpu\0", recorded=entry):
    with patch.object(Path, "read_text", side_effect=stats), patch.object(
        Path, "read_bytes", side_effect=[command]
    ):
        if isinstance(expected, type) and issubclass(expected, Exception):
            try:
                process_state("cpu", recorded)
            except expected:
                return
            raise AssertionError(f"classifier accepted unreadable/malformed input: {label}")
        actual = process_state("cpu", recorded)
        if actual != expected:
            raise AssertionError(f"classifier {label}: {actual} != {expected}")


classify_case("live and parenthesized comm", "owned", [stat_text(), stat_text()])
for terminal in ("Z", "X"):
    classify_case(f"terminal {terminal}", "exited", [stat_text(terminal)])
    classify_case(f"exit during cmdline {terminal}", "exited", [stat_text(), stat_text(terminal)], b"")
    classify_case(f"terminal reused {terminal}", "foreign", [stat_text(terminal, ticks=101)])
    classify_case(f"terminal wrong group {terminal}", "foreign", [stat_text(terminal, pgid=43)])
classify_case("wrong pid", "foreign", [stat_text(pid=43)])
classify_case("wrong start", "foreign", [stat_text(ticks=101)])
classify_case("wrong group", "foreign", [stat_text(pgid=43)])
classify_case("nonleader record", "foreign", [stat_text()], recorded=dict(entry, pgid=43))
classify_case("reused after cmdline", "foreign", [stat_text(), stat_text("Z", ticks=101)], b"")
classify_case("regrouped after cmdline", "foreign", [stat_text(), stat_text(pgid=43)])
classify_case("empty live argv", "unresolved", [stat_text(), stat_text()], b"")
classify_case("NUL-only live argv", "foreign", [stat_text(), stat_text()], b"\0")
classify_case("multiple NUL live argv", "foreign", [stat_text(), stat_text()], b"\0\0")
with patch.object(Path, "read_text", side_effect=[stat_text(), stat_text()]) as stat_reads, patch.object(Path, "read_bytes", return_value=b"") as command_read:
    assert process_state("cpu", entry) == "unresolved"
    assert stat_reads.call_count == 2 and command_read.call_count == 1
classify_case("wrong live dimension", "foreign", [stat_text(), stat_text()], b"worker\0cpu-other\0")
classify_case("missing live worker token", "foreign", [stat_text(), stat_text()], b"python\0cpu\0")
classify_case("missing first stat", "gone", [FileNotFoundError()])
classify_case("missing second stat", "gone", [stat_text(), FileNotFoundError()])
classify_case("missing cmdline", "gone", [stat_text()], ProcessLookupError())
classify_case("stat permission", PermissionError, [PermissionError()])
classify_case("second stat permission", PermissionError, [stat_text(), PermissionError()])
classify_case("cmdline permission", PermissionError, [stat_text()], PermissionError())
classify_case("short stat", RuntimeError, ["42 (worker) S 1 42"])
classify_case("missing comm boundary", ValueError, ["42 malformed"])
classify_case("invalid start ticks", ValueError, [stat_text(ticks="invalid")])

# Diagnostics must describe the actual deciding read without another /proc read.
for stage, stats, command, expected_observed, reads, token_facts in (
    ("first-stat", [stat_text(pgid=77)], b"private-argv", {"pid": 42, "pgid": 77, "startTime": 100, "state": "S"}, 1, (None, None)),
    ("second-stat", [stat_text(), stat_text(ticks=123)], b"worker\0cpu\0private-argv\0", {"pid": 42, "pgid": 42, "startTime": 123, "state": "S"}, 2, (True, True)),
    ("command", [stat_text(), stat_text()], b"worker\0cpu-other\0private-argv\0", {"pid": 42, "pgid": 42, "startTime": 100, "state": "S"}, 2, (True, False)),
):
    output = io.StringIO()
    with contextlib.redirect_stderr(output), patch.object(Path, "read_text", side_effect=stats) as stat_reads, patch.object(Path, "read_bytes", return_value=command) as command_read:
        assert process_state("cpu", entry) == "foreign"
    line = output.getvalue().strip()
    assert line.startswith("livepatch-generic-workload: worker identity mismatch: ")
    evidence = json.loads(line.split("worker identity mismatch: ", 1)[1])
    assert evidence == dict(dimension="cpu", stage=stage, expected=entry, observed=expected_observed,
                           commandRead=stage != "first-stat", workerToken=token_facts[0], dimensionToken=token_facts[1])
    assert "private-argv" not in line
    assert stat_reads.call_count == reads
    assert command_read.call_count == (0 if stage == "first-stat" else 1)

# Losing the diagnostic sink must not change a foreign classification.
with patch.dict(namespace, diagnostic=Mock(side_effect=SystemExit(9))), patch.object(Path, "read_text", return_value=stat_text(pgid=77)):
    assert process_state("cpu", entry) == "foreign"

# One real owned child, no signals and no real workload/cgroup operations.
child = subprocess.Popen(
    [sys.executable, "-c", 'import sys; print("ready", flush=True); sys.stdin.buffer.read(1)', "worker", "cpu"],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    start_new_session=True,
)
try:
    if not select.select([child.stdout], [], [], 2)[0] or child.stdout.readline() != b"ready\n":
        raise AssertionError("owned classifier test child did not become ready")
    live = {"pid": child.pid, "pgid": os.getpgid(child.pid), "startTime": process_start_time(child.pid)}
    assert live["pid"] == live["pgid"]
    assert process_state("cpu", live) == "owned"
    child.stdin.close()  # EOF requests only this test child's natural exit.
    deadline = time.monotonic() + 2
    while True:
        state = process_state("cpu", live)
        if state == "exited":
            break
        assert state in ("owned", "unresolved")
        if time.monotonic() >= deadline:
            raise AssertionError("owned test child did not exit naturally")
        time.sleep(0.001)
    observed = process_stat(child.pid)
    assert observed["pid"] == live["pid"] and observed["pgid"] == live["pgid"]
    assert observed["startTime"] == live["startTime"]
    assert Path(f"/proc/{child.pid}/cmdline").read_bytes() == b""
    assert process_state("cpu", live) == "exited"
finally:
    if not child.stdin.closed:
        child.stdin.close()
    status = child.wait(timeout=3)
    child.stdout.close()
    stderr = child.stderr.read()
    child.stderr.close()
assert status == 0 and stderr == b""
assert process_state("cpu", live) == "gone"


class Clock:
    def __init__(self):
        self.now = 0
        self.sleeps = []

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds


def workload_paths(root):
    parents = [root / name for name in ("run", "tmp", "cgroup")]
    for parent in parents:
        parent.mkdir()
    (parents[2] / "cgroup.controllers").write_text("cpu\n")
    return dict(zip(("STATE", "TREE", "CGROUP"), (parent / "workload" for parent in parents)))


for scenario in ("exited then gone", "exited deadline", "foreign", "late foreign", "owned fallback"):
    with tempfile.TemporaryDirectory() as directory:
        paths = workload_paths(Path(directory))
        clock, signaled = Clock(), set()
        records = {dimension: dict(entry, pid=42+i, pgid=42+i) for i, dimension in enumerate(namespace["DIMENSIONS"])}
        def observe_worker(_dimension, identity):
            assert paths["STATE"].exists() and paths["TREE"].exists() and paths["CGROUP"].exists()
            if scenario == "exited then gone":
                return "exited" if clock.now == 0 else "gone"
            if scenario == "exited deadline":
                return "exited"
            if scenario == "foreign" or (scenario == "late foreign" and clock.now >= 20):
                return "foreign"
            return "gone" if identity["pgid"] in signaled else "owned"
        def record_signal(pgid, sig):
            assert sig == namespace["signal"].SIGTERM
            signaled.add(pgid)
        signal_mock = Mock(side_effect=record_signal)
        with patch.dict(namespace, paths | {"time": clock, "process_state": observe_worker}), patch.object(namespace["os"], "killpg", signal_mock):
            namespace["create_start_paths"]()
            (paths["STATE"] / "owner.json").write_text(json.dumps({"schemaVersion": 1, "token": "test"}))
            (paths["STATE"] / "pids.json").write_text(json.dumps(records))
            output = io.StringIO()
            if scenario in ("exited deadline", "foreign", "late foreign"):
                try:
                    with contextlib.redirect_stdout(output):
                        cleanup()
                except RuntimeError as error:
                    expected = {"exited deadline": "owned workers did not terminate", "foreign": "worker identity changed during cleanup"}
                    if scenario == "late foreign":
                        assert str(error).startswith("refusing foreign process during cleanup:")
                    else:
                        assert str(error) == expected[scenario]
                else:
                    raise AssertionError(f"cleanup accepted {scenario}")
                assert output.getvalue() == ""
                assert all(path.exists() for path in paths.values())
                assert (paths["STATE"] / "stop").exists()
                signal_mock.assert_not_called()
                if scenario == "exited deadline":
                    assert 25 <= clock.now < 25.1
            else:
                with contextlib.redirect_stdout(output):
                    cleanup()
                assert json.loads(output.getvalue()) == {"cleanupComplete": True}
                assert all(not path.exists() for path in paths.values())
                if scenario == "exited then gone":
                    assert clock.sleeps == [0.05]
                    signal_mock.assert_not_called()
                else:
                    assert 20 <= clock.now < 20.1
                    assert signal_mock.call_args_list == [call(identity["pgid"], namespace["signal"].SIGTERM) for identity in records.values()]
            assert all(seconds == 0.05 for seconds in clock.sleeps)

# Exercise actual classifier + cleanup together, including passive exit ambiguity.
for scenario in ("empty-Z-gone", "empty-X-gone", "persistent-empty", "final-empty",
                 "reuse", "nonempty", "final-reuse", "final-nonempty", "mixed-fresh"):
    with tempfile.TemporaryDirectory() as directory:
        paths = workload_paths(Path(directory))
        clock, signaled = Clock(), set()
        records = {dimension: dict(entry, pid=42+i, pgid=42+i) for i, dimension in enumerate(namespace["DIMENSIONS"])}
        dimensions_by_pid = {identity["pid"]: dimension for dimension, identity in records.items()}
        def observe_stat(pid):
            assert all(path.exists() for path in paths.values()), "paths removed before disappearance"
            if scenario.startswith("empty-") and clock.now >= 0.1 or scenario == "final-empty" and clock.now >= 20.1 or scenario == "mixed-fresh" and (clock.now >= 20.05 or pid in signaled):
                raise FileNotFoundError()
            state = "R"
            if scenario.startswith("empty-") and clock.now >= 0.05:
                state = scenario.split("-")[1]
            if scenario.startswith("final-") and clock.now < 20:
                state = "Z"
            reused = (scenario == "reuse" and clock.now >= 0.05 or scenario == "final-reuse" and clock.now >= 20.05) and pid == 42
            return dict(pid=pid, pgid=pid, startTime=101 if reused else 100, state=state)
        def command_bytes(path):
            pid = int(path.parts[2])
            wrong = scenario == "nonempty" and clock.now >= 0.05 or scenario == "final-nonempty" and clock.now >= 20.05
            if wrong and pid == 42:
                return b"worker\0wrong-dimension\0"
            owned = scenario == "mixed-fresh" and (pid == 42 and clock.now >= 20 or pid == 43 and clock.now < 20)
            return b"worker\0" + dimensions_by_pid[pid].encode() + b"\0" if owned else b""
        def terminate_owned(pgid, sig):
            assert scenario == "mixed-fresh" and pgid == 42 and clock.now >= 20
            assert sig == namespace["signal"].SIGTERM
            signaled.add(pgid)
        signals = Mock(side_effect=terminate_owned)
        with patch.dict(namespace, paths | {"time": clock, "process_stat": observe_stat}), patch.object(Path, "read_bytes", autospec=True, side_effect=command_bytes), patch.object(namespace["os"], "killpg", signals):
            namespace["create_start_paths"]()
            (paths["STATE"] / "owner.json").write_text(json.dumps({"schemaVersion": 1, "token": "test"}))
            (paths["STATE"] / "pids.json").write_text(json.dumps(records))
            output, errors = io.StringIO(), io.StringIO()
            expected_failure = scenario in ("persistent-empty", "reuse", "nonempty", "final-reuse", "final-nonempty")
            try:
                with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
                    cleanup()
            except RuntimeError as error:
                assert expected_failure
                expected_error = "owned workers did not terminate" if scenario == "persistent-empty" else "worker identity changed after termination" if scenario.startswith("final-") else "worker identity changed during cleanup"
                assert str(error) == expected_error
                assert output.getvalue() == "" and all(path.exists() for path in paths.values())
                assert (paths["STATE"] / "stop").exists()
            else:
                assert not expected_failure
                assert output.getvalue() == '{"cleanupComplete":true}\n'
                assert all(not path.exists() for path in paths.values())
            assert all(seconds == 0.05 for seconds in clock.sleeps)
            if scenario == "persistent-empty":
                assert 25 <= clock.now < 25.1
            elif scenario.startswith("final-") or scenario == "mixed-fresh":
                assert 20 <= clock.now < 20.2
            else:
                assert clock.now <= 0.1
            if scenario == "mixed-fresh":
                signals.assert_called_once_with(42, namespace["signal"].SIGTERM)
            else:
                signals.assert_not_called()
print("generic unresolved exit-state cleanup matrix passed")

# Nonowned states never pass readiness, initial snapshot, snapshot or progress.
for rejected_state in ("exited", "unresolved"):
    for ready_counters in (False, True):
        with tempfile.TemporaryDirectory() as directory:
            paths = workload_paths(Path(directory))
            clock, partial_cleanup = Clock(), Mock()
            pids = iter(range(42, 48))
            def launch(argv, **kwargs):
                if ready_counters:
                    (paths["STATE"] / "counters" / argv[2]).write_text("1\n")
                return SimpleNamespace(pid=next(pids))
            fake_subprocess = SimpleNamespace(DEVNULL=subprocess.DEVNULL, Popen=launch)
            with patch.dict(namespace, paths | {"time": clock, "subprocess": fake_subprocess,
                    "process_start_time": lambda pid: 100, "process_state": lambda *args: rejected_state, "cleanup": partial_cleanup}), patch.object(os, "getpgid", side_effect=lambda pid: pid):
                try:
                    start()
                except RuntimeError as error:
                    assert str(error).startswith("worker is not alive and owned:" if ready_counters else "worker exited before readiness:")
                else:
                    raise AssertionError("startup admitted exited worker")
                partial_cleanup.assert_called_once_with(allow_partial=True)
                for dimension in namespace["DIMENSIONS"]:
                    (paths["STATE"] / "counters" / dimension).write_text("1\n")
                try:
                    snapshot_values()
                except RuntimeError as error:
                    assert str(error).startswith("worker is not alive and owned:")
                else:
                    raise AssertionError("snapshot admitted exited worker")
                try:
                    namespace["progress"](json.dumps({dimension: 1 for dimension in namespace["DIMENSIONS"]}))
                except RuntimeError as error:
                    assert str(error).startswith("worker is not alive and owned:")
                else:
                    raise AssertionError("progress admitted a nonowned worker")
# Snapshot only fixed regular files; tail caps apply even to invalid UTF-8.
with tempfile.TemporaryDirectory() as directory:
    paths = workload_paths(Path(directory))
    paths["STATE"].mkdir()
    sentinel = "PRIVATE-OWNER-TOKEN"
    (paths["STATE"] / "owner.json").write_text(sentinel)
    names = ["pids.json"] + [name for dimension in namespace["DIMENSIONS"]
                            for name in (f"error.{dimension}", f"{dimension}.log")]
    for name in names:
        (paths["STATE"] / name).write_bytes(b"not-in-tail" + b"\xff" * 9000 + b"TAIL")
    output = io.StringIO()
    with patch.dict(namespace, paths), contextlib.redirect_stderr(output):
        namespace["startup_failure"](RuntimeError("primary snapshot"), {"cpu": entry})
    transcript = output.getvalue()
    assert sentinel not in transcript and "not-in-tail" not in transcript
    assert transcript.count("truncated=True") == 13
    assert transcript.count("startup file ") == 13
    assert '"startTime": 100' in transcript and "RuntimeError: primary snapshot" in transcript
    chunks = transcript.split("livepatch-generic-workload: startup file ")[1:]
    total = 0
    for chunk in chunks:
        header, payload = chunk.split("\n", 1)
        captured = int(header.split("bytes=", 1)[1].split()[0])
        assert captured <= 8192
        assert len(payload.removesuffix("\n").encode("utf-8")) <= 8192
        total += captured
    assert total == 13 * 8192 and total <= 128 * 1024

    # Partial/missing files, symlinks, directories and FIFOs supply no contents.
    for name in names:
        (paths["STATE"] / name).unlink()
    private = Path(directory) / "private"
    private.write_text(sentinel)
    (paths["STATE"] / "pids.json").symlink_to(private)
    (paths["STATE"] / "cpu.log").mkdir()
    os.mkfifo(paths["STATE"] / "scheduler.log")
    (paths["STATE"] / "error.cpu").write_text("partial worker error")
    output = io.StringIO()
    with patch.dict(namespace, paths), contextlib.redirect_stderr(output):
        namespace["startup_failure"](RuntimeError("partial snapshot"), {})
    transcript = output.getvalue()
    assert sentinel not in transcript
    assert "partial worker error" in transcript
    assert "pids.json: unavailable" in transcript
    assert "cpu.log: refused nonregular file" in transcript
    assert "scheduler.log: refused nonregular file" in transcript
    assert "error.scheduler: unavailable" in transcript
    shutil = namespace["shutil"]
    shutil.rmtree(paths["STATE"])
    paths["STATE"].symlink_to(private.parent, target_is_directory=True)
    with patch.dict(namespace, paths), contextlib.redirect_stderr(io.StringIO()):
        try:
            namespace["startup_failure"](RuntimeError("symlink state"), {})
        except OSError:
            pass
        else:
            raise AssertionError("snapshot followed STATE symlink")

# Real start handler and CLI: cleanup once; secondary errors never replace primary.
class StartupFailure(RuntimeError):
    pass


def fail_snapshot(error):
    raise error


for primary, capture_error, cleanup_error in (
    (StartupFailure("primary sentinel"), None, None),
    (StartupFailure("primary sentinel"), None, RuntimeError("secondary cleanup")),
    (StartupFailure("primary sentinel"), RuntimeError("secondary capture"), RuntimeError("secondary cleanup")),
    (StartupFailure("primary sentinel"), SystemExit(4), SystemExit(5)),
    (ControlFlow("primary control"), None, RuntimeError("secondary cleanup")),
    (SystemExit(7), None, None),
):
    with tempfile.TemporaryDirectory() as directory:
        paths = workload_paths(Path(directory))
        pids = iter(range(42, 48))
        def launch(argv, **kwargs):
            (paths["STATE"] / "counters" / argv[2]).write_text("1\n")
            return SimpleNamespace(pid=next(pids))
        fake_subprocess = SimpleNamespace(DEVNULL=subprocess.DEVNULL, Popen=launch)
        def partial_cleanup(**kwargs):
            # Failure evidence must have been emitted before STATE disappears.
            if capture_error is None:
                assert "startup expected identities:" in captured_stderr.getvalue()
                assert "startup file pids.json:" in captured_stderr.getvalue()
            if cleanup_error is not None:
                raise cleanup_error
            return cleanup(**kwargs)
        cleanup_call = Mock(side_effect=partial_cleanup)
        capture = namespace["startup_failure"] if capture_error is None else Mock(side_effect=capture_error)
        captured_stdout, captured_stderr = io.StringIO(), io.StringIO()
        original_argv = sys.argv
        sys.argv = [str(workload), "start"]
        try:
            with patch.dict(namespace, paths | {"subprocess": fake_subprocess,
                    "process_start_time": lambda pid: 100, "process_state": lambda *args: "gone",
                    "snapshot": lambda: fail_snapshot(primary), "cleanup": cleanup_call,
                    "startup_failure": capture}), patch.object(os, "getpgid", side_effect=lambda pid: pid), contextlib.redirect_stdout(captured_stdout), contextlib.redirect_stderr(captured_stderr):
                try:
                    status = entrypoint()
                except BaseException as observed:
                    assert not isinstance(primary, Exception) and observed is primary
                else:
                    assert isinstance(primary, Exception) and status == 1
        finally:
            sys.argv = original_argv
        cleanup_call.assert_called_once_with(allow_partial=True)
        frames = namespace["traceback"].extract_tb(primary.__traceback__)
        assert any(frame.name == "fail_snapshot" for frame in frames)
        transcript = captured_stderr.getvalue()
        if capture_error is None:
            assert type(primary).__name__ in transcript and "fail_snapshot" in transcript
        else:
            assert "startup snapshot failed:" in transcript
        if cleanup_error is not None:
            assert "startup cleanup failed:" in transcript
            assert captured_stdout.getvalue() == ""
            assert paths["STATE"].exists()
        else:
            assert captured_stdout.getvalue() == '{"cleanupComplete":true}\n'
            assert not paths["STATE"].exists()
        if isinstance(primary, Exception):
            assert transcript.endswith("livepatch-generic-workload: primary sentinel\n")
print("generic workload startup failure evidence matrix passed")

print("generic workload identity and terminal cleanup matrix passed")

print("generic workload CLI exit matrix passed")
PYTHON

"$python" -m py_compile "$work/workload-cli-matrix.py"
"$python" "$work/workload-cli-matrix.py" "$workload_executable"

extract_marked_body() {
  local begin=$1
  local end=$2
  local source=$3
  local output=$4

  [[ $(grep -F -c -- "$begin" "$source") -eq 1 ]]
  [[ $(grep -F -c -- "$end" "$source") -eq 1 ]]
  awk -v begin="$begin" -v end="$end" '
    index($0, begin) { capture = 1; next }
    index($0, end) { capture = 0 }
    capture { print }
  ' "$source" >"$output"
  [[ -s "$output" ]]
}

extract_marked_body AGE1_GENERIC_AGING_BEGIN AGE1_GENERIC_AGING_END \
  "$generic_template" "$work/aging-methods.rb"
extract_marked_body MUTATION_GENERIC_DIAGNOSTICS_BEGIN MUTATION_GENERIC_DIAGNOSTICS_END \
  "$generic_template" "$work/mutation-methods.rb"
extract_marked_body MUTATION_GENERIC_WAIT_ENABLED_BEGIN MUTATION_GENERIC_WAIT_ENABLED_END \
  "$generic_template" "$work/wait-enabled.rb"
extract_marked_body MUTATION_GENERIC_LOAD_SET_BEGIN MUTATION_GENERIC_LOAD_SET_END \
  "$generic_template" "$work/load-set.rb"
extract_marked_body F9_GENERIC_REVERSE_SET_BEGIN F9_GENERIC_REVERSE_SET_END \
  "$generic_template" "$work/reverse-set.rb"
{
  cat <<'RUBY'
require 'json'
require ARGV.fetch(0)

WORKLOAD_DIMENSIONS = %w[
  cpu scheduler forkExec cgroupMigration loopbackNetwork filesystemIntegrity
].freeze

class SyntheticProgressFailure < StandardError
end

class SyntheticCleanupFailure < StandardError
end

class AgedConsumer
RUBY
  cat "$work/aging-methods.rb"
  cat "$work/mutation-methods.rb"
  cat <<'RUBY'
  attr_reader :events, :warnings

  def initialize(fail_progress_at: nil, failure_stage: nil, primary_error: nil,
                 cleanup_error: nil, cleanup_output: JSON.generate('cleanupComplete' => true))
    @events = []
    @warnings = []
    @now = 0.0
    @progress_calls = 0
    @fail_progress_at = fail_progress_at
    @failure_stage = failure_stage
    @primary_error = primary_error
    @counters = WORKLOAD_DIMENSIONS.to_h { |dimension| [dimension, 1] }
    @machine = FakeMachine.new(@events, cleanup_error, cleanup_output)
  end

  def machine
    @machine
  end

  def warn(message)
    @warnings << message
  end

  def monotonic_seconds
    @now
  end

  def aging_sleep(seconds)
    raise "unexpected sleep duration #{seconds}" unless seconds == 60

    @events << [:sleep, seconds]
    @now += seconds
  end

  def workload_snapshot
    raise @primary_error if @failure_stage == :snapshot

    @events << :snapshot
    @counters.dup
  end

  def workload_progress(baseline)
    raise @primary_error if @failure_stage == :progress

    @progress_calls += 1
    raise SyntheticProgressFailure, 'synthetic progress failure' if @progress_calls == @fail_progress_at
    raise 'progress baseline changed' unless baseline == @counters

    @events << :progress
    @counters = @counters.transform_values { |value| value + 1 }
  end

  def load_set(progress_log)
    @events << :forward
    raise @primary_error if @failure_stage == :forward

    before = workload_snapshot
    after = workload_progress(before)
    progress_log << {release: '6.12.113.1', before: before, after: after}
    [{release: '6.12.113.1', enabled: 1, transition: 0, replace: 0}]
  end

  def reverse_set(progress_log)
    @events << :reverse
    raise @primary_error if @failure_stage == :reverse

    before = workload_snapshot
    after = workload_progress(before)
    progress_log << {
      removedRelease: '6.12.113.1',
      release: '6.12.113',
      before: before,
      after: after,
    }
    [{removedRelease: '6.12.113.1', release: '6.12.113'}]
  end
end

class FakeMachine
  attr_reader :commands

  def initialize(events, cleanup_error, cleanup_output)
    @events = events
    @commands = []
    @cleanup_error = cleanup_error
    @cleanup_output = cleanup_output
  end

  def succeeds(command, timeout:)
    @commands << command
    case command
    when 'livepatch-generic-workload start'
      raise 'start timeout changed' unless timeout == 30

      @events << :start
      ['', '']
    when 'livepatch-generic-workload cleanup'
      raise 'cleanup timeout changed' unless timeout == 60

      @events << :cleanup
      raise @cleanup_error unless @cleanup_error.nil?

      ['', @cleanup_output]
    else
      raise "unexpected machine command: #{command}"
    end
  end
end

settings = {
  'evidenceClass' => 'development-short',
  'dwellSeconds' => 300,
  'developmentDwellSeconds' => 300,
  'releaseDwellSeconds' => 1800,
  'checkpointSeconds' => 60,
}
consumer = AgedConsumer.new
result = consumer.run_workload_transition(settings)
aging = result.fetch(:aging)
raise 'aging evidence class changed' unless aging.fetch(:evidenceClass) == 'development-short'
raise 'aging required duration changed' unless aging.fetch(:requiredSeconds) == 300
raise 'aging observed duration changed' unless aging.fetch(:observedSeconds) == 300
raise 'aging policy changed' unless aging.values_at(
  :developmentDwellSeconds, :releaseDwellSeconds, :checkpointSeconds
) == [300, 1800, 60]
raise 'aging checkpoint count changed' unless aging.fetch(:checkpoints).length == 5
raise 'aging elapsed checkpoints changed' unless aging.fetch(:checkpoints).map {
  |checkpoint| checkpoint.fetch(:elapsedSeconds)
} == [60, 120, 180, 240, 300]
aging.fetch(:checkpoints).each do |checkpoint|
  WORKLOAD_DIMENSIONS.each do |dimension|
    raise "aging counter did not progress: #{dimension}" unless
      checkpoint.fetch(:after).fetch(dimension) > checkpoint.fetch(:before).fetch(dimension)
  end
end
raise 'forward observation changed' unless result.fetch(:forward).length == 1
raise 'reverse observation changed' unless result.fetch(:reverse).length == 1
raise 'busy cleanup was not complete' unless result.dig(:busy, :cleanupComplete) == true
raise 'workload did not start first' unless consumer.events.first == :start
raise 'aging did not precede forward convergence' unless
  consumer.events.rindex([:sleep, 60]) < consumer.events.index(:forward)
raise 'forward/reverse order changed' unless consumer.events.index(:forward) < consumer.events.index(:reverse)
raise 'cleanup did not run last' unless consumer.events.last == :cleanup

failing = AgedConsumer.new(fail_progress_at: 2)
begin
  failing.run_workload_transition(settings)
  raise 'aged helper failure unexpectedly succeeded'
rescue SyntheticProgressFailure
  raise 'cleanup did not run after helper failure' unless failing.events.last == :cleanup
  raise 'forward convergence ran after helper failure' if failing.events.include?(:forward)
end

assert_failure = lambda do |instance, aging_settings, expected|
  backtrace = expected.backtrace.dup
  message = expected.message.dup
  begin
    instance.run_workload_transition(aging_settings)
    raise 'failed transition returned a success result'
  rescue Exception => actual
    raise 'primary exception object/class changed' unless actual.equal?(expected) && actual.class == expected.class
    raise 'primary exception message changed' unless actual.message == message
    raise 'primary exception backtrace changed' unless actual.backtrace == backtrace
  end
end

exception = lambda do |type, message|
  error = type.new(message)
  error.set_backtrace(["original-transition.rb:17:in `transition'"])
  error
end

[nil, settings].each do |aging_settings|
  successful = AgedConsumer.new
  value = successful.run_workload_transition(aging_settings)
  raise 'successful cleanup was not recorded' unless value.dig(:busy, :cleanupComplete) == true
  raise 'busy/aged selection changed' unless value.fetch(:aging).nil? == aging_settings.nil?
  raise 'successful transition emitted cleanup warning' unless successful.warnings.empty?

  [:snapshot, :progress, :forward, :reverse].each do |stage|
    [SyntheticProgressFailure, OsVm::TimeoutError].each do |primary_class|
      [nil, SyntheticCleanupFailure].each do |cleanup_class|
        primary = exception.call(primary_class, "primary #{stage} failure")
        secondary = cleanup_class.nil? ? nil : exception.call(cleanup_class, 'secondary cleanup failure')
        instance = AgedConsumer.new(failure_stage: stage, primary_error: primary, cleanup_error: secondary)
        assert_failure.call(instance, aging_settings, primary)
        raise 'usable-channel cleanup was not attempted exactly once' unless instance.events.count(:cleanup) == 1
        if secondary.nil?
          raise 'successful cleanup emitted a warning' unless instance.warnings.empty?
        else
          raise 'secondary cleanup failure was not reported separately' unless instance.warnings == [
            'generic workload cleanup failed (SyntheticCleanupFailure): secondary cleanup failure',
          ]
        end
      end
    end

    primary = exception.call(OsVm::UnrecoverableTimeoutError, "unrecoverable #{stage} failure")
    instance = AgedConsumer.new(failure_stage: stage, primary_error: primary)
    assert_failure.call(instance, aging_settings, primary)
    raise 'command sent after unrecoverable timeout' unless instance.machine.commands == [
      'livepatch-generic-workload start',
    ]
    raise 'cleanup attempted on failed channel' if instance.events.include?(:cleanup)
    raise 'incomplete cleanup was not reported' unless instance.warnings == [
      'generic workload cleanup incomplete: command channel is unrecoverable; cleanup not attempted',
    ]
  end

  cleanup_error = exception.call(SyntheticCleanupFailure, 'cleanup after successful body failed')
  instance = AgedConsumer.new(cleanup_error: cleanup_error)
  assert_failure.call(instance, aging_settings, cleanup_error)

  ['not-json', '{}', '{"cleanupComplete":false}', '{"cleanupComplete":true,"extra":true}'].each do |output|
    instance = AgedConsumer.new(cleanup_output: output)
    begin
      instance.run_workload_transition(aging_settings)
      raise 'malformed/incomplete cleanup returned a success result'
    rescue JSON::ParserError
      raise 'unexpected JSON parsing failure' unless output == 'not-json'
    rescue RuntimeError => error
      raise unless error.message == 'generic workload cleanup was incomplete'
    end
    primary = exception.call(SyntheticProgressFailure, 'primary with malformed cleanup')
    instance = AgedConsumer.new(failure_stage: :forward, primary_error: primary, cleanup_output: output)
    assert_failure.call(instance, aging_settings, primary)
    raise 'malformed cleanup did not report a secondary failure' unless instance.warnings.length == 1 &&
      instance.warnings.first.start_with?('generic workload cleanup failed (')
  end
end

# The extracted real wrapper remains an exact direct call when this row has
# no busy/aged observer allocation; lifecycle/failure-recovery stay unchanged.
context = AgedConsumer.new
calls = []
caller_thread = Thread.current
fake = Object.new
fake.define_singleton_method(:succeeds) do |command, timeout:|
  raise 'mutation moved off the original calling thread' unless Thread.current.equal?(caller_thread)
  calls << [command, timeout]
  [0, command]
end
context.instance_variable_set(:@machine, fake)
member = {'identity' => {'moduleName' => 'lp_selected'}, 'release' => '6.12.48.1'}
['insmod /exact/module.ko', "sh -c 'echo 0 > /sys/kernel/livepatch/lp_selected/enabled'", 'rmmod lp_selected'].zip(
  %w[insmod disable rmmod],
).each do |command, operation|
  raise 'direct mutation return changed' unless context.mutation_succeeds(member, operation, command) == [0, command]
end
raise 'unexpected mutation command or timeout' unless calls == [
  ['insmod /exact/module.ko', 180],
  ["sh -c 'echo 0 > /sys/kernel/livepatch/lp_selected/enabled'", 180],
  ['rmmod lp_selected', 180],
]
puts 'generic actual mutation direct-call preservation matrix passed'

RUBY
  cat <<'RUBY'
# Execute the real forward/reverse callers as well as both mutation branches.
class ActualMutationConsumer < AgedConsumer
  ROW = {}
RUBY
  cat "$work/wait-enabled.rb" "$work/load-set.rb" "$work/reverse-set.rb"
  cat <<'RUBY'
  attr_accessor :on_snapshot
  attr_reader :messages, :calls, :snapshots

  def initialize(observed:, consumed:, primary:)
    super()
    @mutation_observations = observed ? 0 : nil
    @mutation_nmi_attempted = consumed
    @messages, @calls, @snapshots = [], [], []
    @ready = Queue.new
    @captured_set = {'members' => [{'identity' => {
      'moduleName' => 'lp_selected', 'module' => '/exact/module.ko',
    }, 'release' => '6.12.48.1'}]}
    @set = {'members' => [{'release' => '6.12.48.1'}], 'kernelVersion' => '6.12.48'}
    @machine = Object.new
    owner = self
    @machine.define_singleton_method(:succeeds) do |command, timeout: nil|
      owner.record_command(command, timeout, primary)
    end
    @machine.define_singleton_method(:wait_until_succeeds) do |command, timeout:|
      owner.calls << [:convergence, command, timeout, owner.monotonic_seconds]
    end
  end

  def record_command(command, timeout, primary)
    @calls << [:command, command, timeout, @now]
    return [0, ''] if command.start_with?('test ')

    @ready.pop.join unless @mutation_observations.nil?
    @now += 75
    raise primary unless primary.nil?

    [0, 'primary result']
  end

  def mutation_diagnostic_wait(_condition, _mutex, seconds)
    @now += seconds
    @ready << Thread.current
  end

  def puts(message)
    @messages << message
  end

  def shell(value)
    value
  end

  def patch_dir(name)
    "/sys/kernel/livepatch/#{name}"
  end

  def wait_completed_disable(_name); end
  def wait_removed(_name); end

  def expect(actual)
    Object.new.tap do |matcher|
      matcher.define_singleton_method(:to) { |expected| raise 'release mismatch' unless actual == expected }
    end
  end

  def eq(expected)
    expected
  end
end

module VpsadminosFailureLogs
  class << self
    attr_accessor :consumer

    def livepatch_snapshot(_machine, _identity, _operation, **options)
      consumer.snapshots << options
      consumer.on_snapshot&.call
      {status: 0, output: 'snapshot'}
    end
  end
end

intel = '6.12.48.1--set-vendor-busy-transition--intel'
[intel, '6.12.48.1--set-vendor-busy-transition--amd', "#{intel}-other"].each do |row|
  [false, true].each do |observed|
    [false, true].each do |consumed|
      klass = ActualMutationConsumer
      klass::ROW.replace('rowId' => row)
      instance = klass.new(observed: observed, consumed: consumed, primary: nil)
      VpsadminosFailureLogs.consumer = instance
      instance.load_set
      insertion = instance.calls.find { |call| call[1] == 'insmod /exact/module.ko' }
      raise 'unexpected insertion timeout' unless insertion[2] == 180
      convergence = instance.calls.find { |call| call.first == :convergence }
      raise 'convergence did not start separately after insertion' unless
        convergence[2..] == [180, (observed ? 30 : 0) + 75]
      raise 'observer count changed' unless instance.snapshots.length == (observed ? 1 : 0)
      if observed
        options = instance.snapshots.fetch(0)
        raise 'observer deadline changed' unless options[:deadline] == 45
        raise 'NMI consumption changed insertion selection' unless options[:nmi_backtrace] == (row == intel && !consumed)
      end
      instance.reverse_set
      reverse = instance.calls.select { |call| call.first == :command && call[1].match?(/^(sh -c|rmmod)/) }
      raise 'unexpected reverse timeout' unless reverse.length == 2 && reverse.all? { |call| call[2] == 180 }
      raise 'duplicate mutation observer' unless instance.snapshots.length == (observed ? 3 : 0)
    end
  end
end

# A secondary snapshot failure cannot replace the insertion timeout.
[false, true].each do |observed|
  klass = ActualMutationConsumer
  klass::ROW.replace('rowId' => intel)
  primary = exception.call(OsVm::TimeoutError, 'primary insertion timeout')
  backtrace = primary.backtrace.dup
  instance = klass.new(observed: observed, consumed: false, primary: primary)
  instance.on_snapshot = -> { raise 'secondary snapshot error' }
  VpsadminosFailureLogs.consumer = instance
  begin
    instance.load_set
    raise 'failed insertion returned'
  rescue OsVm::TimeoutError => actual
    raise 'primary insertion exception changed' unless actual.equal?(primary) && actual.backtrace == backtrace
  end
  raise 'convergence followed failed insertion' if instance.calls.any? { |call| call.first == :convergence }
  raise 'primary timeout allowance changed' unless instance.calls.first[2] == 180
end
puts 'generic mutation and separate convergence timeout matrix passed'

puts 'generic primary exception and strict cleanup busy/aged matrix passed'
puts 'generic aged-transition helper and consumer matrix passed'
RUBY
} >"$work/aging-method-matrix.rb"

"$ruby" -c "$work/aging-method-matrix.rb" >/dev/null
"$ruby" "$work/aging-method-matrix.rb" "$repository_root/osvm/lib/osvm/exceptions.rb"

make_marker() {
  local row_id=$1
  local profile_id=$2
  local role=$3
  local output=$4

  jq -cn \
    --arg rowId "$row_id" \
    --arg profileId "$profile_id" \
    --arg role "$role" \
    --argjson dimensions "$dimensions" \
    --argjson one "$counters_one" \
    --argjson two "$counters_two" \
    --argjson three "$counters_three" '
    def counters($value): {
      cpu: $value,
      scheduler: $value,
      forkExec: $value,
      cgroupMigration: $value,
      loopbackNetwork: $value,
      filesystemIntegrity: $value
    };
    {
      schemaVersion: 1,
      contract: "generic-livepatch-safety-v1",
      rowId: $rowId,
      setId: "6.12.113.1",
      profileId: $profileId,
      role: $role,
      platform: {
        id: "amd",
        architecture: "x86_64",
        cpuVendor: "AuthenticAMD",
        hypervisorFlag: true,
        hypervisorVendor: "KVM",
        admitted: true
      },
      members: ["6.12.113.1"],
      forward: [{release: "6.12.113.1", enabled: 1, transition: 0, replace: 0}],
      reverse: [{removedRelease: "6.12.113.1", release: "6.12.113"}],
      busy: (
        if $role == "busy-transition" or $role == "aged-transition" then {
          dimensions: $dimensions,
          initial: $one,
          forwardProgress: [{
            release: "6.12.113.1",
            before: (if $role == "aged-transition" then counters(6) else $one end),
            after: (if $role == "aged-transition" then counters(7) else $two end)
          }],
          reverseProgress: [{
            removedRelease: "6.12.113.1",
            release: "6.12.113",
            before: (if $role == "aged-transition" then counters(7) else $two end),
            after: (if $role == "aged-transition" then counters(8) else $three end)
          }],
          final: (if $role == "aged-transition" then counters(8) else $three end),
          cleanupComplete: true
        } else null end
      ),
      aging: (
        if $role == "aged-transition" then {
          evidenceClass: "development-short",
          developmentDwellSeconds: 300,
          releaseDwellSeconds: 1800,
          requiredSeconds: 300,
          observedSeconds: 300,
          checkpointSeconds: 60,
          checkpoints: [
            {elapsedSeconds: 60, before: counters(1), after: counters(2)},
            {elapsedSeconds: 120, before: counters(2), after: counters(3)},
            {elapsedSeconds: 180, before: counters(3), after: counters(4)},
            {elapsedSeconds: 240, before: counters(4), after: counters(5)},
            {elapsedSeconds: 300, before: counters(5), after: counters(6)}
          ]
        } else null end
      ),
      failureRecovery: (
        if $role == "failure-recovery" then {
          duplicateInsertionRefused: true,
          enabledRemovalRefused: true,
          tipUnchangedAfterDuplicate: true,
          tipUnchangedAfterRemoval: true,
          predecessorRestored: true
        } else null end
      ),
      kernelHealth: {clean: true, fatalNoiseCount: 0}
    }
  ' >"$output"
}

make_marker generic-lifecycle-amd set/vendor-lifecycle lifecycle "$work/lifecycle.json"
make_marker generic-busy-amd set/vendor-busy-transition busy-transition "$work/busy.json"
make_marker generic-failure-amd set/vendor-failure-recovery failure-recovery "$work/failure.json"
make_marker generic-aged-amd set/vendor-aged-transition aged-transition "$work/aged.json"

jq -c '
  def counters($value): {
    cpu: $value,
    scheduler: $value,
    forkExec: $value,
    cgroupMigration: $value,
    loopbackNetwork: $value,
    filesystemIntegrity: $value
  };
  .aging.evidenceClass = "release"
  | .aging.requiredSeconds = 1800
  | .aging.observedSeconds = 1800
  | .aging.checkpoints = [
      range(1; 31) as $checkpoint
      | {
          elapsedSeconds: ($checkpoint * 60),
          before: counters($checkpoint),
          after: counters($checkpoint + 1)
        }
    ]
  | .busy.forwardProgress[0].before = counters(31)
  | .busy.forwardProgress[0].after = counters(32)
  | .busy.reverseProgress[0].before = counters(32)
  | .busy.reverseProgress[0].after = counters(33)
  | .busy.final = counters(33)
' "$work/aged.json" >"$work/aged-release.json"

summary_positive='[2026-11-15 11:11:30 +0100] 1 tests successful'
summary_negative='[2026-11-15 03:11:30 -0700] 1 tests successful'

run_validator() {
  local label=$1
  local row_id=$2
  local marker=$3
  local runner_status=$4
  local summary=$5
  local extra=${6-}
  local copies=${7-1}
  local summary_copies=${8-1}
  local semantic_extra=${9-}
  local plan=${10-$work/plan.json}
  local state="$work/case-$label"
  local result_state="$state/os-test-generic"

  mkdir -p "$result_state"
  printf '%s\n' "$runner_status" >"$state/runner.status"
  : >"$state/test.log"
  : >"$result_state/test-runner.log"
  for ((index = 0; index < summary_copies; index++)); do
    [[ -z "$summary" ]] || printf '%s\n' "$summary" >>"$state/test.log"
  done
  for ((index = 0; index < copies; index++)); do
    printf 'VPSADMINOS_LIVEPATCH_GENERIC_RESULT %s\n' \
      "$(cat "$marker")" >>"$result_state/test-runner.log"
  done
  [[ -z "$extra" ]] || printf '%s\n' "$extra" >>"$state/test.log"
  [[ -z "$semantic_extra" ]] || \
    printf '%s\n' "$semantic_extra" >>"$result_state/test-runner.log"

  "$validator" \
    --plan "$plan" \
    --capture "$work/capture.json" \
    --row-id "$row_id" \
    --state-dir "$state" \
    --runner-log "$state/test.log" \
    --semantic-log "$result_state/test-runner.log" \
    --runner-status "$runner_status" \
    --output "$state/result.json"
}

expect_accept() {
  local label=$1
  local row_id=$2
  local marker=$3
  local summary=${4-$summary_positive}
  local plan=${5-$work/plan.json}
  local runner_extra=${6-}
  local semantic_extra=${7-}
  run_validator "$label" "$row_id" "$marker" 0 "$summary" "$runner_extra" 1 1 "$semantic_extra" "$plan"
  local tmp
  for tmp in "$work/case-$label"/.generic-*; do
    [[ ! -e "$tmp" ]] || { echo "unexpected validator file: $tmp" >&2; exit 1; }
  done
  jq -e --arg rowId "$row_id" '
    .schemaVersion == 1
    and .rowId == $rowId
    and .accepted == true
    and .runnerStatus == 0
    and .validator.id == "builtin/generic-livepatch-safety-v1"
    and .validator.status == "accepted"
    and .semantic.contract == "generic-livepatch-safety-v1"
  ' "$work/case-$label/result.json" >/dev/null
}

expect_aged_plan_refuse() {
  local label=$1
  local plan=$2
  local marker=$3
  if run_validator "$label" generic-aged-amd "$marker" 0 "$summary_positive" \
    '' 1 1 '' "$plan" >"$work/$label.stdout" 2>"$work/$label.stderr"; then
    echo "aged plan/marker mismatch unexpectedly succeeded: $label" >&2
    exit 1
  fi
  [[ ! -e "$work/case-$label/result.json" ]]
}

expect_refuse() {
  local label=$1
  shift
  if run_validator "$label" "$@" >"$work/$label.stdout" 2>"$work/$label.stderr"; then
    echo "refusal case unexpectedly succeeded: $label" >&2
    exit 1
  fi
  [[ ! -e "$work/case-$label/result.json" ]]
}

expect_accept lifecycle generic-lifecycle-amd "$work/lifecycle.json" "$summary_positive"
expect_accept busy generic-busy-amd "$work/busy.json" "$summary_negative"
expect_accept failure generic-failure-amd "$work/failure.json" "$summary_positive"
expect_accept aged generic-aged-amd "$work/aged.json" "$summary_negative"
expect_accept aged-release generic-aged-amd "$work/aged-release.json" \
  "$summary_positive" "$work/plan-release.json"
expect_accept scheduler-warning generic-lifecycle-amd "$work/lifecycle.json" \
  "$summary_positive" "$work/plan.json" \
  '[2026-12-04 11:28:59 +0100] WARNING: Test kernel/livepatch-set@6.12.48.1--set-vendor-busy-transition--amd requests resources beyond the scheduler limits (requested: machines=1, memory=8.0 GiB, shm=8.0 GiB, cpus=8; available: memory=0 MiB/28.1 GiB, shm=0 MiB/1.3 GiB, cpus=0/96, running=0); running it alone may exhaust the host'
expect_accept application-warning generic-lifecycle-amd "$work/lifecycle.json" \
  "$summary_positive" "$work/plan.json" \
  'WARNING: application cache is cold'
diagnostic='Generic livepatch mutation diagnostic: '
expect_accept slow-mutation generic-busy-amd "$work/busy.json" \
  "$summary_positive" "$work/plan.json" '' \
  "$diagnostic"'{"operation":"insmod","snapshot":{"output":"/sys/kernel/livepatch/lp/transition: 1\nerror.cpu: missing/raced\nwatchdog\nunrelated timeout\nmodule verification failed"}}'
expect_accept snapshot-error generic-aged-amd "$work/aged.json" \
  "$summary_positive" "$work/plan.json" '' \
  "$diagnostic"'{"operation":"disable","error":"diagnostic channel unavailable"}'
expect_aged_plan_refuse aged-release-with-development-plan \
  "$work/plan.json" "$work/aged-release.json"
expect_aged_plan_refuse aged-development-with-release-plan \
  "$work/plan-release.json" "$work/aged.json"

jq -c '.role = "failure-recovery"' "$work/lifecycle.json" >"$work/wrong-role.json"
jq -c '.platform.id = "intel"' "$work/lifecycle.json" >"$work/wrong-platform.json"
jq -c '.busy = null' "$work/busy.json" >"$work/missing-busy.json"
jq -c '.busy.forwardProgress[0].after.cpu = 1' "$work/busy.json" >"$work/stalled-counter.json"
jq -c '.busy.cleanupComplete = false' "$work/busy.json" >"$work/missing-cleanup.json"
jq -c '.failureRecovery.enabledRemovalRefused = false' "$work/failure.json" >"$work/missing-refusal.json"
jq -c '.kernelHealth.fatalNoiseCount = 1' "$work/lifecycle.json" >"$work/unclean-marker.json"
jq -c '.aging.observedSeconds = 299' "$work/aged.json" >"$work/aged-under-duration.json"
jq -c '.aging.checkpoints[2].after.cpu = .aging.checkpoints[2].before.cpu' \
  "$work/aged.json" >"$work/aged-stalled.json"
jq -c '.aging.checkpoints[2].elapsedSeconds = 120' \
  "$work/aged.json" >"$work/aged-nonmonotonic.json"
jq -c '.aging.checkpoints[1].after.scheduler = "invalid"' \
  "$work/aged.json" >"$work/aged-malformed-checkpoint.json"
jq -c '.aging.evidenceClass = "release"' \
  "$work/aged.json" >"$work/aged-settings-mismatch.json"
jq -c '.busy.cleanupComplete = false' "$work/aged.json" >"$work/aged-missing-cleanup.json"
jq -c '.kernelHealth.fatalNoiseCount = 1' "$work/aged.json" >"$work/aged-unclean.json"
printf '{invalid-json\n' >"$work/malformed.json"
printf '{}\n' >"$work/empty.json"

expect_refuse wrong-role generic-lifecycle-amd "$work/wrong-role.json" 0 "$summary_positive"
expect_refuse wrong-platform generic-lifecycle-amd "$work/wrong-platform.json" 0 "$summary_positive"
expect_refuse missing-busy generic-busy-amd "$work/missing-busy.json" 0 "$summary_positive"
expect_refuse stalled-counter generic-busy-amd "$work/stalled-counter.json" 0 "$summary_positive"
expect_refuse missing-cleanup generic-busy-amd "$work/missing-cleanup.json" 0 "$summary_positive"
expect_refuse missing-refusal generic-failure-amd "$work/missing-refusal.json" 0 "$summary_positive"
expect_refuse unclean-marker generic-lifecycle-amd "$work/unclean-marker.json" 0 "$summary_positive"
expect_refuse malformed generic-lifecycle-amd "$work/malformed.json" 0 "$summary_positive"
expect_refuse duplicate generic-lifecycle-amd "$work/lifecycle.json" 0 "$summary_positive" '' 2
expect_refuse nonzero-runner generic-lifecycle-amd "$work/lifecycle.json" 1 "$summary_positive"
expect_refuse missing-summary generic-lifecycle-amd "$work/lifecycle.json" 0 ''
expect_refuse unprefixed-summary generic-lifecycle-amd "$work/lifecycle.json" 0 '1 tests successful'
expect_refuse malformed-summary generic-lifecycle-amd "$work/lifecycle.json" 0 \
  '[2026-11-15 11:11 +0100] 1 tests successful'
expect_refuse wrong-count-summary generic-lifecycle-amd "$work/lifecycle.json" 0 \
  '[2026-11-15 11:11:30 +0100] 2 tests successful'
expect_refuse duplicate-summary generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" '' 1 2
expect_refuse embedded-suffix-summary generic-lifecycle-amd "$work/lifecycle.json" 0 \
  '[2026-11-15 11:11:30 +0100] 1 tests successful suffix'
expect_refuse fatal-noise generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" 'kernel BUG at synthetic.c:1'
expect_refuse child-fatal-noise generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" '' 1 1 'kernel BUG at synthetic.c:1'
expect_refuse runner-kernel-warning-cpu generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" '[2026-12-04 11:11:30 +0100] kernel: WARNING: CPU: 3 PID: 42 at synthetic.c:1'
expect_refuse runner-kernel-warning-at generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" 'relay prefix: WARNING: at synthetic.c:2 synthetic_function+0x1/0x2'
expect_refuse semantic-kernel-warning generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" '' 1 1 'WARNING: synthetic guest warning'
expect_refuse snapshot-livepatch-error generic-busy-amd "$work/busy.json" 0 \
  "$summary_positive" '' 1 1 "$diagnostic"'{"snapshot":{"output":"before\nlivepatch: patching failed\nafter"}}'
expect_refuse snapshot-warning generic-busy-amd "$work/busy.json" 0 \
  "$summary_positive" '' 1 1 "$diagnostic"'{"snapshot":{"output":"WARNING: synthetic guest warning"}}'
expect_refuse snapshot-malformed generic-busy-amd "$work/busy.json" 0 \
  "$summary_positive" '' 1 1 "$diagnostic"'{"snapshot":'
expect_refuse snapshot-non-object generic-busy-amd "$work/busy.json" 0 \
  "$summary_positive" '' 1 1 "$diagnostic"'null'
expect_refuse runner-rss-failure generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" 'BUG: Bad rss-counter state mm:0000000000000001 type:MM_FILEPAGES val:11'
expect_refuse semantic-rss-failure generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" '' 1 1 \
  'BUG: Bad rss-counter state mm:0000000000000001 type:MM_FILEPAGES val:11'
expect_refuse runner-panic generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" 'Kernel panic - not syncing: synthetic panic'
expect_refuse semantic-panic generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" '' 1 1 'Kernel panic - not syncing: synthetic panic'
expect_refuse mixed-benign-warning-and-fatal generic-lifecycle-amd "$work/lifecycle.json" 0 \
  "$summary_positive" 'WARNING: application cache is cold; kernel BUG at synthetic.c:3'
expect_refuse aged-under-duration generic-aged-amd "$work/aged-under-duration.json" 0 "$summary_positive"
expect_refuse aged-stalled generic-aged-amd "$work/aged-stalled.json" 0 "$summary_positive"
expect_refuse aged-nonmonotonic generic-aged-amd "$work/aged-nonmonotonic.json" 0 "$summary_positive"
expect_refuse aged-malformed-checkpoint generic-aged-amd "$work/aged-malformed-checkpoint.json" 0 "$summary_positive"
expect_refuse aged-settings-mismatch generic-aged-amd "$work/aged-settings-mismatch.json" 0 "$summary_positive"
expect_refuse aged-missing-cleanup generic-aged-amd "$work/aged-missing-cleanup.json" 0 "$summary_positive"
expect_refuse aged-unclean generic-aged-amd "$work/aged-unclean.json" 0 "$summary_positive"

mkdir "$work/case-smoke"
mkdir "$work/case-smoke/os-test-generic"
printf '0\n' >"$work/case-smoke/runner.status"
printf '%s\n' "$summary_positive" >"$work/case-smoke/test.log"
: >"$work/case-smoke/os-test-generic/test-runner.log"
if "$validator" \
  --plan "$work/plan.json" \
  --capture "$work/capture.json" \
  --row-id generic-lifecycle-amd \
  --state-dir "$work/case-smoke" \
  --runner-log "$work/case-smoke/test.log" \
  --semantic-log "$work/case-smoke/os-test-generic/test-runner.log" \
  --runner-status 0 \
  --output "$work/case-smoke/result.json" \
  >"$work/smoke.stdout" 2>"$work/smoke.stderr"; then
  echo "exit-zero smoke case unexpectedly succeeded" >&2
  exit 1
fi
[[ ! -e "$work/case-smoke/result.json" ]]

mkdir "$work/results-full"
for mapping in \
  "generic-aged-amd:aged" \
  "generic-lifecycle-amd:lifecycle" \
  "generic-busy-amd:busy" \
  "generic-failure-amd:failure"; do
  row_id=${mapping%%:*}
  label=${mapping#*:}
  mkdir "$work/results-full/$row_id"
  cp "$work/case-$label/result.json" "$work/results-full/$row_id/result.json"
done

run_campaign() {
  local label=$1
  local directory=$2
  "$verifier" \
    --plan "$work/plan.json" \
    --results-dir "$directory" \
    --output "$work/$label.json"
}

run_campaign full "$work/results-full"
jq -e '.schemaVersion == 1 and .accepted == true and .plannedRows == 4 and (.receipts | length) == 4' \
  "$work/full.json" >/dev/null

cp -a "$work/results-full" "$work/results-missing"
rm "$work/results-missing/generic-busy-amd/result.json"
if run_campaign missing "$work/results-missing"; then
  echo "missing campaign receipt unexpectedly succeeded" >&2
  exit 1
fi

cp -a "$work/results-full" "$work/results-failed"
jq '.accepted = false | .validator.status = "rejected"' \
  "$work/results-failed/generic-busy-amd/result.json" >"$work/failed-result.json"
mv "$work/failed-result.json" "$work/results-failed/generic-busy-amd/result.json"
if run_campaign failed "$work/results-failed"; then
  echo "failed campaign receipt unexpectedly succeeded" >&2
  exit 1
fi

cp -a "$work/results-missing" "$work/results-canceled"
if run_campaign canceled "$work/results-canceled"; then
  echo "canceled campaign receipt unexpectedly succeeded" >&2
  exit 1
fi

cp -a "$work/results-full" "$work/results-duplicate"
mkdir "$work/results-duplicate/duplicate"
cp "$work/results-full/generic-busy-amd/result.json" "$work/results-duplicate/duplicate/result.json"
if run_campaign duplicate "$work/results-duplicate"; then
  echo "duplicate campaign receipt unexpectedly succeeded" >&2
  exit 1
fi

cp -a "$work/results-full" "$work/results-unplanned"
jq '.rowId = "unplanned-row" | .semantic.rowId = "unplanned-row"' \
  "$work/results-unplanned/generic-busy-amd/result.json" >"$work/unplanned-result.json"
mv "$work/unplanned-result.json" "$work/results-unplanned/generic-busy-amd/result.json"
if run_campaign unplanned "$work/results-unplanned"; then
  echo "unplanned campaign receipt unexpectedly succeeded" >&2
  exit 1
fi

cp -a "$work/results-full" "$work/results-no-semantic"
jq 'del(.semantic)' "$work/results-no-semantic/generic-busy-amd/result.json" \
  >"$work/no-semantic-result.json"
mv "$work/no-semantic-result.json" "$work/results-no-semantic/generic-busy-amd/result.json"
if run_campaign no-semantic "$work/results-no-semantic"; then
  echo "generic result without semantic evidence unexpectedly succeeded" >&2
  exit 1
fi

source "$reverse_fixture"
check_generic_reverse

source "$profile_fixture"
run_profile_case generic-success \
  "$work/plan.json" "$work/capture.json" generic-lifecycle-amd \
  "$work/lifecycle.json" VPSADMINOS_LIVEPATCH_GENERIC_RESULT
jq -e '.accepted == true and .semantic.role == "lifecycle"' \
  "$work/profile-generic-success/result.json" >/dev/null
[[ $(cat "$work/profile-generic-success/selector.txt") == \
  'kernel/livepatch-set@generic-lifecycle-amd' ]]

for profile_case in \
  no-result duplicate-result symlink-result config-escape dangling-config \
  missing-config nonregular-config wrong-name wrong-profile wrong-set \
  wrong-runner unsuccessful missing-inner \
  marker-outer duplicate-marker malformed-marker outer-fatal inner-fatal; do
  expect_profile_refuse "$profile_case" \
    "$work/plan.json" "$work/capture.json" generic-lifecycle-amd \
    "$work/lifecycle.json" VPSADMINOS_LIVEPATCH_GENERIC_RESULT "$profile_case"
done

for changed_document in plan capture; do
  cp "$work/plan.json" "$work/change-plan.json"
  cp "$work/capture.json" "$work/change-capture.json"
  expect_profile_refuse "changed-$changed_document" \
    "$work/change-plan.json" "$work/change-capture.json" generic-lifecycle-amd \
    "$work/lifecycle.json" VPSADMINOS_LIVEPATCH_GENERIC_RESULT "changed-$changed_document"
done

if "$validator" \
  --plan "$work/plan.json" \
  --capture "$work/capture.json" \
  --row-id generic-lifecycle-amd \
  --state-dir "$work/profile-generic-success" \
  --runner-log "$work/profile-generic-success/test.log" \
  --semantic-log "$work/profile-generic-success/test.log" \
  --runner-status 0 \
  --output "$work/profile-generic-success/outer-as-semantic.json"; then
  echo 'outer controller log unexpectedly accepted as semantic log' >&2
  exit 1
fi
[[ ! -e "$work/profile-generic-success/outer-as-semantic.json" ]]

jq '(.rows[] | select(.rowId == "generic-lifecycle-amd") | .validator)
  = "builtin/test-runner"' "$work/plan.json" >"$work/status-only-plan.json"
expect_profile_refuse status-only \
  "$work/status-only-plan.json" "$work/capture.json" generic-lifecycle-amd \
  "$work/lifecycle.json" VPSADMINOS_LIVEPATCH_GENERIC_RESULT no-result

printf 'livepatch profile result handoff matrix passed\n'
printf 'generic livepatch safety validator matrix passed\n'
