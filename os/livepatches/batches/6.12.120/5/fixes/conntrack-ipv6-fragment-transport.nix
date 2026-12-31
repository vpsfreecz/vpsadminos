{
  id = "conntrack-ipv6-fragment-transport";
  patchIds = [ "conntrack-preserve-ipv6-fragment-transport" ];
  provenance = {
    source = {
      repository = "vpsfreecz/linux";
      commit = "4bceec43ad417794c210b5652f590c0f9f726d0a";
    };
    status = "stable";
    upstream = "e048a66805d89abb1694a6cdb3353a0ec2322792";
    stable = "d2335c72c2e8504fcfc9aa0081c1ac77c74103fa";
  };
  cves = [ "CVE-2026-157642" ];
  prerequisites = [ "conntrack-ipv6-fragment-reader" ];
  functions = [
    {
      object = "nf_defrag_ipv6";
      symbol = "nf_ct_frag6_gather";
      sympos = 0;
    }
  ];
  oracleIds = [ ];
}
