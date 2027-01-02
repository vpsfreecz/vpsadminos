storage_operation_validate() {
  set -euo pipefail

  usage() {
    cat >&2 <<'EOF'
usage: storage validator --plan FILE --capture FILE --row-id ID \
       --state-dir DIR --runner-log FILE --semantic-log FILE \
       --runner-status STATUS --output FILE
EOF
    exit 2
  }

  fail() {
    echo "$EXPECTED_ORACLE_ID: $*" >&2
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
  [[ "${semantic_dir##*/}" == os-test-* && -d "$semantic_dir" && ! -L "$semantic_dir" ]] \
    || fail "semantic log result directory is invalid"
  [[ "${semantic_log##*/}" == test-runner.log ]] || fail "semantic log has an unexpected name"
  [[ "$semantic_log" != "$runner_log" ]] || fail "runner and semantic logs must be distinct"
  [[ $(dirname -- "$output") == "$state_dir" ]] || fail "output must be inside the state directory"
  [[ ! -e "$output" && ! -L "$output" ]] || fail "output already exists"
  [[ -f "$state_dir/runner.status" && ! -L "$state_dir/runner.status" ]] \
    || fail "runner.status is missing"
  [[ $(cat "$state_dir/runner.status") == "$runner_status" ]] \
    || fail "runner status file does not match"

  # shellcheck source=/dev/null
  source "$(dirname -- "${BASH_SOURCE[0]}")/../../../../../../../tools/livepatch/qualification-context.sh"
  qualification=$(livepatch_context "$plan" "$capture" "$row_id")
  row=$(jq -cer '.row' <<<"$qualification")

  jq -e \
    --arg fixId "$EXPECTED_FIX_ID" \
    --arg oracleId "$EXPECTED_ORACLE_ID" '
    .planSet as $set
    | $set.kernelVersion == "6.12.113"
    and ($set.members | length) >= 2
    and $set.members[0].release == "6.12.113.1"
    and $set.members[1].release == "6.12.113.2"
    and $set.id == $set.tipRelease
    and $set.tipRelease == $set.members[-1].release
    and ([range(0; ($set.members | length)) as $index
      | $set.members[$index].kernelVersion == $set.kernelVersion
        and $set.members[$index].releaseOrdinal == ($index + 1)
        and $set.members[$index].release
          == ("6.12.113." + (($index + 1) | tostring))
        and $set.members[$index].predecessorRelease
          == (if $index == 0 then null else $set.members[$index - 1].release end)
    ] | all)
    and ([$set.oracles[] | select(.fixId == $fixId and .id == $oracleId)] | length) == 1
  ' <<<"$qualification" >/dev/null

  jq -e \
    --arg fixId "$EXPECTED_FIX_ID" \
    --arg oracleId "$EXPECTED_ORACLE_ID" \
    --arg adapter "$EXPECTED_ADAPTER" \
    --arg validator "$EXPECTED_VALIDATOR" '
    .scope == "fix"
    and .role == "operation-safety"
    and .profileId == ("fix/" + $fixId + "/" + $oracleId)
    and .oracleIds == [$oracleId]
    and .oracleShard == $oracleId
    and .supported == true
    and .expectedOutcome == "success"
    and .platformId == "amd"
    and .runnerClass == "amd-livepatch"
    and .platform.id == .platformId
    and .platform.runnerClass == .runnerClass
    and .platform.supported == true
    and .testAdapter == $adapter
    and .validator == $validator
  ' <<<"$row" >/dev/null

  grep -F '1 tests successful' "$runner_log" >/dev/null || fail "runner summary is missing"
  if grep -F 'tests should have succeeded' "$runner_log" >/dev/null; then
    fail "runner log contains a failure summary"
  fi
  noise='BUG:|kernel BUG at|WARNING:|Oops:|general protection fault|[Kk]ernel panic|blocked for more than|soft lockup|hard LOCKUP|([Rr][Cc][Uu]).*stall|livepatch.*(error|failed)|(ceph|libceph|NFS|NFSD|RPC):.*(fatal|error)'
  if grep -E "$noise" "$runner_log" >/dev/null; then
    fail "runner log contains fatal kernel or storage-service noise"
  fi
  if grep -E "$noise" "$semantic_log" >/dev/null; then
    fail "semantic log contains fatal kernel or storage-service noise"
  fi

  marker_prefix='VPSADMINOS_LIVEPATCH_ORACLE_RESULT '
  mapfile -t marker_lines < <(grep -F "$marker_prefix" "$semantic_log" || true)
  [[ ${#marker_lines[@]} -eq 1 ]] || fail "expected exactly one oracle result marker"
  marker_json=${marker_lines[0]#*"$marker_prefix"}

  marker_tmp=$(mktemp "$state_dir/.storage-oracle-marker.XXXXXX")
  result_tmp=$(mktemp "$state_dir/.storage-oracle-result.XXXXXX")
  cleanup() {
    rm -f -- "$marker_tmp" "$result_tmp"
  }
  trap cleanup EXIT HUP INT TERM
  chmod 0600 "$marker_tmp" "$result_tmp"
  printf '%s\n' "$marker_json" > "$marker_tmp"

  jq -e \
    --argjson row "$row" \
    --arg oracleId "$EXPECTED_ORACLE_ID" \
    --slurpfile contexts <(printf '%s' "$qualification") '
    ($contexts | if length == 1 and (.[0] | type == "object") then .[0]
      else error("expected exactly one qualification context object") end) as $qualification
    | $qualification.planSet as $set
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
    and .nativeRelease == "6.12.113"
    and .memberReleases == $releases
    and .members == ($capturedSet.members | map(.identity))
    and (.workload.operations | type == "number" and floor == . and . > 0)
    and (.workload.integritySha256 | type == "string" and test("^[0-9a-f]{64}$"))
    and .workload.operation == $oracleId
    and .forward == {
      release: $set.tipRelease,
      converged: true,
      boundaries: ($releases | map({release: ., enabled: 1, transition: 0, replace: 0}))
    }
    and .reverse == {
      release: $set.kernelVersion,
      modulesRemoved: true,
      boundaries: $reverse
    }
    and .kernelHealth == "clean"
  ' "$marker_tmp" >/dev/null

  if [[ ${REQUIRE_NFSD_SEQUENCE:-false} == true ]]; then
    jq -e --slurpfile contexts <(printf '%s' "$qualification") '
      def counter: type == "number" and floor == . and . >= 0;
      ($contexts | if length == 1 and (.[0] | type == "object") then .[0]
        else error("expected exactly one qualification context object") end) as $qualification
      | ($qualification.planSet.members | map(.release)) as $releases
      | (["native"]
        + ($releases | map("after-forward-" + .))
        + ($releases | reverse | map("after-reverse-" + .))) as $boundaries
      | .sequence as $sequence
      | $sequence.operationNumber == 53
      and ($sequence.observations | type == "array")
      and ($sequence.observations | map(.boundary)) == $boundaries
      and ($sequence.observations | all(
        (keys | sort) == ["after", "before", "boundary"]
        and (.before | counter)
        and (.after | counter)
        and .after > .before
      ))
      and ([range(1; ($sequence.observations | length)) as $index
        | $sequence.observations[$index].before
          >= $sequence.observations[$index - 1].after
      ] | all)
    ' "$marker_tmp" >/dev/null
  fi

  jq -n \
    --arg rowId "$row_id" \
    --arg setId "$(jq -er '.setId' <<<"$row")" \
    --arg profileId "$(jq -er '.profileId' <<<"$row")" \
    --arg fixId "$EXPECTED_FIX_ID" \
    --arg oracleId "$EXPECTED_ORACLE_ID" \
    --arg markerSha256 "$(sha256sum "$marker_tmp" | cut -d' ' -f1)" \
    --argjson runnerStatus "$runner_status" \
    --slurpfile marker "$marker_tmp" '
    {
      schemaVersion: 1,
      rowId: $rowId,
      setId: $setId,
      profileId: $profileId,
      runnerStatus: $runnerStatus,
      accepted: true,
      validator: {
        id: $oracleId,
        fixId: $fixId,
        status: "accepted",
        markerSha256: $markerSha256,
        platformId: $marker[0].platformId,
        tipRelease: $marker[0].release,
        members: $marker[0].memberReleases,
        operations: $marker[0].workload.operations,
        integritySha256: $marker[0].workload.integritySha256
      }
    }
  ' > "$result_tmp"

  mv -T -- "$result_tmp" "$output"
  trap - EXIT HUP INT TERM
  rm -f -- "$marker_tmp"
}
