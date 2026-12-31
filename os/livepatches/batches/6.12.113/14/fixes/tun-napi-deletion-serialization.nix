{
  id = "tun-napi-deletion-serialization";
  patchIds = [ "tun-lock-napi-deletion" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "b4ba1f5d3e954b62c295529436e2a6883d875027";
    };
    status = "stable";
    stable = "b4ba1f5d3e954b62c295529436e2a6883d875027";
    upstream = "6c799b4998c87bb44574bb090b8728bb3b3dbc47";
  };
  cves = [ "CVE-2026-139182" ];
  prerequisites = [ ];
  functions = [
    {
      object = "tun";
      symbol = "tun_net_uninit";
      sympos = 1;
    }
  ];
  oracleIds = [ "tun-napi-operation-safety" ];
}
