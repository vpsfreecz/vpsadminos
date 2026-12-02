# Internal derived view of the full canonical qualification documents.
_livepatch_context_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

livepatch_context() (
  [[ $# -eq 3 ]] || { echo 'livepatch_context requires PLAN CAPTURE ROW_ID' >&2; return 2; }
  local plan_bytes capture_bytes plan_sha capture_sha input
  for input in "$1" "$2"; do
    [[ -f "$input" && ! -L "$input" ]] || {
      echo "qualification input must be a regular non-symlink file: $input" >&2
      return 1
    }
  done
  # Bash retains every byte, including trailing newlines; a literal NUL is not JSON.
  if IFS= read -r -d '' plan_bytes <"$1"; then return 1; fi
  if IFS= read -r -d '' capture_bytes <"$2"; then return 1; fi
  plan_sha=$(printf '%s' "$plan_bytes" | sha256sum) || return
  capture_sha=$(printf '%s' "$capture_bytes" | sha256sum) || return
  jq -cen -L "$_livepatch_context_dir" \
    --slurpfile plan <(printf '%s' "$plan_bytes") \
    --slurpfile capture <(printf '%s' "$capture_bytes") \
    --arg rowId "$3" --arg planSha256 "${plan_sha%% *}" --arg captureSha256 "${capture_sha%% *}" '
      include "qualification-context";
      if ($plan | length) != 1 or ($capture | length) != 1 then
        error("expected one canonical document per input")
      else $plan[0] | qualification_context($capture[0]; $rowId; $planSha256; $captureSha256) end
    '
)
