{ batchLib }:

{
  batch = {
    release = "6.12.113.9";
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
            symbol = "inc_rlimit_get_ucounts";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "do_dec_rlimit_put_ucounts";
            sympos = 1;
          }
        ];
        imports = [
          ".klp.sym.vmlinux.put_ucounts,0"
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
        release = "6.12.113.8";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "keep rlimit ucount references balanced during new charges, rejection unwind and matching release";
      removal = "converge and remove the whole intact pair before its predecessor; future calls return to the predecessor implementation without replaying charges or releases";
      recovery = "does not repair earlier reference imbalance, use-after-free or failed namespace/task state";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-9";
  };
}
