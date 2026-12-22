{
  id = "container-sysinfo-loadavg";
  patchIds = [ "sysinfo-use-container-loadavg" ];
  provenance = {
    source = {
      repository = "vpsfreecz/linux";
      commit = "22b531a15b21fb6631fecb059e1684163570d626";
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
      symbol = "do_sysinfo.isra.0";
      sympos = 1;
    }
  ];
  oracleIds = [ ];
}
