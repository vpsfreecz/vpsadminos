{
  id = "container-affinity-visible-mask-intersection";
  patchIds = [ "container-affinity-visible-mask-intersection" ];
  provenance = {
    source = {
      repository = "vpsfreecz/linux";
      commit = "06feea8560f4b313760167389be811b4092bcf99";
    };
    status = "downstream-only";
    upstream = null;
    stable = null;
  };
  cves = [ ];
  prerequisites = [ ];
  functions = [
    {
      object = "vmlinux";
      symbol = "sched_setaffinity";
      sympos = 0;
    }
  ];
  oracleIds = [ ];
}
