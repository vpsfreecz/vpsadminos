{
  id = "file-capability-empty-write-validation";
  patchIds = [ "xattr-validate-empty-file-capability" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "a0d86d8e7297fb51b924642fe256b4a8d70ff7c7";
    };
    status = "stable";
    stable = "a0d86d8e7297fb51b924642fe256b4a8d70ff7c7";
    upstream = "0f4a9e682f7fa5becc3af7204606d9bf4780e425";
  };
  cves = [ "CVE-2026-139129" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "vfs_setxattr";
      sympos = 0;
    }
  ];
  oracleIds = [ "file-capability-operation-safety" ];
}
