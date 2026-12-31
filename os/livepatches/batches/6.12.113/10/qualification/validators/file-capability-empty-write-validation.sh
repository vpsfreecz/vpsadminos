#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/10/qualification/helpers/file-capability-empty-write-validation/default.nix \
  --expected-fix-id file-capability-empty-write-validation \
  --expected-operation-label 'valid file-capability roundtrips and retained metadata under the initial mapping' \
  --expected-oracle-id file-capability-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/10/qualification/validators/file-capability-empty-write-validation.sh \
  "$@"
