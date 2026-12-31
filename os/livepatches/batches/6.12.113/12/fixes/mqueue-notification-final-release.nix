{
  id = "mqueue-notification-final-release";
  patchIds = [ "mqueue-release-final-notification" ];
  provenance = {
    source = {
      repository = "stable/linux";
      commit = "7fbc41dd8a3aaf620829f5875c9693e0ee905306";
    };
    status = "stable";
    stable = "7fbc41dd8a3aaf620829f5875c9693e0ee905306";
    upstream = "eb85469f0dd69ca145d63117450e14c31f67f698";
  };
  cves = [ "CVE-2026-139064" ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "mqueue_evict_inode";
      sympos = 1;
    }
  ];
  oracleIds = [ "mqueue-operation-safety" ];
}
