#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/7/qualification/helpers/container-affinity-short-mask.nix \
  --expected-fix-id container-affinity-short-mask \
  --expected-operation-label 'native and compat host-sized self-affinity with exact nonempty mask' \
  --expected-oracle-id container-affinity-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/7/qualification/validators/container-affinity-short-mask.sh \
  "$@"
