{ batchLib }:

{
  batch = {
    release = "6.12.113.8";
    kernelVersion = "6.12.113";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      # Based on the configured kernel; the emitted patch still requires admission.
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "vmlinux";
            symbol = "do_sysinfo.isra.0";
            sympos = 1;
          }
        ];
        imports = [
          ".klp.sym.vmlinux.get_avenrun,0"
          ".klp.sym.vmlinux.get_avenrun_fake,0"
          ".klp.sym.vmlinux.get_current_most_limited_memcg,0"
          ".klp.sym.vmlinux.memcg_page_state,0"
          ".klp.sym.vmlinux.nr_threads,0"
          ".klp.sym.vmlinux.si_swapinfo,0"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [ ".klp.rela.vmlinux..text" ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.113.7";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "report tracked container load averages through native and compat sysinfo";
      removal = "remove and converge this tier before its predecessor to restore host load averages for future sysinfo calls";
      recovery = "does not retract host load averages returned before convergence";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-8";
  };
}
