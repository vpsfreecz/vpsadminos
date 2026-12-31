{
  id = "skb-zerocopy-stream-accounting";
  patchIds = [ "skb-uncharge-trimmed-zerocopy" ];
  provenance = {
    source = {
      repository = "vpsfreecz/linux";
      commit = "09a17f40272f3163af138e5dd4e848b88fdb1a48";
    };
    status = "stable";
    stable = "b6472e8db25035f727390d3afcd45b38b02e30d1";
    upstream = "8b67debdfbf6b370312ebec5c9e0a1c39b5c7733";
  };
  cves = [ "CVE-2026-143210" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "skb_zerocopy_iter_stream";
      sympos = 0;
    }
  ];
  oracleIds = [ "skb-zerocopy-stream-operation-safety" ];
}
