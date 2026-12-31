#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/11/qualification/helpers/signalfd-immutable-signal-exclusion/default.nix \
  --expected-fix-id signalfd-immutable-signal-exclusion \
  --expected-operation-label 'blocked self-signal poll and exact-once read through updated signalfd masks' \
  --expected-oracle-id signalfd-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/11/qualification/validators/signalfd-immutable-signal-exclusion.sh \
  "$@"
