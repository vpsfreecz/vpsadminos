#!/usr/bin/env bash

set -euo pipefail

expected_fix_id=conntrack-ipv6-fragment-reader
expected_oracle_id=conntrack-ipv6-transport-operation-safety
expected_operation_label='valid IPv6 fragment reassembly with conntrack and nftables counter progress'
expected_adapter=os/livepatches/batches/6.12.120/4/qualification/helpers/conntrack-ipv6-fragment-reader.nix
expected_validator=os/livepatches/batches/6.12.120/4/qualification/validators/conntrack-ipv6-fragment-reader.sh

usage() {
  cat >&2 <<'EOF'
usage: conntrack-ipv6-fragment-reader.sh --plan FILE --capture FILE --row-id ID \
       --state-dir DIR --runner-log FILE --semantic-log FILE \
       --runner-status STATUS --output FILE
EOF
  exit 2
}

fail() {
  echo "$expected_oracle_id: $*" >&2
  exit 1
}

plan=
capture=
row_id=
state_dir=
runner_log=
semantic_log=
runner_status=
output=

while (($#)); do
  case "$1" in
    --capture)
      (($# >= 2)) || usage
      capture=$2
      shift 2
      ;;
    --output)
      (($# >= 2)) || usage
      output=$2
      shift 2
      ;;
    --plan)
      (($# >= 2)) || usage
      plan=$2
      shift 2
      ;;
    --row-id)
      (($# >= 2)) || usage
      row_id=$2
      shift 2
      ;;
    --runner-log)
      (($# >= 2)) || usage
      runner_log=$2
      shift 2
      ;;
    --runner-status)
      (($# >= 2)) || usage
      runner_status=$2
      shift 2
      ;;
    --semantic-log)
      (($# >= 2)) || usage
      semantic_log=$2
      shift 2
      ;;
    --state-dir)
      (($# >= 2)) || usage
      state_dir=$2
      shift 2
      ;;
    *) usage ;;
  esac
done

[[ -n "$plan" && -n "$capture" && -n "$row_id" && -n "$state_dir" ]] || usage
[[ -n "$runner_log" && -n "$semantic_log" && -n "$runner_status" && -n "$output" ]] || usage
[[ "$runner_status" =~ ^[0-9]+$ ]] || fail "runner status is not an integer"
[[ "$runner_status" == 0 ]] || fail "runner did not succeed"

for input in "$plan" "$capture" "$runner_log" "$semantic_log"; do
  [[ -f "$input" && ! -L "$input" ]] || fail "input is not a regular non-symlink file: $input"
done
[[ -d "$state_dir" && ! -L "$state_dir" ]] || fail "state directory is invalid"
state_root=$(readlink -e -- "$state_dir")
runner_log=$(readlink -e -- "$runner_log")
semantic_log=$(readlink -e -- "$semantic_log")
[[ "$runner_log" == "$state_root/test.log" ]] || fail "runner log is outside its controller role"
semantic_dir=$(dirname -- "$semantic_log")
[[ $(dirname -- "$semantic_dir") == "$state_root" ]] || fail "semantic log is outside the state directory"
[[ "${semantic_dir##*/}" == os-test-* && -d "$semantic_dir" && ! -L "$semantic_dir" ]] || fail "semantic log result directory is invalid"
[[ "${semantic_log##*/}" == test-runner.log ]] || fail "semantic log has an unexpected name"
[[ "$semantic_log" != "$runner_log" ]] || fail "runner and semantic logs must be distinct"
[[ $(dirname -- "$output") == "$state_dir" ]] || fail "output must be inside the state directory"
[[ ! -e "$output" && ! -L "$output" ]] || fail "output already exists"
[[ -f "$state_dir/runner.status" && ! -L "$state_dir/runner.status" ]] || fail "runner.status is missing"
[[ $(cat "$state_dir/runner.status") == "$runner_status" ]] || fail "runner status file does not match"

# shellcheck source=/dev/null
source "$(dirname -- "${BASH_SOURCE[0]}")/../../../../../../../tools/livepatch/qualification-context.sh"
qualification=$(livepatch_context "$plan" "$capture" "$row_id")
row=$(jq -cer '.row' <<<"$qualification")

jq -e \
  --arg fixId "$expected_fix_id" \
  --arg oracleId "$expected_oracle_id" \
  --arg adapter "$expected_adapter" \
  --arg validator "$expected_validator" '
  .planSet as $set
  | .capturedSet as $captured
  | (if $set.id == "6.12.120.4" then 4
     elif $set.id == "6.12.120.5" then 5
     else 0 end) as $count
  | [range(1; $count + 1) | "6.12.120." + tostring] as $releases
  | $count > 0
  and $set.kernelVersion == "6.12.120"
  and $captured.id == $set.id
  and .row.setId == $set.id
  and ($set.members | map(.release)) == $releases
  and ($captured.members | map(.release)) == $releases
  and $set.id == $set.tipRelease
  and $set.tipRelease == $releases[-1]
  and ([range(0; $count) as $index
    | $set.members[$index].kernelVersion == $set.kernelVersion
      and $set.members[$index].releaseOrdinal == ($index + 1)
      and $set.members[$index].predecessorRelease
        == (if $index == 0 then null else $releases[$index - 1] end)
  ] | all)
  and $set.members[3].fixIds == [$fixId]
  and $set.members[3].oracleIds == [$oracleId]
  and ([range(0; $count) as $index
    | $index == 3 or ($set.members[$index].oracleIds | index($oracleId) | not)
  ] | all)
  and (if $count == 5 then
    $set.members[4].fixIds == ["conntrack-ipv6-fragment-transport"]
    and $set.members[4].oracleIds == [] else true end)
  and ([$set.oracles[] | select(.id == $oracleId)] == [{
    fixId: $fixId, id: $oracleId, scope: "fix", role: "operation-safety",
    platforms: ["amd"], timeoutClass: "oracle", expectedOutcome: "success",
    testAdapter: $adapter, validator: $validator
  }])
' <<<"$qualification" >/dev/null

jq -e \
  --arg fixId "$expected_fix_id" \
  --arg oracleId "$expected_oracle_id" \
  --arg adapter "$expected_adapter" \
  --arg validator "$expected_validator" '
  .scope == "fix"
  and .role == "operation-safety"
  and .profileId == ("fix/" + $fixId + "/" + $oracleId)
  and .oracleIds == [$oracleId]
  and .oracleShard == $oracleId
  and .supported == true
  and .expectedOutcome == "success"
  and .platformId == "amd"
  and .platform.id == .platformId
  and .platform.runnerClass == .runnerClass
  and .platform.supported == true
  and .runnerClass == "amd-livepatch"
  and .testAdapter == $adapter
  and .validator == $validator
' <<<"$row" >/dev/null

grep -F '1 tests successful' "$runner_log" >/dev/null || fail "runner summary is missing"
if grep -F 'tests should have succeeded' "$runner_log" >/dev/null; then
  fail "runner log contains a failure summary"
fi
noise='BUG:|kernel BUG at|WARNING:|Oops:|general protection fault|[Kk]ernel panic|blocked for more than|soft lockup|hard LOCKUP|([Rr][Cc][Uu]).*stall|livepatch.*(error|failed)|KASAN:|KFENCE:'
if grep -E "$noise" "$runner_log" >/dev/null; then
  fail "runner log contains fatal kernel or livepatch noise"
fi
if grep -E "$noise" "$semantic_log" >/dev/null; then
  fail "semantic log contains fatal kernel or livepatch noise"
fi

marker_prefix='VPSADMINOS_LIVEPATCH_ORACLE_RESULT '
mapfile -t marker_lines < <(grep -F "$marker_prefix" "$semantic_log" || true)
[[ ${#marker_lines[@]} -eq 1 ]] || fail "expected exactly one oracle result marker"
marker_json=${marker_lines[0]#*"$marker_prefix"}

marker_tmp=$(mktemp "$state_dir/.$expected_fix_id-marker.XXXXXX")
result_tmp=$(mktemp "$state_dir/.$expected_fix_id-result.XXXXXX")
cleanup() {
  rm -f -- "$marker_tmp" "$result_tmp"
}
trap cleanup EXIT HUP INT TERM
chmod 0600 "$marker_tmp" "$result_tmp"
printf '%s\n' "$marker_json" > "$marker_tmp"

jq -e \
  --arg oracleId "$expected_oracle_id" \
  --arg operationLabel "$expected_operation_label" \
  --argjson row "$row" \
  --argjson qualification "$qualification" '
  $qualification.planSet as $set
  | $qualification.capturedSet as $capturedSet
  | ($set.members | map(.release)) as $releases
  | [range(($releases | length) - 1; -1; -1) as $index
      | {
          removedRelease: $releases[$index],
          release: (if $index == 0 then $set.kernelVersion else $releases[$index - 1] end),
          moduleRemoved: true
        }
    ] as $reverse
  | .schemaVersion == 1
  and .oracleId == $oracleId
  and .rowId == $row.rowId
  and .setId == $row.setId
  and .platformId == $row.platformId
  and .runnerClass == $row.runnerClass
  and .release == $set.tipRelease
  and .nativeRelease == "6.12.120"
  and .memberReleases == $releases
  and .identities == ($capturedSet.members | map(.identity))
  and (.workload.operations | type == "number" and floor == . and . > 0)
  and .workload.ordinaryOperation == $operationLabel
  and (.workload.checkpoints | length) == (1 + (2 * ($releases | length)))
  and (.workload.checkpoints | all(type == "number" and floor == . and . >= 0))
  and (.workload.checkpoints as $points
    | [range(1; $points | length) as $index
      | $points[$index] > $points[$index - 1]]
    | all)
  and .workload.operations >= .workload.checkpoints[-1]
  and .forward == {
    orderedReleases: $releases,
    replace: 0,
    boundaries: ($releases | map({release: ., enabled: 1, transition: 0, replace: 0}))
  }
  and .reverse == {
    orderedReleases: ($reverse | map(.release)),
    modulesRemoved: true,
    boundaries: $reverse
  }
  and .kernelHealth == "clean"
' "$marker_tmp" >/dev/null

jq -n \
  --arg rowId "$row_id" \
  --arg setId "$(jq -er '.setId' <<<"$row")" \
  --arg profileId "$(jq -er '.profileId' <<<"$row")" \
  --arg markerSha256 "$(sha256sum "$marker_tmp" | cut -d' ' -f1)" \
  --arg oracleId "$expected_oracle_id" \
  --argjson runnerStatus "$runner_status" \
  --slurpfile marker "$marker_tmp" \
  '{
    schemaVersion: 1,
    rowId: $rowId,
    setId: $setId,
    profileId: $profileId,
    runnerStatus: $runnerStatus,
    accepted: true,
    validator: {
      id: $oracleId,
      status: "accepted",
      markerSha256: $markerSha256,
      platformId: $marker[0].platformId,
      tipRelease: $marker[0].release,
      members: $marker[0].memberReleases,
      operations: $marker[0].workload.operations,
      checkpoints: $marker[0].workload.checkpoints
    }
  }' > "$result_tmp"

jq -e --arg rowId "$row_id" --arg oracleId "$expected_oracle_id" '
  .schemaVersion == 1
  and .rowId == $rowId
  and .runnerStatus == 0
  and .accepted == true
  and .validator.id == $oracleId
  and .validator.status == "accepted"
  and (.validator.members | type == "array" and (length == 4 or length == 5))
  and .validator.tipRelease == .validator.members[-1]
  and (.validator.markerSha256 | test("^[0-9a-f]{64}$"))
  and (.validator.operations | type == "number" and floor == . and . > 0)
  and (.validator.checkpoints | length) == (1 + (2 * (.validator.members | length)))
' "$result_tmp" >/dev/null

mv -T -- "$result_tmp" "$output"
trap - EXIT HUP INT TERM
rm -f -- "$marker_tmp"
