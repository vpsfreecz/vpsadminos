#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/14/qualification/helpers/tun-napi-deletion-serialization/default.nix \
  --expected-fix-id tun-napi-deletion-serialization \
  --expected-operation-label 'private nonpersistent TAP deletion with one idle attached NAPI queue' \
  --expected-oracle-id tun-napi-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/14/qualification/validators/tun-napi-deletion-serialization.sh \
  "$@"
