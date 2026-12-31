{
  id = "ipv4-icmp-socket-family";
  patchIds = [ "ipv4-icmp-socket-family" ];
  provenance = {
    source = {
      repository = "local/ipv4-icmp-socket-family-port";
      commit = "258b838928bca7d0b0a4aa6c3b340d089bd100fa";
    };
    status = "stable";
    upstream = "10d1066aa67c856816581a4c474dc57db092078e";
    stable = "5cba3d0c7932668cd32212844f7141672c735b65";
  };
  cves = [ "CVE-2026-157840" ];
  prerequisites = [ ];
  functions = [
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
    {
      object = "vmlinux";
      symbol = "__udp4_lib_err";
      sympos = 0;
    }
  ];
  oracleIds = [ ];
}
