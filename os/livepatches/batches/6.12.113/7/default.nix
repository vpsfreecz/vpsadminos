{ batchLib }:

{
  batch = {
    release = "6.12.113.7";
    kernelVersion = "6.12.113";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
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
      predecessorBatch = {
        release = "6.12.113.6";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "accept a fitting short userspace buffer only for an authorized virtual affinity snapshot";
      removal = "remove and converge this affinity tier before removing its predecessor";
      recovery = "does not restart applications whose affinity-dependent initialization already failed";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-7";
  };
}
