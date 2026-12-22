#!/usr/bin/env bash
set -euo pipefail

target="refs/heads/${GITHUB_REF_NAME:?}"
message=$(mktemp)
trap 'rm -f "$message"' EXIT
printf '%s\n' 'os: update packaged gem dependencies' > "$message"

for attempt in 1 2; do
  base=$(git rev-parse HEAD)
  nix develop .#gem-update --command make gems
  git add os/packages/*/Gemfile os/packages/*/Gemfile.lock os/packages/*/gemset.nix
  if ! git diff --cached --quiet; then
    git commit -F "$message"
    if git push origin "HEAD:$target"; then
      exit 0
    fi
  fi

  # Even a clean result can be stale if the inputs changed during generation.
  git fetch --no-tags origin "$target"
  tip=$(git rev-parse FETCH_HEAD)
  if [[ $tip == "$(git rev-parse HEAD)" ]]; then
    echo "Packaged gems are up to date on $target."
    exit 0
  fi

  # Never replay lockfiles, force a push or retry an unchanged target.
  if [[ $attempt == 2 || $tip == "$base" ]] || ! git merge-base --is-ancestor "$base" "$tip"; then
    echo "Cannot safely regenerate for $target at $tip." >&2
    exit 1
  fi
  echo "$target advanced, regenerating once at $tip."
  git switch --detach "$tip"
done
