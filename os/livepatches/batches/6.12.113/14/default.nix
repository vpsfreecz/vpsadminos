{ batchLib }:
{
  batch = {
    release = "6.12.113.14";
    kernelVersion = "6.12.113";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [
        "vmlinux"
        "drivers/net/tun.ko"
      ];
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "tun";
            symbol = "tun_net_uninit";
            sympos = 1;
          }
        ];
        imports = [
          ".klp.sym.tun.__this_module,0"
          ".klp.sym.tun.tun_queue_purge,1"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [
          ".klp.rela.tun..text"
          ".klp.rela.vmlinux..text"
        ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.113.13";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "serialize active and disabled tunnel queue NAPI deletion with the existing receive-side napi_mutex";
      removal = "converge and remove only the active whole tip above intact release 13; retain native files, queues, mutexes, grace periods and original tun module references without resetting devices or replaying releases";
      recovery = "does not repair earlier queue or file-lifetime damage or establish a native-fixed recovery target";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-14";
  };
}
