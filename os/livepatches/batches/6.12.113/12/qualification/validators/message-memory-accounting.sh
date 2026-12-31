#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/12/qualification/helpers/message-memory-accounting/default.nix \
  --expected-fix-id message-memory-accounting \
  --expected-operation-label 'private SysV message type and payload round trip with final queue removal' \
  --expected-oracle-id message-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/12/qualification/validators/message-memory-accounting.sh \
  "$@"
