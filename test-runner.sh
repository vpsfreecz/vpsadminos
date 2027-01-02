#!/bin/sh
set -e

ROOT="$(cd "$(dirname "$0")" && pwd)"
ci_opt_in=${TEST_RUNNER_CI_BUILD_ROOT+x}
ci_build_root=${TEST_RUNNER_CI_BUILD_ROOT-}
unset TEST_RUNNER_CI_BUILD_ROOT

ci_refuse() {
  printf '%s\n' "test-runner: $1" >&2
  exit 1
}

# Internal ordinary-CI opt-in. The prepared workspace owns these links until
# its existing cleanup; neither source/input paths nor state IDs grant writes.
# Consume the key locally so it cannot change nested build or runner commands.
if [ "$ci_opt_in" = x ]; then
  case "$ci_build_root" in
    /*) ;;
    *) ci_refuse 'CI build root must be an existing absolute directory below the filesystem root' ;;
  esac
  [ "$ci_build_root" != / ] || ci_refuse 'CI build root must be an existing absolute directory below the filesystem root'
  ci_physical_root=$(cd "$ci_build_root" 2>/dev/null && pwd -P) || ci_refuse 'CI build root must be an existing absolute directory below the filesystem root'
  [ "$ci_physical_root" = "$ci_build_root" ] || ci_refuse 'CI build root must not contain symlinks or path traversal'
  ci_checkout=$(cd "$ROOT" && pwd -P)
  case "$ci_build_root/" in
    "$ci_checkout/"*) ci_refuse 'CI build root and checkout must not contain one another' ;;
  esac
  case "$ci_checkout/" in
    "$ci_build_root/"*) ci_refuse 'CI build root and checkout must not contain one another' ;;
  esac
else
  mkdir -p "$ROOT/result"
fi

if TEST_RUNNER_REPO_REV="$(git -C "$ROOT" rev-parse --verify HEAD 2>/dev/null)"; then
  export TEST_RUNNER_REPO_REV
else
  unset TEST_RUNNER_REPO_REV
  [ "$ci_opt_in" != x ] || ci_refuse 'cannot read the CI checkout revision'
fi

if [ "$ci_opt_in" = x ]; then
  ci_build=$(mktemp -d "$ci_build_root/test-runner-ci.XXXXXXXX") || ci_refuse 'cannot create a private CI build directory'
  runner=$ci_build/test-runner
else
  runner=$ROOT/result/test-runner
fi

nix build \
  --out-link "$runner" \
  "$ROOT#test-runner" \
  > /dev/null

if [ "$ci_opt_in" = x ]; then
  ci_top=$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null) || ci_refuse 'cannot read the CI checkout root'
  [ "$ci_top" = "$ci_checkout" ] || ci_refuse 'CI checkout is not the Git top-level directory'
  ci_head=$(git -C "$ROOT" rev-parse --verify 'HEAD^{commit}' 2>/dev/null) || ci_refuse 'cannot verify the CI checkout revision'
  [ "$ci_head" = "$TEST_RUNNER_REPO_REV" ] || ci_refuse 'CI checkout revision changed'
  GIT_OPTIONAL_LOCKS=0 git -C "$ROOT" -c core.filemode=true diff --no-ext-diff --no-textconv --quiet -- \
    2>/dev/null || ci_refuse 'CI checkout has tracked changes or cannot be checked'
  GIT_OPTIONAL_LOCKS=0 git -C "$ROOT" -c core.filemode=true diff --cached --no-ext-diff --no-textconv --quiet -- \
    2>/dev/null || ci_refuse 'CI checkout has staged changes or cannot be checked'
  # Keep NUL-delimited names private, check exit and emptiness independently,
  # then remove only our new scratch file. Never clean or whitelist source dirt.
  ci_extra_status=0
  GIT_OPTIONAL_LOCKS=0 git -C "$ROOT" ls-files --others --directory -z -- . ':!.git' \
    >"$ci_build/checkout-extras" 2>/dev/null || ci_extra_status=$?
  ci_has_extras=false
  [ ! -s "$ci_build/checkout-extras" ] || ci_has_extras=true
  rm -f -- "$ci_build/checkout-extras"
  [ "$ci_extra_status" -eq 0 ] || ci_refuse 'cannot check the CI checkout for extra content'
  [ "$ci_has_extras" = false ] || ci_refuse 'CI checkout contains extra content'
fi

export TEST_RUNNER_REPO_ROOT="$ROOT"
exec "$runner/bin/test-runner" "$@"
