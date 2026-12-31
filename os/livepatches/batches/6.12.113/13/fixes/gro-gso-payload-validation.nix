{
  id = "gro-gso-payload-validation";
  patchIds = [ "gro-validate-gso-payload" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "8cbc7f5da4e03cf527d61e0c96c866ebd0032c7a";
    };
    status = "stable";
    stable = "8cbc7f5da4e03cf527d61e0c96c866ebd0032c7a";
    upstream = "de788d8a7032475f900c16e9cc0c1417f4f719eb";
  };
  cves = [ "CVE-2026-139100" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "dev_gro_receive";
      sympos = 1;
    }
    {
      object = "vmlinux";
      symbol = "tcp_gro_receive";
      sympos = 0;
    }
  ];
  oracleIds = [ "gro-operation-safety" ];
}
