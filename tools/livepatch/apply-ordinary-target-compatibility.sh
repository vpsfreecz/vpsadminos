#!/usr/bin/env bash

set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: tools/livepatch/apply-ordinary-target-compatibility.sh \
  --capture FILE --set-id ID --inventory FILE --registry FILE --output FILE
EOF
  exit 2
}

capture=
set_id=
inventory=
registry=
output=
while (($#)); do
  case "$1" in
    --capture)
      (($# >= 2)) || usage
      capture=$2
      shift 2
      ;;
    --set-id)
      (($# >= 2)) || usage
      set_id=$2
      shift 2
      ;;
    --inventory)
      (($# >= 2)) || usage
      inventory=$2
      shift 2
      ;;
    --registry)
      (($# >= 2)) || usage
      registry=$2
      shift 2
      ;;
    --output)
      (($# >= 2)) || usage
      output=$2
      shift 2
      ;;
    *) usage ;;
  esac
done

[[ -n "$capture" && -n "$set_id" && -n "$inventory" && -n "$registry" && -n "$output" ]] || usage
for input in "$capture" "$inventory" "$registry"; do
  [[ -f "$input" && ! -L "$input" ]] || {
    echo "input must be a regular non-symlink file: $input" >&2
    exit 1
  }
done
[[ ! -e "$output" && ! -L "$output" ]] || {
  echo "output already exists: $output" >&2
  exit 1
}
output_dir=$(dirname -- "$output")
[[ -d "$output_dir" && ! -L "$output_dir" ]] || {
  echo "output directory must be a non-symlink directory: $output_dir" >&2
  exit 1
}

output_tmp=$(mktemp "$output_dir/.ordinary-target-compatibility.XXXXXX")
trap 'rm -f -- "$output_tmp"' EXIT HUP INT TERM

jq -n -e \
  --arg setId "$set_id" \
  --slurpfile capture "$capture" \
  --slurpfile inventory "$inventory" \
  --slurpfile registry "$registry" '
    def exact_keys($expected):
      type == "object" and (keys | sort) == ($expected | sort);
    def nonempty_string:
      type == "string" and length > 0;
    def safe_path:
      . as $path
      | nonempty_string
      and all([",", "{", "}", "*", "?", "[", "]", "\\"][];
        . as $metacharacter | ($path | contains($metacharacter) | not))
      and (explode | all(.[]; . >= 32 and . != 127));
    def allowed_target_exclusion($targetId):
      if $targetId == "configured-6-12-48-4f21727cba98" then
        (.path == "kernel/vpsadminos#misc-attrs"
          and .reason == "target-prerequisite:native-idmapped-file-attributes")
        or (.path == "zfs/mmap-write-truncate"
          and .reason == "target-prerequisite:zfs-mmap-write-truncate-helper")
        or (.path == "zfs/block-cloning-corruption"
          and .reason == "target-prerequisite:zfs-block-cloning")
      elif $targetId == "configured-6-12-48-6847b258af51" then
        (.path == "zfs/mmap-write-truncate"
          and .reason == "target-prerequisite:zfs-mmap-write-truncate-helper")
        or (.path == "kernel/vpsadminos#misc-attrs-native"
          and .reason == "target-scope:native-idmapped-file-attributes")
        or (.path == "zfs/block-cloning-corruption#clone"
          and .reason == "target-scope:zfs-enabled-block-cloning")
        or ((.path == "docker/arch#latest"
            or .path == "incus/arch#latest"
            or .path == "podman/arch#latest")
          and .reason == "target-scope:arch-alpm-landlock")
      else false
      end;
    def valid_inventory_row:
      exact_keys(["path", "reason", "status"])
      and (.path | safe_path)
      and (.status == "eligible" or .status == "excluded")
      and (.reason | nonempty_string)
      and (
        if .status == "eligible" then .reason == "eligible"
        else .reason != "eligible"
        end
      );
    def valid_exclusion($targetId):
      exact_keys(["path", "reason"])
      and (.path | safe_path)
      and (.reason | nonempty_string)
      and allowed_target_exclusion($targetId);
    def valid_target:
      . as $target
      | exact_keys(["exclusions", "targetId"])
      and (.targetId | nonempty_string and test("^[A-Za-z0-9][A-Za-z0-9._-]*$"))
      and (.exclusions | type == "array" and length > 0)
      and all(.exclusions[]; valid_exclusion($target.targetId))
      and (([.exclusions[].path] | unique | length) == (.exclusions | length));

    if ($capture | length) != 1 or ($inventory | length) != 1 or ($registry | length) != 1
    then error("each input must contain exactly one JSON value")
    else .
    end
    | $capture[0] as $captureDocument
    | $inventory[0] as $rows
    | $registry[0] as $registryDocument
    | if ($captureDocument | type) != "object"
        or $captureDocument.schemaVersion != 1
        or ($captureDocument.sets | type) != "array"
      then error("capture schema is invalid")
      else .
      end
    | ([ $captureDocument.sets[] | select(.id == $setId) ]) as $selectedSets
    | if ($selectedSets | length) != 1
      then error("capture must contain exactly one selected set")
      else .
      end
    | $selectedSets[0] as $selectedSet
    | if ($selectedSet.members | type) != "array" or ($selectedSet.members | length) == 0
        or (all($selectedSet.members[];
          (.identity | type) == "object" and (.identity.targetId | nonempty_string)) | not)
      then error("selected capture set has an invalid target identity")
      else .
      end
    | ([ $selectedSet.members[].identity.targetId ] | unique) as $targetIds
    | if ($targetIds | length) != 1
      then error("selected capture set must have exactly one target identity")
      else .
      end
    | $targetIds[0] as $targetId
    | if ($registryDocument | exact_keys(["schemaVersion", "targets"]) | not)
        or $registryDocument.schemaVersion != 1
        or ($registryDocument.targets | type) != "array"
        or (all($registryDocument.targets[]; valid_target) | not)
        or (([$registryDocument.targets[].targetId] | unique | length)
          != ($registryDocument.targets | length))
      then error("target compatibility registry schema is invalid")
      else .
      end
    | if ($rows | type) != "array" or ($rows | length) == 0
        or (all($rows[]; valid_inventory_row) | not)
        or (([$rows[].path] | unique | length) != ($rows | length))
      then error("ordinary inventory schema is invalid")
      else .
      end
    | ([ $registryDocument.targets[] | select(.targetId == $targetId) ]) as $matchingTargets
    | if ($matchingTargets | length) > 1
      then error("target compatibility registry is ambiguous")
      else .
      end
    | (if ($matchingTargets | length) == 1 then $matchingTargets[0].exclusions else [] end) as $exclusions
    | if all($exclusions[]; . as $exclusion
        | ([ $rows[] | select(.path == $exclusion.path) ] | length) == 1
          and ([ $rows[] | select(
            .path == $exclusion.path and .status == "eligible" and .reason == "eligible"
          ) ] | length) == 1)
      then .
      else error("mapped inventory path is missing, duplicated, or not initially eligible")
      end
    | if $targetId == "configured-6-12-48-6847b258af51" then
        if all(["kernel/vpsadminos#misc-attrs-zfs", "zfs/block-cloning-corruption#tank"][];
          . as $control | any($rows[];
            .path == $control and .status == "eligible" and .reason == "eligible"))
        then .
        else error("retained control is missing or not eligible")
        end
      else .
      end
    | $rows
    | map(. as $row
      | ([ $exclusions[] | select(.path == $row.path) ]) as $matches
      | if ($matches | length) == 1
        then .status = "excluded" | .reason = $matches[0].reason
        else .
        end)
  ' >"$output_tmp"

jq -e --slurpfile before "$inventory" '
  (length == ($before[0] | length))
  and ([.[].path] == [$before[0][].path])
' "$output_tmp" >/dev/null
mv -T -- "$output_tmp" "$output"
trap - EXIT HUP INT TERM
