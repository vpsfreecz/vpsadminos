#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: tools/livepatch/verify.sh --plan FILE --capture FILE [--evidence-dir DIR]
       tools/livepatch/verify.sh --plan FILE --capture FILE [--evidence-dir DIR] --row-id ID --result FILE
       tools/livepatch/verify.sh --plan FILE --results-dir DIR --output FILE
EOF
  exit 2
}

plan=
capture=
evidence_dir=
row_id=
result=
results_dir=
output=
while (($#)); do
  case "$1" in
    --capture)
      (($# >= 2)) || usage
      capture=$2
      shift 2
      ;;
    --evidence-dir)
      (($# >= 2)) || usage
      evidence_dir=$2
      shift 2
      ;;
    --plan)
      (($# >= 2)) || usage
      plan=$2
      shift 2
      ;;
    --output)
      (($# >= 2)) || usage
      output=$2
      shift 2
      ;;
    --result)
      (($# >= 2)) || usage
      result=$2
      shift 2
      ;;
    --row-id)
      (($# >= 2)) || usage
      row_id=$2
      shift 2
      ;;
    --results-dir)
      (($# >= 2)) || usage
      results_dir=$2
      shift 2
      ;;
    *) usage ;;
  esac
done

[[ -n "$plan" ]] || usage
campaign=false
if [[ -n "$results_dir" || -n "$output" ]]; then
  [[ -n "$results_dir" && -n "$output" ]] || usage
  [[ -z "$capture" && -z "$evidence_dir" && -z "$row_id" && -z "$result" ]] || usage
  campaign=true
else
  [[ -n "$capture" && -z "$output" ]] || usage
  if [[ -n "$row_id" || -n "$result" ]]; then
    [[ -n "$row_id" && -n "$result" ]] || usage
  fi
fi
for input in "$plan"; do
  [[ -f "$input" && ! -L "$input" ]] || {
    echo "input must be a regular non-symlink file: $input" >&2
    exit 1
  }
done

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
plan_sha256=$(sha256sum "$plan" | cut -d' ' -f1)
jq -en -L "$script_dir" --slurpfile plan "$plan" '
  include "qualification-context";
  if ($plan | length) != 1 then error("expected one canonical plan") else $plan[0] | validate_plan end
' >/dev/null

verify_result_file() {
  local selected_row_id=$1
  local selected_result=$2

  [[ -f "$selected_result" && ! -L "$selected_result" ]] || {
    echo "result must be a regular non-symlink file" >&2
    return 1
  }
  jq -e --arg rowId "$selected_row_id" --slurpfile plan "$plan" '
    ([ $plan[0].rows[] | select(.rowId == $rowId) ]
      | if length == 1 then .[0] else null end) as $row
    | $row != null
    and .schemaVersion == 1
    and .rowId == $rowId
    and (.accepted | type == "boolean")
    and (.runnerStatus | type == "number" and floor == .)
    and (.validator | type == "object")
    and .setId == $row.setId
    and .profileId == $row.profileId
    and (
      if $row.scope == "set" then
        $row.oracleIds == []
        and $row.validator == "builtin/generic-livepatch-safety-v1"
        and .validator.id == "builtin/generic-livepatch-safety-v1"
        and (.semantic | type == "object")
        and .semantic.schemaVersion == 1
        and .semantic.contract == "generic-livepatch-safety-v1"
        and .semantic.rowId == $row.rowId
        and .semantic.setId == $row.setId
        and .semantic.profileId == $row.profileId
        and .semantic.role == $row.role
        and .semantic.platform.id == $row.platform.id
      else
        true
      end
    )
  ' "$selected_result" >/dev/null
}

if $campaign; then
  [[ -d "$results_dir" && ! -L "$results_dir" ]] || {
    echo "results directory must be a non-symlink directory" >&2
    exit 1
  }
  [[ ! -e "$output" && ! -L "$output" ]] || {
    echo "campaign output already exists" >&2
    exit 1
  }
  mapfile -t receipts < <(find "$results_dir" -type f -name result.json -print | LC_ALL=C sort)
  expected=$(jq -er '.counts.matrixRows' "$plan")
  [[ ${#receipts[@]} -eq "$expected" ]] || {
    echo "receipt count does not match the plan" >&2
    exit 1
  }
  for receipt in "${receipts[@]}"; do
    receipt_row=$(jq -er '.rowId' "$receipt")
    verify_result_file "$receipt_row" "$receipt"
  done
  jq -s -e --slurpfile plan "$plan" '
    length == $plan[0].counts.matrixRows
    and (map(.rowId) | unique | length) == length
    and (map(.rowId) | sort) == ($plan[0].matrix.include | map(.rowId) | sort)
    and all(
      .schemaVersion == 1
      and .accepted == true
      and .runnerStatus == 0
      and .validator.status == "accepted"
    )
  ' "${receipts[@]}" </dev/null >/dev/null
  output_tmp=$(mktemp "$(dirname -- "$output")/.livepatch-results.XXXXXX")
  trap 'rm -f -- "$output_tmp"' EXIT HUP INT TERM
  jq -s --slurpfile plan "$plan" '{
    schemaVersion: 1,
    accepted: true,
    plannedRows: $plan[0].counts.matrixRows,
    receipts: sort_by(.rowId)
  }' "${receipts[@]}" </dev/null >"$output_tmp"
  jq -e '.schemaVersion == 1 and .accepted == true and .plannedRows == (.receipts | length)' \
    "$output_tmp" >/dev/null
  mv -T -- "$output_tmp" "$output"
  trap - EXIT HUP INT TERM
  exit 0
fi

[[ -f "$capture" && ! -L "$capture" ]] || {
  echo "input must be a regular non-symlink file: $capture" >&2
  exit 1
}
capture_sha256=$(sha256sum "$capture" | cut -d' ' -f1)
capture_path=$(readlink -e -- "$capture")
if [[ -n "$evidence_dir" ]]; then
  [[ -d "$evidence_dir" && ! -L "$evidence_dir" ]] || {
    echo "capture evidence must be a non-symlink directory" >&2
    exit 1
  }
  capture_evidence=$(readlink -e -- "$evidence_dir")
else
  capture_evidence="$(dirname -- "$capture_path")/livepatch-evidence"
fi
[[ -d "$capture_evidence" && ! -L "$capture_evidence" ]] || {
  echo "capture evidence must be a non-symlink directory" >&2
  exit 1
}

jq -en -L "$script_dir" --slurpfile plan "$plan" --slurpfile capture "$capture" '
  include "qualification-context";
  if ($plan | length) != 1 or ($capture | length) != 1 then error("expected canonical documents")
  else ($plan[0] | validate_plan) as $validatedPlan
    | $capture[0] | validate_capture($validatedPlan) end
' >/dev/null

source_revision=$(git rev-parse HEAD)
flake_lock_sha256=$(sha256sum flake.lock | cut -d' ' -f1)
[[ $(jq -er '.sourceRevision' "$capture") == "$source_revision" ]]
[[ $(jq -er '.flakeLockSha256' "$capture") == "$flake_lock_sha256" ]]

while IFS= read -r member; do
  release=$(jq -er '.release' <<<"$member")
  producer=$(jq -er '.identity.producer' <<<"$member")
  module=$(jq -er '.identity.module' <<<"$member")
  [[ -n "$release" && "$release" != */* && "$release" != "." && "$release" != ".." ]] || {
    echo "captured release is not a safe evidence path: $release" >&2
    exit 1
  }
  captured_member="$capture_evidence/$release"
  captured_raw="$captured_member/raw"
  captured_build_log="$captured_raw/build.log"
  [[ -d "$captured_member" && ! -L "$captured_member" \
    && -d "$captured_raw" && ! -L "$captured_raw" \
    && -f "$captured_build_log" && ! -L "$captured_build_log" ]] || {
    echo "captured build log is missing or unsafe: $captured_build_log" >&2
    exit 1
  }
  [[ $(sha256sum "$captured_build_log" | cut -d' ' -f1) \
    == $(jq -er '.audit.buildLogSha256' <<<"$member") ]]
  nix-store --option fallback false --realise "$producer" >/dev/null
  [[ -d "$producer" && -f "$module" ]] || {
    echo "captured producer/module is unavailable" >&2
    exit 1
  }
  structured="$producer/share/vpsadminos-livepatch"
  raw="$producer/livepatch-evidence"
  [[ -f "$raw/build.log" && ! -L "$raw/build.log" ]] || {
    echo "current producer build log is missing or unsafe" >&2
    exit 1
  }
  [[ $(sha256sum "$module" | cut -d' ' -f1) == $(jq -er '.identity.moduleSha256' <<<"$member") ]]
  [[ $(sha256sum "$structured/manifest.json" | cut -d' ' -f1) == $(jq -er '.identity.manifestSha256' <<<"$member") ]]
  [[ $(sha256sum "$structured/inspection.json" | cut -d' ' -f1) == $(jq -er '.identity.inspectionSha256' <<<"$member") ]]
  [[ $(sha256sum "$structured/closure.json" | cut -d' ' -f1) == $(jq -er '.identity.closureSha256' <<<"$member") ]]
  jq -e --arg name "$(jq -er '.identity.moduleName' <<<"$member")" \
    --arg digest "$(jq -er '.identity.inputDigest' <<<"$member")" \
    --arg target "$(jq -er '.identity.targetId' <<<"$member")" '
      .schemaVersion == 1
      and .mode == "additive"
      and .moduleName == $name
      and .inputDigest == $digest
      and .kernelTarget.id == $target
    ' "$structured/manifest.json" >/dev/null
  jq -e --arg name "$(jq -er '.identity.moduleName' <<<"$member")" \
    --arg sha "$(jq -er '.identity.moduleSha256' <<<"$member")" \
    --arg vermagic "$(jq -er '.identity.vermagic' <<<"$member")" '
      .schemaVersion == 1
      and .buildInvocation.nonReplaceRequested == true
      and .module.name == $name
      and .module.sha256 == $sha
      and .module.vermagic == $vermagic
    ' "$structured/inspection.json" >/dev/null
  jq -e '.schemaVersion == 1 and .matches == true and .mismatches == {}' \
    "$structured/closure.json" >/dev/null
  [[ $(nix-store --query --deriver "$producer") == $(jq -er '.audit.deriver' <<<"$member") ]]
  diff -u \
    <(nix-store --query --requisites "$producer" | LC_ALL=C sort -u) \
    <(jq -r '.audit.requisites[]' <<<"$member")
done < <(jq -c '.sets[].members[]' "$capture")

if [[ -n "$row_id" ]]; then
  verify_result_file "$row_id" "$result"
fi

[[ -f "$plan" && ! -L "$plan" && -f "$capture" && ! -L "$capture" ]]
[[ $(sha256sum "$plan" | cut -d' ' -f1) == "$plan_sha256" ]]
[[ $(sha256sum "$capture" | cut -d' ' -f1) == "$capture_sha256" ]]
jq -n \
  --arg planSha256 "$plan_sha256" \
  --arg captureSha256 "$capture_sha256" \
  '{schemaVersion: 1, verified: true, planSha256: $planSha256, captureSha256: $captureSha256}'
