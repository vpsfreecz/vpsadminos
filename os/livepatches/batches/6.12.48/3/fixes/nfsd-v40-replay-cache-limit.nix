{
  id = "nfsd-v40-replay-cache-limit";
  patchIds = [ "nfsd-v40-replay-cache-limit" ];
  provenance = {
    source = {
      repository = "local/nfsd-xdr-replay-port";
      commit = "f2729bc14b40982a61ffc30312c09e2aa4bb147f";
    };
    status = "stable";
    upstream = "5133b61aaf437e5f25b1b396b14242a6bb0508e2";
    stable = "dad0c3c0a8e5d1d6eb0fc455694ce3e25e6c57d0";
  };
  cves = [ "CVE-2026-31402" ];
  prerequisites = [ ];
  functions = [
    {
      object = "nfsd";
      symbol = "nfsd4_encode_operation";
      sympos = 0;
    }
  ];
  oracleIds = [ "nfsd-v40-lock-operation-safety" ];
}
