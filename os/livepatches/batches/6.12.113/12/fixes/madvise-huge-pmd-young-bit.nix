{
  id = "madvise-huge-pmd-young-bit";
  patchIds = [ "madvise-preserve-huge-pmd-young-bit" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "866940b1ccbf8061528986484eac73e44f8a1c52";
    };
    status = "stable";
    stable = "866940b1ccbf8061528986484eac73e44f8a1c52";
    upstream = "246c8cc33438a71c28f9b86baa492d9a0a130316";
  };
  cves = [ "CVE-2026-99918" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "madvise_cold_or_pageout_pte_range";
      sympos = 1;
    }
  ];
  oracleIds = [ ];
}
