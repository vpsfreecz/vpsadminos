#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/11/qualification/helpers/cpu-nanosleep-timer-cleanup/default.nix \
  --expected-fix-id cpu-nanosleep-timer-cleanup \
  --expected-operation-label 'successful process-CPU-clock sleep with live helper progress and joined cleanup' \
  --expected-oracle-id cpu-nanosleep-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/11/qualification/validators/cpu-nanosleep-timer-cleanup.sh \
  "$@"
