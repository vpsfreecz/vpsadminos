{
  id = "nfsd-secinfo-no-name-cleanup";
  patchIds = [ "nfsd-secinfo-no-name-cleanup" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "161d1aaeb04d620d3692639700512bb5038c1e10";
    };
    status = "stable";
    upstream = "9e18e83b8846a5c3fe13fc8a464b4865d33996c6";
    stable = "161d1aaeb04d620d3692639700512bb5038c1e10";
  };
  cves = [ "CVE-2026-53398" ];
  prerequisites = [ ];
  functions = [
    {
      object = "nfsd";
      symbol = "nfsd4_decode_nl4_server";
      sympos = 1;
    }
    {
      object = "nfsd";
      symbol = "nfsd4_decode_secinfo_no_name";
      sympos = 1;
    }
  ];
  oracleIds = [ ];
}
