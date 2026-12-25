{
  id = "ipv4-tcp-option-lifetime-rcu";
  patchIds = [ "ipv4-tcp-option-lifetime-rcu" ];
  provenance = {
    source = {
      repository = "gregkh/linux";
      commit = "11a03ce3c4a62d84c10ccdfe47f8075006498568";
    };
    status = "stable";
    upstream = "e3f33b0a1d89d738e2b913dab519226eaf76e15b";
    stable = "11a03ce3c4a62d84c10ccdfe47f8075006498568";
  };
  cves = [ "CVE-2026-98432" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "inet_sock_destruct";
      sympos = 0;
    }
    {
      object = "vmlinux";
      symbol = "tcp_v4_reqsk_destructor";
      sympos = 1;
    }
  ];
  oracleIds = [ ];
}
