#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/13/qualification/helpers/gro-gso-payload-validation/default.nix \
  --expected-fix-id gro-gso-payload-validation \
  --expected-operation-label 'private multi-segment TCP with verified sender TSO off and receiver GRO on then off' \
  --expected-oracle-id gro-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/13/qualification/validators/gro-gso-payload-validation.sh \
  "$@"
