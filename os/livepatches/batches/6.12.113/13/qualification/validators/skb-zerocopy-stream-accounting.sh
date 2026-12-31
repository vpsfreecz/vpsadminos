#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/13/qualification/helpers/skb-zerocopy-stream-accounting/default.nix \
  --expected-fix-id skb-zerocopy-stream-accounting \
  --expected-operation-label 'private scatter-gather capable TCP zerocopy send with exact delivery and completion ID zero' \
  --expected-oracle-id skb-zerocopy-stream-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/13/qualification/validators/skb-zerocopy-stream-accounting.sh \
  "$@"
