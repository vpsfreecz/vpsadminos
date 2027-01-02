#!/usr/bin/env bash

set -euo pipefail
export LC_ALL=C

usage() {
  echo "usage: $0 SOURCE_ROOT LIVEPATCH_CI_TOOLS" >&2
  exit 2
}

fail() {
  printf 'ci-tool-closure test: %s\n' "$*" >&2
  exit 1
}

[[ $# -eq 2 ]] || usage
source_root=$1
livepatch_ci_tools=$2
bash_path=${BASH:?}
[[ -d "$source_root" ]] || usage
[[ -d "$livepatch_ci_tools/bin" ]] || usage
[[ -x "$bash_path" ]] || fail "current Bash is not executable: $bash_path"
inventory=$source_root/tools/livepatch/ci-tool-closure.tsv
prepare=$source_root/tools/livepatch/prepare-ci-tools.sh
ci_workspace=$source_root/tools/livepatch/ci-workspace.sh
run_profile=$source_root/tools/livepatch/run-profile.sh
result_verifier=$source_root/tools/livepatch/verify.sh
target_compatibility_transformer=$source_root/tools/livepatch/apply-ordinary-target-compatibility.sh
target_compatibility_registry=$source_root/tests/test-configs/livepatch-regression-target-compatibility.json
test_runner=$source_root/test-runner.sh
workflow=$source_root/.github/workflows/livepatch.yml
main_workflow=$source_root/.github/workflows/ci.yml
qualification_workflow=$source_root/.github/workflows/livepatch-qualification.yml
docs_workflow=$source_root/.github/workflows/livepatch-docs.yml
osvm_machine=$source_root/osvm/lib/osvm/machine.rb
osvm_shared_dir=$source_root/osvm/lib/osvm/shared_dir.rb
test_runner_executor=$source_root/test-runner/lib/test-runner/executor.rb
test_runner_script=$source_root/test-runner/lib/test-runner/test_script.rb
[[ -f "$inventory" && -x "$prepare" && -x "$ci_workspace" && -x "$run_profile" &&
  -x "$result_verifier" && -x "$target_compatibility_transformer" &&
  -f "$target_compatibility_registry" &&
  -x "$test_runner" && -f "$workflow" && -f "$main_workflow" &&
  -f "$qualification_workflow" && -f "$docs_workflow" && -f "$osvm_machine" &&
  -f "$osvm_shared_dir" && -f "$test_runner_executor" && -f "$test_runner_script" ]] || usage
"$bash_path" -n "$test_runner"
"$bash_path" -n "$ci_workspace"
"$bash_path" -n "$target_compatibility_transformer"

work=$(mktemp -d "${TMPDIR:-/tmp}/livepatch-ci-tool-test.XXXXXX")
cleanup() {
  rm -rf -- "$work"
}
trap cleanup EXIT HUP INT TERM

extract_event_list() {
  local file=$1
  local event=$2
  local key=$3

  awk -v event="$event" -v key="$key" '
    $0 == "  " event ":" { in_event = 1; next }
    in_event && /^  [[:alnum:]_-]+:/ { exit }
    in_event && $0 == "    " key ":" { in_list = 1; next }
    in_list && /^      - / {
      value = $0
      sub(/^      - /, "", value)
      if (value ~ /^'\''.*'\''$/ || value ~ /^".*"$/) {
        value = substr(value, 2, length(value) - 2)
      }
      print value
      next
    }
    in_list { exit }
  ' "$file"
}

extract_job() {
  local file=$1
  local job=$2

  awk -v job="$job" '
    $0 == "  " job ":" { in_job = 1 }
    in_job && $0 != "  " job ":" && /^  [[:alnum:]_-]+:/ { exit }
    in_job { print }
  ' "$file"
}

path_matches() {
  local path=$1
  shift
  local pattern

  for pattern in "$@"; do
    # Patterns are intentionally expanded as shell globs.
    # shellcheck disable=SC2053
    if [[ $path == $pattern ]]; then
      return 0
    fi
  done
  return 1
}

change_matches() {
  local patterns_name=$1
  shift
  local -n patterns=$patterns_name
  local path

  for path in "$@"; do
    if path_matches "$path" "${patterns[@]}"; then
      return 0
    fi
  done
  return 1
}

expect_match() {
  local name=$1
  local patterns_name=$2
  shift 2

  change_matches "$patterns_name" "$@" || fail "trigger case did not match: $name"
}

expect_no_match() {
  local name=$1
  local patterns_name=$2
  shift 2

  if change_matches "$patterns_name" "$@"; then
    fail "excluded trigger case matched: $name"
  fi
}

expected_qualification_paths=$work/expected-qualification-paths
cat >"$expected_qualification_paths" <<'EOF'
.gitattributes
.github/workflows/livepatch.yml
.github/workflows/livepatch-qualification.yml
flake.nix
flake.lock
nix/flake/**
libosctl/**
os/default.nix
os/configs/qemu.nix
os/configs/tests.nix
os/livepatches/**
os/modules/config/kernel*.nix
os/modules/module-list.nix
os/modules/nixos-modules.nix
os/modules/os-modules.nix
os/modules/services/livepatches/**
os/modules/system/boot/qemu.nix
os/overlays/**
os/packages/kpatch-build/**
os/packages/linux/**
os/packages/livepatch-module/**
os/packages/ruby-source-gem-config.nix
os/packages/ruby/**
os/packages/zfs/**
osvm/**
test-runner.sh
tests/all-tests.nix
tests/make-template.nix
tests/make-test.nix
tests/test-configs/ci.nix
tests/test-configs/livepatch-regression.nix
tests/test-configs/livepatch-regression-target-compatibility.json
tests/configs/vpsadminos/base.nix
tests/configs/vpsadminos/livepatch*.nix
tests/machines/vpsadminos/**
tests/suite/kernel/livepatch*.nix
tests/suite/kernel/livepatch*/**
tools/livepatch/**
EOF

expected_docs_paths=$work/expected-docs-paths
cat >"$expected_docs_paths" <<'EOF'
.github/workflows/livepatch-docs.yml
docs/os/livepatches/**
skills/manage-livepatch/**
mkdocs.yml
Makefile
EOF

actual_qualification_paths=$work/actual-qualification-paths
actual_docs_push_paths=$work/actual-docs-push-paths
actual_docs_pull_request_paths=$work/actual-docs-pull-request-paths
extract_event_list "$qualification_workflow" push paths >"$actual_qualification_paths"
extract_event_list "$docs_workflow" push paths >"$actual_docs_push_paths"
extract_event_list "$docs_workflow" pull_request paths >"$actual_docs_pull_request_paths"
cmp -- "$expected_qualification_paths" "$actual_qualification_paths"
cmp -- "$expected_docs_paths" "$actual_docs_push_paths"
cmp -- "$expected_docs_paths" "$actual_docs_pull_request_paths"

[[ $(extract_event_list "$qualification_workflow" push branches) == '**' ]] ||
  fail 'qualification branch selector changed'
[[ $(grep -Ec '^  (push|workflow_dispatch):$' "$qualification_workflow") -eq 2 ]] ||
  fail 'qualification event set changed'
[[ $(grep -Ec '^  pull_request:$' "$qualification_workflow") -eq 0 ]] ||
  fail 'qualification workflow gained a pull-request trigger'
[[ $(grep -Ec '^  workflow_call:$' "$workflow") -eq 1 ]] ||
  fail 'reusable workflow-call trigger changed'
[[ $(grep -Ec '^  (push|pull_request|workflow_dispatch):$' "$workflow") -eq 0 ]] ||
  fail 'reusable workflow gained a direct trigger'
[[ $(grep -Ec '^  (push|pull_request):$' "$docs_workflow") -eq 2 ]] ||
  fail 'documentation event set changed'
[[ $(grep -Ec '^  workflow_dispatch:$' "$docs_workflow") -eq 0 ]] ||
  fail 'documentation workflow gained a dispatch trigger'
[[ $(grep -Fc 'group: livepatch-qualification-${{ github.ref }}' "$qualification_workflow") -eq 1 ]] ||
  fail 'qualification concurrency group changed'
[[ $(grep -Fc 'cancel-in-progress: true' "$qualification_workflow") -eq 1 ]] ||
  fail 'qualification cancellation policy changed'

capture_job=$work/capture-job.yml
qualify_job=$work/qualify-job.yml
affected_job=$work/affected-job.yml
results_job=$work/results-job.yml
qualify_matrix_source="      matrix: \${{ fromJSON(needs.discover.outputs.matrix) }}"
results_directory_argument="--results-dir \"\$LIVEPATCH_CI_WORKSPACE/results\""
extract_job "$workflow" capture >"$capture_job"
extract_job "$workflow" qualify >"$qualify_job"
extract_job "$workflow" affected-regression >"$affected_job"
extract_job "$workflow" results >"$results_job"
for job in "$capture_job" "$qualify_job"; do
  [[ $(grep -Fc "    if: \${{ needs.discover.outputs.selected-sets != '0' }}" "$job") -eq 1 ]] ||
    fail 'zero selection no longer skips capture/qualification'
done
[[ $(grep -Fc "    if: \${{ needs.capture.outputs.workload-selected-sets != '0' }}" "$affected_job") -eq 1 ]] ||
  fail 'zero ordinary subset no longer skips affected regression'
[[ $(grep -Ec '^      fail-fast: false$' "$qualify_job") -eq 1 ]] ||
  fail 'qualification matrix must keep later rows schedulable'
[[ $(grep -Ec '^      max-parallel:' "$qualify_job") -eq 0 ]] ||
  fail 'qualification matrix regained a global parallel cap'
[[ $(grep -Fc "$qualify_matrix_source" "$qualify_job") -eq 1 ]] ||
  fail 'qualification matrix source changed'
[[ $(grep -Ec '^    continue-on-error: false$' "$qualify_job") -eq 1 ]] ||
  fail 'qualification row failure policy changed'
[[ $(grep -Ec '^      fail-fast: false$' "$affected_job") -eq 1 ]] ||
  fail 'affected regression matrix must keep later rows schedulable'
[[ $(grep -Ec '^      max-parallel:' "$affected_job") -eq 0 ]] ||
  fail 'affected regression matrix must use default runner scheduling'
[[ $(grep -Fxc '      TEST_STATE_ORDINARY_ROW: o${{ strategy.job-index }}' "$affected_job") -eq 1 ]] ||
  fail 'affected regression matrix must scope test state to each job index'
[[ $(grep -Fc "    if: \${{ always() && needs.discover.outputs.selected-sets != '0' }}" "$results_job") -eq 1 ]] ||
  fail 'result closure no longer runs after qualification failure'
[[ $(grep -Ec '^      - qualify$' "$results_job") -eq 1 ]] ||
  fail 'result closure no longer waits for qualification'
[[ $(grep -Fc -- "$results_directory_argument" "$results_job") -eq 1 ]] ||
  fail 'result count-closure invocation changed'
[[ $(grep -Fc 'tools/livepatch/apply-ordinary-target-compatibility.sh' "$affected_job") -eq 1 ]] ||
  fail 'affected regression target compatibility transformation changed'
[[ $(grep -Fc './test-runner.sh ls' "$affected_job") -eq 1 ]] ||
  fail 'affected regression selection preflight changed'

# Each exact binding belongs to its own step env, never a job/global env.
ordinary_build_roots_valid() {
  [[ $(grep -Fc 'TEST_RUNNER_CI_BUILD_ROOT' "$1") -eq 2 ]] || return 1
  awk '
    function finish() {
      if (wanted) {
        seen++
        if (envs != 1 || bindings != 1) bad = 1
      }
    }
    /^      - / {
      finish()
      wanted = ($0 == "      - name: Verify capture and count-close ordinary CI" ||
                $0 == "      - name: Run ordinary CI with the captured stack active")
      envs = 0; bindings = 0; in_env = 0
      next
    }
    /^        env:$/ { in_env = 1; if (wanted) envs++; next }
    /^        [^ ]/ { in_env = 0 }
    /TEST_RUNNER_CI_BUILD_ROOT/ {
      if (!wanted || !in_env || $0 != "          TEST_RUNNER_CI_BUILD_ROOT: ${{ steps.workspace.outputs.directory }}") bad = 1
      bindings++
    }
    END { finish(); if (seen != 2 || bad) exit 1 }
  ' "$2"
}
ordinary_build_roots_valid "$workflow" "$affected_job" ||
  fail 'ordinary list/run step build-root bindings changed'
[[ $(grep -Fc -- '--test-config tests/test-configs/livepatch-regression.nix' "$affected_job") -eq 2 ]] ||
  fail 'affected regression test configuration is not shared by list and test'
[[ $(grep -Fc -- '-t ci' "$affected_job") -eq 2 ]] ||
  fail 'affected regression ci filter is not shared by list and test'
[[ $(grep -Fc -- '-l livepatch-regression=eligible' "$affected_job") -eq 2 ]] ||
  fail 'affected regression eligibility filter is not shared by list and test'
# The dollar expression is the literal workflow shell variable under test.
# shellcheck disable=SC2016
[[ $(grep -Ec '^[[:space:]]{12}"\$pattern"( \\)?$' "$affected_job") -eq 2 ]] ||
  fail 'affected regression does not pass one shared pattern to list and test'
[[ $(grep -Fc -- '--jobs auto' "$affected_job") -eq 1 ]] ||
  fail 'affected regression automatic job scheduling changed'
[[ $(grep -Fc 'ordinary-ci-selection-comparison.json' "$affected_job") -eq 2 ]] ||
  fail 'affected regression selection comparison evidence changed'
grep -Fq 'File.fnmatch?(pattern, path, File::FNM_EXTGLOB)' "$test_runner_script" ||
  fail 'TestRunner brace-pattern matching contract changed'

jq -e '
  .schemaVersion == 1
  and (.targets | type == "array" and length == 2)
  and .targets[0].targetId == "configured-6-12-48-4f21727cba98"
  and .targets[0].exclusions == [
    {
      path: "kernel/vpsadminos#misc-attrs",
      reason: "target-prerequisite:native-idmapped-file-attributes"
    },
    {
      path: "zfs/mmap-write-truncate",
      reason: "target-prerequisite:zfs-mmap-write-truncate-helper"
    },
    {
      path: "zfs/block-cloning-corruption",
      reason: "target-prerequisite:zfs-block-cloning"
    }
  ]
  and .targets[1] == {
    targetId: "configured-6-12-48-6847b258af51",
    exclusions: [
      {
        path: "zfs/mmap-write-truncate",
        reason: "target-prerequisite:zfs-mmap-write-truncate-helper"
      },
      {
        path: "kernel/vpsadminos#misc-attrs-native",
        reason: "target-scope:native-idmapped-file-attributes"
      },
      {
        path: "zfs/block-cloning-corruption#clone",
        reason: "target-scope:zfs-enabled-block-cloning"
      },
      {path: "docker/arch#latest", reason: "target-scope:arch-alpm-landlock"},
      {path: "incus/arch#latest", reason: "target-scope:arch-alpm-landlock"},
      {path: "podman/arch#latest", reason: "target-scope:arch-alpm-landlock"}
    ]
  }
' "$target_compatibility_registry" >/dev/null

compatibility_work=$work/ordinary-target-compatibility
mkdir "$compatibility_work"
compatibility_capture=$compatibility_work/capture.json
compatibility_inventory=$compatibility_work/inventory.json
compatibility_output=$compatibility_work/output.json
jq -n '{
  schemaVersion: 1,
  sets: [{
    id: "test-set",
    members: [{identity: {targetId: "configured-6-12-48-4f21727cba98"}}]
  }]
}' >"$compatibility_capture"
jq -n '[
  {path: "kernel/vpsadminos#misc-attrs", status: "eligible", reason: "eligible"},
  {path: "zfs/mmap-write-truncate", status: "eligible", reason: "eligible"},
  {path: "zfs/block-cloning-corruption", status: "eligible", reason: "eligible"}
] + [range(0; 287) | {
  path: "synthetic/eligible-\(.)", status: "eligible", reason: "eligible"
}] + [range(0; 28) | {
  path: "synthetic/excluded-\(.)", status: "excluded", reason: "no-vpsadminos"
}]' >"$compatibility_inventory"
jq -e '
  length == 318
  and ([.[] | select(.status == "eligible")] | length) == 290
  and ([.[] | select(.status == "excluded")] | length) == 28
' "$compatibility_inventory" >/dev/null
env PATH="$livepatch_ci_tools/bin:$PATH" "$bash_path" "$target_compatibility_transformer" \
  --capture "$compatibility_capture" \
  --set-id test-set \
  --inventory "$compatibility_inventory" \
  --registry "$target_compatibility_registry" \
  --output "$compatibility_output"
jq -e '
  length == 318
  and ([.[] | select(.status == "eligible")] | length) == 287
  and ([.[] | select(.status == "excluded")] | length) == 31
  and ([.[] | select(
    .path == "kernel/vpsadminos#misc-attrs"
    and .status == "excluded"
    and .reason == "target-prerequisite:native-idmapped-file-attributes"
  )] | length) == 1
  and ([.[] | select(
    .path == "zfs/mmap-write-truncate"
    and .status == "excluded"
    and .reason == "target-prerequisite:zfs-mmap-write-truncate-helper"
  )] | length) == 1
  and ([.[] | select(
    .path == "zfs/block-cloning-corruption"
    and .status == "excluded"
    and .reason == "target-prerequisite:zfs-block-cloning"
  )] | length) == 1
' "$compatibility_output" >/dev/null
jq -e --slurpfile before "$compatibility_inventory" '
  length == ($before[0] | length)
  and ([.[].path] == [$before[0][].path])
' "$compatibility_output" >/dev/null

current_capture=$compatibility_work/current-capture.json
current_inventory=$compatibility_work/current-inventory.json
current_output=$compatibility_work/current-output.json
jq '.sets[0].members[0].identity.targetId = "configured-6-12-48-6847b258af51"' \
  "$compatibility_capture" >"$current_capture"
jq -n '[
  "kernel/vpsadminos#misc-attrs-native", "kernel/vpsadminos#misc-attrs-zfs",
  "zfs/mmap-write-truncate", "zfs/block-cloning-corruption#clone",
  "zfs/block-cloning-corruption#tank", "docker/arch#latest", "incus/arch#latest",
  "podman/arch#latest", "kernel/misc#misc-attrs", "synthetic/eligible"
] | map({path: ., status: "eligible", reason: "eligible"})
  + [{path: "synthetic/excluded", status: "excluded", reason: "no-vpsadminos"}]
' >"$current_inventory"
env PATH="$livepatch_ci_tools/bin:$PATH" "$bash_path" "$target_compatibility_transformer" \
  --capture "$current_capture" \
  --set-id test-set \
  --inventory "$current_inventory" \
  --registry "$target_compatibility_registry" \
  --output "$current_output"
jq -e --slurpfile before "$current_inventory" --slurpfile registry "$target_compatibility_registry" '
  length == 11
  and length == ($before[0] | length)
  and ([.[].path] == [$before[0][].path])
  and ([.[] | select(.status == "eligible")] | length) == 4
  and ([.[] | select(.status == "excluded")] | length) == 7
  and ([to_entries[] | select(.value != $before[0][.key])] | length) == 6
  and ([.[] | select(.reason | startswith("target-")) | {path, reason}] | sort_by(.path))
    == ($registry[0].targets[1].exclusions | sort_by(.path))
  and (all(.[] | select(.reason | startswith("target-") | not);
    . as $row | [$before[0][] | select(.path == $row.path)] == [$row]))
  and (all(["kernel/vpsadminos#misc-attrs-zfs", "zfs/block-cloning-corruption#tank"][];
    . as $control | any($before[0][]; .path == $control and .status == "eligible")))
' "$current_output" >/dev/null

no_entry_capture=$compatibility_work/no-entry-capture.json
no_entry_output=$compatibility_work/no-entry-output.json
jq '.sets[0].members[0].identity.targetId = "configured-future-target"' \
  "$compatibility_capture" >"$no_entry_capture"
env PATH="$livepatch_ci_tools/bin:$PATH" "$bash_path" "$target_compatibility_transformer" \
  --capture "$no_entry_capture" \
  --set-id test-set \
  --inventory "$compatibility_inventory" \
  --registry "$target_compatibility_registry" \
  --output "$no_entry_output"
jq -S . "$compatibility_inventory" >"$compatibility_work/no-entry-expected.json"
jq -S . "$no_entry_output" >"$compatibility_work/no-entry-actual.json"
cmp -- "$compatibility_work/no-entry-expected.json" "$compatibility_work/no-entry-actual.json"

expect_compatibility_refusal() {
  local name=$1
  local selected_capture=$2
  local selected_inventory=$3
  local selected_registry=$4
  local selected_set_id=${5:-test-set}
  local selected_output=$compatibility_work/refused-$name.json

  if env PATH="$livepatch_ci_tools/bin:$PATH" "$bash_path" "$target_compatibility_transformer" \
    --capture "$selected_capture" \
    --set-id "$selected_set_id" \
    --inventory "$selected_inventory" \
    --registry "$selected_registry" \
    --output "$selected_output" \
    >"$compatibility_work/$name.stdout" 2>"$compatibility_work/$name.stderr"; then
    fail "target compatibility transformer accepted $name"
  fi
  [[ ! -e "$selected_output" ]] || fail "target compatibility transformer retained $name output"
}

mutated_json() {
  local name=$1
  local filter=$2
  local source=$3
  local destination=$compatibility_work/$name.json

  jq "$filter" "$source" >"$destination"
  printf '%s\n' "$destination"
}

expect_compatibility_refusal malformed-capture-schema \
  "$(mutated_json malformed-capture-schema '.schemaVersion = 2' "$compatibility_capture")" \
  "$compatibility_inventory" "$target_compatibility_registry"
expect_compatibility_refusal missing-capture-set \
  "$compatibility_capture" "$compatibility_inventory" "$target_compatibility_registry" missing-set
expect_compatibility_refusal duplicate-capture-set \
  "$(mutated_json duplicate-capture-set '.sets += [.sets[0]]' "$compatibility_capture")" \
  "$compatibility_inventory" "$target_compatibility_registry"
expect_compatibility_refusal zero-target-identities \
  "$(mutated_json zero-target-identities '.sets[0].members = []' "$compatibility_capture")" \
  "$compatibility_inventory" "$target_compatibility_registry"
expect_compatibility_refusal multiple-target-identities \
  "$(mutated_json multiple-target-identities \
    '.sets[0].members += [{identity: {targetId: "configured-other-target"}}]' \
    "$compatibility_capture")" \
  "$compatibility_inventory" "$target_compatibility_registry"
expect_compatibility_refusal malformed-registry-schema \
  "$compatibility_capture" "$compatibility_inventory" \
  "$(mutated_json malformed-registry-schema '.schemaVersion = 2' "$target_compatibility_registry")"
expect_compatibility_refusal unknown-registry-key \
  "$compatibility_capture" "$compatibility_inventory" \
  "$(mutated_json unknown-registry-key '.targets[0].unknown = true' "$target_compatibility_registry")"
expect_compatibility_refusal unknown-target-reason \
  "$compatibility_capture" "$compatibility_inventory" \
  "$(mutated_json unknown-target-reason \
    '.targets[0].exclusions[0].reason = "target-prerequisite:unknown"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal duplicate-registry-path \
  "$compatibility_capture" "$compatibility_inventory" \
  "$(mutated_json duplicate-registry-path \
    '.targets[0].exclusions += [.targets[0].exclusions[0]]' \
    "$target_compatibility_registry")"
expect_compatibility_refusal duplicate-registry-target \
  "$compatibility_capture" "$compatibility_inventory" \
  "$(mutated_json duplicate-registry-target '.targets += [.targets[0]]' \
    "$target_compatibility_registry")"
expect_compatibility_refusal duplicate-inventory-path \
  "$compatibility_capture" \
  "$(mutated_json duplicate-inventory-path '. += [.[0]]' "$compatibility_inventory")" \
  "$target_compatibility_registry"
expect_compatibility_refusal missing-inventory-path \
  "$compatibility_capture" \
  "$(mutated_json missing-inventory-path \
    'map(select(.path != "kernel/vpsadminos#misc-attrs"))' "$compatibility_inventory")" \
  "$target_compatibility_registry"
expect_compatibility_refusal ineligible-mapped-path \
  "$compatibility_capture" \
  "$(mutated_json ineligible-mapped-path \
    'map(if .path == "kernel/vpsadminos#misc-attrs" then .status = "excluded" | .reason = "no-vpsadminos" else . end)' \
    "$compatibility_inventory")" \
  "$target_compatibility_registry"
expect_compatibility_refusal malformed-inventory-row \
  "$compatibility_capture" \
  "$(mutated_json malformed-inventory-row '.[0].unknown = true' "$compatibility_inventory")" \
  "$target_compatibility_registry"
expect_compatibility_refusal unsafe-inventory-path \
  "$compatibility_capture" \
  "$(mutated_json unsafe-inventory-path '.[4].path = "synthetic/unsafe*"' "$compatibility_inventory")" \
  "$target_compatibility_registry"

expect_compatibility_refusal wrong-scope-target \
  "$current_capture" "$current_inventory" \
  "$(mutated_json wrong-scope-target '.targets[1].targetId = "configured-other-target"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal wrong-scope-path \
  "$current_capture" "$current_inventory" \
  "$(mutated_json wrong-scope-path '.targets[1].exclusions[3].path = "docker/arch#other"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal wrong-scope-reason \
  "$current_capture" "$current_inventory" \
  "$(mutated_json wrong-scope-reason \
    '.targets[1].exclusions[1].reason = "target-scope:zfs-enabled-block-cloning"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal prerequisite-for-scope \
  "$current_capture" "$current_inventory" \
  "$(mutated_json prerequisite-for-scope \
    '.targets[1].exclusions[1].reason = "target-prerequisite:native-idmapped-file-attributes"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal prerequisite-for-control \
  "$current_capture" "$current_inventory" \
  "$(mutated_json prerequisite-for-control \
    '.targets[1].exclusions[0].path = "zfs/block-cloning-corruption#tank"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal native-control-substitution \
  "$current_capture" "$current_inventory" \
  "$(mutated_json native-control-substitution \
    '.targets[1].exclusions[1].path = "kernel/vpsadminos#misc-attrs-zfs"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal cloning-control-substitution \
  "$current_capture" "$current_inventory" \
  "$(mutated_json cloning-control-substitution \
    '.targets[1].exclusions[2].path = "zfs/block-cloning-corruption#tank"' \
    "$target_compatibility_registry")"
expect_compatibility_refusal combined-instead-of-split \
  "$current_capture" "$compatibility_inventory" "$target_compatibility_registry"

current_path_index=0
while IFS= read -r path; do
  for mutation in missing ineligible; do
    name=current-$mutation-$current_path_index
    if [[ $mutation == missing ]]; then
      # The dollar expression is a jq variable, not a shell expansion.
      # shellcheck disable=SC2016
      filter='map(select(.path != $path))'
    else
      # shellcheck disable=SC2016
      filter='map(if .path == $path then .status = "excluded" | .reason = "no-vpsadminos" else . end)'
    fi
    jq --arg path "$path" "$filter" "$current_inventory" >"$compatibility_work/$name.json"
    expect_compatibility_refusal "$name" "$current_capture" \
      "$compatibility_work/$name.json" "$target_compatibility_registry"
  done
  current_path_index=$((current_path_index + 1))
done < <(jq -r '.[] | select(.path != "kernel/misc#misc-attrs" and (.path | startswith("synthetic/") | not)) | .path' \
  "$current_inventory")
[[ $current_path_index -eq 8 ]] || fail 'current mapped/control refusal count changed'

compatibility_eligible=$compatibility_work/eligible-paths.txt
compatibility_selected=$compatibility_work/selected-paths.txt
jq -r '.[] | select(.status == "eligible") | .path' "$compatibility_output" \
  | LC_ALL=C sort >"$compatibility_eligible"
mapfile -t compatibility_paths <"$compatibility_eligible"
compatibility_pattern=$(IFS=,; printf '{%s}' "${compatibility_paths[*]}")
[[ "$compatibility_pattern" == \{*\} ]] || fail 'selection pattern is not brace-delimited'
compatibility_pattern_body=${compatibility_pattern:1:${#compatibility_pattern}-2}
IFS=, read -r -a compatibility_round_trip <<<"$compatibility_pattern_body"
printf '%s\n' "${compatibility_round_trip[@]}" | LC_ALL=C sort >"$compatibility_selected"
cmp -- "$compatibility_eligible" "$compatibility_selected"
[[ ${#compatibility_round_trip[@]} -eq 287 ]] || fail 'selection pattern count changed'

jq -r '.[] | select(.status == "eligible") | .path' "$current_output" \
  | LC_ALL=C sort >"$compatibility_eligible"
mapfile -t compatibility_paths <"$compatibility_eligible"
compatibility_pattern=$(IFS=,; printf '{%s}' "${compatibility_paths[*]}")
[[ "$compatibility_pattern" == \{*\} ]] || fail 'current selection pattern is not brace-delimited'
compatibility_pattern_body=${compatibility_pattern:1:${#compatibility_pattern}-2}
IFS=, read -r -a compatibility_round_trip <<<"$compatibility_pattern_body"
printf '%s\n' "${compatibility_round_trip[@]}" | LC_ALL=C sort >"$compatibility_selected"
cmp -- "$compatibility_eligible" "$compatibility_selected"
[[ ${#compatibility_round_trip[@]} -eq 4 ]] || fail 'current selection pattern count changed'

campaign_plan=$work/campaign-plan.json
campaign_full=$work/campaign-full
jq -n '
  ["aged-transition", "busy-transition", "failure-recovery", "lifecycle"] as $roles
  | [$roles[] | {
      rowId: ("generic-" + .), setId: "test-set", profileId: ("set/vendor-" + .),
      role: ., scope: "set", oracleIds: [], oracleShard: "none",
      validator: "builtin/generic-livepatch-safety-v1", template: "kernel/livepatch-set",
      timeoutClass: "synthetic", expectedOutcome: "success", runnerClass: "amd-livepatch",
      supported: true, platform: {id: "amd", runnerClass: "amd-livepatch", supported: true}
    }] as $generic
  | ["one", "two"] | map({id: ("oracle-" + .), fixId: ., scope: "fix", role: "operation-safety",
      platforms: ["amd"], testAdapter: "fixture.nix", validator: "fixture.sh"}) as $oracles
  | {
      schemaVersion: 1, dormant: false, system: "x86_64-linux", sourceRevision: "synthetic",
      selectedSets: 1, releases: [{release: "test-set"}],
      sets: [{id: "test-set", tipRelease: "test-set", kernelVersion: "synthetic",
        targetRequirements: {kernelVersion: "synthetic", kernelBuildRevision: 1,
          mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"},
        members: [{release: "test-set", kernelVersion: "synthetic", producerAttr: "fixture"}],
        oracleIds: ($oracles | map(.id)), oracles: $oracles}],
      rows: ($generic + [$oracles[] | . as $oracle | $generic[0] + $oracle + {
        rowId: ("row-" + .fixId), profileId: ("fix/" + .fixId + "/" + .id),
        oracleIds: [.id], oracleShard: .id, platformId: "amd", template: "kernel/livepatch-fix"}]),
      counts: {catalogReleases: 1, normalizedReleases: 1, plannedMembers: 1,
        requiredProfilePlatformTuples: 4, activeOracles: 2, coverageTuples: 2, plannedRows: 6, matrixRows: 6}
    }
  | .matrix.include = [.rows[] | {rowId, setId, profileId, runnerClass, timeoutClass, expectedOutcome}]
  | .coverage = [.rows[] | select(.scope == "fix") | {rowId, setId, profileId, platformId, oracleId: .id}]
' >"$campaign_plan"
mkdir -p "$campaign_full/one" "$campaign_full/two"
while IFS= read -r row; do
  row_id=$(jq -er .rowId <<<"$row")
  directory="$campaign_full/$row_id"
  if [[ "$row_id" == row-one ]]; then directory="$campaign_full/one"; fi
  if [[ "$row_id" == row-two ]]; then directory="$campaign_full/two"; fi
  mkdir -p "$directory"
  jq -n --argjson row "$row" '{
    schemaVersion: 1, rowId: $row.rowId, setId: $row.setId, profileId: $row.profileId,
    accepted: true, runnerStatus: 0,
    validator: {status: "accepted", id: $row.validator},
    semantic: (if $row.scope == "set" then {
      schemaVersion: 1, contract: "generic-livepatch-safety-v1", rowId: $row.rowId,
      setId: $row.setId, profileId: $row.profileId, role: $row.role, platform: $row.platform
    } else null end)
  }' >"$directory/result.json"
done < <(jq -c '.rows[]' "$campaign_plan")
env PATH="$livepatch_ci_tools/bin:$PATH" "$bash_path" "$result_verifier" \
  --plan "$campaign_plan" --results-dir "$campaign_full" \
  --output "$work/campaign-full.json"

expect_campaign_refusal() {
  local name=$1
  local directory=$2
  if env PATH="$livepatch_ci_tools/bin:$PATH" "$bash_path" "$result_verifier" \
    --plan "$campaign_plan" --results-dir "$directory" \
    --output "$work/campaign-$name.json" >"$work/campaign-$name.stdout" \
    2>"$work/campaign-$name.stderr"; then
    fail "result closure accepted $name receipts"
  fi
}

campaign_missing=$work/campaign-missing
cp -a "$campaign_full" "$campaign_missing"
rm "$campaign_missing/two/result.json"
expect_campaign_refusal missing "$campaign_missing"

campaign_failed=$work/campaign-failed
cp -a "$campaign_full" "$campaign_failed"
jq '.accepted = false | .runnerStatus = 1 | .validator.status = "rejected"' \
  "$campaign_failed/two/result.json" >"$work/failed-result.json"
mv "$work/failed-result.json" "$campaign_failed/two/result.json"
expect_campaign_refusal failed "$campaign_failed"

campaign_cancelled=$work/campaign-cancelled
cp -a "$campaign_full" "$campaign_cancelled"
jq '.accepted = false | .runnerStatus = 143 | .validator.status = "rejected"' \
  "$campaign_cancelled/two/result.json" >"$work/cancelled-result.json"
mv "$work/cancelled-result.json" "$campaign_cancelled/two/result.json"
expect_campaign_refusal cancelled "$campaign_cancelled"

campaign_duplicate=$work/campaign-duplicate
cp -a "$campaign_full" "$campaign_duplicate"
mkdir "$campaign_duplicate/duplicate"
cp "$campaign_duplicate/two/result.json" "$campaign_duplicate/duplicate/result.json"
expect_campaign_refusal duplicate "$campaign_duplicate"

campaign_mismatched=$work/campaign-mismatched
cp -a "$campaign_full" "$campaign_mismatched"
jq '.setId = "wrong-set"' "$campaign_mismatched/two/result.json" \
  >"$work/mismatched-result.json"
mv "$work/mismatched-result.json" "$campaign_mismatched/two/result.json"
expect_campaign_refusal mismatched "$campaign_mismatched"

# These arrays are read through the named references passed to expect_match.
# shellcheck disable=SC2034
mapfile -t qualification_paths <"$actual_qualification_paths"
# shellcheck disable=SC2034
mapfile -t docs_paths <"$actual_docs_push_paths"

expect_match framework-new-file qualification_paths \
  os/livepatches/framework/new-protocol.patch
expect_match libosctl-native qualification_paths libosctl/ext/libosctl/native.c
expect_match target-config qualification_paths os/modules/config/kernel.nix
expect_match nixos-module-registry qualification_paths os/modules/nixos-modules.nix
expect_match os-module-registry qualification_paths os/modules/os-modules.nix
expect_match producer-source qualification_paths os/packages/livepatch-module/default.nix
expect_match ruby-patch qualification_paths os/packages/ruby/namespace-support.patch
expect_match ruby-gem-config qualification_paths os/packages/ruby-source-gem-config.nix
expect_match osvm-ruby-source qualification_paths osvm/lib/osvm/machine.rb
expect_match test-profile qualification_paths tests/configs/vpsadminos/livepatch-root.nix
expect_match target-compatibility-registry qualification_paths \
  tests/test-configs/livepatch-regression-target-compatibility.json
expect_match qualification-tool qualification_paths tools/livepatch/verify.sh
expect_match rename-into-watched qualification_paths \
  docs/internal/old.nix os/livepatches/lib/new.nix
expect_match rename-out-of-watched qualification_paths \
  os/packages/linux/old.nix docs/internal/new.nix
expect_no_match target-prose qualification_paths docs/os/livepatches/process.md
expect_no_match skill-router qualification_paths skills/manage-livepatch/SKILL.md
expect_no_match unrelated-service qualification_paths osctld/lib/osctld/daemon.rb
expect_no_match unrelated-package qualification_paths os/packages/bridge/default.nix
expect_no_match unrelated-test qualification_paths tests/suite/kernel/scheduler.nix

for path in test-runner/spec/example_spec.rb test-runner/bin/test-runner \
  test-runner/lib/test-runner/executor.rb test-runner/nix/default.nix; do
  expect_no_match "runner-directory-$path" qualification_paths "$path"
  for shared_path in test-runner.sh tests/all-tests.nix \
    .github/workflows/livepatch-qualification.yml os/modules/config/kernel.nix; do
    expect_match "runner-mixed-$path-$shared_path" qualification_paths "$path" "$shared_path"
  done
done

expect_match docs-new-page docs_paths docs/os/livepatches/new-target.md
expect_match docs-router docs_paths skills/manage-livepatch/SKILL.md
expect_match docs-navigation docs_paths mkdocs.yml
expect_match docs-rename-into docs_paths docs/os/updates.md docs/os/livepatches/updates.md
expect_match docs-rename-out docs_paths docs/os/livepatches/old.md docs/os/updates.md
expect_no_match docs-producer docs_paths os/packages/livepatch-module/default.nix
expect_no_match docs-flake docs_paths flake.nix

[[ $(grep -Fl 'uses: ./.github/workflows/livepatch.yml' \
  "$source_root"/.github/workflows/*.yml | wc -l) -eq 1 ]] ||
  fail 'reusable livepatch workflow caller count changed'
grep -Fq 'uses: ./.github/workflows/livepatch.yml' "$qualification_workflow" ||
  fail 'qualification caller is missing'
if grep -Fq 'uses: ./.github/workflows/livepatch.yml' "$main_workflow"; then
  fail 'broad CI still calls livepatch qualification'
fi
if grep -Eiq '6\.12\.|nfs|release(Id)?|fix(Id)?|batch(Id)?' "$qualification_workflow"; then
  fail 'qualification caller contains release-specific policy'
fi
if grep -Eq 'livepatch\.yml|tools/livepatch|runs-on: (self-hosted|\$\{\{)' "$docs_workflow"; then
  fail 'documentation workflow gained livepatch execution or a physical runner'
fi
grep -Fxq '        run: nix shell --inputs-from . --no-update-lock-file --no-write-lock-file nixpkgs#mkdocs --command mkdocs build --strict' "$docs_workflow" ||
  fail 'strict documentation command changed'
grep -Fq '(../../docs/os/livepatches/process.md)' "$source_root/skills/manage-livepatch/SKILL.md" ||
  fail 'livepatch process route is missing'
grep -Fq '(../../docs/os/livepatches/template.md)' "$source_root/skills/manage-livepatch/SKILL.md" ||
  fail 'livepatch template route is missing'
grep -Fq '(../../docs/os/livepatches/security-backports.md#kvm-default-delivery-and-opt-in-feasibility)' \
  "$source_root/skills/manage-livepatch/SKILL.md" ||
  fail 'KVM livepatch policy route is missing'

expected=$work/expected.tsv
cat >"$expected" <<'EOF'
# scope	command	class	provider
host	bash	runner	bash
host	cat	locked	coreutils
host	chmod	locked	coreutils
host	cmp	locked	diffutils
host	cp	locked	coreutils
host	cut	locked	coreutils
host	diff	locked	diffutils
host	dirname	locked	coreutils
host	find	locked	findutils
host	git	runner	git
host	grep	locked	gnugrep
host	jq	locked	jq.bin
host	mkdir	locked	coreutils
host	mktemp	locked	coreutils
host	mv	locked	coreutils
host	nix	runner	nix
host	nix-store	runner	nix
host	readlink	locked	coreutils
host	rm	locked	coreutils
host	sha256sum	locked	coreutils
host	sort	locked	coreutils
host	tee	locked	coreutils
host	wc	locked	coreutils
EOF

sort -c "$inventory"
cmp -- "$expected" "$inventory"
[[ $(grep -Fc 'name: Prepare locked livepatch CI tools' "$workflow") -eq 5 ]] ||
  fail 'workflow setup-name count changed'
[[ $(grep -Fc 'run: tools/livepatch/prepare-ci-tools.sh' "$workflow") -eq 5 ]] ||
  fail 'workflow setup-command count changed'
profile_state_environment='LIVEPATCH_PROFILE_STATE: ${{ steps.prepare-profile.outputs.state-directory }}/profile'
profile_state_argument='--state-dir "$LIVEPATCH_PROFILE_STATE"'
profile_state_upload='path: ${{ steps.prepare-profile.outputs.state-directory }}/profile'
profile_artifact_name='name: livepatch-result-${{ matrix.rowId }}-${{ github.run_id }}-${{ github.run_attempt }}'
[[ $(grep -Fc -- 'uses: ./.github/actions/prepare-test-state' "$workflow") -eq 2 ]] ||
  fail 'workflow profile state preparation changed'
[[ $(grep -Fc -- 'uses: ./.github/actions/cleanup-test-state' "$workflow") -eq 2 ]] ||
  fail 'workflow profile state cleanup changed'
[[ $(grep -Fc -- "$profile_state_environment" "$workflow") -eq 1 ]] ||
  fail 'workflow profile state environment changed'
[[ $(grep -Fc -- "$profile_state_argument" "$workflow") -eq 1 ]] ||
  fail 'workflow profile state argument changed'
[[ $(grep -Fc -- "$profile_state_upload" "$workflow") -eq 1 ]] ||
  fail 'workflow profile state upload path changed'
[[ $(grep -Fc -- "$profile_artifact_name" "$workflow") -eq 1 ]] ||
  fail 'workflow profile artifact name changed'
[[ $(grep -Fc -- 'state-directory: ${{ steps.prepare-profile.outputs.state-directory }}' "$workflow") -eq 1 ]] ||
  fail 'workflow profile cleanup directory changed'
[[ $(grep -Fc -- 'prepare-outcome: ${{ steps.prepare-profile.outcome }}' "$workflow") -eq 1 ]] ||
  fail 'workflow profile cleanup prepare outcome changed'
[[ $(grep -Fc -- 'test-outcome: ${{ steps.run.outcome }}' "$workflow") -eq 1 ]] ||
  fail 'workflow profile cleanup test outcome changed'
[[ $(grep -Fc -- 'upload-outcome: ${{ steps.upload-result.outcome }}' "$workflow") -eq 1 ]] ||
  fail 'workflow profile cleanup upload outcome changed'
[[ $(grep -Fc -- 'profile_state_bytes=$(LC_ALL=C printf '\''%s'\'' "$LIVEPATCH_PROFILE_STATE" | wc -c)' "$workflow") -eq 1 ]] ||
  fail 'workflow profile state byte measurement changed'
[[ $(grep -Fc -- 'if ((profile_state_bytes > 63)); then' "$workflow") -eq 1 ]] ||
  fail 'workflow profile state byte admission changed'

[[ $(grep -Ec '^[[:space:]]*SOCKET_HASH_LENGTH = 16$' "$osvm_machine") -eq 1 ]] ||
  fail 'OsVm socket hash length changed'
[[ $(grep -Fc "@fs_name = 'vmSharedDir'" "$osvm_shared_dir") -eq 1 ]] ||
  fail 'OsVm default shared filesystem name changed'
[[ $(grep -Fc 'socket_path("fs-#{mount_name}.sock")' "$osvm_machine") -eq 1 ]] ||
  fail 'OsVm shared filesystem socket name changed'
[[ $(grep -Fc "File.join(state_dir, 'socks')" "$test_runner_executor") -eq 1 ]] ||
  fail 'test-runner socket directory changed'
socket_hash_length=16
filesystem_name=vmSharedDir
printf -v socket_hash '%*s' "$socket_hash_length" ''
socket_hash=${socket_hash// /x}
relative_socket="/socks/$socket_hash-fs-$filesystem_name.sock"
[[ ${#relative_socket} -eq 43 ]] || fail 'OsVm default relative socket length changed'
socket_storage_bytes=108
pathname_ceiling=$((socket_storage_bytes - 1))
[[ $pathname_ceiling -eq 107 ]] || fail 'UNIX pathname ceiling changed'
((63 + ${#relative_socket} <= pathname_ceiling)) ||
  fail 'profile state socket budget is invalid'

compact_example=/tmp/os-test-runner-123456789-43657861004-1/profile
[[ $(LC_ALL=C printf '%s' "$compact_example" | wc -c) -eq 51 ]] ||
  fail 'prepared profile state example length changed'
[[ $(LC_ALL=C printf '%s' "$compact_example$relative_socket" | wc -c) -eq 94 ]] ||
  fail 'prepared profile OsVm socket example length changed'
printf -v path_63 '%*s' 63 ''
path_63=${path_63// /x}
path_64=${path_63}x
[[ $(LC_ALL=C printf '%s' "$path_63" | wc -c) -eq 63 ]] ||
  fail '63-byte profile state fixture changed'
[[ $(LC_ALL=C printf '%s' "$path_64" | wc -c) -eq 64 ]] ||
  fail '64-byte profile state fixture changed'
(( $(LC_ALL=C printf '%s' "$path_63" | wc -c) <= 63 )) ||
  fail '63-byte profile state was refused'
if (( $(LC_ALL=C printf '%s' "$path_64" | wc -c) <= 63 )); then
  fail '64-byte profile state was accepted'
fi
[[ $(grep -Fc '"$bash_path" ./test-runner.sh test --fresh --prebuild --jobs 1' "$run_profile") -eq 1 ]] ||
  fail 'Bash-qualified test-runner invocation count changed'
[[ $(grep -Ec '^[[:space:]]*\./test-runner\.sh[[:space:]]' "$run_profile") -eq 0 ]] ||
  fail 'direct test-runner invocation remains'

fake=$work/fake
mkdir -p "$fake/runner"
while IFS=$'\t' read -r scope name class _provider; do
  [[ "$scope:$class" == host:locked ]] || continue
  [[ -x "$livepatch_ci_tools/bin/$name" ]] ||
    fail "livepatch CI tool output is incomplete: $name"
done <"$inventory"
for name in git nix nix-store; do
  printf '%s\n' "#!$bash_path" 'exit 0' >"$fake/runner/$name"
  chmod 0755 "$fake/runner/$name"
done
printf '%s\n' "#!$bash_path" >"$fake/nix-command"
cat >>"$fake/nix-command" <<'EOF'
set -euo pipefail
[[ $# -eq 4 ]]
[[ $1 == build && $2 == --no-link && $3 == --print-out-paths ]]
[[ $4 == path:.#livepatch-ci-tools^out ]]
printf '%s\n' "$FAKE_NIX_OUTPUT"
EOF
chmod 0755 "$fake/nix-command"

runner_path=$fake/runner
github_path=$work/github-path
env PATH="$runner_path" GITHUB_PATH="$github_path" FAKE_NIX_OUTPUT="$livepatch_ci_tools" \
  VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" "$bash_path" "$prepare"
[[ $(wc -l <"$github_path") -eq 1 ]] || fail 'GITHUB_PATH line count changed'
[[ $(cat "$github_path") == "$livepatch_ci_tools/bin" ]] || fail 'GITHUB_PATH content changed'

expect_refusal() {
  local name=$1
  shift
  if "$@" >"$work/$name.stdout" 2>"$work/$name.stderr"; then
    fail "refusal case accepted: $name"
  fi
}

expect_refusal missing-bash-version env PATH="$livepatch_ci_tools/bin" \
  "$bash_path" -c 'unset BASH_VERSION; source "$1"' _ "$run_profile"
nonexec_bash=$work/nonexec-bash
printf '#!%s\n' "$bash_path" >"$nonexec_bash"
chmod 0644 "$nonexec_bash"
expect_refusal nonexec-bash-path env PATH="$livepatch_ci_tools/bin" \
  "$bash_path" -c 'unset BASH; BASH=$1; source "$2"' _ "$nonexec_bash" "$run_profile"

expect_setup_refusal() {
  local name=$1
  local directory=$2
  expect_refusal "$name" env PATH="$runner_path" GITHUB_PATH="$work/$name.path" \
    FAKE_NIX_OUTPUT="$livepatch_ci_tools" VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" \
    "$bash_path" "$directory/prepare-ci-tools.sh"
}

make_setup_copy() {
  local name=$1
  local directory=$work/$name
  mkdir "$directory"
  cp -- "$prepare" "$directory/prepare-ci-tools.sh"
  chmod 0755 "$directory/prepare-ci-tools.sh"
  printf '%s\n' "$directory"
}

make_private_tools() {
  local name=$1
  local omitted=${2:-}
  local directory=$work/$name
  mkdir -p "$directory/bin"
  while IFS=$'\t' read -r scope tool class _provider; do
    [[ "$scope:$class" == host:locked ]] || continue
    [[ "$tool" != "$omitted" ]] || continue
    ln -s -- "$livepatch_ci_tools/bin/$tool" "$directory/bin/$tool"
  done <"$inventory"
  printf '%s\n' "$directory"
}

missing_dir=$(make_setup_copy manifest-missing)
awk -F '\t' '$1 != "host" || $2 != "cat"' "$inventory" >"$missing_dir/ci-tool-closure.tsv"
expect_setup_refusal manifest-missing "$missing_dir"

duplicate_dir=$(make_setup_copy manifest-duplicate)
awk '1; $0 == "host\tcat\tlocked\tcoreutils" { print }' "$inventory" \
  >"$duplicate_dir/ci-tool-closure.tsv"
expect_setup_refusal manifest-duplicate "$duplicate_dir"

unsorted_dir=$(make_setup_copy manifest-unsorted)
awk 'NR == 2 { first = $0; next } NR == 3 { print; print first; next } { print }' \
  "$inventory" >"$unsorted_dir/ci-tool-closure.tsv"
expect_setup_refusal manifest-unsorted "$unsorted_dir"

provider_dir=$(make_setup_copy manifest-wrong-provider)
awk -F '\t' 'BEGIN { OFS = "\t" } $1 == "host" && $2 == "cat" { $4 = "wrong" } { print }' \
  "$inventory" >"$provider_dir/ci-tool-closure.tsv"
expect_setup_refusal manifest-wrong-provider "$provider_dir"

no_inventory_dir=$(make_setup_copy missing-inventory)
expect_setup_refusal missing-inventory "$no_inventory_dir"

expect_refusal no-github-path env -u GITHUB_PATH PATH="$runner_path" \
  FAKE_NIX_OUTPUT="$livepatch_ci_tools" VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" \
  "$bash_path" "$prepare"
expect_refusal zero-outputs env PATH="$runner_path" GITHUB_PATH="$work/zero-path" \
  FAKE_NIX_OUTPUT= VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" "$bash_path" "$prepare"
expect_refusal multiple-outputs env PATH="$runner_path" GITHUB_PATH="$work/multiple-path" \
  FAKE_NIX_OUTPUT="$livepatch_ci_tools"$'\n'"$livepatch_ci_tools" \
  VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" "$bash_path" "$prepare"

for missing_runner in git nix nix-store; do
  missing_runner_path=$work/missing-$missing_runner-runner
  mkdir "$missing_runner_path"
  for name in git nix nix-store; do
    [[ "$name" != "$missing_runner" ]] || continue
    printf '%s\n' "#!$bash_path" 'exit 0' >"$missing_runner_path/$name"
    chmod 0755 "$missing_runner_path/$name"
  done
  expect_refusal "missing-$missing_runner" env PATH="$missing_runner_path" \
    GITHUB_PATH="$work/missing-$missing_runner.path" FAKE_NIX_OUTPUT="$livepatch_ci_tools" \
    VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" "$bash_path" "$prepare"
done

missing_tool=$(make_private_tools missing-tool cmp)
expect_refusal missing-tool env PATH="$runner_path" GITHUB_PATH="$work/missing-tool.path" \
  FAKE_NIX_OUTPUT="$missing_tool" VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" \
  "$bash_path" "$prepare"

nonexec=$(make_private_tools nonexec jq)
printf '%s\n' "#!$bash_path" 'exit 0' >"$nonexec/bin/jq"
chmod 0644 "$nonexec/bin/jq"
expect_refusal non-executable env PATH="$runner_path" GITHUB_PATH="$work/nonexec.path" \
  FAKE_NIX_OUTPUT="$nonexec" VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" \
  "$bash_path" "$prepare"

failed_smoke=$(make_private_tools failed-smoke jq)
printf '%s\n' "#!$bash_path" 'exit 1' >"$failed_smoke/bin/jq"
chmod 0755 "$failed_smoke/bin/jq"
expect_refusal failed-smoke env PATH="$runner_path" GITHUB_PATH="$work/failed-smoke.path" \
  FAKE_NIX_OUTPUT="$failed_smoke" VPSADMINOS_LIVEPATCH_CI_NIX="$fake/nix-command" \
  "$bash_path" "$prepare"

wrapper=$work/test-runner-wrapper
wrapper_bin=$work/test-runner-bin
record=$work/test-runner-record
mkdir -p "$wrapper" "$wrapper_bin" "$record"
cp -- "$test_runner" "$wrapper/test-runner.sh"
chmod 0755 "$wrapper/test-runner.sh"

printf '%s\n' "#!$bash_path" >"$wrapper_bin/git"
cat >>"$wrapper_bin/git" <<'EOF'
set -euo pipefail
[[ $1 == -C && $2 == "$FAKE_EXPECTED_ROOT" ]]
shift 2
if [[ "$*" == 'rev-parse --verify HEAD' ]]; then
  [[ ${FAKE_GIT_ERROR-} != revision ]] || exit 37
  printf '%s\n' "$FAKE_GIT_REVISION"
  exit
fi
[[ ${FAKE_EXPECTED_BUILD_ROOT+x} == x && ${TEST_RUNNER_CI_BUILD_ROOT+x} != x ]]
case "$*" in
  'rev-parse --show-toplevel')
    [[ ${FAKE_GIT_ERROR-} != top ]] || exit 37
    printf '%s\n' "${FAKE_GIT_TOP-$FAKE_EXPECTED_ROOT}"
    ;;
  'rev-parse --verify HEAD^{commit}')
    [[ ${FAKE_GIT_ERROR-} != head ]] || exit 37
    printf '%s\n' "${FAKE_GIT_HEAD-$FAKE_GIT_REVISION}"
    ;;
  '-c core.filemode=true diff --no-ext-diff --no-textconv --quiet --')
    [[ ${GIT_OPTIONAL_LOCKS-} == 0 ]]
    [[ ${FAKE_GIT_ERROR-} != tracked ]] || exit 37
    [[ ${FAKE_GIT_DIRTY-} != tracked && ${FAKE_GIT_DIRTY-} != mode ]] || exit 1
    ;;
  '-c core.filemode=true diff --cached --no-ext-diff --no-textconv --quiet --')
    [[ ${GIT_OPTIONAL_LOCKS-} == 0 ]]
    [[ ${FAKE_GIT_ERROR-} != staged ]] || exit 37
    [[ ${FAKE_GIT_DIRTY-} != staged ]] || exit 1
    ;;
  'ls-files --others --directory -z -- . :!.git')
    [[ ${GIT_OPTIONAL_LOCKS-} == 0 ]]
    [[ ${FAKE_GIT_ERROR-} != extras ]] || exit 37
    case ${FAKE_GIT_DIRTY-} in
      ignored|untracked|empty-directory|earlier-link) printf '%s\0' "$FAKE_GIT_DIRTY" ;;
      newline) printf '\n\0' ;;
    esac
    ;;
  *) exit 99 ;;
esac
EOF
chmod 0755 "$wrapper_bin/git"

printf '%s\n' "#!$bash_path" >"$wrapper_bin/nix"
cat >>"$wrapper_bin/nix" <<'EOF'
set -euo pipefail
[[ ${TEST_RUNNER_CI_BUILD_ROOT+x} != x ]]
[[ $# -eq 4 ]]
[[ $1 == build && $2 == --out-link ]]
[[ $4 == "$FAKE_EXPECTED_ROOT#test-runner" ]]
printf '%s\n' "$3" >>"$FAKE_RECORD_DIR/builds"
if [[ ${FAKE_EXPECTED_BUILD_ROOT+x} == x ]]; then
  [[ $3 == "$FAKE_EXPECTED_BUILD_ROOT"/test-runner-ci.????????/test-runner ]]
  [[ ! -e "$FAKE_EXPECTED_ROOT/result" ]]
else
  [[ $3 == "$FAKE_EXPECTED_ROOT/result/test-runner" ]]
fi
[[ ${FAKE_BUILD_STATUS-0} == 0 ]] || exit "$FAKE_BUILD_STATUS"
mkdir -p "$3/bin"
runner=$3/bin/test-runner
printf '#!%s\n' "$FAKE_BASH_PATH" >"$runner"
cat >>"$runner" <<'RUNNER'
set -euo pipefail
printf '%s\n' "${TEST_RUNNER_REPO_ROOT-}" >"$FAKE_RECORD_DIR/root"
printf '%s\n' "${TEST_RUNNER_REPO_REV-}" >"$FAKE_RECORD_DIR/revision"
printf '%s\n' "$@" >"$FAKE_RECORD_DIR/argv"
printf '%s\n' "$0" >"$FAKE_RECORD_DIR/executable"
printf '%s\n' "${TEST_RUNNER_CI_BUILD_ROOT+x}" >"$FAKE_RECORD_DIR/ci-key"
printf '%s' "${FAKE_CHILD_OUTPUT-}"
exit "$FAKE_CHILD_STATUS"
RUNNER
chmod 0755 "$runner"
EOF
chmod 0755 "$wrapper_bin/nix"

wrapper_path=$wrapper_bin:$livepatch_ci_tools/bin
revision=0123456789abcdef0123456789abcdef01234567
expected_argv=$work/test-runner-expected-argv
printf '%s\n' test --fresh 'two words' >"$expected_argv"
env PATH="$wrapper_path" \
  FAKE_EXPECTED_ROOT="$wrapper" \
  FAKE_GIT_REVISION="$revision" \
  FAKE_BASH_PATH="$bash_path" \
  FAKE_RECORD_DIR="$record" \
  FAKE_CHILD_STATUS=0 \
  "$bash_path" "$wrapper/test-runner.sh" test --fresh 'two words'
[[ $(cat "$record/root") == "$wrapper" ]] || fail 'test-runner root forwarding changed'
[[ $(cat "$record/revision") == "$revision" ]] || fail 'test-runner revision forwarding changed'
cmp -- "$expected_argv" "$record/argv"

printf '%s\n' \
  ls \
  --test-config \
  tests/test-configs/livepatch-regression.nix \
  -t \
  ci \
  -l \
  livepatch-regression=eligible \
  "$compatibility_pattern" \
  >"$expected_argv"
env PATH="$wrapper_path" \
  FAKE_EXPECTED_ROOT="$wrapper" \
  FAKE_GIT_REVISION="$revision" \
  FAKE_BASH_PATH="$bash_path" \
  FAKE_RECORD_DIR="$record" \
  FAKE_CHILD_STATUS=0 \
  "$bash_path" "$wrapper/test-runner.sh" \
  ls \
  --test-config tests/test-configs/livepatch-regression.nix \
  -t ci \
  -l livepatch-regression=eligible \
  "$compatibility_pattern"
cmp -- "$expected_argv" "$record/argv"

runner_status=0
env PATH="$wrapper_path" \
  FAKE_EXPECTED_ROOT="$wrapper" \
  FAKE_GIT_REVISION="$revision" \
  FAKE_BASH_PATH="$bash_path" \
  FAKE_RECORD_DIR="$record" \
  FAKE_CHILD_STATUS=23 \
  "$bash_path" "$wrapper/test-runner.sh" test --failure || runner_status=$?
[[ $runner_status -eq 23 ]] || fail "test-runner child status changed: $runner_status"

# Opt-in cases use the same clean mock checkout for list and test. Each build
# must remain independently rooted through exec, outside the source snapshot.
ci_wrapper=$work/ci-test-runner-wrapper
ci_build_root=$work/ci-build-root
mkdir -p "$ci_wrapper" "$ci_build_root"
cp -- "$test_runner" "$ci_wrapper/test-runner.sh"
ci_wrapper_run() {
  env PATH="$wrapper_path" \
    FAKE_EXPECTED_ROOT="$ci_wrapper" \
    FAKE_GIT_REVISION="$revision" \
    FAKE_BASH_PATH="$bash_path" \
    FAKE_RECORD_DIR="$record" \
    FAKE_CHILD_STATUS=0 \
    TEST_RUNNER_CI_BUILD_ROOT="$ci_build_root" \
    FAKE_EXPECTED_BUILD_ROOT="$ci_build_root" \
    "$@"
}
first_build=
for command in ls test; do
  printf '%s\n' "$command" --test-config 'two words' '' >"$expected_argv"
  printf 'runner stdout\nsecond line\n' >"$record/expected-stdout"
  ci_wrapper_run FAKE_CHILD_OUTPUT=$'runner stdout\nsecond line\n' \
    "$bash_path" "$ci_wrapper/test-runner.sh" "$command" --test-config 'two words' '' \
    >"$record/stdout"
  [[ ! -s "$record/ci-key" || $(cat "$record/ci-key") == "" ]] || fail 'CI opt-in leaked into child'
  cmp -- "$expected_argv" "$record/argv"
  cmp -- "$record/expected-stdout" "$record/stdout"
  [[ $(cat "$record/root") == "$ci_wrapper" && $(cat "$record/revision") == "$revision" ]] ||
    fail 'CI wrapper changed source identity forwarding'
  executable=$(cat "$record/executable")
  [[ -x "$executable" && ! -e "$ci_wrapper/result" ]] || fail 'CI wrapper root was not retained externally'
  [[ $executable != "$first_build" ]] || fail 'CI wrapper reused a build directory'
  first_build=$executable
  [[ -z $(find "$ci_build_root" -name checkout-extras -print) ]] || fail 'CI wrapper retained raw names'
done
runner_status=0
ci_wrapper_run FAKE_CHILD_STATUS=23 "$bash_path" "$ci_wrapper/test-runner.sh" test --failure || runner_status=$?
[[ $runner_status -eq 23 ]] || fail 'CI wrapper changed child status'

ci_wrapper_refusal() {
  local name=$1
  local status=0
  shift
  rm -f -- "$record/executable"
  ci_wrapper_run "$@" "$bash_path" "$ci_wrapper/test-runner.sh" ls \
    >"$record/refusal-stdout" 2>"$record/refusal-stderr" || status=$?
  [[ $status -ne 0 && ! -e "$record/executable" && ! -e "$ci_wrapper/result" ]] ||
    fail "CI wrapper did not refuse $name before exec"
  [[ ! -s "$record/refusal-stdout" ]] || fail "CI wrapper printed source data for $name"
  [[ $name != build-failure || $status -eq 41 ]] || fail 'CI wrapper changed build failure status'
  [[ -z $(find "$ci_build_root" -name checkout-extras -print) ]] || fail "CI wrapper retained raw names for $name"
}
for dirty in tracked staged mode ignored untracked empty-directory earlier-link newline; do
  ci_wrapper_refusal "$dirty" FAKE_GIT_DIRTY="$dirty"
done
for error in revision top head tracked staged extras; do
  ci_wrapper_refusal "git-$error-empty-output" FAKE_GIT_ERROR="$error"
done
ci_wrapper_refusal wrong-top FAKE_GIT_TOP=/wrong-checkout
ci_wrapper_refusal changed-head FAKE_GIT_HEAD=ffffffffffffffffffffffffffffffffffffffff
ci_wrapper_refusal build-failure FAKE_BUILD_STATUS=41
ln -s -- "$ci_build_root" "$work/ci-root-link"
for invalid in '' relative / "$ci_wrapper" "$ci_wrapper/child" "$work" \
  "$ci_build_root/../ci-build-root" "$work/ci-root-link" "$ci_build_root/missing"; do
  ci_wrapper_refusal invalid-root TEST_RUNNER_CI_BUILD_ROOT="$invalid"
done
printf '%s\n' preserve >"$ci_wrapper/keep"
ci_wrapper_refusal no-cleanup FAKE_GIT_DIRTY=untracked
[[ $(cat "$ci_wrapper/keep") == preserve ]] || fail 'CI wrapper removed preexisting data'

printf 'ci-tool-closure: accepted\n'
