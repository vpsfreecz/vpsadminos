{ batchLib }:

{
  batch = {
    release = "6.12.120.1";
    kernelVersion = "6.12.120";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      # Source-reviewed hypothesis; strict target-bound artifact admission is pending.
      expected = {
        callbacks = [ ];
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
        imports = [
          ".klp.sym.vmlinux.__ia32_compat_sys_sched_getaffinity.cold,1"
          ".klp.sym.vmlinux.__ia32_sys_sched_getaffinity.cold,1"
          ".klp.sym.vmlinux.__x64_sys_sched_getaffinity.cold,1"
          ".klp.sym.vmlinux.compat_put_bitmap,0"
          ".klp.sym.vmlinux.fake_affinity_cpumask,0"
          ".klp.sym.vmlinux.find_task_by_vpid,0"
          ".klp.sym.vmlinux.sched_getaffinity,0"
          ".klp.sym.vmlinux.security_task_getscheduler,0"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [
          ".klp.rela.vmlinux..text"
        ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = null;
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "accept a fitting short userspace buffer only for an authorized virtual affinity snapshot";
      removal = "remove and converge this release to restore the native kernel";
      recovery = "does not restart applications whose affinity-dependent initialization already failed";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.120";
    anchor = "release-6-12-120-1";
  };
}
