{ batchLib }:

{
  batch = {
    release = "6.12.48.2";
    kernelVersion = "6.12.48";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [ "vmlinux" ];
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "vmlinux";
            symbol = "inet_sock_destruct";
            sympos = 0;
          }
          {
            object = "vmlinux";
            symbol = "tcp_v4_reqsk_destructor";
            sympos = 1;
          }
        ];
        imports = [
          ".klp.sym.vmlinux.inet_sock_destruct.cold,1"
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
        release = "6.12.48.1";
        payloadRevision = 2;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "defer IPv4 TCP socket and request option reclamation until RCU readers finish";
      removal = "reverse only the active IPv4 tip and verify native queued cleanup remains safe";
      recovery = "does not repair lifetime damage that predates IPv4 convergence";
    };
  };

  qualification = import ./qualification;

  documentation = {
    page = "os/livepatches/6.12.48";
    anchor = "release-6-12-48-2";
  };
}
