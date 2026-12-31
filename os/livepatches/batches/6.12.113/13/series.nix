[
  {
    id = "ipv6-orphan-queued-fragments";
    path = ./patches/ipv6-orphan-queued-fragments.patch;
    fixIds = [ "ipv6-fragment-ownership" ];
  }
  {
    id = "gro-validate-gso-payload";
    path = ./patches/gro-validate-gso-payload.patch;
    fixIds = [ "gro-gso-payload-validation" ];
  }
  {
    id = "skb-uncharge-trimmed-zerocopy";
    path = ./patches/skb-uncharge-trimmed-zerocopy.patch;
    fixIds = [ "skb-zerocopy-stream-accounting" ];
  }
]
