#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: nfsd-sequence-reply-preflight.sh --plan FILE --capture FILE --row-id ID \
       --state-dir DIR --runner-log FILE --semantic-log FILE \
       --runner-status STATUS --output FILE
EOF
  exit 2
}

fail() {
  echo "nfsd-sequence-operation-safety: $*" >&2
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
planned_set=$(jq -cer '.planSet' <<<"$qualification")
captured_set=$(jq -cer '.capturedSet' <<<"$qualification")
bindings=$(jq -cer '.bindings' <<<"$qualification")

jq -e '
  .scope == "fix" and .role == "operation-safety"
  and .profileId == "fix/nfsd-sequence-reply-preflight/nfsd-sequence-operation-safety"
  and .oracleIds == ["nfsd-sequence-operation-safety"]
  and .oracleShard == "nfsd-sequence-operation-safety"
  and .supported == true and .expectedOutcome == "success"
  and .platformId == "amd" and .runnerClass == "amd-livepatch"
  and .platform.id == .platformId
  and .platform.runnerClass == .runnerClass and .platform.supported == true
  and .testAdapter == "os/livepatches/batches/6.12.48/1/qualification/helpers/nfsd-sequence-reply-preflight.nix"
  and .validator == "os/livepatches/batches/6.12.48/1/qualification/validators/nfsd-sequence-reply-preflight.sh"
' <<<"$row" >/dev/null

jq -e '
  . as $set
  | .kernelVersion == "6.12.48" and .targetRequirements.kernelBuildRevision == 1
    and (.members | length) > 0 and .members[0].payloadRevision == 2
    and .tipRelease == .members[-1].release
    and (.oracleIds | index("nfsd-sequence-operation-safety")) != null
    and all(.members | to_entries[];
      .key as $index | .value
      | .kernelVersion == $set.kernelVersion
        and .releaseOrdinal == ($index + 1)
        and .release == "\($set.kernelVersion).\($index + 1)"
        and has("predecessorRelease")
        and .predecessorRelease == (if $index == 0 then null else $set.members[$index - 1].release end)
        and (.payloadRevision | type == "number" and floor == . and . >= 1))
' <<<"$planned_set" >/dev/null

grep -F '1 tests successful' "$runner_log" >/dev/null || fail "runner summary is missing"
if grep -F 'tests should have succeeded' "$runner_log" >/dev/null; then
  fail "runner log contains a failure summary"
fi
noise='BUG:|kernel BUG at|WARNING:|Oops:|general protection fault|[Kk]ernel panic|blocked for more than|soft lockup|hard LOCKUP|([Rr][Cc][Uu]).*stall|livepatch.*(error|failed)|NFS:.*(fatal|error)|RPC:.*(fatal|error)'
if grep -E "$noise" "$runner_log" "$semantic_log" >/dev/null; then
  fail "logs contain fatal kernel or NFS/RPC noise"
fi
marker_prefix='VPSADMINOS_LIVEPATCH_ORACLE_RESULT '
mapfile -t marker_lines < <(grep -F "$marker_prefix" "$semantic_log" || true)
[[ ${#marker_lines[@]} -eq 1 ]] || fail "expected exactly one oracle result marker"
marker_json=${marker_lines[0]#*"$marker_prefix"}

marker_tmp=$(mktemp "$state_dir/.nfsd-oracle-marker.XXXXXX")
result_tmp=$(mktemp "$state_dir/.nfsd-oracle-result.XXXXXX")
cleanup() { rm -f -- "$marker_tmp" "$result_tmp"; }
trap cleanup EXIT HUP INT TERM
chmod 0600 "$marker_tmp" "$result_tmp"
printf '%s\n' "$marker_json" > "$marker_tmp"
jq -es 'length == 1 and (.[0] | type == "object")' "$marker_tmp" >/dev/null

jq -e --argjson row "$row" --argjson set "$planned_set" \
  --argjson captured "$captured_set" --argjson bindings "$bindings" '
  def counter: type == "number" and floor == . and . > 0;
  def release($names; $depth): if $depth == 0 then $set.kernelVersion else $names[$depth - 1] end;
  def step($names; $direction; $ord; $depth; $checksum): {
    direction: $direction, ordinal: $ord, release: release($names; $depth),
    activeReleases: $names[:$depth], integritySha256: $checksum
  };
  ($set.members | length) as $depth
  | [$set.members[].release] as $releases
  | [$captured.members[].identity.moduleName] as $names
  | .workload.integritySha256 as $checksum
  | .workload.progress as $progress
  | .steps as $steps
  | .schemaVersion == 2 and .oracleId == "nfsd-sequence-operation-safety"
    and .rowId == $row.rowId and .setId == $row.setId
    and .platformId == $row.platformId and .runnerClass == $row.runnerClass
    and .release == $set.tipRelease and .nativeRelease == $set.kernelVersion
    and .bindings == $bindings
    and ($names | length) == ($names | unique | length)
    and all($names[]; test("^[a-zA-Z0-9_]+$"))
    and .members == [$set.members | to_entries[] | .key as $i | .value | {
      ordinal: .releaseOrdinal, release, payloadRevision, identity: $captured.members[$i].identity
    }]
    and .workload.protocol == "4.1" and .workload.transport == "tcp"
    and .workload.mounts == 1 and .workload.freshMounts == (2 * $depth)
    and .workload.continuous == true
    and ($checksum | type == "string" and test("^[0-9a-f]{64}$"))
    and ($steps | type == "array")
    and [$steps[] | del(.operations)] == (
      [range(1; $depth + 1) as $i | step($releases; "load"; $i; $i; $checksum)]
      + [range($depth; 0; -1) as $i | step($releases; "unload"; $i; $i - 1; $checksum)]
    )
    and ([$progress.native, $progress.beforeReverse, $progress.final, $steps[].operations] | all(counter))
    and ($steps[$depth - 1].operations < $progress.beforeReverse and $progress.beforeReverse < $steps[$depth].operations)
    and ([$progress.native, $steps[].operations] as $counts
      | all(range(1; $counts | length); . as $i | $counts[$i - 1] < $counts[$i]))
    and $steps[-1].operations <= $progress.final
    and .cleanup == {workerStopped: true, mountsRemoved: true, serverStopped: true}
    and .kernelHealth == "clean"
' "$marker_tmp" >/dev/null

jq -n --argjson row "$row" \
  --arg markerSha256 "$(sha256sum "$marker_tmp" | cut -d' ' -f1)" \
  --slurpfile marker "$marker_tmp" '{
    schemaVersion: 1, rowId: $row.rowId, setId: $row.setId, profileId: $row.profileId,
    runnerStatus: 0, accepted: true,
    validator: {
      id: "nfsd-sequence-operation-safety", status: "accepted",
      markerSha256: $markerSha256, platformId: $marker[0].platformId,
      progress: $marker[0].workload.progress, steps: $marker[0].steps,
      integritySha256: $marker[0].workload.integritySha256
    }
  }' > "$result_tmp"
mv -T -- "$result_tmp" "$output"
trap - EXIT HUP INT TERM
rm -f -- "$marker_tmp"
