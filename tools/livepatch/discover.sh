#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: tools/livepatch/discover.sh --plan FILE --matrix FILE [--system SYSTEM]
       tools/livepatch/discover.sh --input FILE --plan FILE --matrix FILE
         [--changed-paths FILE | --changed-paths0 FILE | --kernel-version VERSION ...]
         [--base COMMIT --head COMMIT] [--affected-only]
EOF
  exit 2
}

plan_output=
matrix_output=
input=
system=x86_64-linux
changed_paths=
path_delimiter=$'\n'
base=
head=
affected_only=false
kernel_versions=()

while (($#)); do
  case "$1" in
    --input)
      (($# >= 2)) || usage
      input=$2
      shift 2
      ;;
    --changed-paths|--changed-paths0)
      [[ "$1" != --changed-paths0 ]] || path_delimiter=
      (($# >= 2)) || usage
      changed_paths=$2
      shift 2
      ;;
    --base|--head)
      (($# >= 2)) || usage
      if [[ "$1" == --base ]]; then base=$2; else head=$2; fi
      shift 2
      ;;
    --affected-only)
      affected_only=true
      shift
      ;;
    --kernel-version)
      (($# >= 2)) || usage
      kernel_versions+=("$2")
      shift 2
      ;;
    --matrix)
      (($# >= 2)) || usage
      matrix_output=$2
      shift 2
      ;;
    --plan)
      (($# >= 2)) || usage
      plan_output=$2
      shift 2
      ;;
    --system)
      (($# >= 2)) || usage
      system=$2
      shift 2
      ;;
    *) usage ;;
  esac
done

[[ -n "$plan_output" && -n "$matrix_output" ]] || usage
[[ -z "$changed_paths" || ${#kernel_versions[@]} -eq 0 ]] || usage
[[ ( -z "$base" && -z "$head" ) || ( -n "$base" && -n "$head" ) ]] || usage
[[ "$affected_only" == false || -n "$changed_paths" ]] || usage
if [[ -n "$head" ]]; then
  base=$(git rev-parse --verify --end-of-options "$base^{commit}")
  head=$(git rev-parse --verify --end-of-options "$head^{commit}")
  [[ $(git rev-parse HEAD) == "$head" ]] || {
    echo "checked-out source does not match discovery head" >&2
    exit 1
  }
fi
[[ "$system" =~ ^[a-z0-9_+-]+-linux$ ]] || {
  echo "invalid Nix system: $system" >&2
  exit 1
}

for output in "$plan_output" "$matrix_output"; do
  parent=$(dirname -- "$output")
  [[ -d "$parent" ]] || {
    echo "output parent does not exist: $parent" >&2
    exit 1
  }
  [[ ! -e "$output" && ! -L "$output" ]] || {
    echo "refusing pre-existing output: $output" >&2
    exit 1
  }
done

plan_tmp=$(mktemp "$(dirname -- "$plan_output")/.livepatch-plan.XXXXXX")
matrix_tmp=$(mktemp "$(dirname -- "$matrix_output")/.livepatch-matrix.XXXXXX")
cleanup() {
  rm -f -- "$plan_tmp" "$plan_tmp.base" "$plan_tmp.head" "$plan_tmp.tree" "$plan_tmp.selected" "$plan_tmp.source" "$matrix_tmp"
}
trap cleanup EXIT HUP INT TERM

if [[ -n "$input" ]]; then
  [[ -f "$input" && ! -L "$input" ]] || {
    echo "plan input must be a regular non-symlink file" >&2
    exit 1
  }
  cp -- "$input" "$plan_tmp"
else
  nix eval --json "path:.#livepatchQualification.${system}" >"$plan_tmp"
  source_revision=$(git rev-parse HEAD)
  jq --arg sourceRevision "$source_revision" \
    '.sourceRevision = $sourceRevision' "$plan_tmp" >"$plan_tmp.source"
  mv -T -- "$plan_tmp.source" "$plan_tmp"
fi

# Validate the canonical input before filtering: selection must not hide errors.
validate_plan() {
  jq -e '
  def nonempty: type == "string" and length > 0;
  def stable_id: nonempty and test("^[a-z0-9][a-z0-9._:/-]*[a-z0-9]$|^[a-z0-9]$");
  def compact_row:
    type == "object"
    and (keys | sort) == [
      "expectedOutcome", "profileId", "rowId", "runnerClass", "setId", "timeoutClass"
    ]
    and (.rowId | stable_id)
    and (.setId | stable_id)
    and (.profileId | stable_id)
    and (.runnerClass | nonempty)
    and (.timeoutClass | nonempty)
    and (.expectedOutcome | nonempty);
  .schemaVersion == 1
  and (.dormant | type == "boolean")
  and (.sourceRevision | nonempty)
  and (.system | nonempty)
  and (.selectedSets | type == "number" and floor == . and . >= 0)
  and (.sets | type == "array")
  and (.releases | type == "array")
  and (.rows | type == "array")
  and (.coverage | type == "array")
  and (.matrix | type == "object")
  and (.matrix.include | type == "array" and length <= 256 and all(compact_row))
  and (.counts | type == "object")
  and (.counts.catalogReleases == (.releases | length))
  and (.counts.normalizedReleases == (.releases | length))
  and (.counts.plannedMembers == ([.sets[].members | length] | add // 0))
  and (.counts.plannedRows == (.rows | length))
  and (.counts.matrixRows == (.matrix.include | length))
  and (.counts.requiredProfilePlatformTuples == ([.rows[] | select(.scope == "set")] | length))
  and (.counts.activeOracles == ([.sets[].oracleIds[]] | length))
  and (.counts.coverageTuples == (.coverage | length))
  and (([.sets[].kernelVersion] | unique | length) == (.sets | length))
  and (.selectedSets == (.sets | length))
  and (([.sets[].id] | unique | length) == (.sets | length))
  and (([.rows[].rowId] | unique | length) == (.rows | length))
  and (([.matrix.include[].rowId] | sort) == ([.rows[].rowId] | sort))
  and (
    if .selectedSets == 0 then
      .dormant == true
      and (.sets | length) == 0
      and (.releases | length) == 0
      and (.rows | length) == 0
      and (.coverage | length) == 0
    else
      .dormant == false
      and (.sets | all(
        (.id | stable_id)
        and (.targetRequirements.kernelBuildRevision | type == "number" and floor == . and . > 0)
        and .targetRequirements == {
          kernelVersion: .kernelVersion,
          kernelBuildRevision: .targetRequirements.kernelBuildRevision,
          mode: "additive", unameProtocol: "vpsadminos-additive-uname-v1"
        }
        and (.members | type == "array" and length > 0)
        and (.oracleIds | type == "array")
      ))
      and (.counts.coverageTuples == (.coverage | length))
    end
  )
  ' "$1" >/dev/null
}
validate_plan "$plan_tmp" || { echo "invalid canonical livepatch plan" >&2; exit 1; }
if [[ -n "$head" ]]; then
  [[ $(jq -er '.sourceRevision' "$plan_tmp") == "$head" ]] || {
    echo "canonical plan source does not match discovery head" >&2
    exit 1
  }
fi

# Only literal selector values may be ignored; retain every other byte.
selector_only() {
  [[ -n "$base" ]] || {
    echo "selector comparison requires base and head commits" >&2
    exit 1
  }
  git show "$base:os/packages/linux/available-kernels.nix" >"$plan_tmp.base" || { echo "unavailable selector base source" >&2; exit 1; }
  git show "$head:os/packages/linux/available-kernels.nix" >"$plan_tmp.head" || { echo "unavailable selector head source" >&2; exit 1; }
  local status=0
  jq -en --rawfile before "$plan_tmp.base" --rawfile after "$plan_tmp.head" '
    def normalize:
      reduce ["stableKernelVersion", "unstableKernelVersion"][] as $key
        (.;
          if . == null then null else
          ("(?m)^(?<prefix>[ \t]*" + $key + "[ \t]*=[ \t]*\")[0-9]+[.][0-9]+[.][0-9]+(?<suffix>\"[ \t]*;)") as $literal
          | if ([scan($literal)] | length) != 1
               or ([scan("(?m)^[ \t]*" + $key + "[ \t]*=")] | length) != 1
            then null
            else sub($literal; "\(.prefix)VERSION\(.suffix)")
            end
          end
        );
    ($before | normalize) as $old
    | ($after | normalize) as $new
    | $old != null and $new != null and $old == $new
  ' >/dev/null || status=$?
  if ((status > 1)); then
    echo "selector comparison failed" >&2
    exit "$status"
  fi
  return "$status"
}

selected_versions=()
shared=false
if [[ -n "$changed_paths" ]]; then
  [[ -f "$changed_paths" && ! -L "$changed_paths" ]] || {
    echo "changed-path input must be a regular non-symlink file" >&2
    exit 1
  }

  declare -A changed_kernels=()
  version_pattern='(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'
  while IFS= read -r -d "$path_delimiter" path || [[ -n "$path" ]]; do
    [[ -n "$path" ]] || continue
    if [[ "$path" == nix/flake/containers.nix ]]; then
      echo "livepatch discovery: guest-only container exports changed" >&2
    elif [[ "$path" == os/livepatches/batches/default.nix ]]; then
      shared=true
    elif [[ "$path" =~ ^os/livepatches/batches/($version_pattern)/([1-9][0-9]*)/(.+)$ ]]; then
      kernel_version=${BASH_REMATCH[1]}
      ordinal=${BASH_REMATCH[5]}
      if jq -e --arg version "$kernel_version" '.sets | any(.kernelVersion == $version)' "$plan_tmp" >/dev/null; then
        changed_kernels["$kernel_version"]=1
      else
        [[ -n "$base" ]] || {
          echo "requested kernel is absent from the canonical plan: $kernel_version" >&2
          exit 1
        }
        git cat-file -e "$base:os/livepatches/batches/$kernel_version/$ordinal/default.nix"
        git ls-tree -r --name-only -z "$head" -- "os/livepatches/batches/$kernel_version/" >"$plan_tmp.tree"
        [[ ! -s "$plan_tmp.tree" ]] || {
          echo "absent livepatch target was not fully removed: $kernel_version" >&2
          exit 1
        }
        echo "livepatch discovery: removed target $kernel_version" >&2
      fi
    elif [[ "$path" == os/livepatches/batches/* ]]; then
      echo "malformed livepatch batch path: $path" >&2
      exit 1
    elif [[ "$path" =~ ^os/packages/linux/catalog/($version_pattern)\.nix$ ]]; then
      kernel_version=${BASH_REMATCH[1]}
      if jq -e --arg version "$kernel_version" '.sets | any(.kernelVersion == $version)' "$plan_tmp" >/dev/null; then
        changed_kernels["$kernel_version"]=1
      fi
    elif [[ "$path" == os/packages/linux/catalog/* ]]; then
      echo "malformed kernel catalog path: $path" >&2
      exit 1
    elif [[ "$path" == os/packages/linux/available-kernels.nix ]]; then
      if selector_only; then
        echo "livepatch discovery: only stable/unstable selector literals changed" >&2
      else
        shared=true
      fi
    else
      case "$path" in
        .gitattributes|.github/workflows/livepatch.yml|.github/workflows/livepatch-qualification.yml|\
        flake.nix|flake.lock|nix/flake/*|libosctl/*|os/default.nix|os/configs/qemu.nix|os/configs/tests.nix|\
        os/livepatches/*|os/modules/config/kernel*.nix|os/modules/module-list.nix|\
        os/modules/nixos-modules.nix|os/modules/os-modules.nix|os/modules/services/livepatches/*|\
        os/modules/system/boot/qemu.nix|os/overlays/*|os/packages/kpatch-build/*|os/packages/linux/*|\
        os/packages/livepatch-module/*|os/packages/ruby-source-gem-config.nix|os/packages/ruby/*|\
        os/packages/zfs/*|osvm/*|test-runner.sh|test-runner/*|tests/all-tests.nix|tests/make-template.nix|\
        tests/make-test.nix|tests/test-configs/ci.nix|tests/test-configs/livepatch-regression.nix|\
        tests/configs/vpsadminos/base.nix|tests/configs/vpsadminos/livepatch*.nix|tests/machines/vpsadminos/*|\
        tests/suite/kernel/livepatch*.nix|tests/suite/kernel/livepatch*/*|\
        tools/livepatch/*)
          shared=true
          ;;
      esac
    fi
  done <"$changed_paths"

  if [[ "$shared" == true && "$affected_only" == false ]]; then
    mapfile -t selected_versions < <(jq -r '.sets[].kernelVersion' "$plan_tmp")
    echo "livepatch discovery: shared inputs select all retained sets" >&2
  elif ((${#changed_kernels[@]})); then
    mapfile -t selected_versions < <(printf '%s\n' "${!changed_kernels[@]}" | LC_ALL=C sort)
  else
    echo "livepatch discovery: no affected livepatch targets" >&2
  fi
elif ((${#kernel_versions[@]})); then
  declare -A requested_kernels=()
  for kernel_version in "${kernel_versions[@]}"; do
    [[ "$kernel_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      echo "invalid kernel version: $kernel_version" >&2
      exit 1
    }
    [[ -z "${requested_kernels[$kernel_version]:-}" ]] || {
      echo "duplicate requested kernel version: $kernel_version" >&2
      exit 1
    }
    requested_kernels["$kernel_version"]=1
    selected_versions+=("$kernel_version")
  done
fi

if [[ -n "$changed_paths" || ${#kernel_versions[@]} -gt 0 ]]; then
  selected_json=$(printf '%s\n' "${selected_versions[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')
  jq --argjson selectedVersions "$selected_json" '
    . as $plan
    | [
        $selectedVersions[] as $kernelVersion
        | [$plan.sets[] | select(.kernelVersion == $kernelVersion)] as $matches
        | if ($matches | length) == 1 then
            $matches[0]
          elif ($matches | length) == 0 then
            error("requested kernel is absent from the canonical plan: \($kernelVersion)")
          else
            error("canonical plan has duplicate sets for kernel: \($kernelVersion)")
          end
      ] as $sets
    | [$sets[].id] as $setIds
    | [$sets[].members[].release] as $memberReleases
    | [.releases[] | select(.release as $release | $memberReleases | index($release))] as $releases
    | [.rows[] | select(.setId as $setId | $setIds | index($setId))] as $rows
    | [.coverage[] | select(.setId as $setId | $setIds | index($setId))] as $coverage
    | [.matrix.include[] | select(.setId as $setId | $setIds | index($setId))] as $matrix
    | .sets = $sets
    | .releases = $releases
    | .rows = $rows
    | .coverage = $coverage
    | .matrix.include = $matrix
    | .selectedSets = ($sets | length)
    | .dormant = (($sets | length) == 0)
    | .counts.catalogReleases = ($releases | length)
    | .counts.normalizedReleases = ($releases | length)
    | .counts.plannedMembers = ([$sets[].members[]] | length)
    | .counts.requiredProfilePlatformTuples = ([$rows[] | select(.scope == "set")] | length)
    | .counts.activeOracles = ([$sets[].oracleIds[]] | length)
    | .counts.coverageTuples = ($coverage | length)
    | .counts.plannedRows = ($rows | length)
    | .counts.matrixRows = ($matrix | length)
  ' "$plan_tmp" >"$plan_tmp.selected"
  mv -T -- "$plan_tmp.selected" "$plan_tmp"
fi

validate_plan "$plan_tmp" || { echo "invalid canonical livepatch plan" >&2; exit 1; }

jq -c '{include: .matrix.include}' "$plan_tmp" >"$matrix_tmp"
[[ $(wc -c <"$matrix_tmp") -lt 65536 ]] || {
  echo "compact matrix exceeds 64 KiB" >&2
  exit 1
}

chmod 0644 "$plan_tmp" "$matrix_tmp"
mv -T -- "$plan_tmp" "$plan_output"
mv -T -- "$matrix_tmp" "$matrix_output"
trap - EXIT HUP INT TERM
