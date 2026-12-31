{
  id = "ipv4-icmp-socket-family";
  patchIds = [ "ipv4-ignore-icmp-for-ipv6-only-sockets" ];
  provenance = {
    source = {
      repository = "vpsfreecz/linux";
      commit = "e495176d96df23e99bb38d2fff5693be9566cc8e";
    };
    status = "stable";
    stable = "5cba3d0c7932668cd32212844f7141672c735b65";
    upstream = "10d1066aa67c856816581a4c474dc57db092078e";
  };
  cves = [ "CVE-2026-157840" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "__udp4_lib_err";
      sympos = 0;
    }
    {
      object = "vmlinux";
      symbol = "ipv4_sk_update_pmtu";
      sympos = 0;
    }
    {
      object = "vmlinux";
      symbol = "tcp_v4_err";
      sympos = 0;
    }
  ];
  oracleIds = [ ];
}
