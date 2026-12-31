{
  id = "skcipher-receive-iterator-progress";
  patchIds = [ "skcipher-rewind-rounded-output" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "b4526c0966888aafecead8956910de7318969d48";
    };
    status = "stable";
    stable = "b4526c0966888aafecead8956910de7318969d48";
    upstream = "2f90facc7b94934653eb7ebfadcc25d503b89196";
  };
  cves = [ "CVE-2026-138879" ];
  prerequisites = [ ];
  functions = [
    {
      object = "algif_skcipher";
      symbol = "skcipher_recvmsg";
      sympos = 1;
    }
  ];
  oracleIds = [ "skcipher-operation-safety" ];
}
