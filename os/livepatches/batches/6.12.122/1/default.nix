{ batchLib }:

{
  batch = {
    release = "6.12.122.1";
    kernelVersion = "6.12.122";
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
      predecessorBatch = null;
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "report tracked container load averages through native and compat sysinfo";
      removal = "reverse this release to restore native sysinfo load selection for future calls";
      recovery = "does not retract host load averages returned before convergence";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.122";
    anchor = "release-6-12-122-1";
  };
}
