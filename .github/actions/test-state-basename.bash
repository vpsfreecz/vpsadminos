# shellcheck shell=bash
# Shared test state identity; callers validate numeric repository/run/attempt IDs.
test_state_ordinary_row_pattern='o(0|[1-9][0-9]?|1[0-9]{2}|2[0-4][0-9]|25[0-5])'
test_state_basename_pattern="^os-test-runner-([0-9]+)-([0-9]+)-([0-9]+)(-${test_state_ordinary_row_pattern})?$"

test_state_basename() {
  local basename="os-test-runner-${TEST_STATE_REPOSITORY_ID}-${TEST_STATE_RUN_ID}-${TEST_STATE_RUN_ATTEMPT}"

  if [[ -v TEST_STATE_ORDINARY_ROW ]]; then
    if [[ ! "$TEST_STATE_ORDINARY_ROW" =~ ^${test_state_ordinary_row_pattern}$ ]]; then
      echo '::error::TEST_STATE_ORDINARY_ROW must be o followed by a decimal index from 0 to 255' >&2
      return 1
    fi

    basename+="-$TEST_STATE_ORDINARY_ROW"
  fi

  printf '%s\n' "$basename"
}
