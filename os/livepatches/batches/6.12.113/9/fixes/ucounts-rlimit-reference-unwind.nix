{
  id = "ucounts-rlimit-reference-unwind";
  patchIds = [ "ucounts-take-rlimit-reference-before-limit" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "b505e2bf49547930fa89f7ffeaed7ccb6737a93b";
    };
    status = "stable";
    stable = "b505e2bf49547930fa89f7ffeaed7ccb6737a93b";
    upstream = "b14fcabd34e02c40f72d3cd1e9bd4fd18df40ff1";
  };
  cves = [ "CVE-2026-99950" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "inc_rlimit_get_ucounts";
      sympos = 0;
    }
  ];
  oracleIds = [ ];
}
