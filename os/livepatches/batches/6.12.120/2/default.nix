{ batchLib }:

{
  batch = {
    release = "6.12.120.2";
    kernelVersion = "6.12.120";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      # Based on the configured kernel's disassembly; artifact admission must verify it.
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
        release = "6.12.120.1";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "use the container load source for tracked sysinfo callers, with the native host fallback";
      removal = "remove and converge only this tip before removing its predecessor";
      recovery = "does not retract previously returned load values";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.120";
    anchor = "release-6-12-120-2";
  };
}
