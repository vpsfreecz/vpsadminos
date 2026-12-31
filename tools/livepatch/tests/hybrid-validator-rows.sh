#!/usr/bin/env bash

set -euo pipefail

if [[ $# -lt 2 || $# -gt 5 || ! -f "$1" || ! -d "$2" ]]; then
  echo "usage: $0 PLAN SOURCE_ROOT [SEQUENCE_ORACLE [RUBY [bash|direct]]]" >&2
  exit 2
fi

plan=$1
source_root=$2
sequence_oracle=${3-}
ruby=${4:-ruby}
validator_mode=${5:-bash}
case "$validator_mode" in
  bash|direct) ;;
  *) echo "invalid validator dispatch mode: $validator_mode" >&2; exit 2 ;;
esac
printf 'validator dispatch: %s\n' "$validator_mode"
nfs_validator=$source_root/os/livepatches/batches/6.12.113/1/qualification/validators/nfs-sysfs-client-lifetime.sh
nfsd_validator=$source_root/os/livepatches/batches/6.12.113/2/qualification/validators/nfsd-openowner-list-locking.sh
mount_validator=$source_root/os/livepatches/batches/6.12.113/2/qualification/validators/coredump-parked-task-lifetime.sh
network_validator=$source_root/os/livepatches/batches/6.12.113/2/qualification/validators/bridge-multicast-port-group-teardown.sh
tcp_validator=$source_root/os/livepatches/batches/6.12.113/3/qualification/validators/tcp-reqsk-migration-timer-lifetime.sh
capability_validator=$source_root/os/livepatches/batches/6.12.113/10/qualification/validators/file-capability-empty-write-validation.sh
sequence_validator=$source_root/os/livepatches/batches/6.12.113/5/qualification/validators/nfsd-sequence-reply-bounds.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/livepatch-hybrid-validator.XXXXXX")
trap 'rm -rf -- "$work"' EXIT HUP INT TERM
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

jq -e '
  (.sets[0].members | length) as $members
  | ($members == 4 or $members == 5 or $members == 18)
  and .counts.matrixRows == (if $members == 4 then 23 elif $members == 5 then 24 else 36 end)
  and ([.rows[] | select(.scope == "fix")] | length) == (if $members == 4 then 15 elif $members == 5 then 16 else 28 end)
  and ([.rows[] | select(.scope == "fix" and .platformId == "amd")] | length)
    == (if $members == 4 then 15 elif $members == 5 then 16 else 28 end)
  and ([.rows[] | select(.oracleIds == ["nfsd-sequence-operation-safety"])] | length)
    == (if $members == 4 then 0 else 1 end)
  and ([.rows[] | select(.scope == "fix" and .platformId == "intel")] | length) == 0
' "$plan" >/dev/null

jq '
  . as $source
  | [
      $source.rows[]
      | select(.scope == "set")
      | .setId = "6.12.48.1"
      | .rowId |= sub("^[^-]+--"; "6.12.48.1--")
    ] as $foreignRows
  | ($source.sets[0]
      | .id = "6.12.48.1"
      | .kernelVersion = "6.12.48"
      | .targetRequirements.kernelVersion = .kernelVersion
      | .tipRelease = "6.12.48.1"
      | .members = [(.members[0]
          | .kernelVersion = "6.12.48"
          | .release = "6.12.48.1"
          | .releaseOrdinal = 1
          | .predecessorRelease = null)]
      | .oracleIds = []
      | .oracles = []) as $foreignSet
  | (.releases[0]
      | .kernelVersion = "6.12.48"
      | .release = "6.12.48.1"
      | .releaseOrdinal = 1) as $foreignRelease
  | .sets = [$foreignSet] + .sets
  | .releases = [$foreignRelease] + .releases
  | .rows = $foreignRows + .rows
  | .matrix.include = ($foreignRows | map({
      expectedOutcome, profileId, rowId, runnerClass, setId, timeoutClass
    })) + .matrix.include
  | .selectedSets = (.sets | length)
  | .counts.catalogReleases = (.releases | length)
  | .counts.normalizedReleases = (.releases | length)
  | .counts.plannedMembers = ([.sets[].members[]] | length)
  | .counts.requiredProfilePlatformTuples = ([.rows[] | select(.scope == "set")] | length)
  | .counts.activeOracles = ([.sets[].oracleIds[]] | length)
  | .counts.plannedRows = (.rows | length)
  | .counts.matrixRows = (.matrix.include | length)
' "$plan" >"$work/two-plan.json"

jq -n --arg sha "$sha" --slurpfile plan "$plan" '
  $plan[0] as $plan
  | {
      schemaVersion: 1,
      rawBuildLogIdentity: "per-realization-only",
      sourceRevision: $plan.sourceRevision,
      flakeLockSha256: $sha,
      selectedSets: 1,
      counts: {
        plannedMembers: ($plan.sets[0].members | length),
        capturedMembers: ($plan.sets[0].members | length)
      },
      sets: [{
        id: $plan.sets[0].id,
        members: ($plan.sets[0].members | map(
          .release as $release
          | {
              release: $release,
              audit: {
                deriver: "/nix/store/11111111111111111111111111111111-livepatch.drv",
                requisites: ["/nix/store/11111111111111111111111111111111-livepatch"],
                buildLogIdentity: "per-realization-only",
                buildLogSha256: $sha
              },
              identity: {
                closureSha256: $sha,
                flakeLockSha256: $sha,
                inputDigest: $sha,
                inspectionSha256: $sha,
                manifestSha256: $sha,
                module: ("/nix/store/11111111111111111111111111111111-livepatch/" + $release + ".ko"),
                moduleName: ("livepatch_" + ($release | gsub("\\."; "_"))),
                moduleSha256: $sha,
                producer: "/nix/store/11111111111111111111111111111111-livepatch",
                sourceRevision: $plan.sourceRevision,
                targetId: "target-6.12.113",
                vermagic: "6.12.113 SMP"
              }
            }
        ))
      }]
    }
' >"$work/capture.json"

jq -n --arg sha "$sha" --slurpfile plan "$work/two-plan.json" '
  $plan[0] as $plan
  | {
      schemaVersion: 1,
      rawBuildLogIdentity: "per-realization-only",
      sourceRevision: $plan.sourceRevision,
      flakeLockSha256: $sha,
      selectedSets: $plan.selectedSets,
      counts: {
        plannedMembers: ([$plan.sets[].members[]] | length),
        capturedMembers: ([$plan.sets[].members[]] | length)
      },
      sets: ($plan.sets | map({
        id,
        members: (.members | map(
          .release as $release
          | {
              release: $release,
              audit: {
                deriver: "/nix/store/11111111111111111111111111111111-livepatch.drv",
                requisites: ["/nix/store/11111111111111111111111111111111-livepatch"],
                buildLogIdentity: "per-realization-only",
                buildLogSha256: $sha
              },
              identity: {
                closureSha256: $sha,
                flakeLockSha256: $sha,
                inputDigest: $sha,
                inspectionSha256: $sha,
                manifestSha256: $sha,
                module: ("/nix/store/11111111111111111111111111111111-livepatch/" + $release + ".ko"),
                moduleName: ("livepatch_" + ($release | gsub("\\."; "_"))),
                moduleSha256: $sha,
                producer: "/nix/store/11111111111111111111111111111111-livepatch",
                sourceRevision: $plan.sourceRevision,
                targetId: ("target-" + .kernelVersion),
                vermagic: (.kernelVersion + " SMP")
              }
            }
        ))
      }))
    }
' >"$work/two-capture.json"

write_marker() {
  local oracle_id=$1
  local kind=$2
  local output=$3
  local plan_file=${4:-$plan}
  local capture_file=${5:-$work/capture.json}

  jq -nc --arg oracleId "$oracle_id" --arg sha "$sha" --arg kind "$kind" \
    --slurpfile plan "$plan_file" --slurpfile capture "$capture_file" '
    $plan[0] as $plan
    | ([$plan.rows[] | select(.scope == "fix" and .oracleIds == [$oracleId])]
      | if length == 1 then .[0] else error("targeted row is not unique") end) as $row
    | ([$plan.sets[] | select(.id == $row.setId)]
      | if length == 1 then .[0] else error("target set is not unique") end) as $set
    | ([$capture[0].sets[] | select(.id == $row.setId)]
      | if length == 1 then .[0] else error("captured target set is not unique") end) as $capturedSet
    | ($set.members | map(.release)) as $releases
    | ($capturedSet.members | map(.identity)) as $identities
    | [range(($releases | length) - 1; -1; -1) as $index
        | {
            removedRelease: $releases[$index],
            release: (if $index == 0 then $set.kernelVersion else $releases[$index - 1] end),
            moduleRemoved: true
          }
      ] as $reverse
    | (["native"] + ($releases | map("after-forward-" + .))
      + ($releases | reverse | map("after-reverse-" + .))) as $sequenceBoundaries
    | if $kind == "nfs" then {
        schemaVersion: 1,
        oracleId: $oracleId,
        platformId: $row.platformId,
        runnerClass: $row.runnerClass,
        rowId: $row.rowId,
        setId: $row.setId,
        nativeRelease: $set.kernelVersion,
        tipRelease: $set.tipRelease,
        members: ($capturedSet.members | map({release, identity})),
        workload: {mounts: 2, freshMounts: 2, operations: 1, integritySha256: $sha},
        quiescence: {mountCreation: true, finalUnmount: true, shutdownSysfsWrites: true},
        forward: ($releases | map({release: ., enabled: 1, transition: 0, replace: 0})),
        reverse: $reverse,
        kernelHealth: "clean"
      } else {
        schemaVersion: 1,
        oracleId: $oracleId,
        rowId: $row.rowId,
        setId: $row.setId,
        platformId: $row.platformId,
        runnerClass: $row.runnerClass,
        release: $set.tipRelease,
        nativeRelease: $set.kernelVersion,
        memberReleases: $releases,
        members: $identities,
        workload: {operations: 1, integritySha256: $sha, operation: $oracleId},
        forward: {
          release: $set.tipRelease,
          converged: true,
          boundaries: ($releases | map({release: ., enabled: 1, transition: 0, replace: 0}))
        },
        reverse: {release: $set.kernelVersion, modulesRemoved: true, boundaries: $reverse},
        kernelHealth: "clean"
      } + (if $kind == "sequence" then {
        sequence: {operationNumber: 53, observations: (
          $sequenceBoundaries | to_entries | map({
            boundary: .value, before: (.key * 2 + 10), after: (.key * 2 + 11)
          })
        )}
      } else {} end) end
  ' >"$output"
}

write_core_marker() {
  local oracle_id=$1
  local fix_id=$2
  local kind=$3
  local operation=$4
  local output=$5
  local plan_file=${6:-$work/two-plan.json}
  local capture_file=${7:-$work/two-capture.json}

  jq -nc \
    --arg oracleId "$oracle_id" \
    --arg fixId "$fix_id" \
    --arg kind "$kind" \
    --arg operation "$operation" \
    --slurpfile plan "$plan_file" \
    --slurpfile capture "$capture_file" '
    $plan[0] as $plan
    | ([$plan.rows[] | select(.scope == "fix" and .oracleIds == [$oracleId])]
      | if length == 1 then .[0] else error("targeted row is not unique") end) as $row
    | ([$plan.sets[] | select(.id == $row.setId)]
      | if length == 1 then .[0] else error("target set is not unique") end) as $set
    | ([$capture[0].sets[] | select(.id == $row.setId)]
      | if length == 1 then .[0] else error("captured target set is not unique") end) as $capturedSet
    | ($set.members | map(.release)) as $releases
    | [range(($releases | length) - 1; -1; -1) as $index
        | {
            removedRelease: $releases[$index],
            release: (if $index == 0 then $set.kernelVersion else $releases[$index - 1] end),
            moduleRemoved: true
          }
      ] as $reverse
    | if $kind == "tcp" then {
        schemaVersion: 1,
        oracleId: $oracleId,
        rowId: $row.rowId,
        setId: $row.setId,
        platformId: $row.platformId,
        runnerClass: $row.runnerClass,
        release: $set.tipRelease,
        nativeRelease: $set.kernelVersion,
        identities: ($capturedSet.members | map(.identity)),
        workload: {
          operations: (2 + (2 * ($releases | length))),
          checkpoints: [range(1; 2 + (2 * ($releases | length)))],
          ordinaryOperation: $operation,
          ipv4: true, ipv6: true, syncookies: 2, fastOpen: true,
          reuseportMigration: true, listenerClose: true,
          timerCallbackMigration: {
            schemaVersion: 1, operation: (2 + (2 * ($releases | length))),
            families: (["ipv4", "ipv6"] | map({
              family: ., counterSource: "/proc/self/net/netstat",
              counterScope: "process-network-namespace",
              namespace: {source: "/proc/self/ns/net", baseline: "net:[123]", final: "net:[123]"},
              requestCount: 8,
              TCPMigrateReqSuccess: {baseline: 10, final: 18, delta: 8},
              TCPMigrateReqFailure: {baseline: 0, final: 0, delta: 0},
              acceptedCount: 8, roundTripCount: 8
            }))
          }
        },
        forward: {orderedReleases: $releases, replace: 0},
        reverse: {orderedReleases: ($reverse | map(.release)), modulesRemoved: true},
        kernelHealth: "clean"
      } elif $kind == "mount" then {
        schemaVersion: 1,
        fixId: $fixId,
        oracleId: $oracleId,
        operationKind: $operation,
        rowId: $row.rowId,
        setId: $row.setId,
        platformId: $row.platformId,
        runnerClass: $row.runnerClass,
        release: $set.tipRelease,
        nativeRelease: $set.kernelVersion,
        memberReleases: $releases,
        members: ($capturedSet.members | map(.identity)),
        workload: {operations: 1},
        forward: {
          release: $set.tipRelease,
          converged: true,
          boundaries: ($releases | map({release: ., enabled: 1, transition: 0, replace: 0}))
        },
        reverse: {release: $set.kernelVersion, modulesRemoved: true, boundaries: $reverse},
        cleanup: {release: $set.kernelVersion, predecessorModuleRemoved: true},
        kernelHealth: "clean"
      } else {
        schemaVersion: 1,
        oracleId: $oracleId,
        rowId: $row.rowId,
        setId: $row.setId,
        platformId: $row.platformId,
        runnerClass: $row.runnerClass,
        release: $set.tipRelease,
        nativeRelease: $set.kernelVersion,
        memberReleases: $releases,
        identities: ($capturedSet.members | map(.identity)),
        workload: {
          operations: (1 + (2 * ($releases | length))),
          ordinaryOperation: $operation,
          checkpoints: [range(1; 2 + (2 * ($releases | length)))]
        },
        forward: {
          orderedReleases: $releases,
          replace: 0,
          boundaries: ($releases | map({release: ., enabled: 1, transition: 0, replace: 0}))
        },
        reverse: {
          orderedReleases: ($reverse | map(.release)),
          modulesRemoved: true,
          boundaries: $reverse
        },
        kernelHealth: "clean"
      } end
  ' >"$output"
}

run_validator() {
  local label=$1
  local validator=$2
  local oracle_id=$3
  local marker=$4
  local plan_file=${5:-$plan}
  local capture_file=${6:-$work/capture.json}
  local state=$work/$label
  local semantic=$state/os-test-validator/test-runner.log
  local row_id

  # Keep the requested identity independent of malformed plan mutations, so
  # rejection cases reach the real validator rather than fail fixture selection.
  row_id=$(jq -er '.rowId' "$marker")
  mkdir -p "$(dirname -- "$semantic")"
  printf '0\n' >"$state/runner.status"
  printf '1 tests successful\n' >"$state/test.log"
  printf 'VPSADMINOS_LIVEPATCH_ORACLE_RESULT %s\n' "$(cat "$marker")" >"$semantic"

  [[ -f "$validator" && ! -L "$validator" && -x "$validator" ]] || return
  # Named checks use their explicit Bash, without depending on /usr/bin/env.
  # Host-only controls select genuine direct entry; never retry a failed exec.
  local -a validator_command=("$BASH" "$validator")
  if [[ $validator_mode == direct ]]; then
    validator_command=("$validator")
  fi
  "${validator_command[@]}" \
    --plan "$plan_file" \
    --capture "$capture_file" \
    --row-id "$row_id" \
    --state-dir "$state" \
    --runner-log "$state/test.log" \
    --semantic-log "$semantic" \
    --runner-status 0 \
    --output "$state/result.json" || return
  jq -e '.schemaVersion == 1 and .accepted == true and .validator.status == "accepted"' \
    "$state/result.json" >/dev/null
}

expect_duplicate_refusal() {
  local label=$1
  local validator=$2
  local oracle_id=$3
  local marker=$4
  local duplicate_plan=$work/$label-plan.json

  jq --arg oracleId "$oracle_id" '
    ([.rows[] | select(.scope == "fix" and .oracleIds == [$oracleId])]
      | if length == 1 then .[0] else error("targeted row is not unique") end) as $row
    | .rows += [($row | .rowId += "-duplicate")]
    | .matrix.include += [($row | .rowId += "-duplicate")]
    | .counts.plannedRows += 1
    | .counts.matrixRows += 1
  ' "$plan" >"$duplicate_plan"

  if run_validator "$label" "$validator" "$oracle_id" "$marker" "$duplicate_plan" \
    >"$work/$label.stdout" 2>"$work/$label.stderr"; then
    echo "duplicate targeted row unexpectedly accepted: $oracle_id" >&2
    exit 1
  fi
  [[ ! -e "$work/$label/result.json" ]]
}

write_marker nfs-client-operation-safety nfs "$work/nfs-marker.json"
write_marker nfsd-openowner-operation-safety storage "$work/nfsd-marker.json"
write_marker nfs-client-operation-safety nfs "$work/nfs-marker-two.json" \
  "$work/two-plan.json" "$work/two-capture.json"
write_marker nfsd-openowner-operation-safety storage "$work/nfsd-marker-two.json" \
  "$work/two-plan.json" "$work/two-capture.json"
write_core_marker coredump-operation-safety coredump-parked-task-lifetime mount coredump \
  "$work/mount-marker-two.json"
write_core_marker bridge-multicast-operation-safety bridge-multicast-port-group-teardown \
  network 'bridge multicast membership and port lifecycle' "$work/network-marker-two.json"
run_validator nfs-positive "$nfs_validator" nfs-client-operation-safety "$work/nfs-marker.json"
run_validator nfsd-positive "$nfsd_validator" nfsd-openowner-operation-safety "$work/nfsd-marker.json"
run_validator nfs-two-positive "$nfs_validator" nfs-client-operation-safety \
  "$work/nfs-marker-two.json" "$work/two-plan.json" "$work/two-capture.json"
run_validator nfsd-two-positive "$nfsd_validator" nfsd-openowner-operation-safety \
  "$work/nfsd-marker-two.json" "$work/two-plan.json" "$work/two-capture.json"
write_core_marker coredump-operation-safety coredump-parked-task-lifetime mount coredump \
  "$work/mount-marker.json" "$plan" "$work/capture.json"
write_core_marker bridge-multicast-operation-safety bridge-multicast-port-group-teardown \
  network 'bridge multicast membership and port lifecycle' "$work/network-marker.json" \
  "$plan" "$work/capture.json"
run_validator mount-positive "$mount_validator" coredump-operation-safety "$work/mount-marker.json"
run_validator network-positive "$network_validator" bridge-multicast-operation-safety "$work/network-marker.json"
run_validator mount-two-positive "$mount_validator" coredump-operation-safety \
  "$work/mount-marker-two.json" "$work/two-plan.json" "$work/two-capture.json"
run_validator network-two-positive "$network_validator" bridge-multicast-operation-safety \
  "$work/network-marker-two.json" "$work/two-plan.json" "$work/two-capture.json"

# A selected canonical identity change needs matching new oracle evidence.
jq '.sets[1].members[0].identity.moduleSha256 =
  "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  "$work/two-capture.json" >"$work/rebound-capture.json"
write_marker nfs-client-operation-safety nfs "$work/rebound-marker.json" \
  "$work/two-plan.json" "$work/rebound-capture.json"
run_validator rebound-positive "$nfs_validator" nfs-client-operation-safety \
  "$work/rebound-marker.json" "$work/two-plan.json" "$work/rebound-capture.json"
if run_validator stale-marker "$nfs_validator" nfs-client-operation-safety \
  "$work/rebound-marker.json" "$work/two-plan.json" "$work/two-capture.json" \
  >"$work/stale-marker.stdout" 2>"$work/stale-marker.stderr"; then
  echo "marker bound to another canonical capture unexpectedly accepted" >&2
  exit 1
fi
[[ ! -e "$work/stale-marker/result.json" ]]

jq 'del(.sets[1])' "$work/two-plan.json" >"$work/two-plan-missing-set.json"
jq '.sets += [.sets[1]]' "$work/two-plan.json" >"$work/two-plan-duplicate-set.json"
jq '.selectedSets -= 1' "$work/two-plan.json" >"$work/two-plan-stale-count.json"
jq '.counts.plannedRows -= 1' "$work/two-plan.json" >"$work/two-plan-stale-row-count.json"
jq '
  (.rows[0]
    | .rowId += "-foreign-extra"
    | .profileId += "-foreign-extra") as $row
  | .rows += [$row]
  | .matrix.include += [($row | {
      expectedOutcome, profileId, rowId, runnerClass, setId, timeoutClass
    })]
' "$work/two-plan.json" >"$work/two-plan-foreign-row-without-count.json"
jq '
  (.sets[1].members[0].release) += "-mismatch"
' "$work/two-plan.json" >"$work/two-plan-member-release-mismatch.json"
jq 'del(.sets[1])' "$work/two-capture.json" >"$work/two-capture-missing-set.json"
jq '.sets += [.sets[1]]' "$work/two-capture.json" >"$work/two-capture-duplicate-set.json"
jq '.counts.capturedMembers -= 1' "$work/two-capture.json" >"$work/two-capture-stale-count.json"
jq '
  .sets[1].members[0].identity.moduleSha256 =
    "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
' "$work/two-capture.json" >"$work/two-capture-identity-mismatch.json"
jq '
  (.sets[0].members[0]
    | .release = "6.12.48.2"
    | .releaseOrdinal = 2
    | .predecessorRelease = "6.12.48.1") as $member
  | (.releases[0]
    | .release = "6.12.48.2"
    | .releaseOrdinal = 2) as $release
  | .sets[0].members += [$member]
  | .releases = [.releases[0], $release] + .releases[1:]
' "$work/two-plan.json" >"$work/two-plan-foreign-member-without-count.json"
jq '
  (.sets[0].members[0]
    | .release = "6.12.48.2"
    | .identity.module = "/nix/store/22222222222222222222222222222222-livepatch/6.12.48.2.ko"
    | .identity.moduleName = "livepatch_6_12_48_2") as $member
  | .sets[0].members += [$member]
' "$work/two-capture.json" >"$work/two-capture-foreign-member-without-count.json"

expect_document_refusal() {
  local label=$1
  local plan_file=$2
  local capture_file=$3

  while IFS=$'\t' read -r name validator oracle marker; do
    if run_validator "$label-$name" "$validator" "$oracle" "$marker" \
      "$plan_file" "$capture_file" >"$work/$label-$name.stdout" 2>"$work/$label-$name.stderr"; then
      echo "multi-set document refusal unexpectedly accepted: $label/$name" >&2
      exit 1
    fi
    [[ ! -e "$work/$label-$name/result.json" ]]
  done <<EOF
nfs	$nfs_validator	nfs-client-operation-safety	$work/nfs-marker-two.json
mount	$mount_validator	coredump-operation-safety	$work/mount-marker-two.json
network	$network_validator	bridge-multicast-operation-safety	$work/network-marker-two.json
storage	$nfsd_validator	nfsd-openowner-operation-safety	$work/nfsd-marker-two.json
EOF
}

# Every global count is checked by the shared boundary even for unrelated sets.
while IFS= read -r count; do
  jq --arg count "$count" '.counts[$count] += 1' "$work/two-plan.json" \
    >"$work/stale-plan-count.json"
  expect_document_refusal "stale-plan-$count" "$work/stale-plan-count.json" "$work/two-capture.json"
done < <(jq -r '.counts | keys[]' "$work/two-plan.json")
for count in selectedSets plannedMembers capturedMembers; do
  jq --arg count "$count" '
    if $count == "selectedSets" then .selectedSets += 1 else .counts[$count] += 1 end
  ' "$work/two-capture.json" >"$work/stale-capture-count.json"
  expect_document_refusal "stale-capture-$count" "$work/two-plan.json" "$work/stale-capture-count.json"
done
jq 'del(.rows[] | select(.oracleIds == ["nfs-client-operation-safety"]))' \
  "$work/two-plan.json" >"$work/missing-row.json"
expect_document_refusal missing-row "$work/missing-row.json" "$work/two-capture.json"
jq '.rows += [.rows[-1]]' "$work/two-plan.json" >"$work/duplicate-row.json"
expect_document_refusal duplicate-identity "$work/duplicate-row.json" "$work/two-capture.json"
jq '.sourceRevision = "other-source"' "$work/two-capture.json" >"$work/wrong-source.json"
expect_document_refusal wrong-source "$work/two-plan.json" "$work/wrong-source.json"
jq '.flakeLockSha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' \
  "$work/two-capture.json" >"$work/wrong-lock.json"
expect_document_refusal wrong-lock "$work/two-plan.json" "$work/wrong-lock.json"

expect_document_refusal missing-plan-set "$work/two-plan-missing-set.json" "$work/two-capture.json"
expect_document_refusal duplicate-plan-set "$work/two-plan-duplicate-set.json" "$work/two-capture.json"
expect_document_refusal stale-plan-count "$work/two-plan-stale-count.json" "$work/two-capture.json"
expect_document_refusal stale-row-count "$work/two-plan-stale-row-count.json" "$work/two-capture.json"
expect_document_refusal foreign-row-without-count \
  "$work/two-plan-foreign-row-without-count.json" "$work/two-capture.json"
expect_document_refusal member-release-mismatch \
  "$work/two-plan-member-release-mismatch.json" "$work/two-capture.json"
expect_document_refusal missing-capture-set "$work/two-plan.json" "$work/two-capture-missing-set.json"
expect_document_refusal duplicate-capture-set "$work/two-plan.json" "$work/two-capture-duplicate-set.json"
expect_document_refusal stale-capture-count "$work/two-plan.json" "$work/two-capture-stale-count.json"
expect_document_refusal identity-mismatch \
  "$work/two-plan.json" "$work/two-capture-identity-mismatch.json"
expect_document_refusal foreign-member-without-count \
  "$work/two-plan-foreign-member-without-count.json" \
  "$work/two-capture-foreign-member-without-count.json"

expect_wrong_row_refusal() {
  local name=$1
  local validator=$2
  local oracle=$3
  local marker=$4
  local wrong_plan=$work/wrong-row-set-$name.json

  jq --arg oracle "$oracle" '
    ([.rows[] | select(.oracleIds == [$oracle])]
      | if length == 1 then .[0].rowId else error("target row is not unique") end) as $rowId
    | (.rows[] | select(.rowId == $rowId) | .setId) = .sets[0].id
    | (.matrix.include[] | select(.rowId == $rowId) | .setId) = .sets[0].id
  ' "$work/two-plan.json" >"$wrong_plan"
  if run_validator "wrong-row-set-$name" "$validator" "$oracle" "$marker" \
    "$wrong_plan" "$work/two-capture.json" >"$work/wrong-row-set-$name.stdout" \
    2>"$work/wrong-row-set-$name.stderr"; then
    echo "wrong row/set binding unexpectedly accepted: $name" >&2
    exit 1
  fi
  [[ ! -e "$work/wrong-row-set-$name/result.json" ]]
}

expect_wrong_row_refusal nfs "$nfs_validator" nfs-client-operation-safety "$work/nfs-marker-two.json"
expect_wrong_row_refusal mount "$mount_validator" coredump-operation-safety "$work/mount-marker-two.json"
expect_wrong_row_refusal network "$network_validator" bridge-multicast-operation-safety \
  "$work/network-marker-two.json"
expect_wrong_row_refusal storage "$nfsd_validator" nfsd-openowner-operation-safety \
  "$work/nfsd-marker-two.json"

expect_target_duplicate_refusal() {
  local name=$1
  local validator=$2
  local oracle=$3
  local marker=$4
  local duplicate_plan=$work/duplicate-row-$name.json

  jq --arg oracle "$oracle" '
    ([.rows[] | select(.oracleIds == [$oracle])]
      | if length == 1 then .[0] else error("target row is not unique") end) as $row
    | .rows += [($row | .rowId += "-duplicate")]
    | .matrix.include += [($row
        | .rowId += "-duplicate"
        | {expectedOutcome, profileId, rowId, runnerClass, setId, timeoutClass})]
    | .counts.plannedRows += 1
    | .counts.matrixRows += 1
  ' "$work/two-plan.json" >"$duplicate_plan"
  if run_validator "duplicate-row-$name" "$validator" "$oracle" "$marker" \
    "$duplicate_plan" "$work/two-capture.json" >"$work/duplicate-row-$name.stdout" \
    2>"$work/duplicate-row-$name.stderr"; then
    echo "duplicate target row unexpectedly accepted: $name" >&2
    exit 1
  fi
  [[ ! -e "$work/duplicate-row-$name/result.json" ]]
}

expect_target_duplicate_refusal nfs "$nfs_validator" nfs-client-operation-safety \
  "$work/nfs-marker-two.json"
expect_target_duplicate_refusal mount "$mount_validator" coredump-operation-safety \
  "$work/mount-marker-two.json"
expect_target_duplicate_refusal network "$network_validator" bridge-multicast-operation-safety \
  "$work/network-marker-two.json"
expect_target_duplicate_refusal storage "$nfsd_validator" nfsd-openowner-operation-safety \
  "$work/nfsd-marker-two.json"
expect_duplicate_refusal nfs-duplicate "$nfs_validator" nfs-client-operation-safety "$work/nfs-marker.json"
expect_duplicate_refusal nfsd-duplicate "$nfsd_validator" nfsd-openowner-operation-safety "$work/nfsd-marker.json"

# Mirror run-profile's direct-entry mode check for every selected .113 row.
while IFS= read -r entry; do
  [[ "$entry" == os/livepatches/batches/6.12.113/*/qualification/validators/*.sh ]]
  [[ -f "$source_root/$entry" && ! -L "$source_root/$entry" && -x "$source_root/$entry" ]]
done < <(jq -r '.rows[] | select(.scope == "fix") | .validator' "$plan")

write_core_marker tcp-reqsk-migration-timer-operation-safety tcp-reqsk-migration-timer-lifetime \
  tcp 'IPv4 and IPv6 request migration timer lifecycle' "$work/tcp-marker.json" \
  "$plan" "$work/capture.json"
run_validator tcp-positive "$tcp_validator" tcp-reqsk-migration-timer-operation-safety \
  "$work/tcp-marker.json"

# Generate requisites on file input, not a large argv or environment value. Keep
# captured identities unchanged: the complete compact context (including audit)
# must survive transport, while markers still come from their own input file.
jq -nc '[range(3000) | "/nix/store/11111111111111111111111111111111-synthetic-requisite-" + tostring]' \
  >"$work/requisites.json"
jq --slurpfile requisites "$work/requisites.json" \
  '.sets[0].members[0].audit.requisites += $requisites[0]' \
  "$work/capture.json" >"$work/large-capture.json"
# shellcheck source=/dev/null
source "$source_root/tools/livepatch/qualification-context.sh"

expect_marker_refusal() {
  local label=$1 validator=$2 oracle=$3 marker=$4 capture_file=$5 status
  if run_validator "$label" "$validator" "$oracle" "$marker" "$plan" "$capture_file" \
    >"$work/$label.stdout" 2>"$work/$label.stderr"; then
    echo "malformed large-context marker unexpectedly accepted: $label" >&2
    exit 1
  else
    status=$?
  fi
  # jq -e false is the intended marker rejection, not an execution/argv error.
  if [[ $status -ne 1 || -s "$work/$label.stderr" ]]; then
    echo "unexpected large-context marker rejection: $label (status $status)" >&2
    cat "$work/$label.stderr" >&2
    return 1
  fi
  [[ ! -e "$work/$label/result.json" ]]
}

while IFS=$'\t' read -r name validator oracle marker identity_filter; do
  row_id=$(jq -er '.rowId' "$marker")
  context_size=$(livepatch_context "$plan" "$work/large-capture.json" "$row_id" | wc -c)
  ((context_size > 180 * 1024))
  run_validator "large-$name" "$validator" "$oracle" "$marker" "$plan" "$work/large-capture.json"
  jq -c "$identity_filter" "$marker" >"$work/large-$name-wrong-member.json"
  expect_marker_refusal "large-$name-wrong-member" "$validator" "$oracle" \
    "$work/large-$name-wrong-member.json" "$work/large-capture.json"
  printf 'large context %s: %s bytes; %s positive and identity refusal passed\n' "$name" "$context_size" "$validator_mode"
done <<EOF
nfs	$nfs_validator	nfs-client-operation-safety	$work/nfs-marker.json	.members[0].identity.moduleName = "wrong-member"
storage	$nfsd_validator	nfsd-openowner-operation-safety	$work/nfsd-marker.json	.members[0].moduleName = "wrong-member"
mount	$mount_validator	coredump-operation-safety	$work/mount-marker.json	.members[0].moduleName = "wrong-member"
network	$network_validator	bridge-multicast-operation-safety	$work/network-marker.json	.identities[0].moduleName = "wrong-member"
tcp	$tcp_validator	tcp-reqsk-migration-timer-operation-safety	$work/tcp-marker.json	.identities[0].moduleName = "wrong-member"
EOF

if [[ $(jq -r '.sets[0].members | length' "$plan") -eq 18 ]]; then
  write_core_marker file-capability-operation-safety file-capability-empty-write-validation \
    network 'valid file-capability roundtrips and retained metadata under the initial mapping' \
    "$work/capability-marker.json" "$plan" "$work/capture.json"
  run_validator capability-direct "$capability_validator" file-capability-operation-safety \
    "$work/capability-marker.json" "$plan" "$work/large-capture.json"
fi

if [[ $(jq -r '.sets[0].members | length' "$plan") -ge 5 ]]; then
  [[ -f "$sequence_oracle" && ! -L "$sequence_oracle" ]]
  write_marker nfsd-sequence-operation-safety sequence "$work/sequence-marker.json"
  run_validator sequence-positive "$sequence_validator" nfsd-sequence-operation-safety \
    "$work/sequence-marker.json"
  write_marker nfsd-sequence-operation-safety sequence "$work/sequence-marker-two.json" \
    "$work/two-plan.json" "$work/two-capture.json"
  run_validator sequence-two-positive "$sequence_validator" nfsd-sequence-operation-safety \
    "$work/sequence-marker-two.json" "$work/two-plan.json" "$work/two-capture.json"
  expect_wrong_row_refusal sequence "$sequence_validator" nfsd-sequence-operation-safety \
    "$work/sequence-marker-two.json"
  expect_target_duplicate_refusal sequence "$sequence_validator" nfsd-sequence-operation-safety \
    "$work/sequence-marker-two.json"
  expect_duplicate_refusal sequence-duplicate "$sequence_validator" \
    nfsd-sequence-operation-safety "$work/sequence-marker.json"

  expect_sequence_refusal() {
    local label=$1
    local filter=$2
    jq -c "$filter" "$work/sequence-marker.json" > "$work/$label-marker.json"
    if run_validator "$label" "$sequence_validator" nfsd-sequence-operation-safety \
      "$work/$label-marker.json" > "$work/$label.stdout" 2> "$work/$label.stderr"; then
      echo "SEQUENCE evidence refusal unexpectedly accepted: $label" >&2
      exit 1
    fi
    [[ ! -e "$work/$label/result.json" ]]
  }

  expect_sequence_refusal sequence-missing 'del(.sequence)'
  expect_sequence_refusal sequence-missing-boundary '.sequence.observations |= .[1:]'
  expect_sequence_refusal sequence-duplicate-boundary '.sequence.observations += [.sequence.observations[0]]'
  expect_sequence_refusal sequence-malformed '.sequence.observations[0].before = "invalid"'
  expect_sequence_refusal sequence-stagnant '.sequence.observations[0].after = .sequence.observations[0].before'
  expect_sequence_refusal sequence-decreasing '.sequence.observations[1].before = 0'
  expect_sequence_refusal sequence-wrong-member '.members[0].moduleName = "wrong-member"'
  expect_sequence_refusal sequence-incomplete-reverse '.reverse.boundaries |= .[1:]'
  expect_sequence_refusal sequence-cross-oracle '.oracleId = "nfsd-openowner-operation-safety"'

  row_id=$(jq -er '.rowId' "$work/sequence-marker.json")
  context_size=$(livepatch_context "$plan" "$work/large-capture.json" "$row_id" | wc -c)
  ((context_size > 180 * 1024))
  run_validator large-sequence "$sequence_validator" nfsd-sequence-operation-safety \
    "$work/sequence-marker.json" "$plan" "$work/large-capture.json"
  jq -c '.members[0].moduleName = "wrong-member"' "$work/sequence-marker.json" \
    >"$work/large-sequence-wrong-member.json"
  expect_marker_refusal large-sequence-wrong-member "$sequence_validator" nfsd-sequence-operation-safety \
    "$work/large-sequence-wrong-member.json" "$work/large-capture.json"
  jq -c '.sequence.observations[-1].after = .sequence.observations[-1].before' \
    "$work/sequence-marker.json" >"$work/large-sequence-late-boundary.json"
  expect_marker_refusal large-sequence-late-boundary "$sequence_validator" nfsd-sequence-operation-safety \
    "$work/large-sequence-late-boundary.json" "$work/large-capture.json"
  printf 'large context sequence: %s bytes; %s positive, identity and late-boundary refusals passed\n' "$context_size" "$validator_mode"

  awk '
    /NFSD_SEQUENCE_COUNTER_BEGIN/ { capture = 1; next }
    /NFSD_SEQUENCE_COUNTER_END/ { capture = 0 }
    capture { print }
  ' "$sequence_oracle" > "$work/sequence-counter.rb"
  [[ -s "$work/sequence-counter.rb" ]]
  cat >> "$work/sequence-counter.rb" <<'RUBY'
require 'shellwords'

def record(value)
  counts = Array.new(54, '0')
  counts[53] = value.to_s
  "proc4ops 54 #{counts.join(' ')}\n"
end

def refuse(label)
  yield
rescue RuntimeError
  return
else
  raise "NFSD SEQUENCE parser unexpectedly accepted #{label}"
end

raise 'SEQUENCE index changed' unless nfsd_sequence_counter(record(7)) == 7
raise 'zero SEQUENCE count rejected' unless nfsd_sequence_counter(record(0)) == 0
refuse('missing record') { nfsd_sequence_counter("proc3 0\n") }
refuse('duplicate record') { nfsd_sequence_counter(record(1) + record(2)) }
refuse('malformed declaration') { nfsd_sequence_counter(record(1).sub('54', 'invalid')) }
refuse('short declaration') { nfsd_sequence_counter('proc4ops 53 ' + Array.new(53, '0').join(' ')) }
refuse('missing field') { nfsd_sequence_counter(record(1).split[0...-1].join(' ')) }
refuse('extra field') { nfsd_sequence_counter(record(1).strip + ' 0') }
refuse('negative count') { nfsd_sequence_counter(record(-1)) }
refuse('malformed count') { nfsd_sequence_counter(record('invalid')) }

class SequenceMachine
  attr_reader :operations
  def initialize(before, after)
    @records = [before, after]
    @operations = 0
  end
  def succeeds(command)
    if command == 'cat /proc/net/rpc/nfsd'
      [0, record(@records.shift)]
    elsif command == 'nfsd-openowner-operation operate native'
      @operations += 1
      [0, '']
    else
      raise "unexpected operation: #{command}"
    end
  end
end

machine = SequenceMachine.new(10, 11)
raise 'positive operation observation changed' unless
  observe_nfsd_sequence(machine, 'native', {after: 9}) == {boundary: 'native', before: 10, after: 11}
raise 'ordinary operation did not run once' unless machine.operations == 1
refuse('stagnant operation') { observe_nfsd_sequence(SequenceMachine.new(10, 10), 'native', nil) }
refuse('decreasing operation') { observe_nfsd_sequence(SequenceMachine.new(10, 9), 'native', nil) }
refuse('between-operation reset') { observe_nfsd_sequence(SequenceMachine.new(10, 11), 'native', {after: 12}) }
puts 'NFSD SEQUENCE parser and operation observations passed'
RUBY
  "$ruby" -c "$work/sequence-counter.rb" >/dev/null
  "$ruby" "$work/sequence-counter.rb"
fi

printf 'hybrid targeted validator cardinality passed\n'
