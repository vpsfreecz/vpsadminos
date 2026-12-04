#!/usr/bin/env bash

set -euo pipefail

exec "$BASH" "$(dirname -- "$0")/../../../2/qualification/validators/network-backlog-unregister-serialization.sh" \
  --expected-adapter os/livepatches/batches/6.12.113/6/qualification/helpers/conntrack-ipv6-nexthdr-offset.nix \
  --expected-fix-id conntrack-ipv6-nexthdr-offset \
  --expected-operation-label 'valid IPv6 fragment reassembly with conntrack and nftables counter progress' \
  --expected-oracle-id conntrack-ipv6-fragment-operation-safety \
  --expected-validator os/livepatches/batches/6.12.113/6/qualification/validators/conntrack-ipv6-nexthdr-offset.sh \
  "$@"
