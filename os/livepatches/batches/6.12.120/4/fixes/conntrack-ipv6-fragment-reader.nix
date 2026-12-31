{
  id = "conntrack-ipv6-fragment-reader";
  patchIds = [ "conntrack-bridge-ipv6-fragment-head-formats" ];
  provenance = {
    source = {
      repository = "vpsfreecz/linux";
      commit = "e90521dce27b51818e2d804129180b91baf93e35";
    };
    status = "stable";
    upstream = "e048a66805d89abb1694a6cdb3353a0ec2322792";
    stable = "d2335c72c2e8504fcfc9aa0081c1ac77c74103fa";
  };
  cves = [ "CVE-2026-157642" ];
  prerequisites = [ ];
  functions = [
    {
      object = "nf_defrag_ipv6";
      symbol = "nf_ct_frag6_gather";
      sympos = 0;
    }
  ];
  oracleIds = [ "conntrack-ipv6-transport-operation-safety" ];
}
