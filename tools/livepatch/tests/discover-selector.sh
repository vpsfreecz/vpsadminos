#!/usr/bin/env bash

set -euo pipefail

repository_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)
discover=${1:-$repository_root/tools/livepatch/discover.sh}
bash=${2:-bash}
workflow=${3:-$repository_root/.github/workflows/livepatch.yml}
bash_path=$(command -v "$bash")
work=$(mktemp -d)
cleanup() {
  local status=$?
  if ((status)) && [[ -n "${current_case:-}" ]]; then
    printf 'selector fixture failed: %s\n' "$current_case" >&2
    cat "$work/$current_case.range-err" "$work/$current_case.plan-err" >&2 || true
  fi
  rm -rf -- "$work"
}
trap cleanup EXIT HUP INT TERM

compact_row() {
  jq -cn \
    --arg expectedOutcome success \
    --arg profileId "$2" \
    --arg rowId "$3" \
    --arg runnerClass amd-livepatch \
    --arg setId "$1" \
    --arg timeoutClass synthetic \
    '{
      expectedOutcome: $expectedOutcome,
      profileId: $profileId,
      rowId: $rowId,
      runnerClass: $runnerClass,
      setId: $setId,
      timeoutClass: $timeoutClass
    }'
}

row_a=$(compact_row 6.12.113.2 set/vendor-lifecycle row-a)
row_b=$(compact_row 6.12.114.1 set/vendor-lifecycle row-b)
jq -n --argjson rowA "$row_a" --argjson rowB "$row_b" '
  {
    schemaVersion: 1,
    dormant: false,
    selectedSets: 2,
    sourceRevision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    system: "x86_64-linux",
    releases: [
      {release: "6.12.113.1"},
      {release: "6.12.113.2"},
      {release: "6.12.114.1"}
    ],
    sets: [
      {
        id: "6.12.113.2",
        kernelVersion: "6.12.113",
        targetRequirements: {kernelVersion: "6.12.113", kernelBuildRevision: 1,
          mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"},
        tipRelease: "6.12.113.2",
        oracleIds: ["oracle-a"],
        members: [
          {
            release: "6.12.113.1",
            kernelVersion: "6.12.113",
            releaseOrdinal: 1,
            predecessorRelease: null,
            producerAttr: "producer-a1"
          },
          {
            release: "6.12.113.2",
            kernelVersion: "6.12.113",
            releaseOrdinal: 2,
            predecessorRelease: "6.12.113.1",
            producerAttr: "producer-a2"
          }
        ]
      },
      {
        id: "6.12.114.1",
        kernelVersion: "6.12.114",
        targetRequirements: {kernelVersion: "6.12.114", kernelBuildRevision: 1,
          mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"},
        tipRelease: "6.12.114.1",
        oracleIds: ["oracle-b"],
        members: [{
          release: "6.12.114.1",
          kernelVersion: "6.12.114",
          releaseOrdinal: 1,
          predecessorRelease: null,
          producerAttr: "producer-b1"
        }]
      }
    ],
    rows: [$rowA + {scope: "set"}, $rowB + {scope: "set"}],
    coverage: [
      {setId: "6.12.113.2", rowId: "row-a"},
      {setId: "6.12.114.1", rowId: "row-b"}
    ],
    matrix: {include: [$rowA, $rowB]},
    counts: {
      catalogReleases: 3,
      normalizedReleases: 3,
      plannedMembers: 3,
      requiredProfilePlatformTuples: 2,
      activeOracles: 2,
      coverageTuples: 2,
      plannedRows: 2,
      matrixRows: 2
    }
  }
' >"$work/full.json"

generic_rows=$(jq -cn '
  [
    ["amd-livepatch", "set/vendor-lifecycle", "generic-amd-lifecycle"],
    ["intel-kvm", "set/vendor-lifecycle", "generic-intel-lifecycle"],
    ["amd-livepatch", "set/vendor-busy-transition", "generic-amd-busy"],
    ["intel-kvm", "set/vendor-busy-transition", "generic-intel-busy"],
    ["amd-livepatch", "set/vendor-aged-transition", "generic-amd-aged"],
    ["intel-kvm", "set/vendor-aged-transition", "generic-intel-aged"],
    ["amd-livepatch", "set/vendor-failure-recovery", "generic-amd-failure"],
    ["intel-kvm", "set/vendor-failure-recovery", "generic-intel-failure"]
  ]
  | map({
      expectedOutcome: "success",
      profileId: .[1],
      rowId: .[2],
      runnerClass: .[0],
      setId: "6.12.115.1",
      timeoutClass: "synthetic"
    })
')
jq -n --argjson rows "$generic_rows" '
  {
    schemaVersion: 1,
    dormant: false,
    selectedSets: 1,
    sourceRevision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    system: "x86_64-linux",
    releases: [{release: "6.12.115.1"}],
    sets: [{
      id: "6.12.115.1",
      kernelVersion: "6.12.115",
      targetRequirements: {kernelVersion: "6.12.115", kernelBuildRevision: 1,
        mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"},
      tipRelease: "6.12.115.1",
      oracleIds: [],
      members: [{
        release: "6.12.115.1",
        kernelVersion: "6.12.115",
        releaseOrdinal: 1,
        predecessorRelease: null,
        producerAttr: "producer-generic"
      }]
    }],
    rows: ($rows | map(. + {scope: "set"})),
    coverage: [],
    matrix: {include: $rows},
    counts: {
      catalogReleases: 1,
      normalizedReleases: 1,
      plannedMembers: 1,
      requiredProfilePlatformTuples: 8,
      activeOracles: 0,
      coverageTuples: 0,
      plannedRows: 8,
      matrixRows: 8
    }
  }
' >"$work/generic-only.json"

run_discover() {
  local name=$1
  shift
  "$bash" "$discover" \
    --input "$work/full.json" \
    --plan "$work/$name-plan.json" \
    --matrix "$work/$name-matrix.json" \
    "$@"
}

# Active sets must retain their exact producer kernel build selection.
for mutation in \
  'del(.sets[0].targetRequirements.kernelBuildRevision)' \
  '.sets[0].targetRequirements.kernelBuildRevision = 0' \
  '.sets[0].targetRequirements.kernelBuildRevision = -1' \
  '.sets[0].targetRequirements.kernelBuildRevision = 1.5' \
  '.sets[0].targetRequirements.kernelBuildRevision = "2"'; do
  jq "$mutation" "$work/full.json" >"$work/invalid-revision.json"
  if "$bash" "$discover" --input "$work/invalid-revision.json" \
    --plan "$work/rejected-revision-plan.json" --matrix "$work/rejected-revision-matrix.json" \
    >"$work/invalid-revision.out" 2>"$work/invalid-revision.err"; then
    echo "selector accepted an invalid kernel build revision: $mutation" >&2
    exit 1
  fi
done

run_discover empty-manual
cmp "$work/full.json" "$work/empty-manual-plan.json"
jq -c '{include: .matrix.include}' "$work/full.json" \
  | cmp - "$work/empty-manual-matrix.json"

"$bash" "$discover" \
  --input "$work/generic-only.json" \
  --plan "$work/generic-only-plan.json" \
  --matrix "$work/generic-only-matrix.json"
jq -e '
  .dormant == false
  and .selectedSets == 1
  and [.sets[].oracleIds] == [[]]
  and (.coverage | length) == 0
  and (.rows | length) == 8
  and (.matrix.include | length) == 8
  and .counts == {
    catalogReleases: 1,
    normalizedReleases: 1,
    plannedMembers: 1,
    requiredProfilePlatformTuples: 8,
    activeOracles: 0,
    coverageTuples: 0,
    plannedRows: 8,
    matrixRows: 8
  }
' "$work/generic-only-plan.json" >/dev/null
jq -c '{include: .matrix.include}' "$work/generic-only-plan.json" \
  | cmp - "$work/generic-only-matrix.json"

printf '%s\n' docs/os/livepatches/process.md >"$work/unrelated.paths"
run_discover unrelated --changed-paths "$work/unrelated.paths"
jq -e '
  .dormant == true
  and .selectedSets == 0
  and (.sets | length) == 0
  and (.releases | length) == 0
  and (.rows | length) == 0
  and (.coverage | length) == 0
  and (.matrix.include | length) == 0
  and (.counts | all(. == 0))
' "$work/unrelated-plan.json" >/dev/null

cat >"$work/one.paths" <<'EOF'
os/livepatches/batches/6.12.113/2/fixes/example.nix
EOF
run_discover one --changed-paths "$work/one.paths"
jq -e '
  .dormant == false
  and .selectedSets == 1
  and [.sets[].id] == ["6.12.113.2"]
  and [.sets[].members[].release] == ["6.12.113.1", "6.12.113.2"]
  and [.releases[].release] == ["6.12.113.1", "6.12.113.2"]
  and [.rows[].rowId] == ["row-a"]
  and [.matrix.include[].rowId] == ["row-a"]
  and .counts == {
    catalogReleases: 2,
    normalizedReleases: 2,
    plannedMembers: 2,
    requiredProfilePlatformTuples: 1,
    activeOracles: 1,
    coverageTuples: 1,
    plannedRows: 1,
    matrixRows: 1
  }
' "$work/one-plan.json" >/dev/null

cat >"$work/two.paths" <<'EOF'
os/livepatches/batches/6.12.114/1/default.nix
os/livepatches/batches/6.12.113/2/default.nix
EOF
run_discover two --changed-paths "$work/two.paths"
jq -e '
  .selectedSets == 2
  and ([.sets[].id] | sort) == (["6.12.113.2", "6.12.114.1"] | sort)
  and ([.rows[].rowId] | sort) == (["row-a", "row-b"] | sort)
  and ([.matrix.include[].rowId] | sort) == (["row-a", "row-b"] | sort)
  and .counts.plannedMembers == 3
' "$work/two-plan.json" >/dev/null

run_discover manual --kernel-version 6.12.114
jq -e '[.sets[].id] == ["6.12.114.1"]' "$work/manual-plan.json" >/dev/null

expect_failure() {
  local name=$1
  shift
  if run_discover "$name" "$@" >"$work/$name.out" 2>"$work/$name.err"; then
    echo "selector unexpectedly accepted $name" >&2
    exit 1
  fi
}

expect_failure invalid-manual --kernel-version not-a-version
expect_failure duplicate --kernel-version 6.12.113 --kernel-version 6.12.113
expect_failure absent --kernel-version 6.12.999
printf '%s\n' os/livepatches/batches/6.12.999/1/default.nix >"$work/absent.paths"
expect_failure absent-path --changed-paths "$work/absent.paths"
printf '%s\n' os/livepatches/batches/6.12.113/not-an-ordinal/default.nix >"$work/malformed.paths"
expect_failure malformed --changed-paths "$work/malformed.paths"
expect_failure conflicting-selectors \
  --changed-paths "$work/one.paths" \
  --kernel-version 6.12.113

grep -Fq 'duplicate requested kernel version: 6.12.113' "$work/duplicate.err"
grep -Fq 'requested kernel is absent from the canonical plan: 6.12.999' "$work/absent.err"
grep -Fq 'requested kernel is absent from the canonical plan: 6.12.999' "$work/absent-path.err"
grep -Fq 'malformed livepatch batch path:' "$work/malformed.err"
grep -q '^usage:' "$work/conflicting-selectors.err"
printf '%s\n' flake.lock os/livepatches/batches/invalid/1/default.nix >"$work/shared-malformed.paths"
expect_failure shared-malformed --changed-paths "$work/shared-malformed.paths"
printf '%s\n' flake.lock os/livepatches/batches/6.12.999/1/default.nix >"$work/shared-absent.paths"
expect_failure shared-absent --changed-paths "$work/shared-absent.paths"

# Execute the actual workflow range and selection bodies against disposable Git
# trees. Nix supplies a synthetic canonical plan; range/classification stays real.
extract_step() {
  local name=$1 output=$2 line in_step=false in_run=false
  : >"$output"
  while IFS= read -r line; do
    if [[ "$line" == "      - name: $name" ]]; then in_step=true; fi
    if [[ "$in_step" == true && "$line" == '        run: |' ]]; then
      in_run=true
    elif [[ "$in_run" == true ]]; then
      [[ "$line" == '          '* || -z "$line" ]] || break
      printf '%s\n' "${line:10}" >>"$output"
    fi
  done <"$workflow"
  [[ -s "$output" ]]
}
grep -Fq '          EVENT_DELETED: ${{ github.event.deleted }}' "$workflow"
extract_step 'Resolve the affected push range' "$work/range-step"
extract_step 'Discover one canonical plan and its affected view' "$work/plan-step"
mkdir -p "$work/repo/tools/livepatch" "$work/repo/nix/flake" "$work/repo/os/packages/linux/catalog" \
  "$work/repo/os/livepatches/batches/6.12.113/"{1,2} \
  "$work/repo/os/livepatches/batches/6.12.114/1" "$work/fake-bin"
{ printf '#!%s\n' "$bash_path"; tail -n +2 "$discover"; } >"$work/repo/tools/livepatch/discover.sh"
chmod +x "$work/repo/tools/livepatch/discover.sh"
cat >"$work/repo/os/packages/linux/available-kernels.nix" <<'EOF'
{ lib }: {
  stableKernelVersion = "6.12.119";
  unstableKernelVersion = "6.18.48";
  kernels = lib.loadCatalog ./catalog;
}
EOF
for file in os/packages/linux/catalog/{6.12.113,6.12.114}.nix \
  os/livepatches/batches/6.12.113/{1,2}/default.nix \
  os/livepatches/batches/6.12.114/1/default.nix os/packages/linux/default.nix \
  nix/flake/containers.nix README.md; do
  printf 'fixture\n' >"$work/repo/$file"
done
printf '#!%s\n' "$bash_path" >"$work/fake-bin/nix"
cat >>"$work/fake-bin/nix" <<'EOF'
set -euo pipefail
[[ ${FAKE_NIX_FAILURE:-false} == false ]] || exit 23
cat "$TEST_CANONICAL_PLAN"
EOF
chmod +x "$work/fake-bin/nix"
export PATH="$work/fake-bin:$PATH" TEST_CANONICAL_PLAN="$work/full.json"
export EVENT_NAME=push MANUAL_KERNELS= DEFAULT_BRANCH=main
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
cd "$work/repo"
git init -q --template= --initial-branch main
git config user.name Fixture
git config user.email fixture@example.invalid
printf 'fixture commit\n' >"$work/commit-message"
commit_fixture() {
  git add --all
  git -c commit.gpgSign=false commit -q -F "$work/commit-message"
}
commit_fixture
initial=$(git rev-parse HEAD)
git init -q --bare --template= "$work/origin.git"
git remote add origin "$work/origin.git"
git push -q origin HEAD:refs/heads/main

start_case() {
  git checkout -q --detach "$initial"
  TEST_CANONICAL_PLAN="$work/full.json"
}
change_selector() {
  local key=$1 version=$2
  # Rewrite only the named quoted literal, preserving every other byte.
  jq -Rs --arg key "$key" --arg version "$version" \
    'sub($key + " = \"[0-9.]+\""; $key + " = \"" + $version + "\"")' \
    os/packages/linux/available-kernels.nix | jq -rj . >"$work/selector"
  cp "$work/selector" os/packages/linux/available-kernels.nix
}
run_workflow() {
  local name=$1 before=$2 expected=$3 affected=$4 event=${5:-push} deleted=${6:-false}
  current_case=$name
  LIVEPATCH_CI_WORKSPACE="$work/$name"
  GITHUB_OUTPUT="$work/$name.outputs"
  EVENT_HEAD=$(git rev-parse HEAD)
  EVENT_BEFORE=$before
  EVENT_NAME=$event
  EVENT_DELETED=$deleted
  export LIVEPATCH_CI_WORKSPACE GITHUB_OUTPUT EVENT_HEAD EVENT_BEFORE EVENT_NAME EVENT_DELETED TEST_CANONICAL_PLAN
  mkdir "$LIVEPATCH_CI_WORKSPACE"
  "$bash" "$work/range-step" >"$work/$name.range-out" 2>"$work/$name.range-err" || return
  "$bash" "$work/plan-step" >"$work/$name.plan-out" 2>"$work/$name.plan-err" || return
  jq -e --argjson count "$expected" '.selectedSets == $count' "$LIVEPATCH_CI_WORKSPACE/plan.json" >/dev/null
  jq -e --argjson count "$affected" '.selectedSets == $count' "$LIVEPATCH_CI_WORKSPACE/affected-plan.json" >/dev/null
  jq -c '{include: .matrix.include}' "$LIVEPATCH_CI_WORKSPACE/plan.json" \
    | cmp - "$LIVEPATCH_CI_WORKSPACE/matrix.json"
}

for key in stableKernelVersion unstableKernelVersion both; do
  start_case
  [[ "$key" == unstableKernelVersion ]] || change_selector stableKernelVersion 6.12.120
  [[ "$key" == stableKernelVersion ]] || change_selector unstableKernelVersion 6.18.49
  commit_fixture
  run_workflow "$key-only" "$initial" 0 0
  grep -Fq 'only stable/unstable selector literals changed' "$work/$key-only.plan-err"
  printf fixture >os/packages/linux/catalog/6.12.120.nix
  [[ "$key" == stableKernelVersion ]] || printf fixture >os/packages/linux/catalog/6.18.49.nix
  commit_fixture
  run_workflow "$key-new-catalog" "$initial" 0 0
  if [[ "$key" == stableKernelVersion ]]; then stable_head=$(git rev-parse HEAD); fi
done
# New branches use the fetched default merge-base, force pushes the actual trees.
run_workflow new-branch "$(printf '%040d' 0)" 0 0
jq -e --arg base "$initial" '.base == $base' "$work/new-branch/range.json" >/dev/null
run_workflow force-push "$stable_head" 0 0

for path in os/packages/linux/catalog/6.12.113.nix os/livepatches/batches/6.12.113/2/default.nix; do
  start_case
  printf 'changed Linux/ZFS pin or batch\n' >>"$path"
  commit_fixture
  run_workflow "specific-$(basename "${path%/*}")" "$initial" 1 1
  jq -e '[.sets[].members[].release] == ["6.12.113.1", "6.12.113.2"]' \
    "$LIVEPATCH_CI_WORKSPACE/plan.json" >/dev/null
done
start_case
printf changed >>os/packages/linux/catalog/6.12.113.nix
printf changed >>os/packages/linux/catalog/6.12.114.nix
commit_fixture
run_workflow union "$initial" 2 2

for path in os/packages/linux/default.nix os/packages/zfs/new-dependency.nix \
  os/livepatches/batches/default.nix tools/livepatch/new-tool.sh flake.lock; do
  start_case
  mkdir -p "$(dirname "$path")"
  printf changed >>"$path"
  commit_fixture
  name=${path//\//-}
  run_workflow "$name" "$initial" 2 0
  printf changed >>os/packages/linux/catalog/6.12.113.nix
  commit_fixture
  run_workflow "$name-mixed" "$initial" 2 1
done

# The runner directory is excluded, without masking selectors or shared inputs.
for path in test-runner/spec/example_spec.rb test-runner/bin/test-runner \
  test-runner/lib/test-runner/executor.rb test-runner/nix/default.nix; do
  start_case
  mkdir -p "$(dirname "$path")"
  printf changed >"$path"
  commit_fixture
  name=${path//\//-}
  run_workflow "$name-only" "$initial" 0 0
  change_selector stableKernelVersion 6.12.120
  printf fixture >os/packages/linux/catalog/6.12.120.nix
  commit_fixture
  run_workflow "$name-selector" "$initial" 0 0
  printf changed >>os/packages/linux/catalog/6.12.113.nix
  commit_fixture
  run_workflow "$name-target" "$initial" 1 1
done
for path in test-runner.sh tests/all-tests.nix \
  .github/workflows/livepatch-qualification.yml os/modules/config/kernel.nix; do
  start_case
  mkdir -p test-runner/spec "$(dirname "$path")"
  printf changed >test-runner/spec/example_spec.rb
  printf changed >"$path"
  commit_fixture
  name=runner-mixed-${path//\//-}
  run_workflow "$name" "$initial" 2 0
  printf changed >>os/packages/linux/catalog/6.12.113.nix
  commit_fixture
  run_workflow "$name-target" "$initial" 2 1
done
# Only the isolated guest implementation is exempt; shared files stay shared.
start_case
printf changed >>nix/flake/containers.nix
commit_fixture
run_workflow guest-implementation "$initial" 0 0
printf changed >>os/packages/linux/catalog/6.12.113.nix
commit_fixture
run_workflow guest-specific "$initial" 1 1
for shared_path in flake.nix flake.lock nix/flake/outputs.nix nix/flake/packages.nix; do
  start_case
  printf changed >>nix/flake/containers.nix
  printf changed >>"$shared_path"
  commit_fixture
  run_workflow "guest-mixed-${shared_path//\//-}" "$initial" 2 0
done

# A newline in a path cannot hide the old shared path during a move.
start_case
git mv os/packages/linux/default.nix $'moved\nshared.nix'
commit_fixture
run_workflow move-out "$initial" 2 0
start_case
git mv README.md os/packages/linux/new-builder.nix
commit_fixture
run_workflow move-in "$initial" 2 0

for near_miss in code whitespace expression duplicate missing; do
  start_case
  case "$near_miss" in
    code) printf '# changed catalog loader\n' >>os/packages/linux/available-kernels.nix ;;
    whitespace) printf '\n' >>os/packages/linux/available-kernels.nix ;;
    expression) printf '  stableKernelVersion = lib.version;\n' >>os/packages/linux/available-kernels.nix ;;
    duplicate) printf '  stableKernelVersion = "6.12.120";\n' >>os/packages/linux/available-kernels.nix ;;
    missing) printf '{ kernels = {}; }\n' >os/packages/linux/available-kernels.nix ;;
  esac
  commit_fixture
  run_workflow "near-miss-$near_miss" "$initial" 2 0
done
start_case
git rm -q os/packages/linux/available-kernels.nix
commit_fixture
if run_workflow missing-selector-source "$initial" 2 0; then exit 1; fi

start_case
git rm -qr os/livepatches/batches/6.12.113
printf changed >>os/packages/linux/catalog/6.12.114.nix
commit_fixture
TEST_CANONICAL_PLAN="$work/manual-plan.json"
run_workflow removed-target "$initial" 1 1
grep -Fq 'removed target 6.12.113' "$work/removed-target.plan-err"
start_case
git rm -qr os/livepatches/batches/6.12.113/2
commit_fixture
TEST_CANONICAL_PLAN="$work/manual-plan.json"
if run_workflow inconsistent-removal "$initial" 1 0; then exit 1; fi

start_case
run_workflow manual-full "$initial" 2 0 workflow_dispatch
MANUAL_KERNELS=6.12.113 run_workflow manual-exact "$initial" 1 1 workflow_dispatch
if MANUAL_KERNELS=6.12.999 run_workflow manual-unknown "$initial" 1 1 workflow_dispatch; then exit 1; fi
if run_workflow unsupported "$initial" 2 0 pull_request; then exit 1; fi
if run_workflow unreachable aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 2 0; then exit 1; fi
if FAKE_NIX_FAILURE=true run_workflow eval-failure "$initial" 0 0; then exit 1; fi
jq '.counts.plannedRows = 999' "$work/full.json" >"$work/invalid-plan.json"
TEST_CANONICAL_PLAN="$work/invalid-plan.json"
if run_workflow invalid-plan "$initial" 0 0; then exit 1; fi
TEST_CANONICAL_PLAN="$work/unrelated-plan.json"
run_workflow empty-catalog "$initial" 0 0

# Direct supplied plan/head disagreement and missing refs remain errors.
expect_failure bad-source --base "$initial" --head "$initial"
expect_failure missing-base --base missing-ref --head "$initial"
LIVEPATCH_CI_WORKSPACE="$work/source-mismatch"
mkdir "$LIVEPATCH_CI_WORKSPACE"
EVENT_HEAD=$stable_head
if "$bash" "$work/range-step"; then exit 1; fi
# GitHub checks out the nonzero default-branch SHA for a deleted push; before
# still names the deleted branch tip. Refuse before producing a range or diff.
start_case
if run_workflow deleted-branch "$stable_head" 0 0 push true; then exit 1; fi
[[ "$EVENT_HEAD" == "$initial" && "$EVENT_BEFORE" == "$stable_head" ]]
grep -Fxq 'branch deletion has no livepatch candidate source' "$work/deleted-branch.range-err"
[[ ! -e "$work/deleted-branch/range.json" && ! -e "$work/deleted-branch/changed-paths.nul" ]]

echo 'livepatch discover selector checks passed'
