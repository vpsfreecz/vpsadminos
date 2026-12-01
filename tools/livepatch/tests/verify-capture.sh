#!/usr/bin/env bash

set -euo pipefail

if (($# != 6)); then
  echo "usage: tools/livepatch/tests/verify-capture.sh BASH VERIFY CAPTURE RUN_PROFILE CI_WORKSPACE WORKFLOW" >&2
  exit 2
fi

bash_path=$(readlink -e -- "$1")
[[ -f "$bash_path" && ! -L "$bash_path" && -x "$bash_path" ]] || {
  echo "Bash must be an executable regular non-symlink file" >&2
  exit 1
}
verify=$(readlink -e -- "$2")
[[ -f "$verify" && ! -L "$verify" ]] || {
  echo "verifier must be a regular non-symlink file" >&2
  exit 1
}
capture_script=$(readlink -e -- "$3")
run_profile=$(readlink -e -- "$4")
ci_workspace=$(readlink -e -- "$5")
workflow=$(readlink -e -- "$6")
for input in "$capture_script" "$run_profile" "$ci_workspace"; do
  [[ -f "$input" && ! -L "$input" ]] || {
    echo "interface script must be a regular non-symlink file" >&2
    exit 1
  }
done
[[ -f "$workflow" && ! -L "$workflow" ]] || {
  echo "workflow must be a regular non-symlink file" >&2
  exit 1
}

work=$(mktemp -d "${TMPDIR:-/tmp}/livepatch-verify-capture.XXXXXX")
trap 'rm -rf -- "$work"' EXIT HUP INT TERM

source_revision=0123456789abcdef0123456789abcdef01234567
release=6.12.113.1
module_name=lp_test
target_id=test-target
input_digest=$(printf '%064d' 1)
vermagic='6.12.113 SMP mod_unload'
deriver=/nix/store/test-livepatch-producer.drv
dependency=/nix/store/test-livepatch-dependency

make_fixture() {
  local root=$1
  local producer="$root/producer"
  local structured="$producer/share/vpsadminos-livepatch"
  local raw="$producer/livepatch-evidence"
  local module="$producer/lib/modules/$module_name.ko"
  local bundle="$root/bundle"
  local capture_raw="$bundle/livepatch-evidence/$release/raw"

  mkdir -p -- "$structured" "$raw" "$(dirname -- "$module")" "$capture_raw" "$root/bin"
  printf 'flake lock fixture\n' >"$root/flake.lock"
  printf 'module product\n' >"$module"
  printf 'current realization log\n' >"$raw/build.log"
  printf 'captured realization log\n' >"$capture_raw/build.log"
  [[ $(sha256sum "$raw/build.log" | cut -d' ' -f1) \
    != $(sha256sum "$capture_raw/build.log" | cut -d' ' -f1) ]]

  local module_sha256 manifest_sha256 inspection_sha256 closure_sha256
  local capture_log_sha256 flake_lock_sha256
  module_sha256=$(sha256sum "$module" | cut -d' ' -f1)
  jq -n \
    --arg moduleName "$module_name" \
    --arg inputDigest "$input_digest" \
    --arg targetId "$target_id" \
    '{
      schemaVersion: 1,
      mode: "additive",
      moduleName: $moduleName,
      installPath: ("lib/modules/" + $moduleName + ".ko"),
      inputDigest: $inputDigest,
      kernelTarget: {id: $targetId},
      batch: {release: "6.12.113.1"}
    }' >"$structured/manifest.json"
  jq -n \
    --arg moduleName "$module_name" \
    --arg moduleSha256 "$module_sha256" \
    --arg vermagic "$vermagic" \
    '{
      schemaVersion: 1,
      buildInvocation: {nonReplaceRequested: true},
      module: {
        name: $moduleName,
        sha256: $moduleSha256,
        vermagic: $vermagic,
        livepatch: "Y"
      },
      functions: [],
      imports: [],
      relocations: [],
      callbacks: [],
      states: [],
      framework: {}
    }' >"$structured/inspection.json"
  jq -n '{schemaVersion: 1, matches: true, mismatches: {}}' \
    >"$structured/closure.json"
  jq -n '{functions: [], imports: [], relocations: [], callbacks: [], states: [], framework: {}}' \
    >"$structured/expected-inspection.json"
  printf 'framework\n' >"$structured/framework.patch"
  printf 'generated header\n' >"$structured/generated-header.h"
  printf 'changed object\n' >"$raw/changed-objects.txt"
  manifest_sha256=$(sha256sum "$structured/manifest.json" | cut -d' ' -f1)
  inspection_sha256=$(sha256sum "$structured/inspection.json" | cut -d' ' -f1)
  closure_sha256=$(sha256sum "$structured/closure.json" | cut -d' ' -f1)
  capture_log_sha256=$(sha256sum "$capture_raw/build.log" | cut -d' ' -f1)
  flake_lock_sha256=$(sha256sum "$root/flake.lock" | cut -d' ' -f1)
  printf '%s\n' "$dependency" "$producer" | LC_ALL=C sort -u >"$root/requisites.txt"

  jq -n \
    --arg sourceRevision "$source_revision" \
    --arg release "$release" \
    --arg producer "$producer" \
    --arg module "$module" \
    --arg moduleName "$module_name" \
    --arg moduleSha256 "$module_sha256" \
    --arg targetId "$target_id" \
    --arg inputDigest "$input_digest" \
    --arg manifestSha256 "$manifest_sha256" \
    --arg inspectionSha256 "$inspection_sha256" \
    --arg closureSha256 "$closure_sha256" \
    --arg vermagic "$vermagic" \
    --arg flakeLockSha256 "$flake_lock_sha256" \
    --arg deriver "$deriver" \
    --arg buildLogSha256 "$capture_log_sha256" \
    --rawfile requisites "$root/requisites.txt" \
    '{
      schemaVersion: 1,
      sourceRevision: $sourceRevision,
      flakeLockSha256: $flakeLockSha256,
      selectedSets: 1,
      sets: [{
        id: $release,
        members: [{
          release: $release,
          identity: {
            producer: $producer,
            module: $module,
            moduleName: $moduleName,
            moduleSha256: $moduleSha256,
            targetId: $targetId,
            inputDigest: $inputDigest,
            manifestSha256: $manifestSha256,
            inspectionSha256: $inspectionSha256,
            closureSha256: $closureSha256,
            vermagic: $vermagic,
            sourceRevision: $sourceRevision,
            flakeLockSha256: $flakeLockSha256
          },
          audit: {
            deriver: $deriver,
            requisites: ($requisites | split("\n") | map(select(length > 0))),
            buildLogIdentity: "per-realization-only",
            buildLogSha256: $buildLogSha256
          }
        }]
      }],
      counts: {plannedMembers: 1, capturedMembers: 1},
      rawBuildLogIdentity: "per-realization-only"
    }' >"$bundle/capture.json"

  jq -n \
    --arg sourceRevision "$source_revision" \
    --arg release "$release" \
    '{
      schemaVersion: 1,
      sourceRevision: $sourceRevision,
      dormant: false,
      system: "x86_64-linux",
      selectedSets: 1,
      releases: [{release: $release}],
      sets: [{id: $release, tipRelease: $release, kernelVersion: "6.12.113",
        targetRequirements: {kernelVersion: "6.12.113", kernelBuildRevision: 1,
          mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"},
        oracleIds: [], oracles: [],
        members: [{release: $release, kernelVersion: "6.12.113", producerAttr: "test-producer"}]}],
      rows: (["aged-transition", "busy-transition", "failure-recovery", "lifecycle"] | map({
        rowId: ("test-" + .), setId: $release, profileId: ("set/vendor-" + .), role: ., scope: "set",
        template: "kernel/livepatch-set", testAdapter: "kernel/livepatch-set",
        timeoutClass: "synthetic", expectedOutcome: "success",
        validator: "builtin/generic-livepatch-safety-v1", oracleIds: [], oracleShard: "none",
        runnerClass: "amd-livepatch", supported: true,
        platform: {id: "amd", runnerClass: "amd-livepatch", supported: true}})),
      coverage: [],
      counts: {catalogReleases: 1, normalizedReleases: 1, plannedMembers: 1,
        requiredProfilePlatformTuples: 4, activeOracles: 0, coverageTuples: 0,
        plannedRows: 4, matrixRows: 4}
    }
    | .matrix.include = [.rows[] | {rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}]' >"$root/plan.json"

  {
    printf '#!%s\n' "$bash_path"
    cat <<'EOF'
set -euo pipefail
[[ "$#" -eq 2 && "$1" == "rev-parse" && "$2" == "HEAD" ]]
printf '%s\n' "$FAKE_SOURCE_REVISION"
EOF
  } >"$root/bin/git"
  {
    printf '#!%s\n' "$bash_path"
    cat <<'EOF'
set -euo pipefail
[[ -z ${FAKE_STORE_CALLS:-} ]] || printf '%s\n' "$*" >>"$FAKE_STORE_CALLS"
case "$*" in
  "--option fallback false --realise $FAKE_PRODUCER")
    [[ "${FAKE_PRODUCER_AVAILABLE:-true}" == true ]] || {
      echo "captured producer is unavailable" >&2
      exit 1
    }
    printf '%s\n' "$FAKE_PRODUCER"
    ;;
  "--query --deriver $FAKE_PRODUCER")
    printf '%s\n' "$FAKE_DERIVER"
    ;;
  "--query --requisites $FAKE_PRODUCER")
    printf '%s\n' "$FAKE_REQUISITE_TWO" "$FAKE_REQUISITE_ONE"
    ;;
  *)
    echo "unexpected fake nix-store invocation: $*" >&2
    exit 1
    ;;
esac
EOF
  } >"$root/bin/nix-store"
  chmod +x "$root/bin/git" "$root/bin/nix-store"
}

run_verifier() {
  local root=$1
  local capture_file=${2:-$root/bundle/capture.json}
  local selected_evidence=${3:-}
  local -a fake_requisites
  mapfile -t fake_requisites <"$root/requisites.txt"
  [[ ${#fake_requisites[@]} -eq 2 ]]
  (
    cd "$root"
    export PATH="$root/bin:$PATH"
    export FAKE_SOURCE_REVISION=$source_revision
    export FAKE_PRODUCER="$root/producer"
    export FAKE_STORE_CALLS="$root/store-calls.log"
    export FAKE_PRODUCER_AVAILABLE=true
    if [[ -e "$root/missing-producer" ]]; then
      FAKE_PRODUCER_AVAILABLE=false
    fi
    export FAKE_DERIVER=$deriver
    export FAKE_REQUISITE_ONE=${fake_requisites[0]}
    export FAKE_REQUISITE_TWO=${fake_requisites[1]}
    args=(--plan "$root/plan.json" --capture "$capture_file")
    if [[ -n "$selected_evidence" ]]; then
      args+=(--evidence-dir "$selected_evidence")
    fi
    "$bash_path" "$verify" "${args[@]}"
  )
}

run_case() {
  local name=$1
  local expected=$2
  local mutation=$3
  local root="$work/$name"
  local status

  make_fixture "$root"
  "$mutation" "$root"
  set +e
  run_verifier "$root" >"$root/stdout" 2>"$root/stderr"
  status=$?
  set -e
  if [[ "$expected" == accept ]]; then
    [[ $status -eq 0 ]] || {
      echo "$name: expected acceptance, got $status" >&2
      cat "$root/stderr" >&2
      exit 1
    }
    jq -e '.schemaVersion == 1 and .verified == true' "$root/stdout" >/dev/null
  else
    [[ $status -ne 0 ]] || {
      echo "$name: expected refusal" >&2
      exit 1
    }
    [[ ! -s "$root/stdout" ]] || {
      echo "$name: refusal published a verification receipt" >&2
      exit 1
    }
  fi
}

unchanged() { :; }
remove_capture_log() { rm -- "$1/bundle/livepatch-evidence/$release/raw/build.log"; }
tamper_capture_log() { printf 'tampered\n' >>"$1/bundle/livepatch-evidence/$release/raw/build.log"; }
symlink_capture_log() {
  local path="$1/bundle/livepatch-evidence/$release/raw/build.log"
  mv -- "$path" "$1/captured-build.log"
  ln -s -- "$1/captured-build.log" "$path"
}
symlink_evidence_dir() {
  mv -- "$1/bundle/livepatch-evidence" "$1/captured-evidence"
  ln -s -- "$1/captured-evidence" "$1/bundle/livepatch-evidence"
}
invalid_capture_marker() {
  jq '.rawBuildLogIdentity = "cross-realization"' "$1/bundle/capture.json" \
    >"$1/bundle/capture.next"
  mv -- "$1/bundle/capture.next" "$1/bundle/capture.json"
}
invalid_member_marker() {
  jq '.sets[0].members[0].audit.buildLogIdentity = "cross-realization"' \
    "$1/bundle/capture.json" >"$1/bundle/capture.next"
  mv -- "$1/bundle/capture.next" "$1/bundle/capture.json"
}
tamper_module() { printf 'tampered\n' >>"$1/producer/lib/modules/$module_name.ko"; }
tamper_manifest() {
  jq '.kernelTarget.id = "wrong-target"' \
    "$1/producer/share/vpsadminos-livepatch/manifest.json" \
    >"$1/manifest.next"
  mv -- "$1/manifest.next" "$1/producer/share/vpsadminos-livepatch/manifest.json"
}
remove_current_log() { rm -- "$1/producer/livepatch-evidence/build.log"; }
symlink_current_log() {
  local path="$1/producer/livepatch-evidence/build.log"
  mv -- "$path" "$1/current-build.log"
  ln -s -- "$1/current-build.log" "$path"
}
remove_producer_from_store() { : > "$1/missing-producer"; }

stale_plan_count() {
  jq '.counts.matrixRows += 1' "$1/plan.json" >"$1/plan.next"
  mv "$1/plan.next" "$1/plan.json"
}
wrong_capture_source() {
  jq '.sourceRevision = "changed-source"' "$1/bundle/capture.json" >"$1/capture.next"
  mv "$1/capture.next" "$1/bundle/capture.json"
}
run_case stale-canonical-plan refuse stale_plan_count
[[ ! -e "$work/stale-canonical-plan/store-calls.log" ]]
run_case capture-source-binding refuse wrong_capture_source
[[ ! -e "$work/capture-source-binding/store-calls.log" ]]
run_case different-current-log accept unchanged
run_case missing-producer refuse remove_producer_from_store
run_case missing-capture-log refuse remove_capture_log
run_case tampered-capture-log refuse tamper_capture_log
run_case symlink-capture-log refuse symlink_capture_log
run_case symlink-evidence-dir refuse symlink_evidence_dir
run_case invalid-capture-marker refuse invalid_capture_marker
run_case invalid-member-marker refuse invalid_member_marker
run_case product-mismatch refuse tamper_module
run_case structured-mismatch refuse tamper_manifest
run_case missing-current-log refuse remove_current_log
run_case symlink-current-log refuse symlink_current_log

install_capture_nix() {
  local root=$1
  {
    printf '#!%s\n' "$bash_path"
    cat <<'EOF'
set -euo pipefail
[[ -z ${FAKE_NIX_CALLS:-} ]] || printf '%s\n' "$*" >>"$FAKE_NIX_CALLS"
case "$1" in
  eval)
    [[ $# -eq 5 && $2 == --json && $3 == .#test-producer && $4 == --apply ]]
    [[ $5 == 'producer: { inherit (producer) drvPath outputs manifest; outputPath = producer.outPath; }' ]]
    jq -n --arg drvPath "$FAKE_DERIVER" --arg outputPath "$FAKE_PRODUCER" \
      --slurpfile manifest "$FAKE_PRODUCER/share/vpsadminos-livepatch/manifest.json" \
      '{drvPath: $drvPath, outputPath: $outputPath, outputs: ["out"], manifest: $manifest[0]}'
    ;;
  build)
    [[ $# -eq 5 && $2 == --keep-failed && $3 == --no-link && $4 == --print-out-paths && $5 == "$FAKE_DERIVER^out" ]]
    if [[ -n ${FAKE_FAILURE_MODE:-} ]]; then
      [[ -z ${FAKE_STDOUT_ON_FAILURE:-} ]] || printf '%s\n' "$FAKE_PRODUCER"
      if [[ ${FAKE_COLLECTION_FAILURE:-false} == true ]]; then
        printf 'collector obstruction\n' >"$FAKE_DIAG/artifact"
      fi
      case $FAKE_FAILURE_MODE in
        missing-record) ;;
        malformed) printf 'note: keeping build directory %s\n' "$FAKE_KEPT_DIR" >&2 ;;
        double-quoted|ambiguous-mixed) printf 'note: keeping build directory "%s"\n' "$FAKE_KEPT_DIR" >&2 ;;
        mixed-open-double) printf "note: keeping build directory \"%s'\n" "$FAKE_KEPT_DIR" >&2 ;;
        mixed-open-single) printf "note: keeping build directory '%s\"\n" "$FAKE_KEPT_DIR" >&2 ;;
        missing-close) printf 'note: keeping build directory "%s\n' "$FAKE_KEPT_DIR" >&2 ;;
        empty-single) printf "note: keeping build directory ''\n" >&2 ;;
        empty-double) printf 'note: keeping build directory ""\n' >&2 ;;
        trailing-record) printf 'note: keeping build directory "%s" trailing\n' "$FAKE_KEPT_DIR" >&2 ;;
        *) printf "note: keeping build directory '%s'\n" "$FAKE_KEPT_DIR" >&2 ;;
      esac
      # Native Nix reports the kept directory before the selected failure.
      if [[ $FAKE_FAILURE_MODE == legacy-builder ]]; then
        printf "error: builder for '%s' failed with exit code 1\n" "$FAKE_DERIVER" >&2
      elif [[ $FAKE_FAILURE_MODE == nonselected ]]; then
        printf "error: Cannot build '/nix/store/unrelated-dependency.drv'.\n" >&2
      else
        printf "error: Cannot build '%s'.\n" "$FAKE_DERIVER" >&2
      fi
      printf '       Reason: builder failed with exit code 1.\n       Output paths:\n         %s\n' "$FAKE_PRODUCER" >&2
      if [[ $FAKE_FAILURE_MODE == ambiguous || $FAKE_FAILURE_MODE == ambiguous-mixed ]]; then
        printf "note: keeping build directory '%s/other'\n" "$FAKE_KEPT_DIR" >&2
      elif [[ $FAKE_FAILURE_MODE == dependency ]]; then
        printf "error: Cannot build '/nix/store/unrelated-dependency.drv'.\n" >&2
      fi
      exit 42
    fi
    printf '%s\n' "$FAKE_PRODUCER"
    ;;
  *) exit 99 ;;
esac
EOF
  } >"$root/bin/nix"
  chmod +x "$root/bin/nix"
}

capture_interface() {
  local root="$work/capture-interface"
  local interface="$root/interface"
  local capture_file="$interface/livepatch-capture.json"
  local selected_evidence="$interface/selected-evidence"
  local canonical_evidence="$interface/livepatch-evidence"
  local -a fake_requisites

  make_fixture "$root"
  mkdir -p -- "$root/tools/livepatch" "$interface"
  cat >"$root/tools/livepatch/discover.sh" <<EOF
#!$bash_path
set -euo pipefail
input=
plan=
matrix=
while ((\$#)); do
  case \$1 in
    --input) input=\$2; shift 2 ;;
    --plan) plan=\$2; shift 2 ;;
    --matrix) matrix=\$2; shift 2 ;;
    *) exit 2 ;;
  esac
done
cp -- "\$input" "\$plan"
printf '{}\n' >"\$matrix"
EOF
  cat >"$root/tools/livepatch/verify.sh" <<EOF
#!$bash_path
exec "$bash_path" "$verify" "\$@"
EOF
  install_capture_nix "$root"
  chmod +x "$root/tools/livepatch/discover.sh" "$root/tools/livepatch/verify.sh" \
    "$root/bin/nix"
  mapfile -t fake_requisites <"$root/requisites.txt"
  (
    cd "$root"
    export PATH="$root/bin:$PATH"
    export FAKE_SOURCE_REVISION=$source_revision
    export FAKE_PRODUCER="$root/producer"
    export FAKE_DERIVER=$deriver
    export FAKE_REQUISITE_ONE=${fake_requisites[0]}
    export FAKE_REQUISITE_TWO=${fake_requisites[1]}
    "$bash_path" "$capture_script" --plan "$root/plan.json" \
      --output "$capture_file" --evidence-dir "$selected_evidence"
  )
  run_verifier "$root" "$capture_file" "$selected_evidence" >/dev/null
  if run_verifier "$root" "$capture_file" >/dev/null 2>&1; then
    echo "noncanonical evidence accepted without an override" >&2
    exit 1
  fi
  if run_verifier "$root" "$capture_file" "$interface/missing" >/dev/null 2>&1; then
    echo "missing evidence directory accepted" >&2
    exit 1
  fi
  ln -s -- "$selected_evidence" "$interface/symlink-evidence"
  if run_verifier "$root" "$capture_file" "$interface/symlink-evidence" >/dev/null 2>&1; then
    echo "symlink evidence directory accepted" >&2
    exit 1
  fi
  mv -- "$selected_evidence" "$canonical_evidence"
  run_verifier "$root" "$capture_file" >/dev/null
  mkdir -- "$interface/results"
  if "$bash_path" "$verify" --plan "$root/plan.json" \
    --results-dir "$interface/results" --output "$interface/results.json" \
    --evidence-dir "$canonical_evidence" >/dev/null 2>&1; then
    echo "campaign verification accepted an evidence directory" >&2
    exit 1
  fi
  printf 'tampered\n' >>"$canonical_evidence/$release/raw/build.log"
  if run_verifier "$root" "$capture_file" >/dev/null 2>&1; then
    echo "tampered canonical capture evidence accepted" >&2
    exit 1
  fi
}

make_run_profile_fixture() {
  local root=$1
  make_fixture "$root"
  mkdir -p -- "$root/tools/livepatch" "$root/evidence"
  cp "$root/bundle/capture.json" "$root/capture.json"
  jq '
    {id: "test-oracle", fixId: "test-fix", role: "fixed-path", scope: "fix",
     platforms: ["amd"], testAdapter: "kernel/livepatch-set", validator: "builtin/test-runner"} as $oracle
    | .sets[0].oracles = [$oracle] | .sets[0].oracleIds = [$oracle.id]
    | .rows += [$oracle + {
        rowId: "test-row", setId: .sets[0].id, profileId: "fix/test-fix/test-oracle",
        template: "kernel/livepatch-set", expectedOutcome: "success", timeoutClass: "synthetic",
        oracleIds: [$oracle.id], oracleShard: $oracle.id, platformId: "amd", runnerClass: "amd-livepatch",
        supported: true, platform: {id: "amd", runnerClass: "amd-livepatch", supported: true}}]
    | .coverage = [.rows[] | select(.scope == "fix") | {rowId, setId, profileId, platformId, oracleId: .id}]
    | .matrix.include = [.rows[] | {rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}]
    | .counts.activeOracles = 1 | .counts.coverageTuples = 1
    | .counts.plannedRows = 5 | .counts.matrixRows = 5
  ' "$root/plan.json" >"$root/plan.next"
  mv "$root/plan.next" "$root/plan.json"
  cat >"$root/tools/livepatch/verify.sh" <<EOF
#!$bash_path
printf '%s\n' "\$*" >>"\$FAKE_VERIFY_LOG"
jq -n --arg planSha256 "\$(sha256sum "\$FAKE_PLAN" | cut -d' ' -f1)" \
  --arg captureSha256 "\$(sha256sum "\$FAKE_CAPTURE" | cut -d' ' -f1)" \
  '{schemaVersion: 1, verified: true, planSha256: \$planSha256, captureSha256: \$captureSha256}'
EOF
  cat >"$root/test-runner.sh" <<EOF
#!$bash_path
printf '%s\n' "\$*" >"\$FAKE_RUNNER_LOG"
EOF
  chmod +x "$root/tools/livepatch/verify.sh" "$root/test-runner.sh"
}

invoke_run_profile() {
  local root=$1
  local state=$2
  (
    cd "$root"
    export FAKE_PLAN="$root/plan.json" FAKE_CAPTURE="$root/capture.json"
    export FAKE_VERIFY_LOG="$root/verify.log"
    export FAKE_RUNNER_LOG="$root/runner.log"
    "$bash_path" "$run_profile" --plan "$root/plan.json" \
      --capture "$root/capture.json" --evidence-dir "$root/evidence" \
      --row-id test-row --state-dir "$state"
  ) >/dev/null 2>&1
}

run_profile_interface() {
  local root="$work/run-profile-interface-success"
  local state="$root/state"
  make_run_profile_fixture "$root"
  invoke_run_profile "$root" "$state"
  [[ -d "$state" && ! -L "$state" ]]
  [[ $(wc -l <"$root/verify.log") -eq 2 ]]
  [[ $(grep -F -c -- "--evidence-dir $root/evidence" "$root/verify.log") -eq 2 ]]
  [[ -s "$root/runner.log" ]]

  root="$work/run-profile-interface-regular"
  state="$root/state"
  make_run_profile_fixture "$root"
  mkdir -- "$state"
  printf 'regular sentinel\n' >"$state/sentinel"
  if invoke_run_profile "$root" "$state"; then
    echo "pre-existing regular state directory accepted" >&2
    exit 1
  fi
  [[ -d "$state" && ! -L "$state" ]]
  [[ $(cat "$state/sentinel") == 'regular sentinel' ]]
  [[ ! -e "$root/verify.log" && ! -e "$root/runner.log" ]]

  root="$work/run-profile-interface-symlink"
  state="$root/state"
  make_run_profile_fixture "$root"
  mkdir -- "$root/foreign-state"
  printf 'symlink sentinel\n' >"$root/foreign-state/sentinel"
  ln -s -- foreign-state "$state"
  if invoke_run_profile "$root" "$state"; then
    echo "pre-existing symlink state directory accepted" >&2
    exit 1
  fi
  [[ -L "$state" && $(readlink -- "$state") == foreign-state ]]
  [[ $(cat "$root/foreign-state/sentinel") == 'symlink sentinel' ]]
  [[ ! -e "$root/verify.log" && ! -e "$root/runner.log" ]]
}

expect_workspace_refusal() {
  local name=$1
  shift

  if "$bash_path" "$ci_workspace" "$@" >"$work/$name.stdout" 2>"$work/$name.stderr"; then
    echo "CI workspace refusal case accepted: $name" >&2
    exit 1
  fi
}

prepare_workspace() {
  local root=$1
  local job=$2
  local run_id=${3:-77}
  local run_attempt=${4:-2}

  "$bash_path" "$ci_workspace" prepare --root "$root" --job "$job" \
    --run-id "$run_id" --run-attempt "$run_attempt"
}

cleanup_workspace() {
  local root=$1
  local job=$2
  local directory=$3
  local run_id=${4:-77}
  local run_attempt=${5:-2}

  "$bash_path" "$ci_workspace" cleanup --root "$root" --job "$job" \
    --run-id "$run_id" --run-attempt "$run_attempt" --directory "$directory"
}

invoke_capture_fixture() {
  local root=$1
  local output=$2
  local evidence=$3
  local -a fake_requisites

  mapfile -t fake_requisites <"$root/requisites.txt"
  (
    cd "$root"
    export PATH="$root/bin:$PATH"
    export FAKE_SOURCE_REVISION=$source_revision
    export FAKE_PRODUCER="$root/producer"
    export FAKE_DERIVER=$deriver
    export FAKE_REQUISITE_ONE=${fake_requisites[0]}
    export FAKE_REQUISITE_TWO=${fake_requisites[1]}
    "$bash_path" "$capture_script" --plan "$root/plan.json" \
      --output "$output" --evidence-dir "$evidence"
  )
}

ci_workspace_interface() {
  local root="$work/ci-workspace"
  local legacy="$root/legacy"
  local capture_root="$root/capture-fixture"
  local owner output evidence first second job sentinel hash
  local -a owners=()

  mkdir -p -- "$root/scratch" "$legacy"
  for job in discovery input capture results; do
    mkdir -- "$legacy/livepatch-$job"
    printf 'legacy %s sentinel\n' "$job" >"$legacy/livepatch-$job/sentinel"
  done
  printf '{stale legacy result\n' >"$legacy/livepatch-results/result.json"
  hash=$(find "$legacy" -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum)

  for job in discover capture qualify results; do
    first=$(prepare_workspace "$root/scratch" "$job")
    second=$(prepare_workspace "$root/scratch" "$job")
    [[ $first != "$second" && -d $first && ! -L $first && -O $first ]]
    [[ -d $second && ! -L $second && -O $second ]]
    [[ $(find "$first" -maxdepth 0 -printf '%m') == 700 ]]
    [[ $(find "$second" -maxdepth 0 -printf '%m') == 700 ]]
    owners+=("$job:$first" "$job:$second")
  done
  [[ $(printf '%s\n' "${owners[@]#*:}" | LC_ALL=C sort -u | wc -l) -eq 8 ]]
  expect_workspace_refusal unsupported-job prepare --root "$root/scratch" \
    --job other --run-id 77 --run-attempt 2
  expect_workspace_refusal nonnumeric-run prepare --root "$root/scratch" \
    --job capture --run-id current --run-attempt 2

  for sentinel in "${owners[@]}"; do
    cleanup_workspace "$root/scratch" "${sentinel%%:*}" "${sentinel#*:}"
  done

  make_fixture "$capture_root"
  mkdir -p -- "$capture_root/tools/livepatch"
  cat >"$capture_root/tools/livepatch/discover.sh" <<EOF
#!$bash_path
set -euo pipefail
input=
plan=
matrix=
while ((\$#)); do
  case \$1 in
    --input) input=\$2; shift 2 ;;
    --plan) plan=\$2; shift 2 ;;
    --matrix) matrix=\$2; shift 2 ;;
    *) exit 2 ;;
  esac
done
cp -- "\$input" "\$plan"
printf '{}\n' >"\$matrix"
EOF
  cat >"$capture_root/tools/livepatch/verify.sh" <<EOF
#!$bash_path
exec "$bash_path" "$verify" "\$@"
EOF
  install_capture_nix "$capture_root"
  chmod +x "$capture_root/tools/livepatch/discover.sh" \
    "$capture_root/tools/livepatch/verify.sh" "$capture_root/bin/nix"

  owner=$(prepare_workspace "$root/scratch" capture)
  mkdir -- "$owner/capture"
  output="$owner/capture/capture.json"
  evidence="$owner/capture/evidence"
  invoke_capture_fixture "$capture_root" "$output" "$evidence"
  run_verifier "$capture_root" "$output" "$evidence" >/dev/null
  if invoke_capture_fixture "$capture_root" "$output" "$evidence" >/dev/null 2>&1; then
    echo 'same-invocation capture children were reused' >&2
    exit 1
  fi
  cleanup_workspace "$root/scratch" capture "$owner"
  [[ ! -e $owner && ! -L $owner ]]

  owner=$(prepare_workspace "$root/scratch" capture)
  mkdir -p -- "$owner/capture/evidence"
  printf 'capture failure sentinel\n' >"$owner/capture/evidence/sentinel"
  if invoke_capture_fixture "$capture_root" "$owner/capture/capture.json" \
    "$owner/capture/evidence" >/dev/null 2>&1; then
    echo 'pre-existing evidence directory was accepted' >&2
    exit 1
  fi
  cleanup_workspace "$root/scratch" capture "$owner"
  [[ ! -e $owner && ! -L $owner ]]

  owner=$(prepare_workspace "$root/scratch" results)
  mkdir -p -- "$owner/results/fresh"
  jq -n '{schemaVersion: 1, sourceRevision: "synthetic", system: "x86_64-linux",
    dormant: true, selectedSets: 0, sets: [], releases: [], rows: [], coverage: [],
    matrix: {include: []}, counts: {catalogReleases: 0, normalizedReleases: 0,
      plannedMembers: 0, requiredProfilePlatformTuples: 0, activeOracles: 0,
      coverageTuples: 0, plannedRows: 0, matrixRows: 0}}' >"$owner/plan.json"
  "$bash_path" "$verify" --plan "$owner/plan.json" \
    --results-dir "$owner/results" --output "$owner/results/consolidated.json"
  jq -e '.accepted == true and .plannedRows == 0 and (.receipts | length) == 0' \
    "$owner/results/consolidated.json" >/dev/null
  cleanup_workspace "$root/scratch" results "$owner"

  owner=$(prepare_workspace "$root/scratch" results)
  mkdir -p -- "$owner/results/readonly"
  printf 'read-only evidence\n' >"$owner/results/readonly/evidence"
  printf 'external sentinel\n' >"$root/external-target"
  ln -s -- "$root/external-target" "$owner/results/external-link"
  chmod a-w "$owner/results/readonly"
  cleanup_workspace "$root/scratch" results "$owner"
  [[ $(cat "$root/external-target") == 'external sentinel' ]]

  owner=$(prepare_workspace "$root/scratch" results)
  mv -- "$owner" "$owner.real"
  ln -s -- "$owner.real" "$owner"
  expect_workspace_refusal top-level-symlink cleanup --root "$root/scratch" \
    --job results --run-id 77 --run-attempt 2 --directory "$owner"
  [[ -L $owner && -d $owner.real ]]
  rm -- "$owner"
  rm -rf -- "$owner.real"

  owner=$(prepare_workspace "$root/scratch" results)
  expect_workspace_refusal wrong-run cleanup --root "$root/scratch" \
    --job results --run-id 78 --run-attempt 2 --directory "$owner"
  [[ -d $owner ]]
  cleanup_workspace "$root/scratch" results "$owner"
  cleanup_workspace "$root/scratch" results "$owner"

  mkdir -- "$root/scratch/livepatch-results-77-2.short"
  expect_workspace_refusal wrong-owner-shape cleanup --root "$root/scratch" \
    --job results --run-id 77 --run-attempt 2 \
    --directory "$root/scratch/livepatch-results-77-2.short"
  [[ -d $root/scratch/livepatch-results-77-2.short ]]

  mkdir -p -- "$root/outside/livepatch-results-77-2.ABC123"
  expect_workspace_refusal outside-root cleanup --root "$root/scratch" \
    --job results --run-id 77 --run-attempt 2 \
    --directory "$root/outside/livepatch-results-77-2.ABC123"
  [[ -d $root/outside/livepatch-results-77-2.ABC123 ]]

  mkdir -- "$root/actual-root"
  ln -s -- "$root/actual-root" "$root/root-link"
  expect_workspace_refusal symlink-root prepare --root "$root/root-link" \
    --job discover --run-id 77 --run-attempt 2

  [[ $hash == "$(find "$legacy" -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum)" ]]
}

failure_diagnostics_interface() {
  local name root kept diag status relative digest
  for name in complete stdout double-quoted legacy-builder mixed-open-double mixed-open-single \
    missing-close empty-single empty-double trailing-record ambiguous-mixed nonselected \
    missing-record malformed ambiguous dependency symlink-dir \
    noncanonical unavailable symlink-file escape missing-primary identity size files long-budget collection-error; do
    root="$work/diagnostics-$name"
    kept="$root/failed-build"
    diag="$root/diagnostics"
    make_fixture "$root"
    mkdir -p -- "$kept/tmp/cache/tmp/output/fs/nfsd" "$kept/src/include/linux" \
      "$root/tools/livepatch"
    install_capture_nix "$root"
    cat >"$root/tools/livepatch/discover.sh" <<EOF_DISCOVER
#!$bash_path
set -euo pipefail
while ((\$#)); do
  case \$1 in
    --input) input=\$2; shift 2 ;;
    --plan) plan=\$2; shift 2 ;;
    --matrix) matrix=\$2; shift 2 ;;
    *) exit 2 ;;
  esac
done
cp -- "\$input" "\$plan"
printf '{}\n' >"\$matrix"
EOF_DISCOVER
    cat >"$root/tools/livepatch/verify.sh" <<EOF_VERIFY
#!$bash_path
printf 'unexpected verification\n' >"$root/verify-called"
exit 99
EOF_VERIFY
    chmod +x "$root/tools/livepatch/discover.sh" "$root/tools/livepatch/verify.sh"
    cp -- "$root/producer/lib/modules/$module_name.ko" "$kept/$module_name.ko"
    cp -- "$root/producer/share/vpsadminos-livepatch/inspection.json" "$kept/inspection.json"
    printf '{"schemaVersion":1,"matches":false,"mismatches":{"imports":{}}}\n' >"$kept/closure.json"
    printf 'fs/nfsd/nfs4state.o\n' >"$kept/tmp/cache/tmp/changed_objs"
    printf 'diff object bytes\n' >"$kept/tmp/cache/tmp/output/fs/nfsd/nfs4state.o"
    printf 'private environment sentinel\n' >"$kept/environment-secret"
    printf 'bounded build log\n' >"$kept/tmp/cache/build.log"
    for relative in tmp/cache/tmp/Module.symvers tmp/cache/tmp/target-Module.symvers \
      tmp/cache/tmp/dependency-Module.symvers src/Module.symvers; do
      printf 'exact provider table\n' >"$kept/$relative"
    done
    printf 'generated header\n' >"$kept/src/include/linux/vpsadminos-livepatch-build.h"
    case $name in
      symlink-dir) mv -- "$kept" "$kept.real"; ln -s -- "$kept.real" "$kept" ;;
      noncanonical) kept="$kept/../failed-build" ;;
      unavailable) kept="$root/absent-build" ;;
      symlink-file) rm -- "$kept/$module_name.ko"; ln -s -- "$root/producer/lib/modules/$module_name.ko" "$kept/$module_name.ko" ;;
      escape) printf '../../environment-secret.o\n' >"$kept/tmp/cache/tmp/changed_objs" ;;
      missing-primary) rm -- "$kept/closure.json" ;;
      identity) jq '.module.name = "lp_unrelated"' "$kept/inspection.json" >"$root/inspection.next"; mv -- "$root/inspection.next" "$kept/inspection.json" ;;
      size) truncate -s 134217729 "$kept/tmp/cache/build.log" ;;
      files)
        : >"$kept/tmp/cache/tmp/changed_objs"
        for ((i=0; i<70; i++)); do
          printf 'fs/nfsd/object%s.o\n' "$i" >>"$kept/tmp/cache/tmp/changed_objs"
          printf 'diff\n' >"$kept/tmp/cache/tmp/output/fs/nfsd/object$i.o"
        done
        ;;
      long-budget)
        # Legal near-1024-byte paths can overflow a detailed receipt even
        # while the copied primary data fits its reserved byte budget.
        local component tail prefix
        component=$(printf '%0200d' 0)
        tail=$(printf '%0180d' 0)
        prefix="$component/$component/$component/$component"
        mkdir -p -- "$kept/tmp/cache/tmp/output/$prefix"
        : >"$kept/tmp/cache/tmp/changed_objs"
        for ((i=0; i<64; i++)); do
          relative="$prefix/object$i-$tail.o"
          ((${#relative} >= 990 && ${#relative} <= 1024))
          printf '%s\n' "$relative" >>"$kept/tmp/cache/tmp/changed_objs"
          printf 'diff\n' >"$kept/tmp/cache/tmp/output/$relative"
        done
        truncate -s 134080000 "$kept/$module_name.ko"
        digest=$(sha256sum "$kept/$module_name.ko" | cut -d' ' -f1)
        jq --arg hash "$digest" '.module.sha256 = $hash' "$kept/inspection.json" >"$root/inspection.next"
        mv -- "$root/inspection.next" "$kept/inspection.json"
        ;;
    esac
    status=0
    (
      cd "$root"
      export PATH="$root/bin:$PATH" FAKE_SOURCE_REVISION=$source_revision
      export FAKE_PRODUCER="$root/producer" FAKE_DERIVER=$deriver
      export FAKE_FAILURE_MODE=$name FAKE_KEPT_DIR="$kept" FAKE_DIAG="$diag"
      export FAKE_NIX_CALLS="$root/nix-called"
      [[ $name != stdout ]] || export FAKE_STDOUT_ON_FAILURE=true
      [[ $name != collection-error ]] || export FAKE_COLLECTION_FAILURE=true
      "$bash_path" "$capture_script" --plan "$root/plan.json" \
        --output "$root/capture.json" --evidence-dir "$root/evidence" --diagnostics-dir "$diag"
    ) >"$root/capture.stdout" 2>"$root/capture.stderr" || status=$?
    [[ $status -eq 42 && ! -e "$root/capture.json" && ! -e "$root/verify-called" ]]
    [[ $(grep -c '^build ' "$root/nix-called") -eq 1 ]]
    [[ -d "$kept" || $name == unavailable ]]
    if [[ $name == collection-error ]]; then
      [[ -f "$diag/artifact" ]]
      continue
    fi
    jq -e --arg source "$source_revision" --arg release "$release" --arg drv "$deriver" \
      --arg output "$root/producer" \
      '.buildExit == 42 and .sourceRevision == $source and .release == $release
        and .selected.drvPath == $drv and .selected.outputPath == $output and .selected.outputs == ["out"]
        and (.selected | has("outPath") | not) and .buildCommand[-1] == ($drv + "^out")' \
      "$diag/artifact/diagnostics.json" >/dev/null
    [[ $(find "$diag/artifact" -type f | wc -l) -le 64 ]]
    [[ $(find "$diag/artifact" -type f -printf '%s\n' | awk '{n += $1} END {print n+0}') -le 134217728 ]]
    [[ $(stat -c %s -- "$diag/artifact/diagnostics.json") -le 65536 ]]
    [[ $(find "$diag/artifact" -type f ! -perm 0600 | wc -l) -eq 0 ]]
    [[ $(find "$diag/artifact" -type d ! -perm 0700 | wc -l) -eq 0 ]]
    [[ ! -e "$diag/artifact/environment-secret" && ! -e "$diag/artifact/build.stderr" \
      && ! -e "$diag/artifact/kept-directory" ]]
    if grep -F -- "$kept" "$diag/artifact/diagnostics.json"; then
      echo 'private host locator leaked into artifact receipt' >&2
      exit 1
    fi
    if [[ $name == complete || $name == stdout || $name == double-quoted || $name == legacy-builder ]]; then
      jq -e '.complete == true and .gap == ""' "$diag/artifact/diagnostics.json" >/dev/null
      for relative in "$module_name.ko" inspection.json closure.json tmp/cache/tmp/changed_objs \
        tmp/cache/tmp/output/fs/nfsd/nfs4state.o; do
        cmp -- "$kept/$relative" "$diag/artifact/$relative"
      done
      while IFS=$'\t' read -r relative digest; do
        [[ $(sha256sum "$diag/artifact/$relative" | cut -d' ' -f1) == "$digest" ]]
      done < <(jq -r '.files[] | select(.status == "copied") | [.path,.sha256] | @tsv' "$diag/artifact/diagnostics.json")
    else
      jq -e '.complete == false' "$diag/artifact/diagnostics.json" >/dev/null
      if [[ $name == long-budget ]]; then
        jq -e '.inventoryComplete == false and (.gap | contains("size limit"))' \
          "$diag/artifact/diagnostics.json" >/dev/null
        for relative in "$module_name.ko" inspection.json closure.json tmp/cache/tmp/changed_objs; do
          cmp -- "$kept/$relative" "$diag/artifact/$relative"
        done
      fi
    fi
  done
}

workflow_interface() {
  local capture_line coverage_line field job publish_line upload_line

  [[ $(grep -Fc 'if ! git cat-file -e "$base^{commit}" 2>/dev/null; then' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'git fetch --no-tags --depth=1 origin "$base"' "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'git cat-file -e "$base^{commit}"' "$workflow") -eq 2 ]]
  for field in event base head sourceRevision changedPathsSha256; do
    [[ $(grep -Fc "${field}: \$${field}" "$workflow") -eq 1 ]]
  done
  [[ $(grep -Fc 'tools/livepatch/ci-workspace.sh prepare' "$workflow") -eq 5 ]]
  [[ $(grep -Fc 'tools/livepatch/ci-workspace.sh cleanup' "$workflow") -eq 5 ]]
  [[ $(grep -Fc -- '--directory "$LIVEPATCH_CI_WORKSPACE"' "$workflow") -eq 5 ]]
  [[ $(grep -Fc 'id: workspace' "$workflow") -eq 5 ]]
  for job in discover capture qualify; do
    [[ $(grep -Fc "LIVEPATCH_CI_JOB: $job" "$workflow") -eq 2 ]]
  done
  [[ $(grep -Fc 'LIVEPATCH_CI_JOB: results' "$workflow") -eq 4 ]]
  if grep -Eq '\$RUNNER_TEMP/livepatch-(discovery|input|capture|results)|\$\{\{ runner[.]temp \}\}/livepatch-(discovery|input|capture|results)' \
    "$workflow"; then
    echo 'workflow retains an active fixed livepatch scratch path' >&2
    exit 1
  fi

  [[ $(grep -Fc 'uses: ./.github/actions/prepare-test-state' "$workflow") -eq 2 ]]
  [[ $(grep -Fc 'uses: ./.github/actions/cleanup-test-state' "$workflow") -eq 2 ]]
  [[ $(grep -Fc 'LIVEPATCH_PROFILE_STATE: ${{ steps.prepare-profile.outputs.state-directory }}/profile' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'path: ${{ steps.prepare-profile.outputs.state-directory }}/profile' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'state-directory: ${{ steps.prepare-profile.outputs.state-directory }}' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'steps.cleanup-profile.outcome == '\''success'\''' "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'steps.upload-result.outcome == '\''success'\''' "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'TEST_RUNNER_STATE_DIR: ${{ steps.prepare-tests.outputs.state-directory }}' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'state-directory: ${{ steps.prepare-tests.outputs.state-directory }}' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'prepare-outcome: ${{ steps.prepare-tests.outcome }}' "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'test-outcome: ${{ steps.run-tests.outcome }}' "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'upload-outcome: ${{ steps.upload-test-logs.outcome }}' "$workflow") -eq 1 ]]
  [[ $(grep -Ec '^[[:space:]]*path: \$\{\{ steps[.]workspace[.]outputs[.]directory \}\}$' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Ec '^[[:space:]]*path: \$\{\{ steps[.]workspace[.]outputs[.]directory \}\}/capture$' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Ec '^[[:space:]]*path: \$\{\{ steps[.]workspace[.]outputs[.]directory \}\}/results$' \
    "$workflow") -eq 2 ]]

  capture_line=$(grep -nF 'name: Capture one dynamic producer identity set' \
    "$workflow" | cut -d: -f1)
  publish_line=$(grep -nF 'name: Publish and prove captured producer closures' \
    "$workflow" | cut -d: -f1)
  coverage_line=$(grep -nF 'name: Decide ordinary workload coverage from exact tuples' \
    "$workflow" | cut -d: -f1)
  upload_line=$(grep -nF 'name: Upload captured modules and realization evidence' \
    "$workflow" | cut -d: -f1)
  [[ -n "$capture_line" && -n "$publish_line" && -n "$coverage_line" && -n "$upload_line" ]]
  ((capture_line < publish_line && publish_line < coverage_line && coverage_line < upload_line))
  local diagnostics_line cleanup_line
  diagnostics_line=$(grep -nF 'name: Upload failed producer diagnostics' "$workflow" | cut -d: -f1)
  cleanup_line=$(grep -nF 'name: Cleanup livepatch capture workspace' "$workflow" | cut -d: -f1)
  ((capture_line < diagnostics_line && diagnostics_line < publish_line && upload_line < cleanup_line))
  [[ $(grep -Fc -- '--diagnostics-dir "$LIVEPATCH_CI_WORKSPACE/diagnostics"' "$workflow") -eq 1 ]]
  [[ $(grep -Fc "if: \${{ failure() && steps.capture.outcome == 'failure' }}" "$workflow") -eq 1 ]]
  [[ $(grep -Fc "steps.upload-diagnostics.outcome == 'success'" "$workflow") -eq 1 ]]
  local condition capture_outcome upload_outcome actual expected
  condition=$(sed -n "$((cleanup_line + 2))p" "$workflow")
  [[ $condition == *"((steps.capture.outcome != 'failure' && steps.capture.outcome != 'cancelled') || steps.upload-diagnostics.outcome == 'success')"* ]]
  condition=${condition#*\$\{\{ }
  condition=${condition% \}\}}
  condition=${condition/always()/1 == 1}
  condition=${condition/steps.workspace.outcome/\"success\"}
  for capture_outcome in success skipped failure cancelled; do
    for upload_outcome in success failure cancelled skipped; do
      actual=${condition//steps.capture.outcome/\"$capture_outcome\"}
      actual=${actual//steps.upload-diagnostics.outcome/\"$upload_outcome\"}
      expected=true
      if [[ $capture_outcome == failure || $capture_outcome == cancelled ]]; then
        [[ $upload_outcome == success ]] || expected=false
      fi
      if eval "[[ $actual ]]"; then
        [[ $expected == true ]]
      else
        [[ $expected == false ]]
      fi
    done
  done
  [[ $(grep -Fc 'path: ${{ steps.workspace.outputs.directory }}/diagnostics/artifact' "$workflow") -eq 1 ]]
  # The failure-only upload never changes failed capture into success. Default
  # success() still excludes cache publication, coverage and success artifacts.
  [[ $(sed -n "${capture_line},${publish_line}p" "$workflow" | grep -c 'continue-on-error') -eq 0 ]]
  [[ $(grep -Fc 'expected_members=$(jq -er '"'"'.counts.capturedMembers'"'"' "$capture")' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'jq -er '"'"'.sets[].members[].identity.producer'"'"' "$capture"' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'jq -er '"'"'.sets[].members[].audit.requisites[]'"'"' "$capture"' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'nix-store --query --requisites "${producers[@]}"' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'nix-copy-closure --to push@cache.int.vpsadminos.org "${producers[@]}"' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'sudo push-ci-generation "$branch" "$producer"' \
    "$workflow") -eq 1 ]]
  [[ $(grep -Fc "nix store verify \\" "$workflow") -eq 1 ]]
  [[ $(grep -Fc "nix store dump-path \\" "$workflow") -eq 1 ]]
  [[ $(grep -Fc 'nix store dump-path "$producer"' "$workflow") -eq 1 ]]
}

capture_interface
failure_diagnostics_interface
run_profile_interface
ci_workspace_interface
workflow_interface

echo "livepatch capture verifier matrix passed"
