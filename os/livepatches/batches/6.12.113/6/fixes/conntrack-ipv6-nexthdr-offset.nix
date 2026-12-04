{
  id = "conntrack-ipv6-nexthdr-offset";
  patchIds = [ "conntrack-avoid-truncating-ipv6-nexthdr-offset" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "55cd1d227de0caa8ab5e0440c2701d3b438d3fb6";
    };
    status = "stable";
    stable = "55cd1d227de0caa8ab5e0440c2701d3b438d3fb6";
    upstream = "48d522b65fb0ce2bd54f8f5838d77b48afcf1f3e";
  };
  cves = [ "CVE-2026-139281" ];
  prerequisites = [ ];
  functions = [
    {
      object = "nf_defrag_ipv6";
      symbol = "nf_ct_frag6_gather";
      sympos = 0;
    }
  ];
  oracleIds = [ "conntrack-ipv6-fragment-operation-safety" ];
}
