#!/usr/bin/env bash

set -euo pipefail
umask 077

usage() {
  echo "usage: tools/livepatch/capture.sh --plan FILE --output FILE --evidence-dir DIR [--diagnostics-dir DIR]" >&2
  exit 2
}

plan=
output=
evidence_dir=
diagnostics_dir=
while (($#)); do
  case "$1" in
    --diagnostics-dir)
      (($# >= 2)) || usage
      diagnostics_dir=$2
      shift 2
      ;;
    --evidence-dir)
      (($# >= 2)) || usage
      evidence_dir=$2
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
    *) usage ;;
  esac
done

[[ -n "$plan" && -n "$output" && -n "$evidence_dir" ]] || usage
[[ -f "$plan" && ! -L "$plan" ]] || {
  echo "plan must be a regular non-symlink file" >&2
  exit 1
}
[[ ! -e "$output" && ! -L "$output" ]] || {
  echo "refusing pre-existing capture output: $output" >&2
  exit 1
}
[[ ! -e "$evidence_dir" && ! -L "$evidence_dir" ]] || {
  echo "refusing pre-existing evidence directory: $evidence_dir" >&2
  exit 1
}
mkdir -- "$evidence_dir"
evidence_dir=$(readlink -e -- "$evidence_dir")
[[ -d "$evidence_dir" && ! -L "$evidence_dir" ]] || {
  echo "capture evidence must be a non-symlink directory" >&2
  exit 1
}
if [[ -n "$diagnostics_dir" ]]; then
  [[ ! -e "$diagnostics_dir" && ! -L "$diagnostics_dir" ]] || {
    echo "refusing pre-existing diagnostics directory: $diagnostics_dir" >&2
    exit 1
  }
  mkdir -m 0700 -- "$diagnostics_dir"
  diagnostics_dir=$(readlink -e -- "$diagnostics_dir")
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/livepatch-capture.XXXXXX")
output_tmp=$(mktemp "$(dirname -- "$output")/.livepatch-capture.XXXXXX")
cleanup() {
  rm -rf -- "$work"
  rm -f -- "$output_tmp"
}
trap cleanup EXIT HUP INT TERM

# Failed evidence is a bounded diagnostic subset, never a qualified capture.
diagnostic_copy() {
  local relative=$1 primary=$2 base=${3:-$kept}
  local source="$base/$relative" destination="$artifact/$relative" size digest
  if [[ ! -e "$source" && ! -L "$source" ]]; then
    state=missing
  elif [[ ! -f "$source" || -L "$source" || $(readlink -e -- "$source") != "$source" ]]; then
    state=unsafe
  else
    size=$(stat -c %s -- "$source")
    if [[ -e "$destination" || -L "$destination" ]]; then
      state=duplicate
    elif ((files >= 63 || bytes + size > 134152192)); then
      state=limit
    else
      mkdir -p -m 0700 -- "$(dirname -- "$destination")"
      cp --no-dereference -- "$source" "$destination"
      [[ -f "$destination" && ! -L "$destination" ]] || return 1
      chmod 0600 -- "$destination"
      size=$(stat -c %s -- "$destination")
      if ((bytes + size > 134152192)); then
        rm -- "$destination"
        return 1
      fi
      digest=$(sha256sum "$destination" | cut -d' ' -f1)
      files=$((files + 1))
      bytes=$((bytes + size))
      jq -nc --arg path "$relative" --arg sha256 "$digest" --argjson bytes "$size" \
        '{path: $path, status: "copied", sha256: $sha256, bytes: $bytes}' >>"$inventory"
      return 0
    fi
  fi
  jq -nc --arg path "$relative" --arg status "$state" \
    '{path: $path, status: $status}' >>"$inventory"
  if [[ "$primary" == true || "$state" != missing ]]; then
    complete=false
  fi
}

collect_failure() {
  local build_status=$1 kept= line failure= gap= module_sha= relative
  local keeps=0 failures=0 malformed=false files=0 bytes=0 complete=true state objects=0
  local artifact="$diagnostics_dir/artifact" inventory="$work/diagnostic-files.jsonl"
  local receipt="$work/diagnostics.json" receipt_size
  mkdir -m 0700 -- "$artifact" "$diagnostics_dir/private"
  cp -- "$work/build.stdout" "$work/build.stderr" "$diagnostics_dir/private/"
  : >"$inventory"
  while IFS= read -r line; do
    if [[ "$line" == *'keeping build directory'* ]]; then
      keeps=$((keeps + 1))
      if [[ "$line" =~ ^note:\ keeping\ build\ directory\ \'([^\']+)\'$ ]]; then
        kept=${BASH_REMATCH[1]}
      elif [[ "$line" =~ ^note:\ keeping\ build\ directory\ \"([^\"]+)\"$ ]]; then
        kept=${BASH_REMATCH[1]}
      else
        malformed=true
      fi
    fi
    if [[ "$line" =~ ^error:\ builder\ for\ \'([^\']+)\'\ failed ]] \
      || [[ "$line" =~ ^error:\ Cannot\ build\ \'([^\']+)\'\. ]]; then
      failure=${BASH_REMATCH[1]}
      failures=$((failures + 1))
    fi
  done <"$work/build.stderr"
  if ((keeps != 1 || failures != 1)) || [[ "$malformed" == true || "$failure" != "$selected_drv" ]]; then
    gap='missing, ambiguous or unrelated Nix keep-failed diagnostic'
  elif [[ ! -d "$kept" || -L "$kept" || ! -r "$kept" || ! -x "$kept" \
    || $(readlink -e -- "$kept") != "$kept" ]]; then
    gap='failed build directory is unavailable, noncanonical or unsafe'
  else
    # Keep the host locator private; the uploaded inventory uses relative paths.
    printf '%s\n' "$kept" >"$diagnostics_dir/private/kept-directory"
    echo "kept failed build for diagnostic extraction/review: $kept" >&2
    if [[ -f "$kept/$selected_module.ko" && ! -L "$kept/$selected_module.ko" \
      && $(readlink -e -- "$kept/$selected_module.ko") == "$kept/$selected_module.ko" ]]; then
      if [[ $(stat -c %s -- "$kept/$selected_module.ko") -le 134152192 ]]; then
        module_sha=$(sha256sum "$kept/$selected_module.ko" | cut -d' ' -f1)
      fi
    fi
    if [[ -e "$kept/inspection.json" || -L "$kept/inspection.json" ]]; then
      if [[ ! -f "$kept/inspection.json" || -L "$kept/inspection.json" \
        || $(readlink -e -- "$kept/inspection.json") != "$kept/inspection.json" ]] \
        || [[ $(stat -c %s -- "$kept/inspection.json") -gt 134152192 ]] \
        || ! jq -e --arg name "$selected_module" --arg hash "$module_sha" \
          '.module.name == $name and .module.sha256 == $hash' "$kept/inspection.json" >/dev/null; then
        gap='emitted inspection contradicts the selected module identity'
      fi
    fi
  fi
  diagnostic_copy expected-manifest.json true "$work"
  if [[ -z "$gap" ]]; then
    for relative in "$selected_module.ko" inspection.json closure.json tmp/cache/tmp/changed_objs; do
      diagnostic_copy "$relative" true
    done
    if [[ -f "$artifact/tmp/cache/tmp/changed_objs" ]]; then
      while IFS= read -r relative || [[ -n "$relative" ]]; do
        objects=$((objects + 1))
        if ((objects > 64)); then
          complete=false
          jq -nc '{path: "tmp/cache/tmp/changed_objs", status: "object limit"}' >>"$inventory"
          break
        fi
        if [[ "$relative" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_.+-]+)*\.o$ \
          && ${#relative} -le 1024 && "$relative" != *'/../'* && "$relative" != *'/./'* ]]; then
          diagnostic_copy "tmp/cache/tmp/output/$relative" true
        else
          complete=false
          jq -nc '{path: "tmp/cache/tmp/changed_objs", status: "unsafe object path"}' >>"$inventory"
        fi
      done <"$artifact/tmp/cache/tmp/changed_objs"
    fi
    for relative in tmp/cache/build.log tmp/cache/tmp/Module.symvers \
      tmp/cache/tmp/target-Module.symvers tmp/cache/tmp/dependency-Module.symvers \
      src/Module.symvers src/include/linux/vpsadminos-livepatch-build.h; do
      diagnostic_copy "$relative" false
    done
  else
    complete=false
  fi
  if ! jq -n --arg sourceRevision "$source_revision" --arg flakeLockSha256 "$flake_lock_sha256" \
    --arg setId "$set_id" --arg release "$release" --arg producerAttr "$producer_attr" \
    --arg gap "$gap" --argjson buildExit "$build_status" --argjson complete "$complete" \
    --slurpfile selected "$work/producer.json" --slurpfile files "$inventory" \
    '{sourceRevision: $sourceRevision, flakeLockSha256: $flakeLockSha256,
      setId: $setId, release: $release, producerAttr: $producerAttr,
      selected: ($selected[0] | del(.manifest)),
      buildCommand: ["nix", "build", "--keep-failed", "--no-link", "--print-out-paths", ($selected[0].drvPath + "^out")],
      buildExit: $buildExit,
      complete: $complete, gap: $gap, files: $files,
      retention: "kept sandbox pending diagnostic extraction/review; no automatic deletion"}' \
    >"$receipt" || [[ $(stat -c %s -- "$receipt") -gt 65536 ]]; then
    # Validate in private scratch: a large inventory must not consume the
    # upload's reserved receipt budget or replace the original build status.
    jq -n --arg sourceRevision "$source_revision" --arg release "$release" \
      --arg flakeLockSha256 "$flake_lock_sha256" --arg setId "$set_id" \
      --arg producerAttr "$producer_attr" --arg drvPath "$selected_drv" \
      --arg outputPath "$selected_output" \
      --argjson buildExit "$build_status" --argjson copiedFiles "$files" \
      --argjson copiedBytes "$bytes" \
      '{sourceRevision: $sourceRevision, flakeLockSha256: $flakeLockSha256,
        setId: $setId, release: $release, producerAttr: $producerAttr, buildExit: $buildExit,
        selected: {drvPath: $drvPath, outputPath: $outputPath, outputs: ["out"]},
        buildCommand: ["nix", "build", "--keep-failed", "--no-link", "--print-out-paths", ($drvPath + "^out")],
        complete: false, gap: "diagnostic receipt exceeded its size limit or rendering failed",
        copiedFiles: $copiedFiles, copiedBytes: $copiedBytes, inventoryComplete: false}' >"$receipt.compact"
    mv -T -- "$receipt.compact" "$receipt"
  fi
  receipt_size=$(stat -c %s -- "$receipt")
  ((receipt_size <= 65536 && files + 1 <= 64 && bytes + receipt_size <= 134217728))
  mv -T -- "$receipt" "$artifact/diagnostics.json"
}

tools/livepatch/discover.sh \
  --input "$plan" \
  --plan "$work/validated-plan.json" \
  --matrix "$work/matrix.json"
cmp -- "$plan" "$work/validated-plan.json"

source_revision=$(git rev-parse HEAD)
flake_lock_sha256=$(sha256sum flake.lock | cut -d' ' -f1)
plan_source=$(jq -er '.sourceRevision // empty' "$plan")
[[ "$plan_source" == "$source_revision" ]] || {
  echo "plan source revision does not match HEAD" >&2
  exit 1
}

jq -n \
  --arg sourceRevision "$source_revision" \
  --arg flakeLockSha256 "$flake_lock_sha256" \
  '{
    schemaVersion: 1,
    sourceRevision: $sourceRevision,
    flakeLockSha256: $flakeLockSha256,
    selectedSets: 0,
    sets: [],
    counts: { plannedMembers: 0, capturedMembers: 0 },
    rawBuildLogIdentity: "per-realization-only"
  }' >"$work/capture.json"

while IFS= read -r set; do
  set_id=$(jq -er '.id' <<<"$set")
  members_file="$work/members.json"
  printf '[]\n' >"$members_file"

  while IFS= read -r member; do
    release=$(jq -er '.release' <<<"$member")
    producer_attr=$(jq -er '.producerAttr' <<<"$member")
    nix eval --json ".#${producer_attr}" --apply \
      'producer: { inherit (producer) drvPath outputs manifest; outputPath = producer.outPath; }' >"$work/producer.json"
    jq -e --arg release "$release" '
      .outputs == ["out"] and (.drvPath | startswith("/nix/store/") and endswith(".drv"))
      and (.outputPath | startswith("/")) and .manifest.batch.release == $release
      and .manifest.schemaVersion == 1 and .manifest.mode == "additive"
      and (.manifest.moduleName | test("^lp_[A-Za-z0-9_]+$"))
    ' "$work/producer.json" >/dev/null
    selected_drv=$(jq -er '.drvPath' "$work/producer.json")
    selected_output=$(jq -er '.outputPath' "$work/producer.json")
    selected_module=$(jq -er '.manifest.moduleName' "$work/producer.json")
    jq -S '.manifest' "$work/producer.json" >"$work/expected-manifest.json"
    if LC_ALL=C NO_COLOR=1 TERM=dumb nix build --keep-failed --no-link --print-out-paths \
      "${selected_drv}^out" >"$work/build.stdout" 2>"$work/build.stderr"; then
      cat -- "$work/build.stderr" >&2
    else
      build_status=$?
      cat -- "$work/build.stderr" >&2 || true
      if [[ -n "$diagnostics_dir" ]]; then
        set +e
        (set -e; collect_failure "$build_status")
        collection_status=$?
        set -e
        ((collection_status == 0)) || echo "failed-build diagnostic collection incomplete (status $collection_status)" >&2
      fi
      exit "$build_status"
    fi
    mapfile -t outputs <"$work/build.stdout"
    ((${#outputs[@]} == 1)) || {
      echo "producer attribute $producer_attr returned ${#outputs[@]} outputs" >&2
      exit 1
    }
    [[ "${outputs[0]}" == "$selected_output" ]] || {
      echo "producer output does not match the evaluated selection" >&2
      exit 1
    }
    producer=$(readlink -e -- "${outputs[0]}")
    [[ -d "$producer" ]] || {
      echo "producer output is unavailable: $producer" >&2
      exit 1
    }

    structured="$producer/share/vpsadminos-livepatch"
    manifest="$structured/manifest.json"
    inspection="$structured/inspection.json"
    closure="$structured/closure.json"
    expected="$structured/expected-inspection.json"
    raw="$producer/livepatch-evidence"
    for path in "$manifest" "$inspection" "$closure" "$expected" \
      "$structured/framework.patch" "$structured/generated-header.h" \
      "$raw/build.log" "$raw/changed-objects.txt"; do
      [[ -f "$path" && ! -L "$path" ]] || {
        echo "producer evidence is missing or unsafe: $path" >&2
        exit 1
      }
    done
    jq -S . "$manifest" >"$work/installed-manifest.json"
    cmp -- "$work/expected-manifest.json" "$work/installed-manifest.json"

    install_path=$(jq -er '.installPath' "$manifest")
    module_name=$(jq -er '.moduleName' "$manifest")
    module=$(readlink -e -- "$producer/$install_path")
    [[ -f "$module" ]] || {
      echo "manifest module is unavailable: $producer/$install_path" >&2
      exit 1
    }
    module_sha256=$(sha256sum "$module" | cut -d' ' -f1)
    manifest_sha256=$(sha256sum "$manifest" | cut -d' ' -f1)
    inspection_sha256=$(sha256sum "$inspection" | cut -d' ' -f1)
    closure_sha256=$(sha256sum "$closure" | cut -d' ' -f1)
    expected_sha256=$(sha256sum "$expected" | cut -d' ' -f1)
    framework_sha256=$(sha256sum "$structured/framework.patch" | cut -d' ' -f1)
    generated_header_sha256=$(sha256sum "$structured/generated-header.h" | cut -d' ' -f1)
    changed_objects_sha256=$(sha256sum "$raw/changed-objects.txt" | cut -d' ' -f1)
    build_log_sha256=$(sha256sum "$raw/build.log" | cut -d' ' -f1)
    target_id=$(jq -er '.kernelTarget.id' "$manifest")
    input_digest=$(jq -er '.inputDigest' "$manifest")
    vermagic=$(jq -er '.module.vermagic' "$inspection")
    deriver=$(nix-store --query --deriver "$producer")
    [[ "$deriver" == "$selected_drv" ]] || {
      echo "producer deriver is invalid: $deriver" >&2
      exit 1
    }
    nix-store --query --requisites "$producer" | LC_ALL=C sort -u >"$work/requisites"
    [[ -s "$work/requisites" ]] || {
      echo "producer requisites are empty" >&2
      exit 1
    }

    jq -e \
      --arg release "$release" \
      --arg moduleName "$module_name" \
      --arg moduleSha256 "$module_sha256" '
        .schemaVersion == 1
        and .batch.release == $release
        and .mode == "additive"
        and .moduleName == $moduleName
        and (.inputDigest | test("^[0-9a-f]{64}$"))
      ' "$manifest" >/dev/null
    jq -e \
      --arg moduleName "$module_name" \
      --arg moduleSha256 "$module_sha256" \
      --slurpfile expected "$expected" '
        def canonical_callbacks: sort_by([.kind, .object, .symbol]);

        .schemaVersion == 1
        and .module.name == $moduleName
        and .module.sha256 == $moduleSha256
        and .module.livepatch == "Y"
        and .buildInvocation.nonReplaceRequested == true
        and ([.functions[] | {object, symbol, sympos}] == [$expected[0].functions[] | {object, symbol, sympos}])
        and .imports == $expected[0].imports
        and .relocations == $expected[0].relocations
        and (.callbacks | canonical_callbacks) == ($expected[0].callbacks | canonical_callbacks)
        and .states == $expected[0].states
        and .framework == $expected[0].framework
      ' "$inspection" >/dev/null
    jq -e '.schemaVersion == 1 and .matches == true and .mismatches == {}' "$closure" >/dev/null

    member_evidence="$evidence_dir/$release"
    mkdir -- "$member_evidence"
    cp -a -- "$structured" "$member_evidence/structured"
    cp -a -- "$raw" "$member_evidence/raw"
    cp -- "$work/requisites" "$member_evidence/requisites.txt"

    jq -n \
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
      --arg sourceRevision "$source_revision" \
      --arg flakeLockSha256 "$flake_lock_sha256" \
      --arg deriver "$deriver" \
      --arg expectedInspectionSha256 "$expected_sha256" \
      --arg frameworkSha256 "$framework_sha256" \
      --arg generatedHeaderSha256 "$generated_header_sha256" \
      --arg changedObjectsSha256 "$changed_objects_sha256" \
      --arg buildLogSha256 "$build_log_sha256" \
      --rawfile requisites "$work/requisites" '
        {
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
            expectedInspectionSha256: $expectedInspectionSha256,
            frameworkSha256: $frameworkSha256,
            generatedHeaderSha256: $generatedHeaderSha256,
            changedObjectsSha256: $changedObjectsSha256,
            buildLogSha256: $buildLogSha256,
            buildLogIdentity: "per-realization-only"
          }
        }
      ' >"$work/member.json"
    jq --slurpfile member "$work/member.json" '. + [$member[0]]' \
      "$members_file" >"$members_file.next"
    mv -T -- "$members_file.next" "$members_file"
  done < <(jq -c '.members[]' <<<"$set")

  jq -n --arg id "$set_id" --slurpfile members "$members_file" \
    '{id: $id, members: $members[0]}' >"$work/set.json"
  jq --slurpfile set "$work/set.json" '
    .sets += [$set[0]]
    | .selectedSets = (.sets | length)
    | .counts.capturedMembers = ([.sets[].members | length] | add // 0)
  ' "$work/capture.json" >"$work/capture.next"
  mv -T -- "$work/capture.next" "$work/capture.json"
done < <(jq -c '.sets[]' "$plan")

planned_members=$(jq -er '.counts.plannedMembers' "$plan")
jq --argjson plannedMembers "$planned_members" \
  '.counts.plannedMembers = $plannedMembers' "$work/capture.json" >"$output_tmp"

tools/livepatch/verify.sh \
  --plan "$plan" \
  --capture "$output_tmp" \
  --evidence-dir "$evidence_dir" \
  >/dev/null
chmod 0644 "$output_tmp"
mv -T -- "$output_tmp" "$output"
trap - EXIT HUP INT TERM
rm -rf -- "$work"
