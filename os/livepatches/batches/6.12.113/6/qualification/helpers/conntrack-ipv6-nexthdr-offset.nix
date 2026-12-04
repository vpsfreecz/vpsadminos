args@{ pkgs, ... }:
import ../../../2/qualification/helpers/network-backlog-unregister-serialization.nix (
  args
  // {
    profile = {
      fixId = "conntrack-ipv6-nexthdr-offset";
      oracleId = "conntrack-ipv6-fragment-operation-safety";
      toolName = "conntrack-ipv6-fragment-operation";
      operationLabel = "valid IPv6 fragment reassembly with conntrack and nftables counter progress";
      kernelModules = [
        "nf_conntrack"
        "nf_conntrack_netlink"
        "nf_defrag_ipv6"
        "nf_tables"
      ];
      extraPackages = [ pkgs.conntrack-tools ];
      cleanupFixture = ''
        if test -f "$state_dir/receiver.pid"; then
          receiver_pid=$(cat "$state_dir/receiver.pid")
          if [[ "$receiver_pid" =~ ^[0-9]+$ ]] && kill -0 "$receiver_pid" 2>/dev/null; then
            kill "$receiver_pid"
            wait "$receiver_pid" 2>/dev/null || true
          fi
        fi
        ip netns del lp6-receiver >/dev/null 2>&1 || true
        ip netns del lp6-sender >/dev/null 2>&1 || true
        ip link del lp6-send >/dev/null 2>&1 || true
        rm -f "$state_dir/receiver.pid" "$state_dir/receiver.py" \
          "$state_dir/receiver.log" "$state_dir/sender.py"
      '';
      setupFixture = ''
        cleanup_fixture

        ip netns add lp6-sender
        ip netns add lp6-receiver
        ip link add lp6-send type veth peer name lp6-recv
        ip link set lp6-send netns lp6-sender
        ip link set lp6-recv netns lp6-receiver
        ip -n lp6-sender link set lo up
        ip -n lp6-receiver link set lo up
        ip -n lp6-sender link set lp6-send mtu 1280
        ip -n lp6-receiver link set lp6-recv mtu 1280
        ip -n lp6-sender addr add fd42:612:113::1/64 dev lp6-send nodad
        ip -n lp6-receiver addr add fd42:612:113::2/64 dev lp6-recv nodad
        ip -n lp6-sender link set lp6-send up
        ip -n lp6-receiver link set lp6-recv up

        ip netns exec lp6-receiver nft -f - <<'NFT'
        table inet livepatch_fragment {
          counter received_fragments { }
          counter accepted_udp { }
          chain predefrag {
            type filter hook prerouting priority -450; policy accept;
            ip6 saddr fd42:612:113::1 ip6 daddr fd42:612:113::2 ip6 nexthdr 44 counter name received_fragments
          }
          chain input {
            type filter hook input priority filter; policy accept;
            ip6 saddr fd42:612:113::1 udp dport 38006 ct state new,established counter name accepted_udp accept
          }
        }
        NFT

        cat > "$state_dir/receiver.py" <<'PY'
        import hashlib
        import socket

        payload = (b"vpsadminos-livepatch-valid-ipv6-fragment-" * 160)[:4096]
        expected = hashlib.sha256(payload).hexdigest().encode("ascii")
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        sock.bind(("fd42:612:113::2", 38006))
        while True:
            data, peer = sock.recvfrom(8192)
            if data != payload:
                continue
            sock.sendto(expected, peer)
        PY

        cat > "$state_dir/sender.py" <<'PY'
        import hashlib
        import socket

        payload = (b"vpsadminos-livepatch-valid-ipv6-fragment-" * 160)[:4096]
        expected = hashlib.sha256(payload).hexdigest().encode("ascii")
        sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        sock.settimeout(5)
        sock.bind(("fd42:612:113::1", 38005))
        sock.sendto(payload, ("fd42:612:113::2", 38006))
        response, peer = sock.recvfrom(256)
        if peer[0] != "fd42:612:113::2" or peer[1] != 38006:
            raise SystemExit("unexpected reply endpoint")
        if response != expected:
            raise SystemExit("fragmented payload digest mismatch")
        PY

        ip netns exec lp6-receiver python3 "$state_dir/receiver.py" \
          > "$state_dir/receiver.log" 2>&1 &
        receiver_pid=$!
        printf '%s\n' "$receiver_pid" > "$state_dir/receiver.pid"
        kill -0 "$receiver_pid"
        for _ in $(seq 1 50); do
          if ip netns exec lp6-receiver ss -H -lun 'sport = :38006' | grep -F ':38006' >/dev/null; then
            receiver_ready=true
            break
          fi
          sleep 0.1
        done
        test "''${receiver_ready-false}" = true
      '';
      oneIteration = ''
        received_fragments_before=$(ip netns exec lp6-receiver \
          nft -j list counter inet livepatch_fragment received_fragments \
          | jq -er '[.nftables[].counter? | select(.name == "received_fragments") | .packets]
            | if length == 1 then .[0] else error("counter cardinality") end')
        packets_before=$(ip netns exec lp6-receiver \
          nft -j list counter inet livepatch_fragment accepted_udp \
          | jq -er '[.nftables[].counter? | select(.name == "accepted_udp") | .packets]
            | if length == 1 then .[0] else error("counter cardinality") end')
        [[ "$received_fragments_before" =~ ^[0-9]+$ ]]
        [[ "$packets_before" =~ ^[0-9]+$ ]]

        ip netns exec lp6-sender python3 "$state_dir/sender.py"

        received_fragments_after=$(ip netns exec lp6-receiver \
          nft -j list counter inet livepatch_fragment received_fragments \
          | jq -er '[.nftables[].counter? | select(.name == "received_fragments") | .packets]
            | if length == 1 then .[0] else error("counter cardinality") end')
        packets_after=$(ip netns exec lp6-receiver \
          nft -j list counter inet livepatch_fragment accepted_udp \
          | jq -er '[.nftables[].counter? | select(.name == "accepted_udp") | .packets]
            | if length == 1 then .[0] else error("counter cardinality") end')
        [[ "$received_fragments_after" =~ ^[0-9]+$ ]]
        [[ "$packets_after" =~ ^[0-9]+$ ]]
        fragment_delta=$((received_fragments_after - received_fragments_before))
        test "$fragment_delta" -ge 2
        test "$packets_after" -gt "$packets_before"
        ip netns exec lp6-receiver conntrack -L -f ipv6 -p udp \
          -s fd42:612:113::1 -d fd42:612:113::2 \
          --sport 38005 --dport 38006 2>/dev/null \
          | grep -F 'dport=38006' >/dev/null
      '';
    };
  }
)
