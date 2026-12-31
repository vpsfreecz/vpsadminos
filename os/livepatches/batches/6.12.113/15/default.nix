{ batchLib }:
{
  batch = {
    release = "6.12.113.15";
    kernelVersion = "6.12.113";
    payloadRevision = 1;
    mode = "additive";
    build = {
      targets = [
        "vmlinux"
        "crypto/af_alg.ko"
        "crypto/algif_skcipher.ko"
      ];
      expected = {
        callbacks = [ ];
        functions = [
          {
            object = "algif_skcipher";
            symbol = "skcipher_recvmsg";
            sympos = 1;
          }
        ];
        imports = [
          ".klp.sym.af_alg.af_alg_alloc_areq,0"
          ".klp.sym.af_alg.af_alg_count_tsgl,0"
          ".klp.sym.af_alg.af_alg_free_resources,0"
          ".klp.sym.af_alg.af_alg_get_rsgl,0"
          ".klp.sym.af_alg.af_alg_pull_tsgl,0"
          ".klp.sym.af_alg.af_alg_wait_for_data,0"
          ".klp.sym.af_alg.af_alg_wmem_wakeup,0"
          ".klp.sym.vmlinux.uts_proc_notify,0"
          ".klp.sym.vmlinux.uts_sem,0"
        ];
        relocations = [
          ".klp.rela.algif_skcipher..text"
          ".klp.rela.vmlinux..text"
        ];
        states = [ ];
      };
    };
    fixes = batchLib.discoverFixes ./fixes;
    patches = import ./series.nix;
    lineage = {
      predecessorBatch = {
        release = "6.12.113.14";
        payloadRevision = 1;
      };
      functions = [ ];
      states = [ ];
    };
    runtime = {
      prevention = "restore per-call receive iterator progress after block rounding under the native cipher-socket lock";
      removal = "converge and remove only the active whole tip above intact release 14; retain sockets, saved state, native requests, callbacks and provider references without resetting sockets or undoing completed progress";
      recovery = "does not repair earlier I/O or lifetime damage, change algorithm security or establish a native-fixed recovery target";
    };
  };
  qualification = import ./qualification;
  documentation = {
    page = "os/livepatches/6.12.113";
    anchor = "release-6-12-113-15";
  };
}
