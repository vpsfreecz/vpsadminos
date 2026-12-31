{
  id = "signalfd-immutable-signal-exclusion";
  patchIds = [ "signalfd-exclude-immutable-signals" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "ffd5a804f79ef6f7e57f04ad226f356dbebd6986";
    };
    status = "stable";
    stable = "ffd5a804f79ef6f7e57f04ad226f356dbebd6986";
    upstream = "d72e0fb3b00c6a1146bcfd7186ad9f6f609ba236";
  };
  cves = [ "CVE-2026-138997" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "signalfd_poll";
      sympos = 1;
    }
    {
      object = "vmlinux";
      symbol = "signalfd_read_iter";
      sympos = 1;
    }
  ];
  oracleIds = [ "signalfd-operation-safety" ];
}
