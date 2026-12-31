{ batchLib }:

{
  batch = {
    release = "6.12.113.10";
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
            symbol = "vfs_setxattr";
            sympos = 0;
          }
        ];
        imports = [
          ".klp.sym.vmlinux.cap_convert_nscap,0"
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
        release = "6.12.113.9";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "validate every file-capability xattr write through the existing capability conversion and permission checks";
      removal = "converge and remove only the active tip before its predecessor; future writes return to native validation without undoing completed writes";
      recovery = "does not repair prior malformed capability metadata or restore credentials; use the approved recovery procedure for an unreliable boot";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-10";
  };
}
