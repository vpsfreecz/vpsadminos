{
  id = "ipv6-fragment-ownership";
  patchIds = [ "ipv6-orphan-queued-fragments" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "81a43a0e3057804a032e5b7b64e21e742645b788";
    };
    status = "stable";
    stable = "81a43a0e3057804a032e5b7b64e21e742645b788";
    upstream = "5dfa91a5ec53cfbf907a1fca095ac3ac7a4e94c9";
  };
  cves = [ "CVE-2026-100050" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "ipv6_frag_rcv";
      sympos = 1;
    }
  ];
  oracleIds = [ "ipv6-fragment-operation-safety" ];
}
