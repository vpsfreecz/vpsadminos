#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/13/qualification/helpers/ipv6-fragment-ownership/default.nix \
  --expected-fix-id ipv6-fragment-ownership \
  --expected-operation-label 'private low-MTU UDP6 reassembly counters and exact datagram delivery' \
  --expected-oracle-id ipv6-fragment-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/13/qualification/validators/ipv6-fragment-ownership.sh \
  "$@"
