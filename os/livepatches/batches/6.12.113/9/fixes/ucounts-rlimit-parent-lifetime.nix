{
  id = "ucounts-rlimit-parent-lifetime";
  patchIds = [ "ucounts-read-parent-before-final-put" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "a81dc6acbdbe145b7e5776fd317002a7cfbd769f";
    };
    status = "stable";
    stable = "a81dc6acbdbe145b7e5776fd317002a7cfbd769f";
    upstream = "38bf603d1ea5d5a65a9cb277df75327ffec01ff1";
  };
  cves = [ "CVE-2026-139089" ];
  prerequisites = [ "ucounts-rlimit-reference-unwind" ];
  functions = [
    {
      object = "vmlinux";
      symbol = "do_dec_rlimit_put_ucounts";
      sympos = 1;
    }
  ];
  oracleIds = [ ];
}
