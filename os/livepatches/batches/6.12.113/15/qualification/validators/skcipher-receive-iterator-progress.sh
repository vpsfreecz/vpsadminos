#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/15/qualification/helpers/skcipher-receive-iterator-progress/default.nix \
  --expected-fix-id skcipher-receive-iterator-progress \
  --expected-operation-label 'synchronous single-block CBC socket I/O with exact count and bytes' \
  --expected-oracle-id skcipher-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/15/qualification/validators/skcipher-receive-iterator-progress.sh \
  "$@"
