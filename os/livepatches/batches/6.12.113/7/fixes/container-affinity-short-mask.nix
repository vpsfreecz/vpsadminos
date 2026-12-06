{
  id = "container-affinity-short-mask";
  patchIds = [ "container-accept-virtual-affinity-buffer" ];
  provenance = {
    source = {
      repository = "vpsfreecz/linux";
      commit = "243846693169adda697bd0c1661aa52b80affa2f";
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
      symbol = "__ia32_compat_sys_sched_getaffinity";
      sympos = 0;
    }
    {
      object = "vmlinux";
      symbol = "__ia32_sys_sched_getaffinity";
      sympos = 0;
    }
    {
      object = "vmlinux";
      symbol = "__x64_sys_sched_getaffinity";
      sympos = 0;
    }
  ];
  oracleIds = [ "container-affinity-operation-safety" ];
}
