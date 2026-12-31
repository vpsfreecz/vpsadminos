#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/12/qualification/helpers/mqueue-notification-final-release/default.nix \
  --expected-fix-id mqueue-notification-final-release \
  --expected-operation-label 'private unlinked POSIX message queue payload and priority round trip with last close' \
  --expected-oracle-id mqueue-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/12/qualification/validators/mqueue-notification-final-release.sh \
  "$@"
